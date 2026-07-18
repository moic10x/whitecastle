# shellcheck shell=bash
#
# White Castle shared payload library (issue #9).
#
# The single source of truth for everything loop.sh and setup.sh would otherwise
# keep "in lockstep" by hand: config sourcing + defaults, the phase derivations
# (tick path, sandbox name, lock path, per-phase agent + model), the guarded-move
# base-clone, and the one per-agent table that knows how each CLI is invoked, how
# its token usage is parsed, and where its credential file lives.
#
# Sourced by both scripts AFTER they set `wc_here` (the directory this payload
# lives in) and `set -euo pipefail`. It defines functions and a couple of
# constants; it runs no logic at source time beyond resolving WC_CONFIG's default.

# The target repo's config path. Both scripts resolve their own location into
# wc_here before sourcing this lib, so the default is the `config` beside them.
# There is deliberately no fallback to config.example: an installation runs
# against its OWN repo's values, never the packaged the target repo example.
# shellcheck disable=SC2154  # wc_here is set by the sourcing script
WC_CONFIG="${WC_CONFIG:-$wc_here/config}"

# --- config sourcing + defaults ----------------------------------------------
# wc_load_config: source $WC_CONFIG if it is readable (setting WC_CONFIG_OK to 1
# on a clean source, 0 otherwise), then resolve every config-derived value with
# its default. Tolerant of an absent/unreadable config so the caller can report
# it rather than die under set -e at the source. Safe to call more than once.
#
# It resolves a family of variables (repo_slug, prefixes, agents, models, paths) that
# the SOURCING script consumes, not this lib, so they read as unused here.
# shellcheck disable=SC2034  # consumed by loop.sh / setup.sh after sourcing
wc_load_config() {
  WC_CONFIG_OK=0
  if [ -f "$WC_CONFIG" ] && [ -r "$WC_CONFIG" ]; then
    set +e
    # shellcheck source=/dev/null
    . "$WC_CONFIG"
    wc_lc_rc=$?
    set -e
    [ "$wc_lc_rc" -eq 0 ] && WC_CONFIG_OK=1
  fi

  label_prefix="${LABEL_PREFIX:-AFK}"
  branch_prefix="${BRANCH_PREFIX:-afk}"
  repo_url="${REPO_URL:-}"
  implement_agent="${IMPLEMENT_AGENT:-claude}"
  review_agent="${REVIEW_AGENT:-codex}"
  implement_model="${IMPLEMENT_MODEL:-}"
  review_model="${REVIEW_MODEL:-}"
  self_hosted="${SELF_HOSTED:-false}"
  implement_agent_args="${IMPLEMENT_AGENT_ARGS:-}"
  review_agent_args="${REVIEW_AGENT_ARGS:-}"

  # REPO_SLUG namespaces every shared resource (base clone, tick paths, locks,
  # sandboxes, logs, the launchd label). A blank slug must NOT collapse to a
  # shared constant that funnels multiple installs into one namespace (the exact
  # collision issue #11 exists to prevent): default it via slug_from_url, so
  # distinct repos get distinct namespaces. The bare literal survives only when
  # no slug is derivable — REPO_URL empty or underivable; in practice the
  # config-missing BLOCKED path, since the wizard refuses a blank REPO_URL —
  # where nothing is ever cloned so a shared name cannot collide.
  if [ -n "${REPO_SLUG:-}" ]; then
    repo_slug="$REPO_SLUG"
  else
    repo_slug="$(slug_from_url "$repo_url")"
    repo_slug="${repo_slug:-whitecastle}"
  fi

  loops_dir="$HOME/loops"
  base_clone="$loops_dir/$repo_slug-base"
  quarantine_dir="$loops_dir/quarantine"

  # With a usable config the logs live under the per-target-repo directory; with
  # none there is no knowable slug, so a default HOME location still gets a log
  # (the engine writes a BLOCKED tick there rather than dying silently).
  if [ "$WC_CONFIG_OK" -eq 1 ]; then
    log_dir="$HOME/.whitecastle/$repo_slug/logs"
  else
    log_dir="$HOME/.whitecastle/logs"
  fi
}

# --- phase derivations -------------------------------------------------------
# The per-phase quintet (tick path, sandbox name, lock path, agent, model),
# derived from config in exactly one place so renaming a scheme means editing
# one file. Callers must have run wc_load_config first.

tick_path_for() { printf '%s' "$loops_dir/$repo_slug-$1"; }
sandbox_for() { printf '%s' "$repo_slug-$branch_prefix-$1"; }
lock_path_for() { printf '%s' "${TMPDIR:-/tmp}/whitecastle-$repo_slug-$1.lock"; }

