# Hermetic wizard dry-run

Exercise the setup wizard's human path with zero real-world effects, using the
seam `tests/lib/harness.sh` ratifies: temp `HOME`/`TMPDIR`, journaling stubs
for `sbx`/`gh`/`launchctl` on `PATH`, the payload installed into a throwaway
target repo, and real git against a `file://` fixture. The world's `env.sh`
unsets `WC_CONFIG` and `WC_ASSUME_YES`, so the wizard prompts exactly as it
would for a human.

```sh
# 1. Build the world; note the printed WC_ROOT / SETUP_SH / FIXTURE_URL / JOURNAL.
bash .agents/skills/pty-driver/hermetic-world.sh

# 2. Launch the wizard in it (real pty, hermetic env).
D=.agents/skills/pty-driver/wc-tty.sh
$D start wiz -- bash -c "source $WC_ROOT/env.sh && exec bash \$HOME/target/.whitecastle/setup.sh"

# 3. Drive it with the operator loop (SKILL.md). Answer the repo URL prompt
#    with FIXTURE_URL; discover the rest from the screen, prompt by prompt.

# 4. Teardown.
$D stop wiz
tmux -L wcqa kill-server
rm -rf "$WC_ROOT"
```

The dry-run is complete when the screen shows `[wc-tty] exited 0` **and**
`cat $JOURNAL` lists the operator command sequence the run should have issued
(sbx create/run/exec per phase, gh label create ×3, launchctl load) — the
journal is the run's externally observable record, so verify findings there.
