# shellcheck shell=bash
#
# Assertion helpers. Each prints a diagnostic to stderr on failure. Assert only
# observable behaviour.
#
# wc_fail exits the enclosing test subshell immediately (rather than merely
# `return`ing non-zero to its direct caller). A `return` here would only unwind
# out of wc_fail itself — the tc_* function would keep running past a mid-test
# assertion failure, and the framework would only see the *last* command's
# status. Every tc_* runs inside its own subshell (see wc_run_file), so `exit`
# here ends just that one test, not the whole suite.

wc_fail() {
  echo "ASSERT FAIL: $*" >&2
  exit 1
}

# assert_eq <actual> <expected> [msg]
assert_eq() {
  [ "$1" = "$2" ] || wc_fail "expected [$2] but got [$1] ${3:-}"
}

# assert_contains <haystack> <needle> [msg]
assert_contains() {
  case "$1" in
    *"$2"*) : ;;
    *) wc_fail "[$1] does not contain [$2] ${3:-}" ;;
  esac
}

# assert_not_contains <haystack> <needle> [msg]
assert_not_contains() {
  case "$1" in
    *"$2"*) wc_fail "[$1] unexpectedly contains [$2] ${3:-}" ;;
    *) : ;;
  esac
}

# assert_contains_wrapped <haystack> <part1> <part2> [msg]  — asserts a needle
# that the source markdown's own hard line-wrap split across two physical lines.
# The rendered prompt is journaled %q-quoted, so that source newline survives as
# a literal two-char "\n" (not a space): a single needle spanning the wrap would
# never match regardless of wording. Each half lands within one physical source
# line, so assert the two halves separately.
assert_contains_wrapped() {
  assert_contains "$1" "$2" "${4:-}"
  assert_contains "$1" "$3" "${4:-}"
}

# assert_file_exists <path> [msg]
assert_file_exists() {
  [ -f "$1" ] || wc_fail "expected file to exist: $1 ${2:-}"
}

# assert_journal_contains <needle> [msg]  — greps the stub journal
assert_journal_contains() {
  assert_contains "$(wc_journal)" "$1" "${2:-}"
}

# assert_dir_exists <path> [msg]
assert_dir_exists() {
  [ -d "$1" ] || wc_fail "expected directory to exist: $1 ${2:-}"
}

# assert_no_dir <path> [msg]  — asserts a path is absent entirely
assert_no_dir() {
  [ ! -e "$1" ] || wc_fail "expected path to be absent: $1 ${2:-}"
}

# assert_one_loop_status <log>  — exactly one greppable LOOP_STATUS line
assert_one_loop_status() {
  aols_n="$(grep -c 'LOOP_STATUS:' "$1" || true)"
  assert_eq "$aols_n" "1" "expected exactly one LOOP_STATUS line in $1"
}