agent_for() {
  case "$1" in
    implement) printf '%s' "$implement_agent" ;;
    review) printf '%s' "$review_agent" ;;
  esac
}

model_for() {
  case "$1" in
    implement) printf '%s' "$implement_model" ;;
    review) printf '%s' "$review_model" ;;
  esac
}

# --- self-hosting payload guard (issue #32) ----------------------------------
# wc_guard_text <phase>  — the payload-protection guard sentence rendered into
# that phase's prompt via ${GUARD_TEXT} (whitelist-restricted envsubst,
# ADR-0002: one template per phase, no forked templates). Depends on
# $self_hosted, set by wc_load_config; callers must have run it first.
#
# Off (default, SELF_HOSTED unset/false): the standard guard — never edit
# anything under `.whitecastle/`. Correct for every normal target repo, where
# the payload is installed infrastructure, not the thing being built.
#
# On (SELF_HOSTED=true): only correct when this installation's target repo IS
# White Castle's own source repo, where `.whitecastle/` is the payload — the
# product itself. Payload edits are put in scope, but every change must still
# keep verification green before commit, and the installed `.whitecastle/config`
# — the live loop's own configuration — remains off-limits either way.
#
# The trailing scope clause (one issue vs one PR) differs per phase in both
# modes, so it is parameterized rather than duplicated — as is the "in scope
# for this <noun>" fragment in the self-hosted guard, which must say "issue"
# for implement and "PR" for review rather than hard-coding implement's noun
# into the sentence review's rendered prompt also uses.
wc_guard_text() {
  wgt_phase="$1"
  case "$wgt_phase" in
    implement) wgt_scope='never touch files outside the scope of the one issue you pick'; wgt_noun='issue' ;;
    review) wgt_scope='confine every change to the one PR you pick'; wgt_noun='PR' ;;
    *) wgt_scope=''; wgt_noun='change' ;;
  esac
  if [ "${self_hosted:-false}" = "true" ]; then
    # shellcheck disable=SC2016  # backticks are literal markdown in the rendered prose, not command substitution
    printf 'This is White Castle'\''s own source repo: the `.whitecastle/` payload is the product itself, so payload edits are in scope for this %s. Every change must still keep verification green before you commit, and the installed `.whitecastle/config` file — this live loop'\''s own configuration — is still never edited. Still %s.' \
      "$wgt_noun" "$wgt_scope"
  else
    # shellcheck disable=SC2016  # backticks are literal markdown in the rendered prose, not command substitution
    printf 'Never edit anything under `.whitecastle/`, and %s.' "$wgt_scope"
  fi
}

# agent_args_for <phase>  — the phase's raw IMPLEMENT_AGENT_ARGS/REVIEW_AGENT_ARGS
# pass-through string (issue #42), unsplit. Empty when unset/blank, exactly like
# model_for. The caller word-splits it (deliberately, per config: config is plain
# sourced shell, so the value is one string and flag values containing spaces are
# unsupported).
agent_args_for() {
  case "$1" in
    implement) printf '%s' "$implement_agent_args" ;;
    review) printf '%s' "$review_agent_args" ;;
  esac
}

# --- owner/name from a clone URL, for `gh --repo` ----------------------------
# Handles both remote forms the host's git/gh may be authenticated for:
#   * https://host/owner/repo(.git)        (host separated by '/')
#   * scp-style git@host:owner/repo(.git)  (host separated by ':')
# Tolerates a trailing .git, any scheme, and an embedded user@. Empty in =>
# empty out, so a caller can detect an underivable URL and refuse to run rather
# than query the wrong repo.
repo_nwo_from_url() {
  rn_u="${1%.git}"
  rn_u="${rn_u#*://}"          # drop scheme:// (https://, ssh://) if present
  rn_u="${rn_u#*@}"            # drop any user@ (git@host:..., https://user@host/...)
  case "$rn_u" in
    *:*) rn_u="${rn_u#*:}" ;;  # scp-style host:owner/repo -> drop the host:
    */*) rn_u="${rn_u#*/}" ;;  # https host/owner/repo     -> drop the host/
  esac
  printf '%s' "$rn_u" | awk -F/ 'NF>=2{print $(NF-1)"/"$NF; next}{print $NF}'
}

# slug_from_url <url>  — the repo basename of a clone URL (empty when
# underivable). The single definition of the default-slug derivation, shared by
# the engine (wc_load_config) and the wizard's interactive seed (collect_config)
# so the two can never drift. Callers choose their own empty-result fallback.
slug_from_url() {
  sfu_nwo="$(repo_nwo_from_url "$1")"
  printf '%s' "${sfu_nwo##*/}"
}

