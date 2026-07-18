# White Castle

Packaged infrastructure for running a RALPH loop against any repo: an autonomous
implement/review cycle where a scheduler fires ticks, each tick runs headless Claude
in a sandbox, and GitHub is the only state between ticks. This repo is the source of
truth; target repos receive an installed copy.

## Language

**White Castle**:
The product — this repo. Loop engine, prompt templates, and setup wizard, packaged
for installation into any target repo.
_Avoid_: Sandcastle (the predecessor it replaced), RALPH (the loop pattern, not the product)

**AFK**:
The loop's GitHub-visible brand: `AFK:*` labels, `afk/*` branches, `AFK:` commit
and PR prefixes (both prefixes configurable). One unit of work reads
`AFK:implement` → `afk/42-slug` → `AFK: <summary>` PR.
_Avoid_: RALPH/ralph prefixes on GitHub objects, Sandcastle label

**Target repo**:
A repo that White Castle is installed into and whose issues the loop works.
_Avoid_: Host repo, client repo

**Payload**:
The literal `.whitecastle/` directory at this repo's root — exactly the files an
installation receives, copied verbatim. Nothing outside it is ever installed.

**Installation**:
The `.whitecastle/` folder inside a target repo — a copy of the payload plus that
repo's config, created by the setup wizard.

**Trigger**:
One firing of the clock. A trigger dispatches both phases in parallel, each as its
own tick. The clock knows nothing about previous triggers; per-phase locks
serialize overlap.

**Tick**:
One phase's headless agent session within a trigger: implements one issue or
reviews one PR, then exits. Ticks share no memory; GitHub carries all state
between them.
_Avoid_: Run, iteration (an issue's lifecycle spans multiple ticks)

**Phase**:
One of the loop's two jobs — `implement` or `review`. Each phase has its own
prompt, lock, tick path, and sandbox; both fire on every trigger.

**Clock**:
Whatever fires triggers on a schedule — a launchd plist, cron entry, or Claude
Desktop routine. Calls `.whitecastle/loop.sh` and nothing else.
_Avoid_: Scheduler (ambiguous with the sandbox's internals)

**Base clone**:
The fetch-only cached clone of the target repo (`~/loops/<repo>-base`) that each
tick re-clones from. Never worked in directly; shared by both phases.

**Tick path**:
A phase's stable workspace path (`~/loops/<repo>-implement`, `~/loops/<repo>-review`)
that gets a fresh clone every tick and that the phase's sandbox is permanently
bound to. Stability is load-bearing: sbx bakes the path into the sandbox spec at
creation.
_Avoid_: Workspace (too generic), workdir

**Loop sandbox**:
The named, persistent Docker Sandbox (an `sbx` sandbox — on macOS a per-sandbox
microVM on Apple's Virtualization.framework, not a host-Docker container, and sbx
needs no Docker Desktop) the loop runs agents in; auth lives in its filesystem.
Distinct from the user's interactive sandboxes.

**Quarantine**:
Where a dirty tick path is moved (`~/loops/quarantine/<slug>-<timestamp>-<phase>/`)
before re-cloning, preserving crash debris for audit instead of discarding it. The
slug prefix keeps two repos' quarantines from colliding on the same machine.

**Prompt template**:
A phase's instructions (`.whitecastle/prompts/<phase>.md`) — plain,
harness-agnostic markdown with `${VAR}` config references, rendered fresh by the
engine at every tick and passed as text to whichever agent CLI the phase uses.
Never installed into `.claude/commands/`; the agent gathers its own context by
running the commands the prompt names.
_Avoid_: Slash command, command file

**AFK label**:
The label that marks an issue as the loop's work token and names its current state:
`AFK:implement` (queued for implementation), `AFK:review` (PR open, queued for
review), `AFK:blocked` (needs a human). No AFK label + open PR = awaiting human
merge — visible in the PR list too, since the loop opens PRs as drafts and the
review phase flips a cleared PR to ready in the same step it removes the label. Labels replace Sandcastle's `RALPH-REVIEW:` marker commits as the loop's
idempotency mechanism.
_Avoid_: Sandcastle label, marker commit

**Bounce-back**:
Review relabeling an issue from `AFK:review` to `AFK:implement` with a comment
explaining what must change. After two bounce-backs the issue goes to `AFK:blocked`
instead of ping-ponging.

**LOOP_STATUS**:
The greppable last line of every tick's log — `DONE`, `CLEAN`, `IDLE`, `BLOCKED`,
or `RETRY` — the only signal the operator and clock ever read. `BLOCKED` means a
human is needed. `RETRY` (issue #54) is *inferred* when a tick's agent transcript
has no parseable `LOOP_STATUS:` line AND the agent process exited non-zero — e.g.
a transient infra error like an overloaded-API HTTP 529 that kills the agent
before it emits a verdict. Rather than page a human as `BLOCKED` would, the tick
is left for the next trigger to retry with no operator action. The
non-zero-exit-without-a-verdict signal is only a *proxy* for "the agent died
before doing any work": the engine does NOT verify that GitHub state is actually
unchanged, so `RETRY` is a best-effort inference, not a guarantee that nothing
was mutated. A verdict-less transcript that exited zero is still `BLOCKED`.
"No parseable `LOOP_STATUS:` line" is judged against the agent's OWN output: a
CLI whose transcript echoes the whole rendered prompt (codex) necessarily
echoes the prompt's own literal `LOOP_STATUS:` examples too, so `extract_status`
skips past that echoed copy before looking for a verdict — otherwise the
echo's example reads as an explicit status and a mid-run kill never reaches
`RETRY` at all (issue #62).

**Operator**:
The human who runs setup, watches LOOP_STATUS, merges PRs, and pauses the clock.
Real-environment changes (sandbox creation, logins, schedules) are always operator
steps, never automated in tests or CI.
