#!/usr/bin/env bash
#
# White Castle setup wizard + doctor (issue #6).
#
# `setup.sh` (no args) runs the WIZARD: it walks an operator start-to-finish
# through installing the loop into the target repo this payload sits in —
#
#   1. Prerequisites, checked BEFORE any state is created: the sbx daemon ready
#      (Docker Sandboxes' own daemon — Docker Desktop is NOT required), gh
#      authenticated on the host, git, envsubst. Any failure stops the wizard up
#      front, having changed nothing.
#   2. Config: if `.whitecastle/config` is missing it is created from
#      config.example, then the required values (repo URL, label/branch prefixes,
#      per-phase agents, verify commands) are collected and validated.
#      Any required value left blank stops the wizard before any state is built,
#      and the config exists before the clock (whose WC_CONFIG points at it) is
#      installed.
#   3. A pre-existing root CODING_STANDARDS.md is flagged as redundant for the
#      operator to resolve — the loop reads only the .whitecastle/ copy, and
#      standards content is never generated.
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
# config presence/values, the sbx daemon, both sandboxes' agent auth, gh auth in
# each sandbox and on the host, base-clone freshness, and the clock — then reports
# the last LOOP_STATUS per phase from the logs.
#
# Real-environment changes (sandbox creation, logins, schedules) are operator
# steps by design; nothing here is ever run by tests or CI. Under the test harness
# gh/sbx/launchctl resolve to journaling stubs on PATH, $HOME/$TMPDIR are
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

# shellcheck source=.whitecastle/lib.sh
. "$wc_here/lib.sh"

# --- config ------------------------------------------------------------------
# $WC_CONFIG names the target repo's config (default: the `config` installed
# beside this script — set by the shared lib). It is NOT sourced at load time: on
# a fresh install the file does not exist yet — the wizard creates it from
# config.example before any state is built (ensure_config), and the engine/clock
# read it thereafter. There is deliberately no config.example fallback: an
# installation runs against its own repo's values, never the packaged the target repo
# example.

# launchd StartInterval default: fire a trigger every 30 minutes.
DEFAULT_CADENCE=1800

