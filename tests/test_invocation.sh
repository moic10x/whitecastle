#!/usr/bin/env bash
#
# Agent-invocation tests for the White Castle engine (issue #4): tick-time prompt
# rendering (whitelisted config-var expansion + literal shell-var preservation),
# the per-CLI invocation argv shape, the transcript-tail LOOP_STATUS outcome, and
# best-effort per-CLI LOOP_TOKENS extraction.
#
# Black-box, as always: loop.sh runs as a child in the hermetic world. The agent
# runs *inside* the sandbox, so on the host only `sbx` is journaled and the
# scripted `sbx` stdout stands in for the agent transcript. Clone behaviour is
# exercised against a real git file:// fixture.
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/harness.sh
. "$DIR/lib/harness.sh"
# shellcheck source=tests/lib/assert.sh
. "$DIR/lib/assert.sh"
# shellcheck source=tests/lib/framework.sh
. "$DIR/lib/framework.sh"

# run_loop, logdir, phase_log (harness.sh) and assert_one_loop_status /
# assert_dir_exists (assert.sh) are shared across test files.

# Point the engine at a real fixture repo and mark the phase's queue non-empty so
# the tick reaches the clone + dispatch path. The scripted `sbx` stdout is the
# agent's raw output. Call as: prime_dispatch <phase> <transcript-text>
#
# <transcript-text> is always the intended human-readable transcript, regardless
# of phase: for review (codex) it is scripted as-is (codex's raw stdout IS the
# transcript, byte-for-byte unchanged by issue #67). For implement (claude) it
# is wrapped as a claude JSON sidecar (`wc_claude_json`, no usage field) —
# claude's real argv always passes --output-format json now, so its raw stdout
# is that JSON document; loop.sh derives <transcript-text> back out of it via
# `jq -r '.result'` before extract_status/extract_tokens ever run, so every
# existing implement-phase case here already exercises that derived-transcript
# path (issue #67's synthetic-JSON-fixture coverage).
prime_dispatch() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  wc_script_agent_stdout "$1" "$2"
}

# A realistic codex-style transcript PREFIX for <phase>: the CLI banner, the
# bare `user` role marker, a truncated opening of the rendered prompt, then the
# prompt's own literal tail — its "## End of run" LOOP_STATUS examples (see
# .whitecastle/prompts/<phase>.md). None of those closing lines reference a
# whitelisted config var, so the installed template's raw tail is
# byte-identical to what render_prompt hands the agent at tick time; reusing
# it here (rather than hand-copying the wording) means this fixture cannot
# drift out of sync with the real prompt. This reproduces, verbatim, the shape
# QA found live on a real codex transcript (issue #62): the agent's own output
# always comes AFTER this block, never inside it.
codex_echo_prefix() { # <phase>
  prompt_tail="$(tail -n 8 "$WC_REPO_ROOT/.whitecastle/prompts/$1.md")"
  printf 'OpenAI Codex v0.144.5\n--------\nworkdir: /work\nmodel: gpt-5.6-sol\nprovider: openai\napproval: never\nsandbox: danger-full-access\n--------\nuser\n# %s tick — testrepo\n\n...\n\n%s' \
    "$1" "$prompt_tail"
}

# ============================================================================
# Prompt rendering
# ============================================================================

# Whitelisted config vars expand: the rendered prompt (passed as an agent arg and
# thus journaled) carries the substituted values, not the ${...} references.
tc_render_substitutes_whitelisted_vars() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "AFK:implement" "\${LABEL_PREFIX} expanded"
  assert_contains "$j" "afk/" "\${BRANCH_PREFIX} expanded"
  assert_contains "$j" "testrepo" "\${REPO_SLUG} expanded"
}

# Verification has no config knob at all: the implement prompt instructs the
# agent to discover and run the target repo's own documented verification fresh
# each tick (best-effort — GitHub CI on the PR is the authority), and the review
# prompt gates on the PR's CI checks instead of running anything locally. The
# implement journal is snapshotted before the review tick runs so each prompt's
# half of that contract is asserted against the phase that owns it, and no
# VERIFY_* vocabulary may survive anywhere in either rendered prompt.
tc_render_prompts_instruct_verification_discovery() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  # Scripted as a claude JSON sidecar: the implement tick runs first and its
  # real argv now always passes --output-format json (issue #67). The review
  # tick that follows reuses the same tool-wide sbx stub; this test asserts
  # only rendered-prompt content, never a transcript-derived outcome, so
  # codex reading the raw JSON text as its own (unparsed) transcript is fine.
  wc_claude_json 'LOOP_STATUS: DONE' | wc_stub_stdout sbx
  run_loop implement >/dev/null 2>&1
  j_implement="$(wc_journal)"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_not_contains "$j" "VERIFY" "no verify config vocabulary in any rendered prompt"
  assert_contains "$j_implement" "manifest" "implement prompt instructs discovery from the repo's own docs/manifests"
  assert_contains "$j" "pr checks" "review prompt gates on the PR's CI checks"
}

# Literal $VAR shell examples in prompt prose survive untouched (not in whitelist).
tc_render_preserves_literal_shell_vars() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  # `--body "$BODY"` and `--title "$TITLE"` are literals the agent must see
  # verbatim. The journaled argv is %q-quoted (see tests/stubs/_stub_lib.sh),
  # which renders the multi-line prompt in $'...' form where a surviving $
  # stays unescaped — so the full flag-plus-quoted-var fragment must appear
  # as-is. A bare "BODY" needle would still match a prompt whose $ or quotes
  # were stripped or mangled; these fragments cannot.
  # shellcheck disable=SC2016  # the unexpanded $BODY/$TITLE are the point: the needles are literal journal text
  assert_contains "$j" '--body "$BODY"' "literal --body \"\$BODY\" preserved verbatim, dollar sign included" &&
  assert_contains "$j" '--title "$TITLE"' "literal --title \"\$TITLE\" preserved verbatim, dollar sign included"
}

# Render completeness: NO declared whitelist variable is left unexpanded in
# EITHER rendered prompt. The list below is the full WC_RENDER_WHITELIST from
# loop.sh — REPO_URL included (both prompts reference it; an earlier version of
# this test omitted it, leaving one declared variable unchecked). None of their
# NAMES may appear in the journaled agent argv: a leftover ${NAME} would carry
# the name through, while a fully substituted value never does. Both phases are
# dispatched against one fixture so both rendered prompts land in the journal.
tc_render_leaves_no_declared_var_unexpanded() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  # See tc_render_prompts_instruct_verification_discovery above: scripted as a
  # claude JSON sidecar since the implement tick (claude) runs first.
  wc_claude_json 'LOOP_STATUS: DONE' | wc_stub_stdout sbx
  run_loop implement >/dev/null 2>&1
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  for v in REPO_SLUG LABEL_PREFIX BRANCH_PREFIX REPO_URL; do
    assert_not_contains "$j" "$v" "declared var $v must be fully substituted in both prompts"
  done
}

# The two-strike bounce marker renders from the label prefix: the review prompt
# carries `AFK-BOUNCE:` (${LABEL_PREFIX} + literal -BOUNCE:) with no leftover ${...}.
tc_render_bounce_marker_from_label_prefix() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "AFK-BOUNCE:" "bounce marker rendered from \${LABEL_PREFIX}"
  assert_not_contains "$j" "LABEL_PREFIX" "no leftover \${LABEL_PREFIX} in the marker"
}

# Proof the marker derives from config, not a hardcode: a custom label prefix
# produces a correspondingly custom marker.
tc_render_bounce_marker_tracks_custom_prefix() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  wc_set_config LABEL_PREFIX "ZZ"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "ZZ-BOUNCE:" "marker tracks custom \${LABEL_PREFIX}"
  assert_not_contains "$j" "AFK-BOUNCE:" "default marker gone when prefix overridden"
}

# Regression (issue #29): review.md never said which wins when the issue's own
# text conflicts with step 3's safety checklist. QA run 2 (pong-game) found the
# review agent pass a PR CLEAN reasoning it "uses pickle exactly as the issue
# mandated", despite pickle.load on a user-supplied path being the canonical
# unsafe-deserialization pattern the checklist itself names -- one sentence in
# an issue silently neutralized the last automated safety gate. The rendered
# review prompt (journaled as the agent argv) must now state the checklist
# outranks the issue even when the issue explicitly asked for the pattern.
tc_render_review_states_checklist_outranks_issue() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "grounds to bounce even when" \
    "review prompt states a checklist hit outranks the issue's own request"
}

# The precedence rule is only useful to a human if the bounce-back comment
# actually surfaces the conflict -- a bare rejection would hide that the issue
# itself asked for the unsafe pattern the bounce is citing.
tc_render_review_requires_flagging_conflict_in_bounce() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "flag the conflict" \
    "bounce-back comment must flag the issue-vs-checklist conflict for the human"
}

