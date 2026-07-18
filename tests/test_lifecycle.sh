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

# gh exit 127 is command-not-found (the launchd bare-PATH symptom), not auth
# loss: the BLOCKED detail must point at the environment/PATH, not "gh auth"
# (issue #18).
tc_gate_failure_127_points_at_path_not_auth() {
  wc_stub_exit gh 127
  run_loop implement >/dev/null 2>&1
  log="$(phase_log implement)"
  status_line="$(tail -n 1 "$log")"
  assert_contains "$status_line" "LOOP_STATUS: BLOCKED"
  assert_one_loop_status "$log"
  # exit 127 is command-not-found, not auth loss: the hint must name the clock's
  # PATH, never "check gh auth". Kept as the tc's final command so its verdict
  # gates the test (the harness only fails a tc on its last command's status).
  case "$status_line" in
    *"check gh auth"*) wc_fail "exit 127 must not blame gh auth: [$status_line]" ;;
    *PATH*) : ;;
    *) wc_fail "exit 127 hint must name the clock's PATH: [$status_line]" ;;
  esac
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
  # This phase's default agent is claude: its real argv always passes
  # --output-format json (issue #67), so the scripted `sbx exec` stdout must be
  # a claude JSON sidecar, not the plain transcript text directly.
  wc_claude_json 'LOOP_STATUS: DONE' | wc_stub_stdout sbx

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

# --- outcome vocabulary: RETRY for a verdict-less, non-zero agent exit (#54) --

# A transcript with NO parseable LOOP_STATUS line, paired with a non-zero `sbx
# exec` exit code (the agent process died mid-run — e.g. a transient
# overloaded-API HTTP 529), is inferred as a retryable failure, not a
# human-needed BLOCKED: the next tick just retries on its own with no operator
# action. The non-zero-exit-without-a-verdict signal is only a proxy for "the
# agent died before doing work" — the engine does not verify GitHub state (see
# LOOP_STATUS in CONTEXT.md). This phase's default agent is claude, which never
# echoes the prompt into its transcript (docs/cli-shapes.md) — this plain,
# echo-free transcript is exactly the case that must keep working unchanged
# after #62's fix (see the codex-echo cases in test_invocation.sh, which cover
# the CLI that DOES echo the prompt). Wrapped as a claude JSON sidecar (issue
# #67): the agent still produced a complete, valid JSON document (a genuine
# reply with no verdict) before its process separately exited non-zero.
tc_verdictless_nonzero_exit_yields_retry() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  wc_claude_json 'the agent choked on a 529 mid-run, no verdict written' \
    | wc_stub_stdout_sub sbx exec
  wc_stub_exit_sub sbx exec 1

  run_loop implement >/dev/null 2>&1

  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: RETRY"
  assert_one_loop_status "$log"
  # claude never echoes the prompt at all, so extract_status's echo-format-
  # change hardening (a warning for when the anchor is passed but not found)
  # must stay silent here -- this plain, echo-free transcript is exactly the
  # legitimate fallback case, not a regression to flag.
  assert_not_contains "$(cat "$log")" "echo format may have changed" \
    "claude never echoes the prompt -- must not warn about a missing anchor"
}

# The MORE REALISTIC claude crash shape (issue #67): --output-format json
# buffers the entire reply until the run completes, so a genuine mid-run kill
# (the exact HTTP-529-during-a-tick scenario LOOP_STATUS/RETRY exists for,
# CONTEXT.md) leaves NO valid JSON on stdout at all -- not a well-formed
# document with an empty verdict, as the case above (still a legitimate shape:
# an agent that completed cleanly but wrote no verdict) exercises. jq's parse
# failure must still degrade to RETRY here, exactly like the no-verdict case,
# because the derived transcript ends up empty either way and the agent's own
# exit code is the only remaining signal.
tc_claude_truncated_json_nonzero_exit_yields_retry() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  printf '{"type":"result","result":"partial reply, then the sandbox was kil' \
    | wc_stub_stdout_sub sbx exec
  wc_stub_exit_sub sbx exec 137

  run_loop implement >/dev/null 2>&1

  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: RETRY" \
    "truncated JSON from a mid-run kill degrades to an empty transcript -> RETRY at non-zero exit"
  assert_one_loop_status "$log"
  assert_contains "$(cat "$log")" "jq failed to derive a transcript" "the parse failure is logged for the operator"
}