# Load $WC_CONFIG (if present) via the shared lib — which sets WC_CONFIG_OK and
# every config-derived value (repo, prefixes, agents, paths) single-sourced with
# loop.sh — then add the launchd-specific derivations the wizard/doctor need.
# Tolerant of an absent/unreadable config so doctor can report it instead of
# dying under set -e. Safe to call more than once.
load_config() {
  wc_load_config
  launch_agents_dir="$HOME/Library/LaunchAgents"
  clock_label="com.whitecastle.$repo_slug"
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

# Phase derivations (tick_path_for / sandbox_for / agent_for / model_for), the
# per-agent credential file (via wc_agent ... credfile), and repo_nwo_from_url
# all live in lib.sh — single-sourced with loop.sh, no hand-kept lockstep.

# =============================================================================
# Wizard
# =============================================================================

# Registry-auth readiness probe (issue #23), shared by the wizard's check_prereqs
# and the doctor. A healthy sbx daemon is necessary but NOT sufficient: `sbx
# create` must PULL docker/sandbox-templates:* from the image registry, and on
# macOS that pull authenticates through the keychain credential helper
# (credsStore: desktop), which a non-interactive/SSH session cannot reach
# ("cannot prompt the user for password"). `sbx daemon status` stays green while
# `sbx create` is doomed (issue #23; the masked failure behind #22). `sbx
# diagnose` surfaces the wall as an Authentication warning but still exits 0, so
# we scan its output rather than trust the exit code: return non-zero when a
# problem word appears in the authentication vicinity — on an auth-keyword line
# itself OR within the two lines after one, because the warning may split across
# lines (an "Authentication" header with the detail underneath). The match is a
# tolerant heuristic — the exact failing wording is only observable from a live
# broken-auth run (see docs/cli-shapes.md) — and a healthy "Authentication: ok"
# line, having no problem word on it or near it, does not trip it.
sbx_registry_auth_ok() {
  auth_problem_words='warn|fail|error|unavailable|denied|cannot|missing|invalid'
  auth_diag_out="$(sbx diagnose 2>&1 || true)"
  # grep -A2 keeps each auth-keyword line plus a bounded window after it (the
  # auth line itself stays in, covering the single-line pairing in either
  # order); -A is not strict POSIX but is supported by both BSD and GNU grep.
  ! printf '%s\n' "$auth_diag_out" | grep -iE -A2 'auth' \
    | grep -qiE "$auth_problem_words"
}

# sbx_sandbox_exists <name>  — true when <name> already appears as a whole
# whitespace-delimited field in `sbx ls` output. Shared by two callers that both
# need the same reuse-vs-create disambiguation: create_sandbox (issue #22 — is
# THIS phase's sandbox already there, so the create should be skipped?) and
# check_prereqs (issue #25 — are BOTH phase sandboxes already there, so no `sbx
# create` — and thus no registry pull — will be attempted this run at all?).
# Matches whole fields, not substrings, so a prefix collision (e.g. a stray
# "${name}-old") is never misread as this sandbox existing. Field-splitting
# stays agnostic to `sbx ls`'s column layout, and the `|| true` means pipefail
# can't be tripped by `sbx ls` closing early.
sbx_sandbox_exists() {
  sse_name="$1"
  sse_list="$(sbx ls 2>/dev/null || true)"
  while read -ra sse_fields; do
    # `${...[@]:-}` guards the empty-array case: under `set -u`, bash 3.2 (the
    # macOS system bash) errors on `"${arr[@]}"` when arr is empty, which is the
    # common fresh-install path where `sbx ls` lists nothing.
    for sse_field in "${sse_fields[@]:-}"; do
      [ "$sse_field" = "$sse_name" ] && return 0
    done
  done <<<"$sse_list"
  return 1
}

check_prereqs() {
  ok=1
  # Needed below to scope the registry-auth probe (issue #25): sandbox_for
  # requires repo_slug/branch_prefix. Safe to call this early — load_config
  # tolerates a missing/unwritten config (the fresh-install case, where no
  # sandbox could possibly exist yet, so the scoping below is a no-op and the
  # probe runs as it always did) and is safe to call more than once;
  # ensure_config reloads it for real once the config is created/collected.
  load_config
  # Gate on sbx's OWN daemon, never a host Docker daemon. sbx (Docker Sandboxes)
  # runs a self-contained daemon and does not require Docker Desktop — on macOS
  # each sandbox is a microVM on Apple's Virtualization.framework — so `docker
  # info` would probe the wrong daemon and could refuse a healthy install. The
  # host needs `sbx`, not `docker`. `sbx daemon status` is the native readiness
  # probe (sbx also auto-starts its daemon on first use); `sbx diagnose` is the
  # heavier fallback if a stronger probe is ever wanted.
  if ! have sbx; then
    warn "  FAIL sbx not found on PATH (install Docker Sandboxes: https://docs.docker.com/ai/sandboxes/)"
    ok=0
  elif ! sbx daemon status >/dev/null 2>&1; then
    warn "  FAIL sbx daemon not ready (start it with: sbx daemon start)"
    ok=0
  else
    say "  ok   sbx daemon ready"
    # Daemon-ready is not the same as create-ready: probe registry auth so a pull
    # the keychain can't satisfy fails HERE, up front, not opaquely at sbx create
    # — but ONLY when a create can actually happen (issue #25). When both phase
    # sandboxes already exist, create_sandbox will take its reuse path for each
    # and never call `sbx create`, so no registry pull will ever be attempted:
    # gating the ENTIRE wizard (config/labels/clock re-runs included) on a probe
    # for a pull that will never happen turns a working, already-provisioned
    # install into a permanent brick from any non-desktop context. Scope the
    # probe with the same `sbx ls` reuse check create_sandbox uses: skip it,
    # without failing, once both are confirmed already there.
    if sbx_sandbox_exists "$(sandbox_for implement)" && sbx_sandbox_exists "$(sandbox_for review)"; then
      say "  ok   sbx registry auth (skipped: both loop sandboxes already exist, no create needed)"
    elif sbx_registry_auth_ok; then
      say "  ok   sbx registry auth ready"
    else
      warn "  FAIL sbx registry auth — 'sbx create' cannot pull docker/sandbox-templates:* (on macOS registry auth uses the keychain credential helper, which needs a logged-in desktop session, not SSH/headless). Diagnose with: sbx diagnose"
      ok=0
    fi
  fi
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

# The config keys an installation must set explicitly. loop.sh tolerates absent
# keys with defaults, but an install must be explicit about what repo it targets.
# Defined once here and looped over by both validate_config (wizard) and
# doctor_config (doctor) so the list never drifts between them.
# (REPO_SLUG is intentionally not required: wc_load_config defaults it to the repo
# basename derived from REPO_URL, so a blank slug still yields a per-repo namespace.
# VERIFY_CMDS is intentionally not required either: left blank, the wizard derives
# it autonomously from the target repo — see setup_verify_cmds — and the engine
# falls back to in-prompt discovery until one is pinned, so no operator ever has
# to hand-write a toolchain command.)
WC_REQUIRED_KEYS="REPO_URL LABEL_PREFIX BRANCH_PREFIX IMPLEMENT_AGENT REVIEW_AGENT"

# Echo the required keys whose value is empty/unset — each name preceded by a
# space, so the result reads as "$WC_CONFIG missing:$list" — or nothing when all
# are set. The single missing-key scan shared by validate_config (wizard) and
# doctor_config (doctor); callers have run load_config, so the config values are
# in scope for the indirect expansion.
wc_missing_required_keys() {
  mrk_missing=""
  for mrk_key in $WC_REQUIRED_KEYS; do
    [ -n "${!mrk_key:-}" ] || mrk_missing="$mrk_missing $mrk_key"
  done
  printf '%s' "$mrk_missing"
}

# Any required value left blank stops the wizard before any mutation.
validate_config() {
  vc_missing="$(wc_missing_required_keys)"
  if [ -n "$vc_missing" ]; then
    case " $vc_missing " in
      *" REPO_URL "*) err "REPO_URL is empty — set it in $WC_CONFIG" ;;
    esac
    err "required config value(s) missing:$vc_missing — edit $WC_CONFIG and re-run. No changes made."
    exit 1
  fi
}

# Serialize the collected values to $WC_CONFIG. Called by the interactive
# collection and by setup_verify_cmds when it pins a derived verify command.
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
EOF
}

