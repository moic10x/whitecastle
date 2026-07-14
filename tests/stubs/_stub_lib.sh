# shellcheck shell=bash
#
# Shared logic for the journaling stubs. Each stub on PATH sources this and calls
# stub_record_and_respond with its own name. Behaviour per invocation:
#
#   * append the full argv to $WC_JOURNAL, one line per call, as
#     `<tool> <arg1> <arg2> ...` with each arg %q-quoted so spaces survive.
#     The line is assembled first and appended in a SINGLE write so concurrent
#     stubs (parallel-dispatch ticks) cannot interleave partial lines;
#   * if $WC_STUB_CTL/<tool>.out exists, emit it verbatim as stdout;
#   * if $WC_STUB_CTL/<tool>.exit exists and is non-empty, exit with that code.
#
# Tests choose the scripted output/exit per case via the wc_stub_* helpers in
# tests/lib/harness.sh. Never touches any real system.

stub_record_and_respond() {
  tool="$1"
  shift

  line="$tool"
  for arg in "$@"; do
    line="$line $(printf '%q' "$arg")"
  done
  printf '%s\n' "$line" >>"${WC_JOURNAL:?WC_JOURNAL must be set by the test harness}"

  ctl="${WC_STUB_CTL:-}"
  if [ -n "$ctl" ] && [ -f "$ctl/$tool.out" ]; then
    cat "$ctl/$tool.out"
  fi
  if [ -n "$ctl" ] && [ -s "$ctl/$tool.exit" ]; then
    return "$(cat "$ctl/$tool.exit")"
  fi
  return 0
}
