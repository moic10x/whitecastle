# shellcheck shell=bash
#
# Hermetic test harness for White Castle payload scripts (bash 3.2 compatible).
#
# The design ratifies exactly one testing seam: run payload scripts as black-box
# subprocesses in an environment where every external system is either real-and-
# harmless (git, against local file:// fixtures; jq, run against test-built JSON
# fixtures — issue #67) or a journaling stub (sbx, gh, launchctl, agent CLIs).
# Tests assert only externally observable
# behaviour — issued commands, files left behind, the log tail — never internals.
#
# Per test, wc_setup_env builds a throwaway world:
#   * $HOME    -> temp dir (tick paths, quarantine, logs land here)
#   * $TMPDIR  -> temp dir (locks land here)
#   * PATH     -> stub bin prepended (git is deliberately NOT stubbed)
#   * WC_CONFIG-> a test config file
#   * WC_JOURNAL / WC_STUB_CTL -> stub journal + per-case scripted responses
# and wc_teardown_env removes it. Because HOME/TMPDIR/PATH are redirected, no
# test run can create a sandbox, touch real gh, or load a schedule.

WC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WC_TESTS_DIR="$(cd "$WC_LIB_DIR/.." && pwd)"
# WC_REPO_ROOT is consumed by test files that source this lib, not here.
# shellcheck disable=SC2034
WC_REPO_ROOT="$(cd "$WC_TESTS_DIR/.." && pwd)"
WC_STUBS_SRC="$WC_TESTS_DIR/stubs"

# The installed engine under test. Test config uses REPO_SLUG=testrepo, so every
# derived path below follows from that slug.
WC_LOOP="$WC_REPO_ROOT/.whitecastle/loop.sh"

# --- shared black-box helpers (used across test files) -----------------------
# Run the engine as a child process with the test's arguments.
run_loop() { bash "$WC_LOOP" "$@"; }

# The per-target-repo log directory in the throwaway $HOME.
logdir() { echo "$HOME/.whitecastle/testrepo/logs"; }

# The single log for a phase (newest wins if a test runs the phase twice).
phase_log() {
  find "$(logdir)" -name "*-$1.log" 2>/dev/null | sort | tail -n 1
}

# A phase's stable tick path in the throwaway $HOME (config uses REPO_SLUG=testrepo).
tickpath() { echo "$HOME/loops/testrepo-$1"; }

# Build a fresh hermetic world and export its coordinates. Call once per test,
# ideally inside a subshell so the exports die with the test.
wc_setup_env() {
  WC_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wc-test.XXXXXX")"
  export WC_ROOT

  export HOME="$WC_ROOT/home"
  export TMPDIR="$WC_ROOT/tmp"
  mkdir -p "$HOME" "$TMPDIR"

  export WC_JOURNAL="$WC_ROOT/journal"
  : >"$WC_JOURNAL"
  export WC_STUB_CTL="$WC_ROOT/stubctl"
  mkdir -p "$WC_STUB_CTL"

  export PATH="$WC_STUBS_SRC:$PATH"

  export WC_CONFIG="$WC_ROOT/config"
  wc_write_test_config "$WC_CONFIG"
}

wc_teardown_env() {
  if [ -n "${WC_ROOT:-}" ] && [ -d "${WC_ROOT:-}" ]; then
    rm -rf "$WC_ROOT"
  fi
}

# A minimal test config, kept in lockstep with config.example. REPO_URL carries a
# parseable placeholder so the empty-queue gate can derive an owner/name and reach
# an IDLE verdict; clone tests point it at a real file:// fixture via wc_set_config,
# and gate-emptiness tests blank it explicitly. Agent/model keys mirror the
# payload config so rendering and dispatch have inputs; tests override per case.
wc_write_test_config() {
  cat >"$1" <<'EOF'
REPO_SLUG="testrepo"
REPO_URL="https://github.com/testorg/testrepo"
LABEL_PREFIX="AFK"
BRANCH_PREFIX="afk"
IMPLEMENT_AGENT="claude"
REVIEW_AGENT="codex"
IMPLEMENT_MODEL=""
REVIEW_MODEL=""
EOF
}

# wc_set_config <key> <value>  — append an assignment to the active WC_CONFIG so
# it wins when loop.sh sources the file (later assignment overrides earlier).
# Used mainly to point REPO_URL at a fixture created mid-test.
wc_set_config() {
  printf '%s=%q\n' "$1" "$2" >>"$WC_CONFIG"
}

# --- stub control: choose scripted responses per case ------------------------

# wc_stub_stdout <tool>  (content read from stdin)
wc_stub_stdout() {
  cat >"$WC_STUB_CTL/$1.out"
}

# wc_stub_exit <tool> <code>
wc_stub_exit() {
  printf '%s' "$2" >"$WC_STUB_CTL/$1.exit"
}

# wc_stub_stdout_sub <tool> <subcommand>  (content read from stdin)  — scripted
# stdout for ONE subcommand (keyed on the first arg), wins over the tool-wide out.
wc_stub_stdout_sub() {
  cat >"$WC_STUB_CTL/$1.$2.out"
}

