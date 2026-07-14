#!/usr/bin/env bash
#
# White Castle engine — tick lifecycle (issue #3).
#
# The clock fires this on a schedule with NO knowledge of previous triggers.
# One no-arg invocation dispatches both phases (implement + review) in parallel,
# each as its own tick with its own lock, log, tick path, and (later) sandbox.
# Explicit `implement`/`review` arguments drive a single phase by hand.
#
# Per tick, up to the point an agent would run (agent dispatch lands in issue #4):
#
#   1. take a per-phase mkdir lock — overlapping triggers skip cleanly; a lock
#      older than three hours is crash debris and gets cleared; the lock is
#      removed on exit via trap.
#   2. query the phase's label queue on GitHub from the host (the empty-queue
#      gate). Zero results -> LOOP_STATUS: IDLE (no clone, no sandbox, no agent).
#      A query failure (gh error / auth loss) -> LOOP_STATUS: BLOCKED, never a
#      silent pass-through.
#   3. a non-empty queue -> fetch the shared fetch-only base clone, ensure the
#      phase's sandbox is stopped, quarantine a dirty tick path (never delete it)
#      or remove a clean one, re-clone to the same stable tick path, and re-point
#      origin at the real repo URL. The tick then stands in a fresh clone, ready
#      for an agent.
#
# Every tick ends by writing exactly one greppable `LOOP_STATUS:` line as the
# tail of its per-tick log. The operator and clock only ever read that line.
#
# Real-environment mutation stays out of tests by construction: under the test
# harness gh/sbx/docker resolve to journaling stubs on PATH, $HOME/$TMPDIR are
# throwaway temp dirs, and git runs against local file:// fixtures.
set -euo pipefail

# --- config ------------------------------------------------------------------
# Harness sets WC_CONFIG; standalone falls back to the sibling config.example.
wc_here="$(cd "$(dirname "$0")" && pwd)"
WC_CONFIG="${WC_CONFIG:-$wc_here/config.example}"
# shellcheck source=.whitecastle/config.example
. "$WC_CONFIG"

repo="${REPO_SLUG:-whitecastle}"
label_prefix="${LABEL_PREFIX:-AFK}"
branch_prefix="${BRANCH_PREFIX:-afk}"
repo_url="${REPO_URL:-}"

loops_dir="$HOME/loops"
base_clone="$loops_dir/$repo-base"
quarantine_dir="$loops_dir/quarantine"
log_dir="$HOME/.whitecastle/$repo/logs"

# Locks older than this many minutes are treated as crash debris and cleared.
STALE_LOCK_MINUTES=180

# --- helpers -----------------------------------------------------------------

# Is a directory a git work tree with anything uncommitted or untracked? A path
# that is not even a valid repo (a partial/crashed clone) counts as dirty, so
# crash debris is always preserved rather than silently discarded.
tree_is_dirty() {
  path="$1"
  if ! git -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    return 0
  fi
  [ -n "$(git -C "$path" status --porcelain 2>/dev/null)" ]
}

# Ensure the shared fetch-only base clone exists, then fetch. Creation uses a
# temp path + guarded move so two phases racing on the first tick cannot corrupt
# each other; fetch failures are non-fatal (a slightly stale base still clones).
ensure_base_clone() {
  log="$1"
  mkdir -p "$loops_dir"
  if [ ! -d "$base_clone/.git" ]; then
    tmp_base="$base_clone.tmp.$$"
    rm -rf "$tmp_base"
    git clone "$repo_url" "$tmp_base" >>"$log" 2>&1
    if [ ! -d "$base_clone/.git" ]; then
      mv "$tmp_base" "$base_clone"
    else
      rm -rf "$tmp_base"
    fi
  fi
  git -C "$base_clone" fetch --prune origin >>"$log" 2>&1 \
    || echo "base fetch failed (continuing with cached base)" >>"$log"
}

# Write the single terminal status line and echo it (the log tail). Called
# exactly once per tick.
log_status() {
  status="$1"
  shift
  detail="${*:-}"
  if [ -n "$detail" ]; then
    echo "LOOP_STATUS: $status — $detail" >>"$log"
  else
    echo "LOOP_STATUS: $status" >>"$log"
  fi
  tail -n 1 "$log"
}

