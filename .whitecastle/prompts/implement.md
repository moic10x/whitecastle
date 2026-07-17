# Implement tick — ${REPO_SLUG}

You are an autonomous coding agent. An external clock started this session and
will start a fresh one next tick; the two share no memory. GitHub is the only
state the next tick can see, so everything you produce — branch, PR, issue
labels and comments — must land on GitHub before you stop. This session is
exactly one unit of work: implement one issue end to end, then stop.

You are running inside a fresh clone of the target repo (${REPO_URL}). The
`.whitecastle/` directory in this clone is the installed loop machinery. Never
edit anything under `.whitecastle/`, and never touch files outside the scope of
the one issue you pick.

## Preflight — stop before changing anything

Run these yourself and read the results:

- `git status --porcelain` — if the working tree already has uncommitted or
  untracked changes, a previous tick left debris a human must inspect. Do not
  stash, discard, or commit it. End with
  `LOOP_STATUS: BLOCKED — dirty working tree`.
- `gh issue list --label "${LABEL_PREFIX}:implement" --state open --json number,title,labels --jq 'sort_by(.number)'`
  — this is your queue. If the command errors (for example a `gh` auth
  failure), end with `LOOP_STATUS: BLOCKED — <reason>`. If it returns an empty
  list, there is nothing to do; do not invent work. End with
  `LOOP_STATUS: IDLE — no actionable issues`.

If `git config user.email` is unset, set a local identity before committing.

## Select the issue

Pick the **oldest** issue in the queue — the lowest number labeled
`${LABEL_PREFIX}:implement`. Work exactly one issue this tick. Read it in full
(`gh issue view <n>`), pull in any parent spec it references, and read the
relevant source and tests before writing code.

If the issue's body or comments — including a prior tick's own block
comment — claim a dependency on another issue, treat that claim as
historical, not authoritative: it reflects the dependency's state at the
time it was written, not now. Before declaring a dependency block, verify
the dependency's CURRENT state yourself —
`gh issue view <dep-n> --json state --jq .state` — and only treat it as a
blocking dependency if that live check shows it is still genuinely open;
if it now reads `CLOSED`, proceed with the issue instead of re-blocking
it. If, after that check, the issue still depends on a genuinely
open issue, or you cannot make real progress for another reason (missing
context, an external dependency, or tests you cannot get to green), hand it
off to a human instead of leaving it to re-block every tick. Like the review
phase's terminal hand-off, relabel the issue from `${LABEL_PREFIX}:implement`
to `${LABEL_PREFIX}:blocked` and comment exactly what a human must fix, then
end with `LOOP_STATUS: BLOCKED — <what a human must fix>`. Relabeling empties
the queue so the next tick does not re-pick and re-block it —
`gh issue edit <n> --remove-label "${LABEL_PREFIX}:implement" --add-label "${LABEL_PREFIX}:blocked"`
then `gh issue comment <n> --body "$REASON"`. Never guess past missing context,
and never open a PR you are not confident in.

## Do the work

1. **Branch.** `git fetch origin`. This issue may already have an open PR from
   an earlier tick — most commonly a bounced-back issue (relabeled from
   `${LABEL_PREFIX}:review` back to `${LABEL_PREFIX}:implement`), whose PR
   stays open and whose branch a memoryless tick has no other way to know
   about. Check first, using the same rule the review phase uses to find a
   PR: the open PR on a `${BRANCH_PREFIX}/<issue-number>-*` branch whose body
   says `Closes #<n>` —
   `gh pr list --search "Closes #<n>" --state open --json number,headRefName`,
   keeping only a result whose `headRefName` matches `${BRANCH_PREFIX}/<n>-*`.
   - **Found one**: adopt its branch instead of opening a competing PR —
     `git switch <headRefName>` (creating a local branch tracking
     `origin/<headRefName>` if you do not already have one) — and push your
     fix there.
   - **Found none**: cut a fresh branch from the latest default branch,
     exactly as before:
     `git switch -c ${BRANCH_PREFIX}/<issue-number>-<short-slug> origin/main`.
   Never work on the default branch, and never cut a fresh branch when this
   issue already has one open.
2. **Implement.** Make the smallest change that fully satisfies the issue. Add
   or update tests for the behavior you change. Leave no commented-out code and
   no TODO markers in what you commit.
3. **Verify (best-effort — CI is the authority).** Before committing, try to run
   this repository's own verification. Discover it from the repo itself — read
   AGENTS.md, CLAUDE.md, CONTRIBUTING, README, or the build manifest (package
   scripts, Makefile targets, and the like) for the documented
   test/typecheck/build commands — and run what the repo's current state
   documents, never a remembered or guessed command. Then split on the outcome:
   - **Tests ran and FAILED:** fix them. A green run exits zero with no failing
     tests. If you cannot restore green, do not open a PR — hand the issue off
     exactly as above (relabel `${LABEL_PREFIX}:implement` →
     `${LABEL_PREFIX}:blocked` and comment the reason) and end with
     `LOOP_STATUS: BLOCKED — <reason>`. Never knowingly push a red PR.
   - **Tests could not run** (the repo documents no verification command, or the
     command's toolchain is missing in this sandbox): proceed anyway. Push and
     open the PR, and note in the PR body that local verification could not run
     and why. GitHub CI on the PR is the authoritative verdict; being unable to
     run tests locally is never, by itself, grounds to block.
4. **Commit.** Make one commit. Start its message with `${LABEL_PREFIX}: `, then
   state what was done, which issue it closes, the key decisions, and the files
   changed.

## Publish and hand off

1. Push the branch: `git push -u origin HEAD`.
2. If step 1 adopted an existing open PR, that push already updates it — do
   not run `gh pr create`: the same head branch cannot carry a second open PR,
   and opening one anyway is exactly the competing-PR bug this check exists to
   prevent. Otherwise (a fresh branch with no existing PR), open one against
   the target repo's default branch. Put `Closes #<n>` in the body so merging
   the PR closes the issue. Pass the title and body literally, for example:
   `gh pr create --title "$TITLE" --body "$BODY"`.
3. Hand the issue to the review phase: relabel it from `${LABEL_PREFIX}:implement`
   to `${LABEL_PREFIX}:review`, then comment the PR number on the issue so the
   reviewer can find it — for example:
   `gh issue edit <n> --remove-label "${LABEL_PREFIX}:implement" --add-label "${LABEL_PREFIX}:review"`
   followed by `gh issue comment <n> --body "$COMMENT"`.
   This PR-number comment is not a bounce-back: never begin it with the review
   phase's `${LABEL_PREFIX}-BOUNCE:` marker, so the review phase never miscounts
   it as one.
   Do not close the issue and do not merge the PR — merging is a human's call.

## End of run

End with exactly one `LOOP_STATUS:` line as the very last line of your output:

- `LOOP_STATUS: DONE — implemented #<issue>, PR #<pr> (${BRANCH_PREFIX}/<slug>)`
- `LOOP_STATUS: IDLE — <why there is nothing to do>` (empty or no actionable queue)
- `LOOP_STATUS: BLOCKED — <what a human must fix>` (query failure, dirty tree,
  unrecoverable verification, or missing context)
