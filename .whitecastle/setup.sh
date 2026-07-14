#!/usr/bin/env bash
#
# White Castle setup wizard + doctor (issue #6).
#
# `setup.sh` (no args) runs the WIZARD: it walks an operator start-to-finish
# through installing the loop into the target repo this payload sits in —
#
#   1. Prerequisites, checked BEFORE any state is created: Docker daemon running,
#      sbx, gh authenticated on the host, git, envsubst. Any failure stops the
#      wizard up front, having changed nothing.
#   2. Config: if `.whitecastle/config` is missing it is created from
#      config.example, then the required values (repo URL, label/branch prefixes,
#      per-phase agents, verify commands/baseline) are collected and validated.
#      Any required value left blank stops the wizard before any state is built,
#      and the config exists before the clock (whose WC_CONFIG points at it) is
#      installed.
#   3. A root coding-standards file is detected and any redundancy flagged for the
#      operator to resolve; an empty CODING_STANDARDS.md placeholder is created
#      only when none exists (standards content is never generated).
#   4. Filesystem layout: the fetch-only base clone plus both per-phase tick paths.
#   5. Two phase-named loop sandboxes bound to the tick paths, distinct from the
#      operator's interactive sandboxes.
#   6. The irreducible interactive logins: the operator is dropped into each
#      sandbox with a printed checklist (agent login + `gh auth login` device
#      flow), then each sandbox's agent auth and gh auth are verified FROM OUTSIDE.
#   7. The three AFK state labels on the target repo, via gh.
#   8. A clock: a launchd plist (cadence asked, 30-minute default) whose program
#      arguments point at this installed engine by absolute path — with printed
#      unload instructions — or, offered as alternatives, Claude Desktop routine
#      instructions or manual-only.
#
# `setup.sh doctor` RE-RUNS every wizard verification without mutating anything —
# config presence/values, Docker, both sandboxes' agent auth, gh auth in each
# sandbox and on the host, base-clone freshness, and the clock — then reports the
# last LOOP_STATUS per phase from the logs.
#
# Real-environment changes (sandbox creation, logins, schedules) are operator
# steps by design; nothing here is ever run by tests or CI. Under the test harness
# gh/sbx/docker/launchctl resolve to journaling stubs on PATH, $HOME/$TMPDIR are
# throwaway temp dirs, git runs against local file:// fixtures, and interactive
# prompts collapse to their defaults (WC_ASSUME_YES), so a test run cannot create
# a sandbox, touch real gh, or load a schedule.
set -euo pipefail

# --- locate self / target repo -----------------------------------------------
# This script lives at <target>/.whitecastle/setup.sh, so the target repo root is
# its grandparent and the engine is its sibling. Both are resolved by location,
# independent of WC_CONFIG, so the plist can point at the true absolute path.
wc_here="$(cd "$(dirname "$0")" && pwd)"
target_root="$(cd "$wc_here/.." && pwd)"
engine_path="$wc_here/loop.sh"
example_path="$wc_here/config.example"
config_path="$wc_here/config"

# --- config ------------------------------------------------------------------
# $WC_CONFIG names the target repo's config (default: the `config` installed
# beside this script). It is NOT sourced at load time: on a fresh install the
# file does not exist yet — the wizard creates it from config.example before any
# state is built (ensure_config), and the engine/clock read it thereafter. There
# is deliberately no config.example fallback: an installation runs against its
# own repo's values, never the packaged the target repo example.
WC_CONFIG="${WC_CONFIG:-$config_path}"

# launchd StartInterval default: fire a trigger every 30 minutes.
DEFAULT_CADENCE=1800

# Load $WC_CONFIG (if present) and derive every config-dependent path. Tolerant
# of an absent/unreadable config so doctor can report it instead of dying under
# set -e; sets config_present accordingly. Safe to call more than once.
load_config() {
  config_present=0
  if [ -f "$WC_CONFIG" ] && [ -r "$WC_CONFIG" ]; then
    set +e
    # shellcheck source=/dev/null
    . "$WC_CONFIG"
    lc_rc=$?
    set -e
    [ "$lc_rc" -eq 0 ] && config_present=1
  fi

  repo="${REPO_SLUG:-whitecastle}"
  label_prefix="${LABEL_PREFIX:-AFK}"
  branch_prefix="${BRANCH_PREFIX:-afk}"
  repo_url="${REPO_URL:-}"
  implement_agent="${IMPLEMENT_AGENT:-claude}"
  review_agent="${REVIEW_AGENT:-codex}"

  loops_dir="$HOME/loops"
  base_clone="$loops_dir/$repo-base"
  log_dir="$HOME/.whitecastle/$repo/logs"
  launch_agents_dir="$HOME/Library/LaunchAgents"
  clock_label="com.whitecastle.$repo"
  plist_path="$launch_agents_dir/$clock_label.plist"
}

