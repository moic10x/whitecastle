#!/usr/bin/env bash
#
# wc-tty — drive an interactive CLI the way a human at a terminal would, from
# an agent that has no TTY of its own. See SKILL.md (this directory) for the
# operator loop; run with no arguments for usage.
#
# Mechanism: the target command runs inside a detached tmux session on a
# PRIVATE tmux socket (-L, default "wcqa" — override with WC_TTY_SOCKET), so
# it gets a real pty on stdin/stdout ([ -t 0 ] is true and interactive prompts
# appear) and never collides with the user's own tmux server.
#
# Implementation notes (baked in so callers need not care):
#   * tmux targets use '=name:' — exact session match; bare '=name' is
#     rejected by tmux 3.6a.
#   * send-keys uses '-l --' for literal text, with Enter as a separate key,
#     so tmux never interprets answer text as key names.
#   * start wraps the command so the pane survives its exit and prints
#     '[wc-tty] exited <code>' — the completion marker await/alive key on.
#   * bash 3.2 (macOS system bash): empty arrays under set -u need the
#     ${arr[@]:+...} guard.
set -euo pipefail

SOCKET="${WC_TTY_SOCKET:-wcqa}"
t() { tmux -L "$SOCKET" "$@"; }

die() { printf 'wc-tty: %s\n' "$*" >&2; exit 2; }

usage() {
  cat <<'EOF'
wc-tty — drive an interactive CLI under a real pty (tmux)

Usage:
  wc-tty.sh start <sess> [-e VAR=VAL]... -- <cmd> [args...]
  wc-tty.sh await <sess> <extended-regex> [timeout_s (default 30)]
  wc-tty.sh send  <sess> <text>       # literal text, then Enter
  wc-tty.sh key   <sess> <key>        # e.g. Enter, C-c, C-d, Up, Space
  wc-tty.sh screen <sess> [lines (default 60)]
  wc-tty.sh alive <sess>              # 0 while the command still runs
  wc-tty.sh stop  <sess>              # kill the session

await/send/key/screen print the current pane. await exits 1 on timeout.
The pane survives command exit and shows: [wc-tty] exited <code>
EOF
}

show() { # show <session> [lines]
  local lines="${2:-60}"
  printf -- '--- screen [%s] ---\n' "$1"
  # -J joins wrapped lines; -S pulls scrollback so long transcripts stay
  # visible; trailing blank lines are trimmed.
  t capture-pane -p -J -t "=$1:" -S "-$lines" | sed -e 's/[[:space:]]*$//' \
    | awk 'NF{last=NR} {l[NR]=$0} END{for(i=1;i<=last;i++) print l[i]}'
  printf -- '--- end screen ---\n'
}

cmd="${1:-help}"; shift || true
case "$cmd" in
  start)
    sess="${1:?session name}"; shift
    envargs=()
    while [ "${1:-}" != "--" ]; do
      [ -n "${1:-}" ] || die "start: missing -- before command"
      case "$1" in
        -e) envargs+=(-e "$2"); shift 2 ;;
        *) die "start: unknown option $1" ;;
      esac
    done
    shift # the --
    [ "$#" -ge 1 ] || die "start: no command given"
    t kill-session -t "=$sess:" 2>/dev/null || true
    # Wrap the command so the pane survives its exit (with the exit code
    # printed on screen) instead of vaporizing the session and its output.
    # `set -m` turns on job control so the command runs in its OWN process
    # group and becomes the pty's foreground group: Ctrl-C/SIGINT from the
    # terminal then lands on that group only, not on this wrapper shell, so
    # the wrapper always falls through to `ec=$?` and prints the marker
    # (setsid would do the same job but is absent on macOS).
    cmdstr=""
    for a in "$@"; do cmdstr="$cmdstr $(printf '%q' "$a")"; done
    wrapped="set -m; $cmdstr; ec=\$?; printf '\\n[wc-tty] exited %d\\n' \"\$ec\"; exec sleep 86400"
    # 200x50 pane: wide enough that prompts don't wrap, tall enough to capture.
    t new-session -d -s "$sess" -x 200 -y 50 ${envargs[@]:+"${envargs[@]}"} bash -c "$wrapped"
    # Defense-in-depth, scoped to THIS session (not -g/global) and set right
    # after the session — and so the server — exists, since set-option needs a
    # live target. Because it targets only the session wc-tty created, it never
    # leaks remain-on-exit policy onto any other session sharing this private
    # socket. It covers only this session's pane and does NOT print the exit
    # marker above: if the wrapper shell is ever killed outright the marker
    # never prints, but the pane still survives for capture.
    t set-option -t "=$sess:" remain-on-exit on
    printf 'started session %s\n' "$sess"
    ;;
  send)
    sess="${1:?session}"; text="${2-}"
    t send-keys -t "=$sess:" -l -- "$text"
    t send-keys -t "=$sess:" Enter
    sleep 0.3
    show "$sess"
    ;;
  key)
    sess="${1:?session}"; key="${2:?key}"
    t send-keys -t "=$sess:" "$key"
    sleep 0.3
    show "$sess"
    ;;
  await)
    sess="${1:?session}"; pattern="${2:?regex}"; timeout="${3:-30}"
    deadline=$(( $(date +%s) + timeout ))
    while :; do
      if t capture-pane -p -J -t "=$sess:" -S -10000 | grep -qE "$pattern"; then
        show "$sess"; exit 0
      fi
      if [ "$(date +%s)" -ge "$deadline" ]; then
        printf 'wc-tty: await timed out after %ss waiting for: %s\n' "$timeout" "$pattern" >&2
        show "$sess"; exit 1
      fi
      sleep 0.25
    done
    ;;
  screen)
    show "${1:?session}" "${2:-60}"
    ;;
  alive)
    sess="${1:?session}"
    # The start wrapper prints this marker when the command finishes.
    ! t capture-pane -p -t "=$sess:" -S -10000 | grep -q '^\[wc-tty\] exited '
    ;;
  stop)
    t kill-session -t "=${1:?session}:" 2>/dev/null || true
    printf 'stopped %s\n' "${1}"
    ;;
  help | -h | --help)
    usage
    ;;
  *)
    usage >&2
    die "unknown subcommand '${cmd}'"
    ;;
esac
