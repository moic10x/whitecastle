#!/usr/bin/env bash
#
# Status-command tests for the White Castle engine (issue #38): `loop.sh
# status` prints a one-screen, read-only ops digest — per phase the last
# tick's LOOP_STATUS + timestamp, the current label-queue depth, the
# label_prefix:blocked issues, and a 7-day LOOP_TOKENS total (UNKNOWN ticks
# counted separately, never summed in) — and takes no lock and touches no
# clone, sandbox, or agent.
#
# Black-box, as always: loop.sh runs as a child in the hermetic world. gh is
# journaled/scripted via the stub; logs are fixture files written directly
# into the throwaway $HOME so tick-outcome and token-window behaviour can be
# exercised without ever running a real tick.
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/harness.sh
. "$DIR/lib/harness.sh"
# shellcheck source=tests/lib/assert.sh
. "$DIR/lib/assert.sh"
# shellcheck source=tests/lib/framework.sh
. "$DIR/lib/framework.sh"

# run_loop, logdir, wc_set_config, wc_stub_* (harness.sh) and the assert_*
# helpers (assert.sh) are shared across test files.

# A YYYYMMDD-HHMMSS timestamp <n> days before *now* — mirrors loop.sh's own
# days_ago_timestamp (BSD `-v` first, GNU `-d` fallback) so fixture log
# filenames land inside/outside the engine's real 7-day window regardless of
# what day the suite actually runs.
days_ago() {
  if date -v-"$1"d +%Y%m%d-%H%M%S >/dev/null 2>&1; then
    date -v-"$1"d +%Y%m%d-%H%M%S
  else
    date -d "-$1 days" +%Y%m%d-%H%M%S
  fi
}

# Write a fixture log for a phase at a given days-ago offset with given body.
# Call as: write_log <phase> <days-ago> <body>
write_log() {
  mkdir -p "$(logdir)"
  printf '%s\n' "$3" >"$(logdir)/$(days_ago "$2")-$1.log"
}

# ============================================================================
# Fresh install: no logs, no scripted gh — a sane report, not an error.
# ============================================================================

tc_status_fresh_install_reports_sane_defaults() {
  out="$(run_loop status)"
  rc=$?
  assert_eq "$rc" "0" "status exits 0 on a fresh install"
  assert_contains "$out" "implement:"
  assert_contains "$out" "review:"
  assert_contains "$out" "no ticks yet"
  assert_contains "$out" "0 open"
  assert_contains "$out" "tokens 7d: none"
  assert_contains "$out" "blocked (AFK:blocked): none"
}

# ============================================================================
# Read-only: no lock, no clone/sandbox/agent touched.
# ============================================================================

tc_status_touches_no_sandbox_or_clone() {
  run_loop status >/dev/null
  assert_not_contains "$(wc_journal)" "sbx" "status must never invoke sbx"
  assert_no_dir "$(tickpath implement)" "status must not create a tick path"
  assert_no_dir "$(tickpath review)" "status must not create a tick path"
  assert_no_dir "$HOME/loops/testrepo-base" "status must not create a base clone"
}

# The gh queries status DOES make are read-only issue-list queries, same shape
# as the engine's own empty-queue gate.
tc_status_queries_are_read_only_issue_lists() {
  run_loop status >/dev/null
  assert_journal_contains "gh issue list --label AFK:implement --repo"
  assert_journal_contains "gh issue list --label AFK:review --repo"
  assert_journal_contains "gh issue list --label AFK:blocked --repo"
}

# ============================================================================
# Last tick: newest log's tail LOOP_STATUS + display timestamp.
# ============================================================================

tc_status_reports_last_tick_from_newest_log() {
  write_log implement 2 $'tick starting\nLOOP_TOKENS: 4000\nLOOP_STATUS: DONE — did stuff'
  out="$(run_loop status)"
  assert_contains "$out" "LOOP_STATUS: DONE — did stuff"
}

# When several logs exist, the NEWEST one's status wins, not an older one.
tc_status_last_tick_uses_newest_not_oldest() {
  write_log implement 5 'LOOP_STATUS: IDLE — stale'
  write_log implement 1 'LOOP_STATUS: DONE — fresh'
  out="$(run_loop status)"
  assert_contains "$out" "LOOP_STATUS: DONE — fresh"
  assert_not_contains "$out" "LOOP_STATUS: IDLE — stale"
}

# A log with no parseable LOOP_STATUS line at all is reported, not silently
# dropped or crashed on.
tc_status_last_tick_handles_missing_status_line() {
  write_log implement 1 'the agent said things but never a status line'
  out="$(run_loop status)"
  assert_contains "$out" "UNKNOWN (no status line found in log)"
}

# The log filename's YYYYMMDD-HHMMSS timestamp is reformatted for display
# ("YYYY-MM-DD ...") rather than shown raw.
tc_status_last_tick_includes_display_timestamp() {
  write_log implement 0 'LOOP_STATUS: DONE — right now'
  out="$(run_loop status)"
  cur_year="$(date +%Y)"
  assert_contains "$out" "($cur_year-" "timestamp is reformatted YYYY-MM-DD HH:MM:SS, not the raw filename prefix"
}

# ============================================================================
# Queue depth (populated / empty / gh failure).
# ============================================================================

tc_status_reports_populated_queue_depth() {
  printf '3\n7\n9\n' | wc_stub_stdout_sub gh issue
  out="$(run_loop status)"
  assert_contains "$out" "3 open"
}

