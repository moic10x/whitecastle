# shellcheck shell=bash
#
# White Castle setup wizard styling layer (issue #44) — presentation ONLY.
#
# A pure bash/tput layer: colors, a box-drawing section frame, a step
# indicator ("[3/8]"), pass/fail glyphs, dim hint text, and a spinner for slow
# steps. It changes what the wizard PRINTS and nothing else — question order,
# defaults, validation, and the resulting config are identical whether styling
# is active or not. No new dependency is introduced: tput ships with the base
# OS (ncurses) everywhere sbx/gh/git already need to run.
#
# Styling is active only when stdout is a TTY and NO_COLOR is unset (the
# https://no-color.org/ convention: ANY non-empty value disables it). Every
# other case — piped output, `$(...)` capture, a redirect to a file, the
# hermetic test suite (which always captures setup.sh's stdout, so it is never
# a TTY) — falls back to plain text, byte-identical to the unstyled wizard.
# Sourced by setup.sh AFTER `set -euo pipefail`; runs no logic beyond this
# detection and the `have`/`say`/`warn` calls its own helpers make.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  WC_STYLE_ON=1
else
  WC_STYLE_ON=0
fi

# wc_tput <args...>  — tput, tolerant of a dumb/unknown TERM (some CI/SSH
# terminals lack a terminfo entry, in which case tput exits non-zero and would
# otherwise trip `set -e`). Empty output on failure degrades to plain text.
wc_tput() { tput "$@" 2>/dev/null || true; }

if [ "$WC_STYLE_ON" -eq 1 ] && command -v tput >/dev/null 2>&1; then
  WC_STYLE_COLORS="$(wc_tput colors)"
  # A terminfo entry with fewer than 8 colors (or none resolvable at all)
  # cannot do the styled experience justice — fall all the way back to plain
  # rather than emit color codes a dumb terminal cannot render.
  if ! [ "${WC_STYLE_COLORS:-0}" -ge 8 ] 2>/dev/null; then
    WC_STYLE_ON=0
  fi
fi

if [ "$WC_STYLE_ON" -eq 1 ]; then
  WC_C_BOLD="$(wc_tput bold)"
  WC_C_DIM="$(wc_tput dim)"
  WC_C_RESET="$(wc_tput sgr0)"
  WC_C_GREEN="$(wc_tput setaf 2)"
  WC_C_RED="$(wc_tput setaf 1)"
  WC_C_CYAN="$(wc_tput setaf 6)"
  WC_GLYPH_OK="${WC_C_GREEN}✓${WC_C_RESET}"
  WC_GLYPH_FAIL="${WC_C_RED}✗${WC_C_RESET}"
else
  WC_C_BOLD=""
  WC_C_DIM=""
  WC_C_RESET=""
  WC_C_GREEN=""
  WC_C_RED=""
  WC_C_CYAN=""
  WC_GLYPH_OK=""
  WC_GLYPH_FAIL=""
fi

# wc_repeat <char> <count>  — print <char> repeated <count> times. A tiny
# portable helper (bash 3.2 has no brace-range repeat trick worth the
# readability cost here) used to draw the section frame's borders.
wc_repeat() {
  wr_char="$1"
  wr_n="$2"
  wr_out=""
  while [ "$wr_n" -gt 0 ]; do
    wr_out="$wr_out$wr_char"
    wr_n=$((wr_n - 1))
  done
  printf '%s' "$wr_out"
}

WC_BOX_WIDTH=64

# wc_section <step> <total> <title>  — a wizard stage header. Styled: a
# box-drawing frame around "[<step>/<total>] <title>". Plain (no TTY / NO_COLOR
# / dumb terminal): exactly "== <title> ==", byte-identical to the wizard's
# output before this issue, so piped/scripted runs are unaffected.
wc_section() {
  ws_step="$1"
  ws_total="$2"
  ws_title="$3"
  if [ "$WC_STYLE_ON" -eq 1 ]; then
    ws_label=" [$ws_step/$ws_total] $ws_title"
    ws_border="$(wc_repeat '-' $((WC_BOX_WIDTH - 2)))"
    printf '\n%s+%s+%s\n' "$WC_C_CYAN" "$ws_border" "$WC_C_RESET"
    printf '%s|%s%-*s%s|%s\n' \
      "$WC_C_CYAN" "$WC_C_BOLD" $((WC_BOX_WIDTH - 2)) "$ws_label" "$WC_C_CYAN" "$WC_C_RESET"
    printf '%s+%s+%s\n' "$WC_C_CYAN" "$ws_border" "$WC_C_RESET"
  else
    printf '== %s ==\n' "$ws_title"
  fi
}

