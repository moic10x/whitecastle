#!/usr/bin/env bash
#
# Setup wizard + doctor tests (issue #6). Black-box: setup.sh runs as a child
# process in the hermetic world. The payload is installed into a throwaway target
# repo so setup.sh resolves the target root and engine path from its own
# location. Prereqs, sandbox/label/plist command sequences, and doctor's read-only
# re-verification are all asserted via the stub journal, the files left behind, and
# stdout — never internals. Interactive prompts collapse to defaults (WC_ASSUME_YES)
# so nothing blocks and no real environment change ever happens.
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/harness.sh
. "$DIR/lib/harness.sh"
# shellcheck source=tests/lib/assert.sh
. "$DIR/lib/assert.sh"
# shellcheck source=tests/lib/framework.sh
. "$DIR/lib/framework.sh"

# logdir, tickpath (harness.sh), assert_dir_exists and assert_no_dir (assert.sh)
# are shared. These derived-name helpers are setup-local. Config uses
# REPO_SLUG=testrepo, so all names follow from it.
base_clone() { echo "$HOME/loops/testrepo-base"; }
sandbox() { echo "testrepo-afk-$1"; }
plist() { echo "$HOME/Library/LaunchAgents/com.whitecastle.testrepo.plist"; }

# Install the payload and point REPO_URL at a real git fixture. Prints setup.sh.
install_with_fixture() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  wc_install_payload
}

# --- prereqs: any failure stops before any state is created ------------------

# The prereq gate is on sbx's OWN daemon (Docker Sandboxes), NOT a host Docker
# daemon: sbx does not require Docker Desktop. When the sbx readiness probe fails,
# the wizard stops before building any state, with an sbx-specific remedy — and
# never the old "start Docker Desktop" message.
tc_prereq_sbx_daemon_down_stops_before_mutations() {
  wc_stub_exit sbx 1
  setup="$(install_with_fixture)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "failed prereqs must exit non-zero"
  assert_contains "$out" "sbx daemon" "reports the sbx daemon check by name"
  assert_contains "$out" "sbx daemon start" "gives an sbx-specific remedy"
  assert_not_contains "$out" "Docker Desktop" "no wrong-daemon remedy"
  assert_no_dir "$(base_clone)" "no base clone before prereqs pass"
  assert_no_dir "$(tickpath implement)" "no tick path before prereqs pass"
  assert_not_contains "$(wc_journal)" "sbx create" "no sandbox before prereqs pass"
  assert_not_contains "$(wc_journal)" "gh label create" "no labels before prereqs pass"
  [ ! -f "$(plist)" ] || wc_fail "no clock installed before prereqs pass"
}

# Prereqs pass with sbx present and its daemon healthy — no host Docker daemon and
# no `docker` binary are consulted at all. The readiness probe journalled is the
# sbx daemon check, never `docker info`, and the wizard proceeds to build state.
tc_prereq_passes_without_docker() {
  setup="$(install_with_fixture)"
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  assert_contains "$out" "sbx daemon ready" "reports the sbx daemon readiness check"
  assert_not_contains "$out" "docker" "prereqs never mention docker"
  j="$(wc_journal)"
  assert_contains "$j" "sbx daemon status" "probes the sbx daemon"
  assert_not_contains "$j" "docker info" "never probes a host Docker daemon"
  assert_dir_exists "$(base_clone)/.git" "prereqs passed and the wizard built state"
}

# A healthy sbx daemon is necessary but NOT sufficient (issue #23): `sbx create`
# must pull docker/sandbox-templates:* from the registry, and on macOS registry
# auth goes through the keychain credential helper, unreachable from a
# non-interactive/SSH session. `sbx daemon status` stays green while the pull is
# doomed; `sbx diagnose` surfaces it as an Authentication warning. The prereq
# gate runs that diagnose probe and must stop BEFORE any state is built.
tc_prereq_registry_auth_wall_stops_before_mutations() {
  # Daemon status still exits 0; diagnose reports the keychain/registry auth wall.
  printf 'Daemon: running\nAuthentication: WARNING - cannot pull docker/sandbox-templates: credential helper unavailable (cannot prompt the user for password)\n' | wc_stub_stdout sbx
  setup="$(install_with_fixture)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "a registry-auth wall must stop the wizard before mutations"
  assert_contains "$(wc_journal)" "sbx diagnose" "prereqs run the sbx diagnose auth probe"
  assert_contains "$out" "registry auth" "reports the registry-auth failure by name"
  assert_no_dir "$(base_clone)" "no base clone when registry auth fails"
  assert_no_dir "$(tickpath implement)" "no tick path when registry auth fails"
  assert_not_contains "$(wc_journal)" "sbx create" "no sandbox when registry auth fails"
  assert_not_contains "$(wc_journal)" "gh label create" "no labels when registry auth fails"
  [ ! -f "$(plist)" ] || wc_fail "no clock when registry auth fails"
}

