#!/usr/bin/env bash
#
# Tick-lifecycle tests for the White Castle engine (issue #3): per-phase locks,
# per-tick logs, the empty-queue gate, gate-failure handling, parallel dispatch,
# single-phase manual entry, and the fresh-clone / origin-rewrite / dirty-tree /
# quarantine machinery.
#
# Everything is black-box: loop.sh runs as a child process in the hermetic world
# (stubbed gh/sbx via the journal, throwaway $HOME/$TMPDIR). Clone behaviour is
# exercised against REAL git file:// fixtures; everything else via the journal.
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/harness.sh
. "$DIR/lib/harness.sh"
# shellcheck source=tests/lib/assert.sh
. "$DIR/lib/assert.sh"
# shellcheck source=tests/lib/framework.sh
. "$DIR/lib/framework.sh"

# run_loop, logdir, phase_log, tickpath (harness.sh) and assert_dir_exists /
# assert_no_dir / assert_one_loop_status (assert.sh) are shared. lockdir is the
# only lifecycle-local path helper. Config uses REPO_SLUG=testrepo.
lockdir() { echo "${TMPDIR%/}/whitecastle-testrepo-$1.lock"; }

# --- empty-queue gate --------------------------------------------------------

# Zero results -> IDLE, and no clone / no sandbox / no agent.
tc_empty_queue_is_idle() {
  run_loop implement >/dev/null 2>&1
  log="$(phase_log implement)"
  assert_file_exists "$log"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: IDLE"
  assert_one_loop_status "$log"
}

tc_empty_queue_touches_no_sandbox_and_clones_nothing() {
  run_loop implement >/dev/null 2>&1
  assert_not_contains "$(wc_journal)" "sbx" "empty queue must not invoke sbx"
  assert_no_dir "$(tickpath implement)" "empty queue must not create a tick path"
  assert_no_dir "$HOME/loops/testrepo-base" "empty queue must not create a base clone"
}

# The gate query itself IS journaled — it is how the queue is read.
tc_gate_queries_the_phase_label() {
  run_loop implement >/dev/null 2>&1
  assert_journal_contains "gh issue list --label AFK:implement"
}

# --- gate names the target repo explicitly (issue #7) ------------------------

# The gate passes --repo <owner/name>, derived from REPO_URL, so the query is
# correct regardless of the process cwd. (Fixture nwo is "target/remote".)
tc_gate_passes_repo_explicitly() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  run_loop implement >/dev/null 2>&1
  assert_journal_contains "gh issue list --label AFK:implement --repo target/remote"
}

# Run the engine from a cwd OUTSIDE any git repo (as the clock does, from / or
# $HOME): the gate still resolves correctly (IDLE, not a crash) precisely because
# it names the repo explicitly rather than relying on cwd.
tc_gate_correct_from_cwd_outside_any_repo() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  nonrepo="$WC_ROOT/nowhere"
  mkdir -p "$nonrepo"
  ( cd "$nonrepo" && bash "$WC_LOOP" implement ) >/dev/null 2>&1
  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: IDLE"
  assert_journal_contains "gh issue list --label AFK:implement --repo target/remote"
}

# owner/name is derived for both remote forms the host git may use: scp-style
# git@host:owner/repo(.git) and https://host/owner/repo(.git). Exercised through
# the gate, which passes the derived nwo to `gh --repo`.
tc_gate_derives_nwo_from_scp_url() {
  wc_set_config REPO_URL "git@github.com:acme/widgets.git"
  run_loop implement >/dev/null 2>&1
  assert_journal_contains "gh issue list --label AFK:implement --repo acme/widgets"
}

tc_gate_derives_nwo_from_https_url() {
  wc_set_config REPO_URL "https://github.com/acme/widgets.git"
  run_loop implement >/dev/null 2>&1
  assert_journal_contains "gh issue list --label AFK:implement --repo acme/widgets"
}

# An empty/unparseable REPO_URL names no repo queue. Rather than fall back to a
# cwd-dependent bare `gh issue list` (which could silently query another repo),
# the gate ends the tick BLOCKED and issues no gh query at all.
tc_unparseable_repo_url_blocks_without_bare_query() {
  wc_set_config REPO_URL ""   # no owner/name derivable
  run_loop implement >/dev/null 2>&1
  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: BLOCKED"
  assert_contains "$(cat "$log")" "REPO_URL" "the log names the unparseable REPO_URL"
  assert_one_loop_status "$log"
  assert_not_contains "$(wc_journal)" "gh issue list" "no gh query without --repo"
  assert_no_dir "$(tickpath implement)" "a blocked gate must not clone"
}

