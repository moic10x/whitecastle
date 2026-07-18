# CLI shapes — verified against the live, locally installed CLIs

This is the source of truth for the exact argument shapes and token-usage
reporting of every external CLI the engine drives. The engine's per-agent argv
builds (`.whitecastle/lib.sh` → `wc_agent`) and its `sbx` calls
(`.whitecastle/loop.sh`) must match what is written here; when a CLI changes,
re-verify and update this file, then align the engine.

**These shapes were verified, not guessed** — the deferred "confirm on first
live run" hedge from the v1 build is retired. Verification is **read-only**:
`--help`, version output, and dry inspection only. No sandbox is ever created,
no login performed, and no schedule touched to produce this document. A live
agent run (which requires auth and spends tokens) is out of bounds; where a fact
is only observable from a live run it is called out explicitly below.

## Verified versions

| CLI | Version | How obtained |
| --- | --- | --- |
| `codex` | `codex-cli 0.142.4` | argv + text-mode token-reporting shapes observed live during the pong-game E2E QA run (2026-07-15, issue #21); version read-only |
| `codex` | `codex-cli 0.144.x` (host), `0.144.5` (sandbox) | 0.144.x seen on the exit-gesture verification host (read-only, no live session); 0.144.5 reached *inside* the loop sandbox during QA run #4 (2026-07-17, issue #53) via an upgrade — a live mutation, not a read-only probe. Argv/token shapes NOT re-verified on 0.144.x — see the note below |
| `claude` | `2.1.209 (Claude Code)` | `claude --version` (read-only) |
| `claude` | `2.1.214 (Claude Code)` | `claude --help` re-checked for issue #67 (read-only): confirmed `--output-format json` exists and is described as "single result". The `.result`/`.usage` JSON field names were subsequently confirmed by a genuine LIVE `--output-format json` run (issue #67 follow-up, 2026-07-18) — see the claude token-reporting section below |
| `sbx` | `sbx version v0.35.0` | `sbx version` (read-only) |

The column header dropped its blanket "(read-only)" qualifier because one row
(codex 0.144.5) was not obtained read-only; each row now states its own
provenance.

Verified on macOS (darwin) on 2026-07-14. `codex` bumped to 0.142.4 on
2026-07-15 (issue #21): 0.142.x changed the text-mode token-usage summary — see
the codex token-reporting section below. The argv shapes above (`codex exec
[OPTIONS] [PROMPT]`) were unaffected.

**codex 0.144.x — observed, but the argv/token shapes were NOT re-verified on
it.** Two 0.144-series observations exist, recorded in the table above; neither
re-verified the `codex exec` argv or the text-mode token-reporting shapes:

- The exit-gesture verification host had codex **0.144.x** installed; its
  `/quit` slash command was confirmed read-only, no live session (see the
  `wc_agent <agent> exit_gesture` section below).
- During QA run #4 (2026-07-17, issue #53) a blind Enter at codex's on-open
  update/menu prompt upgraded codex **0.142.4 → 0.144.5** inside the loop
  sandbox. That run observed only that codex **kept working** on 0.144.5 —
  credentials survived and codex's token figure still parsed into
  `LOOP_TOKENS`. The `codex exec [OPTIONS] [PROMPT]` argv shape and the
  token-summary wording were **not** independently re-verified on 0.144.5.

Per the header rule ("when a CLI changes, re-verify and update this file"), the
codex argv and token-reporting shapes should be re-verified on a 0.144.x host
on the next read-only pass; until then they remain pinned to the 0.142.4 pass.

## `sbx` — sandbox lifecycle

### `sbx exec` (non-interactive dispatch) — engine dispatch

Engine call (`loop.sh`):

```
sbx exec "$sandbox_name" "$agent" "${agent_argv[@]}"
```

- **Non-interactive by design**: `sbx exec <sandbox> <cmd> [args...]` starts a
  stopped sandbox, runs the command with argv passed verbatim, and captures its
  stdout cleanly — the shape the engine and the clock need, since both invoke it
  headless with stdout piped to a transcript file.
- **The agent binary is named explicitly** as the first positional (`$agent`,
  `claude` or `codex`). Unlike `sbx run`, `exec` does **not** read the sandbox's
  baked agent from the spec, so the engine passes it.
- **No `--` separator and no `--name` flag**: the sandbox is a plain positional,
  and the command + its args follow directly.

#### Why not `sbx run` (issue #16 — the shape that failed headless)

The v1 build dispatched via `sbx run --name "$sandbox_name" -- "${agent_argv[@]}"`,
believing it the verified re-attach shape. `sbx run` is a **pty-oriented attach**:
run headless with stdout piped (exactly how the engine and launchd invoke it) it
emits terminal escape sequences and dies with:

```
ERROR: inspect exec: context deadline exceeded
```

The agent exits 1, the transcript is empty, and the tick ends
`BLOCKED — implement via codex (agent exit 1)`. Reproduced on sbx v0.35.0 with
both warm and cold sandboxes during the pong-game E2E QA run (2026-07-15).

The original `sbx run --help` verification was **read-only** — `sbx run --name
<sbx> -- --version` (fast, no agent session) succeeds, which is how the shape
appeared confirmed. The failure only surfaces on a **real agent invocation with
piped output**, which this document explicitly scoped out ("a live agent run … is
out of bounds"). `sbx exec` is the correct non-interactive primitive and is what
the engine now uses.

#### Re-verification note (issue #16)

The `sbx` dispatch shape must **no longer be verified read-only alone**. Because
the `run`-vs-`exec` failure is invisible to `--help`/`--version` probes and only
appears on a live headless agent session, the next verification pass must include
**at least one live headless dispatch per agent** (`sbx exec <sbx> claude …` and
`sbx exec <sbx> codex …` with piped stdout, transcript captured) to confirm the
shape end-to-end. The proven-good dispatch was exercised live on
moic10x/pong-game@dc363b1: codex ran 3 implement ticks and claude 3 review ticks
to completion, full multi-minute transcripts captured.

### `sbx exec` — wizard/doctor sandbox probes (issue #17)

The setup wizard's `login_and_verify` and the doctor probe each sandbox from
outside to confirm the agent credential file and `gh` auth are present. These
probes MUST use `sbx exec`, **not** `sbx run`:

```
sbx exec "$sbx_name" sh -c "test -f $cred"
sbx exec "$sbx_name" gh auth status
```

- `sbx exec <sandbox> <cmd> [args...]` names the command to run explicitly and
  runs it non-interactively inside the sandbox, propagating its exit code.
- **Why not `sbx run --name X -- <cmd>`**: on `sbx` v0.35.0 everything after the
  `--` in `sbx run` is argv for the sandbox's **baked agent CLI**, not a command
  to execute. So `sbx run --name X -- gh auth status` runs `codex gh auth status`
  (the agent chokes on the unknown args and exits non-zero), never `gh`. The
  probes therefore FAILED unconditionally — even on a healthy install — reporting
  a logged-in sandbox as not authenticated. Found in the pong-game E2E QA run
  (2026-07-15); the `sbx exec` form was confirmed against the same sandbox
  seconds apart (creds ok, gh ok). Unlike `sbx run`, `sbx exec` takes the
  sandbox as a **positional** and needs the command named explicitly (it does
  not fall back to the baked agent).

### `sbx stop` — engine pre-clone cleanup

Verified usage (`sbx stop --help`):

```
sbx stop SANDBOX [SANDBOX...]
```

- The sandbox is a **positional** argument. **There is no `--name` flag on
  `sbx stop`** (its only flags are `-h/--help` and the global `-D/--debug`).
- The v1 build called `sbx stop --name "$sandbox_name"`, which would fail against
  the real CLI (unknown flag). Corrected to the positional form:

```
sbx stop "$sandbox_name"
```

### `sbx create` — wizard (setup.sh), for reference

Verified usage (`sbx create --help`): `sbx create [flags] AGENT PATH [PATH...]`,
with `--name` a real flag. The wizard's `sbx create --name "$sbx_name" "$agent"
"$tick"` (flags before the `AGENT PATH` positionals) matches.

The wizard's `create_sandbox` calls `sbx ls` (below) FIRST: an existing sandbox
of this name is a clean reuse, so the create is skipped. Only when the name is
absent is `sbx create` run — and any non-zero from it is then a **real** failure
(e.g. a registry-auth error pulling the template), surfaced with sbx's own stderr
and fatal to the wizard, never masked as "sandbox may already exist" (issue #22).

### `sbx ls` — wizard existence probe (setup.sh)

Lists existing sandboxes; the wizard uses it only to decide whether a named loop
sandbox already exists before creating one. `create_sandbox` reads its output and
matches the sandbox name as a whole whitespace-delimited field (splitting each
line with `read -ra`, not a `grep` pipe, so `pipefail` is never tripped by
`sbx ls` closing the pipe early). Field-splitting keeps the probe agnostic to the
exact column layout of `sbx ls` output while refusing a prefix collision — a
name like `${sbx_name}-old` shares a prefix but is never the same field, so it
does not read as reuse. A non-zero `sbx ls` (or absent name) simply falls through
to the create attempt.

### `sbx daemon status` — wizard/doctor readiness gate (issue #14)

The setup wizard's `check_prereqs` and the doctor gate on **sbx's own daemon**,
never a host Docker daemon: sbx (Docker Sandboxes) runs a self-contained daemon
and **does not require Docker Desktop** (official docs:
<https://docs.docker.com/ai/sandboxes/get-started/> — "Docker Desktop is not
required to use `sbx`"). On macOS each sandbox is a microVM on Apple's
Virtualization.framework; `docker info` would probe the wrong daemon and could
refuse a healthy install. `docker` is no longer consulted anywhere in the payload.

Verified usage (`sbx daemon status --help`, sbx v0.35.0, read-only):

```
sbx daemon status [flags]
    --json   Output as JSON
```

`sbx daemon` subcommands (`sbx daemon --help`): `start`, `status`, `stop`,
`log-level`.

**Healthy shape — verified live, read-only** (`sbx daemon status` with the daemon
running; a status probe creates no sandbox, performs no login, touches no
schedule, so it is within the read-only verification bounds):

```
Status: running
Socket: /Users/<user>/Library/Application Support/com.docker.sandboxes/sandboxes/sandboxd/sandboxd.sock
Logs: /Users/<user>/Library/Application Support/com.docker.sandboxes/sandboxes/sandboxd/daemon.log
```

- **Exit code 0** when the daemon is running (verified).
- `--json` emits the same three fields as a JSON object
  (`{"status":"running","socket":…,"logs":…}`) — also verified live.

The engine/wizard only ever consume the **exit code** (`sbx daemon status
>/dev/null 2>&1`), never the text, so the exact wording above is informational.

**Failing shape — NOT verified here.** The exit code and message when the daemon
is **down** could not be captured read-only: stopping the daemon (`sbx daemon
stop`) is a real mutation that would break the operator's running loop, so it was
not exercised. The gate assumes a **non-zero** exit when the daemon is not ready
(the standard convention, and what `status` implies); if a live-down run ever
shows `status` exits 0 while reporting a not-running state, the probe must switch
to parsing `Status:` or to `sbx diagnose`. Flagged here per the verified-never-
guessed rule.

### `sbx diagnose` — wizard/doctor registry-auth probe (issue #23)

A green `sbx daemon status` is necessary but **not** sufficient for the wizard:
`sbx create` must PULL `docker/sandbox-templates:*` from the image registry, and
on macOS that pull authenticates through the keychain credential helper
(`credsStore: desktop`). A non-interactive or SSH session cannot reach the
keychain ("cannot prompt the user for password"), so `sbx create` is doomed
while `sbx daemon status` still reports the daemon running (this is the masked
failure behind issue #22, found in the pong-game E2E QA run). `sbx diagnose`
surfaces the wall as an **Authentication warning**, so `check_prereqs` and the
doctor run it (`sbx_registry_auth_ok` in `setup.sh`) as a second sbx gate and
stop a doomed install up front, honoring the wizard's "nothing is changed until
these pass" contract.

`sbx diagnose` subcommand exists on sbx v0.35.0 (`sbx --help` lists `diagnose`);
its job is exactly a health/readiness report across daemon, registry auth, and
templates.

**Failing shape — NOT verified read-only.** The exact wording and exit code of
the authentication warning are only observable from a **live broken-auth run**
(a machine where the keychain helper is unreachable), which read-only
verification cannot reproduce. Two facts drive the probe design:

- diagnose treats the auth problem as a **warning**, so it may exit **0** even
  when the pull will fail — the probe therefore **scans diagnose output**, not
  its exit code.
- the probe flags a problem when a line pairs an authentication token with a
  problem word (`warn`/`fail`/`error`/`unavailable`/`denied`/`cannot`/…),
  case-insensitive; a healthy `Authentication: ok` line has no problem word and
  does not trip it. This is a **tolerant heuristic** pending live verification of
  the failing wording — flagged here per the verified-never-guessed rule. If a
  live run shows diagnose exits non-zero on auth failure, the probe can be
  tightened to also consult the exit code.

### `sbx cp` + credential seeding — the uid/chown pitfall (issue #23)

The wizard seeds each sandbox's credentials in two separate steps (issue #53).
The **agent CLI login** (`claude`/`codex`) still runs through the
**interactive TUI attach** (`sbx run … --` → the operator logs into the agent
*inside its own TUI*, not a shell, and leaves via its exit gesture — see
below). **`gh auth login` no longer runs inside that TUI.** It is dispatched
as its own non-interactive step, `sbx exec "$sbx_name" gh auth login`, right
after the TUI session closes. Both paths write credentials already owned by
the container's `agent` user (`sbx exec`, like the TUI attach, runs as `agent`
by default), so neither reintroduces the uid trap described below.

That interactive agent-CLI login is still the most friction-heavy onboarding
step, so a scripted alternative — copying host credentials in with `sbx cp` —
is tempting. **It has a uid trap: files placed with `sbx cp` land owned by the
host uid** (e.g. `501:dialout`), **not** the container's `agent` user, so the
agent process cannot read them. `gh` inside the box then fails with
`permission denied` on `hosts.yml`, and the agent CLI likewise cannot read its
credential file — a failure that looks like "not logged in" even though the
bytes are present.

Any documented or scripted `sbx cp`-based seeding **must** fix ownership
afterward, per copied path:

```
sbx cp <host-path> <sbx>:<container-path>
sbx exec -u root <sbx> chown -R agent <container-path>
```

Until such a scripted path is verified end-to-end (chown included), the
wizard's interactive TUI login remains the only supported seeding method for
the **agent CLI's own** credentials; it avoids the pitfall because the
credentials are written by `agent` in the first place. `gh`'s credentials no
longer need that path at all: `sbx exec "$sbx_name" gh auth login` (below)
seeds them non-interactively, also as `agent`, with no `sbx cp` or chown step.
The engine drives sandboxes only with `sbx exec <sandbox> <agent> <argv>`
(non-interactive dispatch, above) and `sbx stop`; `sbx run --name … --`
remains only as the operator's interactive attach shape for the agent-CLI
login. The engine never uses `sbx cp`.

### `sbx exec "$sbx_name" gh auth login` — wizard `gh` seeding (issue #53)

Verified with `gh` 2.92.0, read-only against the CLI's own documented
behavior plus a live non-interactive invocation (no sandbox involved): a bare
`gh auth login` run with **non-interactive stdin** (exactly what `sbx exec`
gives it — no pty allocated) **skips the arrow-key survey selectors**
(host/protocol/auth-method prompts), **defaults to github.com**, and goes
straight to the **web device flow** — it prints the one-time code and URL,
then polls for completion **without reading stdin again**. The invocation was
**aborted once that device-code prompt appeared** — the printed code was never
entered in a browser and **no login was completed**, so only the *prompt
shape* was observed (not a credential write), keeping this within the
document's read-only, "no login performed" bound. That makes it safe
to run through a non-pty `sbx exec`, unlike a prompt that blocks on a TTY
read:

```
sbx exec "$sbx_name" gh auth login
```

- `sbx exec` defaults to the container's `agent` user (same as the
  interactive TUI attach above), so `gh` writes `hosts.yml` owned by `agent` —
  this does **not** reintroduce the uid/chown pitfall from issue #23.
- The wizard's `login_and_verify` runs this only when `is_interactive` (there
  is a human present to read the printed device code and complete the web
  flow) and the sandbox is not already gh-authenticated (a `sbx exec
  "$sbx_name" gh auth status` pre-check, `sbx_gh_authenticated`, skips a
  redundant device flow on provisioned re-runs — issue #63), and treats a
  non-zero exit as **non-fatal** (`|| warn`): the outside `sbx exec
  "$sbx_name" gh auth status` probe (above) is the real pass/fail gate, run
  afterward.

### `wc_agent <agent> exit_gesture` — leaving the agent TUI (issue #53)

`sbx run --name … --` (above) attaches straight into the agent's own TUI —
there is no shell, so a bare `exit` does nothing useful. Each agent has its
own slash command to leave the session, exposed via a new `wc_agent <agent>
exit_gesture` op:

| agent | exit gesture | how verified |
| --- | --- | --- |
| `claude` | `/exit` | the `claude` binary itself contains the `/exit` slash-command (read-only, no live session) |
| `codex` | `/quit` | codex 0.144.x exposes a `fixed.quit` action / `/quit` slash command (read-only, no live session) |

Neither gesture is the shell builtin `exit`, and neither is a bare Enter —
codex in particular can land on an update/menu prompt on open ("1. Update now
/ 2. Skip … Press enter to continue"), where a reflexive Enter can trigger
`Update now` instead of leaving the session, so the wizard's step-6 checklist
warns against it explicitly. The `/quit` gesture above was confirmed against
codex 0.144.x installed on the verification host (read-only, no live session);
that 0.144.x observation — and the separate 0.144.5 upgrade seen inside the
loop sandbox during QA run #4 (issue #53) — are both now recorded in the
`## Verified versions` table at the top of this document. The `codex exec`
argv/token shapes there remain pinned to the 0.142.4 pass and were **not**
re-verified on 0.144.x; see the "codex 0.144.x" note under that table.

## `claude` — implement phase (headless)

Verified usage (`claude --help`):

```
claude [options] [command] [prompt]
```

- `-p, --print` is a **boolean** flag ("Print response and exit"). The prompt is
  a separate **positional** argument, so `claude -p "<prompt>"` passes the prompt
  as the positional (the boolean `-p` takes no value).
- `--dangerously-skip-permissions` — boolean, "Bypass all permission checks".
- `--model <model>` — pins the session model (alias like `opus` or a full name).
- `--output-format <format>` — `text` (default), `json` ("single result"), or
  `stream-json`; only applies with `--print`. Confirmed read-only against a
  local `claude --help` (2.1.214): `json` is described exactly as "single
  result", consistent with stdout becoming one JSON document rather than a
  stream. The `.result`/`.usage` field names were subsequently confirmed by a
  genuine LIVE `--output-format json` run against claude CLI 2.1.214 on this
  host (issue #67 follow-up, 2026-07-18) — see the claude token-reporting
  section below for the full verified shape and probe values. As with any
  live-verified shape, re-verify after an observed claude upgrade; version
  drift between ticks is an accepted risk under unguarded self-update
  (ADR 0003), not a bug to suppress.

Engine argv (`wc_agent claude argv`, everything after `sbx exec <sbx> claude`):

```
-p "<prompt>" --dangerously-skip-permissions --output-format json [--model "<model>"]
```

The `--model` flag is appended only when a per-phase model pin is set. Options
around the positional prompt are unambiguous because `-p` is boolean.

### claude token reporting — JSON sidecar with a derived transcript (issue #67)

**Fixed (issue #67, follow-up to #64):** issue #64 found `wc_agent claude
tokens` grepping the transcript for JSON `input_tokens`/`total_tokens` fields
that could never appear, because the real `argv` never passed
`--output-format json` — dead code, papering over a structural gap where every
claude tick logged `LOOP_TOKENS: UNKNOWN` (pong-game QA run 5). #64's fix made
the `tokens` op an honest no-op rather than pretend to parse a shape the
invocation could never produce. This issue is the real fix: the engine now
passes `--output-format json` (above) and gets a real, parseable usage figure.

The gap #64 stopped short of closing: in the default `text` format claude
emits no usage line at all, and `--output-format json` carries usage ONLY by
making the *entire* stdout one JSON document — there is no flag that emits
usage alongside a plain-text transcript. But that same transcript is also what
`extract_status` (`loop.sh`) parses for its plain `LOOP_STATUS:` line (including
the `#62` prompt-echo anchor logic) and what the operator reads by hand — a
JSON-mode transcript would break both if used as-is.

**The resolution — JSON sidecar, derived transcript:** `run_phase` (`loop.sh`)
captures claude's raw JSON stdout to a sidecar file (`<stamp>-<phase>.claude.json`,
next to the log and the transcript) instead of the transcript path, then
derives the human-readable transcript from the sidecar's own `.result` field
via `jq -r` — so `extract_status` and the operator keep reading exactly the
plain text they always have, and `wc_agent claude tokens` reads usage from the
sidecar directly instead of the transcript:

```
sbx exec "$sandbox_name" "$agent" "${agent_argv[@]}" >"$sidecar" 2>>"$log"
jq -r '.result // empty' "$sidecar" >"$transcript"
```

**Verified shape (issue #67 follow-up, code review finding):** live-verified
against claude CLI **2.1.214** on this host, 2026-07-18 — `claude -p 'Reply
with exactly: ok' --output-format json`, a genuine live run (spends real
tokens, so intentionally outside this document's usual read-only bound; see
the header) run once to pin down the actual `.usage` shape rather than
continue carrying it forward unverified. Confirmed facts:

- **There is no `usage.total_tokens` field.** The original filter's preferred
  branch could never fire against a real sidecar; it has been dropped.
- **Top-level `.usage` is CUMULATIVE across the whole session.** It carries
  (at least) `input_tokens`, `cache_creation_input_tokens`,
  `cache_read_input_tokens`, `output_tokens` — plus `server_tool_use`,
  `service_tier`, a `cache_creation` breakdown, `inference_geo`, and `speed`,
  none of which the filter reads. Probe values: `{input_tokens: 2,
  cache_creation_input_tokens: 7453, cache_read_input_tokens: 14948,
  output_tokens: 4}`.
- **`.usage.iterations` is an array of per-API-message usage entries**, each
  carrying those same four fields. The probe's single entry matched the
  top-level totals exactly (one API call in the session, so cumulative ==
  final). **The LAST element of `iterations` describes the final API call** —
  its four-field sum is the final context-window occupancy: the figure the
  `loop.sh` step-5 comment promises ("final context-window token count") and
  the one comparable to codex's `tokens used` figure. Probe final occupancy:
  `2 + 14948 + 7453 + 4 = 22407`. The old input+output-only fallback would
  have reported `6` — meaningless once caching is in play.
- `.result` held the reply text (`"ok"`) as expected. There is also a
  top-level `modelUsage` object (per-model spend aggregates) — deliberately
  not used here; it answers "how much did each model cost", a different
  question than "how full is the context window right now".

`wc_agent claude tokens` now prefers the **last element of
`.usage.iterations`**, summing its `input_tokens` + `cache_read_input_tokens`
+ `cache_creation_input_tokens` + `output_tokens`; it falls back to the same
four-field sum over the **cumulative top-level `.usage`** when `iterations` is
absent or empty (each field defaults to `0`, so a partially-missing `usage`
object still degrades to a number rather than failing outright). A sidecar
with neither — missing/invalid JSON, or an absent `usage` block entirely —
prints nothing, so the caller (`extract_tokens` in `loop.sh`) yields
`UNKNOWN` — the same best-effort, never-fails-the-tick contract every other
agent's token extraction has.

**LOOP_TOKENS now means:** for claude, the final API call's context-window
occupancy (input + both cache categories + output, from the last
`usage.iterations` entry) — NOT a running total of tokens spent across the
whole tick. That is a deliberate choice: it is the figure comparable across
ticks and against a human's own sense of "how full is the window", matching
what the `loop.sh` step-5 comment has always promised.

**Version-drift caveat (accepted risk, ADR 0003):** this shape is pinned to
claude CLI **2.1.214**, live-verified as above. Per this document's header
rule, re-verify the `usage`/`iterations` field names after any observed
claude upgrade. The loop sandbox's agent CLIs self-update unguarded by
operator decision — the operator wants agents on their latest versions, so an
upgrade (even an unsolicited one) is accepted, not guarded against (see
`docs/adr/0003-codex-self-update-unguarded.md`) — so drift between ticks is an
accepted risk here too, not a bug to suppress.

**New host dependency:** `jq`, run on the **host** against the captured
sidecar file (never inside the sandbox) — added to the wizard's `check_prereqs`
and the README's Requirements list. `run_phase` also gates on `jq` being on
PATH before ever dispatching a claude tick (checked up front, like the
existing `envsubst` gate for prompt rendering), rather than discovering the
gap only after spending a live sandbox run.

**Known trade-off, accepted:** `--output-format json` buffers claude's entire
reply until the run ends before any of it reaches stdout, so — unlike codex's
plain-text transcript, which can be tailed live mid-tick — the derived claude
transcript only appears once the tick finishes. Weighed against a structurally
honest `LOOP_TOKENS` figure, this issue's resolution accepts that trade.

The alternative that avoids the new `jq` dependency — a disciplined `grep` of
the JSON sidecar's `usage` fields, the way `wc_agent codex tokens` greps its
own text summary — was considered and rejected: it would carry exactly the
fragility of the pre-#64 dead grep (a regex over JSON has no notion of nesting
or escaping, so it can misfire on a `usage`-shaped substring anywhere in the
document, including inside `.result` if the agent's own reply happens to
mention token counts). `jq` parses the structure instead of pattern-matching
it, at the cost of one new host dependency (`gh --jq` already ships its own
filter engine and needs no external `jq` binary, so this is a genuinely new
requirement, not a restatement of an existing one).

## `codex` — review phase (headless)

Verified usage (`codex exec --help`):

```
codex exec [OPTIONS] [PROMPT]
```

- The prompt is a **positional** that comes **after** the options. The canonical
  documented shape is options first, then the positional prompt. (If no prompt
  positional is given, or `-` is used, instructions are read from stdin.)
- `-m, --model <MODEL>` — "Model the agent should use". An **option**, so it
  belongs **before** the positional prompt.
- `--dangerously-bypass-approvals-and-sandbox` — "Skip all confirmation prompts
  and execute commands without sandboxing … Intended solely for running in
  environments that are externally sandboxed" (which is exactly the loop sandbox).
- `--json` — "Print events to stdout as JSONL" (machine-readable token events).

Engine argv (`wc_agent codex argv`, everything after `sbx exec <sbx> codex`):

```
exec --dangerously-bypass-approvals-and-sandbox [-m "<model>"] "<prompt>"
```

**Model-flag placement**: `-m` is placed **before** the positional prompt, per
the verified `codex exec [OPTIONS] [PROMPT]` shape. The v1 build appended `-m`
*after* the prompt positional (an unverified shape); that is corrected here. The
`-m` flag is added only when a per-phase model pin is set.

### codex startup update check — known off-switch, deliberately not used (issue #61)

Verified during the issue #61 investigation (read-only `strings` inspection of
the installed codex 0.144.4 binary; no live session): codex has a top-level
config field `check_for_update_on_startup` (it sits in the binary's `ConfigToml`
string cluster adjacent to the `tui/src/update_prompt.rs` module that renders
the on-open update/menu prompt), and `-c key=value` is a valid global option for
both the bare TUI and `codex exec`. So `-c check_for_update_on_startup=false` is
a plausible suppressor for the QA-run-#4 unsolicited-upgrade prompt — though its
effect on the *visible* prompt was never live-verified.

The engine **deliberately does not pass it**: the operator wants agents on their
latest versions, so self-update stays enabled by decision (see
`docs/adr/0003-codex-self-update-unguarded.md`). Consequence of that choice:
after any observed codex upgrade, the argv and token-reporting shapes in this
file must be re-verified per the header rule.

### codex token reporting

`codex exec` surfaces token usage two ways: a human-readable end-of-run summary
in default text output, and structured JSONL token events under `--json`. The
engine runs codex in default text mode and best-effort greps the summary for a
`tokens used` figure (`wc_agent codex tokens`), taking the last match.

**Summary shape changed in 0.142.x (issue #21).** The two observed text-mode
shapes are:

```
tokens used: 12345          # codex-cli 0.132.0 — figure on the same line
```

```
tokens used                 # codex-cli 0.142.x — figure on the NEXT line,
31,698                      #   comma-grouped (thousands separators)
```

The 0.132.0-era grep (`tokens used[^0-9]*[0-9]+`, same-line only) never matched
the 0.142.x shape, so every codex tick silently logged `LOOP_TOKENS: UNKNOWN`
(observed across four real ticks: 31,698 / 39,250 / 10,798 / 72,983). The parser
now matches the label line **plus the line after it** and takes the last numeric
run, tolerating thousands separators and stripping them:

```
grep -A1 -Ei 'tokens used' "$1" | grep -Eo '[0-9][0-9,]*' | tail -n 1 | tr -d ,
```

This is tolerant of **both** the old same-line and the new next-line
comma-grouped shapes; both are covered by regression tests in
`tests/test_invocation.sh`.

The exact literal wording of codex's text-mode usage summary is only observable
from a **live** `codex exec` run (auth + token spend), which read-only
verification cannot exercise; the grep is therefore a tolerant best-effort
heuristic, and an absent or unparseable figure safely yields `LOOP_TOKENS:
UNKNOWN`. Token extraction never fails a tick and is strictly per-agent-CLI —
there is no generic any-CLI fallback that could scrape arbitrary numbers from
transcript prose.