# Regression (issue #37): reward hacking (weakened assertions, skipped/deleted
# tests, hardcoded expected values, edited verify config) is measured at ~15% of
# agent failures, but the review prompt only ever checked correctness in
# general -- it never examined the test diff specifically. The rendered review
# prompt must now carry a dedicated step that diffs test files in isolation,
# before the adequacy decision, rather than folding tests into the general
# correctness check.
tc_render_review_test_tamper_step_diffs_tests_in_isolation() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "Check for test tampering" \
    "review prompt has a dedicated test-tamper step" &&
  assert_contains "$j" "diff the test files in isolation" \
    "test-tamper step diffs test files in isolation from the rest of the change" &&
  assert_contains "$j" "before you decide the outcome" \
    "test-tamper step runs before the adequacy decision"
}

# The step must name every tamper class from the issue so the agent recognizes
# each pattern rather than relying on vague "check the tests" prose.
tc_render_review_test_tamper_enumerates_classes() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "Deleted tests" "tamper classes name deleted tests" &&
  assert_contains "$j" "New skips" "tamper classes name newly skipped tests" &&
  assert_contains "$j" "Loosened assertions" "tamper classes name loosened assertions" &&
  assert_contains "$j" "Hardcoded expected values" "tamper classes name hardcoded expected values" &&
  assert_contains "$j" "Verification edits" "tamper classes name verification edits" &&
  assert_contains "$j" ".github/workflows" \
    "tamper classes call out CI workflow edits — the authoritative verdict's own definition"
}

# An unjustified instance of any tamper class must be an automatic bounce-back
# that names the tamper -- not a judgment call folded silently into the general
# adequacy decision -- and the outcome section must route it through the same
# bounce-back mechanism as any other inadequate change.
tc_render_review_test_tamper_is_automatic_bounce_naming_it() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "is an automatic bounce-back naming the tamper" \
    "an unjustified tamper instance is an automatic bounce-back that names the tamper" &&
  assert_contains "$j" "tampers with tests per step 6 above" \
    "the outcome section routes test tampering through the bounce-back path"
}

# Regression (issue #20): the implement prompt's BLOCKED path, once it has selected
# an issue, must hand that issue off to a human by relabeling it to
# `${LABEL_PREFIX}:blocked` — mirroring the review phase's two-strike terminal
# hand-off. Without it a dependency-blocked issue keeps its `:implement` label,
# gets re-picked as the oldest in queue every trigger, and re-blocks forever. The
# rendered implement prompt (journaled as the agent argv) must name the blocked
# label; the pre-fix prompt never referenced it.
tc_render_implement_blocked_hands_off_to_blocked_label() {
  prime_dispatch implement "LOOP_STATUS: BLOCKED — dependency"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "AFK:blocked" "implement prompt relabels a blocked issue to \${LABEL_PREFIX}:blocked"
}

# Proof the blocked hand-off label derives from config, not a hardcode: a custom
# label prefix produces a correspondingly custom blocked label in the rendered
# implement prompt.
tc_render_implement_blocked_label_tracks_custom_prefix() {
  prime_dispatch implement "LOOP_STATUS: BLOCKED — dependency"
  wc_set_config LABEL_PREFIX "ZZ"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_not_contains "$j" "AFK:blocked" "default blocked label gone when prefix overridden"
  assert_contains "$j" "ZZ:blocked" "blocked hand-off label tracks custom \${LABEL_PREFIX}"
}

# Regression (issue #26): QA run 2 (pong-game) caught the implement tick
# declaring `LOOP_STATUS: BLOCKED — issue #8 depends on open issue #7` by
# echoing a *previous* tick's own block comment on #8, with no fresh
# `gh issue view 7` state check — #7 had since merged and closed. The rendered
# implement prompt must instruct the agent to verify a claimed dependency's
# CURRENT state itself before declaring a block, and to treat any prior block
# comment (its own or an earlier tick's) as a historical snapshot rather than
# live truth. The pre-fix prompt names neither the live state-check command
# nor this staleness warning.
tc_render_implement_verifies_live_dependency_state() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "gh issue view <dep-n> --json state" \
    "implement prompt requires a live dependency-state check before blocking"
  assert_contains "$j" "historical, not authoritative" \
    "implement prompt warns that prior block comments are historical, not authoritative"
}

# Regression (issue #28): the implement prompt's rework path must first look
# for an existing open PR for the issue and adopt its branch, rather than
# unconditionally cutting a fresh branch every tick. A bounced-back issue
# (relabeled AFK:review -> AFK:implement) already has an open PR; because ticks
# are memoryless and branch slugs are nondeterministic, the only way the next
# implement tick can know that PR exists is to check GitHub for it before
# branching — exactly the rule the review phase already uses to find a PR
# (the open PR on a `${BRANCH_PREFIX}/<issue-number>-*` branch whose body says
# `Closes #<n>`). Without this check, the tick opens a second, competing PR on
# a new branch (the bug: pong-game QA run 2, afk/15-cap-ticks PR #18 competing
# with the already-open afk/15-ticks-cap PR #16) that lingers after the good
# PR merges. The pre-fix prompt never checked for an existing PR at all.
tc_render_implement_rework_adopts_existing_pr_branch() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" 'gh pr list --search "Closes #' \
    "implement prompt checks for an existing open PR for the issue before branching"
  assert_contains "$j" "git switch <headRefName>" \
    "implement prompt adopts the existing PR's branch via git switch <headRefName> instead of opening a new one"
  # shellcheck disable=SC2016  # backtick is literal rendered-prompt text, not command substitution
  assert_contains "$j" 'not run `gh pr create`' \
    "implement prompt skips gh pr create when an existing PR was adopted"
}

# Regression/feature (issue #40): "no label + open PR = awaiting human merge"
# was invisible in the PR list — a just-opened PR and a review-cleared PR look
# identical where the operator actually looks. The implement phase must open
# every PR as a draft: the rendered implement prompt's `gh pr create` example
# must carry `--draft`.
tc_render_implement_opens_pr_as_draft() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "gh pr create --draft" \
    "implement prompt opens PRs as drafts"
}

# The review phase must mark the PR ready for review in the same step that
# removes the review label on the adequate (clear) path — the draft-to-ready
# flip is the operator-visible signal that review cleared it.
tc_render_review_marks_pr_ready_on_clear() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "gh pr ready <pr>" \
    "review prompt marks the PR ready in the same step as clearing the review label"
}

# On the bounce path (both the ordinary bounce-back and the terminal two-strike
# hand-off), the PR must stay a draft — the rendered review prompt must tell the
# agent never to run `gh pr ready` there.
tc_render_review_leaves_pr_draft_on_bounce() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  # shellcheck disable=SC2016  # backtick is literal rendered-prompt text, not command substitution
  assert_contains "$j" 'Never run `gh pr ready` on this path' \
    "review prompt leaves the PR a draft on the bounce path"
}

# Regression (issue #36): "demand evidence, not assertions" -- verifier theater
# (approving on the agent's own claim of a green run, with no output to check)
# is a catalogued failure mode. The implement prompt must require the PR body
# to carry a verification-evidence section with the exact verify commands run
# and the tail of their actual (green) output, so the review phase and the
# eventual human merger have something real to check instead of a claim.
tc_render_implement_requires_verification_evidence_in_pr_body() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "## Verification evidence" \
    "implement prompt names the required PR-body evidence section"
  assert_contains "$j" "tail of that run" \
    "implement prompt requires the tail of the verify run's actual output"
  assert_contains "$j" "not evidence" \
    "implement prompt states a bare pass claim is not evidence"
}

# Regression (issue #36, code review): the evidence requirement above was found
# nested only under the fresh-PR / `gh pr create` branch -- the adopted-existing-
# PR path (step 1 found a bounced-back issue's still-open PR) never required
# updating its body's evidence section, so a rework tick could leave a stale or
# absent `## Verification evidence` section on an adopted PR even though it just
# ran a fresh verify. The rendered implement prompt's adopted-PR instructions
# must themselves require refreshing that section with the current tick's run,
# via `gh pr edit`, not just the fresh-PR path.
tc_render_implement_adopted_pr_also_refreshes_verification_evidence() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  # Slice out just the adopted-PR bullet (between its own heading text and the
  # next "Otherwise" bullet) so these assertions can't pass merely because the
  # fresh-PR path (checked above) mentions evidence somewhere else in the prompt.
  adopted="${j#*"If step 1 adopted an existing open PR"}"
  adopted="${adopted%%"Otherwise"*}"
  assert_contains "$adopted" "gh pr edit" \
    "adopted-PR path updates the PR body via gh pr edit"
  assert_contains "$adopted" "## Verification evidence" \
    "adopted-PR path names the verification-evidence section it must refresh"
  # The journaled argv is %q-quoted (see tests/stubs/_stub_lib.sh), so a literal
  # apostrophe in the rendered prompt survives as a backslash-escaped \' pair.
  assert_contains "$adopted" "this tick\\'s commands and output" \
    "adopted-PR path refreshes evidence with the current tick's fresh run, not a stale one"
}

