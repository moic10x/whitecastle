#!/usr/bin/env bash
#
# The single test entry point.  Run: `tests/run.sh`
#
# Two gates, in order:
#   1. shellcheck — the static gate over every payload and harness shell script.
#   2. black-box tests — payload scripts run as subprocesses in a hermetic world.
#
# Exits non-zero if either gate fails. Side-effect-free: every test builds and
# tears down its own throwaway $HOME/$TMPDIR and reaches external tools only
# through journaling stubs (git excepted — real, against local fixtures).
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"

# --- gate 1: shellcheck ------------------------------------------------------

echo "== shellcheck gate =="
if ! command -v shellcheck >/dev/null 2>&1; then
  echo "FAIL: shellcheck is required but not installed (brew install shellcheck)" >&2
  exit 1
fi

# All payload scripts, plus the harness libs, stubs, and test files. Stubs and
# .sh fragments have no/other extensions, so enumerate by location.
sc_targets=()
while IFS= read -r f; do
  sc_targets+=("$f")
done < <(
  find "$ROOT/.whitecastle" "$ROOT/tests" -type f \
    \( -name '*.sh' -o -path '*/stubs/*' \) \
    ! -name '*.out' ! -name '*.exit' 2>/dev/null | sort
)

if [ "${#sc_targets[@]}" -eq 0 ]; then
  echo "FAIL: no shell scripts found to lint" >&2
  exit 1
fi

echo "linting ${#sc_targets[@]} scripts:"
for f in "${sc_targets[@]}"; do
  echo "  ${f#"$ROOT"/}"
done
shellcheck -x "${sc_targets[@]}"
echo "shellcheck: clean"
echo

# --- gate 2: black-box tests -------------------------------------------------

echo "== tests =="
fail=0
for tf in "$DIR"/test_*.sh; do
  echo "-> $(basename "$tf")"
  if bash "$tf"; then
    :
  else
    fail=1
  fi
done
echo

if [ "$fail" -ne 0 ]; then
  echo "SUITE: FAIL"
  exit 1
fi
echo "SUITE: PASS"
