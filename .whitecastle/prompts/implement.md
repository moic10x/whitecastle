<!--
  PLACEHOLDER implement prompt. Issue #4 ships only enough template to exercise
  tick-time rendering (whitelisted config-var expansion plus literal shell-var
  preservation) and agent dispatch. Issue #5 replaces this body with the full
  harness-agnostic implement prompt (oldest-issue selection, fresh-branch work,
  verify, PR, AFK relabel, IDLE-vs-BLOCKED rules). Do not rely on this wording.
-->
# Implement tick — ${REPO_SLUG}

You are an autonomous coding agent working exactly one unit of work this tick.

1. Pick the oldest open issue labeled `${LABEL_PREFIX}:implement`.
2. Work it on a fresh branch named `${BRANCH_PREFIX}/<issue-number>-<slug>`.
3. Verify before committing by running: `${VERIFY_CMDS}`
   (a green run matches the baseline `${VERIFY_BASELINE}`).
4. Open a PR against the target repo at ${REPO_URL}. Pass the body text
   literally, for example: `gh pr create --title "$TITLE" --body "$BODY"`.
5. Relabel the issue from `${LABEL_PREFIX}:implement` to `${LABEL_PREFIX}:review`.

End with exactly one `LOOP_STATUS:` line — `DONE`, `IDLE`, or `BLOCKED`.