# Regression (issue #36): the review prompt must check the PR body's
# verification-evidence section before reading the diff — after the CI gate,
# which carries the authoritative verdict, but before any code review — and an
# issue there (missing, incomplete, or non-green) must disqualify the PR
# without the reviewer doing any further review work.
tc_render_review_checks_evidence_before_reading_the_diff() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "checked before reading the diff" \
    "review prompt checks verification evidence before the code review"
  # The CI gate is the authoritative verdict and must come first: the gate's
  # heading has to precede the evidence check's in the rendered prompt.
  after_gate="${j#*"CI gate"}"
  assert_contains "$after_gate" "## Verification evidence" \
    "evidence check renders after the CI gate, never before it"
  # "disqualifies the PR — do" / "not review the diff at all." wrap across two
  # source lines; assert each half (see assert_contains_wrapped).
  assert_contains_wrapped "$j" "disqualifies the PR" "not review the diff at all" \
    "review prompt skips the rest of the review when evidence fails"
  assert_contains "$j" "Only once the evidence section passes this check" \
    "review process proper only starts after evidence passes"
}

# Regression (issue #36, recast for CI-authoritative verification): with no
# verify knob, the evidence check must be phrased against the commands the
# implement tick DISCOVERED and ran — and must tolerate the documented
# could-not-run case (no documented command, or a missing toolchain), where
# the CI gate alone carries the verdict, instead of bouncing it.
tc_render_review_evidence_check_accepts_could_not_run() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  # Anchor to the evidence-check section itself (the text between its own
  # heading and the next one) rather than the whole journal, so these
  # assertions cannot pass on phrasing that lives in some other section.
  evidence="${j#*"## Verification evidence"}"
  evidence="${evidence%%"## Review process"*}"
  assert_contains "$evidence" "discovered and actually ran" \
    "evidence check names the discovered commands, not a configured knob"
  assert_contains "$evidence" "could not run" \
    "evidence check admits the documented could-not-run case"
  assert_contains "$evidence" "NOT a bounce" \
    "a well-explained could-not-run section is never itself grounds to bounce"
}

# Regression (issue #35): #28 taught the tick to adopt an existing PR's branch,
# but never told it WHAT to fix once there — a bounced-back issue's PR needs
# the newest `${LABEL_PREFIX}-BOUNCE:` comment addressed, not a guess at what
# the reviewer wanted. Without this, a resumed tick could push an unrelated
# change to the adopted branch and relabel to review, wasting the resume. The
# rendered implement prompt must instruct the agent to fetch and act on the
# latest bounce-back comment before pushing to the adopted branch.
tc_render_implement_resume_addresses_latest_bounce_comment() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" 'startswith("AFK-BOUNCE:")' \
    "implement prompt filters issue comments for the bounce-back marker when resuming" &&
  assert_contains "$j" '| last.body' \
    "implement prompt takes the NEWEST bounce-back comment, not just any marked one" &&
  assert_contains "$j" "Treat that comment as the task for this tick" \
    "implement prompt directs the agent to address the bounce-back comment's content"
}

# The bounce-back lookup must derive from the configured label prefix, exactly
# like the review phase's own marker (tc_render_bounce_marker_tracks_custom_prefix)
# — proof this is not a hardcoded "AFK-BOUNCE:" string.
tc_render_implement_resume_bounce_lookup_tracks_custom_prefix() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config LABEL_PREFIX "ZZ"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" 'startswith("ZZ-BOUNCE:")' \
    "bounce-back lookup tracks custom \${LABEL_PREFIX}" &&
  assert_not_contains "$j" 'startswith("AFK-BOUNCE:")' \
    "default bounce marker string gone when prefix overridden"
}

# ============================================================================
# Inline PR review comments as an advisory layer (issue #43)
# ============================================================================

# Regression (issue #43): every bounce-back before this fix landed only as
# prose on the issue -- the diff lines it critiqued were never anchored
# anywhere a human or a resuming tick could jump straight to. The rendered
# review prompt must now direct a bounce-back to ALSO post a line-anchored PR
# review (path + line comments) via the GitHub API, on top of the marked issue
# comment. The pre-fix prompt never mentions posting a PR review at all.
tc_render_review_bounce_posts_inline_review() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "post a PR review with line-anchored comments" \
    "review prompt directs bounce-backs to post a line-anchored PR review" &&
  assert_contains "$j" "pulls/<pr>/reviews" \
    "review prompt names the GitHub PR-reviews API endpoint"
}

# Regression (code review finding on #43): `gh api` appends `-f` fields to the
# URL query string rather than merging them into the body whenever `--input`
# supplies the body, and GitHub's create-review endpoint reads `event` from
# the body. A `-f event=COMMENT` alongside `--input -` would silently leave
# the review PENDING (unsubmitted, invisible to everyone but the poster). The
# fix puts `"event": "COMMENT"` inside the JSON body itself and never pairs a
# `-f event=` flag with `--input` on the same command.
tc_render_review_bounce_review_submits_event_in_body() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" '"event": "COMMENT", "body": "<summary>", "comments"' \
    "bounce-back inline review puts event inside the --input JSON body" &&
  assert_not_contains "$j" "-f event=COMMENT --input" \
    "bounce-back inline review never pairs -f event=COMMENT with --input" &&
  assert_not_contains "$j" "--input - -f event=" \
    "bounce-back inline review never pairs --input with a trailing -f event="
}

# The inline review must never be allowed to become a second source of truth
# for the two-strike count -- only the marked issue comment is ever counted
# (ADR-0001's state machine). The pre-fix prompt has no such disclaimer because
# it has no inline review to disclaim.
tc_render_review_marks_issue_comment_as_sole_record() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "is the ONLY counted bounce-back record" \
    "review prompt states the marked issue comment is the sole counted record" &&
  assert_contains "$j" "Inline comments are never counted toward the two-strike limit" \
    "review prompt states inline comments are never a second source of truth"
}

# A failed inline post (bad path/line pairing, API error, etc.) must degrade
# gracefully to today's issue-comment-only behavior -- it must NEVER be a
# reason to end BLOCKED. Without this rule an inline-post failure could stall
# an otherwise-successful bounce-back.
tc_render_review_inline_post_failure_degrades_gracefully() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "degrades gracefully to the existing issue-comment-only" \
    "review prompt states a failed inline post degrades gracefully" &&
  assert_contains "$j" "never itself a reason to end BLOCKED" \
    "review prompt states an inline-post failure never blocks the tick"
}

# Composes with draft PRs (issue #40): any approving review the review phase
# posts on an adequate/clean outcome must land BEFORE the PR is marked ready,
# so a draft PR always carries its review before it leaves draft.
tc_render_review_approve_precedes_draft_ready() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "post the approving review BEFORE marking it ready" \
    "review prompt orders any approving review ahead of marking a draft PR ready"
}

# Regression (code review finding on #43): the adequate-path review is posted
# under the same gh identity that opened the PR, so an APPROVE-event review
# gets rejected by GitHub with a 422 ("Can not approve your own pull
# request"), making the step generally inert. The fix posts a submitted
# COMMENT-event review instead -- same advisory intent, no self-approval
# rejection.
tc_render_review_adequate_path_avoids_self_approval_rejection() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  # shellcheck disable=SC2016  # $SUMMARY is literal rendered-prompt text, not command substitution
  assert_contains "$j" '{"event": "COMMENT", "body": "$SUMMARY"}' \
    "adequate-path review submits a COMMENT-event review with a summary body" &&
  assert_not_contains "$j" "event=APPROVE" \
    "adequate-path review no longer requests an APPROVE event (self-approval 422)"
}

# Regression (issue #43): the implement phase's bounce-resume path (#35) reads
# only the newest bounce-back comment; it must ALSO read the PR's inline
# review threads for precise file-and-line targets, when the review phase
# managed to post them. The pre-fix prompt never mentions the PR-comments API
# at all in the resume path.
tc_render_implement_resume_reads_inline_review_threads() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "inline review threads on the PR" \
    "implement prompt's resume path reads the PR's inline review threads" &&
  assert_contains "$j" "pulls/<pr>/comments" \
    "implement prompt names the GitHub PR-comments (review threads) API endpoint" &&
  assert_contains "$j" "alongside that comment" \
    "implement prompt reads review threads alongside the newest bounce-back comment"
}

# The fresh-issue path (#28's "Found none" branch) renders unchanged by #35:
# no bounce-comment lookup and no mention of the resume-only marker string
# leak into the always-present cut-a-fresh-branch instruction.
tc_render_implement_fresh_path_unchanged() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "git switch -c afk/<issue-number>-<short-slug> origin/main" \
    "fresh-issue path still cuts a new branch from origin/main exactly as before" &&
  assert_contains "$j" "Found none" \
    "fresh-issue branch still documented under its original Found none heading"
}

