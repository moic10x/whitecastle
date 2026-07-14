#!/usr/bin/env bash
#
# White Castle engine — tick lifecycle (issues #3, #4).
#
# The clock fires this on a schedule with NO knowledge of previous triggers.
# One no-arg invocation dispatches both phases (implement + review) in parallel,
# each as its own tick with its own lock, log, tick path, and sandbox.
# Explicit `implement`/`review` arguments drive a single phase by hand.
#
# Per tick:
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
#      origin at the real repo URL. The tick then stands in a fresh clone.
#   4. render the phase's prompt template fresh at tick time via whitelist-
#      restricted envsubst (only declared config vars expand; literal `$VAR`
#      prose survives), then run the configured agent CLI (claude or codex),
#      re-attached to the phase's named sandbox, prompt passed headless. A model
#      flag is added only when a per-phase pin is set.
#   5. after the agent exits, read the tick outcome (DONE|CLEAN|IDLE|BLOCKED)
#      from the agent transcript tail and record its final context-window token
#      count (best-effort, per-CLI) as a greppable `LOOP_TOKENS:` line; an
#      unparseable/absent count is `UNKNOWN` and never affects status or exit.
#
# Every tick ends by writing exactly one greppable `LOOP_STATUS:` line as the
# tail of its per-tick log. The operator and clock only ever read that line.
#
# Real-environment mutation stays out of tests by construction: under the test
# harness gh/sbx/docker resolve to journaling stubs on PATH, $HOME/$TMPDIR are
# throwaway temp dirs, and git runs against local file:// fixtures.
set -euo pipefail

# --- config ------------------------------------------------------------------
# The engine reads its target repo's config from $WC_CONFIG (default: the
# `config` installed beside this script). There is deliberately NO fallback to
# config.example: an installed engine must run against its OWN repo's values,
# never the packaged the target repo example. A missing or unreadable config is a
# loud, logged BLOCK (block_missing_config), never a silent set -e death.
wc_here="$(cd "$(dirname "$0")" && pwd)"
WC_CONFIG="${WC_CONFIG:-$wc_here/config}"

config_ok=1
if [ -f "$WC_CONFIG" ] && [ -r "$WC_CONFIG" ]; then
  set +e
  # shellcheck source=/dev/null
  . "$WC_CONFIG"
  src_rc=$?
  set -e
  [ "$src_rc" -eq 0 ] || config_ok=0
else
  config_ok=0
fi

# The exact, ordered set of variables envsubst is allowed to expand. Anything
# else — including literal shell examples like `--body "$BODY"` in prompt prose —
# survives untouched. Single-quoted on purpose (envsubst, not the shell, reads it).
# shellcheck disable=SC2016
WC_RENDER_WHITELIST='${REPO_SLUG} ${LABEL_PREFIX} ${BRANCH_PREFIX} ${REPO_URL} ${VERIFY_CMDS} ${VERIFY_BASELINE}'

# Locks older than this many minutes are treated as crash debris and cleared.
STALE_LOCK_MINUTES=180

if [ "$config_ok" -eq 1 ]; then
  repo="${REPO_SLUG:-whitecastle}"
  label_prefix="${LABEL_PREFIX:-AFK}"
  branch_prefix="${BRANCH_PREFIX:-afk}"
  repo_url="${REPO_URL:-}"

  # Config vars a prompt template may reference. Resolved with defaults and
  # exported so the whitelist-restricted envsubst render (render_prompt) sees them.
  REPO_SLUG="$repo"
  LABEL_PREFIX="$label_prefix"
  BRANCH_PREFIX="$branch_prefix"
  REPO_URL="$repo_url"
  VERIFY_CMDS="${VERIFY_CMDS:-}"
  VERIFY_BASELINE="${VERIFY_BASELINE:-}"
  export REPO_SLUG LABEL_PREFIX BRANCH_PREFIX REPO_URL VERIFY_CMDS VERIFY_BASELINE

  # Per-phase agent CLI and optional model pin. An empty pin => no model flag.
  implement_agent="${IMPLEMENT_AGENT:-claude}"
  review_agent="${REVIEW_AGENT:-codex}"
  implement_model="${IMPLEMENT_MODEL:-}"
  review_model="${REVIEW_MODEL:-}"

  loops_dir="$HOME/loops"
  base_clone="$loops_dir/$repo-base"
  quarantine_dir="$loops_dir/quarantine"
  log_dir="$HOME/.whitecastle/$repo/logs"