# --- missing config: a loud, logged BLOCK, never a silent death (issue #7) ----

# A missing/unreadable config never dies silently at the config source: the tick
# still writes a per-phase log (under a default HOME log dir, since config cannot
# supply a slug) ending LOOP_STATUS: BLOCKED.
tc_missing_config_blocks_with_log() {
  set +e
  WC_CONFIG="$WC_ROOT/absent-config" bash "$WC_LOOP" implement >/dev/null 2>&1
  rc=$?
  set -e
  assert_eq "$rc" "0" "a logged BLOCK still exits 0 so the clock keeps ticking"
  log="$(find "$HOME/.whitecastle/logs" -name '*-implement.log' 2>/dev/null | sort | tail -n 1)"
  assert_file_exists "$log"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: BLOCKED"
  assert_contains "$(cat "$log")" "config missing or unreadable"
  # No fallback to config.example: the implement queue is never queried.
  assert_eq "$(wc_journal)" "" "missing config must not reach gh/sbx at all"
}

# No-args (both phases) each get their own BLOCKED log on missing config.
tc_missing_config_blocks_both_phases() {
  set +e
  WC_CONFIG="$WC_ROOT/absent-config" bash "$WC_LOOP" >/dev/null 2>&1
  set -e
  for p in implement review; do
    log="$(find "$HOME/.whitecastle/logs" -name "*-$p.log" 2>/dev/null | sort | tail -n 1)"
    assert_file_exists "$log"
    assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: BLOCKED"
  done
}

# A bogus phase under a missing config must fail as loudly as it does under a
# valid config: non-zero exit and a stderr message, never a silent exit-0 death.
tc_missing_config_unknown_phase_is_rejected() {
  set +e
  err="$(WC_CONFIG="$WC_ROOT/absent-config" bash "$WC_LOOP" bogus 2>&1 >/dev/null)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "unknown phase with missing config must exit non-zero"
  assert_contains "$err" "unknown phase" "unknown phase must be reported on stderr"
  # No tick log for a rejected phase (inline substitution so a missing log dir's
  # non-zero find under set -o pipefail can't abort the test).
  assert_eq "$(find "$HOME/.whitecastle/logs" -name '*-bogus.log' 2>/dev/null | sort | tail -n 1)" \
    "" "a bogus phase writes no tick log"
}

# --- gate failure ------------------------------------------------------------

# gh error (auth loss / network) -> BLOCKED, never a silent pass-through, and no
# clone happens.
tc_gate_failure_is_blocked() {
  wc_stub_exit gh 1
  run_loop implement >/dev/null 2>&1
  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: BLOCKED"
  assert_one_loop_status "$log"
  assert_no_dir "$(tickpath implement)" "a failed gate must not clone"
}

# --- per-phase lock ----------------------------------------------------------

# A held lock (another tick running) makes this trigger skip cleanly: no log,
# no gate query, exit 0.
tc_held_lock_skips_cleanly() {
  mkdir -p "$(lockdir implement)"
  set +e
  run_loop implement >/dev/null 2>&1
  rc=$?
  set -e
  assert_eq "$rc" "0" "a skipped trigger still exits 0"
  assert_eq "$(wc_journal)" "" "a skipped trigger issues no gate query"
  assert_no_dir "$(phase_log implement)" "a skipped trigger writes no tick log"
  assert_dir_exists "$(lockdir implement)" "the other tick's lock is left intact"
}

# A lock older than three hours is crash debris: it is cleared and the tick runs.
tc_stale_lock_is_cleared_and_tick_runs() {
  lock="$(lockdir implement)"
  mkdir -p "$lock"
  touch -t 200001010000 "$lock" # far older than 180 minutes
  run_loop implement >/dev/null 2>&1
  log="$(phase_log implement)"
  assert_file_exists "$log"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: IDLE"
}

# On normal exit the lock is removed via trap.
tc_lock_removed_on_exit() {
  run_loop implement >/dev/null 2>&1
  assert_no_dir "$(lockdir implement)" "lock must be removed on exit"
}

# --- logs --------------------------------------------------------------------

# Log lives under the per-target-repo directory in HOME, named by timestamp and
# phase, and ends with exactly one greppable LOOP_STATUS line.
tc_log_named_by_timestamp_and_phase() {
  run_loop review >/dev/null 2>&1
  log="$(phase_log review)"
  assert_file_exists "$log"
  assert_contains "$log" "$HOME/.whitecastle/testrepo/logs/" "log under per-repo dir in HOME"
  case "$(basename "$log")" in
    [0-9]*-review.log) : ;;
    *) wc_fail "log name must be <timestamp>-review.log, got $(basename "$log")" ;;
  esac
  assert_one_loop_status "$log"
}

