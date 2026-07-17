# shellcheck shell=bash
#
# White Castle setup wizard gum enhancement layer (issue #45) — presentation
# ONLY, an optional layer on top of the ANSI baseline (issue #44, style.sh).
#
# When charmbracelet's gum (Bubble Tea as a standalone CLI,
# https://github.com/charmbracelet/gum) is on PATH and stdin is a TTY, the
# wizard's interactive prompts upgrade to gum's styled inputs (`gum input`)
# and pickers (`gum choose`) — e.g. text inputs with placeholders for config
# values, and a picker for choosing each phase's agent. gum absent, or stdin
# not a TTY -> silently the #44 behavior (ANSI, or plain if that layer is
# itself inactive): gum is NEVER a hard requirement and its absence is NEVER
# an error. Like style.sh, this is presentation-only: wizard logic, question
# order, defaults, validation, and the resulting config are identical in
# every mode (plain, ANSI, gum) — only what/how a prompt is RENDERED differs.
#
# Sourced by setup.sh AFTER style.sh. Detection is independent of style.sh's
# WC_STYLE_ON (which gates on stdout, since it colors what setup.sh PRINTS);
# gum drives its own full-screen TUI over stdin/tty directly and needs only
# stdin to be a real terminal to do so. It still respects the same NO_COLOR
# convention (https://no-color.org/) as style.sh, since gum's UI is itself
# colored chrome: ANY non-empty NO_COLOR disables the gum layer too.
#
# Callers gate on is_interactive() (setup.sh) FIRST — which already collapses
# to plain defaults under WC_ASSUME_YES or a non-tty stdin — so WC_GUM_ON is
# only ever consulted once a prompt is already known to be interactive.
# WC_GUM_ON is read by the SOURCING script (setup.sh), not this file, so it
# reads as unused here.
# shellcheck disable=SC2034  # consumed by setup.sh after sourcing
if [ -t 0 ] && [ -z "${NO_COLOR:-}" ] && command -v gum >/dev/null 2>&1; then
  WC_GUM_ON=1
else
  WC_GUM_ON=0
fi

# wc_gum_ask <prompt> <default> [hint]  — a gum-styled text input seeded with
# <default> (Enter accepts it as-is), <hint> shown as the placeholder. Echoes
# the entered value on stdout — or <default> when gum exits non-zero (the
# operator aborted with Esc/Ctrl-C) or the reply is empty — exactly the same
# contract as setup.sh's own `ask`, so call sites stay oblivious to which one
# rendered the prompt.
wc_gum_ask() {
  wga_prompt="$1"
  wga_default="$2"
  wga_hint="${3:-}"
  if wga_reply="$(gum input --prompt "$wga_prompt: " --value "$wga_default" --placeholder "$wga_hint" 2>/dev/null)"; then
    if [ -n "$wga_reply" ]; then printf '%s' "$wga_reply"; else printf '%s' "$wga_default"; fi
  else
    printf '%s' "$wga_default"
  fi
}

# wc_gum_choose <prompt> <default> <hint> <option...>  — a gum picker
# restricted to the given <option...> list (today's callers: claude/codex per
# phase agent, launchd/routine/manual for the clock type), <default>
# pre-highlighted. <hint>, if non-empty, is folded into the picker's header
# (gum choose has no separate placeholder slot the way `gum input` does) —
# the same hint text `ask`'s plain fallback would show via wc_hint, just
# rendered inline instead of on its own dim line. Echoes the chosen option —
# or <default> on a non-zero exit / empty reply — same contract as `ask`.
wc_gum_choose() {
  wgc_prompt="$1"
  wgc_default="$2"
  wgc_hint="$3"
  shift 3
  wgc_header="$wgc_prompt"
  [ -n "$wgc_hint" ] && wgc_header="$wgc_prompt ($wgc_hint)"
  if wgc_reply="$(gum choose --header "$wgc_header" --selected "$wgc_default" "$@" 2>/dev/null)"; then
    if [ -n "$wgc_reply" ]; then printf '%s' "$wgc_reply"; else printf '%s' "$wgc_default"; fi
  else
    printf '%s' "$wgc_default"
  fi
}