# --- output helpers ----------------------------------------------------------
say() { printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }
err() { printf 'ERROR: %s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

# Interactive only when there is a human at the keyboard and the operator has not
# asked us to assume defaults. Tests set WC_ASSUME_YES so nothing ever blocks.
is_interactive() { [ -z "${WC_ASSUME_YES:-}" ] && [ -t 0 ]; }

# ask <prompt> <default>  — prompt for a value, echoing the default when there is
# no one to answer (non-interactive / WC_ASSUME_YES).
ask() {
  ask_prompt="$1"
  ask_default="$2"
  if is_interactive; then
    printf '%s [%s]: ' "$ask_prompt" "$ask_default" >&2
    IFS= read -r ask_reply || ask_reply=""
    if [ -n "$ask_reply" ]; then printf '%s' "$ask_reply"; else printf '%s' "$ask_default"; fi
  else
    printf '%s' "$ask_default"
  fi
}

# pause <message>  — wait for the operator between manual steps; a no-op when
# non-interactive.
pause() {
  if is_interactive; then
    printf '%s' "$1" >&2
    IFS= read -r _ || true
  fi
}

# --- phase derivations (kept in lockstep with loop.sh) -----------------------
tick_path_for() { printf '%s' "$loops_dir/$repo-$1"; }
sandbox_for() { printf '%s' "$repo-$branch_prefix-$1"; }

agent_for() {
  case "$1" in
    implement) printf '%s' "$implement_agent" ;;
    review) printf '%s' "$review_agent" ;;
  esac
}

# The credential file each agent CLI leaves in the sandbox after an interactive
# login. Deliberately single-quoted: $HOME must expand inside the container when
# the auth check runs there, not on the host.
credfile_for() {
  # shellcheck disable=SC2016  # $HOME is intentionally literal: expanded in-container
  case "$1" in
    claude) printf '%s' '$HOME/.claude/.credentials.json' ;;
    codex) printf '%s' '$HOME/.codex/auth.json' ;;
    *) printf '%s' '$HOME/.config/'"$1" ;;
  esac
}

# owner/name from a clone URL, for `gh --repo`. Tolerates a trailing .git and any
# scheme; when it cannot tell, it echoes the input so gh reports the real error.
repo_nwo_from_url() {
  u="${1%.git}"
  u="${u#*://}"     # drop scheme://
  case "$u" in */*) u="${u#*/}" ;; esac   # drop host
  printf '%s' "$u" | awk -F/ 'NF>=2{print $(NF-1)"/"$NF; next}{print $NF}'
}

# =============================================================================
# Wizard
# =============================================================================

check_prereqs() {
  ok=1
  if have docker && docker info >/dev/null 2>&1; then
    say "  ok   docker daemon running"
  else
    warn "  FAIL docker daemon not running (start Docker Desktop)"
    ok=0
  fi
  if have sbx; then say "  ok   sbx present"; else warn "  FAIL sbx not found on PATH"; ok=0; fi
  if have gh && gh auth status >/dev/null 2>&1; then
    say "  ok   gh authenticated on host"
  else
    warn "  FAIL gh not authenticated on host (run: gh auth login)"
    ok=0
  fi
  if have git; then say "  ok   git present"; else warn "  FAIL git not found on PATH"; ok=0; fi
  if have envsubst; then
    say "  ok   envsubst present"
  else
    warn "  FAIL envsubst not found (macOS: brew install gettext)"
    ok=0
  fi
  [ "$ok" -eq 1 ]
}

# =============================================================================
# Config lifecycle: create from example if missing, collect + validate values.
# Runs after prereqs and before any state is built, so a misconfigured install
# stops having changed nothing and the plist's WC_CONFIG path always exists by
# the time the clock is installed.
# =============================================================================