# Regression (issue #23 hardening): the diagnose warning may SPLIT across lines —
# an "Authentication" header with the detail (and all the problem words) on the
# next line. A same-line-only match would falsely pass this doomed install; the
# probe must catch problem words within a bounded window after an auth-keyword
# line and still stop the wizard before any state is built.
tc_prereq_registry_auth_wall_multiline_warning_stops() {
  # Header line mentions auth with no problem word; detail line carries the
  # problem words with no auth token. No single line pairs the two.
  printf 'Daemon: running\nAuthentication\n  WARNING: credential helper unavailable (cannot prompt the user for password)\n' | wc_stub_stdout sbx
  setup="$(install_with_fixture)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "a multi-line auth warning must stop the wizard before mutations"
  assert_contains "$(wc_journal)" "sbx diagnose" "prereqs run the sbx diagnose auth probe"
  assert_contains "$out" "registry auth" "reports the registry-auth failure by name"
  assert_no_dir "$(base_clone)" "no base clone when registry auth fails"
  assert_not_contains "$(wc_journal)" "sbx create" "no sandbox when registry auth fails"
  assert_not_contains "$(wc_journal)" "gh label create" "no labels when registry auth fails"
  [ ! -f "$(plist)" ] || wc_fail "no clock when registry auth fails"
}

# Issue #25: the registry-auth probe must be SCOPED to when a create is
# actually needed. When both phase sandboxes already exist, create_sandbox will
# take its reuse path for each and never call `sbx create` — so a registry pull
# that will never be attempted cannot be a real prereq failure. `sbx ls` (the
# same reuse check create_sandbox itself uses) reports both names present; the
# wizard must skip the diagnose probe entirely and proceed all the way to the
# clock, even though `sbx diagnose` still warns.
tc_prereq_registry_auth_wall_skipped_when_both_sandboxes_exist() {
  setup="$(install_with_fixture)"
  # `sbx ls` lists both loop sandboxes by name (sub-keyed, so it does not
  # inherit the tool-wide Authentication warning stubbed below).
  printf '%s\n%s\n' "$(sandbox implement)" "$(sandbox review)" | wc_stub_stdout_sub sbx ls
  # Every OTHER sbx subcommand (daemon status, diagnose) reports the registry
  # auth wall via the tool-wide stub.
  printf 'Daemon: running\nAuthentication: WARNING - cannot pull docker/sandbox-templates: credential helper unavailable (cannot prompt the user for password)\n' | wc_stub_stdout sbx

  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"

  j="$(wc_journal)"
  assert_not_contains "$j" "sbx diagnose" "no create is needed, so the auth probe must not even run"
  assert_not_contains "$j" "sbx create" "both sandboxes already exist; nothing is created"
  assert_contains "$out" "sbx registry auth" "still reports the registry-auth line, just not as a failure"
  assert_not_contains "$out" "FAIL sbx registry auth" "must not be reported as a FAIL"
  # The wizard proceeds all the way past prereqs to the clock, unblocked.
  assert_file_exists "$(plist)" "an already-provisioned install reaches the clock despite the auth warning"
}

tc_prereq_gh_unauth_stops_before_mutations() {
  wc_stub_exit gh 1
  setup="$(install_with_fixture)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "gh unauth must stop the wizard"
  assert_contains "$out" "gh not authenticated on host"
  assert_not_contains "$(wc_journal)" "gh label create" "must not reach label creation"
  assert_not_contains "$(wc_journal)" "sbx create" "must not reach sandbox creation"
  assert_no_dir "$(base_clone)" "must not clone before prereqs pass"
}

tc_prereq_empty_repo_url_stops() {
  # Explicitly blank REPO_URL (the default config carries a placeholder); install
  # without a fixture so validation is what stops the wizard.
  wc_set_config REPO_URL ""
  setup="$(wc_install_payload)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "empty REPO_URL must stop the wizard"
  assert_contains "$out" "REPO_URL is empty"
  assert_not_contains "$(wc_journal)" "sbx create"
}

# --- happy path: full layout / sandbox / label / clock sequence --------------

