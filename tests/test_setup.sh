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

# Issue #53: `sbx run --name … --` attaches STRAIGHT INTO the agent TUI — there
# is no shell, so the old checklist ("in the shell that opens ... 3. exit") was
# wrong on every count: `gh auth login` cannot run inside a TUI, and a bare
# "exit" is not how you leave one. Worse, codex can open on an update/menu
# prompt ("1. Update now / 2. Skip"), where a muscle-memory Enter silently
# upgrades codex inside the loop sandbox. The step-6 checklist text (printed
# unconditionally, so this needs no interactive stdin) must reflect the TUI
# reality, name each agent's real exit gesture, and warn against a blind Enter.
tc_wizard_step6_instructions_match_agent_tui() {
  setup="$(install_with_fixture)"
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  # Must NOT claim a shell opens, or tell the operator to run gh auth login
  # inside it — sbx run drops straight into the agent TUI.
  assert_not_contains "$out" "In the shell that opens" "no longer implies sbx run opens a shell"
  # Must warn against blindly pressing Enter at an agent update/menu prompt.
  assert_contains "$out" "do NOT press Enter" "warns against a blind Enter at an update/menu prompt"
  # Bind the exit-gesture check to each phase's own block, not the output as a
  # whole — the fixture config runs claude on implement and codex on review
  # (tests/lib/harness.sh), so a swapped mapping (claude -> /quit, codex ->
  # /exit) would still pass an unscoped `assert_contains "$out" "/exit"`
  # because both phases run and both strings appear SOMEWHERE. Slice on each
  # phase's own "[phase] sandbox: ..." header (login_and_verify's first
  # printed line) so each assertion is checked against only that phase's text.
  implement_block="${out%%\[review\] sandbox:*}"
  review_block="${out#*\[review\] sandbox:}"
  assert_contains "$implement_block" "/exit" "claude (implement phase) names /exit"
  assert_not_contains "$implement_block" "/quit" "claude (implement phase) does not name /quit"
  assert_contains "$review_block" "/quit" "codex (review phase) names /quit"
  assert_not_contains "$review_block" "/exit" "codex (review phase) does not name /exit"
}

# Static source-level guard (issue #53 hardening / PR #60 review). The step-6
# checklist must never resurrect the "shell" fiction: `sbx run` attaches straight
# into the agent TUI, there is no shell. tc_wizard_step6_instructions_match_agent_tui
# above only sees UNCONDITIONALLY-printed lines — the hermetic harness never
# enters is_interactive(), so an interactive-only string (like the old Ctrl+C
# note "exits the sandbox shell") slips past it entirely. Grep the wizard SOURCE
# so no interactive-only line can smuggle the fiction back in: none of these
# shell-claiming phrases may appear anywhere in setup.sh. (The legitimate
# mentions — "there is no shell" and "that is a shell command" — match none of
# them.) The installed payload is a verbatim copy of the source (wc_install_payload).
tc_setup_source_never_claims_a_shell_opens() {
  setup="$(wc_install_payload)"
  src="$(cat "$setup")"
  assert_not_contains "$src" "sandbox shell" "no 'sandbox shell' fiction in the wizard source"
  assert_not_contains "$src" "In the shell that opens" "no 'In the shell that opens' checklist wording"
  assert_not_contains "$src" "shell that opens" "no wording claiming a shell opens"
  assert_not_contains "$src" "shell opens" "no wording claiming a shell opens"
}