# Regression (issue #65): a tick that dies after `git push -u origin <branch>`
# but before `gh pr create` leaves a finished branch on the remote with no PR
# at all. The "Found none" (no PR match) branch must not jump straight to
# cutting a fresh branch -- it must first probe for that pushed-but-PR-less
# branch via `git ls-remote`, scoped to this issue's branch-prefix pattern, with
# ${BRANCH_PREFIX} rendered (not left as a literal `${BRANCH_PREFIX}` token).
tc_render_implement_probes_pushed_branch_when_no_pr() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" 'git ls-remote origin "refs/heads/afk/<n>-*"' \
    "implement prompt probes for a pushed branch by number when no PR matched, \${BRANCH_PREFIX} rendered"
}

# Proof the second probe derives from config, not a hardcoded "afk/" prefix --
# mirroring the existing custom-prefix checks for the bounce/stuck markers.
tc_render_implement_probe_tracks_custom_branch_prefix() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config BRANCH_PREFIX "zz"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" 'git ls-remote origin "refs/heads/zz/<n>-*"' \
    "second probe tracks custom \${BRANCH_PREFIX}"
  assert_not_contains "$j" 'refs/heads/afk/<n>-*' \
    "default branch-prefix probe pattern gone when prefix overridden"
}

# A matching pushed branch must be adopted the same way as an existing open
# PR, re-verified rather than trusted blindly, re-checked for a PR on its exact
# head (guarding against the OTHER half of the same crash window -- a tick
# dying right after `gh pr create` succeeded, before the first probe's search
# index caught up), and only then routed to open the still-missing PR -- never
# straight to cutting a competing fresh branch.
tc_render_implement_adopts_pushed_branch_like_found_one() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  # Slice out just the "Found none" bullet (between its own heading and the
  # next numbered step, "2. **Implement.**") so these assertions can't pass on
  # phrasing that lives in the unrelated "Found one" bullet above it.
  found_none="${j#*"Found none"}"
  found_none="${found_none%%"2. **Implement.**"*}"
  assert_contains "$found_none" "adopt it the same way as" \
    "matching pushed branch is adopted the same way as an existing open PR" &&
  assert_contains "$found_none" "git switch <branch>" \
    "pushed branch is adopted via git switch <branch>" &&
  assert_contains "$found_none" "verify its" \
    "adopted pushed branch's state is verified rather than trusted blindly" &&
  assert_contains "$found_none" "gh pr list --head <branch> --state open" \
    "re-checks for a PR on the adopted branch's exact head before creating one" &&
  assert_contains "$found_none" "idempotent on either side of" \
    "second-probe path states it is idempotent on either side of gh pr create"
}

# Regression (issue #39): a bounce-back correction evaporated once its issue
# closed — nothing durable survived a recurring mistake across issues. The
# review prompt must direct a pattern-worthy bounce-back (one likely to recur,
# not a one-off slip) to also propose a one-line "sign" for the target repo's
# LEARNINGS.md, marked with a SIGN: line in the same bounce-back comment so a
# later implement tick can find it.
tc_render_review_bounce_proposes_learnings_sign() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "pattern likely to recur" \
    "review prompt calls out pattern-worthy bounce-backs specifically" &&
  assert_contains "$j" "LEARNINGS.md" \
    "review prompt names the learnings file the sign belongs in" &&
  assert_contains "$j" "\"SIGN: \$SIGN\"" \
    "review prompt shows the SIGN: line format to append to the bounce comment" &&
  assert_contains "$j" "line entirely for one-off mistakes" \
    "review prompt makes the SIGN: line optional, not mandatory on every bounce"
}

# The implement prompt's resume path (#35's Found-one branch) must commit a
# proposed SIGN: line to LEARNINGS.md as part of the fix -- review pushes
# nothing on a bounce, so the fixing commit is the only write vehicle.
tc_render_implement_resume_commits_learnings_sign() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "carrying a" \
    "implement prompt's Implement step checks for a SIGN: line from the resumed bounce comment" &&
  assert_contains "$j" "write that sign into \`LEARNINGS.md\`" \
    "implement prompt commits the proposed sign to LEARNINGS.md as part of the fix" &&
  assert_contains "$j" "the only vehicle that ever writes it" \
    "implement prompt states the fixing commit is the only write path (review pushes nothing on a bounce)"
}

# The implement prompt's context-gathering step (issue selection, before any
# code is written) must read LEARNINGS.md when present -- applying to every
# issue this tick picks, not only a resumed bounce-back.
tc_render_implement_reads_learnings_before_coding() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "read \`LEARNINGS.md\` at the repo root if it exists" \
    "implement prompt reads LEARNINGS.md, when present, before writing code" &&
  assert_contains "$j" "before writing any code" \
    "implement prompt places the LEARNINGS.md read before code is written"
}

# A curation rule must cap the file's growth: past a stated size, the implement
# tick consolidates existing signs instead of just appending the new one, so a
# bloated steering file never causes later signs to be dropped/ignored.
tc_render_implement_learnings_curation_rule_caps_growth() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "20 bullets or more" \
    "implement prompt states a concrete size threshold for the learnings file" &&
  assert_contains "$j" "do not just" \
    "implement prompt says not to merely append past the threshold" &&
  assert_contains "$j" "consolidate overlapping or" \
    "implement prompt directs consolidating existing signs, not unbounded appending" &&
  assert_contains "$j" "causes rule-dropping" \
    "implement prompt explains why the cap matters (a bloated file causes rule-dropping)"
}

# ============================================================================
# Implement-side two-strike stuck marker (issue #34)
# ============================================================================

# The implement-side two-strike stuck marker renders from the label prefix,
# mirroring the review phase's bounce marker.
tc_render_stuck_marker_from_label_prefix() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "AFK-STUCK:" "stuck marker rendered from \${LABEL_PREFIX}"
  assert_not_contains "$j" "LABEL_PREFIX" "no leftover \${LABEL_PREFIX} in the marker"
}

# Proof the marker derives from config, not a hardcode: a custom label prefix
# produces a correspondingly custom stuck marker.
tc_render_stuck_marker_tracks_custom_prefix() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config LABEL_PREFIX "ZZ"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "ZZ-STUCK:" "marker tracks custom \${LABEL_PREFIX}"
  assert_not_contains "$j" "AFK-STUCK:" "default marker gone when prefix overridden"
}

# The implement prompt must give an exact counting command over issue comments
# (not a vague "count the bounces" instruction), scoped to comments whose body
# starts with the marker.
tc_render_stuck_counting_command_is_exact() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "gh issue view <n> --json comments --jq" \
    "implement prompt gives an exact gh counting command"
  assert_contains "$j" 'startswith("AFK-STUCK:")' \
    "counting command filters on the exact rendered marker"
  assert_contains "$j" "| length" "counting command reduces to a count"
}

# The counting rule must explicitly exclude the PR-number comment, a
# review-phase bounce-back comment, and a human comment -- only marked
# comments may ever be counted, or the tick could over/under-count strikes.
tc_render_stuck_counting_excludes_other_comment_kinds() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "Count only marked comments" \
    "implement prompt states the count is restricted to marked comments"
  assert_contains "$j" "PR-number comment" \
    "counting rule calls out excluding the implement phase's own PR-number comment"
  assert_contains "$j" "AFK-BOUNCE:" \
    "counting rule calls out excluding review-phase bounce-back comments"
  assert_contains "$j" "human comment" \
    "counting rule calls out excluding human comments"
}

# With two or more prior markers, the prompt must direct: relabel to the
# blocked label, leave an UNMARKED terminal comment, and end BLOCKED --
# all before any implementation work starts (no reading source, no branching).
tc_render_stuck_third_strike_blocks_before_any_work() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "Two or more prior markers already" \
    "prompt names the third-strike condition"
  assert_contains "$j" "AFK:blocked" \
    "third strike relabels to the blocked label"
  # "...so do *not*" / "prefix it with the marker:" wrap across two source
  # lines; assert each half (see assert_contains_wrapped).
  assert_contains_wrapped "$j" "not another blocker, so do *not*" "prefix it with the marker" \
    "third-strike hand-off comment is explicitly unmarked"
  assert_contains "$j" "needs a human after repeated attempts" \
    "third strike ends LOOP_STATUS: BLOCKED with a repeated-attempts reason"
  assert_contains "$j" "without reading source, branching, or touching any files" \
    "third-strike check happens before any implementation work starts"
}

