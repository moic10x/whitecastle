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
#      A BLOCKED outcome gets one more check (issue #27): if the presumed
#      issue still carries the phase label — the prompt's relabel-to-blocked
#      hand-off did not run — a warning is logged and folded into the tail
#      LOOP_STATUS detail, best-effort and never fatal to the tick.
#
# Every tick ends by writing exactly one greppable `LOOP_STATUS:` line as the
# tail of its per-tick log. The operator and clock only ever read that line.
#
# Real-environment mutation stays out of tests by construction: under the test
# harness gh/sbx resolve to journaling stubs on PATH, $HOME/$TMPDIR are
# throwaway temp dirs, and git runs against local file:// fixtures.
set -euo pipefail

# --- config ------------------------------------------------------------------
# The engine reads its target repo's config from $WC_CONFIG (default: the
# `config` installed beside this script) via the shared payload lib. There is
# deliberately NO fallback to config.example: an installed engine must run
# against its OWN repo's values, never the packaged the target repo example. A
# missing or unreadable config is a loud, logged BLOCK (block_missing_config),
# never a silent set -e death.
wc_here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=.whitecastle/lib.sh
. "$wc_here/lib.sh"

# Config sourcing, defaults, phase derivations, the base-clone, and the per-agent
# table all live in lib.sh (single-sourced with setup.sh). wc_load_config sets
# WC_CONFIG_OK plus every config-derived path used below.
wc_load_config

# The exact, ordered set of variables envsubst is allowed to expand. Anything
# else — including literal shell examples like `--body "$BODY"` in prompt prose —
# survives untouched. Single-quoted on purpose (envsubst, not the shell, reads it).
# shellcheck disable=SC2016
WC_RENDER_WHITELIST='${REPO_SLUG} ${LABEL_PREFIX} ${BRANCH_PREFIX} ${REPO_URL} ${VERIFY_CMDS} ${VERIFY_BASELINE}'

# Locks older than this many minutes are treated as crash debris and cleared.
STALE_LOCK_MINUTES=180

if [ "$WC_CONFIG_OK" -eq 1 ]; then
  # Config vars a prompt template may reference. Resolved with defaults (via
  # wc_load_config) and exported so the whitelist-restricted envsubst render
  # (render_prompt) sees them.
  REPO_SLUG="$repo_slug"
  LABEL_PREFIX="$label_prefix"
  BRANCH_PREFIX="$branch_prefix"
  REPO_URL="$repo_url"
  VERIFY_CMDS="${VERIFY_CMDS:-}"
  VERIFY_BASELINE="${VERIFY_BASELINE:-}"
  export REPO_SLUG LABEL_PREFIX BRANCH_PREFIX REPO_URL VERIFY_CMDS VERIFY_BASELINE
fi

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

# (ensure_base_clone lives in lib.sh, shared with setup.sh: the guarded-move
# create + fetch, with git's output redirected to the per-tick log passed below.)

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

# Best-effort, strictly per-agent-CLI extraction of the agent's final token count
# from the transcript, via the one per-agent table (wc_agent). Extraction never
# fails the tick: an absent or unparseable count — including for an agent the
# table does not know — yields UNKNOWN. There is no generic any-CLI grep: only a
# pattern owned by the configured CLI is trusted, so transcript prose that merely
# mentions "tokens" can never be mistaken for a usage figure.
extract_tokens() {
  et_agent="$1"
  et_file="$2"
  set +e
  et_tok="$(wc_agent "$et_agent" tokens "$et_file" 2>/dev/null)"
  set -e
  if [ -n "$et_tok" ]; then printf '%s' "$et_tok"; else printf 'UNKNOWN'; fi
}