# Interactive collection: prompt for each value, seeded with what config supplied.
# A no-op when non-interactive (WC_ASSUME_YES / no tty), so the values already in
# $WC_CONFIG are used as-is.
collect_config() {
  is_interactive || return 0
  say "  collecting config values (Enter keeps the shown default):"
  REPO_URL="$(ask "    repo URL" "${REPO_URL:-}")"
  # Seed the slug default from the URL just entered (slug_from_url — the same
  # single derivation the engine uses in wc_load_config), so leaving it blank
  # yields a per-repo namespace, never the shared literal 'whitecastle' (issue #11).
  REPO_SLUG="$(ask "    repo slug" "${REPO_SLUG:-$(slug_from_url "$REPO_URL")}")"
  LABEL_PREFIX="$(ask "    label prefix" "${LABEL_PREFIX:-}")"
  BRANCH_PREFIX="$(ask "    branch prefix" "${BRANCH_PREFIX:-}")"
  IMPLEMENT_AGENT="$(ask "    implement agent (claude|codex)" "${IMPLEMENT_AGENT:-}")"
  REVIEW_AGENT="$(ask "    review agent (claude|codex)" "${REVIEW_AGENT:-}")"
  VERIFY_CMDS="$(ask "    verify commands (blank = derive from the repo automatically)" "${VERIFY_CMDS:-}")"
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
    # config.example ships the target repo's real identity values. Blank REPO_URL and
    # REPO_SLUG in the created copy so a non-interactive fresh install (no tty,
    # collect_config a no-op) stops at validation instead of silently running
    # against the wrong repo. VERIFY_CMDS is blanked too — it is just as
    # repo-specific as the URL (the target repo's is a Python toolchain), and a blank
    # value is what triggers the wizard's autonomous derivation for THIS repo.
    # The remaining defaults (prefixes, agents) are copied through as a useful
    # starting point.
    sed -E 's/^REPO_URL=.*/REPO_URL=""/; s/^REPO_SLUG=.*/REPO_SLUG=""/; s/^VERIFY_CMDS=.*/VERIFY_CMDS=""/' \
      "$example_path" >"$WC_CONFIG"
    say "  created $WC_CONFIG from config.example (identity blanked — set REPO_URL and REPO_SLUG; verify command blanked — the wizard derives it)"
  else
    say "  using existing config: $WC_CONFIG"
  fi
  load_config
  collect_config
  validate_config
}