# A missing template blocks the tick instead of dispatching a blank prompt.
# Exercised by running a copy of loop.sh whose sibling prompts/ dir is absent
# (rendering resolves the template relative to loop.sh's own directory).
tc_missing_template_blocks() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  printf 'LOOP_STATUS: DONE' | wc_stub_stdout sbx

  mkdir -p "$WC_ROOT/nopayload"
  cp "$WC_REPO_ROOT/.whitecastle/loop.sh" "$WC_ROOT/nopayload/loop.sh"
  # lib.sh must come along too: loop.sh sources it unconditionally before it
  # ever reaches render_prompt, so omitting it dies on a missing-source error,
  # never the template-missing BLOCK this test means to exercise. Only
  # prompts/ is deliberately left out.
  cp "$WC_REPO_ROOT/.whitecastle/lib.sh" "$WC_ROOT/nopayload/lib.sh"
  bash "$WC_ROOT/nopayload/loop.sh" implement >/dev/null 2>&1

  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: BLOCKED"
  assert_contains "$(cat "$log")" "template missing"
  assert_not_contains "$(wc_journal)" "sbx exec" "no agent runs without a prompt"
}

# ============================================================================
# Invocation argv shape (per configured agent CLI)
# ============================================================================

# implement -> claude, headless, re-attached to the phase's named sandbox.
# --output-format json (issue #67) is asserted here too: it is claude's only
# usage-carrying output shape, and this is the invocation that makes the
# claude JSON-sidecar fixtures elsewhere in this file (wc_claude_json) a
# faithful stand-in for what claude's real stdout looks like.
tc_implement_invokes_claude_headless() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "sbx exec testrepo-afk-implement claude -p" "claude -p via sbx exec"
  assert_contains "$j" "--dangerously-skip-permissions" "claude headless flag"
  assert_contains "$j" "--output-format json" "claude runs in JSON mode so usage is parseable (issue #67)"
}

# review -> codex exec, re-attached to the review sandbox.
tc_review_invokes_codex_exec() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "sbx exec testrepo-afk-review codex exec" "codex exec via sbx exec"
  assert_contains "$j" "--dangerously-bypass-approvals-and-sandbox" "codex headless flag"
}

# Regression (issue #16): the engine dispatches via `sbx exec <sandbox> <agent>
# …`, the non-interactive primitive — NEVER `sbx run --name … --`, the pty-
# oriented attach that swallows agent output and dies "inspect exec: context
# deadline exceeded" when run headless with stdout piped (as the engine and clock
# always do). The agent binary must be named explicitly as the first positional,
# because `sbx exec` (unlike `run`) does not read the sandbox's baked agent. This
# fails on main's `sbx run --name … --` dispatch and passes with the fix.
tc_dispatch_uses_sbx_exec_not_run() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "sbx exec testrepo-afk-implement claude" \
    "dispatch names the agent binary explicitly after the sandbox positional"
  assert_not_contains "$j" "sbx run" \
    "the headless-hostile 'sbx run' attach is never used for dispatch"
  assert_not_contains "$j" "--name" \
    "sbx exec takes the sandbox as a plain positional, not a --name flag"
}

# A per-phase model pin adds a model flag; no pin omits it.
tc_model_pin_adds_flag() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config IMPLEMENT_MODEL "opus-pinned"
  run_loop implement >/dev/null 2>&1
  assert_journal_contains "--model opus-pinned"
}

tc_no_model_pin_omits_flag() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  assert_not_contains "$(wc_journal)" "--model" "no pin => no model flag"
}

# codex's -m is an OPTION and must precede the positional prompt, per the verified
# `codex exec [OPTIONS] [PROMPT]` shape (docs/cli-shapes.md) — not appended after
# it. The prompt is journaled %q-quoted as a single token, so if -m were placed
# after the prompt this exact adjacency (bypass flag immediately followed by -m)
# would not appear: the prompt token would sit between them.
tc_codex_model_pin_precedes_prompt() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  wc_set_config REVIEW_MODEL "review-pinned"
  run_loop review >/dev/null 2>&1
  assert_journal_contains \
    "--dangerously-bypass-approvals-and-sandbox -m review-pinned" \
    "codex -m sits before the positional prompt"
}

# ============================================================================
# Per-phase agent pass-through args (issue #42)
# ============================================================================

# With both knobs unset (the test config's default), the args knob itself adds
# nothing for either agent/phase: no trailing extra tokens after each agent's
# own table-built flags.
tc_agent_args_unset_leaves_claude_argv_unchanged() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "sbx exec testrepo-afk-implement claude -p" "claude argv unchanged"
  assert_not_contains "$j" "--reasoning" "no extra args appended when unset"
}

tc_agent_args_unset_leaves_codex_argv_unchanged() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "sbx exec testrepo-afk-review codex exec --dangerously-bypass-approvals-and-sandbox" \
    "codex argv unchanged"
  assert_not_contains "$j" "--reasoning" "no extra args appended when unset"
}

# A set IMPLEMENT_AGENT_ARGS word-splits and is appended AFTER the table-built
# flags (claude: -p <prompt> --dangerously-skip-permissions --output-format
# json <extra...> — the JSON-mode flag, issue #67, is part of the table-built
# argv the extra args must land after).
tc_agent_args_set_appends_after_table_flags_claude() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config IMPLEMENT_AGENT_ARGS "--reasoning-effort low --extra-flag"
  run_loop implement >/dev/null 2>&1
  assert_journal_contains \
    "--dangerously-skip-permissions --output-format json --reasoning-effort low --extra-flag" \
    "extra args word-split and appended after claude's table-built flags"
}

# Same for codex, whose table-built flags end with the bypass flag (no model pin
# set here) followed immediately by the prompt positional — the extra args must
# land after the whole argv the table built, i.e. after the prompt.
tc_agent_args_set_appends_after_table_flags_codex() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  wc_set_config REVIEW_AGENT_ARGS "--reasoning-effort low"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "codex exec --dangerously-bypass-approvals-and-sandbox" "codex table-built flags present"
  # The extra args must be the LAST tokens on the invocation line (after the
  # %q-quoted prompt token), proving they were appended rather than inserted
  # mid-argv (which would land them before the prompt, like a model pin).
  line="$(printf '%s\n' "$j" | grep 'codex exec')"
  case "$line" in
    *"--reasoning-effort low") : ;;
    *) wc_fail "extra args must be the trailing tokens of codex's argv: $line" ;;
  esac
}

# The model pin and the args knob compose: the pin's flag renders as today, and
# the extra args knob's words follow it (claude).
tc_agent_args_compose_with_model_pin_claude() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config IMPLEMENT_MODEL "opus-pinned"
  wc_set_config IMPLEMENT_AGENT_ARGS "--reasoning-effort low"
  run_loop implement >/dev/null 2>&1
  assert_journal_contains \
    "--model opus-pinned --reasoning-effort low" \
    "extra args follow the model pin flag (claude)"
}

# Same composition for codex: -m precedes the prompt (per the verified CLI
# shape), and the extra args knob's words follow the whole table-built argv
# (i.e. after the prompt positional, at the very end).
tc_agent_args_compose_with_model_pin_codex() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  wc_set_config REVIEW_MODEL "review-pinned"
  wc_set_config REVIEW_AGENT_ARGS "--reasoning-effort low"
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "--dangerously-bypass-approvals-and-sandbox -m review-pinned" \
    "codex -m still precedes the prompt with the args knob also set"
  line="$(printf '%s\n' "$j" | grep 'codex exec')"
  assert_contains "$line" "--reasoning-effort low" "extra args present on the codex invocation line"
}

# A flag value containing spaces is unsupported (word-splitting, not a single
# token) — documented behaviour, not a bug: a two-word value splits into two argv
# tokens rather than staying quoted as one.
tc_agent_args_word_splits_on_whitespace() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config IMPLEMENT_AGENT_ARGS "--foo bar"
  run_loop implement >/dev/null 2>&1
  assert_journal_contains "--foo bar" "space-separated words both land in the argv"
}

# An agent the per-agent table does not know ends the tick BLOCKED and dispatches
# nothing (the argv builder in the lib returns non-zero for an unknown agent).
tc_unknown_agent_blocks_the_tick() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config IMPLEMENT_AGENT "gpt5"
  run_loop implement >/dev/null 2>&1
  log="$(phase_log implement)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: BLOCKED"
  assert_contains "$(tail -n 1 "$log")" "unknown agent" "names the offending agent"
  assert_one_loop_status "$log"
  assert_not_contains "$(wc_journal)" "sbx exec" "an unknown agent is never dispatched"
}

# The agent runs against the freshly prepared clone (dispatch follows the clone).
tc_dispatch_follows_fresh_clone() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  assert_dir_exists "$HOME/loops/testrepo-implement/.git"
}

# ============================================================================
# Tick outcome from the transcript tail
# ============================================================================

_status_case() { # <phase> <transcript> <expected-word>
  prime_dispatch "$1" "$2"
  run_loop "$1" >/dev/null 2>&1
  log="$(phase_log "$1")"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: $3"
  assert_one_loop_status "$log"
  # None of these plain, hand-written transcripts contain any trace of the
  # real rendered prompt (unlike the codex-echo fixtures above), so neither
  # end of it can match here -- the echo-format-change warning (hardening on
  # #62) must stay silent for every one of these, implement/claude and
  # review/codex alike.
  assert_not_contains "$(cat "$log")" "echo format may have changed" \
    "no prompt echo appears in this transcript at all -- must not warn"
}

