# shellcheck shell=bash
#
# Assertion helpers. Each prints a diagnostic to stderr and returns non-zero on
# failure; under `set -e` in a test function that aborts the test, which the
# framework records as FAIL. Assert only observable behaviour.

wc_fail() {
  echo "ASSERT FAIL: $*" >&2
  return 1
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