tc_wizard_creates_base_and_tick_paths() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  setup="$(wc_install_payload)"
  WC_ASSUME_YES=1 bash "$setup" >/dev/null 2>&1

  assert_dir_exists "$(base_clone)/.git" "fetch-only base clone created"
  assert_dir_exists "$(tickpath implement)/.git" "implement tick path created"
  assert_dir_exists "$(tickpath review)/.git" "review tick path created"
  # Tick paths re-point origin at the real repo, not the base clone.
  assert_eq "$(git -C "$(tickpath implement)" remote get-url origin)" "$url" "implement origin"
  assert_eq "$(git -C "$(tickpath review)" remote get-url origin)" "$url" "review origin"
}

tc_wizard_creates_two_phase_named_sandboxes_at_tick_paths() {
  setup="$(install_with_fixture)"
  WC_ASSUME_YES=1 bash "$setup" >/dev/null 2>&1
  j="$(wc_journal)"
  # Distinct, phase-named sandboxes; each bound to its tick path with its agent.
  assert_contains "$j" "sbx create --name testrepo-afk-implement claude $(tickpath implement)"
  assert_contains "$j" "sbx create --name testrepo-afk-review codex $(tickpath review)"
}

# A hard `sbx create` failure (e.g. a registry-auth error pulling the template)
# must NOT be masked as "sandbox may already exist" (issue #22). `sbx ls` shows
# the name absent, so the failure is real: surface sbx's stderr and STOP the
# wizard before the login step — a login against a non-existent sandbox is
# meaningless. No sandbox, so no logins, labels, or clock get installed.
tc_wizard_hard_sbx_create_failure_stops_before_login() {
  setup="$(install_with_fixture)"
  # `sbx daemon status` and `sbx ls` stay healthy (so prereqs pass and the name
  # reads as absent); only `sbx create` fails, emitting the real registry error.
  printf 'ERROR: encode registry auth: registry credentials for "docker/sandbox-templates:codex-docker": cannot prompt the user for password\n' \
    | wc_stub_stdout_sub sbx create
  wc_stub_exit_sub sbx create 1

  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  rc=$?
  set -e

  [ "$rc" -ne 0 ] || wc_fail "a hard sbx create failure must stop the wizard"
  # sbx's own stderr is surfaced, not swallowed.
  assert_contains "$out" "registry credentials" "surfaces sbx's real error"
  assert_contains "$out" "sbx create failed" "names the create failure as fatal"
  assert_not_contains "$out" "may already exist" "never masks the failure as already-exists"
  # Checked `sbx ls` first, then attempted the create.
  j="$(wc_journal)"
  assert_contains "$j" "sbx ls" "checks for an existing sandbox first"
  assert_contains "$j" "sbx create --name testrepo-afk-implement" "attempted the create"
  # Stopped before the login step and everything after it.
  assert_not_contains "$j" "sbx run --name testrepo-afk-implement --" "no login shell/verify after a failed create"
  assert_not_contains "$j" "gh label create" "no labels after a failed create"
  assert_not_contains "$j" "launchctl load" "no clock after a failed create"
  [ ! -f "$(plist)" ] || wc_fail "no clock installed after a failed create"
}

# A sandbox that already exists is a clean reuse, not an error: `sbx ls` reports
# the name, so the wizard skips `sbx create` entirely and proceeds (issue #22).
tc_wizard_existing_sandbox_is_reused_not_recreated() {
  setup="$(install_with_fixture)"
  # `sbx ls` lists both loop sandboxes by name.
  printf '%s\n%s\n' "$(sandbox implement)" "$(sandbox review)" | wc_stub_stdout_sub sbx ls

  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"

  j="$(wc_journal)"
  assert_contains "$j" "sbx ls" "checks for an existing sandbox"
  assert_contains "$out" "exists (reusing)" "reports the reuse as a positive ok path"
  # Reuse is not a failure — the wizard proceeds all the way to the clock.
  assert_file_exists "$(plist)" "existing sandboxes let the wizard reach the clock"
  # LAST assertion must discriminate: the framework runs each tc_* as the tail of
  # an `if out="$(... )"`, which disables set -e inside, so only the final command
  # decides pass/fail. `assert_file_exists "$(plist)"` above is true on main too
  # (main proceeds to the clock), so it cannot guard the reuse path. This does:
  # main always calls `sbx create`, so this line fails there and passes here.
  assert_not_contains "$j" "sbx create" "an existing sandbox is reused, never re-created"
}