# Best-effort post-BLOCKED check (issue #27): both prompts' terminal hand-off
# (implement's dependency/verification block, review's two-strike bounce)
# requires relabeling the picked issue off "$label_prefix:$phase" onto
# "$label_prefix:blocked" before ending BLOCKED — prompt prose alone, which QA
# caught the agent skipping in live use (issue #20's exact failure mode
# recurring, because nothing on the engine side ever verified it). A BLOCKED
# tick whose presumed issue — the lowest-numbered, oldest pick per the prompts'
# own selection rule — still carries the phase label gets surfaced: either the
# hand-off was skipped (the #27 failure) or the tick blocked before selecting
# an issue at all (crash, unparseable status, dirty tree). The warning names
# both causes; either way the issue is still queued for the next trigger.
# Prints one warning line on stdout when that is true (nothing otherwise); the
# caller folds it into the log and the tail LOOP_STATUS detail, the one line
# the operator/clock actually reads. A direct `gh api` label fetch for the
# single presumed issue, deliberately distinct from the gate's `gh issue list`.
# Never fails the tick: a query failure just skips the check, same best-effort
# contract as extract_tokens.
check_relabel_on_block() {
  crob_phase="$1"
  crob_label_prefix="$2"
  crob_queue="$3"
  crob_nwo="$4"
  crob_log="$5"
  set +e
  crob_issue="$(printf '%s\n' "$crob_queue" | sort -n | head -n 1)"
  set -e
  if [ -z "$crob_issue" ]; then
    return 0
  fi
  set +e
  crob_labels="$(gh api "repos/$crob_nwo/issues/$crob_issue/labels" --jq '.[].name' 2>>"$crob_log")"
  set -e
  if printf '%s\n' "$crob_labels" | grep -qxF "$crob_label_prefix:$crob_phase"; then
    printf 'issue #%s still carries %s:%s after a BLOCKED tick — either the agent declared a block but skipped relabel-on-block (#27), or the tick blocked before an issue was selected (crash, unparseable status, dirty tree)' \
      "$crob_issue" "$crob_label_prefix" "$crob_phase"
  fi
  return 0
}