# An EXPLICIT LOOP_STATUS: BLOCKED line the agent wrote itself still yields
# BLOCKED even when the agent process also exited non-zero — the agent's own
# verdict always wins over the exit-code inference, which only ever fires when
# no verdict was written at all.
tc_explicit_blocked_with_nonzero_exit_stays_blocked() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  wc_claude_json 'LOOP_STATUS: BLOCKED — needs a human' | wc_stub_stdout_sub sbx exec
  wc_stub_exit_sub sbx exec 1

  run_loop implement >/dev/null 2>&1

  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: BLOCKED"
  assert_one_loop_status "$log"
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

# A quarantine entry is slug-namespaced: <slug>-<timestamp>-<phase>, so two repos
# quarantining the same phase in the same second cannot collide, and an operator
# can tell which repo a quarantined tree came from (issue #11 Gap 3).
tc_quarantine_entry_is_slug_namespaced() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh

  tick="$(tickpath implement)"
  mkdir -p "$HOME/loops"
  git clone -q "$url" "$tick"
  printf 'debris\n' >"$tick/UNCOMMITTED.txt"

  run_loop implement >/dev/null 2>&1

  entry="$(find "$HOME/loops/quarantine" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n 1)"
  assert_dir_exists "$entry" "a dirty tick path was quarantined"
  case "$(basename "$entry")" in
    testrepo-[0-9]*-implement) : ;;
    *) wc_fail "quarantine entry must be <slug>-<timestamp>-<phase>, got $(basename "$entry")" ;;
  esac
}

# --- slug collision guard: base clone origin must match (issue #11 Gap 1) -----

# If two installations collide on one slug they share ~/loops/<slug>-base. A
# pre-existing base clone whose origin is a DIFFERENT repo means exactly that
# collision: the tick must end BLOCKED (loud, logged) rather than fetch/serve the
# other repo's code, and must leave the colliding clone untouched.
tc_base_clone_origin_mismatch_blocks_tick() {
  url_a="$(wc_make_fixture_repo repoA)"
  url_b="$(wc_make_fixture_repo repoB)"
  wc_set_config REPO_URL "$url_b"
  printf '1\n' | wc_stub_stdout gh          # non-empty queue -> reach ensure_base_clone

  # Seed the shared base clone from repo A (the OTHER installation's repo).
  mkdir -p "$HOME/loops"
  git clone -q "$url_a" "$HOME/loops/testrepo-base"

  run_loop implement >/dev/null 2>&1

  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: BLOCKED"
  assert_one_loop_status "$log"
  # The colliding base clone still points at repo A — never re-pointed/overwritten.
  assert_eq "$(git -C "$HOME/loops/testrepo-base" remote get-url origin)" "$url_a" "colliding base clone left untouched"
  # No fresh tick clone was stood up on a blocked base.
  assert_no_dir "$(tickpath implement)" "a blocked base clone must not clone the tick path"
}

# A base clone with NO origin remote at all is still a collision (it is not our
# base clone), and the logged mismatch reports '(none)' rather than a blank origin.
tc_base_clone_originless_blocks_with_none() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh          # non-empty queue -> reach ensure_base_clone

  mkdir -p "$HOME/loops/testrepo-base"
  git -C "$HOME/loops/testrepo-base" init -q   # .git present, no origin remote

  run_loop implement >/dev/null 2>&1

  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: BLOCKED"
  assert_contains "$(cat "$log")" "found (existing clone):  (none)"
  assert_no_dir "$(tickpath implement)" "a blocked base clone must not clone the tick path"
}

# The reverse: a base clone whose origin DOES match this install's REPO_URL is not
# a collision — the tick proceeds normally to a fresh clone.
tc_base_clone_matching_origin_proceeds() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  wc_claude_json 'LOOP_STATUS: DONE' | wc_stub_stdout sbx   # claude JSON sidecar (issue #67)

  mkdir -p "$HOME/loops"
  git clone -q "$url" "$HOME/loops/testrepo-base"   # origin already matches

  run_loop implement >/dev/null 2>&1

  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: DONE"
  assert_dir_exists "$(tickpath implement)/.git"
}

# --- tick clone freshness: never inherit the base clone's stale tree (#19) ----