tc_wizard_verifies_agent_and_gh_auth_from_outside() {
  setup="$(install_with_fixture)"
  WC_ASSUME_YES=1 bash "$setup" >/dev/null 2>&1
  j="$(wc_journal)"
  # Probes run VIA `sbx exec`, never `sbx run --name … --` (issue #17): the
  # `-- <cmd>` form hands <cmd> to the sandbox's baked agent as argv, so the
  # check runs the agent instead of the probe and can never pass. `sbx exec`
  # names the command to execute explicitly.
  assert_not_contains "$j" "sbx run" "probes must not use sbx run (runs the baked agent)"
  # Agent auth is proven by probing each agent's credential file inside its box.
  assert_contains "$j" "sbx exec testrepo-afk-implement sh -c" "implement cred probe via sbx exec"
  assert_contains "$j" ".claude/.credentials.json" "implement (claude) cred probe"
  assert_contains "$j" ".codex/auth.json" "review (codex) cred probe"
  # gh auth is proven inside each sandbox too, also via sbx exec.
  assert_contains "$j" "sbx exec testrepo-afk-implement gh auth status"
  assert_contains "$j" "sbx exec testrepo-afk-review gh auth status"
}

tc_wizard_creates_three_afk_labels() {
  setup="$(install_with_fixture)"
  WC_ASSUME_YES=1 bash "$setup" >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "gh label create AFK:implement"
  assert_contains "$j" "gh label create AFK:review"
  assert_contains "$j" "gh label create AFK:blocked"
}

tc_wizard_installs_launchd_clock_pointing_at_engine() {
  setup="$(install_with_fixture)"
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  p="$(plist)"
  assert_file_exists "$p"
  content="$(cat "$p")"
  assert_contains "$content" "com.whitecastle.testrepo" "repo-namespaced label"
  assert_contains "$content" "<integer>1800</integer>" "30-minute default cadence"
  # Program arguments point at the installed engine by absolute path.
  assert_contains "$content" "/target/.whitecastle/loop.sh" "engine absolute path"
  # The clock is loaded via launchctl, and unload instructions are printed.
  assert_journal_contains "launchctl load $p"
  assert_contains "$out" "launchctl unload $p" "prints unload instructions"
}

# launchd fires user agents with a bare system PATH, so the plist must bake the
# operator's PATH — the same one the wizard's prereq checks saw — or every
# scheduled tick BLOCKs with gh/sbx/envsubst exit 127 (issue #18).
tc_wizard_launchd_clock_bakes_operator_path() {
  setup="$(install_with_fixture)"
  # Append a sentinel dir so the stubs still shadow gh/sbx/launchctl during the
  # wizard run, while proving the wizard copies the live PATH into the plist.
  WC_ASSUME_YES=1 PATH="$PATH:/opt/wc-sentinel/bin" bash "$setup" >/dev/null 2>&1
  content="$(cat "$(plist)")"
  assert_contains "$content" "<key>PATH</key>" "plist declares a PATH env var"
  assert_contains "$content" "/opt/wc-sentinel/bin" "plist bakes the operator's PATH"
}

tc_wizard_clock_cadence_is_configurable() {
  setup="$(install_with_fixture)"
  WC_ASSUME_YES=1 WC_CADENCE=600 bash "$setup" >/dev/null 2>&1
  assert_contains "$(cat "$(plist)")" "<integer>600</integer>" "cadence honoured"
}

tc_wizard_manual_clock_installs_no_plist() {
  setup="$(install_with_fixture)"
  out="$(WC_ASSUME_YES=1 WC_CLOCK=manual bash "$setup" 2>&1)"
  [ ! -f "$(plist)" ] || wc_fail "manual clock must not write a plist"
  assert_not_contains "$(wc_journal)" "launchctl load" "manual clock must not load launchd"
  assert_contains "$out" "Manual only"
}

tc_wizard_routine_clock_prints_desktop_instructions() {
  setup="$(install_with_fixture)"
  out="$(WC_ASSUME_YES=1 WC_CLOCK=routine bash "$setup" 2>&1)"
  [ ! -f "$(plist)" ] || wc_fail "routine clock must not write a plist"
  assert_not_contains "$(wc_journal)" "launchctl load"
  assert_contains "$out" "Claude Desktop routine"
}

# --- coding standards: flag redundancy, never create ------------------------

tc_wizard_creates_no_root_standards_placeholder() {
  setup="$(install_with_fixture)"
  target="$(cd "$(dirname "$setup")/.." && pwd)"
  WC_ASSUME_YES=1 bash "$setup" >/dev/null 2>&1
  [ ! -f "$target/CODING_STANDARDS.md" ] || wc_fail "wizard must not create a root CODING_STANDARDS.md placeholder"
}