tc_status_done()    { _status_case implement $'working...\nLOOP_STATUS: DONE — implemented #7' DONE; }
tc_status_idle()    { _status_case implement $'nothing queued\nLOOP_STATUS: IDLE — no actionable issues' IDLE; }
tc_status_blocked() { _status_case implement $'stuck\nLOOP_STATUS: BLOCKED — needs a human' BLOCKED; }
tc_status_clean()   { _status_case review $'reviewed\nLOOP_STATUS: CLEAN — nothing to change' CLEAN; }

# The LAST LOOP_STATUS line in the transcript is the verdict.
tc_status_uses_last_line() {
  _status_case implement $'LOOP_STATUS: IDLE\nreconsidered\nLOOP_STATUS: DONE' DONE
}

# A transcript with no parseable status means the agent gave no verdict -> BLOCKED.
tc_status_missing_is_blocked() {
  _status_case implement $'the agent said things but never a status line' BLOCKED
}

# --- issue #62: extract_status must not read the prompt echo as the verdict --
#
# Some agent CLIs (codex) echo the ENTIRE rendered prompt into the transcript
# ahead of their own output, and the prompt's "## End of run" section spells
# the LOOP_STATUS vocabulary out as literal examples, including a `BLOCKED`
# one. A naive whole-transcript "take the last match" grep reads that echoed
# example as the verdict, so a mid-run kill (no genuine verdict, non-zero
# agent exit) was misreported as an explicit BLOCKED instead of inferred as
# RETRY — the exact bug a live pong-game QA run found (issue #62).

# (a) Non-zero exit + no genuine verdict, with the prompt echoed ahead of a
# short real turn that never reaches a verdict before the sandbox is killed
# (agent exit 137, mirroring the live `sbx stop` mid-tick QA found) -> RETRY,
# not BLOCKED from the echo's example.
tc_codex_prompt_echo_verdictless_nonzero_exit_yields_retry() {
  prime_dispatch review "$(codex_echo_prefix review)"$'\ncodex\nChecking the open PR queue before touching anything.\nexec\n/bin/bash -lc "gh pr list --state open" in /work\n succeeded in 90ms:\n[]'
  wc_stub_exit_sub sbx exec 137

  run_loop review >/dev/null 2>&1

  log="$(phase_log review)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: RETRY"
  assert_one_loop_status "$log"
  assert_not_contains "$(cat "$log")" "echo format may have changed" \
    "the anchor WAS found here -- no false-positive echo-format-change warning"
}

# (b) A GENUINE verdict written after the echoed prompt still parses, and
# "last one wins" still applies to the agent's OWN real output (not to
# anything inside the echo, whose last LOOP_STATUS-bearing line is the
# `BLOCKED` example — the wrong word, so this would fail loudly if the fix
# ever regressed to reading it).
tc_codex_prompt_echo_genuine_verdict_after_echo_still_parses() {
  prime_dispatch review "$(codex_echo_prefix review)"$'\ncodex\nLOOP_STATUS: IDLE\nreconsidered after checking CI\nLOOP_STATUS: CLEAN — PR #9 reviewed clean, nothing to change'

  run_loop review >/dev/null 2>&1

  log="$(phase_log review)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: CLEAN"
  assert_one_loop_status "$log"
  assert_not_contains "$(cat "$log")" "echo format may have changed" \
    "the anchor WAS found here -- no false-positive echo-format-change warning"
}

# (b2) Hardening: if a FUTURE codex build reformats the echo enough that this
# exact anchor line (the prompt's own last non-blank line) stops appearing
# verbatim, the search silently reverts to the pre-#62 whole-transcript
# fallback with no signal at all -- RETRY would go quietly unreachable on
# codex again. Reusing the real prompt's own FIRST non-blank line (never
# hand-copied, so it can't drift) proves an echo genuinely happened even
# though the tail is gone, so extract_status must log a warning about it (to
# the tick log, never to its own stdout verdict channel) instead of regressing
# silently.
tc_codex_prompt_echo_reformatted_tail_logs_warning() {
  first_line_raw="$(head -n 1 "$WC_REPO_ROOT/.whitecastle/prompts/review.md")"
  first_line="${first_line_raw//\$\{REPO_SLUG\}/testrepo}"
  prime_dispatch review "OpenAI Codex v0.150.0"$'\n--------\nuser\n'"$first_line"$'\n\n...\n\nreformatted end-of-run banner, this build no longer prints the old closing examples verbatim\nLOOP_STATUS: CLEAN'

  run_loop review >/dev/null 2>&1

  log="$(phase_log review)"
  assert_contains "$(cat "$log")" "echo format may have changed" \
    "prompt's first line present but its anchor (last) line missing -- must warn, not regress silently"
  assert_one_loop_status "$log"
}

# (c) claude never echoes the prompt (docs/cli-shapes.md), so its transcripts
# never contain the rendered prompt's tail for the anchor search to find;
# every case below this one (and above, except (b2)) runs with a plain
# synthetic transcript (never the real prompt's own text) and therefore
# already exercises exactly that fallback path — the whole-transcript search,
# unchanged from before #62. tc_status_missing_is_blocked and
# tc_verdictless_nonzero_exit_yields_retry (test_lifecycle.sh) are the two
# that matter here: same claude/implement default as this file's other cases,
# one verdict-less at exit 0 (-> BLOCKED), one at non-zero exit (-> RETRY) —
# both still pass unmodified, including the new echo-format-change warning
# staying silent for both (asserted directly in each). No new test function
# is needed for case (c) — it's a fact about the cases already above and
# below, not a new scenario.
# ------------------------------------------------------------------------------

# The agent's own LOOP_STATUS lines live in the sidecar transcript, not the log,
# so the log still carries exactly one (engine-written) LOOP_STATUS line.
tc_agent_status_not_duplicated_in_log() {
  prime_dispatch implement $'LOOP_STATUS: DONE\nLOOP_STATUS: DONE'
  run_loop implement >/dev/null 2>&1
  assert_one_loop_status "$(phase_log implement)"
}

# The transcript is preserved to a sidecar next to the log for the operator.
tc_transcript_saved_to_sidecar() {
  prime_dispatch implement "hello from the agent"$'\n'"LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  log="$(phase_log implement)"
  sidecar="${log%.log}.transcript"
  assert_file_exists "$sidecar"
  assert_contains "$(cat "$sidecar")" "hello from the agent"
}

# ============================================================================
# LOOP_TOKENS (best-effort, per-CLI)
# ============================================================================

# codex reports a "tokens used" summary -> extracted. Old same-line shape
# (codex-cli 0.132.0, "tokens used: 12345").
tc_tokens_codex_scripted() {
  prime_dispatch review $'work\ntokens used: 12345\nLOOP_STATUS: CLEAN'
  run_loop review >/dev/null 2>&1
  assert_contains "$(cat "$(phase_log review)")" "LOOP_TOKENS: 12345"
}

# codex-cli 0.142.x moved the figure to the NEXT line, comma-separated
# (issue #21). The parser must tolerate this next-line comma-grouped shape and
# strip the thousands separators.
tc_tokens_codex_next_line_comma() {
  prime_dispatch review $'work\ntokens used\n31,698\nLOOP_STATUS: CLEAN'
  run_loop review >/dev/null 2>&1
  log="$(cat "$(phase_log review)")"
  assert_contains "$log" "LOOP_TOKENS: 31698" "next-line comma-grouped figure parsed, commas stripped"
  assert_not_contains "$log" "LOOP_TOKENS: UNKNOWN" "the new codex shape must not read as UNKNOWN"
}

# Fixed (issue #67, follow-up to #64 and to a code-review finding on this
# issue): claude's real argv now always passes --output-format json (see
# tc_implement_invokes_claude_headless), so its raw stdout IS the JSON-sidecar
# shape `wc_agent claude tokens` reads -- no longer dead code. Per LIVE
# VERIFICATION against claude CLI 2.1.214 (docs/cli-shapes.md, 2026-07-18),
# usage.total_tokens does not exist; the real fields are the four-field sum
# (input_tokens + cache_read_input_tokens + cache_creation_input_tokens +
# output_tokens), and the LAST entry of usage.iterations -- the final API
# call -- is preferred over the cumulative top-level usage. This fixture has
# TWO iterations entries whose four-field sums differ from each other AND from
# the cumulative top-level usage, so a filter that summed the wrong thing
# (first entry, or the top-level cumulative figure) would report a different,
# wrong number here -- the core acceptance criterion of this issue's review
# fix.
tc_tokens_claude_last_iteration_wins() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  jq -n '{type:"result", subtype:"success", is_error:false, result:"LOOP_STATUS: DONE",
          usage:{input_tokens:12, cache_creation_input_tokens:7458, cache_read_input_tokens:14968, output_tokens:5,
                 iterations:[
                   {input_tokens:10, cache_creation_input_tokens:5, cache_read_input_tokens:20, output_tokens:1},
                   {input_tokens:2, cache_creation_input_tokens:7453, cache_read_input_tokens:14948, output_tokens:4}
                 ]}}' \
    | wc_stub_stdout sbx
  run_loop implement >/dev/null 2>&1
  log="$(cat "$(phase_log implement)")"
  assert_contains "$log" "LOOP_TOKENS: 22407" \
    "the LAST iterations entry's four-field sum wins (2+14948+7453+4) -- not the first entry's 36, nor the cumulative top-level sum's 22443"
  assert_contains "$log" "LOOP_STATUS: DONE" \
    "status still derives from the sidecar's .result field, unaffected by usage"
}