# --- one tick ----------------------------------------------------------------
# Always invoked inside a subshell (see main), so its `trap ... EXIT` and its
# non-local vars are scoped to that subshell and cannot bleed across phases.
run_phase() {
  phase="$1"

  # Phase derivations come from the shared lib (single-sourced with setup.sh).
  tick_path="$(tick_path_for "$phase")"
  sandbox_name="$(sandbox_for "$phase")"
  lock="$(lock_path_for "$phase")"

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
  echo "White Castle tick starting (repo=$repo_slug phase=$phase)" >>"$log"

  # --- empty-queue gate -----------------------------------------------------
  # Read the phase's label queue from the host. Oldest-first selection is the
  # agent's concern (issue #4); here we only need presence/absence + errors.
  # Name the target repo explicitly with --repo so the query is correct
  # regardless of the process cwd — the clock fires from / or $HOME, never from
  # inside the repo, and a bare `gh issue list` would resolve against cwd and
  # could silently query some other repo's queue. The owner/name is derived from
  # REPO_URL; if it cannot be derived, there is no safe repo to query, so BLOCK
  # (never fall back to a bare, cwd-dependent query).
  nwo="$(repo_nwo_from_url "$repo_url")"
  if [ -z "$nwo" ]; then
    echo "cannot derive owner/name from REPO_URL='$repo_url'" >>"$log"
    log_status BLOCKED "unparseable REPO_URL ('$repo_url') — cannot name a repo queue; fix REPO_URL"
    return 0
  fi

  # Build the gh query argv once; --repo names the target explicitly.
  gate_args=(issue list --label "$label_prefix:$phase" --repo "$nwo" --state open \
    --json number --jq '.[].number')
  set +e
  queue="$(gh "${gate_args[@]}" 2>>"$log")"
  gh_rc=$?
  set -e

  if [ "$gh_rc" -ne 0 ]; then
    echo "queue query failed: gh exited $gh_rc" >>"$log"
    # Exit 127 is command-not-found, not an auth failure: gh is missing from PATH
    # — the classic launchd symptom where the clock runs with a bare system PATH
    # that omits Homebrew. Point at the environment, not gh auth.
    if [ "$gh_rc" -eq 127 ]; then
      gate_hint="gh not found; check the clock's PATH"
    else
      gate_hint="check gh auth"
    fi
    log_status BLOCKED "queue query failed (gh exit $gh_rc) — $gate_hint"
    return 0
  fi

  if [ -z "$queue" ]; then
    log_status IDLE "no $label_prefix:$phase work in queue"
    return 0
  fi

  queue_count="$(printf '%s\n' "$queue" | grep -c .)"
  echo "queue has $queue_count $label_prefix:$phase item(s)" >>"$log"

  # --- non-empty queue: stand up a fresh clone ------------------------------
  # A base-clone origin mismatch is a slug collision with another installation
  # (issue #11): end the tick BLOCKED (loud, logged) rather than fetch/serve the
  # other repo's code, and stand up no sandbox or tick clone.
  set +e
  ensure_base_clone "$log"
  ebc_rc=$?
  set -e
  if [ "$ebc_rc" -ne 0 ]; then
    log_status BLOCKED "base clone $base_clone belongs to a different repo — slug '$repo_slug' collides with another installation; set a unique REPO_SLUG (see log)"
    return 0
  fi

  # The sandbox is permanently bound to the baked tick path; stop it before we
  # move/re-clone under it so the container is not holding the old tree. Its
  # output is discarded (not folded into the log) so nothing it prints can be
  # mistaken for the agent transcript we grep later. Verified shape
  # (docs/cli-shapes.md in the White Castle source repo): `sbx stop SANDBOX`
  # takes the sandbox as a positional —
  # there is no --name flag on `sbx stop` (unlike `sbx run`).
  if ! sbx stop "$sandbox_name" >/dev/null 2>&1; then
    echo "sbx stop returned non-zero (sandbox may not exist yet)" >>"$log"
  fi

  if [ -e "$tick_path" ]; then
    if tree_is_dirty "$tick_path"; then
      mkdir -p "$quarantine_dir"
      # Slug-namespaced so two repos quarantining the same phase in the same
      # second cannot collide (mv onto an existing dir nests trees) and an
      # operator can tell which repo a quarantined tree came from (issue #11).
      q="$quarantine_dir/$repo_slug-$ts-$phase"
      mv "$tick_path" "$q"
      echo "quarantined dirty tick path to $q" >>"$log"
    else
      rm -rf "$tick_path"
      echo "removed clean tick path" >>"$log"
    fi
  fi

  # A clone of the base points origin at the base clone; re-point it at the real
  # repo so the agent's push/gh inside the sandbox reach the true remote.
  #
  # ensure_base_clone's fetch refreshes only the base clone's remote-tracking
  # refs — its local default branch stays frozen at base-creation time — so this
  # clone checks out that stale branch and inherits a stale origin/<branch> too.
  # Bring the tick current against the REAL remote before dispatch, so the agent's
  # preflight/dependency assessment runs on today's <branch> rather than a tree
  # frozen at install time (issue #19). Freshness must not depend on the agent
  # later running its own `git fetch`. A fetch failure — or a fetch that leaves
  # no origin/<branch> to reset to — degrades to the base's state (as
  # ensure_base_clone does) rather than aborting the tick.
  {
    git clone "$base_clone" "$tick_path"
    git -C "$tick_path" remote set-url origin "$repo_url"
    tick_branch="$(git -C "$tick_path" symbolic-ref --short HEAD)"
    # The hard reset only runs when the fetch SUCCEEDED and origin/<branch>
    # actually exists: after a failed fetch the ref is just the base's frozen
    # state (resetting to it changes nothing), and a missing remote-tracking
    # ref — e.g. the remote's default branch renamed away and pruned — would
    # kill the tick under set -e mid-log, with no LOOP_STATUS tail.
    if ! git -C "$tick_path" fetch origin; then
      echo "tick fetch failed (continuing with base clone state)"
    elif ! git -C "$tick_path" rev-parse --verify --quiet "origin/$tick_branch" >/dev/null; then
      echo "origin/$tick_branch not found after fetch (continuing with base clone state)"
    else
      git -C "$tick_path" reset --hard "origin/$tick_branch"
    fi
    echo "fresh clone ready at $tick_path (origin=$repo_url, branch $tick_branch)"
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
  agent="$(agent_for "$phase")"
  model="$(model_for "$phase")"

  # Build the argv passed to the agent CLI (everything after sbx's `--`) via the
  # one per-agent table in the lib, which sets WC_AGENT_ARGV. The sandbox already
  # knows which agent it runs (baked in at create), so re-attach by name; a model
  # flag is added ONLY when a per-phase pin is set. An agent the table does not
  # know returns non-zero, and the tick ends BLOCKED rather than dispatching.
  set +e
  wc_agent "$agent" argv "$prompt" "$model"
  agent_argv_rc=$?
  set -e
  if [ "$agent_argv_rc" -ne 0 ]; then
    log_status BLOCKED "unknown agent '$agent' for $phase (expected claude or codex)"
    return 0
  fi
  agent_argv=("${WC_AGENT_ARGV[@]}")

  # --- append the phase's optional pass-through extra args (issue #42) -------
  # IMPLEMENT_AGENT_ARGS / REVIEW_AGENT_ARGS: a non-empty value is extra argv
  # appended AFTER the table-built flags above (never replacing or reordering
  # them — wc_agent stays the single owner of the base invocation shape). Config
  # is plain sourced shell, so the value is one string: it word-splits on
  # whitespace here (unquoted expansion, deliberately), so flag values containing
  # spaces are unsupported. Empty/unset appends nothing, keeping today's argv
  # byte-for-byte identical.
  extra_args="$(agent_args_for "$phase")"
  if [ -n "$extra_args" ]; then
    set -f  # word-split only, never glob-expand the config string
    # shellcheck disable=SC2206  # deliberate word-splitting of one config string
    agent_argv+=($extra_args)
    set +f
  fi

  # --- run the agent in the phase's named sandbox ---------------------------
  # `sbx exec <sandbox> <agent> <agent argv>` is the non-interactive dispatch
  # shape (docs/cli-shapes.md in the White Castle source repo). `sbx run --name
  # … --` is a pty-oriented *attach*: run headless with stdout piped (exactly how
  # the engine and the clock invoke it) it swallows the agent's output and dies
  # with "inspect exec: context deadline exceeded" (issue #16). `sbx exec` is the
  # non-interactive primitive — it starts a stopped sandbox, passes argv verbatim,
  # and captures stdout cleanly. Unlike `run`, `exec` does not read the sandbox's
  # baked agent, so the agent binary ($agent, claude or codex) is named explicitly
  # as the first positional. The transcript is captured to a sidecar (never folded
  # into the log) so the agent's own LOOP_STATUS lines cannot be confused with the
  # engine's single terminal one. The agent's exit code is recorded but never
  # decides the tick: the outcome comes from the transcript tail.
  transcript="${log%.log}.transcript"
  echo "running $agent in sandbox $sandbox_name (transcript: $transcript)" >>"$log"
  set +e
  sbx exec "$sandbox_name" "$agent" "${agent_argv[@]}" >"$transcript" 2>&1
  agent_rc=$?
  set -e
  echo "agent ($agent) exited $agent_rc" >>"$log"

  # --- outcome + token cost -------------------------------------------------
  status="$(extract_status "$transcript")"
  tokens="$(extract_tokens "$agent" "$transcript")"
  echo "LOOP_TOKENS: $tokens" >>"$log"

  status_detail="$phase via $agent (agent exit $agent_rc)"
  if [ "$status" = "BLOCKED" ]; then
    relabel_warning="$(check_relabel_on_block "$phase" "$label_prefix" "$queue" "$nwo" "$log")"
    if [ -n "$relabel_warning" ]; then
      echo "$relabel_warning" >>"$log"
      status_detail="$status_detail — $relabel_warning"
    fi
  fi
  log_status "$status" "$status_detail"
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
  # An unknown phase must fail as loudly here as it does with a valid config
  # (main's dispatch): a bogus phase is never a silent exit-0 death — it is
  # rejected on stderr and the whole invocation exits non-zero (rc 2).
  bmc_rc=0
  for bmc_phase in "$@"; do
    case "$bmc_phase" in
      implement | review) : ;;
      *)
        echo "unknown phase: $bmc_phase (expected implement or review, or no argument)" >&2
        bmc_rc=2
        continue
        ;;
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
  return "$bmc_rc"
}

# --- dispatch ----------------------------------------------------------------
# Each phase runs in its own subshell so its lock trap and vars are isolated.
main() {
  if [ "$WC_CONFIG_OK" -ne 1 ]; then
    # Preserve block_missing_config's exit code: a known phase logs a BLOCK and
    # returns 0, but an unknown phase returns non-zero so a bogus phase can never
    # exit 0 silently.
    set +e
    block_missing_config "$@"
    bmc_main_rc=$?
    set -e
    return "$bmc_main_rc"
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
