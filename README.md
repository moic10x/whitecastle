# White Castle

Packaged infrastructure for running a RALPH loop — an autonomous
implement/review cycle — against any GitHub repo. A scheduler fires ticks, each
tick runs a headless coding agent in a sandbox, and GitHub carries all state
between ticks. The whole thing installs into a target repo by copying one
folder and running its setup wizard.

## How it works

Everything an installation receives lives in one directory: `.whitecastle/`
— the payload. It holds the loop engine (`loop.sh`), the setup wizard and
doctor (`setup.sh`), two prompt templates, a config, and a coding-standards
file. Nothing outside it is ever installed.

A clock (launchd by default) fires a trigger on a schedule. Each trigger
dispatches two phases in parallel — **implement** and **review** — each as its
own tick: a fresh clone of your repo, a persistent named sandbox, one unit of
work, then exit. Ticks share no memory. Issues, labels, comments, branches,
and PRs are the loop's only state, tracked by three labels
(`AFK:implement`, `AFK:review`, `AFK:blocked` — prefix configurable):

```mermaid
stateDiagram-v2
    direction LR
    state "AFK:implement" as impl
    state "AFK:review" as rev
    state "no label, PR open" as wait
    state "AFK:blocked" as blocked
    [*] --> impl: operator labels an issue
    impl --> rev: agent pushes a branch,<br/>opens a PR, relabels
    rev --> wait: review passes —<br/>label removed
    rev --> impl: bounce-back with a<br/>comment (twice max)
    rev --> blocked: third bounce
    impl --> blocked: needs a human
    wait --> [*]: operator merges
```

The implement phase picks one labeled issue, works it on an `afk/<n>-slug`
branch, runs the repo's own documented tests best-effort, and opens a PR —
GitHub CI on the PR is the authoritative verdict, so being unable to run the
tests locally never blocks. The review phase first reads the PR's CI checks
(bouncing the issue back if they fail, waiting if they are still running), then
reviews one labeled PR against `.whitecastle/CODING_STANDARDS.md`, and pushes
small fixes itself, clears the PR for your merge, or bounces the issue back with
a comment explaining what must change.
An issue that bounces twice goes to `AFK:blocked` instead of ping-ponging.
Merging is always yours; the loop never merges.

The implement phase always opens its PR as a **draft** — the loop still owns
it. The review phase flips it to **ready for review** in the same step that
clears the review label; a bounce leaves it a draft. So a non-draft loop PR
in your PR list means review has cleared it for your merge, while a draft PR
means the loop (or a pending review) still owns it — no need to open each PR
to tell "just opened" from "cleared" apart.

A phase with an empty queue logs `IDLE` and wakes nothing — no clone, no
sandbox, no agent, no tokens.

The vocabulary used here (trigger, tick, phase, payload, bounce-back, …) is
defined normatively in [CONTEXT.md](CONTEXT.md). The two load-bearing design
decisions are recorded in [docs/adr/](docs/adr/).

## Requirements

- macOS for the default launchd clock (the wizard also prints a Claude Desktop
  routine alternative, or you can fire `loop.sh` manually)
- `sbx` — Docker Sandboxes, the CLI the agents run in (Docker Desktop is **not**
  required; sbx runs its own daemon — on macOS each sandbox is a microVM). The
  wizard gates on `sbx daemon status` **and** a registry-auth probe (`sbx
  diagnose`), not a host Docker daemon.
- **A logged-in desktop session** — run the wizard from the Mac's own graphical
  session, **not** over plain SSH or headless automation. `sbx create` and `sbx
  login` need the interactive keychain: pulling the sandbox templates
  authenticates through the macOS keychain credential helper, which cannot
  prompt for a password from a non-interactive session, so a headless run fails
  even when the daemon is healthy. The prereq gate now catches this up front.