tc_wizard_flags_preexisting_standards_and_leaves_it_unchanged() {
  setup="$(install_with_fixture)"
  target="$(cd "$(dirname "$setup")/.." && pwd)"
  printf 'MY OWN STANDARDS — do not touch\n' >"$target/CODING_STANDARDS.md"
  before="$(cat "$target/CODING_STANDARDS.md")"

  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"

  assert_contains "$out" "redundan" "pre-existing standards flagged"
  assert_eq "$(cat "$target/CODING_STANDARDS.md")" "$before" "standards content left byte-for-byte"
}

# --- doctor: read-only re-verification + LOOP_STATUS report -------------------

# Seed just enough real state for a healthy doctor: a base clone (real git) and
# one log per phase carrying a LOOP_STATUS line.
seed_doctor_state() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  mkdir -p "$HOME/loops"
  git clone -q "$url" "$(base_clone)"
  mkdir -p "$(logdir)"
  printf 'tick\nLOOP_STATUS: DONE — implemented #5\n' >"$(logdir)/20260101-120000-implement.log"
  printf 'tick\nLOOP_STATUS: CLEAN — nothing to change\n' >"$(logdir)/20260101-120500-review.log"
  wc_install_payload
}

tc_doctor_is_read_only_and_reports_last_status() {
  setup="$(seed_doctor_state)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" doctor 2>&1)"
  rc=$?
  set -e
  assert_eq "$rc" "0" "healthy doctor exits 0"

  # Re-runs the wizard verifications, read-only.
  j="$(wc_journal)"
  assert_contains "$j" "sbx daemon status" "checks the sbx daemon"
  assert_not_contains "$j" "docker info" "never probes a host Docker daemon"
  assert_contains "$j" "gh auth status" "checks host gh auth"
  # Sandbox probes go through `sbx exec`, never `sbx run --name … --` (issue #17).
  assert_not_contains "$j" "sbx run" "doctor probes must not use sbx run (runs the baked agent)"
  assert_contains "$j" "sbx exec testrepo-afk-implement gh auth status" "checks gh in sandbox via sbx exec"
  assert_contains "$j" ".codex/auth.json" "checks review agent auth"
  assert_contains "$j" "launchctl list com.whitecastle.testrepo" "checks clock loaded"

  # Mutates nothing.
  assert_not_contains "$j" "sbx create" "doctor must not create sandboxes"
  assert_not_contains "$j" "gh label create" "doctor must not create labels"
  assert_not_contains "$j" "launchctl load" "doctor must not load a clock"
  assert_not_contains "$j" "launchctl unload" "doctor must not unload a clock"

  # Reports the last LOOP_STATUS per phase.
  assert_contains "$out" "LOOP_STATUS: DONE" "implement status reported"
  assert_contains "$out" "LOOP_STATUS: CLEAN" "review status reported"
}

tc_doctor_fails_when_sbx_daemon_down() {
  wc_stub_exit sbx 1
  setup="$(seed_doctor_state)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" doctor 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "doctor must fail when a check fails"
  assert_contains "$out" "sbx daemon ready" "reports the failing sbx daemon check"
  assert_not_contains "$out" "Docker Desktop" "no wrong-daemon remedy"
  assert_contains "$out" "problem" "summarises problems"
}

# Doctor runs the same registry-auth probe as the prereq gate (issue #23): the
# daemon can be green while `sbx create` is doomed by a keychain/registry auth
# wall, so doctor probes `sbx diagnose` and fails (read-only) when it warns.
tc_doctor_fails_when_registry_auth_wall() {
  printf 'Authentication: WARNING - cannot pull docker/sandbox-templates: cannot prompt the user for password\n' | wc_stub_stdout sbx
  setup="$(seed_doctor_state)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" doctor 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "doctor must fail on a registry-auth wall"
  assert_contains "$(wc_journal)" "sbx diagnose" "doctor runs the sbx diagnose auth probe"
  assert_contains "$out" "registry auth" "doctor reports the failing registry-auth check"
  assert_not_contains "$(wc_journal)" "sbx create" "doctor mutates nothing"
  assert_not_contains "$(wc_journal)" "gh label create" "doctor mutates nothing"
}

tc_doctor_reports_no_ticks_when_logs_absent() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  mkdir -p "$HOME/loops"
  git clone -q "$url" "$(base_clone)"
  setup="$(wc_install_payload)"
  out="$(WC_ASSUME_YES=1 bash "$setup" doctor 2>&1 || true)"
  assert_contains "$out" "no ticks logged yet"
}

# --- config lifecycle: created from example, validated, before clock (issue #7) -