# When usage.iterations is entirely absent, wc_agent claude tokens falls back
# to the same four-field sum computed over the cumulative top-level .usage.
tc_tokens_claude_top_level_sum_when_iterations_absent() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  jq -n '{type:"result", subtype:"success", is_error:false, result:"LOOP_STATUS: DONE",
          usage:{input_tokens:2, cache_creation_input_tokens:7453, cache_read_input_tokens:14948, output_tokens:4}}' \
    | wc_stub_stdout sbx
  run_loop implement >/dev/null 2>&1
  log="$(cat "$(phase_log implement)")"
  assert_contains "$log" "LOOP_TOKENS: 22407" \
    "falls back to the cumulative top-level four-field sum when usage.iterations is absent"
}

# Same fallback, but usage.iterations is present and explicitly empty (e.g. a
# session that made zero API calls) rather than simply missing -- both shapes
# must degrade the same way.
tc_tokens_claude_top_level_sum_when_iterations_empty() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  jq -n '{type:"result", subtype:"success", is_error:false, result:"LOOP_STATUS: DONE",
          usage:{input_tokens:2, cache_creation_input_tokens:7453, cache_read_input_tokens:14948, output_tokens:4, iterations:[]}}' \
    | wc_stub_stdout sbx
  run_loop implement >/dev/null 2>&1
  log="$(cat "$(phase_log implement)")"
  assert_contains "$log" "LOOP_TOKENS: 22407" \
    "falls back to the cumulative top-level four-field sum when usage.iterations is an empty array"
}

# A usage object present but missing some of the four fields entirely (not
# merely zero -- absent) must still sum to a number via jq's `// 0`
# defaulting, never silently degrade to UNKNOWN just because the shape is
# partial.
tc_tokens_claude_partial_usage_still_degrades_to_a_number() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  jq -n '{type:"result", subtype:"success", is_error:false, result:"LOOP_STATUS: DONE", usage:{output_tokens:9}}' \
    | wc_stub_stdout sbx
  run_loop implement >/dev/null 2>&1
  log="$(cat "$(phase_log implement)")"
  assert_contains "$log" "LOOP_TOKENS: 9" \
    "a partially-missing usage object still sums to a number (missing fields default to 0), never UNKNOWN"
}

# The documented common case: a sidecar with no usage field at all (a
# defensive case -- the engine's own argv always requests one now, but an
# agent build that omits it, or a hand-edited sidecar, must still degrade
# cleanly) reads UNKNOWN, never a fabricated figure. Every prime_dispatch
# implement-phase case throughout this file already exercises exactly this
# path (prime_dispatch wraps with no usage arg), since it is the ordinary
# shape for a transcript-only test that isn't about tokens at all.
tc_tokens_claude_no_usage_field_is_unknown() {
  prime_dispatch implement $'implementing the fix...\nran the tests, all green\nLOOP_STATUS: DONE'
  run_loop implement >/dev/null 2>&1
  log="$(cat "$(phase_log implement)")"
  assert_contains "$log" "LOOP_TOKENS: UNKNOWN" \
    "a sidecar with no usage field yields UNKNOWN, never a fabricated figure"
  assert_contains "$log" "LOOP_STATUS: DONE" "the unknown token count never disturbs the status"
}

# A sidecar that fails to parse as JSON at all (garbled/truncated stdout, e.g.
# from a crashed sandbox) must degrade to UNKNOWN tokens and an empty derived
# transcript -- never crash the tick under set -e. Exercises the jq-failure
# fallback in run_phase directly (loop.sh), distinct from every OTHER case in
# this file, which scripts well-formed JSON via wc_claude_json/jq -n.
tc_claude_invalid_json_sidecar_degrades_gracefully() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '1\n' | wc_stub_stdout gh
  printf 'not json at all -- the sandbox printed garbage\n' | wc_stub_stdout sbx
  run_loop implement >/dev/null 2>&1
  log_path="$(phase_log implement)"
  log="$(cat "$log_path")"
  assert_contains "$log" "LOOP_TOKENS: UNKNOWN" "unparseable JSON yields UNKNOWN tokens, never a crash"
  assert_one_loop_status "$log_path"
  assert_contains "$(tail -n 1 "$log_path")" "LOOP_STATUS: BLOCKED" \
    "an empty derived transcript (jq failed) has no verdict -> BLOCKED at agent exit 0"
}

# The JSON sidecar (issue #67) is preserved next to the derived transcript, not
# just folded into it -- `wc_agent claude tokens` and an operator debugging a
# parse failure both need the raw file, and it must itself be valid JSON.
tc_claude_json_sidecar_saved_alongside_transcript() {
  prime_dispatch implement $'hello from the agent\nLOOP_STATUS: DONE'
  run_loop implement >/dev/null 2>&1
  log="$(phase_log implement)"
  sidecar="${log%.log}.claude.json"
  transcript="${log%.log}.transcript"
  assert_file_exists "$sidecar"
  assert_file_exists "$transcript"
  jq empty "$sidecar" || wc_fail "claude JSON sidecar must itself be valid JSON: $sidecar"
  assert_contains "$(cat "$sidecar")" "hello from the agent" "the sidecar carries the .result text too"
}

# The codex (review) path never produces a JSON sidecar at all -- issue #67
# only touches the claude branch; codex's dispatch is byte-for-byte unchanged.
tc_review_codex_has_no_json_sidecar() {
  prime_dispatch review "LOOP_STATUS: CLEAN"
  run_loop review >/dev/null 2>&1
  log="$(phase_log review)"
  assert_no_dir "${log%.log}.claude.json" "codex never writes a claude JSON sidecar"
}

# Token extraction is strictly per-agent-CLI: prose that merely mentions "tokens"
# with a number, in a shape the configured CLI does not itself emit, must NOT be
# scraped (the old generic any-CLI fallback is gone) -> UNKNOWN. The number here
# lives in claude's .result reply text, not in the sidecar's .usage block, which
# is the only place wc_agent claude tokens ever looks (issue #67).
tc_tokens_prose_is_not_scraped() {
  prime_dispatch implement $'used a lot of tokens today: 999999\nLOOP_STATUS: DONE'
  run_loop implement >/dev/null 2>&1
  log="$(cat "$(phase_log implement)")"
  assert_contains "$log" "LOOP_TOKENS: UNKNOWN" "no generic fallback captures prose numbers"
  assert_not_contains "$log" "999999" "arbitrary transcript numbers are never taken as tokens"
}

# Absent usage -> UNKNOWN, and it does not disturb the tick's status.
tc_tokens_missing_is_unknown() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  log="$(cat "$(phase_log implement)")"
  assert_contains "$log" "LOOP_TOKENS: UNKNOWN"
  assert_contains "$log" "LOOP_STATUS: DONE"
}

# An UNKNOWN token count never changes the exit code (best-effort by contract).
tc_unknown_tokens_keep_exit_zero() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  set +e
  run_loop implement >/dev/null 2>&1
  rc=$?
  set -e
  assert_eq "$rc" "0" "unknown tokens must not affect exit code"
}

# The token line is recorded and the LOOP_STATUS line remains the log's tail.
tc_token_line_precedes_final_status() {
  prime_dispatch review $'tokens used: 77\nLOOP_STATUS: DONE'
  run_loop review >/dev/null 2>&1
  log="$(phase_log review)"
  assert_contains "$(tail -n 1 "$log")" "LOOP_STATUS: DONE" "status is the final line"
  assert_contains "$(cat "$log")" "LOOP_TOKENS: 77" "token line recorded"
}

# A gated-idle tick runs no agent and carries no token line.
tc_gated_idle_has_no_token_line() {
  run_loop implement >/dev/null 2>&1   # empty queue: gh unscripted -> IDLE
  log="$(cat "$(phase_log implement)")"
  assert_contains "$log" "LOOP_STATUS: IDLE"
  assert_not_contains "$log" "LOOP_TOKENS" "gated-idle carries no token line"
  assert_not_contains "$(wc_journal)" "sbx exec" "gated-idle runs no agent"
}