- `gh`, authenticated on the host for your target repo
- `git`, `envsubst`, and `jq` (the claude phase's transcript is derived from
  its `--output-format json` sidecar via `jq`, run on the host — issue #67)
- The agent CLIs you configure per phase: `claude` and/or `codex`
- GitHub CI on the target repo that runs on pull requests — the authoritative
  verification the review phase gates on. The loop still runs without it, but the
  wizard warns at install time and the review phase then has no test signal.
- Optional: [`gum`](https://github.com/charmbracelet/gum) on PATH upgrades the
  wizard's interactive prompts to gum's styled text inputs and pickers. Purely
  a nicety — the wizard never requires it and falls back silently (to its
  zero-dependency ANSI styling, or plain text) when it is absent.

## Quick start

From your target repo's root:

```bash
git clone https://github.com/moic10x/whitecastle /tmp/whitecastle
cp -R /tmp/whitecastle/.whitecastle .
bash .whitecastle/setup.sh
git add .whitecastle && git commit -m "Install White Castle"
```

The wizard creates `.whitecastle/config` from the packaged example, prompts
for your values, and validates them before touching anything. It then checks
every prerequisite, creates the base clone and per-phase tick paths, creates
the two loop sandboxes, walks you through the interactive logins inside each
(agent login plus `gh auth login`), verifies both from outside, creates the
three labels on your repo, and installs the clock (default: every 30 minutes).

Committing the installed `.whitecastle/` is part of the design: your loop's
config and prompts stay auditable and visible to teammates.

Then queue work — label any issue and the next trigger picks it up:

```bash
gh issue edit <n> --add-label AFK:implement
```

## Operating the loop

Each tick writes one log to `~/.whitecastle/<slug>/logs/<timestamp>-<phase>.log`,
ending in exactly one greppable status line — the only signal you need to read:

| `LOOP_STATUS:` | Meaning |
|---|---|
| `DONE` | The tick completed a unit of work (PR opened, review finished) |
| `CLEAN` | Review found nothing to change |
| `IDLE` | Empty queue — nothing ran |
| `BLOCKED` | A human is needed; the log tail says why |
| `RETRY` | Likely-transient infra failure (e.g. an overloaded-API HTTP 529) — the agent exited non-zero with no verdict, so the next tick retries on its own, no operator action needed (inferred, not verified — see CONTEXT.md) |

Above it, a `LOOP_TOKENS:` line records the agent's reported token usage per
tick (or `UNKNOWN`), so cost and prompt bloat stay visible.

- **Health check**: `bash .whitecastle/setup.sh doctor` re-runs every wizard
  verification without mutating anything and reports each phase's last status.
- **Blocked issues**: an `AFK:blocked` issue is the loop handing you a problem;
  read its comments, resolve, and relabel `AFK:implement` to requeue.
- **Pause the clock**: `launchctl unload ~/Library/LaunchAgents/com.whitecastle.<slug>.plist`
  (the wizard prints this path at install time). Load it again to resume.
- **Crash debris**: a dirty workspace is never deleted — it's quarantined
  under `~/loops/quarantine/` for audit before the tick re-clones.

## Configuration

`.whitecastle/config` is plain shell, sourced by the engine. The packaged
[`config.example`](.whitecastle/config.example) documents every knob inline:

| Knob | Purpose |
|---|---|
| `REPO_SLUG` | Short name used in paths and log directories |
| `REPO_URL` | Clone URL of the target repo |
| `LABEL_PREFIX` | Label brand — drives `AFK:implement` / `AFK:review` / `AFK:blocked` |
| `BRANCH_PREFIX` | Branch brand — drives `afk/<n>-slug` branches |
| `IMPLEMENT_AGENT` / `REVIEW_AGENT` | Which agent CLI each phase runs: `claude` or `codex` |
| `IMPLEMENT_MODEL` / `REVIEW_MODEL` | Optional per-phase model pins (empty = agent default) |

There is deliberately no verification knob. GitHub CI on the pull request is
White Castle's authoritative verification: the implement phase runs the target
repo's own documented tests best-effort (discovered fresh from AGENTS.md,
CONTRIBUTING, build manifests in that tick's clone — the payload never hardcodes
a toolchain and setup never asks), and the review phase gates on the PR's CI
check results — bouncing on a failing verdict, waiting on a pending one. Nothing
snapshotted at install time can go stale as the repo grows tests. Because the
loop leans on CI, the wizard warns at install time when the target repo has no
workflows; to steer what runs, add or document the checks in the target repo
itself.

## Repo map

```
.whitecastle/            the payload — exactly what an installation receives
  loop.sh                engine: one trigger → two parallel ticks
  setup.sh               wizard (no args) and doctor (setup.sh doctor)
  lib.sh                 config loading and derivations shared by both
  style.sh               zero-dependency ANSI styling for the wizard's output
  gum.sh                 optional gum-enhanced prompts/pickers, layered on style.sh
  config.example         every knob, documented, with working example values
  prompts/               implement.md, review.md — rendered fresh each tick
  CODING_STANDARDS.md    seed standards the review phase enforces
CONTEXT.md               the domain glossary (normative vocabulary)
docs/adr/                why labels over marker commits; why tick-time prompts
docs/agents/             instructions for agents working on this repo
tests/                   hermetic black-box suite for the payload
```

## Developing White Castle itself

This repo is the source of truth; target repos receive a copy of
`.whitecastle/`. Everything outside the payload — docs, tests, agent
instructions — exists to develop the payload and is never installed.

Run the test suite:

```bash
bash tests/run.sh
```

Tests execute the real scripts as black-box subprocesses in a hermetic
environment — no real sandboxes, GitHub calls, or schedules are ever touched.
See [tests/README.md](tests/README.md) for how the harness works.
