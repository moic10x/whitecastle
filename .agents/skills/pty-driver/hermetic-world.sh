#!/usr/bin/env bash
# Build a persistent hermetic world for an interactive wizard run — the same
# seam tests/lib/harness.sh ratifies: temp HOME/TMPDIR, journaling stubs on
# PATH, the payload installed into a throwaway target repo, a file:// fixture
# remote. Prints the world's coordinates; the pty session sources its env.sh,
# which unsets WC_CONFIG and WC_ASSUME_YES so the wizard takes its human path.
# See HERMETIC.md for the full recipe; teardown is `rm -rf $WC_ROOT`.
set -euo pipefail
REPO_ROOT="$(git -C "$(cd "$(dirname "$0")" && pwd)" rev-parse --show-toplevel)"
# shellcheck source=tests/lib/harness.sh
. "$REPO_ROOT/tests/lib/harness.sh"

wc_setup_env                       # exports WC_ROOT, HOME, TMPDIR, PATH, stubs
setup_sh="$(wc_install_payload)"   # installs payload -> $HOME/target/.whitecastle
fixture_url="$(wc_make_fixture_repo qa-demo)"

cat >"$WC_ROOT/env.sh" <<EOF
export HOME="$HOME"
export TMPDIR="$TMPDIR"
export PATH="$WC_STUBS_SRC:\$PATH"
export WC_JOURNAL="$WC_JOURNAL"
export WC_STUB_CTL="$WC_STUB_CTL"
unset WC_CONFIG WC_ASSUME_YES
cd "\$HOME/target"
EOF

printf 'WC_ROOT=%s\n' "$WC_ROOT"
printf 'SETUP_SH=%s\n' "$setup_sh"
printf 'FIXTURE_URL=%s\n' "$fixture_url"
printf 'JOURNAL=%s\n' "$WC_JOURNAL"
