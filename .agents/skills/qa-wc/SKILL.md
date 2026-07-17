---
name: qa-wc
description: End-to-end QA of White Castle against the disposable pong-game target repo — sync payload, seed issues, run the loop, file findings.
disable-model-invocation: true
---

# QA White Castle on pong-game

Exercise White Castle end-to-end against the sibling checkout `../pong-game`
(github.com/moic10x/pong-game; paths here are relative to the whitecastle repo
root), a throwaway target repo that exists purely for
this QA. You have free rein there: merge, relabel, force-push, delete branches,
rewrite history — whatever the test demands. The whitecastle repo is
evidence-only during a run: every defect becomes a GitHub issue with a triage
label; fixes happen in later sessions, never mid-run.

Speak the loop's language — payload, installation, trigger, tick, phase, clock,
LOOP_STATUS, bounce-back, quarantine — as defined in `CONTEXT.md`, in both
issues and the report.

## Steps

1. **Recall prior coverage.** Read only the most recent `pong-game-qa-run*` memory files for
   what past runs proved, which findings are still open, and the machine's
   recorded end state (clock, sandboxes, stale branches). Done when you can
   name the paths this run re-verifies (regressions) and the paths it covers
   for the first time.

2. **Sync the payload.** Replace the installation
   (`../pong-game/.whitecastle/`) with the payload at whitecastle main
   HEAD, preserving pong-game's own config. Done when the installed files
   match the payload byte-for-byte and the report records the payload commit.

3. **Seed the queue.** File three to five pong-game issues labeled
   `AFK:implement`, each engineered as bait for a distinct loop path — one
   happy path, the rest edge cases past runs haven't burned (dependency
   blocks, CI-red bounce, payload guard, already-satisfied issues, …). Done
   when each issue's text names the behavior it baits.

4. **Arm CI.** The loop's verdict is CI-authoritative, so pong-game's GitHub
   Actions workflow must run on every PR — create or repair it as needed.
   Done when a fresh push shows a completed check run.

5. **Run the loop.** Drive interactive surfaces (the setup wizard) with /pty-driver; fire triggers via
   the clock or `loop.sh`; use the Monitor tool to wait out scheduled
   behavior. Read every tick log down to its LOOP_STATUS line — a tick you
   didn't read is a tick that didn't happen. Done when every seeded issue has
   reached a terminal state: merged, `AFK:blocked`, or wedged by a bug (which
   is itself a finding).

6. **File findings.** Every divergence between observed and documented
   behavior becomes a whitecastle issue carrying a triage label and evidence:
   log excerpts, wizard screens, commit SHAs. Done when every failure the
   report mentions cites an issue number.

7. **Report and restore.** Write `QA-RUN-<n>-PONG-GAME.md` in the job tmp dir
   (repo `tmp/` is write-guarded in background sessions) and update the
   qa-run memory: coverage, findings, end state. Then restore the machine:
   clock unloaded with plist StartInterval back to 1800, sandboxes stopped,
   QA branches deleted from origin. Done when the memory's end-state section
   matches `launchctl list`, `sbx ls`, and `git ls-remote` output.
