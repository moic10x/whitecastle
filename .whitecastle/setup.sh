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
#      per-phase agents) are collected and validated.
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
#   8. A continuous-integration presence probe: the loop's verification rests on
#      the target repo's own GitHub CI running on pull requests (the review phase
#      gates on the PR's checks), so setup queries the repo's workflows via gh and
#      WARNS — never fails — when it finds none.
#   9. A clock: a launchd plist (cadence asked, 30-minute default) whose program
#      arguments point at this installed engine by absolute path — with printed
#      unload instructions — or, offered as alternatives, Claude Desktop routine
#      instructions or manual-only.
#
# `setup.sh doctor` RE-RUNS every wizard verification without mutating anything —
# config presence/values, the sbx daemon, both sandboxes' agent auth, gh auth in
# each sandbox and on the host, base-clone freshness, the CI-presence probe
# (warn-only, as in the wizard), and the clock — then reports the last LOOP_STATUS
# per phase from the logs.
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
wc_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
target_root="$(cd "$wc_here/.." && pwd)"
engine_path="$wc_here/loop.sh"
example_path="$wc_here/config.example"
config_path="$wc_here/config"

# shellcheck source=.whitecastle/lib.sh
. "$wc_here/lib.sh"
# shellcheck source=.whitecastle/style.sh
. "$wc_here/style.sh"
# shellcheck source=.whitecastle/gum.sh
. "$wc_here/gum.sh"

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

# ask <prompt> <default> [hint]  — prompt for a value, echoing the default when
# there is no one to answer (non-interactive / WC_ASSUME_YES). <hint>, if given,
# prints as dim text on its own line below the prompt — styled mode only (a
# no-op in plain mode, via wc_hint), so the plain prompt shape is unchanged.
#
# gum enhancement (issue #45): once interactivity is established, an
# additionally-available gum (WC_GUM_ON, set by gum.sh — PATH + stdin TTY +
# NO_COLOR unset) upgrades the same prompt to a `gum input` text box with
# <hint> as its placeholder, instead of the read -r line below. Presentation
# only — the prompt/default/hint arguments, and what a blank reply resolves
# to, are identical either way.
ask() {
  ask_prompt="$1"
  ask_default="$2"
  ask_hint="${3:-}"
  if is_interactive; then
    if [ "$WC_GUM_ON" -eq 1 ]; then
      wc_gum_ask "$ask_prompt" "$ask_default" "$ask_hint"
      return 0
    fi
    [ -n "$ask_hint" ] && wc_hint "$ask_hint"
    printf '%s [%s]: ' "$ask_prompt" "$ask_default" >&2
    IFS= read -r ask_reply || ask_reply=""
    if [ -n "$ask_reply" ]; then printf '%s' "$ask_reply"; else printf '%s' "$ask_default"; fi
  else
    printf '%s' "$ask_default"
  fi
}