# --- one tick ----------------------------------------------------------------
# Always invoked inside a subshell (see main), so its `trap ... EXIT` and its
# non-local vars are scoped to that subshell and cannot bleed across phases.
run_phase() {
  phase="$1"

  tick_path="$loops_dir/$repo-$phase"
  sandbox_name="$repo-$branch_prefix-$phase"
  lock="${TMPDIR:-/tmp}/whitecastle-$repo-$phase.lock"

  # --- lock: serialize overlapping triggers ---------------------------------
  if ! mkdir "$lock" 2>/dev/null; then
    if [ -n "$(find "$lock" -maxdepth 0 -mmin "+$STALE_LOCK_MINUTES" 2>/dev/null)" ]; then
      echo "loop[$phase]: clearing stale lock ($lock)"
      rmdir "$lock" 2>/dev/null || true
      if ! mkdir "$lock" 2>/dev/null; then
        echo "loop[$phase]: lock reacquired by another tick, skipping ($lock)"
        return 0
      fi
    else
      echo "loop[$phase]: previous tick still running, skipping ($lock)"
      return 0
    fi
  fi
  trap 'rmdir "$lock" 2>/dev/null || true' EXIT

  # --- log ------------------------------------------------------------------
  mkdir -p "$log_dir"
  ts="$(date +%Y%m%d-%H%M%S)"
  log="$log_dir/$ts-$phase.log"
  echo "White Castle tick starting (repo=$repo phase=$phase)" >>"$log"

  # --- empty-queue gate -----------------------------------------------------
  # Read the phase's label queue from the host. Oldest-first selection is the
  # agent's concern (issue #4); here we only need presence/absence + errors.
  set +e
  queue="$(gh issue list --label "$label_prefix:$phase" --state open \
    --json number --jq '.[].number' 2>>"$log")"
  gh_rc=$?
  set -e

  if [ "$gh_rc" -ne 0 ]; then
    echo "queue query failed: gh exited $gh_rc" >>"$log"
    log_status BLOCKED "queue query failed (gh exit $gh_rc) — check gh auth"
    return 0
  fi

  if [ -z "$queue" ]; then
    log_status IDLE "no $label_prefix:$phase work in queue"
    return 0
  fi

  queue_count="$(printf '%s\n' "$queue" | grep -c .)"
  echo "queue has $queue_count $label_prefix:$phase item(s)" >>"$log"

  # --- non-empty queue: stand up a fresh clone ------------------------------
  ensure_base_clone "$log"

  # The sandbox is permanently bound to the baked tick path; stop it before we
  # move/re-clone under it so the container is not holding the old tree.
  sbx stop --name "$sandbox_name" >>"$log" 2>&1 \
    || echo "sbx stop returned non-zero (sandbox may not exist yet)" >>"$log"

  if [ -e "$tick_path" ]; then
    if tree_is_dirty "$tick_path"; then
      mkdir -p "$quarantine_dir"
      q="$quarantine_dir/$ts-$phase"
      mv "$tick_path" "$q"
      echo "quarantined dirty tick path to $q" >>"$log"
    else
      rm -rf "$tick_path"
      echo "removed clean tick path" >>"$log"
    fi
  fi

  # A clone of the base points origin at the base clone; re-point it at the real
  # repo so the agent's push/gh inside the sandbox reach the true remote.
  {
    git clone "$base_clone" "$tick_path"
    git -C "$tick_path" remote set-url origin "$repo_url"
    echo "fresh clone ready at $tick_path (origin=$repo_url)"
  } >>"$log" 2>&1

  # Agent dispatch lands in issue #4; the tick now stands in a fresh clone
  # ready for an agent. READY is this ticket's transitional terminal status —
  # issue #4 replaces it with the agent's DONE / CLEAN / BLOCKED outcome.
  log_status READY "clone prepared at $tick_path; agent dispatch lands in issue #4"
  return 0
}

# --- dispatch ----------------------------------------------------------------
# Each phase runs in its own subshell so its lock trap and vars are isolated.
main() {
  if [ "$#" -eq 0 ]; then
    ( run_phase implement ) &
    pid_i=$!
    ( run_phase review ) &
    pid_r=$!
    rc=0
    wait "$pid_i" || rc=$?
    wait "$pid_r" || rc=$?
    return "$rc"
  fi

  phase="$1"
  case "$phase" in
    implement | review) ( run_phase "$phase" ) ;;
    *)
      echo "unknown phase: $phase (expected implement or review, or no argument)" >&2
      return 2
      ;;
  esac
}

main "$@"