# Flag a pre-existing root CODING_STANDARDS.md as redundant. The loop reads
# ONLY the .whitecastle/ copy; standards content is never generated, and no
# placeholder is created (that behavior was ratified out as redundant).
handle_coding_standards() {
  canonical="$target_root/CODING_STANDARDS.md"
  if [ -f "$canonical" ]; then
    warn "  FLAG: redundancy — $canonical exists at the repo root, but the loop reads ONLY the .whitecastle/ copy; a root standards file is not used by the review phase."
    warn "        White Castle will not generate or modify standards content; put the standards you want reviewed in .whitecastle/CODING_STANDARDS.md and resolve any redundancy yourself."
  else
    say "  review standards live in .whitecastle/CODING_STANDARDS.md (no root standards file to reconcile)."
  fi
}

# (ensure_base_clone lives in lib.sh — the guarded-move create + fetch shared
# with loop.sh. The wizard passes /dev/null since it narrates its own progress.)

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

  # Disambiguate "already exists" from a real create failure (issue #22). A
  # pre-existing sandbox of this name is a clean reuse, so ask `sbx ls` FIRST —
  # that is the only benign non-create path (sbx_sandbox_exists above).
  if sbx_sandbox_exists "$sbx_name"; then
    say "    exists (reusing)"
    return 0
  fi

  # Not present: create it. Any failure now is FATAL — the login step is
  # meaningless without a sandbox, and masking it as "may already exist" lets a
  # sandbox-less install sail through logins, labels, and the clock. Surface
  # sbx's own stderr and stop the wizard before the login step.
  if create_out="$(sbx create --name "$sbx_name" "$agent" "$tick" 2>&1)"; then
    say "    created"
  else
    err "sbx create failed for $sbx_name — the sandbox was not created:"
    [ -n "$create_out" ] && warn "$create_out"
    err "the wizard cannot continue without this sandbox; fix the error above and re-run. No logins, labels, or clock were installed."
    exit 1
  fi
}

# Print the login checklist, drop the operator into the sandbox (interactive
# only), then prove the logins from OUTSIDE the sandbox.
login_and_verify() {
  phase="$1"
  sbx_name="$(sandbox_for "$phase")"
  agent="$(agent_for "$phase")"
  cred="$(wc_agent "$agent" credfile)"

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
  # inside the sandbox container. Probes MUST use `sbx exec`, not `sbx run`:
  # `sbx run --name X -- <cmd>` hands <cmd> to the sandbox's baked agent CLI as
  # argv (so the check ran the agent, not the probe, and could never pass).
  # `sbx exec` is the non-interactive primitive — it names the command to run
  # explicitly and captures its exit code.
  if sbx exec "$sbx_name" sh -c "test -f $cred" >/dev/null 2>&1; then
    say "    ok   $agent credentials present in sandbox"
  else
    warn "    FAIL $agent not logged in inside $sbx_name"
    verify_problems=$((verify_problems + 1))
  fi
  if sbx exec "$sbx_name" gh auth status >/dev/null 2>&1; then
    say "    ok   gh authenticated in sandbox"
  else
    warn "    FAIL gh not authenticated inside $sbx_name"
    verify_problems=$((verify_problems + 1))
  fi
}

