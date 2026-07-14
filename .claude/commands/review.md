---
description: One RALPH review pass — pick the oldest unreviewed ralph/* PR, refine it for clarity and correctness without changing behavior, push, and mark it reviewed.
allowed-tools: Bash(gh pr list:*), Bash(git branch:*), Bash(git status:*)
---

# Task

Review the oldest unreviewed loop PR and improve code clarity, consistency, and maintainability while preserving exact functionality.

The implement pass runs in separate scheduled sessions and hands work over only through GitHub: each iteration is one `ralph/*` branch with one open PR. A PR counts as **reviewed** once its branch has a commit whose message starts with `RALPH-REVIEW:` — that marker is what keeps scheduled review passes idempotent.

# Context

## Loop workspace

- Current branch: !`git branch --show-current`
- Working tree: !`git status --porcelain`

## Open loop PRs

!`gh pr list --state open --json number,title,headRefName,url --jq '[.[] | select(.headRefName | startswith("ralph/"))]'`

# Select the PR

1. If the PR list above is empty, there is nothing to review; if it shows an error or the working tree already has uncommitted changes, a human must look first (see End of run for the status line in each case). Never stash or discard changes you did not make.
2. For each listed PR from oldest to newest (lowest number first), run `gh pr view <n> --json commits --jq '[.commits[].messageHeadline]'` and skip any PR that already has a `RALPH-REVIEW:` commit.
3. Pick the first unreviewed PR and check out its branch: `git fetch origin`, then `gh pr checkout <n>`. Review exactly one PR per session.
4. Load the change: `gh pr diff <n>` and `git log origin/main..HEAD --oneline`, plus the issue the PR references.

# Review process

1. **Understand the change**: Read the diff and commits to understand the intent.

2. **Analyze for improvements**: Look for opportunities to:
   - Reduce unnecessary complexity and nesting
   - Eliminate redundant code and abstractions
   - Improve readability through clear variable and function names
   - Consolidate related logic
   - Remove unnecessary comments that describe obvious code
   - Avoid nested conditional expressions — prefer explicit if/else chains
   - Choose clarity over brevity - explicit code is often better than overly compact code

3. **Check correctness**:
   - Does the implementation match the intent? Are edge cases handled?
   - Are new/changed behaviours covered by tests?
   - Are there unchecked assumptions, silently swallowed exceptions, or unsafe type coercions?
   - Does the change introduce injection vulnerabilities, credential leaks, or other security issues — in this repo especially, any output path that could leak secrets, source bodies, or PII?

4. **Maintain balance**: Avoid over-simplification that could:
   - Reduce code clarity or maintainability
   - Create overly clever solutions that are hard to understand
   - Combine too many concerns into single functions or components
   - Remove helpful abstractions that improve code organization
   - Make the code harder to debug or extend

5. **Apply project standards**: Follow the coding standards defined in @CODING_STANDARDS.md and the stable rules in `CLAUDE.md` (already loaded in this session).

6. **Preserve functionality**: Never change what the code does - only how it does it. All original features, outputs, and behaviors must remain intact.

# Execution

If you find improvements to make:

1. Make the changes directly on the PR branch.
2. Run `python -m compileall -q src plugins tests` and `python -m pytest -q`. If your refinement breaks the suite and you cannot restore green, revert your edits entirely rather than pushing a red branch.
3. Commit with a message starting `RALPH-REVIEW:` describing the refinements, and push.

If the code is already clean and well-structured, record the pass anyway so the next review session skips this PR: `git commit --allow-empty -m "RALPH-REVIEW: clean pass"` and push.

Either way, leave a short comment on the PR (`gh pr comment <n> --body "..."`) summarizing what the review checked and found. Never merge the PR, never close issues, and never change what the code does.

# End of run

The scheduler cannot see inside this session — it reads the log. End with exactly one status line as the very last line of your output:

- `LOOP_STATUS: DONE — PR #<n> refined, RALPH-REVIEW commit pushed`
- `LOOP_STATUS: CLEAN — PR #<n> reviewed clean, marker pushed`
- `LOOP_STATUS: IDLE — no unreviewed loop PRs` (signals the operator may pause the schedule)
- `LOOP_STATUS: BLOCKED — <what a human must fix>`