# --- base clone --------------------------------------------------------------
# base_clone_conflict  — the slug-collision guard, shared by the engine tick
# (ensure_base_clone) and the setup wizard so it is defined in exactly one place.
# The base clone is namespaced by slug alone, so if it already exists but its
# origin is a DIFFERENT repo, two installations have collided on one slug. Prints
# the existing (wrong) origin and returns 0 when that collision is present;
# returns 1 for no conflict — either no base clone yet, or its origin already
# matches this installation's $repo_url. A clone with no origin remote at all is
# still a conflict (it is not OUR base clone), reported as '(none)' so the
# operator-facing mismatch lines never show a blank origin.
base_clone_conflict() {
  [ -d "$base_clone/.git" ] || return 1
  bcc_have="$(git -C "$base_clone" remote get-url origin 2>/dev/null || true)"
  [ "$bcc_have" = "$repo_url" ] && return 1
  printf '%s' "${bcc_have:-(none)}"
  return 0
}

# ensure_base_clone <log>  — ensure the shared fetch-only base clone exists,
# then fetch. Before touching an existing clone it enforces the slug-collision
# guard: a base clone whose origin is a different repo ends the tick BLOCKED
# (returns 4, mismatch logged) instead of silently fetching/serving repo A's code
# into repo B's tick path. Creation uses a temp path + guarded move so two phases
# racing on the first tick cannot corrupt each other. git's own output is
# redirected to <log> — a per-tick log for the engine, /dev/null for the wizard.
# A fetch failure is non-fatal: a slightly stale base still clones fresh.
ensure_base_clone() {
  ebc_log="$1"
  mkdir -p "$loops_dir"
  if ebc_wrong="$(base_clone_conflict)"; then
    {
      echo "base clone origin mismatch at $base_clone"
      echo "  expected (this install): $repo_url"
      echo "  found (existing clone):  $ebc_wrong"
      echo "  slug '$repo_slug' is shared with another installation — set a unique REPO_SLUG"
    } >>"$ebc_log"
    return 4
  fi
  if [ ! -d "$base_clone/.git" ]; then
    ebc_tmp="$base_clone.tmp.$$"
    rm -rf "$ebc_tmp"
    git clone "$repo_url" "$ebc_tmp" >>"$ebc_log" 2>&1
    if [ ! -d "$base_clone/.git" ]; then
      mv "$ebc_tmp" "$base_clone"
    else
      rm -rf "$ebc_tmp"
    fi
  fi
  git -C "$base_clone" fetch --prune origin >>"$ebc_log" 2>&1 \
    || echo "base fetch failed (continuing with cached base)" >>"$ebc_log"
}

