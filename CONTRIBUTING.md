# Contributing to White Castle

White Castle packages the infrastructure for running a RALPH loop — an
autonomous implement/review cycle — against any GitHub repo. The golden rule
for working in this repo: everything an installation receives lives in
`.whitecastle/`, the payload, copied verbatim into target repos. Everything
else here — docs, tests, agent instructions, this file — exists only to
develop that payload and is never itself installed. Before making a change,
know which side of that line it falls on.

Read [CONTEXT.md](CONTEXT.md) first. It's the normative glossary (trigger,
tick, phase, payload, bounce-back, …) and the rest of this repo's docs,
including this one, assume its vocabulary.

## Getting set up

Clone the repo. To build and test it you need:

- `bash`, `git`
- `jq` — the test harness runs the real `jq` against JSON fixtures
  (deliberately not stubbed)
- `shellcheck` on `PATH` (`brew install shellcheck`) — the suite's first gate

You do **not** need `sbx`, a real `gh`, `launchctl`, or the `claude`/`codex`
CLIs to work on this repo — the test harness stubs all of those out. They
only matter if you're operating an installed loop for real.

Run the suite from the repo root:

```bash
bash tests/run.sh
```

It runs two gates in order and exits non-zero if either fails: **shellcheck**
over every payload and harness script, then the **black-box suite**
(`tests/test_*.sh`) — the payload's own scripts run as real subprocesses in a
hermetic world (`$HOME`, `$TMPDIR`, and `$PATH` all redirected to a throwaway
sandbox per test), so no run ever creates a real sandbox, calls real GitHub,
or touches a real schedule. A PR isn't ready until `tests/run.sh` passes
clean. See [tests/README.md](tests/README.md) for how the harness works.

## Coding standards

[.whitecastle/CODING_STANDARDS.md](.whitecastle/CODING_STANDARDS.md) is where
coding standards live — the seed file the payload ships into every target
repo for that project to fill in, and the file a reviewing agent reads. For
this repo's own shell scripts, the standard is whatever is already here:
`#!/usr/bin/env bash`, `set -euo pipefail`, and shellcheck-clean (the first
gate of `tests/run.sh` enforces the last one directly).

The project relies on the hermetic, black-box approach above rather than on
convention alone — add tests for any change, in the same style as the
existing suite: assert only externally observable behavior (commands
issued, files left behind, a log's status line), never script internals.

## Workflow

Issues live in this repo's GitHub Issues, managed with the `gh` CLI
(`gh issue create`, `gh issue list`, …) — see
[docs/agents/issue-tracker.md](docs/agents/issue-tracker.md) for the exact
conventions in use. File one before starting anything beyond a trivial fix.

Branches are typically named after the issue they close — `afk/<n>-slug`,
the same convention the loop itself uses on target repos (see CONTEXT.md's
**AFK** entry) — though a short descriptive name works too.

Open a PR against `main`. CI (`.github/workflows/ci.yml`) runs
`tests/run.sh` on every PR and is the authoritative check — the same
principle the loop itself follows when it reviews a target repo's PRs: the
CI verdict rules, not a locally run pass. Get it green before asking for
review.

## Recording decisions

A significant, hard-to-reverse design decision gets an ADR under
[docs/adr/](docs/adr/), numbered sequentially (`0001-`, `0002-`, …) with a
kebab-case slug naming the decision, e.g.
`0002-tick-time-rendered-harness-agnostic-prompts.md`. Follow the existing
shape: a title stating the decision (not a question), a short paragraph of
context and what was decided, a `## Considered options` list of the
alternatives and why each lost, and a closing section on the consequences or
the reasoning behind the choice. If a later change refines a decision rather
than replacing it, add an `## Amendment: …` section to the existing ADR
instead of opening a new one — see `0001` for an example.

If a change introduces or changes a domain term, update
[CONTEXT.md](CONTEXT.md), the normative glossary, in the same PR.

## Local agent skills

This repo vendors some third-party development skills locally, under
`.agents/skills/` (mirrored at `.claude/skills/`), for whoever is using an
agent to develop it — issue triage, code review, TDD helpers, and the like.
They're not tracked in version control and aren't required to build, test,
or contribute to the code.