# ask_choice <prompt> <default> <hint> <option...>  — prompt for one of a
# fixed set of <option...> (today: claude/codex per-phase agents,
# launchd/routine/manual clock type). <hint> may be empty. Non-interactive /
# WC_ASSUME_YES: echoes <default>, same as `ask`. Interactive without gum:
# falls back to the plain `ask` text prompt, <hint> included — restoring the
# pre-#45 dim hint line (byte-identical to pre-#45 behavior) — the option
# list is a hint only in that mode, never enforced, exactly as the free-text
# prompts it replaces were. Interactive with gum available: a `gum choose`
# picker restricted to <option...>, <default> pre-highlighted, <hint> folded
# into the header. Every mode is presentation-only: same prompt/default/hint
# arguments and the same resulting config either way.
ask_choice() {
  ac_prompt="$1"
  ac_default="$2"
  ac_hint="$3"
  shift 3
  if is_interactive && [ "$WC_GUM_ON" -eq 1 ]; then
    wc_gum_choose "$ac_prompt" "$ac_default" "$ac_hint" "$@"
    return 0
  fi
  ask "$ac_prompt" "$ac_default" "$ac_hint"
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
    wc_bad "  " "sbx not found on PATH (install Docker Sandboxes: https://docs.docker.com/ai/sandboxes/)"
    ok=0
  elif ! sbx daemon status >/dev/null 2>&1; then
    wc_bad "  " "sbx daemon not ready (start it with: sbx daemon start)"
    ok=0
  else
    wc_ok "  " "sbx daemon ready"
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
      wc_ok "  " "sbx registry auth (skipped: both loop sandboxes already exist, no create needed)"
    elif sbx_registry_auth_ok; then
      wc_ok "  " "sbx registry auth ready"
    else
      wc_bad "  " "sbx registry auth — 'sbx create' cannot pull docker/sandbox-templates:* (on macOS registry auth uses the keychain credential helper, which needs a logged-in desktop session, not SSH/headless). Diagnose with: sbx diagnose"
      ok=0
    fi
  fi
  if have gh && gh auth status >/dev/null 2>&1; then
    wc_ok "  " "gh authenticated on host"
  else
    wc_bad "  " "gh not authenticated on host (run: gh auth login)"
    ok=0
  fi
  if have git; then wc_ok "  " "git present"; else wc_bad "  " "git not found on PATH"; ok=0; fi
  if have envsubst; then
    wc_ok "  " "envsubst present"
  else
    wc_bad "  " "envsubst not found (macOS: brew install gettext)"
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
# Verification has no key here at all — it is not a setup concern: the prompts
# instruct each tick's agent to discover the target repo's own documented
# verification fresh, so nothing set at install time can go stale.)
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

# preserve_config_value <key> <default>  — echo the value <key> already holds
# (as sourced from the existing $WC_CONFIG by load_config, called before this)
# when non-empty, else <default>. The single round-trip rule for OPTIONAL keys
# the wizard never prompts for (SELF_HOSTED) or only ever seeds silently from
# what was already there (IMPLEMENT_MODEL/REVIEW_MODEL/IMPLEMENT_AGENT_ARGS/
# REVIEW_AGENT_ARGS, issue #42): a re-run must never overwrite a hand-set value
# with a default just because collect_config has no prompt for it (issue #52).
# Deliberately its own function, independent of is_interactive() — unlike
# collect_config, which the hermetic test harness can never enter (WC_ASSUME_YES,
# no tty) — so the round-trip itself stays directly testable by sourcing this
# script and calling it (and write_config) without going through the wizard.
preserve_config_value() {
  pcv_key="$1"
  pcv_default="$2"
  pcv_val="${!pcv_key:-}"
  if [ -n "$pcv_val" ]; then
    printf '%s' "$pcv_val"
  else
    printf '%s' "$pcv_default"
  fi
}

# Every config key the wizard manages — the union of what collect_config prompts
# for and what preserve_config_value round-trips, i.e. exactly the keys
# write_config re-emits. Kept in lockstep with write_config's heredoc so the two
# never drift; warn_discarded_config_keys reads this to decide what a rewrite
# would drop.
WC_MANAGED_KEYS="REPO_SLUG REPO_URL LABEL_PREFIX BRANCH_PREFIX IMPLEMENT_AGENT REVIEW_AGENT IMPLEMENT_MODEL REVIEW_MODEL IMPLEMENT_AGENT_ARGS REVIEW_AGENT_ARGS SELF_HOSTED"

# warn_discarded_config_keys <path>  — a wizard rewrite (write_config) re-emits
# ONLY the keys the wizard manages (WC_MANAGED_KEYS); any other assignment an
# operator hand-added to the existing config is dropped by the rewrite. Issue #52
# offered a warning on discard rather than round-tripping arbitrary unknown keys
# (the safer path — we do not re-emit values we cannot vouch for), so scan the
# existing config for assignment keys the wizard does not manage and warn, naming
# them, BEFORE write_config overwrites the file. A no-op when <path> is absent
# (fresh install) or holds no unmanaged keys. Independent of is_interactive (like
# preserve_config_value) so the discard scan stays directly testable by sourcing
# this script, not only through the interactive rewrite.
warn_discarded_config_keys() {
  wdc_path="$1"
  [ -f "$wdc_path" ] || return 0
  wdc_unknown=""
  # Pull the bare KEY from each `KEY=...` assignment line, skipping comments and
  # blanks; `|| true` keeps a config with no assignment lines from tripping
  # pipefail (grep exits 1 on no match).
  wdc_keys="$(grep -E '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=' "$wdc_path" 2>/dev/null \
    | sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=.*/\1/' || true)"
  while IFS= read -r wdc_key; do
    [ -n "$wdc_key" ] || continue
    case " $WC_MANAGED_KEYS " in
      *" $wdc_key "*) ;;                          # managed — re-emitted, kept
      *) wdc_unknown="$wdc_unknown $wdc_key" ;;   # unmanaged — the rewrite drops it
    esac
  done <<<"$wdc_keys"
  if [ -n "$wdc_unknown" ]; then
    warn "  WARN discarding config key(s) the wizard does not manage:$wdc_unknown"
    warn "       the rewritten $WC_CONFIG keeps only the keys White Castle sets — re-add any you still need by hand."
  fi
}