# Required config values. Any left blank stops the wizard before any mutation
# (loop.sh tolerates absent keys with defaults, but an installation must be
# explicit about what repo it targets and how it verifies).
validate_config() {
  vc_missing=""
  [ -n "${REPO_URL:-}" ] || vc_missing="$vc_missing REPO_URL"
  [ -n "${LABEL_PREFIX:-}" ] || vc_missing="$vc_missing LABEL_PREFIX"
  [ -n "${BRANCH_PREFIX:-}" ] || vc_missing="$vc_missing BRANCH_PREFIX"
  [ -n "${IMPLEMENT_AGENT:-}" ] || vc_missing="$vc_missing IMPLEMENT_AGENT"
  [ -n "${REVIEW_AGENT:-}" ] || vc_missing="$vc_missing REVIEW_AGENT"
  [ -n "${VERIFY_CMDS:-}" ] || vc_missing="$vc_missing VERIFY_CMDS"
  [ -n "${VERIFY_BASELINE:-}" ] || vc_missing="$vc_missing VERIFY_BASELINE"
  if [ -n "$vc_missing" ]; then
    case " $vc_missing " in
      *" REPO_URL "*) err "REPO_URL is empty — set it in $WC_CONFIG" ;;
    esac
    err "required config value(s) missing:$vc_missing — edit $WC_CONFIG and re-run. No changes made."
    exit 1
  fi
}

# Serialize the collected values to $WC_CONFIG (interactive path only).
write_config() {
  cat >"$WC_CONFIG" <<EOF
# White Castle config — generated by the setup wizard for this target repo.
# Sourced by loop.sh as shell, so every value is a plain shell assignment.
REPO_SLUG="$REPO_SLUG"
REPO_URL="$REPO_URL"
LABEL_PREFIX="$LABEL_PREFIX"
BRANCH_PREFIX="$BRANCH_PREFIX"
IMPLEMENT_AGENT="$IMPLEMENT_AGENT"
REVIEW_AGENT="$REVIEW_AGENT"
IMPLEMENT_MODEL="$IMPLEMENT_MODEL"
REVIEW_MODEL="$REVIEW_MODEL"
VERIFY_CMDS="$VERIFY_CMDS"
VERIFY_BASELINE="$VERIFY_BASELINE"
EOF
}

# Interactive collection: prompt for each value, seeded with what config supplied.
# A no-op when non-interactive (WC_ASSUME_YES / no tty), so the values already in
# $WC_CONFIG are used as-is.
collect_config() {
  is_interactive || return 0
  say "  collecting config values (Enter keeps the shown default):"
  REPO_SLUG="$(ask "    repo slug" "${REPO_SLUG:-}")"
  REPO_URL="$(ask "    repo URL" "${REPO_URL:-}")"
  LABEL_PREFIX="$(ask "    label prefix" "${LABEL_PREFIX:-}")"
  BRANCH_PREFIX="$(ask "    branch prefix" "${BRANCH_PREFIX:-}")"
  IMPLEMENT_AGENT="$(ask "    implement agent (claude|codex)" "${IMPLEMENT_AGENT:-}")"
  REVIEW_AGENT="$(ask "    review agent (claude|codex)" "${REVIEW_AGENT:-}")"
  VERIFY_CMDS="$(ask "    verify commands" "${VERIFY_CMDS:-}")"
  VERIFY_BASELINE="$(ask "    verify baseline" "${VERIFY_BASELINE:-}")"
  IMPLEMENT_MODEL="${IMPLEMENT_MODEL:-}"
  REVIEW_MODEL="${REVIEW_MODEL:-}"
  write_config
  load_config
}

# Create the config from config.example if it does not exist yet, then load,
# collect, and validate. Config creation is the one filesystem change allowed
# before the "no mutation until validated" boundary — the engine needs it to
# exist, and the plist points at it.
ensure_config() {
  if [ ! -f "$WC_CONFIG" ]; then
    if [ ! -f "$example_path" ]; then
      err "config.example not found at $example_path — cannot create $WC_CONFIG"
      exit 1
    fi
    cp "$example_path" "$WC_CONFIG"
    say "  created $WC_CONFIG from config.example"
  else
    say "  using existing config: $WC_CONFIG"
  fi
  load_config
  collect_config
  validate_config
}