# --- the one per-agent table -------------------------------------------------
# Every agent CLI's specifics live together in this single dispatch: the argv it
# is invoked with, how its end-of-run token usage is parsed, and where its
# credential file lives. Adding a third agent CLI means adding ONE case arm here
# and nowhere else. There is deliberately no generic/unknown-agent fallback for
# any operation: an unknown configured agent returns non-zero so the caller ends
# the tick BLOCKED, and token extraction is strictly per-agent-CLI.
#
# Every argv and token shape below is verified against the live CLIs and written
# down in docs/cli-shapes.md in the White Castle source repo (with versions).
# Re-verify and update that doc, then
# this table, whenever a CLI changes — the shapes are verified, never guessed.
#
#   wc_agent <agent> argv    <prompt> <model>  -> sets array WC_AGENT_ARGV
#   wc_agent <agent> tokens  <file>             -> prints the token count (or nothing)
#     <file> is agent-specific: the plain-text transcript for codex, but the
#     raw JSON sidecar for claude (issue #67) — loop.sh's run_phase passes
#     whichever one the agent's own `tokens` op actually reads.
#   wc_agent <agent> credfile                  -> prints the in-container cred path
#   wc_agent <agent> exit_gesture              -> prints the interactive-TUI exit command
#
# Returns 3 for an unknown agent (any operation).
wc_agent() {
  wc_ag_name="$1"
  wc_ag_op="$2"
  shift 2
  case "$wc_ag_name" in
    claude)
      case "$wc_ag_op" in
        argv)
          # claude: headless prompt via -p; --output-format json (issue #67)
          # makes stdout a single JSON document (fields alongside a `.result`
          # reply and a `.usage` block) instead of plain text -- the only shape
          # that carries real token usage (docs/cli-shapes.md). loop.sh
          # captures that JSON to a sidecar and DERIVES the plain-text
          # transcript from `.result` via jq, so extract_status and the
          # operator still read exactly the plain text they always have; only
          # this table's `tokens` op below reads the JSON directly. A model
          # pin adds --model.
          WC_AGENT_ARGV=(-p "$1" --dangerously-skip-permissions --output-format json)
          if [ -n "$2" ]; then WC_AGENT_ARGV+=(--model "$2"); fi
          ;;
        tokens)
          # Rewritten (issue #67 follow-up, code review): the prior filter's
          # preferred usage.total_tokens branch was never live-verified and,
          # per LIVE VERIFICATION against claude CLI 2.1.214 on this host
          # (`claude -p 'Reply with exactly: ok' --output-format json`,
          # 2026-07-18 -- docs/cli-shapes.md), that field does not exist;
          # the branch never fired and is dropped, per the repo's
          # verified-never-guessed rule. $1 here is the JSON SIDECAR file
          # loop.sh captured claude's raw stdout to, NOT the derived
          # plain-text transcript (which has no usage field at all, only the
          # agent's reply text).
          #
          # Verified shape: top-level .usage carries CUMULATIVE totals for the
          # whole session (input_tokens, cache_creation_input_tokens,
          # cache_read_input_tokens, output_tokens, plus fields this filter
          # ignores). .usage.iterations is an array of per-API-message usage
          # entries with those same four fields; its LAST element describes
          # the final API call, and that entry's four-field sum IS the final
          # context-window occupancy the loop.sh step-5 comment promises
          # (comparable to codex's figure) -- so it is preferred over the
          # cumulative top-level figure. Fall back to the same four-field sum
          # over the cumulative top-level .usage when iterations is
          # absent/empty (each field defaults to 0 via `//`, so a
          # partially-missing usage object still degrades to a number rather
          # than failing outright). A sidecar with neither yields nothing, so
          # the caller (extract_tokens in loop.sh) yields UNKNOWN -- same
          # best-effort, never-fails-the-tick contract as codex's grep below.
          jq -r '
            def four_sum:
              ((.input_tokens // 0) + (.cache_read_input_tokens // 0)
                + (.cache_creation_input_tokens // 0) + (.output_tokens // 0));
            if ((.usage.iterations // []) | length) > 0 then
              (.usage.iterations[-1] | four_sum)
            elif (.usage != null) then
              (.usage | four_sum)
            else empty end
          ' "$1" 2>/dev/null
          ;;
        credfile)
          # shellcheck disable=SC2016  # $HOME is literal: expanded in-container, not on host
          printf '%s' '$HOME/.claude/.credentials.json'
          ;;
        exit_gesture)
          # `sbx run --name … --` attaches straight into the claude TUI (issue
          # #53) — there is no shell, so "exit" does nothing useful. `/exit` is
          # claude's own slash command to leave the session.
          printf '%s' '/exit'
          ;;
      esac
      ;;
    codex)
      case "$wc_ag_op" in
        argv)
          # codex: headless prompt via `exec`. Verified shape (cli-shapes.md in
          # the White Castle source repo):
          # `codex exec [OPTIONS] [PROMPT]` — a model pin's -m is an OPTION and
          # goes BEFORE the positional prompt, never after it.
          WC_AGENT_ARGV=(exec --dangerously-bypass-approvals-and-sandbox)
          if [ -n "$2" ]; then WC_AGENT_ARGV+=(-m "$2"); fi
          WC_AGENT_ARGV+=("$1")
          ;;
        tokens)
          # codex exec prints a "tokens used" summary. codex-cli 0.132.0 kept the
          # figure on the same line ("tokens used: 12345"); 0.142.x moved it to the
          # next line, comma-grouped ("tokens used\n31,698"). Match the label line
          # plus the line after it (-A1), take the last numeric run (thousands
          # separators allowed), then strip commas. Tolerant of both shapes.
          grep -A1 -Ei 'tokens used' \
            "$1" 2>/dev/null | grep -Eo '[0-9][0-9,]*' | tail -n 1 | tr -d ,
          ;;
        credfile)
          # shellcheck disable=SC2016  # $HOME is literal: expanded in-container, not on host
          printf '%s' '$HOME/.codex/auth.json'
          ;;
        exit_gesture)
          # Same reasoning as claude above: `sbx run` attaches straight into
          # the codex TUI. `/quit` is codex's own slash command to leave it —
          # NOT "exit", and NOT a bare Enter (which can trigger codex's
          # update/menu prompt instead of leaving the session).
          printf '%s' '/quit'
          ;;
      esac
      ;;
    *)
      return 3
      ;;
  esac
}
