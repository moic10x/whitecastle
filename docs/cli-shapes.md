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

| CLI | Version | How obtained (read-only) |
| --- | --- | --- |
| `codex` | `codex-cli 0.132.0` | `codex --version` |
| `claude` | `2.1.209 (Claude Code)` | `claude --version` |
| `sbx` | `sbx version v0.35.0` | `sbx version` |

Verified on macOS (darwin) on 2026-07-14.

## `sbx` — sandbox lifecycle

### `sbx run` (re-attach) — engine dispatch

Verified usage (`sbx run --help`):

```
sbx run [flags] [AGENT] [PATH...] [-- AGENT_ARGS...]
```

- **Re-attach by name**: `sbx run --name <name>` — the agent positional is
  optional and is read from the sandbox's spec (baked in at create time). The
  engine never re-passes the agent; the sandbox already knows it.
- **Agent arguments** go **after the `--` separator** and are handed verbatim to
  the agent CLI inside the container.
- `--name` is a real flag on `sbx run` (`--name string`).

Engine call (`loop.sh`):

```
sbx run --name "$sandbox_name" -- "${agent_argv[@]}"
```

This matches the verified re-attach shape exactly: name flag, `--`, then the
per-agent argv built by `wc_agent`.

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
- `--output-format <format>` — `text` (default), `json`, or `stream-json`; only
  applies with `--print`.

Engine argv (`wc_agent claude argv`, everything after `sbx run … --`):

```
-p "<prompt>" --dangerously-skip-permissions [--model "<model>"]
```

The `--model` flag is appended only when a per-phase model pin is set. Options
around the positional prompt are unambiguous because `-p` is boolean.

### claude token reporting — **UNKNOWN by design**

In the default `text` output format **claude emits no usage line at all** —
token counts are only reported when `--output-format json` (or `stream-json`) is
used, as `usage.input_tokens` / `usage.total_tokens` JSON fields. The engine
runs claude in plain `-p` text mode, so **the claude (implement) phase never has
a parseable token figure and its `LOOP_TOKENS` is `UNKNOWN` by design** — this
is expected, not a failure, and never affects tick status or exit code.

`wc_agent claude tokens` still greps for the JSON `input_tokens`/`total_tokens`
fields so that a transcript captured in JSON mode (should the invocation ever
change) is parsed correctly; against a text-mode transcript it simply finds
nothing and the caller yields `UNKNOWN`.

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

Engine argv (`wc_agent codex argv`, everything after `sbx run … --`):

```
exec --dangerously-bypass-approvals-and-sandbox [-m "<model>"] "<prompt>"
```

**Model-flag placement**: `-m` is placed **before** the positional prompt, per
the verified `codex exec [OPTIONS] [PROMPT]` shape. The v1 build appended `-m`
*after* the prompt positional (an unverified shape); that is corrected here. The
`-m` flag is added only when a per-phase model pin is set.

### codex token reporting

`codex exec` surfaces token usage two ways: a human-readable end-of-run summary
in default text output, and structured JSONL token events under `--json`. The
engine runs codex in default text mode and best-effort greps the summary for a
`tokens used … <n>` figure (`wc_agent codex tokens`), taking the last match.

The exact literal wording of codex's text-mode usage summary is only observable
from a **live** `codex exec` run (auth + token spend), which read-only
verification cannot exercise; the grep is therefore a tolerant best-effort
heuristic, and an absent or unparseable figure safely yields `LOOP_TOKENS:
UNKNOWN`. Token extraction never fails a tick and is strictly per-agent-CLI —
there is no generic any-CLI fallback that could scrape arbitrary numbers from
transcript prose.
