# Tests

The one testing seam the design ratifies: payload scripts run as **black-box
subprocesses** in a hermetic world, and tests assert only externally observable
behaviour — issued commands, files left behind, the log tail — never script
internals.

## Running

```sh
tests/run.sh
```

Two gates, in order, both wired into that single entry point:

1. **shellcheck** — the static gate over every payload and harness shell script.
   Requires `shellcheck` on `PATH` (`brew install shellcheck`).
2. **black-box tests** — every `tests/test_*.sh` file.

Exits non-zero if either gate fails.

## The hermetic world

`tests/lib/harness.sh` `wc_setup_env` builds a throwaway world per test and
`wc_teardown_env` removes it:

- `$HOME` → temp dir (tick paths, quarantine, logs land here)
- `$TMPDIR` → temp dir (locks land here)
- `PATH` → `tests/stubs/` prepended, so `sbx`/`gh`/`launchctl`/`claude`/
  `codex` resolve to **journaling stubs** — **git is deliberately not stubbed**
- `$WC_CONFIG` → a test config; `$WC_JOURNAL` / `$WC_STUB_CTL` → the stub journal
  and per-case scripted responses

Because `HOME`/`TMPDIR`/`PATH` are redirected, no test run can create a sandbox,
touch real `gh`, or load a schedule.

## Journaling stubs

Each stub appends its full argv to `$WC_JOURNAL` (one line per call, args
`%q`-quoted) and emits scripted output. Choose responses per case:

```sh
printf 'PR #42\n' | wc_stub_stdout gh   # gh's next stdout
wc_stub_exit gh 3                        # gh's next exit code
assert_journal_contains "gh issue list --label AFK:implement"
```

The `_sub` variants script one **subcommand** only (keyed on the tool's first
arg) and win over the tool-wide response — so e.g. `sbx create` can fail while
`sbx daemon status` / `sbx ls` stay healthy:

```sh
printf 'no space\n' | wc_stub_stdout_sub sbx create   # stdout for `sbx create` only
wc_stub_exit_sub sbx create 1                          # `sbx create` fails; other verbs exit 0
```

## Installing the payload into a throwaway target

`wc_install_payload [target]` copies `.whitecastle/` into `<target>/.whitecastle`
(default `$HOME/target`), exactly as `cp -R whitecastle/.whitecastle <target>/`
would at install time, and prints the installed `setup.sh` path. Because
`setup.sh` resolves the target repo root and engine path from its own location,
this lets wizard/doctor tests run against a real installed layout inside the
hermetic `$HOME` — coding-standards placeholders and plists land in the temp
world, never the real repo.

## Real git fixtures

`wc_make_fixture_repo <name>` creates a real bare repo with a `file://` remote
seeded with one commit on `main`, and prints its URL — for exercising clone/fetch
logic against real git. Point the engine at it with `wc_set_config REPO_URL
"$url"`, which appends an override to the active `WC_CONFIG` (later assignment
wins when `loop.sh` sources it).

## Writing a test file

Define `tc_*` functions and call `wc_run_file` at the bottom (see
`test_harness.sh` / `test_lifecycle.sh`). Each `tc_*` runs in its own subshell
with a fresh hermetic world. Assertions live in `tests/lib/assert.sh`.

`tests/lib/harness.sh` provides the black-box helpers shared across test files:
`run_loop <args>` runs the engine as a child process; `logdir` is the
per-target-repo log directory in the throwaway `$HOME`; `phase_log <phase>` finds
that phase's newest tick log; and `tickpath <phase>` is the phase's stable tick
path (all keyed to the test config's `REPO_SLUG=testrepo`).
