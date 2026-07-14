#!/usr/bin/env bash
#
# Tests for the harness itself: that the hermetic world, journaling stubs, and
# real-git file:// fixtures behave as the design requires.
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/lib/harness.sh
. "$DIR/lib/harness.sh"
# shellcheck source=tests/lib/assert.sh
. "$DIR/lib/assert.sh"
# shellcheck source=tests/lib/framework.sh
. "$DIR/lib/framework.sh"

# HOME and TMPDIR are redirected into a throwaway temp world.
tc_hermetic_home_and_tmpdir() {
  assert_contains "$HOME" "$WC_ROOT" "HOME must live under the temp root"
  assert_contains "$TMPDIR" "$WC_ROOT" "TMPDIR must live under the temp root"
  assert_file_exists "$WC_CONFIG"
}

# The stub bin is prepended to PATH; git is NOT stubbed.
tc_stub_bin_on_path_git_is_real() {
  assert_eq "$(command -v gh)" "$WC_STUBS_SRC/gh"
  assert_eq "$(command -v sbx)" "$WC_STUBS_SRC/sbx"
  assert_not_contains "$(command -v git)" "$WC_STUBS_SRC" "git must be the real binary"
  [ ! -e "$WC_STUBS_SRC/git" ] || wc_fail "there must be no git stub"
}

# Every required external tool has a stub.
tc_all_required_stubs_present() {
  for t in sbx gh docker launchctl claude codex; do
    assert_eq "$(command -v "$t")" "$WC_STUBS_SRC/$t" "missing stub: $t"
  done
}

# Stubs journal their full argv, one line per call, spaces preserved.
tc_stub_journals_argv() {
  gh issue list --label "AFK:implement"
  sbx create --name "loop box"
  assert_journal_contains "gh issue list --label AFK:implement"
  assert_journal_contains "sbx create --name loop\\ box"
}

# Tests can script a stub's stdout per case.
tc_stub_scripted_stdout() {
  printf 'PR #42\n' | wc_stub_stdout gh
  out="$(gh pr view 42)"
  assert_contains "$out" "PR #42"
}

# Tests can script a stub's exit code per case.
tc_stub_scripted_exit() {
  wc_stub_exit gh 3
  set +e
  gh auth status
  rc=$?
  set -e
  assert_eq "$rc" "3" "stub should honour scripted exit code"
}

# git is real: a fixture bare repo with a file:// remote can be cloned.
tc_git_fixture_is_real() {
  url="$(wc_make_fixture_repo demo)"
  assert_contains "$url" "file://"
  git clone -q "$url" "$WC_ROOT/checkout"
  assert_file_exists "$WC_ROOT/checkout/README.md"
  # The stub journal stays empty — cloning touched no stubbed tool.
  assert_eq "$(wc_journal)" "" "git operations must not journal"
}

# Each test gets a fresh journal — no state bleeds between tests.
tc_journal_is_isolated_per_test() {
  assert_eq "$(wc_journal)" "" "journal must start empty for each test"
}

wc_run_file
