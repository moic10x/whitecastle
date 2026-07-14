#!/usr/bin/env bash
#
# White Castle payload skeleton (issue #2).
#
# This is NOT the real engine — that lands in issue #3 (tick lifecycle) and #4
# (agent invocation). It exists only to prove the test harness end-to-end: it
# touches every externally observable seam the harness journals and asserts on:
#
#   1. issues commands to external tools (gh, sbx) that the stub bin captures,
#   2. leaves a file behind (a per-run log) inside $HOME, and
#   3. writes a greppable `LOOP_STATUS:` line as the log tail.
#
# Real-environment mutation is impossible here: under test, gh/sbx resolve to
# journaling stubs on PATH, and $HOME is a throwaway temp directory.
set -euo pipefail

# Locate config: harness sets WC_CONFIG; otherwise fall back to the sibling
# config.example so the skeleton is runnable standalone.
here="$(cd "$(dirname "$0")" && pwd)"
WC_CONFIG="${WC_CONFIG:-$here/config.example}"
# shellcheck source=.whitecastle/config.example
. "$WC_CONFIG"

repo="${REPO_SLUG:-whitecastle}"
label_prefix="${LABEL_PREFIX:-AFK}"

log_dir="$HOME/.whitecastle/$repo/logs"
mkdir -p "$log_dir"
log="$log_dir/$(date +%Y%m%d-%H%M%S)-$$-skeleton.log"

{
  echo "White Castle skeleton tick starting (repo=$repo)"
  # Touch each external seam. `|| true` keeps the skeleton robust to stub exit
  # codes; the real engine (issue #3) handles these deliberately.
  gh issue list --label "${label_prefix}:implement" || true
  sbx --version || true
  echo "LOOP_STATUS: IDLE — skeleton, no work performed"
} >>"$log" 2>&1

# The operator and clock only ever read the LOOP_STATUS tail line.
tail -n 1 "$log"