else
  # No usable config: the only knowable log location is a default under HOME.
  # Every requested phase still gets a logged BLOCKED tick (see main).
  log_dir="$HOME/.whitecastle/logs"
fi

# --- helpers -----------------------------------------------------------------

# owner/name from a clone URL, for `gh --repo` (mirrors setup.sh). Tolerates a
# trailing .git and any scheme; empty in => empty out, so the gate can fall back
# to a bare query rather than pass an empty --repo.
repo_nwo_from_url() {
  rn_u="${1%.git}"
  rn_u="${rn_u#*://}"                          # drop scheme://
  case "$rn_u" in */*) rn_u="${rn_u#*/}" ;; esac  # drop host
  printf '%s' "$rn_u" | awk -F/ 'NF>=2{print $(NF-1)"/"$NF; next}{print $NF}'
}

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

# Render a phase's prompt template fresh at tick time. Only the whitelisted
# variables expand; literal `$VAR` prose in the template survives untouched.
# Prints the rendered prompt on stdout; returns non-zero if the template or
# envsubst is missing so the caller can BLOCK rather than dispatch a blank prompt.
render_prompt() {
  phase_tpl="$wc_here/prompts/$1.md"
  [ -f "$phase_tpl" ] || return 1
  command -v envsubst >/dev/null 2>&1 || return 2
  envsubst "$WC_RENDER_WHITELIST" <"$phase_tpl"
}

# Read the tick outcome from the agent transcript tail. The prompt instructs the
# agent to end with exactly one `LOOP_STATUS:` line; we take the last one and
# keep only its status word. A transcript with no parseable status means the
# agent produced no verdict -> BLOCKED (a human must look).
extract_status() {
  status_line="$(grep -E 'LOOP_STATUS:' "$1" 2>/dev/null | tail -n 1 || true)"
  status_word="$(printf '%s\n' "$status_line" \
    | sed -E 's/.*LOOP_STATUS:[[:space:]]*([A-Za-z]+).*/\1/')"
  case "$status_word" in
    DONE | CLEAN | IDLE | BLOCKED) printf '%s' "$status_word" ;;
    *) printf 'BLOCKED' ;;
  esac
}

