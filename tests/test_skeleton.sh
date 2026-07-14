#!/usr/bin/env bash
#
# End-to-end proof: the trivial .whitecastle/ skeleton runs green through the
# harness as a black-box subprocess, and every assertion is on externally
# observable behaviour (exit code, issued commands, files left behind, log tail).
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/harness.sh
. "$DIR/lib/harness.sh"
# shellcheck source=tests/lib/assert.sh
. "$DIR/lib/assert.sh"
# shellcheck source=tests/lib/framework.sh
. "$DIR/lib/framework.sh"

WC_LOOP="$WC_REPO_ROOT/.whitecastle/loop.sh"

# Run the skeleton as a child process inheriting the hermetic env.
wc_run_skeleton() {
  bash "$WC_LOOP"
}

tc_skeleton_exits_zero() {
  set +e
  wc_run_skeleton >/dev/null 2>&1
  rc=$?
  set -e
  assert_eq "$rc" "0" "skeleton should exit cleanly"
}

# It leaves a per-run log behind, inside the temp $HOME.
tc_skeleton_writes_log_under_home() {
  wc_run_skeleton >/dev/null 2>&1
  log="$(find "$HOME/.whitecastle/testrepo/logs" -name '*-skeleton.log' 2>/dev/null | head -n 1)"
  assert_file_exists "$log"
  assert_contains "$log" "$HOME" "log must land inside the temp HOME"
}

# The log tail carries the greppable LOOP_STATUS contract line.
tc_skeleton_log_tail_is_loop_status() {
  wc_run_skeleton >/dev/null 2>&1
  log="$(find "$HOME/.whitecastle/testrepo/logs" -name '*-skeleton.log' 2>/dev/null | head -n 1)"
  tail_line="$(tail -n 1 "$log")"
  assert_contains "$tail_line" "LOOP_STATUS:"
}

# It issues its external commands through the (stubbed) tools — captured in the
# journal — using the configured label prefix.
tc_skeleton_issues_journaled_commands() {
  wc_run_skeleton >/dev/null 2>&1
  assert_journal_contains "gh issue list --label AFK:implement"
  assert_journal_contains "sbx --version"
}

# Side-effect-free by construction: the only thing written outside the journal is
# the log tree under the temp HOME. No sandbox, no real gh, no schedule.
tc_skeleton_is_side_effect_free() {
  wc_run_skeleton >/dev/null 2>&1
  # sbx was called but only as a journaling stub — never `sbx create`.
  assert_not_contains "$(wc_journal)" "sbx create" "skeleton must not create a sandbox"
  assert_not_contains "$(wc_journal)" "launchctl load" "skeleton must not load a schedule"
}

wc_run_file