# =============================================================================
# Verify command: derived autonomously when the config does not pin one, then
# rehearsed (actually run) in both loop sandboxes before the clock is installed.
#
# Language-agnosticism is the point: the payload never hardcodes any stack's
# toolchain, and no operator has to hand-write one. When VERIFY_CMDS is blank
# the wizard asks the implement phase's own agent — headless, inside its
# sandbox, against the fresh tick clone — to read the target repo's own docs
# and manifests and answer with that repo's verification command (the
# sandcastle model: verification knowledge lives in the target repo, agents
# discover it). The candidate is pinned into the config ONLY after a green
# rehearsal: `sh -c "cd <tick path> && <cmds>"` must exit 0 inside EACH phase
# sandbox — the two can run different agent templates, so both toolchains are
# proven, and a toolchain the sandbox image lacks fails HERE, loudly, instead
# of as an endless string of BLOCKED tick logs. A failed derivation or
# rehearsal is a tallied warning, never fatal: the engine's render fallback
# (loop.sh) tells the agent to discover verification itself on every tick
# until a command is pinned.
# =============================================================================

# The one-shot derivation prompt. The agent answers on its final line with a
# fixed greppable marker — the same transcript-tail contract as LOOP_STATUS.
WC_DERIVE_PROMPT='Determine how this repository — the one in your current working directory — is verified: the command its own documentation or build manifests say to run before committing (tests, typecheck, build). Read AGENTS.md, CLAUDE.md, CONTRIBUTING, README, and the build manifest (package.json scripts, Makefile targets, pyproject.toml, Cargo.toml, go.mod, ...). Compose ONE shell command line, run it yourself, and confirm it exits 0. Do not modify, commit, or push anything. End your output with exactly one line: WC_VERIFY: <the command>'

# derive_verify_cmds — run the derivation in the implement sandbox and print the
# candidate command (empty when the agent gave no parseable answer). The agent
# argv comes from the same per-agent table (wc_agent) every tick dispatch uses,
# and the dispatch shape is the same `sbx exec <sandbox> <agent> <argv>`.
derive_verify_cmds() {
  dvc_sbx="$(sandbox_for implement)"
  dvc_agent="$(agent_for implement)"
  set +e
  wc_agent "$dvc_agent" argv "$WC_DERIVE_PROMPT" "$(model_for implement)"
  dvc_argv_rc=$?
  set -e
  [ "$dvc_argv_rc" -eq 0 ] || return 0
  set +e
  dvc_out="$(sbx exec "$dvc_sbx" "$dvc_agent" "${WC_AGENT_ARGV[@]}" 2>&1)"
  set -e
  # `|| true`: a transcript with no marker makes grep exit 1, and under
  # pipefail that would kill the wizard instead of yielding the empty
  # candidate the caller's best-effort contract expects.
  printf '%s\n' "$dvc_out" | grep 'WC_VERIFY:' | tail -n 1 \
    | sed -E 's/.*WC_VERIFY:[[:space:]]*//; s/[[:space:]]+$//' | tr -d '\r' || true
}

# rehearse_verify <phase> <cmds> — prove <cmds> actually runs green inside the
# phase's sandbox against its fresh tick clone. The exit code is the whole
# verdict (verification is exit-code-based; there is no output baseline).
rehearse_verify() {
  rv_phase="$1"
  rv_cmds="$2"
  sbx exec "$(sandbox_for "$rv_phase")" sh -c "cd $(tick_path_for "$rv_phase") && $rv_cmds" >/dev/null 2>&1
}