# Best-effort, per-agent-CLI extraction of the agent's final context-window token
# count (or the closest figure the CLI reports) from the transcript. Extraction
# never fails the tick: an unparseable or absent count yields UNKNOWN. Patterns
# match each CLI's own end-of-run usage reporting; confirm on first live run.
extract_tokens() {
  extract_agent="$1"
  extract_file="$2"
  tok=""
  case "$extract_agent" in
    claude)
      # claude reports usage as JSON fields when run with --output-format json;
      # in plain text mode there is no usage line (-> UNKNOWN).
      tok="$(grep -Eio '"(input_tokens|total_tokens)"[[:space:]]*:[[:space:]]*[0-9]+' \
        "$extract_file" 2>/dev/null | grep -Eo '[0-9]+' | tail -n 1 || true)"
      ;;
    codex)
      # codex exec prints a token-usage summary, e.g. "tokens used: 12345".
      tok="$(grep -Eio 'tokens used[^0-9]*[0-9]+' \
        "$extract_file" 2>/dev/null | grep -Eo '[0-9]+' | tail -n 1 || true)"
      ;;
  esac
  # Generic fallback for any CLI that labels a token figure differently.
  if [ -z "$tok" ]; then
    tok="$(grep -Eio 'tokens?[^0-9]{0,24}[0-9]+' \
      "$extract_file" 2>/dev/null | grep -Eo '[0-9]+' | tail -n 1 || true)"
  fi
  if [ -n "$tok" ]; then printf '%s' "$tok"; else printf 'UNKNOWN'; fi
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
  # Name the target repo explicitly with --repo so the query is correct
  # regardless of the process cwd — the clock fires from / or $HOME, never from
  # inside the repo, and a bare `gh issue list` would resolve against cwd. The
  # owner/name is derived from REPO_URL; if it cannot be derived, fall back to a
  # bare query rather than pass an empty --repo.
  nwo="$(repo_nwo_from_url "$repo_url")"
  set +e
  if [ -n "$nwo" ]; then
    queue="$(gh issue list --label "$label_prefix:$phase" --repo "$nwo" --state open \
      --json number --jq '.[].number' 2>>"$log")"
  else
    queue="$(gh issue list --label "$label_prefix:$phase" --state open \
      --json number --jq '.[].number' 2>>"$log")"
  fi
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
  # move/re-clone under it so the container is not holding the old tree. Its
  # output is discarded (not folded into the log) so nothing it prints can be
  # mistaken for the agent transcript we grep later.
  if ! sbx stop --name "$sandbox_name" >/dev/null 2>&1; then
    echo "sbx stop returned non-zero (sandbox may not exist yet)" >>"$log"
  fi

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

  # --- render this phase's prompt fresh at tick time ------------------------
  set +e
  prompt="$(render_prompt "$phase")"
  render_rc=$?
  set -e
  if [ "$render_rc" -eq 2 ]; then
    log_status BLOCKED "envsubst not found — install gettext to render prompts"
    return 0
  fi
  if [ "$render_rc" -ne 0 ]; then
    log_status BLOCKED "prompt template missing: $wc_here/prompts/$phase.md"
    return 0
  fi

  # --- select the phase's agent CLI and optional model pin ------------------
  case "$phase" in
    implement) agent="$implement_agent"; model="$implement_model" ;;
    review)    agent="$review_agent";    model="$review_model" ;;
    *)         agent=""; model="" ;;
  esac

  # Build the argv passed to the agent CLI (everything after sbx's `--`). The
  # sandbox already knows which agent it runs (baked in at create), so re-attach
  # by name. A model flag is added ONLY when a per-phase pin is set.
  case "$agent" in
    claude)
      agent_argv=(-p "$prompt" --dangerously-skip-permissions)
      if [ -n "$model" ]; then agent_argv+=(--model "$model"); fi
      ;;
    codex)
      agent_argv=(exec --dangerously-bypass-approvals-and-sandbox "$prompt")
      if [ -n "$model" ]; then agent_argv+=(-m "$model"); fi
      ;;
    *)
      log_status BLOCKED "unknown agent '$agent' for $phase (expected claude or codex)"
      return 0
      ;;
  esac

  # --- run the agent, re-attached to the phase's named sandbox --------------
  # The transcript is captured to a sidecar (never folded into the log) so the
  # agent's own LOOP_STATUS lines cannot be confused with the engine's single
  # terminal one. The agent's exit code is recorded but never decides the tick:
  # the outcome comes from the transcript tail.
  transcript="${log%.log}.transcript"
  echo "running $agent in sandbox $sandbox_name (transcript: $transcript)" >>"$log"
  set +e
  sbx run --name "$sandbox_name" -- "${agent_argv[@]}" >"$transcript" 2>&1
  agent_rc=$?
  set -e
  echo "agent ($agent) exited $agent_rc" >>"$log"

  # --- outcome + token cost -------------------------------------------------
  status="$(extract_status "$transcript")"
  tokens="$(extract_tokens "$agent" "$transcript")"
  echo "LOOP_TOKENS: $tokens" >>"$log"
  log_status "$status" "$phase via $agent (agent exit $agent_rc)"
  return 0
}

# --- missing config ----------------------------------------------------------
# With no usable config the engine cannot derive the target repo, so it cannot
# tick — but it must never die silently under set -e at the config source (the
# exact failure mode issue #1 exists to eliminate). Instead, each requested phase
# gets a logged tick under the default HOME log dir ending LOOP_STATUS: BLOCKED,
# so the operator (and the clock's own logs) can always see why nothing happened.
block_missing_config() {
  if [ "$#" -eq 0 ]; then
    set -- implement review
  fi
  for bmc_phase in "$@"; do
    case "$bmc_phase" in
      implement | review) : ;;
      *) continue ;;
    esac
    mkdir -p "$log_dir"
    bmc_log="$log_dir/$(date +%Y%m%d-%H%M%S)-$bmc_phase.log"
    {
      echo "White Castle tick starting (phase=$bmc_phase)"
      echo "config missing or unreadable: $WC_CONFIG"
      echo "LOOP_STATUS: BLOCKED — config missing or unreadable ($WC_CONFIG); run setup"
    } >>"$bmc_log"
    tail -n 1 "$bmc_log"
  done
}

# --- dispatch ----------------------------------------------------------------
# Each phase runs in its own subshell so its lock trap and vars are isolated.
main() {
  if [ "$config_ok" -ne 1 ]; then
    block_missing_config "$@"
    return 0
  fi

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
