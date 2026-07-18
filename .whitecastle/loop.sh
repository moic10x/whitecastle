#!/usr/bin/env bash
#
# White Castle engine — tick lifecycle (issues #3, #4).
#
# The clock fires this on a schedule with NO knowledge of previous triggers.
# One no-arg invocation dispatches both phases (implement + review) in parallel,
# each as its own tick with its own lock, log, tick path, and sandbox.
# Explicit `implement`/`review` arguments drive a single phase by hand.
# `status` (issue #38) is a third, read-only entry point: a one-screen ops
# digest (last tick + timestamp, queue depth, blocked issues, 7-day token
# totals) that takes no lock and touches no clone, sandbox, or agent.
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
#      flag is added only when a per-phase pin is set. codex's raw stdout IS the
#      transcript, unchanged from before. claude (issue #67) is invoked with
#      --output-format json, so its raw stdout is captured to a JSON sidecar
#      instead, and the human-readable transcript is DERIVED from the sidecar's
#      `.result` field via jq — so step 5 below and the operator keep reading
#      exactly the plain text they always have, for both agents alike.
#   5. after the agent exits, read the tick outcome (DONE|CLEAN|IDLE|BLOCKED|RETRY)
#      from the agent transcript tail and record its final context-window token
#      count (best-effort, per-CLI) as a greppable `LOOP_TOKENS:` line; an
#      unparseable/absent count is `UNKNOWN` and never affects status or exit.
#      Token extraction reads the codex transcript but the claude JSON sidecar
#      (issue #67) — the one file each agent's own `wc_agent … tokens` op
#      actually knows how to parse.
#      The RETRY outcome (issue #54) — a verdict-less transcript from an agent
#      that also exited non-zero — is defined canonically under LOOP_STATUS in
#      CONTEXT.md and inferred in extract_status below. "Verdict-less" is judged
#      against the agent's OWN output: a CLI (codex) that echoes the whole
#      rendered prompt into the transcript first has that echoed copy — and its
#      literal LOOP_STATUS examples — skipped before the search, so an echoed
#      example can never masquerade as the verdict (issue #62). Unlike BLOCKED
#      it needs no human, so a RETRY tick never runs the relabel check below
#      and is never counted among the label_prefix:blocked issues.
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
WC_RENDER_WHITELIST='${REPO_SLUG} ${LABEL_PREFIX} ${BRANCH_PREFIX} ${REPO_URL} ${GUARD_TEXT}'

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
  # Verification is deliberately NOT here: it has no config knob at all. The
  # prompts instruct the agent to discover the target repo's own documented
  # verification fresh each tick (AGENTS.md/CONTRIBUTING/manifests in that
  # tick's clone), so nothing snapshotted at install time can ever go stale.
  export REPO_SLUG LABEL_PREFIX BRANCH_PREFIX REPO_URL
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
#
# GUARD_TEXT (issue #32) is derived fresh per phase via the shared lib's
# wc_guard_text, which reads $self_hosted (set by wc_load_config from the
# SELF_HOSTED config knob): the payload-protection guard by default, or the
# self-hosting guard when this installation's target repo is White Castle's
# own source repo.
render_prompt() {
  phase_tpl="$wc_here/prompts/$1.md"
  [ -f "$phase_tpl" ] || return 1
  command -v envsubst >/dev/null 2>&1 || return 2
  GUARD_TEXT="$(wc_guard_text "$1")"
  export GUARD_TEXT
  envsubst "$WC_RENDER_WHITELIST" <"$phase_tpl"
}