# Serialize the collected values to $WC_CONFIG (interactive path only). Every
# key here — required or optional — must round-trip: a re-run that rewrites
# the config must never silently drop a value the operator (or a prior
# collect_config) already set (issue #52). The set emitted here is exactly
# WC_MANAGED_KEYS; anything else in an existing config is dropped, and
# warn_discarded_config_keys (called just before this in collect_config) warns.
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
IMPLEMENT_AGENT_ARGS="$IMPLEMENT_AGENT_ARGS"
REVIEW_AGENT_ARGS="$REVIEW_AGENT_ARGS"
SELF_HOSTED="$SELF_HOSTED"
EOF
}

# Interactive collection: prompt for each value, seeded with what config supplied.
# A no-op when non-interactive (WC_ASSUME_YES / no tty), so the values already in
# $WC_CONFIG are used as-is.
collect_config() {
  is_interactive || return 0
  say "  collecting config values (Enter keeps the shown default):"
  REPO_URL="$(ask "    repo URL" "${REPO_URL:-}" "the target repo's clone URL, e.g. https://github.com/org/repo")"
  # Seed the slug default from the URL just entered (slug_from_url — the same
  # single derivation the engine uses in wc_load_config), so leaving it blank
  # yields a per-repo namespace, never the shared literal 'whitecastle' (issue #11).
  REPO_SLUG="$(ask "    repo slug" "${REPO_SLUG:-$(slug_from_url "$REPO_URL")}" "short name used in paths and log directories")"
  LABEL_PREFIX="$(ask "    label prefix" "${LABEL_PREFIX:-}" "label brand, e.g. AFK -> AFK:implement")"
  BRANCH_PREFIX="$(ask "    branch prefix" "${BRANCH_PREFIX:-}" "branch brand, e.g. afk -> afk/42-slug")"
  IMPLEMENT_AGENT="$(ask_choice "    implement agent (claude|codex)" "${IMPLEMENT_AGENT:-claude}" "agent CLI the implement phase runs" claude codex)"
  REVIEW_AGENT="$(ask_choice "    review agent (claude|codex)" "${REVIEW_AGENT:-codex}" "agent CLI the review phase runs" claude codex)"
  # None of these four are prompted for — they are pass-through/advanced knobs
  # (model pins, extra agent argv) an operator sets by hand, so a re-run must
  # preserve whatever was already there instead of defaulting them away.
  IMPLEMENT_MODEL="$(preserve_config_value IMPLEMENT_MODEL "")"
  REVIEW_MODEL="$(preserve_config_value REVIEW_MODEL "")"
  IMPLEMENT_AGENT_ARGS="$(preserve_config_value IMPLEMENT_AGENT_ARGS "")"
  REVIEW_AGENT_ARGS="$(preserve_config_value REVIEW_AGENT_ARGS "")"
  # SELF_HOSTED (issue #52): also never prompted for — only this repo's own
  # self-hosting install should ever set it — and defaults to "false" (matching
  # config.example) exactly when no existing config value was there to preserve.
  SELF_HOSTED="$(preserve_config_value SELF_HOSTED "false")"
  # The rewrite below re-emits only the keys the wizard manages, so warn about
  # any hand-added keys in the existing config it is about to drop (issue #52) —
  # BEFORE write_config overwrites the file that still holds them.
  warn_discarded_config_keys "$WC_CONFIG"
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
    # against the wrong repo; the other defaults (prefixes, agents) are copied
    # through as a useful starting point. (Verification needs no blanking: it
    # has no config knob — agents discover it from the target repo each tick.)
    sed -E 's/^REPO_URL=.*/REPO_URL=""/; s/^REPO_SLUG=.*/REPO_SLUG=""/' \
      "$example_path" >"$WC_CONFIG"
    say "  created $WC_CONFIG from config.example (identity blanked — set REPO_URL and REPO_SLUG)"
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

# sbx_gh_authenticated <sbx_name>  — probe first (issue #63): true when `sbx
# exec <sbx_name> gh auth status` reports the sandbox already authenticated.
# Mirrors the courtesy check_prereqs already extends to registry auth on
# provisioned installs (sbx_sandbox_exists above lets issue #25 skip the
# registry-auth probe entirely once both sandboxes already exist) — here it is
# the interactive `gh auth login` device flow itself that gets skipped once its
# precondition already holds, rather than run unconditionally into a pointless
# ~15-minute poll (twice, once per sandbox) on every re-run of an
# already-provisioned install. Kept as its own function, independent of
# is_interactive(), so — like preserve_config_value/write_config (issue #52) —
# the probe/skip decision stays directly testable by sourcing this script and
# calling it, without a live interactive login the hermetic test harness can
# never enter.
sbx_gh_authenticated() {
  sga_sbx_name="$1"
  sbx exec "$sga_sbx_name" gh auth status >/dev/null 2>&1
}

# Print the login checklist, drop the operator into the sandbox (interactive
# only), then prove the logins from OUTSIDE the sandbox.
#
# `sbx run --name … --` (below) attaches STRAIGHT INTO the agent's own TUI —
# sbx does not spawn a shell (issue #53), so the checklist must say so: `gh
# auth login` cannot be typed inside that TUI, and the way out of it is each
# agent's own exit gesture (`wc_agent … exit_gesture`), never a bare "exit".
# codex in particular can land on an update/menu prompt ("1. Update now / 2.
# Skip … Press enter to continue") on open, where a reflexive Enter silently
# upgrades codex inside the loop sandbox — call that out explicitly.
#
# Issue #61: the warning above is belt-and-suspenders only. The real guard is
# mechanical: wc_agent's selfupdate_guard_argv (lib.sh) supplies extra argv
# (codex: `-c check_for_update_on_startup=false`, verified against the
# installed CLI in docs/cli-shapes.md; claude: none known) passed to the TUI
# attach below, so codex never performs the startup check that surfaces the
# update/menu prompt in the first place — a blind Enter has nothing to hit.
login_and_verify() {
  phase="$1"
  sbx_name="$(sandbox_for "$phase")"
  agent="$(agent_for "$phase")"
  cred="$(wc_agent "$agent" credfile)"
  exit_gesture="$(wc_agent "$agent" exit_gesture)"
  wc_agent "$agent" selfupdate_guard_argv
  # `${#WC_AGENT_ARGV[@]}` (never bare `"${WC_AGENT_ARGV[@]}"`) guards the
  # empty-array case: under `set -u`, bash 3.2 (the macOS system bash) errors
  # on an empty array's `[@]` expansion, which is exactly claude's case here.
  update_guard_argv=()
  if [ "${#WC_AGENT_ARGV[@]}" -gt 0 ]; then
    update_guard_argv=("${WC_AGENT_ARGV[@]}")
  fi

  say ""
  say "  [$phase] sandbox: $sbx_name (agent: $agent)"
  say "    \`sbx run\` attaches straight into the $agent TUI — there is no shell:"
  say "      1. log into $agent  (follow its login flow inside the TUI)"
  say "      2. leave the TUI with $exit_gesture  (not \"exit\" — that is a shell command)"
  warn "    if $agent opens on an update/menu prompt (e.g. \"1. Update now / 2. Skip\"),"
  warn "    do NOT press Enter out of habit — a blind Enter can select \"Update now\" and"
  warn "    upgrade $agent inside the sandbox as a side effect."
  if [ "${#update_guard_argv[@]}" -gt 0 ]; then
    say "    (mechanical guard: $agent is launched with ${update_guard_argv[*]}, which disables its on-open update check — issue #61)"
  fi
  say "    gh auth login is separate and does not run inside that TUI (below)."
  if is_interactive; then
    # The clean way out is each agent's own exit gesture ($exit_gesture, named
    # above); Ctrl+C is only a survival net, never a sanctioned exit. The scoped
    # INT trap below (issue #51) means a reflexive Ctrl+C won't abort setup — a
    # safety note, not an instruction. No "shell": sbx run drops straight into
    # the agent TUI, there is none (issue #53).
    say "    ($exit_gesture is the way out; even a stray Ctrl+C won't abort setup)"
    pause "    Press Enter to open the $sbx_name sandbox..."
    # Scoped INT trap (issue #51): the terminal delivers Ctrl+C to the whole
    # foreground process group, which includes THIS script, not just the
    # attached `sbx run` TUI. A non-interactive bash has no default SIGINT
    # protection around a foreground child, so an un-trapped Ctrl+C killed the
    # wizard mid-step-6 -- after step 2 had already rewritten config. Install a
    # no-op INT handler for the duration of the attach only: bash resets a
    # trapped (non-ignored) signal to its default disposition on exec, so the
    # `sbx run` child still receives and can act on Ctrl+C normally, while
    # this script's own SIGINT is caught by the no-op handler and it survives.
    # (`trap '' INT` would NOT work here: SIG_IGN is inherited across exec on
    # bash 3.2, so the child would ignore Ctrl+C too.) Restore INT to its
    # default disposition immediately after so Ctrl+C keeps working everywhere
    # else in the wizard.
    trap ':' INT
    if [ "${#update_guard_argv[@]}" -gt 0 ]; then
      sbx run --name "$sbx_name" -- "${update_guard_argv[@]}" || warn "    interactive sbx session exited non-zero"
    else
      sbx run --name "$sbx_name" -- || warn "    interactive sbx session exited non-zero"
    fi
    trap - INT
    pause "    Press Enter once you have logged into $agent and left with $exit_gesture..."
    # Probe before running the device flow (issue #63): `sbx exec` allocates no
    # tty, so gh's own "already logged in — reauthenticate?" prompt never fires
    # and an already-authed sandbox would otherwise walk straight into a fresh
    # device flow with no way to decline it.
    if sbx_gh_authenticated "$sbx_name"; then
      say "    gh already authenticated in $sbx_name — skipping gh auth login"
    else
      # sbx run is not an option here either: per the OUTSIDE-verification
      # comment below, `sbx run --name X -- <cmd>` hands <cmd> to the sandbox's
      # BAKED AGENT as argv, so it would run "$agent gh auth login", never gh
      # itself. sbx exec is the only primitive that names gh explicitly; it
      # does not allocate a pty, but gh's device flow (print a URL+code, then
      # poll) never needs one, so the wizard's own inherited stdin/stdout carry
      # it fine. With no tty, gh also skips its host/protocol/auth-method
      # survey entirely and prints the device code directly — the checklist
      # below says that, rather than promising a GitHub.com/device-flow
      # choice screen that sbx exec never actually shows.
      say "    gh auth login (no tty — gh skips its prompts and prints a device code directly):"
      sbx exec "$sbx_name" gh auth login || warn "    gh auth login exited non-zero — verified below"
    fi
  else
    say "    (non-interactive: skipping the interactive TUI login)"
  fi

  # Verify from outside: agent credentials present, and gh authenticated, both
  # inside the sandbox container. Probes MUST use `sbx exec`, not `sbx run`:
  # `sbx run --name X -- <cmd>` hands <cmd> to the sandbox's baked agent CLI as
  # argv (so the check ran the agent, not the probe, and could never pass).
  # `sbx exec` is the non-interactive primitive — it names the command to run
  # explicitly and captures its exit code.
  wc_spin_start "verifying $agent credentials in $sbx_name"
  if sbx exec "$sbx_name" sh -c "test -f $cred" >/dev/null 2>&1; then
    wc_spin_stop
    wc_ok "    " "$agent credentials present in sandbox"
  else
    wc_spin_stop
    wc_bad "    " "$agent not logged in inside $sbx_name"
    verify_problems=$((verify_problems + 1))
  fi
  wc_spin_start "verifying gh auth in $sbx_name"
  if sbx exec "$sbx_name" gh auth status >/dev/null 2>&1; then
    wc_spin_stop
    wc_ok "    " "gh authenticated in sandbox"
  else
    wc_spin_stop
    wc_bad "    " "gh not authenticated inside $sbx_name"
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

# CI-presence probe, shared by the wizard and the doctor. The loop's verification
# now rests entirely on the target repo's own GitHub CI running on pull requests
# — the review phase gates on the PR's check results — so a repo with NO workflows
# leaves the review phase with no test signal. That is worth surfacing loudly, but
# it is never a failure: the loop still functions (it just reviews without CI), so
# neither caller counts this into its problem tally. Query the repo's workflows via
# gh; the set +e window plus `|| true` keep an API failure (network, auth, a repo
# gh cannot see) from tripping set -e — a probe we cannot complete warns exactly
# like an empty result. repo_nwo_from_url gives the owner/name gh --api needs.
check_ci_workflows() {
  ccw_nwo="$(repo_nwo_from_url "$repo_url")"
  set +e
  ccw_paths="$(gh api "repos/$ccw_nwo/actions/workflows" --jq '.workflows[].path' 2>/dev/null)"
  ccw_rc=$?
  set -e
  if [ "$ccw_rc" -eq 0 ] && [ -n "$ccw_paths" ]; then
    ccw_count="$(printf '%s\n' "$ccw_paths" | grep -c .)"
    say "  ok   $ccw_count workflow(s) run on $ccw_nwo — GitHub CI can verify PRs"
  else
    warn "  WARN no GitHub CI workflows found for $ccw_nwo — White Castle's verification relies on GitHub CI, so the review phase will have no test signal until this repo adds a workflow that runs on pull requests. Not a failure; the loop still runs."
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
  clock="${WC_CLOCK:-$(ask_choice "Clock type [launchd/routine/manual]" launchd "" launchd routine manual)}"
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

# Total wizard stages the step indicator counts against (issue #44): prereqs,
# config, coding standards, filesystem layout, sandboxes, logins, labels, clock.
# The final "done" summary is a closing banner, not a numbered stage.
WC_WIZARD_STEPS=9

wizard() {
  verify_problems=0
  say "White Castle setup"
  say "  target repo : $target_root"
  say "  engine      : $engine_path"
  say ""

  wc_section 1 "$WC_WIZARD_STEPS" "prerequisites (nothing is changed until these pass)"
  if ! check_prereqs; then
    err "prerequisites failed — fix the items above and re-run. No changes made."
    exit 1
  fi
  say ""

  # Config is created + validated before any state is built, so the plist's
  # WC_CONFIG path exists by the time the clock is installed and a blank required
  # value stops the wizard before it clones, creates sandboxes, or loads a clock.
  wc_section 2 "$WC_WIZARD_STEPS" "config"
  ensure_config
  say "  repo slug   : $repo_slug"
  say ""

  wc_section 3 "$WC_WIZARD_STEPS" "coding standards"
  handle_coding_standards
  say ""

  wc_section 4 "$WC_WIZARD_STEPS" "filesystem layout"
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
  wc_spin_start "cloning/fetching base repo"
  ensure_base_clone /dev/null
  wc_spin_stop
  ensure_tick_path implement
  ensure_tick_path review
  say ""

  wc_section 5 "$WC_WIZARD_STEPS" "loop sandboxes"
  create_sandbox implement
  create_sandbox review
  say ""

  wc_section 6 "$WC_WIZARD_STEPS" "interactive logins (irreducible: subscriptions, not API keys)"
  login_and_verify implement
  login_and_verify review
  say ""

  wc_section 7 "$WC_WIZARD_STEPS" "AFK labels"
  create_labels
  say ""

  wc_section 8 "$WC_WIZARD_STEPS" "continuous integration"
  check_ci_workflows
  say ""

  wc_section 9 "$WC_WIZARD_STEPS" "clock"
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
    # Configured extra agent argv (issue #42) is read-only info, not a pass/fail
    # check: echo it whenever non-empty so a typo in IMPLEMENT_AGENT_ARGS /
    # REVIEW_AGENT_ARGS is visible to the operator before the next tick.
    extra_args="$(agent_args_for "$phase")"
    if [ -n "$extra_args" ]; then
      say "  note $phase extra agent args: $extra_args"
    fi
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

  # Same warn-only CI-presence probe as the wizard. Deliberately NOT run through
  # doctor_check: a repo with no CI is a warning to the operator, not a health
  # failure of the loop machinery, so it must not tick $problems or change
  # doctor's exit code.
  say "== continuous integration =="
  check_ci_workflows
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

# Only invoke the dispatcher when this script is EXECUTED, not sourced (issue
# #52) — lets a test `. ` this installed script (after WC_CONFIG etc. are set
# up by the harness) to call functions like preserve_config_value/write_config
# directly, without main's wizard/doctor running as a side effect of sourcing.
# `bash setup.sh ...`, the only supported invocation, is unaffected: $0 and
# BASH_SOURCE[0] are the same path in that case, so main still runs exactly as
# before.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
