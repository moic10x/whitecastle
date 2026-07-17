# shellcheck shell=bash
#
# Shared logic for the journaling stubs. Each stub on PATH sources this and calls
# stub_record_and_respond with its own name. Behaviour per invocation:
#
#   * append the full argv to $WC_JOURNAL, one line per call, as
#     `<tool> <arg1> <arg2> ...` with each arg %q-quoted so spaces survive.
#     The line is assembled first and appended in a SINGLE write so concurrent
#     stubs (parallel-dispatch ticks) cannot interleave partial lines;
#   * emit scripted stdout: a per-subcommand file $WC_STUB_CTL/<tool>.<sub>.out
#     (keyed on the first arg) wins over the tool-wide $WC_STUB_CTL/<tool>.out;
#   * exit with a scripted code: a per-subcommand file <tool>.<sub>.exit wins
#     over the tool-wide <tool>.exit (each used only when non-empty).
#
# The per-subcommand keying lets a case script one `sbx` verb (e.g. fail `sbx
# create` while `sbx daemon status` / `sbx ls` stay healthy), which a single
# tool-wide exit code cannot express.
#
# Tests choose the scripted output/exit per case via the wc_stub_* helpers in
# tests/lib/harness.sh. Never touches any real system.

stub_record_and_respond() {
  tool="$1"
  shift
  sub="${1:-}" # first arg = subcommand, for per-subcommand overrides

  line="$tool"
  for arg in "$@"; do
    line="$line $(printf '%q' "$arg")"
  done
  printf '%s\n' "$line" >>"${WC_JOURNAL:?WC_JOURNAL must be set by the test harness}"

  # Endpoint key: the last path segment of the second arg (e.g. `gh api
  # repos/o/r/actions/workflows` -> `workflows`), so multi-endpoint probes can
  # script each endpoint separately — the subcommand key alone cannot tell two
  # `gh api` calls apart. Independent of the owner/repo in the URL by design.
  endpoint="${2:-}"
  endpoint="${endpoint##*/}"

  ctl="${WC_STUB_CTL:-}"
  if [ -n "$ctl" ] && [ -n "$sub" ] && [ -n "$endpoint" ] && [ -f "$ctl/$tool.$sub.$endpoint.out" ]; then
    cat "$ctl/$tool.$sub.$endpoint.out"
  elif [ -n "$ctl" ] && [ -n "$sub" ] && [ -f "$ctl/$tool.$sub.out" ]; then
    cat "$ctl/$tool.$sub.out"
  elif [ -n "$ctl" ] && [ -f "$ctl/$tool.out" ]; then
    cat "$ctl/$tool.out"
  fi
  if [ -n "$ctl" ] && [ -n "$sub" ] && [ -n "$endpoint" ] && [ -s "$ctl/$tool.$sub.$endpoint.exit" ]; then
    return "$(cat "$ctl/$tool.$sub.$endpoint.exit")"
  fi
  if [ -n "$ctl" ] && [ -n "$sub" ] && [ -s "$ctl/$tool.$sub.exit" ]; then
    return "$(cat "$ctl/$tool.$sub.exit")"
  fi
  if [ -n "$ctl" ] && [ -s "$ctl/$tool.exit" ]; then
    return "$(cat "$ctl/$tool.exit")"
  fi
  return 0
}