# Read the tick outcome from the agent transcript tail. The prompt instructs the
# agent to end with exactly one `LOOP_STATUS:` line; we take the last one and
# keep only its status word. The second argument is the agent CLI's own exit
# code ($agent_rc from the sbx exec call) and is REQUIRED — it disambiguates a
# verdict-less transcript into RETRY vs BLOCKED (issue #54; see LOOP_STATUS in
# CONTEXT.md for the canonical definition):
#   - no parseable status line + non-zero agent exit -> RETRY. This is an
#     INFERENCE, not a verified fact: a non-zero exit with no verdict is only a
#     proxy for "the agent died before doing any work" (e.g. an overloaded-API
#     HTTP 529 mid-run). The engine does NOT check whether GitHub state changed.
#   - no parseable status line + zero agent exit -> BLOCKED (the agent exited
#     cleanly but produced no verdict at all, which does need a human);
#   - an explicit but unrecognized status word -> BLOCKED regardless of exit
#     code (conservative: a word we don't understand is not a retryable case).
#
# The third argument, $es_prompt, is the exact rendered prompt text the agent
# was invoked with (run_phase's own $prompt) and is OPTIONAL. It exists because
# some agent CLIs (codex) echo the ENTIRE rendered prompt into the transcript
# ahead of their own output, and every prompt's "## End of run" section spells
# the LOOP_STATUS vocabulary out as literal examples (e.g. `LOOP_STATUS:
# BLOCKED — <what a human must fix>`). A plain whole-transcript "take the last
# match" grep can therefore pick up that echoed EXAMPLE as the verdict: on a
# mid-run kill (agent exit non-zero, no real verdict ever written) the echoed
# `BLOCKED` example was the last match, so the transcript read as an explicit
# BLOCKED and the RETRY inference above was never reached — exactly the
# opposite of what a transient crash should do (issue #62).
#
# "Verdict-less" must be judged against the agent's OWN output, not the raw
# transcript. When a prompt is passed, its own last non-blank line (the tail of
# its "## End of run" examples) is searched for INSIDE the transcript; the
# first match is the END of the echoed copy (the prompt is echoed once, before
# any real agent output), so only text strictly AFTER it is eligible to supply
# a verdict. A CLI that never echoes the prompt (claude) — or no prompt passed
# at all — leaves no match, and the search silently falls back to the whole
# transcript, unchanged from before #62.
#
# That fallback is silent on purpose for claude (or no prompt at all) — it is
# the documented, expected shape, not a regression. But the SAME fallback also
# fires if a future codex build ever reformats its echo enough that this exact
# tail line stops appearing verbatim, and that case gets no signal by default:
# RETRY would go quietly unreachable on codex again, exactly like before #62,
# with nothing to grep for. To tell the two apart without knowing which CLI
# ran, also check for the prompt's own FIRST non-blank line: if THAT shows up
# in the transcript but the tail doesn't, an echo genuinely happened here and
# just lost its anchor — worth a log line so a format change surfaces instead
# of regressing silently. If neither end of the prompt appears, nothing was
# ever echoed (the claude case) and nothing is logged.
extract_status() {
  es_transcript="$1"
  es_agent_rc="${2:?extract_status: missing agent exit code}"
  es_prompt="${3:-}"

  es_search_from=1
  if [ -n "$es_prompt" ]; then
    es_anchor="$(printf '%s\n' "$es_prompt" | awk 'NF { line = $0 } END { print line }')"
    if [ -n "$es_anchor" ]; then
      es_anchor_ln="$(grep -Fn -- "$es_anchor" "$es_transcript" 2>/dev/null \
        | head -n 1 | cut -d: -f1 || true)"
      if [ -n "$es_anchor_ln" ]; then
        es_search_from=$((es_anchor_ln + 1))
      else
        es_head="$(printf '%s\n' "$es_prompt" | awk 'NF { print; exit }')"
        if [ -n "$es_head" ] && grep -Fq -- "$es_head" "$es_transcript" 2>/dev/null; then
          echo "extract_status: prompt echo found in $es_transcript but its anchor (last) line is missing — the agent CLI's echo format may have changed, RETRY may be unreachable again (issue #62 regression check)" >>"$log"
        fi
      fi
    fi
  fi

  status_line="$(tail -n "+$es_search_from" "$es_transcript" 2>/dev/null \
    | grep -E 'LOOP_STATUS:' | tail -n 1 || true)"
  status_word="$(printf '%s\n' "$status_line" \
    | sed -E 's/.*LOOP_STATUS:[[:space:]]*([A-Za-z]+).*/\1/')"
  case "$status_word" in
    DONE | CLEAN | IDLE | BLOCKED) printf '%s' "$status_word" ;;
    '')
      if [ "$es_agent_rc" -ne 0 ]; then
        printf 'RETRY'
      else
        printf 'BLOCKED'
      fi
      ;;
    *) printf 'BLOCKED' ;;
  esac
}