# Detect a root coding-standards file and flag any redundancy. Standards content
# is never generated or improved: an empty placeholder is created ONLY when no
# standards-like file exists at all.
handle_coding_standards() {
  canonical="$target_root/CODING_STANDARDS.md"
  found=""
  for name in CODING_STANDARDS.md CODING-STANDARDS.md coding_standards.md STYLE.md STYLEGUIDE.md CONVENTIONS.md; do
    [ -f "$target_root/$name" ] && found="$found $name"
  done
  found="${found# }"

  if [ -f "$canonical" ]; then
    warn "  FLAG: $canonical already exists — the review phase uses it as-is."
    warn "        White Castle will not generate or modify standards content; resolve any redundancy yourself."
    if [ "$found" != "CODING_STANDARDS.md" ]; then
      warn "        other standards-like files present: $found"
    fi
  elif [ -n "$found" ]; then
    warn "  FLAG: coding-standards redundancy — found [$found] but the review phase references CODING_STANDARDS.md."
    warn "        Reconcile these (rename/point one to CODING_STANDARDS.md) so the loop reads the intended file; not creating a placeholder."
  else
    cat >"$canonical" <<'EOF'
# Coding standards

<!-- Fill in this repo's coding standards. The White Castle review phase reads
     this file by name; White Castle never generates the content for you. -->
EOF
    say "  created empty placeholder $canonical — fill it in before relying on review."
  fi
}

ensure_base_clone() {
  mkdir -p "$loops_dir"
  if [ -d "$base_clone/.git" ]; then
    say "  base clone exists; fetching"
    git -C "$base_clone" fetch --prune origin >/dev/null 2>&1 \
      || warn "  base fetch failed (continuing with cached base)"
  else
    say "  cloning fetch-only base -> $base_clone"
    git clone "$repo_url" "$base_clone" >/dev/null 2>&1
  fi
}

ensure_tick_path() {
  phase="$1"
  tick="$(tick_path_for "$phase")"
  if [ -d "$tick/.git" ]; then
    say "  tick path exists: $tick"
  else
    say "  creating tick path -> $tick"
    git clone "$base_clone" "$tick" >/dev/null 2>&1
    git -C "$tick" remote set-url origin "$repo_url"
  fi
}

create_sandbox() {
  phase="$1"
  sbx_name="$(sandbox_for "$phase")"
  agent="$(agent_for "$phase")"
  tick="$(tick_path_for "$phase")"
  say "  sandbox $sbx_name ($agent, bound to $tick)"
  if sbx create --name "$sbx_name" "$agent" "$tick" >/dev/null 2>&1; then
    say "    created"
  else
    warn "    sbx create returned non-zero (sandbox may already exist); continuing"
  fi
}

# Print the login checklist, drop the operator into the sandbox (interactive
# only), then prove the logins from OUTSIDE the sandbox.
login_and_verify() {
  phase="$1"
  sbx_name="$(sandbox_for "$phase")"
  agent="$(agent_for "$phase")"
  cred="$(credfile_for "$agent")"

  say ""
  say "  [$phase] sandbox: $sbx_name (agent: $agent)"
  say "    In the shell that opens, complete BOTH logins, then exit:"
  say "      1. log into $agent  (run \`$agent\` and follow its login flow)"
  say "      2. gh auth login    (choose GitHub.com -> device flow)"
  say "      3. exit"
  if is_interactive; then
    pause "    Press Enter to open the $sbx_name sandbox..."
    sbx run --name "$sbx_name" -- || warn "    interactive sbx session exited non-zero"
    pause "    Press Enter once you have logged in and exited..."
  else
    say "    (non-interactive: skipping the interactive login shell)"
  fi

  # Verify from outside: agent credentials present, and gh authenticated, both
  # inside the sandbox container.
  if sbx run --name "$sbx_name" -- sh -c "test -f $cred" >/dev/null 2>&1; then
    say "    ok   $agent credentials present in sandbox"
  else
    warn "    FAIL $agent not logged in inside $sbx_name"
    verify_problems=$((verify_problems + 1))
  fi
  if sbx run --name "$sbx_name" -- gh auth status >/dev/null 2>&1; then
    say "    ok   gh authenticated in sandbox"
  else
    warn "    FAIL gh not authenticated inside $sbx_name"
    verify_problems=$((verify_problems + 1))
  fi
}

create_labels() {
  nwo="$(repo_nwo_from_url "$repo_url")"
  create_one_label "$label_prefix:implement" "1D76DB" "White Castle: queued for implementation" "$nwo"
  create_one_label "$label_prefix:review" "5319E7" "White Castle: PR open, queued for review" "$nwo"
  create_one_label "$label_prefix:blocked" "B60205" "White Castle: needs a human" "$nwo"
}

