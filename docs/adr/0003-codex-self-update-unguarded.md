# Agent self-update stays unguarded — the operator wants latest agents

Issue #61 (follow-up to #53) asked the wizard to pin or gate agent self-update
inside the loop sandbox, after QA run #4 observed a bare Enter at codex's
on-open update/menu prompt upgrade codex 0.142.4 → 0.144.5 unsolicited. A guard
was built, reviewed, and then **rejected by operator decision**: the operator
always wants the latest claude/codex on every tick, so an update — even an
accidental one — is the desired outcome, not a regression. Issue #61 is closed
`wontfix`; this ADR exists so a future agent does not re-implement the guard.

## Considered options

- **Suppress codex's startup update check (built, then rejected).** `codex -c
  check_for_update_on_startup=false`, a verified top-level config field (see the
  "startup update check" note in `docs/cli-shapes.md`), applied to both the
  headless `codex exec` argv and the wizard's interactive `sbx run` attach.
  Implemented on branch `afk/61-pin-agent-self-update`, approved by review,
  merged and then reverted (revert of merge `9db1bb4`) when the operator chose
  freshness over pinning. The full implementation survives in git history if
  the preference ever flips.
- **Pin the agent version at sandbox provision time.** Rejected earlier for
  feasibility: no version-tagged sbx template is known to exist, and verifying
  one would need a real sandbox (an operator step).
- **Wizard detect/confirm before an update proceeds.** Rejected earlier: the
  wizard pipes the `sbx run` TUI straight to the operator's terminal and never
  reads its pty content.
- **No guard (chosen).** Agents keep their native update behavior: codex may
  prompt (and a bare Enter may upgrade) at the wizard's TUI attach; claude's
  background updater runs unhindered.

## Accepted risk

`docs/cli-shapes.md` pins verified argv and token-reporting shapes to specific
CLI versions, and those shapes have already drifted across codex releases
(0.132.x → 0.142.x changed the token summary). With updates unguarded, an
upgrade can land at any time and silently invalidate a pinned shape. Per that
file's header rule, re-verify the argv/token shapes after any observed agent
upgrade. PR #60's wizard warning text about the update prompt remains only as
operator information, not as a guard.