# Best-effort, strictly per-agent-CLI extraction of the agent's final token count
# from $et_file, via the one per-agent table (wc_agent). $et_file is whichever
# file that agent's own `tokens` op actually reads — the plain-text transcript
# for codex, but the raw JSON sidecar for claude (issue #67; run_phase below
# picks the right one per agent). Extraction never fails the tick: an absent or
# unparseable count — including for an agent the table does not know — yields
# UNKNOWN. There is no generic any-CLI grep: only a pattern owned by the
# configured CLI is trusted, so transcript prose that merely mentions "tokens"
# can never be mistaken for a usage figure.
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

  # claude's transcript is DERIVED from a JSON sidecar via jq (issue #67,
  # below) — a real prerequisite, not a best-effort one like token extraction,
  # since a missing jq would otherwise silently degrade to an empty transcript
  # and misread as BLOCKED/RETRY. Checked here, before any sandbox work is
  # spent, so a missing jq BLOCKs loudly up front instead of wasting a live
  # agent run. codex never touches jq, so this check is scoped to claude only
  # and the codex dispatch path below is completely unaffected.
  if [ "$agent" = "claude" ] && ! command -v jq >/dev/null 2>&1; then
    log_status BLOCKED "jq not found — required to derive the claude transcript from its JSON sidecar (issue #67); install jq (see README.md / docs/cli-shapes.md)"
    return 0
  fi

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
  # as the first positional. Output is captured to a sidecar (never folded into
  # the log) so the agent's own LOOP_STATUS lines cannot be confused with the
  # engine's single terminal one. The agent's exit code is recorded but never
  # decides the tick: the outcome comes from the transcript tail.
  #
  # codex's raw stdout IS the plain-text transcript, exactly as before this
  # branch existed — this path is byte-for-byte unchanged (issue #67).
  #
  # claude (issue #67, follow-up to #64) is invoked with --output-format json
  # (`wc_agent claude argv` above), so its raw stdout is a single JSON document,
  # not plain text: it is captured to a JSON SIDECAR ($sidecar, never the
  # transcript path) and the human-readable transcript is then DERIVED from the
  # sidecar's `.result` field via jq, run on the HOST against the captured file
  # (jq needs no sandbox access). extract_status below and the operator reading
  # the transcript by hand therefore see exactly the plain text they always
  # have; `wc_agent claude tokens` is the only thing that reads $sidecar
  # directly. stderr goes to the tick log rather than the sidecar (unlike
  # codex's combined capture) so a diagnostic on stderr can never corrupt the
  # JSON jq is about to parse.
  transcript="${log%.log}.transcript"
  if [ "$agent" = "claude" ]; then
    sidecar="${log%.log}.claude.json"
    echo "running $agent in sandbox $sandbox_name (sidecar: $sidecar, transcript: $transcript)" >>"$log"
    set +e
    sbx exec "$sandbox_name" "$agent" "${agent_argv[@]}" >"$sidecar" 2>>"$log"
    agent_rc=$?
    set -e
    if ! jq -r '.result // empty' "$sidecar" >"$transcript" 2>>"$log"; then
      echo "jq failed to derive a transcript from $sidecar (missing/invalid JSON) — transcript left empty" >>"$log"
      : >"$transcript"
    fi
  else
    echo "running $agent in sandbox $sandbox_name (transcript: $transcript)" >>"$log"
    set +e
    sbx exec "$sandbox_name" "$agent" "${agent_argv[@]}" >"$transcript" 2>&1
    agent_rc=$?
    set -e
  fi
  echo "agent ($agent) exited $agent_rc" >>"$log"

  # --- outcome + token cost -------------------------------------------------
  # $prompt (rendered above) is passed through so extract_status can skip past
  # a codex-style echoed copy of it rather than reading the echo's own
  # LOOP_STATUS examples as the verdict (issue #62). extract_status always
  # reads the plain-text $transcript (derived for claude, raw for codex) —
  # only token extraction differs per agent below (issue #67): claude's usage
  # figures live in $sidecar, never in the derived transcript text.
  status="$(extract_status "$transcript" "$agent_rc" "$prompt")"
  if [ "$agent" = "claude" ]; then
    tokens="$(extract_tokens "$agent" "$sidecar")"
  else
    tokens="$(extract_tokens "$agent" "$transcript")"
  fi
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