# Give the installed payload a hermetic config.example (fixture URL + testrepo
# values) carrying a sentinel, so a fresh-config run proceeds without touching a
# real remote and we can prove the created config is a copy of config.example.
install_with_hermetic_example() {
  url="$(wc_make_fixture_repo target)"
  setup="$(wc_install_payload)"
  target="$(cd "$(dirname "$setup")/.." && pwd)"
  cat >"$target/.whitecastle/config.example" <<EOF
REPO_SLUG="testrepo"
REPO_URL="$url"
LABEL_PREFIX="AFK"
BRANCH_PREFIX="afk"
IMPLEMENT_AGENT="claude"
REVIEW_AGENT="codex"
IMPLEMENT_MODEL=""
REVIEW_MODEL=""
VERIFY_CMDS="run-the-verify-suite"
# SENTINEL-FROM-EXAMPLE
EOF
  printf '%s' "$setup"
}

# A fresh install (config absent) creates the config from config.example before
# any state (the create precedes validation, which then stops the run).
tc_wizard_creates_config_from_example_when_missing() {
  setup="$(install_with_hermetic_example)"
  cfg="$HOME/fresh-config"
  [ ! -f "$cfg" ] || wc_fail "precondition: config must not exist yet"
  # Identity is blanked in the created copy, so the run stops at validation;
  # the config file is still created (that is the point here).
  WC_CONFIG="$cfg" WC_ASSUME_YES=1 WC_CLOCK=manual bash "$setup" >/dev/null 2>&1 || true
  assert_file_exists "$cfg"
  assert_contains "$(cat "$cfg")" "SENTINEL-FROM-EXAMPLE" "config created from config.example"
}

# A non-interactive fresh install must NOT silently proceed against config.example's
# shipped customer-#1 identity: creating the config from config.example blanks
# REPO_URL/REPO_SLUG, so validation stops the wizard before any mutation (no
# clone, sandbox, labels, or clock).
tc_wizard_fresh_install_from_example_stops_before_mutation() {
  setup="$(install_with_hermetic_example)"   # config.example carries a real REPO_URL
  cfg="$HOME/fresh-config"
  [ ! -f "$cfg" ] || wc_fail "precondition: config must not exist yet"
  set +e
  out="$(WC_CONFIG="$cfg" WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "a fresh non-interactive install must stop at validation"
  assert_file_exists "$cfg"
  assert_contains "$(cat "$cfg")" 'REPO_URL=""' "created config blanks REPO_URL"
  # VERIFY_CMDS is blanked alongside identity: the example ships the target repo's
  # Python toolchain, which must never leak into another repo's install — a
  # blank value is what triggers the wizard's autonomous derivation instead.
  assert_contains "$(cat "$cfg")" 'VERIFY_CMDS=""' "created config blanks the example's verify command"
  assert_contains "$out" "REPO_URL is empty" "stops at REPO_URL validation"
  assert_not_contains "$(wc_journal)" "gh issue list" "no queue query before validation"
  assert_not_contains "$(wc_journal)" "sbx create" "no sandbox before validation"
  assert_not_contains "$(wc_journal)" "gh label create" "no labels before validation"
  assert_not_contains "$(wc_journal)" "launchctl load" "no clock before validation"
  assert_no_dir "$(base_clone)" "no base clone before validation"
  assert_no_dir "$(tickpath implement)" "no tick path before validation"
  [ ! -f "$(plist)" ] || wc_fail "no clock installed before validation"
}

# Config is created before the clock: when the wizard reaches the clock, the
# plist's WC_CONFIG points at a file that already exists. A pre-existing valid
# config (fixture identity) lets the run proceed all the way to the clock.
tc_wizard_creates_config_before_clock() {
  setup="$(install_with_fixture)"   # valid config already present at $WC_CONFIG
  WC_ASSUME_YES=1 bash "$setup" >/dev/null 2>&1
  p="$(plist)"
  assert_file_exists "$p"
  assert_contains "$(cat "$p")" "$WC_CONFIG" "plist WC_CONFIG points at the config"
  assert_file_exists "$WC_CONFIG"
}

# A blank REQUIRED value (not just REPO_URL) stops the wizard before any mutation.
# (VERIFY_CMDS is deliberately NOT such a value: blank means the wizard derives
# it autonomously — covered by the verify-command tests below.)
tc_wizard_blank_required_value_stops_before_mutation() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  wc_set_config LABEL_PREFIX ""
  setup="$(wc_install_payload)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "a blank required value must stop the wizard"
  assert_contains "$out" "LABEL_PREFIX" "names the missing value"
  assert_not_contains "$(wc_journal)" "sbx create" "no sandbox before config validates"
  assert_no_dir "$(base_clone)" "no clone before config validates"
}

