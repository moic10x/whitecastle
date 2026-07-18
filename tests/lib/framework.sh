# shellcheck shell=bash
#
# Tiny test framework. A test file defines functions named tc_* and calls
# wc_run_file at the bottom. Each tc_* runs in its own subshell with a fresh
# hermetic world (wc_setup_env) that is torn down on exit, so tests can neither
# see each other's state nor leak outside the temp world. wc_run_file returns
# non-zero if any test failed.

wc_run_file() {
  wc_passed=0
  wc_failed=0

  wc_fns="$(compgen -A function | grep '^tc_' | sort || true)"
  if [ -z "$wc_fns" ]; then
    echo "  (no tc_* tests found)"
    return 0
  fi

  for wc_fn in $wc_fns; do
    # The test body's real exit status must be captured OUTSIDE an `if`
    # condition: bash suppresses `set -e` inside any subshell that is itself
    # part of an if/while/&&/|| test, so a mid-test assertion failure (which
    # relies on errexit to abort the rest of "$wc_fn") would silently keep
    # running and the subshell's status would just be whatever its last
    # command returned. Explicitly `set -e` inside the subshell instead, run
    # it as a plain (non-if) command, and read $? afterward. `set +e`/`set -e`
    # bracket the call so the outer `set -euo pipefail` doesn't abort this
    # loop the moment one test fails.
    set +e
    wc_out="$( ( set -e; wc_setup_env; trap wc_teardown_env EXIT; "$wc_fn" ) 2>&1 )"
    wc_rc=$?
    set -e
    if [ "$wc_rc" -eq 0 ]; then
      echo "  ok   $wc_fn"
      wc_passed=$((wc_passed + 1))
    else
      echo "  FAIL $wc_fn"
      if [ -n "$wc_out" ]; then
        printf '%s\n' "$wc_out" | while IFS= read -r wc_line; do
          echo "         $wc_line"
        done
      fi
      wc_failed=$((wc_failed + 1))
    fi
  done

  echo "  -- $wc_passed passed, $wc_failed failed"
  [ "$wc_failed" -eq 0 ]
}