# --- status: one-screen read-only ops digest (issue #38) ---------------------
# `loop.sh status` prints, per phase: the newest log's tail LOOP_STATUS line
# plus a display timestamp, the current label-queue depth, and a 7-day
# LOOP_TOKENS total (UNKNOWN ticks counted separately, never summed in) — plus
# the label_prefix:blocked issues, which are not per-phase (one blocked label
# covers both). Deliberately read-only: no lock, no ensure_base_clone, no sbx,
# no agent — only gh queries (the same read-only network call the empty-queue
# gate already makes) and local log parsing. Every helper degrades to a
# labeled "unknown"/"none"/"no ticks yet" rather than erroring, so a fresh
# install with no logs, a missing config, or a failed gh query all print a
# sane report instead of dying under set -e.

# Newest log for a phase, or empty when the phase has never ticked.
newest_status_log() {
  find "$log_dir" -maxdepth 1 -name "*-$1.log" 2>/dev/null | sort | tail -n 1
}

# A log filename's embedded YYYYMMDD-HHMMSS timestamp, reformatted for display
# ("YYYY-MM-DD HH:MM:SS"). Display-only and best-effort: an unexpected shape
# falls back to the raw string rather than failing.
format_log_timestamp() {
  flt_raw="$1"
  case "$flt_raw" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9])
      printf '%s-%s-%s %s:%s:%s' \
        "${flt_raw:0:4}" "${flt_raw:4:2}" "${flt_raw:6:2}" \
        "${flt_raw:9:2}" "${flt_raw:11:2}" "${flt_raw:13:2}"
      ;;
    *) printf '%s' "$flt_raw" ;;
  esac
}

# "last tick" line for one phase: the newest log's tail LOOP_STATUS line plus
# its display timestamp, or "no ticks yet" when the phase has never run. Always
# the newest log regardless of age — unlike the 7-day token window below, a
# stale last-tick status is still the operator-relevant fact.
last_tick_summary() {
  lts_log="$(newest_status_log "$1")"
  if [ -z "$lts_log" ]; then
    printf 'no ticks yet'
    return 0
  fi
  lts_line="$(grep -E 'LOOP_STATUS:' "$lts_log" 2>/dev/null | tail -n 1 || true)"
  [ -n "$lts_line" ] || lts_line="LOOP_STATUS: UNKNOWN (no status line found in log)"
  lts_base="$(basename "$lts_log")"
  lts_ts="${lts_base%-"$1".log}"
  printf '%s (%s)' "$lts_line" "$(format_log_timestamp "$lts_ts")"
}

# Open-issue count for a label. "unknown (...)" — never a crash — when the
# repo can't be named (empty nwo) or the gh query itself fails.
label_queue_count() {
  lqc_label="$1"
  lqc_nwo="$2"
  if [ -z "$lqc_nwo" ]; then
    printf 'unknown (cannot derive owner/repo from REPO_URL)'
    return 0
  fi
  set +e
  lqc_q="$(gh issue list --label "$lqc_label" --repo "$lqc_nwo" --state open \
    --json number --jq '.[].number' 2>/dev/null)"
  lqc_rc=$?
  set -e
  if [ "$lqc_rc" -ne 0 ]; then
    printf 'unknown (gh query failed)'
    return 0
  fi
  if [ -z "$lqc_q" ]; then
    printf '0 open'
  else
    printf '%s open' "$(printf '%s\n' "$lqc_q" | grep -c .)"
  fi
}

# The label_prefix:blocked issues, numbered ascending, or "none"/"unknown (...)".
# Not per-phase: one blocked label covers issues handed off from either phase.
blocked_issue_summary() {
  bis_nwo="$1"
  if [ -z "$bis_nwo" ]; then
    printf 'unknown (cannot derive owner/repo from REPO_URL)'
    return 0
  fi
  set +e
  bis_q="$(gh issue list --label "$label_prefix:blocked" --repo "$bis_nwo" --state open \
    --json number --jq '.[].number' 2>/dev/null)"
  bis_rc=$?
  set -e
  if [ "$bis_rc" -ne 0 ]; then
    printf 'unknown (gh query failed)'
    return 0
  fi
  if [ -z "$bis_q" ]; then
    printf 'none'
    return 0
  fi
  bis_list=""
  while IFS= read -r bis_i; do
    [ -n "$bis_i" ] || continue
    bis_list="${bis_list:+$bis_list, }#$bis_i"
  done <<EOF
$(printf '%s\n' "$bis_q" | sort -n)
EOF
  printf '%s issue(s): %s' "$(printf '%s\n' "$bis_q" | grep -c .)" "$bis_list"
}