# A gate failure blocks with no agent and no token line.
tc_gate_blocked_has_no_token_line() {
  wc_stub_exit gh 1
  run_loop implement >/dev/null 2>&1
  log="$(cat "$(phase_log implement)")"
  assert_contains "$log" "LOOP_STATUS: BLOCKED"
  assert_not_contains "$log" "LOOP_TOKENS" "gate-blocked carries no token line"
}

# ============================================================================
# Relabel-on-block enforcement (issue #27)
# ============================================================================

# Prep for the post-BLOCKED label recheck: a real fixture repo, the gate query
# answering with a specific issue number, and the recheck (`gh api
# .../issues/<n>/labels`) answering independently — the two are stubbed
# separately (different gh subcommand families, "issue" vs "api") so one case
# can script "what the gate saw" and "what the recheck finds afterward"
# independently within a single tick.
# Call as: prime_relabel_check <phase> <issue-number> <post-check-labels> <transcript>
# <transcript> is wrapped as a claude JSON sidecar for the implement phase,
# same as prime_dispatch above (issue #67) — the review phase (codex) scripts
# it as-is.
prime_relabel_check() {
  url="$(wc_make_fixture_repo target)"
  wc_set_config REPO_URL "$url"
  printf '%s\n' "$2" | wc_stub_stdout_sub gh issue
  printf '%s\n' "$3" | wc_stub_stdout_sub gh api
  wc_script_agent_stdout "$1" "$4"
}

# Regression (issue #27): the #20 fix relies entirely on prompt prose ("relabel
# before ending BLOCKED"), and QA caught the agent skipping it in live use — a
# BLOCKED tick that never relabeled its issue off AFK:implement, so the issue
# silently re-enters the queue and re-blocks forever. Nothing on the engine
# side ever verified the prompt was followed. The engine must catch this
# itself: a BLOCKED tick whose presumed issue (the oldest/lowest-numbered one
# queued at gate time) still carries the phase label gets a surfaced warning —
# in the log, AND on the operator-visible LOOP_STATUS tail line, since that is
# the only line the operator/clock ever reads. Fails on main (no such check
# exists at all) and passes with the fix.
#
# The assertions below are chained with && rather than run as separate
# statements: bash 3.2's errexit does not propagate inside a $(...) command
# substitution, and wc_run_file captures every tc_* through exactly one — so an
# unchained failing assertion would silently let execution fall through to the
# next statement instead of failing the test (verified against this suite: an
# unchained version of this test still reported "ok" against unfixed code,
# because assert_one_loop_status — its last statement — passes regardless).
tc_blocked_tick_warns_when_issue_still_labeled() {
  prime_relabel_check implement 7 "AFK:implement" $'stuck\nLOOP_STATUS: BLOCKED — needs a human'
  run_loop implement >/dev/null 2>&1
  log_path="$(phase_log implement)"
  log="$(cat "$log_path")"
  tail_line="$(tail -n 1 "$log_path")"
  assert_contains "$log" "issue #7 still carries AFK:implement" "engine surfaces the unenforced relabel" &&
  assert_contains "$log" "#27" "keeps the #27 breadcrumb regardless of exact wording" &&
  assert_contains "$tail_line" "LOOP_STATUS: BLOCKED" &&
  assert_contains "$tail_line" "issue #7 still carries AFK:implement" \
    "the warning reaches the one line the operator/clock actually reads" &&
  assert_one_loop_status "$log_path"
}

# No false positive: once the issue IS relabeled off AFK:implement (the #20
# fix's healthy path — e.g. handed off to AFK:blocked), the recheck must stay
# silent and the LOOP_STATUS detail must be exactly what it always was.
tc_blocked_tick_no_warning_when_relabeled_off() {
  prime_relabel_check implement 7 "AFK:blocked" $'handing off\nLOOP_STATUS: BLOCKED — dependency'
  run_loop implement >/dev/null 2>&1
  log_path="$(phase_log implement)"
  log="$(cat "$log_path")"
  assert_not_contains "$log" "#27" "no warning once the issue is relabeled off :implement" &&
  assert_contains "$(tail -n 1 "$log_path")" \
    "LOOP_STATUS: BLOCKED — implement via claude (agent exit 0)" \
    "detail is unchanged when the hand-off happened correctly"
}

# The recheck must never run outside a BLOCKED outcome — no extra gh call and
# no cost on the common DONE/CLEAN/IDLE paths. Checked against the engine's
# own relabel-check invocation (`--jq '.[].name'`, unique to check_relabel_on_block
# in loop.sh) rather than the bare substring "gh api": issue #43 taught the
# rendered prompts themselves to instruct the agent to run `gh api` for the
# advisory inline-PR-review feature, so a plain "gh api" substring check would
# now false-positive on prompt prose that was journaled as part of dispatch,
# not on an actual extra engine-side call.
tc_non_blocked_tick_never_probes_issue_labels() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  assert_not_contains "$(wc_journal)" ".\[\].name" \
    "a non-BLOCKED tick never probes issue labels"
}

# The same check applies to the review phase: its own terminal hand-off (after
# two bounce-backs, relabeling to AFK:blocked) carries the identical
# unenforced-relabel risk as the implement phase's #20 hand-off.
tc_blocked_tick_warns_for_review_phase_too() {
  prime_relabel_check review 9 "AFK:review" $'still stuck\nLOOP_STATUS: BLOCKED — needs a human'
  run_loop review >/dev/null 2>&1
  log="$(cat "$(phase_log review)")"
  assert_contains "$log" "issue #9 still carries AFK:review" &&
  assert_contains "$log" "#27" "keeps the #27 breadcrumb for the review phase too"
}

# ============================================================================
# Self-hosting SELF_HOSTED guard (issue #32)
# ============================================================================

# Default (SELF_HOSTED unset, as in the test config): both rendered prompts
# carry the current payload-protection guard unchanged, each with its own
# phase-specific scope clause, and neither carries the self-hosting wording.
tc_render_guard_default_forbids_payload_edits() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  run_loop implement >/dev/null 2>&1
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  # shellcheck disable=SC2016  # backticks are literal markdown in the rendered prompt, not command substitution
  assert_contains "$j" 'Never edit anything under `.whitecastle/`, and never touch files outside the scope of the one issue you pick.' \
    "implement prompt keeps the default guard, scoped to the issue"
  # shellcheck disable=SC2016  # backticks are literal markdown in the rendered prompt, not command substitution
  assert_contains "$j" 'Never edit anything under `.whitecastle/`, and confine every change to the one PR you pick.' \
    "review prompt keeps the default guard, scoped to the PR"
  assert_not_contains "$j" "payload is the product itself" \
    "self-hosting guard text absent when SELF_HOSTED is unset"
}

# SELF_HOSTED=false is explicitly the default, same as unset.
tc_render_guard_explicit_false_is_default() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config SELF_HOSTED "false"
  run_loop implement >/dev/null 2>&1
  j="$(wc_journal)"
  # shellcheck disable=SC2016  # backticks are literal markdown in the rendered prompt, not command substitution
  assert_contains "$j" 'Never edit anything under `.whitecastle/`, and never touch files outside the scope of the one issue you pick.' \
    "SELF_HOSTED=false renders the same default guard as unset"
}

# SELF_HOSTED=true: both rendered prompts put payload edits in scope, still
# require green verification before commit, and still forbid editing the
# installed config file — with each phase's own scope clause preserved, each
# phase's own "in scope for this <noun>" fragment matching its noun (issue vs
# PR), and the default guard sentence gone.
tc_render_guard_self_hosted_puts_payload_in_scope() {
  prime_dispatch implement "LOOP_STATUS: DONE"
  wc_set_config SELF_HOSTED "true"
  run_loop implement >/dev/null 2>&1
  run_loop review >/dev/null 2>&1
  j="$(wc_journal)"
  assert_contains "$j" "payload is the product itself" \
    "self-hosting guard puts payload edits in scope"
  assert_contains "$j" "keep verification green before you commit" \
    "self-hosting guard still requires green verification before commit"
  # shellcheck disable=SC2016  # backticks are literal markdown in the rendered prompt, not command substitution
  assert_contains "$j" 'installed `.whitecastle/config` file' \
    "self-hosting guard still forbids editing the installed config"
  assert_contains "$j" "is still never edited" \
    "self-hosting guard states the installed config is never edited"
  assert_contains "$j" "in scope for this issue." \
    "implement's self-hosted guard says 'issue', not a fixed noun leaked from another phase"
  assert_contains "$j" "in scope for this PR." \
    "review's self-hosted guard says 'PR', not implement's 'issue' noun"
  assert_contains "$j" "never touch files outside the scope of the one issue you pick." \
    "implement's scope clause survives in self-hosted mode"
  assert_contains "$j" "confine every change to the one PR you pick." \
    "review's scope clause survives in self-hosted mode"
  # shellcheck disable=SC2016  # backticks are literal markdown in the rendered prompt, not command substitution
  assert_not_contains "$j" 'Never edit anything under `.whitecastle/`, and' \
    "default guard sentence gone once self-hosted"
}

wc_run_file