# Issue #61: a real, mechanical guard against codex's on-open update/menu
# prompt (QA run #4: a bare Enter upgraded codex 0.142.4 -> 0.144.5 inside the
# loop sandbox), not just the textual warning PR #60 added. login_and_verify
# prints an unconditional note naming the guard flag whenever
# wc_agent's selfupdate_guard_argv (lib.sh) returns one — codex only, per
# docs/cli-shapes.md. Scoped per phase the same way
# tc_wizard_step6_instructions_match_agent_tui is, since both phases' output is
# concatenated and claude/codex would otherwise both appear somewhere in $out.
tc_wizard_step6_notes_codex_selfupdate_guard_flag() {
  setup="$(install_with_fixture)"
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  implement_block="${out%%\[review\] sandbox:*}"
  review_block="${out#*\[review\] sandbox:}"
  # fixture config: claude implements, codex reviews (tests/lib/harness.sh).
  assert_contains "$review_block" "check_for_update_on_startup=false" \
    "codex (review phase) notes the mechanical self-update guard flag"
  assert_not_contains "$implement_block" "check_for_update_on_startup" \
    "claude (implement phase) has no self-update guard flag to note"
}

# Static source-level guard, same rationale as
# tc_setup_source_never_claims_a_shell_opens: the interactive `sbx run` attach
# only runs when is_interactive() is true, which the hermetic harness never is,
# so no black-box run ever executes that line. Grep the installed source to
# prove the guard argv actually reaches the `sbx run` call site, not just that
# lib.sh can produce it (covered separately by the printed-note test above).
tc_setup_source_wires_selfupdate_guard_into_sbx_run() {
  setup="$(wc_install_payload)"
  src="$(cat "$setup")"
  # shellcheck disable=SC2016  # literal source text being grepped for, not command substitution
  assert_contains "$src" 'sbx run --name "$sbx_name" -- "${update_guard_argv[@]}"' \
    "the interactive sbx run attach passes the self-update guard argv through"
}

tc_wizard_creates_three_afk_labels() {
  setup="$(install_with_fixture)"
  WC_ASSUME_YES=1 bash "$setup" >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "gh label create AFK:implement"
  assert_contains "$j" "gh label create AFK:review"
  assert_contains "$j" "gh label create AFK:blocked"
}

# --- gh auth probe: skip the device flow when already authenticated (#63) ----
#
# login_and_verify's `gh auth login` call sits inside `if is_interactive`, which
# the hermetic harness can never enter (no tty, and WC_ASSUME_YES is always set
# — see the config round-trip section below for the same constraint on
# collect_config). So, exactly like preserve_config_value/write_config (issue
# #52), the probe/skip decision the fix adds is pulled into its own function
# (sbx_gh_authenticated) and tested directly by sourcing the installed setup.sh
# and calling it — no live interactive login required.

tc_sbx_gh_authenticated_true_when_already_authed() {
  setup="$(wc_install_payload)"
  source_installed_setup "$setup"
  # Tool-wide stub default is exit 0: "sbx exec <name> gh auth status" reports
  # authenticated.
  if ! sbx_gh_authenticated "some-sandbox"; then
    wc_fail "sbx_gh_authenticated must be true when gh auth status already succeeds"
  fi
  assert_contains "$(wc_journal)" "sbx exec some-sandbox gh auth status" \
    "probes via sbx exec gh auth status"
}

tc_sbx_gh_authenticated_false_when_not_authed() {
  setup="$(wc_install_payload)"
  wc_stub_exit_sub sbx exec 1
  source_installed_setup "$setup"
  if sbx_gh_authenticated "some-sandbox"; then
    wc_fail "sbx_gh_authenticated must be false when gh auth status fails"
  fi
}

# Static source-level guard, same technique as tc_setup_source_never_claims_a_
# shell_opens above: the corrected checklist line only prints inside
# is_interactive(), which no black-box run of this suite can ever enter, so
# assert on the wizard SOURCE instead of a live run. The old wording promised
# choices ("choose GitHub.com -> device flow") that `sbx exec` (no tty) never
# actually offers — gh prints the device code straight away.
tc_setup_source_gh_checklist_no_longer_promises_choices() {
  setup="$(wc_install_payload)"
  src="$(cat "$setup")"
  assert_not_contains "$src" "choose GitHub.com -> device flow" \
    "checklist no longer claims gh prompts for GitHub.com/device-flow choices"
  assert_contains "$src" "prints a device code directly" \
    "checklist instead says gh prints the device code directly"
}

