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
    if wc_out="$( ( wc_setup_env; trap wc_teardown_env EXIT; "$wc_fn" ) 2>&1 )"; then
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