# Doctor flags a missing config (read-only) and fails.
tc_doctor_flags_missing_config() {
  setup="$(wc_install_payload)"
  set +e
  out="$(WC_CONFIG="$HOME/absent" WC_ASSUME_YES=1 bash "$setup" doctor 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "doctor must fail when config is missing"
  assert_contains "$out" "config missing or unreadable" "reports the config problem"
  assert_not_contains "$(wc_journal)" "gh label create" "doctor must not mutate"
}

# Doctor flags a blank required config value (read-only) and fails.
tc_doctor_flags_blank_required_config_value() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  wc_set_config LABEL_PREFIX ""
  mkdir -p "$HOME/loops"
  git clone -q "$url" "$(base_clone)"
  setup="$(wc_install_payload)"
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" doctor 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "doctor must fail on a blank required config value"
  assert_contains "$out" "LABEL_PREFIX" "names the blank value"
}

# An unpinned verify command is NOT a doctor failure: the engine's render
# fallback keeps ticks working (in-prompt discovery), so doctor only notes it.
tc_doctor_notes_unpinned_verify_cmds_without_failing() {
  setup="$(seed_doctor_state)"
  wc_set_config VERIFY_CMDS ""
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" doctor 2>&1)"
  rc=$?
  set -e
  assert_eq "$rc" "0" "an unpinned verify command alone must not fail doctor"
  assert_contains "$out" "verify command not pinned" "doctor notes the unpinned command"
}

# --- verify command: rehearsed always, derived when blank, pinned on green ----

# A configured VERIFY_CMDS is not taken on faith: the wizard rehearses it inside
# BOTH phase sandboxes (`sbx exec <sbx> sh -c "cd <tick> && <cmds>"`) so a
# toolchain the sandbox image lacks fails loudly at setup, not as an endless
# string of BLOCKED tick logs. No derivation agent runs when a command is
# already configured.
tc_wizard_rehearses_configured_verify_cmds_in_both_sandboxes() {
  setup="$(install_with_fixture)"
  WC_ASSUME_YES=1 bash "$setup" >/dev/null 2>&1
  j="$(wc_journal)"
  rehearsals="$(printf '%s\n' "$j" | grep 'run-the-verify-suite')"
  assert_not_contains "$j" "claude -p" "no derivation agent when a command is already configured"
  assert_contains "$rehearsals" "loops/testrepo-implement" "rehearsal runs in the tick clone"
  assert_contains "$rehearsals" "sbx exec testrepo-afk-implement sh -c" "rehearsed in the implement sandbox"
  # LAST assertion discriminates (the framework's if-capture disables set -e, so
  # only the final command decides): main never rehearses, so this fails there.
  assert_contains "$rehearsals" "sbx exec testrepo-afk-review sh -c" "rehearsed in the review sandbox"
}

# When the config pins no VERIFY_CMDS, the wizard derives one autonomously: the
# implement phase's agent, headless in its own sandbox against the fresh tick
# clone, reads the target repo's own docs/manifests and answers on a WC_VERIFY:
# marker line (the language-agnostic model — the payload never hardcodes any
# stack's toolchain and no operator hand-writes one). The candidate is rehearsed
# in both sandboxes and pinned into the config only after a green run.
tc_wizard_derives_verify_cmds_when_blank_and_pins_after_green_rehearsal() {
  wc_set_config VERIFY_CMDS ""
  setup="$(install_with_fixture)"
  printf 'I inspected the manifests.\nWC_VERIFY: make check\n' | wc_stub_stdout_sub sbx exec
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  j="$(wc_journal)"
  assert_contains "$j" "sbx exec testrepo-afk-implement claude -p" "derivation runs the implement agent headless in its sandbox"
  assert_contains "$out" "make check" "reports the derived candidate"
  rehearsals="$(printf '%s\n' "$j" | grep 'sh -c' | grep make)"
  assert_contains "$rehearsals" "testrepo-afk-implement" "candidate rehearsed in the implement sandbox"
  assert_contains "$rehearsals" "testrepo-afk-review" "candidate rehearsed in the review sandbox"
  assert_contains "$(cat "$WC_CONFIG")" 'VERIFY_CMDS="make check"' "green rehearsal pins the command into the config"
}