# "N days ago" as a YYYYMMDD-HHMMSS string — the same fixed-width shape as a
# log filename's timestamp prefix, so recency (timestamp_is_recent) is a plain
# lexicographic string compare rather than per-log epoch parsing, which is the
# one thing BSD/macOS `date` and GNU `date` cannot agree on the flags for.
# Tries BSD/macOS `-v` first, falls back to GNU `-d`.
days_ago_timestamp() {
  if date -v-"$1"d +%Y%m%d-%H%M%S >/dev/null 2>&1; then
    date -v-"$1"d +%Y%m%d-%H%M%S
  else
    date -d "-$1 days" +%Y%m%d-%H%M%S
  fi
}

# True if timestamp <ts> is >= <cutoff> (both YYYYMMDD-HHMMSS, same width):
# sorting the pair lexicographically puts the more-recent one last.
timestamp_is_recent() {
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort | tail -n 1)" = "$1" ]
}

# 7-day LOOP_TOKENS total for a phase, summed from logs whose filename
# timestamp falls within the window. UNKNOWN ticks are counted separately and
# NEVER summed in — an UNKNOWN figure must never silently read as 0 tokens.
# "none" when the phase has no in-window logs with any LOOP_TOKENS line at all
# (e.g. every recent tick was a gated IDLE/BLOCKED, which never write one).
phase_token_summary() {
  pts_phase="$1"
  pts_cutoff="$(days_ago_timestamp 7)"
  pts_sum=0
  pts_known=0
  pts_unknown=0
  while IFS= read -r pts_log; do
    [ -n "$pts_log" ] || continue
    pts_base="$(basename "$pts_log")"
    pts_ts="${pts_base%-"$pts_phase".log}"
    timestamp_is_recent "$pts_ts" "$pts_cutoff" || continue
    pts_tok="$(grep -E '^LOOP_TOKENS:' "$pts_log" 2>/dev/null | tail -n 1 \
      | sed -E 's/^LOOP_TOKENS:[[:space:]]*//')"
    [ -n "$pts_tok" ] || continue
    case "$pts_tok" in
      UNKNOWN) pts_unknown=$((pts_unknown + 1)) ;;
      *[!0-9]*) : ;; # defensive: not a plain integer — no signal, not counted either way
      *) pts_sum=$((pts_sum + pts_tok)); pts_known=$((pts_known + 1)) ;;
    esac
  done < <(find "$log_dir" -maxdepth 1 -name "*-$pts_phase.log" 2>/dev/null | sort)
  if [ "$pts_known" -eq 0 ] && [ "$pts_unknown" -eq 0 ]; then
    printf 'none'
  else
    printf '%s (%s tick(s); %s UNKNOWN)' "$pts_sum" "$pts_known" "$pts_unknown"
  fi
}

# The command itself: prints the digest to stdout and returns 0 always — a
# read-only report never fails the invocation, it just says what it could not
# determine.
cmd_status() {
  echo "White Castle status — ${repo_slug:-(unknown)}"
  if [ "$WC_CONFIG_OK" -ne 1 ]; then
    echo "config missing or unreadable ($WC_CONFIG) — showing best-effort defaults"
  fi
  echo

  cst_nwo=""
  if [ -n "${repo_url:-}" ]; then
    cst_nwo="$(repo_nwo_from_url "$repo_url")"
  fi

  for cst_phase in implement review; do
    echo "$cst_phase:"
    echo "  last tick: $(last_tick_summary "$cst_phase")"
    echo "  queue:     $(label_queue_count "$label_prefix:$cst_phase" "$cst_nwo")"
    echo "  tokens 7d: $(phase_token_summary "$cst_phase")"
    echo
  done

  echo "blocked ($label_prefix:blocked): $(blocked_issue_summary "$cst_nwo")"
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
  # `status` is read-only and runs regardless of config state (it reports a
  # missing/unreadable config itself, degrading gracefully) — checked before
  # the config gate below, and never goes through block_missing_config or a
  # locked run_phase subshell.
  if [ "$#" -ge 1 ] && [ "$1" = "status" ]; then
    cmd_status
    return $?
  fi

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
      echo "unknown phase: $phase (expected implement, review, status, or no argument)" >&2
      return 2
      ;;
  esac
}

main "$@"