# refresh_tick_path <phase> — the derivation and rehearsals run real commands in
# the tick clone (build artifacts, caches); re-clone so the first scheduled tick
# meets a clean tree instead of quarantining rehearsal debris.
refresh_tick_path() {
  rtp_tick="$(tick_path_for "$1")"
  rm -rf "$rtp_tick"
  git clone "$base_clone" "$rtp_tick" >/dev/null 2>&1
  git -C "$rtp_tick" remote set-url origin "$repo_url"
}

setup_verify_cmds() {
  svc_derived=""
  if [ -n "${VERIFY_CMDS:-}" ]; then
    say "  rehearsing configured verify command: $VERIFY_CMDS"
  else
    say "  none configured — asking $(agent_for implement) (implement sandbox) to derive it from the repo's own docs and manifests"
    svc_candidate="$(derive_verify_cmds)"
    if [ -z "$svc_candidate" ]; then
      warn "  FAIL could not derive a verify command (no WC_VERIFY answer from the agent)"
      warn "       ticks will instruct the agent to discover verification itself; set VERIFY_CMDS in $WC_CONFIG or re-run the wizard to try again"
      verify_problems=$((verify_problems + 1))
      return 0
    fi
    # The candidate lands in a double-quoted shell assignment the engine
    # sources, so refuse anything that would expand or escape there — which is
    # also the guard keeping a prompt-injected transcript from smuggling shell
    # into the config.
    if printf '%s' "$svc_candidate" | grep -q '["`$\\]'; then
      warn "  FAIL derived candidate contains shell metacharacters — refusing to pin it: $svc_candidate"
      verify_problems=$((verify_problems + 1))
      return 0
    fi
    say "  derived candidate: $svc_candidate"
    VERIFY_CMDS="$svc_candidate"
    svc_derived=1
  fi

  svc_failed=0
  for svc_phase in implement review; do
    if rehearse_verify "$svc_phase" "$VERIFY_CMDS"; then
      say "  ok   verify command runs green in the $svc_phase sandbox"
    else
      warn "  FAIL verify command failed in the $svc_phase sandbox (toolchain missing from the sandbox, or the command does not fit this repo)"
      svc_failed=1
      verify_problems=$((verify_problems + 1))
    fi
  done

  refresh_tick_path implement
  refresh_tick_path review

  if [ "$svc_failed" -ne 0 ]; then
    if [ -n "$svc_derived" ]; then
      warn "       not pinning the failed candidate; ticks will instruct the agent to discover verification itself until VERIFY_CMDS is set"
      VERIFY_CMDS=""
    fi
    return 0
  fi
  if [ -n "$svc_derived" ]; then
    # Guard the serializer's optional inputs: a hand-written config may omit them.
    REPO_SLUG="${REPO_SLUG:-}"
    IMPLEMENT_MODEL="${IMPLEMENT_MODEL:-}"
    REVIEW_MODEL="${REVIEW_MODEL:-}"
    write_config
    say "  pinned VERIFY_CMDS in $WC_CONFIG"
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
        <!-- launchd jobs get a bare system PATH (/usr/bin:/bin:/usr/sbin:/sbin),
             so Homebrew installs (gh/sbx/envsubst under /opt/homebrew/bin) resolve
             to nothing and every scheduled tick BLOCKs with exit 127. Bake the
             operator's PATH at install time so the clock sees the same tools the
             wizard's prereq checks did. -->
        <key>PATH</key>
        <string>$PATH</string>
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
  say "  repo slug   : $repo_slug"
  say ""

  say "== coding standards =="
  handle_coding_standards
  say ""

  say "== filesystem layout =="
  # Slug-collision guard (issue #11): if ~/loops/<slug>-base already exists but
  # points at a different repo, another installation owns this slug. Refuse to
  # build any state, naming BOTH URLs, rather than fetch/serve the wrong repo.
  # ensure_base_clone below re-runs this same guard internally; the wizard checks
  # first, deliberately, so the mismatch lands on stderr (ensure_base_clone's
  # copy would vanish into /dev/null) and we exit before any state is built.
  if wiz_conflict="$(base_clone_conflict)"; then
    err "base clone $base_clone already exists for a DIFFERENT repo:"
    err "  this install targets : $repo_url"
    err "  existing clone origin: $wiz_conflict"
    err "slug '$repo_slug' collides with another White Castle installation — set a unique REPO_SLUG in $WC_CONFIG and re-run. No changes made."
    exit 1
  fi
  say "  ensuring fetch-only base clone -> $base_clone"
  ensure_base_clone /dev/null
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

  # After the logins (the derivation needs an authenticated agent) and before
  # the clock, so a broken verify story is loud before anything starts ticking.
  say "== verify command (derive when unset, rehearse in both sandboxes) =="
  setup_verify_cmds
  say ""

  say "== AFK labels =="
  create_labels
  say ""

  say "== clock =="
  install_clock
  say ""

  say "== done =="
  if [ "$verify_problems" -gt 0 ]; then
    warn "Setup finished with $verify_problems verification problem(s) (logins and/or the verify command)."
    warn "Fix the items flagged above, then re-run: $0 doctor"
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
  if [ "$WC_CONFIG_OK" -ne 1 ]; then
    warn "  FAIL config missing or unreadable ($WC_CONFIG) — run setup"
    problems=$((problems + 1))
    return 0
  fi
  say "  ok   config present ($WC_CONFIG)"
  dc_missing="$(wc_missing_required_keys)"
  if [ -n "$dc_missing" ]; then
    warn "  FAIL config missing required value(s):$dc_missing"
    problems=$((problems + 1))
  else
    say "  ok   required config values set"
  fi
  # Informational, never a failure: an unpinned verify command degrades to the
  # engine's in-prompt discovery fallback, it does not break ticks.
  if [ -n "${VERIFY_CMDS:-}" ]; then
    say "  ok   verify command pinned: $VERIFY_CMDS"
  else
    say "  note verify command not pinned — ticks tell the agent to discover verification; re-run the wizard to derive and pin one"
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
  say "  repo slug   : $repo_slug"
  say ""

  say "== config =="
  doctor_config
  say ""

  say "== environment =="
  # sbx's own daemon, not a host Docker daemon (sbx does not require Docker
  # Desktop). Mirrors the wizard's check_prereqs readiness probe.
  doctor_check "sbx daemon ready" sbx daemon status
  # Same registry-auth probe as the prereq gate: a green daemon can still be
  # unable to pull sandbox templates (issue #23).
  doctor_check "sbx registry auth ready" sbx_registry_auth_ok
  doctor_check "gh authenticated on host" gh auth status
  say ""

  say "== sandboxes =="
  for phase in implement review; do
    sbx_name="$(sandbox_for "$phase")"
    agent="$(agent_for "$phase")"
    cred="$(wc_agent "$agent" credfile)"
    # Probe with `sbx exec`, not `sbx run --name … --`: the latter hands its
    # command to the sandbox's baked agent CLI as argv, so these checks would
    # FAIL on a healthy install (see login_and_verify).
    doctor_check "$phase sandbox: $agent auth in $sbx_name" \
      sbx exec "$sbx_name" sh -c "test -f $cred"
    doctor_check "$phase sandbox: gh auth in $sbx_name" \
      sbx exec "$sbx_name" gh auth status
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
  $0 wizard     same as no argument (the canonical wizard entry point)
  $0 doctor     re-run every verification read-only and report per-phase
                LOOP_STATUS
  $0 help       show this help

Config is read from \$WC_CONFIG (default: $config_path); the wizard creates it
from config.example on first run.

Environment overrides (mainly for non-interactive / scripted runs):
  WC_ASSUME_YES=1        take every default instead of prompting
  WC_CLOCK=<type>        clock to install: launchd | routine | manual
  WC_CADENCE=<seconds>   launchd trigger interval (default $DEFAULT_CADENCE)
EOF
}

main() {
  # One canonical wizard entry point: the default (no argument) and the explicit
  # `wizard`. The former `setup`/`install` aliases were undocumented and are gone.
  cmd="${1:-wizard}"
  case "$cmd" in
    wizard) wizard ;;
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
