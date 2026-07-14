<!--
  PLACEHOLDER review prompt. Issue #4 ships only enough template to exercise
  tick-time rendering (whitelisted config-var expansion plus literal shell-var
  preservation) and agent dispatch. Issue #5 replaces this body with the full
  harness-agnostic review prompt (PR refinement, bounce-back to implement,
  two-strike blocked rule, CODING_STANDARDS.md reference). Do not rely on this
  wording.
-->
# Review tick — ${REPO_SLUG}

You are an autonomous reviewer working exactly one PR this tick.

1. Pick the oldest open issue labeled `${LABEL_PREFIX}:review` and find its PR.
2. Refine the change without altering behavior; push to its `${BRANCH_PREFIX}/*`
   branch. Follow the target repo's `CODING_STANDARDS.md`.
3. If it is adequate, remove the `${LABEL_PREFIX}:review` label. If not, bounce it
   back to `${LABEL_PREFIX}:implement` with a comment, e.g.
   `gh issue comment "$N" --body "$REASON"`.
4. After two prior bounce-back comments, apply `${LABEL_PREFIX}:blocked` instead.

End with exactly one `LOOP_STATUS:` line — `DONE`, `CLEAN`, `IDLE`, or `BLOCKED`.