# Derivation is best-effort: a transcript with no WC_VERIFY answer warns, pins
# nothing, and lets the wizard finish — the engine's render fallback keeps ticks
# working by telling the agent to discover verification itself.
tc_wizard_derivation_failure_warns_pins_nothing_and_continues() {
  wc_set_config VERIFY_CMDS ""
  setup="$(install_with_fixture)"
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  assert_file_exists "$(plist)" "a failed derivation still reaches the clock"
  assert_not_contains "$out" "pinned VERIFY_CMDS" "nothing is pinned"
  assert_contains "$out" "problem" "tallied as a verification problem"
  assert_contains "$out" "could not derive" "names the derivation failure"
}

# A derived candidate lands in a double-quoted shell assignment the engine
# sources, so shell metacharacters are refused outright — which is also the
# guard keeping a prompt-injected transcript from smuggling shell into config.
tc_wizard_rejects_derived_candidate_with_shell_metacharacters() {
  wc_set_config VERIFY_CMDS ""
  setup="$(install_with_fixture)"
  # shellcheck disable=SC2016  # $HOME is the payload under test: it must reach the wizard unexpanded
  printf '%s\n' 'WC_VERIFY: make check && rm -rf $HOME' | wc_stub_stdout_sub sbx exec
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  assert_file_exists "$(plist)" "the rejection is non-fatal"
  assert_not_contains "$(cat "$WC_CONFIG")" 'rm -rf' "unsafe candidate never lands in the config"
  assert_contains "$out" "refusing to pin" "names the rejection"
}

# A configured command that fails its rehearsal (toolchain missing from the
# sandbox image, or a command that does not fit this repo) is a loud tallied
# warning before the clock — never fatal, and the operator's configured value
# is never silently un-pinned.
tc_wizard_rehearsal_failure_of_configured_cmds_warns_and_continues() {
  setup="$(install_with_fixture)"
  wc_stub_exit_sub sbx exec 1
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  assert_file_exists "$(plist)" "a rehearsal failure is non-fatal"
  assert_contains "$(cat "$WC_CONFIG")" "run-the-verify-suite" "configured value left in place"
  assert_contains "$out" "FAIL verify command failed in the implement sandbox" "implement rehearsal failure named"
  assert_contains "$out" "FAIL verify command failed in the review sandbox" "review rehearsal failure named"
}

# --- slug collision guard: wizard refuses a colliding base clone (issue #11) --

# When ~/loops/<slug>-base already exists pointing at a DIFFERENT repo, two
# installations have collided on one slug. The wizard must refuse to build state,
# naming BOTH URLs (this install's and the existing clone's), and mutate nothing.
tc_wizard_refuses_colliding_base_clone() {
  url_a="$(wc_make_fixture_repo repoA)"
  url_b="$(wc_make_fixture_repo repoB)"
  wc_set_config REPO_URL "$url_b"
  # Seed a colliding base clone from repo A under this slug.
  mkdir -p "$HOME/loops"
  git clone -q "$url_a" "$(base_clone)"
  setup="$(wc_install_payload)"

  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  rc=$?
  set -e

  [ "$rc" -ne 0 ] || wc_fail "a colliding base clone must stop the wizard"
  assert_contains "$out" "$url_a" "error names the existing clone's origin"
  assert_contains "$out" "$url_b" "error names this install's REPO_URL"
  # Builds no further state.
  assert_no_dir "$(tickpath implement)" "no tick path when base clone collides"
  assert_not_contains "$(wc_journal)" "sbx create" "no sandbox when base clone collides"
  assert_not_contains "$(wc_journal)" "gh label create" "no labels when base clone collides"
  [ ! -f "$(plist)" ] || wc_fail "no clock when base clone collides"
  # The colliding clone is left byte-for-byte (still points at repo A).
  assert_eq "$(git -C "$(base_clone)" remote get-url origin)" "$url_a" "existing clone left untouched"
}

# The reverse: a base clone whose origin matches this install's REPO_URL is not a
# collision — the wizard proceeds through to the clock as usual.
tc_wizard_matching_base_clone_proceeds() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  mkdir -p "$HOME/loops"
  git clone -q "$url" "$(base_clone)"   # origin already matches
  setup="$(wc_install_payload)"

  WC_ASSUME_YES=1 bash "$setup" >/dev/null 2>&1

  assert_dir_exists "$(tickpath implement)/.git" "matching base clone proceeds to tick paths"
  assert_file_exists "$(plist)" "matching base clone proceeds to the clock"
}

# --- dispatch ----------------------------------------------------------------

tc_unknown_subcommand_is_rejected() {
  setup="$(wc_install_payload)"
  set +e
  WC_ASSUME_YES=1 bash "$setup" bogus >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "unknown subcommand must exit non-zero"
  assert_eq "$(wc_journal)" "" "an unknown subcommand runs nothing"
}

wc_run_file