# --- parallel dispatch & manual entry ---------------------------------------

# No args dispatches BOTH phases; each gets its own log and its own gate query.
tc_no_args_dispatches_both_phases() {
  run_loop >/dev/null 2>&1
  assert_file_exists "$(phase_log implement)"
  assert_file_exists "$(phase_log review)"
  assert_journal_contains "gh issue list --label AFK:implement"
  assert_journal_contains "gh issue list --label AFK:review"
}

# A single-phase argument is a manual entry point: only that phase runs.
tc_single_phase_runs_only_that_phase() {
  run_loop review >/dev/null 2>&1
  assert_file_exists "$(phase_log review)"
  assert_no_dir "$(phase_log implement)" "implement must not run for a review-only trigger"
  assert_journal_contains "gh issue list --label AFK:review"
  assert_not_contains "$(wc_journal)" "AFK:implement" "must not query the other phase"
}

# An unknown phase is rejected with a non-zero exit and no tick.
tc_unknown_phase_is_rejected() {
  set +e
  run_loop bogus >/dev/null 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || wc_fail "unknown phase must exit non-zero"
  assert_eq "$(wc_journal)" "" "an unknown phase runs no tick"
}

# --- non-empty queue: fresh clone against real git fixtures ------------------

# Non-empty queue -> base clone created, sandbox stopped, fresh clone at the
# stable tick path, origin re-pointed at the real repo URL (not the base clone),
# then the agent runs and its transcript-tail outcome becomes the log's status.
tc_nonempty_queue_prepares_fresh_clone() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh          # non-empty queue
  printf 'LOOP_STATUS: DONE\n' | wc_stub_stdout sbx # agent transcript

  run_loop implement >/dev/null 2>&1

  tick="$(tickpath implement)"
  assert_dir_exists "$tick/.git"
  assert_file_exists "$tick/README.md"
  assert_dir_exists "$HOME/loops/testrepo-base/.git"
  # origin must point at the real repo, not the base clone.
  assert_eq "$(git -C "$tick" remote get-url origin)" "$url" "origin re-pointed at repo URL"
  # the phase sandbox was stopped before re-clone (verified shape: positional,
  # no --name — see docs/cli-shapes.md).
  assert_journal_contains "sbx stop testrepo-afk-implement"
  log="$(phase_log implement)"
  assert_one_loop_status "$log"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: DONE"
}

# A DIRTY tick path is quarantined to a timestamped dir (never deleted), then a
# fresh clone replaces it.
tc_dirty_tick_path_is_quarantined() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh

  # Seed a dirty tick path: a real clone with an uncommitted change.
  tick="$(tickpath implement)"
  mkdir -p "$HOME/loops"
  git clone -q "$url" "$tick"
  printf 'debris\n' >"$tick/UNCOMMITTED.txt"

  run_loop implement >/dev/null 2>&1

  # The old dirty tree is preserved under quarantine, debris intact.
  qfile="$(find "$HOME/loops/quarantine" -name UNCOMMITTED.txt 2>/dev/null | head -n 1)"
  assert_file_exists "$qfile"
  # The new tick path is a fresh clean clone (no debris).
  assert_dir_exists "$tick/.git"
  assert_no_dir "$tick/UNCOMMITTED.txt" "fresh clone must not carry old debris"
  assert_eq "$(git -C "$tick" status --porcelain)" "" "fresh clone is clean"
}

# A partial/crashed tick path that is not even a git repo counts as dirty and is
# preserved, not silently discarded.
tc_non_repo_tick_path_is_quarantined() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh

  tick="$(tickpath implement)"
  mkdir -p "$tick"
  printf 'half a clone\n' >"$tick/PARTIAL.txt"

  run_loop implement >/dev/null 2>&1

  qfile="$(find "$HOME/loops/quarantine" -name PARTIAL.txt 2>/dev/null | head -n 1)"
  assert_file_exists "$qfile"
  assert_dir_exists "$tick/.git"
}

# A CLEAN tick path is removed (not quarantined) before the fresh clone.
tc_clean_tick_path_is_removed_not_quarantined() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh

  tick="$(tickpath implement)"
  mkdir -p "$HOME/loops"
  git clone -q "$url" "$tick" # clean checkout

  run_loop implement >/dev/null 2>&1

  # Nothing was quarantined for this phase.
  assert_no_dir "$HOME/loops/quarantine" "a clean tick path must not be quarantined"
  assert_dir_exists "$tick/.git"
  assert_eq "$(git -C "$tick" status --porcelain)" "" "fresh clone is clean"
}

wc_run_file