# Static source-level guard, same technique as the checklist test above: the
# two sbx_gh_authenticated tests prove the standalone function's own true/false
# behaviour, but neither one proves login_and_verify actually gates the `gh
# auth login` device flow on it — if the `if sbx_gh_authenticated` guard were
# removed while the function stayed defined (now-dead code), both would still
# pass. Assert on the wizard SOURCE instead of a live run.
tc_setup_source_login_and_verify_guards_gh_auth_login() {
  setup="$(wc_install_payload)"
  src="$(cat "$setup")"
  assert_contains "$src" "if sbx_gh_authenticated" \
    "login_and_verify probes gh auth before running the device flow"
}

# --- CI-presence probe: warn-only, never blocks (verification rests on CI) ----

# The loop's verification now rests on the target repo's own GitHub CI (the
# review phase gates on the PR's checks), so the wizard probes for workflows.
# When the repo has none, it WARNS but never fails: the run still installs the
# clock and completes.
tc_wizard_warns_when_no_ci_workflows() {
  setup="$(install_with_fixture)"
  # Default gh stub: `gh api .../actions/workflows` returns empty -> no CI.
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  assert_contains "$(wc_journal)" "actions/workflows" "wizard probes the repo's workflows via gh api"
  assert_contains "$out" "no GitHub CI workflows found" "warns that the repo has no CI"
  assert_file_exists "$(plist)" "a repo with no CI still completes the wizard (clock installed)"
}