# wc_ok <indent> <msg> / wc_bad <indent> <msg>  — a pass/fail check result.
# <indent> is the literal leading whitespace callers used to pass to
# `say "  ok   $msg"` / `warn "  FAIL $msg"` (some sites use 2 spaces, some 4),
# preserved exactly so plain-mode output does not shift by a column. Styled
# mode swaps the "ok"/"FAIL" word for a colored glyph; plain mode is the exact
# original text.
wc_ok() {
  wo_indent="$1"
  shift
  if [ "$WC_STYLE_ON" -eq 1 ]; then
    printf '%s%s %s\n' "$wo_indent" "$WC_GLYPH_OK" "$*"
  else
    printf '%sok   %s\n' "$wo_indent" "$*"
  fi
}

wc_bad() {
  wb_indent="$1"
  shift
  if [ "$WC_STYLE_ON" -eq 1 ]; then
    printf '%s%s %s\n' "$wb_indent" "$WC_GLYPH_FAIL" "$*" >&2
  else
    printf '%sFAIL %s\n' "$wb_indent" "$*" >&2
  fi
}

# wc_hint <text>  — dim hint text under a prompt, styled mode only. A no-op
# (prints nothing) in plain mode, so a prompt's plain-text shape — question,
# bracketed default, nothing else — is unchanged from before this issue.
wc_hint() {
  [ "$WC_STYLE_ON" -eq 1 ] || return 0
  printf '%s      %s%s\n' "$WC_C_DIM" "$1" "$WC_C_RESET" >&2
}

# --- spinner: styled mode only, a no-op otherwise -----------------------------
# wc_spin_start <label> / wc_spin_stop  — a simple spinner for a slow step
# (base clone, sandbox login verification). Plain mode never forks anything, so
# a piped/scripted run's timing and output are unaffected. Always paired: every
# wc_spin_start is followed by a wc_spin_stop before the next printed line, and
# wc_spin_stop is itself idempotent/safe to call with nothing running.
WC_SPIN_PID=""
# Rendered width of the last spinner line ("  <frame> <msg>": 2-space indent +
# 1 frame char + 1 space + message), tracked so wc_spin_stop can blank exactly
# what was drawn — a fixed-width clear leaves residual characters trailing on
# screen once a label (e.g. a login-verify message naming a longer repo slug)
# runs past that fixed width.
WC_SPIN_LINE_LEN=0

wc_spin_start() {
  # A stray spinner from a previous (improperly paired) call must never be left
  # running underneath a new one.
  wc_spin_stop
  [ "$WC_STYLE_ON" -eq 1 ] || return 0
  ws_msg="$1"
  WC_SPIN_LINE_LEN=$((4 + ${#ws_msg}))
  (
    ws_frames="|/-\\"
    ws_i=0
    while :; do
      ws_i=$(( (ws_i + 1) % 4 ))
      printf '\r  %s %s' "${ws_frames:$ws_i:1}" "$ws_msg" >&2
      sleep 0.15
    done
  ) &
  WC_SPIN_PID=$!
}

wc_spin_stop() {
  [ -n "$WC_SPIN_PID" ] || return 0
  kill "$WC_SPIN_PID" >/dev/null 2>&1 || true
  wait "$WC_SPIN_PID" 2>/dev/null || true
  WC_SPIN_PID=""
  # Prefer the terminal's own erase-to-end-of-line (still zero-dependency:
  # tput is already required for $WC_STYLE_ON, so this only ever runs where
  # it's available) — robust regardless of label length. Fall back to a
  # space-clear sized to the actual rendered line if the terminfo entry lacks
  # the capability, rather than the old fixed WC_BOX_WIDTH guess.
  ws_el="$(wc_tput el)"
  if [ -n "$ws_el" ]; then
    printf '\r%s' "$ws_el" >&2
  else
    printf '\r%s\r' "$(wc_repeat ' ' "$WC_SPIN_LINE_LEN")" >&2
  fi
  WC_SPIN_LINE_LEN=0
}