create_one_label() {
  name="$1"
  color="$2"
  desc="$3"
  nwo="$4"
  if gh label create "$name" --repo "$nwo" --color "$color" --description "$desc" --force >/dev/null 2>&1; then
    say "  label $name"
  else
    warn "  label $name: gh returned non-zero (continuing)"
  fi
}

write_plist() {
  cadence="$1"
  mkdir -p "$launch_agents_dir" "$log_dir"
  cat >"$plist_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$clock_label</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$engine_path</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>WC_CONFIG</key>
        <string>$WC_CONFIG</string>
    </dict>
    <key>StartInterval</key>
    <integer>$cadence</integer>
    <key>RunAtLoad</key>
    <false/>
    <key>StandardOutPath</key>
    <string>$log_dir/clock.out.log</string>
    <key>StandardErrorPath</key>
    <string>$log_dir/clock.err.log</string>
</dict>
</plist>
EOF
}

install_clock() {
  clock="${WC_CLOCK:-$(ask "Clock type [launchd/routine/manual]" launchd)}"
  case "$clock" in
    launchd)
      cadence="${WC_CADENCE:-$(ask "Trigger cadence in seconds" "$DEFAULT_CADENCE")}"
      write_plist "$cadence"
      say "  wrote $plist_path (StartInterval=$cadence, engine=$engine_path)"
      launchctl unload "$plist_path" >/dev/null 2>&1 || true
      if launchctl load "$plist_path" >/dev/null 2>&1; then
        say "  loaded launchd clock $clock_label"
      else
        warn "  launchctl load returned non-zero — check the plist and load it manually"
      fi
      say "  to stop the clock: launchctl unload $plist_path"
      ;;
    routine)
      say "  Manual clock — Claude Desktop routine (no CLI exists for routines):"
      say "    1. Claude Desktop -> Routines -> New routine"
      say "    2. Cadence: every 30 minutes (or your choice)"
      say "    3. Action: run  bash $engine_path"
      say "    (set WC_CONFIG=$WC_CONFIG in the routine's environment)"
      ;;
    manual)
      say "  Manual only — no clock installed. Fire a trigger yourself with:"
      say "    WC_CONFIG=$WC_CONFIG bash $engine_path"
      ;;
    *)
      warn "  unknown clock type '$clock' — no clock installed; re-run and choose launchd/routine/manual"
      ;;
  esac
}

wizard() {
  verify_problems=0
  say "White Castle setup"
  say "  target repo : $target_root"
  say "  engine      : $engine_path"
  say ""

  say "== prerequisites (nothing is changed until these pass) =="
  if ! check_prereqs; then
    err "prerequisites failed — fix the items above and re-run. No changes made."
    exit 1
  fi
  say ""

  # Config is created + validated before any state is built, so the plist's
  # WC_CONFIG path exists by the time the clock is installed and a blank required
  # value stops the wizard before it clones, creates sandboxes, or loads a clock.
  say "== config =="
  ensure_config
  say "  repo slug   : $repo"
  say ""

  say "== coding standards =="
  handle_coding_standards
  say ""

  say "== filesystem layout =="
  ensure_base_clone
  ensure_tick_path implement
  ensure_tick_path review
  say ""

  say "== loop sandboxes =="
  create_sandbox implement
  create_sandbox review
  say ""

  say "== interactive logins (irreducible: subscriptions, not API keys) =="
  login_and_verify implement
  login_and_verify review
  say ""

  say "== AFK labels =="
  create_labels
  say ""

  say "== clock =="
  install_clock
  say ""

  say "== done =="
  if [ "$verify_problems" -gt 0 ]; then
    warn "Setup finished with $verify_problems login verification problem(s)."
    warn "Complete the logins in the affected sandbox(es) and re-run: $0 doctor"
  else
    say "Setup complete. Check loop health any time with: $0 doctor"
  fi
}

# =============================================================================
# Doctor — re-run every verification, mutate nothing
# =============================================================================

# doctor_check <label> <cmd...>  — run a read-only probe, tally failures.
doctor_check() {
  desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    say "  ok   $desc"
  else
    warn "  FAIL $desc"
    problems=$((problems + 1))
  fi
}