# A non-empty workflows response is reported as an ok line, with no CI warning.
tc_wizard_reports_ok_when_ci_workflows_present() {
  setup="$(install_with_fixture)"
  printf '.github/workflows/ci.yml\n.github/workflows/lint.yml\n' | wc_stub_stdout_sub gh api
  out="$(WC_ASSUME_YES=1 bash "$setup" 2>&1)"
  assert_contains "$out" "workflow(s) run on" "reports CI is present"
  assert_not_contains "$out" "no GitHub CI workflows found" "no CI warning when workflows exist"
  assert_file_exists "$(plist)" "wizard completes"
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

# Doctor runs the same CI-presence probe as the wizard, warn-only: a repo with no
# workflows must NOT make an otherwise-healthy doctor exit non-zero. Verification
# relies on CI, but its absence is a warning to the operator, not a failure of the
# loop machinery, so it is never counted into doctor's problem tally.
tc_doctor_ci_probe_is_warn_only() {
  setup="$(seed_doctor_state)"
  # Default gh stub: `gh api .../actions/workflows` returns empty -> no CI.
  set +e
  out="$(WC_ASSUME_YES=1 bash "$setup" doctor 2>&1)"
  rc=$?
  set -e
  assert_eq "$rc" "0" "no CI does not fail an otherwise-healthy doctor"
  assert_contains "$(wc_journal)" "actions/workflows" "doctor probes the repo's workflows via gh api"
  assert_contains "$out" "no GitHub CI workflows found" "doctor warns about missing CI"
}

# Doctor echoes each phase's configured extra agent args (issue #42), read-only
# info rather than a pass/fail check, so a typo is visible before the next tick.
tc_doctor_reports_configured_extra_agent_args() {
  wc_set_config IMPLEMENT_AGENT_ARGS "--reasoning-effort low"
  wc_set_config REVIEW_AGENT_ARGS "--extra-flag"
  setup="$(seed_doctor_state)"
  out="$(WC_ASSUME_YES=1 bash "$setup" doctor 2>&1)"
  assert_contains "$out" "implement extra agent args: --reasoning-effort low" \
    "doctor echoes the configured IMPLEMENT_AGENT_ARGS"
  assert_contains "$out" "review extra agent args: --extra-flag" \
    "doctor echoes the configured REVIEW_AGENT_ARGS"
}

# With both knobs left at their default (empty), doctor reports nothing extra —
# no stray "extra agent args" line for either phase.
tc_doctor_reports_nothing_when_extra_agent_args_unset() {
  setup="$(seed_doctor_state)"
  out="$(WC_ASSUME_YES=1 bash "$setup" doctor 2>&1)"
  assert_not_contains "$out" "extra agent args" \
    "no extra-args line reported when both knobs are unset"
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

# --- config round-trip: optional keys must survive a wizard rewrite (issue #52) -
#
# write_config only ever runs from collect_config, which is a no-op whenever
# is_interactive() is false — always, under this hermetic harness (WC_ASSUME_YES
# is set, there is no tty). So the round-trip bug #52 fixes (a re-run's rewrite
# silently dropping SELF_HOSTED/IMPLEMENT_AGENT_ARGS/REVIEW_AGENT_ARGS) can never
# be reproduced by driving setup.sh as a black-box subprocess the way every other
# test in this file does — there is no interactive re-run to trigger. To make the
# round-trip itself directly testable, setup.sh's `main "$@"` dispatch is guarded
# to run only when the script is EXECUTED, not sourced (see setup.sh's closing
# lines), so a test can `.` the installed setup.sh and call the same functions
# collect_config calls — preserve_config_value and write_config — without any
# wizard/doctor side effect from the sourcing itself. This is the one deliberate
# exception to this file's black-box-subprocess convention, scoped to exactly
# the seam is_interactive() otherwise makes untestable.
source_installed_setup() {
  # shellcheck disable=SC1090  # dynamic path into the throwaway test world
  . "$1"
}

# An operator hand-sets SELF_HOSTED and the AGENT_ARGS pass-through knobs, then
# re-runs the wizard. write_config's rewrite (fed by collect_config's
# preserve_config_value seeding) must reproduce all three, not just the
# required keys.
tc_write_config_preserves_hand_set_self_hosted_and_agent_args() {
  setup="$(wc_install_payload)"
  wc_set_config SELF_HOSTED "true"
  wc_set_config IMPLEMENT_AGENT_ARGS "--reasoning-effort low"
  wc_set_config REVIEW_AGENT_ARGS "--extra-flag"

  source_installed_setup "$setup"
  load_config
  SELF_HOSTED="$(preserve_config_value SELF_HOSTED false)"
  IMPLEMENT_AGENT_ARGS="$(preserve_config_value IMPLEMENT_AGENT_ARGS "")"
  REVIEW_AGENT_ARGS="$(preserve_config_value REVIEW_AGENT_ARGS "")"
  write_config

  content="$(cat "$WC_CONFIG")"
  assert_contains "$content" 'SELF_HOSTED="true"' "a hand-set SELF_HOSTED=true survives write_config's rewrite"
  assert_contains "$content" 'IMPLEMENT_AGENT_ARGS="--reasoning-effort low"' "IMPLEMENT_AGENT_ARGS survives the rewrite"
  assert_contains "$content" 'REVIEW_AGENT_ARGS="--extra-flag"' "REVIEW_AGENT_ARGS survives the rewrite"
}

# With no existing value to preserve, preserve_config_value falls back to the
# given default — SELF_HOSTED defaults to "false" (matching config.example),
# never blank and never "true" by surprise; the other pass-through knobs
# default to empty, same as today.
tc_preserve_config_value_defaults_when_key_absent() {
  setup="$(wc_install_payload)"   # default test config carries no SELF_HOSTED/AGENT_ARGS keys
  source_installed_setup "$setup"
  load_config
  assert_eq "$(preserve_config_value SELF_HOSTED false)" "false" \
    "SELF_HOSTED defaults to false when absent from config"
  assert_eq "$(preserve_config_value IMPLEMENT_AGENT_ARGS "")" "" \
    "IMPLEMENT_AGENT_ARGS defaults to empty when absent from config"
}

# write_config always emits SELF_HOSTED, so a re-run's config carries it even
# when the operator never touched it (the historical bug: it was omitted
# entirely, so re-running silently erased whatever value was there).
tc_write_config_always_emits_self_hosted_key() {
  setup="$(wc_install_payload)"
  source_installed_setup "$setup"
  load_config
  # write_config (defined in the dynamically-sourced setup.sh) reads all three
  # by name, so shellcheck can't see the use across the `.` boundary.
  # shellcheck disable=SC2034
  SELF_HOSTED="$(preserve_config_value SELF_HOSTED false)"
  # shellcheck disable=SC2034
  IMPLEMENT_AGENT_ARGS="$(preserve_config_value IMPLEMENT_AGENT_ARGS "")"
  # shellcheck disable=SC2034
  REVIEW_AGENT_ARGS="$(preserve_config_value REVIEW_AGENT_ARGS "")"
  write_config
  assert_contains "$(cat "$WC_CONFIG")" 'SELF_HOSTED="false"' \
    "write_config emits SELF_HOSTED even on a config that never had one"
}

# --- config discard warning: rewrite warns about keys it does not manage (#52) --
#
# The wizard rewrite (write_config) re-emits ONLY WC_MANAGED_KEYS, so a truly
# unknown hand-added key is dropped. The spec offered a WARNING on discard rather
# than round-tripping arbitrary keys; warn_discarded_config_keys provides it.
# Like the #52 round-trip tests, this bypasses is_interactive() (which the
# hermetic harness never enters) by sourcing the installed setup.sh and calling
# the function directly, scoped to exactly the seam is_interactive makes untestable.

# An operator hand-adds a key the wizard neither collects nor preserves, then
# re-runs: the rewrite would silently drop it, so warn_discarded_config_keys must
# warn (to stderr) and NAME the key before write_config overwrites the file.
tc_warn_discarded_config_keys_names_unknown_key() {
  setup="$(wc_install_payload)"
  wc_set_config MY_CUSTOM_FLAG "x"   # neither collected nor preserved -> unmanaged
  source_installed_setup "$setup"
  out="$(warn_discarded_config_keys "$WC_CONFIG" 2>&1)"
  assert_contains "$out" "MY_CUSTOM_FLAG" "warns, naming the unmanaged key it will discard"
  assert_contains "$out" "discard" "frames it as a discard warning"
}

# A config with only wizard-managed keys (the default test config) has nothing to
# discard, so warn_discarded_config_keys must stay silent — no false alarm on a
# clean re-run.
tc_warn_discarded_config_keys_silent_when_all_managed() {
  setup="$(wc_install_payload)"   # default test config carries only managed keys
  source_installed_setup "$setup"
  out="$(warn_discarded_config_keys "$WC_CONFIG" 2>&1)"
  assert_eq "$out" "" "no warning when every key in the config is wizard-managed"
}

# The managed keys themselves — required and optional alike — must never be
# reported as discarded: they ARE round-tripped by write_config. Seed every
# optional/pass-through key (SELF_HOSTED, the AGENT_ARGS/MODEL knobs) explicitly
# so a regression that dropped one from WC_MANAGED_KEYS would wrongly warn here.
tc_warn_discarded_config_keys_does_not_flag_managed_optional_keys() {
  setup="$(wc_install_payload)"
  wc_set_config SELF_HOSTED "true"
  wc_set_config IMPLEMENT_AGENT_ARGS "--reasoning-effort low"
  wc_set_config REVIEW_AGENT_ARGS "--extra-flag"
  wc_set_config UNMANAGED_ONE "a"   # the only truly unmanaged key present
  source_installed_setup "$setup"
  out="$(warn_discarded_config_keys "$WC_CONFIG" 2>&1)"
  assert_contains "$out" "UNMANAGED_ONE" "still names a genuinely unmanaged key"
  assert_not_contains "$out" "SELF_HOSTED" "a managed key is round-tripped, never flagged"
  assert_not_contains "$out" "IMPLEMENT_AGENT_ARGS" "a managed key is round-tripped, never flagged"
  assert_not_contains "$out" "REVIEW_AGENT_ARGS" "a managed key is round-tripped, never flagged"
}

# A blank REQUIRED value (not just REPO_URL) stops the wizard before any mutation.
# (Verification deliberately has no such key — no config knob at all: the prompts
# instruct discovery from the target repo, covered by the invocation tests.)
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
