# A mechanical self-update guard for codex, not just a warning (issue #61)

PR #60 (issue #53) added only a textual warning telling the operator not to
press Enter at an agent update/menu prompt during the wizard's step-6
interactive login. Nothing actually pinned or intercepted a self-update: QA run
#4 observed a bare Enter at codex's on-open prompt ("1. Update now / 2. Skip")
silently upgrade codex 0.142.4 -> 0.144.5 inside the loop sandbox. Issue #61
asked for a real guard.

## Considered options

- **Pin the agent version at sandbox provision time** (e.g. via `sbx create
  --template` pointing at a version-pinned image, or `sbx cp`-ing a specific
  binary in). Rejected: no version-tagged template is known to exist —
  `sbx template ls`/`--help` show no version-pinning affordance beyond an
  opaque `--template` image reference, and inventing a tag name would be
  guessing, not verifying (the repo's standing rule for `docs/cli-shapes.md`).
  It would also require creating a real sandbox to confirm, which issue #61
  explicitly ruled out for this investigation.
- **Have the wizard detect/confirm before an update proceeds.** Would need the
  wizard to parse codex's interactive TUI screen content over the `sbx run`
  attach, which is a pty the wizard does not read (it only ever pipes the
  attach through to the operator's own terminal) — not a shape this payload's
  black-box, stub-based test design can drive or verify at all.
- **A no-self-update flag/config, per agent CLI (chosen).**

## Why a no-self-update flag

`codex --help`'s `-c, --config <key=value>` overrides any `ConfigToml` field
for any invocation. Read-only `strings` inspection of the installed native
codex binary (`@openai/codex` 0.144.4 — see `docs/cli-shapes.md`) found
`check_for_update_on_startup` as one of `ConfigToml`'s own top-level fields,
sitting alongside the `update_prompt.rs` module that renders the exact prompt
QA observed. Disabling the startup check removes the prompt a stray Enter could
act on, mechanically, rather than relying on operator discipline.

- **Verifiable without creating a sandbox.** The whole investigation —
  `--help`, `codex features list`, and `strings` on the locally installed CLI —
  stayed within issue #61's "investigate non-destructively" instruction and
  this repo's existing "verified, not guessed" discipline for
  `docs/cli-shapes.md`.
- **Testable with the existing stub-based suite.** `wc_agent <agent>
  selfupdate_guard_argv` (lib.sh) is one more arm in the existing per-agent
  table, so it is exercised the same way every other `wc_agent` op is: through
  the journaled `sbx exec`/`sbx run` argv (`tests/test_invocation.sh`,
  `tests/test_setup.sh`).
- **Applies both where the regression happened and where it could recur.**
  Folded into `wc_agent codex argv` (every headless `codex exec` tick, defense
  in depth) and into a new `sbx run --name … -- <argv>` argv for the
  interactive TUI login step (`setup.sh` `login_and_verify`) — the actual site
  of the QA regression.
- **Scoped to codex only.** The regression is codex-specific; `claude`'s own
  `AutoUpdater`/`DISABLE_AUTOUPDATER` internals gate a background updater, not
  an interactive on-open prompt, so there is no equivalent problem to guard
  against there. `selfupdate_guard_argv` returns an empty array for claude,
  leaving its argv unchanged.

## Consequences

The textual warning from PR #60 stays in `login_and_verify` as a
belt-and-suspenders fallback: whether `check_for_update_on_startup=false`
suppresses the *visible* prompt (versus some other startup check) was not
confirmed by a live before/after run — doing so would need a live TUI session
against an outdated codex build, which is out of this investigation's
read-only, no-sandbox bounds. If a future live run shows the prompt still
appears with this flag set, `docs/cli-shapes.md`'s open re-verification note
points back here. Adding a third agent CLI to the loop means giving it its own
`selfupdate_guard_argv` arm (verified, not assumed empty) the same way it
already needs its own `argv`/`tokens`/`credfile`/`exit_gesture` arms.