# Read-only: report config presence and required values, tallying problems.
doctor_config() {
  if [ "$config_present" -ne 1 ]; then
    warn "  FAIL config missing or unreadable ($WC_CONFIG) — run setup"
    problems=$((problems + 1))
    return 0
  fi
  say "  ok   config present ($WC_CONFIG)"
  dc_missing=""
  [ -n "${REPO_URL:-}" ] || dc_missing="$dc_missing REPO_URL"
  [ -n "${LABEL_PREFIX:-}" ] || dc_missing="$dc_missing LABEL_PREFIX"
  [ -n "${BRANCH_PREFIX:-}" ] || dc_missing="$dc_missing BRANCH_PREFIX"
  [ -n "${IMPLEMENT_AGENT:-}" ] || dc_missing="$dc_missing IMPLEMENT_AGENT"
  [ -n "${REVIEW_AGENT:-}" ] || dc_missing="$dc_missing REVIEW_AGENT"
  [ -n "${VERIFY_CMDS:-}" ] || dc_missing="$dc_missing VERIFY_CMDS"
  [ -n "${VERIFY_BASELINE:-}" ] || dc_missing="$dc_missing VERIFY_BASELINE"
  if [ -n "$dc_missing" ]; then
    warn "  FAIL config missing required value(s):$dc_missing"
    problems=$((problems + 1))
  else
    say "  ok   required config values set"
  fi
}

report_loop_status() {
  phase="$1"
  latest=""
  if [ -d "$log_dir" ]; then
    latest="$(find "$log_dir" -name "*-$phase.log" 2>/dev/null | sort | tail -n 1)"
  fi
  if [ -z "$latest" ] || [ ! -f "$latest" ]; then
    say "  $phase: no ticks logged yet"
    return 0
  fi
  line="$(grep 'LOOP_STATUS:' "$latest" 2>/dev/null | tail -n 1)"
  if [ -n "$line" ]; then
    say "  $phase: $line  ($(basename "$latest"))"
  else
    say "  $phase: log present but no LOOP_STATUS line ($(basename "$latest"))"
  fi
}

doctor() {
  problems=0
  load_config
  say "White Castle doctor"
  say "  target repo : $target_root"
  say "  repo slug   : $repo"
  say ""

  say "== config =="
  doctor_config
  say ""

  say "== environment =="
  doctor_check "docker daemon running" docker info
  doctor_check "gh authenticated on host" gh auth status
  say ""

  say "== sandboxes =="
  for phase in implement review; do
    sbx_name="$(sandbox_for "$phase")"
    agent="$(agent_for "$phase")"
    cred="$(credfile_for "$agent")"
    doctor_check "$phase sandbox: $agent auth in $sbx_name" \
      sbx run --name "$sbx_name" -- sh -c "test -f $cred"
    doctor_check "$phase sandbox: gh auth in $sbx_name" \
      sbx run --name "$sbx_name" -- gh auth status
  done
  say ""

  say "== base clone =="
  if [ -d "$base_clone/.git" ]; then
    doctor_check "base clone reachable/fresh ($base_clone)" \
      git -C "$base_clone" fetch --dry-run --prune origin
  else
    warn "  FAIL base clone missing ($base_clone) — run setup"
    problems=$((problems + 1))
  fi
  say ""

  say "== clock =="
  doctor_check "launchd clock loaded ($clock_label)" launchctl list "$clock_label"
  say ""

  say "== last LOOP_STATUS per phase =="
  report_loop_status implement
  report_loop_status review
  say ""

  if [ "$problems" -gt 0 ]; then
    err "doctor: $problems problem(s) found"
    return 1
  fi
  say "doctor: all checks passed"
  return 0
}

# =============================================================================
# Dispatch
# =============================================================================

usage() {
  cat <<EOF
White Castle setup

Usage:
  $0            run the setup wizard (prereqs -> layout -> sandboxes ->
                logins -> labels -> clock)
  $0 doctor     re-run every verification read-only and report per-phase
                LOOP_STATUS
  $0 help       show this help

Config is read from \$WC_CONFIG (default: $config_path); the wizard creates it
from config.example on first run. Non-interactive: set WC_ASSUME_YES=1 (and
optionally WC_CLOCK / WC_CADENCE).
EOF
}

main() {
  cmd="${1:-wizard}"
  case "$cmd" in
    wizard | setup | install) wizard ;;
    doctor) doctor ;;
    help | -h | --help) usage ;;
    *)
      err "unknown subcommand: $cmd"
      usage >&2
      return 2
      ;;
  esac
}

main "$@"