# ensure_base_clone's `git fetch` refreshes only the base clone's remote-tracking
# refs; its local default branch stays frozen at base-creation time. A tick cloned
# from that base would check out the stale branch AND inherit a stale
# origin/<branch>, so the agent's preflight/dependency assessment runs against a
# tree frozen at install time (the pong-game E2E symptom: an implement tick BLOCKED
# an issue as missing an already-merged dependency). The engine must bring the
# fresh tick clone current against the REAL remote before dispatch.
tc_tick_clone_is_current_not_frozen_at_base_creation() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"

  # A base clone that already exists, frozen at the remote's original state
  # (README only) — its local main will NOT advance when ensure_base_clone fetches.
  mkdir -p "$HOME/loops"
  git clone -q "$url" "$HOME/loops/testrepo-base"

  # The remote moves on AFTER the base clone was created: a later commit adds a
  # dependency package, exactly like the merged PRs in the pong-game run.
  work="$WC_ROOT/advance"
  git clone -q "$url" "$work"
  printf 'package\n' >"$work/DEPENDENCY.txt"
  git -C "$work" -c user.email=harness@test -c user.name=harness add DEPENDENCY.txt
  git -C "$work" -c user.email=harness@test -c user.name=harness commit -q -m "add dependency"
  git -C "$work" -c user.email=harness@test -c user.name=harness push -q origin main
  head_sha="$(git -C "$work" rev-parse HEAD)"

  printf '1\n' | wc_stub_stdout gh
  wc_claude_json 'LOOP_STATUS: DONE' | wc_stub_stdout sbx   # claude JSON sidecar (issue #67)

  run_loop implement >/dev/null 2>&1

  tick="$(tickpath implement)"
  # The checkout carries the newly-merged dependency, not the base's frozen tree.
  assert_file_exists "$tick/DEPENDENCY.txt" "tick checkout must reflect today's remote, not the stale base"
  # origin/<branch> — what the agent's preflight reads — is the real remote's tip.
  assert_eq "$(git -C "$tick" rev-parse origin/main)" "$head_sha" "origin/main must track the real remote's tip"
  assert_eq "$(git -C "$tick" rev-parse HEAD)" "$head_sha" "HEAD reset to the current origin/main"
}

# The freshness reset is guarded (#19 review): when the fetch leaves NO
# origin/<branch> to reset to, the tick must degrade to the base clone's state
# — logged, never fatal — not die under set -e mid-tick with no LOOP_STATUS
# tail. Fixture: the remote's default branch is renamed away after the base
# clone froze on it, and the operator's global fetch.prune drops the stale
# remote-tracking ref, so origin/main is absent right after a SUCCESSFUL fetch.
tc_missing_remote_branch_degrades_to_base_state() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"

  # A base clone frozen with main checked out.
  mkdir -p "$HOME/loops"
  git clone -q "$url" "$HOME/loops/testrepo-base"
  base_sha="$(git -C "$HOME/loops/testrepo-base" rev-parse HEAD)"

  # The remote renames its default branch away AFTER the base clone exists...
  remote_path="${url#file://}"
  git -C "$remote_path" symbolic-ref HEAD refs/heads/trunk
  git -C "$remote_path" branch -m main trunk
  # ...and the operator's global git config prunes gone branches on fetch
  # (written to the hermetic $HOME's .gitconfig, never the real one).
  git config --global fetch.prune true

  printf '1\n' | wc_stub_stdout gh
  wc_claude_json 'LOOP_STATUS: DONE' | wc_stub_stdout sbx   # claude JSON sidecar (issue #67)

  run_loop implement >/dev/null 2>&1

  # The tick survives to a normal verdict on the base's state. The pre-guard
  # symptom is a log with NO LOOP_STATUS tail (set -e death mid-clone), so the
  # three checks are chained as the tc's single final command — its verdict
  # gates the test (the harness only fails a tc on its last command's status).
  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: DONE" \
    && assert_one_loop_status "$log" \
    && assert_eq "$(git -C "$(tickpath implement)" rev-parse HEAD)" "$base_sha" \
      "tick degrades to the base clone's state when origin/<branch> is gone"
}

# --- slug derivation: blank REPO_SLUG defaults to the repo basename (Gap 2) ---

# A blank REPO_SLUG with a set REPO_URL must resolve to the repo basename, so two
# installs of different repos never silently share one namespace — NOT the literal
# 'whitecastle'. Observable via the per-repo log dir the tick writes under.
tc_blank_slug_derives_from_https_url() {
  wc_set_config REPO_SLUG ""
  wc_set_config REPO_URL "https://github.com/acme/widgets"
  run_loop implement >/dev/null 2>&1
  assert_dir_exists "$HOME/.whitecastle/widgets/logs" "log dir namespaced by URL-derived slug"
  assert_no_dir "$HOME/.whitecastle/whitecastle/logs" "blank slug must not fall back to the literal"
}

tc_blank_slug_derives_from_scp_url() {
  wc_set_config REPO_SLUG ""
  wc_set_config REPO_URL "git@github.com:acme/gadgets.git"
  run_loop implement >/dev/null 2>&1
  assert_dir_exists "$HOME/.whitecastle/gadgets/logs" "scp-form URL derives slug to basename"
  assert_no_dir "$HOME/.whitecastle/whitecastle/logs" "blank slug must not fall back to the literal"
}

wc_run_file