# wc_stub_exit_sub <tool> <subcommand> <code>  — exit code for ONE subcommand
# only, so e.g. `sbx create` can fail while `sbx daemon status`/`sbx ls` succeed.
wc_stub_exit_sub() {
  printf '%s' "$3" >"$WC_STUB_CTL/$1.$2.exit"
}

# Print the raw stub journal.
wc_journal() {
  cat "$WC_JOURNAL"
}

# --- payload install: a throwaway target repo --------------------------------

# wc_install_payload [target_dir]  — copy the payload into <target>/.whitecastle,
# exactly as `cp -R whitecastle/.whitecastle <target>/` would at install time, so
# setup.sh resolves the target repo root and engine path from its own location.
# Defaults the target to $HOME/target and prints the installed setup.sh path.
wc_install_payload() {
  target="${1:-$HOME/target}"
  mkdir -p "$target"
  cp -R "$WC_REPO_ROOT/.whitecastle" "$target/.whitecastle"
  printf '%s' "$target/.whitecastle/setup.sh"
}

# --- claude JSON sidecar fixtures (issue #67) ---------------------------------

# wc_claude_json <result-text> [context-tokens]  — builds a claude
# `--output-format json` sidecar payload for tests: <result-text> becomes the
# `.result` field (exactly what the derived transcript will read once loop.sh
# runs it through `jq -r '.result'`).
#
# With no second argument, the sidecar carries no `.usage` field at all,
# matching a real sidecar that failed to report usage — the ordinary shape for
# a test that isn't about tokens (most callers here).
#
# With <context-tokens> given, the sidecar matches the verified live shape
# (issue #67 follow-up, code review finding; claude CLI 2.1.214, 2026-07-18 —
# see docs/cli-shapes.md): a top-level `.usage` object with the four real
# fields (`input_tokens`, `cache_creation_input_tokens`,
# `cache_read_input_tokens`, `output_tokens`) plus a single-entry
# `.usage.iterations` array carrying the same four values (a real sidecar's
# cumulative usage and a one-iteration session always agree). All of
# <context-tokens> is placed on `output_tokens` (the other three fields are
# 0) purely so the resulting four-field sum equals it exactly — callers that
# just need a specific total don't need to care about the per-field split.
# Tests exercising the last-iterations-entry-wins rule, a bare top-level
# `.usage` with no `iterations` key, or a partially-missing `.usage` build
# their own JSON directly via `jq -n`, following this shape (see
# tests/test_invocation.sh's LOOP_TOKENS section).
#
# Built with `jq -n` (not hand-assembled) so embedded newlines/quotes in
# <result-text> round-trip safely as valid JSON.
wc_claude_json() {
  if [ $# -ge 2 ]; then
    jq -n --arg result "$1" --argjson tokens "$2" \
      '{type:"result", subtype:"success", is_error:false, result:$result,
        usage:{input_tokens:0, cache_creation_input_tokens:0, cache_read_input_tokens:0, output_tokens:$tokens,
               iterations:[{input_tokens:0, cache_creation_input_tokens:0, cache_read_input_tokens:0, output_tokens:$tokens}]}}'
  else
    jq -n --arg result "$1" \
      '{type:"result", subtype:"success", is_error:false, result:$result}'
  fi
}

# wc_script_agent_stdout <phase> <text>  — scripts the sandbox's stdout for a
# tick, matching each phase's real invocation shape (issue #67): the implement
# phase (claude) always runs with --output-format json now, so its raw stdout
# is a JSON document, not <text> itself — <text> must be wrapped as a claude
# JSON sidecar (`wc_claude_json`, no usage field, the ordinary shape for a
# case that isn't about tokens) before being scripted. Every other phase
# (review, codex) scripts <text> as-is: codex's raw stdout IS the transcript,
# byte-for-byte unchanged by issue #67. Shared by prime_dispatch and
# prime_relabel_check (tests/test_invocation.sh) so this phase-conditional
# wrapping is defined in exactly one place.
wc_script_agent_stdout() {
  if [ "$1" = "implement" ]; then
    wc_claude_json "$2" | wc_stub_stdout sbx
  else
    printf '%s' "$2" | wc_stub_stdout sbx
  fi
}

# --- git fixtures: real git, local file:// remotes ---------------------------

# wc_make_fixture_repo <name>  -> prints a file:// URL to a bare remote seeded
# with one commit on main. git is real; nothing leaves the temp world.
wc_make_fixture_repo() {
  name="$1"
  base="$WC_ROOT/fixtures/$name"
  remote="$base/remote.git"
  seed="$base/seed"
  mkdir -p "$base"

  git init -q -b main --bare "$remote"
  git init -q -b main "$seed"
  printf '# %s\n' "$name" >"$seed/README.md"
  git -C "$seed" -c user.email=harness@test -c user.name=harness add README.md
  git -C "$seed" -c user.email=harness@test -c user.name=harness commit -q -m "init"
  git -C "$seed" remote add origin "$remote"
  git -C "$seed" -c user.email=harness@test -c user.name=harness push -q origin main

  printf 'file://%s' "$remote"
}