tc_status_reports_empty_queue_depth() {
  printf '' | wc_stub_stdout_sub gh issue
  out="$(run_loop status)"
  assert_contains "$out" "0 open"
}

tc_status_queue_depth_unknown_on_gh_failure() {
  wc_stub_exit_sub gh issue 1
  out="$(run_loop status)"
  assert_contains "$out" "unknown (gh query failed)"
}

# ============================================================================
# Blocked issues: numbered, ascending; empty; gh failure.
# ============================================================================

tc_status_reports_blocked_issue_numbers() {
  printf '9\n3\n7\n' | wc_stub_stdout_sub gh issue
  out="$(run_loop status)"
  assert_contains "$out" "blocked (AFK:blocked): 3 issue(s): #3, #7, #9"
}

tc_status_reports_no_blocked_issues() {
  printf '' | wc_stub_stdout_sub gh issue
  out="$(run_loop status)"
  assert_contains "$out" "blocked (AFK:blocked): none"
}

# A RETRY tick (issue #54) is a verdict-less transient failure that the engine
# does not itself act on, so it must never be counted among label_prefix:blocked
# issues. blocked_issue_summary only ever reflects the AFK:blocked label
# query, never log content — a RETRY log sitting in the log dir changes
# nothing about the reported blocked count, and the last-tick line still
# echoes RETRY distinctly rather than folding it into BLOCKED.
tc_status_retry_tick_does_not_bump_blocked_count() {
  write_log implement 1 $'agent (claude) exited 1\nLOOP_STATUS: RETRY — implement via claude (agent exit 1)'
  printf '' | wc_stub_stdout_sub gh issue
  out="$(run_loop status)"
  assert_contains "$out" "LOOP_STATUS: RETRY" "last tick reports RETRY distinctly"
  assert_contains "$out" "blocked (AFK:blocked): none" "a RETRY tick must never bump the blocked count"
}

# ============================================================================
# Unparseable REPO_URL: degrades gracefully, no gh call at all.
# ============================================================================

tc_status_unparseable_repo_url_reports_unknown_without_gh_call() {
  wc_set_config REPO_URL ""
  out="$(run_loop status)"
  assert_contains "$out" "unknown (cannot derive owner/repo from REPO_URL)"
  assert_not_contains "$(wc_journal)" "gh issue list" \
    "no gh query at all when REPO_URL is unparseable"
}

# ============================================================================
# Missing/unreadable config: a sane report, never a crash.
# ============================================================================

tc_status_missing_config_reports_sane_defaults() {
  set +e
  out="$(WC_CONFIG="$WC_ROOT/absent-config" bash "$WC_LOOP" status 2>&1)"
  rc=$?
  set -e
  assert_eq "$rc" "0" "status must not error on a missing config"
  assert_contains "$out" "config missing or unreadable"
  assert_contains "$out" "no ticks yet"
}

# ============================================================================
# LOOP_TOKENS 7-day totals: summed, UNKNOWN counted separately, old excluded.
# ============================================================================

tc_status_sums_tokens_within_7_days() {
  write_log implement 6 $'LOOP_TOKENS: 1000\nLOOP_STATUS: DONE'
  write_log implement 1 $'LOOP_TOKENS: 2000\nLOOP_STATUS: DONE'
  out="$(run_loop status)"
  assert_contains "$out" "3000 (2 tick(s); 0 UNKNOWN)"
}

# A log older than 7 days is excluded from the sum entirely.
tc_status_excludes_tokens_older_than_7_days() {
  write_log implement 30 $'LOOP_TOKENS: 9999\nLOOP_STATUS: DONE'
  write_log implement 1 $'LOOP_TOKENS: 1000\nLOOP_STATUS: DONE'
  out="$(run_loop status)"
  assert_contains "$out" "1000 (1 tick(s); 0 UNKNOWN)"
  assert_not_contains "$out" "9999"
  assert_not_contains "$out" "10999"
}

# UNKNOWN ticks are counted, never summed in as 0 or dropped silently.
tc_status_counts_unknown_tokens_separately() {
  write_log implement 3 $'LOOP_TOKENS: UNKNOWN\nLOOP_STATUS: DONE'
  write_log implement 1 $'LOOP_TOKENS: 500\nLOOP_STATUS: DONE'
  out="$(run_loop status)"
  assert_contains "$out" "500 (1 tick(s); 1 UNKNOWN)"
}

# All-UNKNOWN in-window logs: sum is 0 known ticks, but still reported (not
# "none") since there WAS token-bearing activity in the window.
tc_status_all_unknown_reports_zero_known_ticks() {
  write_log implement 2 $'LOOP_TOKENS: UNKNOWN\nLOOP_STATUS: DONE'
  out="$(run_loop status)"
  assert_contains "$out" "0 (0 tick(s); 1 UNKNOWN)"
}

# A phase whose only recent logs never wrote a LOOP_TOKENS line at all (e.g.
# gated IDLE/BLOCKED ticks) reports "none", not "0 (0 tick(s); 0 UNKNOWN)".
tc_status_no_token_lines_reports_none() {
  write_log implement 1 'LOOP_STATUS: IDLE — no actionable issues'
  out="$(run_loop status)"
  assert_contains "$out" "tokens 7d: none"
}

wc_run_file
