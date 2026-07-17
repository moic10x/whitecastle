---
name: pty-driver
description: Drive an interactive CLI through a real PTY (tmux) — read the screen, answer prompts, press keys — as a human operator would. Use when a command prompts for input or gates on a TTY (the setup wizard's is_interactive), or when a login/device-code step must be handed to the operator.
---

# PTY driver

`wc-tty.sh` (this directory) runs a command in a detached tmux session on a
private socket (`tmux -L wcqa`), so the command sees a real pty on stdin:
`[ -t 0 ]` is true, prompts appear, pauses wait. The pane survives the
command's exit and prints `[wc-tty] exited <code>`. This holds even if the
command is interrupted with `key <sess> C-c`: the command runs in its own
process group, so Ctrl-C only signals it, never the wrapper — the marker
still prints and the pane/session/server all survive, so the final screen
stays inspectable.

## Primitives

```sh
D=.agents/skills/pty-driver/wc-tty.sh
$D start <sess> [-e VAR=VAL]... -- <cmd> [args...]  # launch under a pty
$D await <sess> <extended-regex> [timeout=30]       # poll the screen until it
                                                    #   matches; rc 1 on timeout
$D send  <sess> <text>                              # type <text> literally + Enter
$D key   <sess> <key>                               # raw key: Enter, C-c, Up, Space…
$D screen <sess> [lines=60]                         # what a human sees right now
$D alive <sess>                                     # rc 0 while the command runs
$D stop  <sess>                                     # kill the session
```

`await`, `send`, `key`, and `screen` all print the current screen, so every
call both acts and observes.

## The operator loop

The screen is the only truth: act only on what `await`/`screen` just showed.

1. `start` the command, then `await` its first prompt.
2. Read the screen; answer as a human operator would — `send` for text,
   `key` for pauses and menus (Enter, arrows, Space).
3. `await` the next prompt (or the marker your input should produce) before
   the next input; a step is done when the screen shows its effect.
4. Repeat until the screen shows `[wc-tty] exited <code>` — only then is the
   run complete; report that exit code.

Hidden input (passwords) never echoes: after sending it, `await` the next
prompt, not your own text. Full-screen TUIs render only the current screen:
`screen` shows it; scrollback stays empty.

## Operator handoff

Logins are irreducible operator steps (device flows, subscriptions — never
performed by the agent). When the screen shows a login or device-code step:
extract the URL and code, hand the operator both plus

    tmux -L wcqa attach -t <sess>      # detach again: C-b d

so they act inside the live session, then `await` the post-login screen with
a generous timeout and continue the loop.

## Hermetic dry-run

To exercise the White Castle wizard with zero real-world effects — stubs
journal every sbx/gh/launchctl call — follow [HERMETIC.md](HERMETIC.md).
