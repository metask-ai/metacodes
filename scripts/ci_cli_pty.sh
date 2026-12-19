#!/usr/bin/env bash
set -euo pipefail

target=${1:-}
root=$(cd "$(dirname "$0")/.." && pwd)
temp=${RUNNER_TEMP:-$(mktemp -d)}
cd "$root"

phase_started=$SECONDS
took() {
  echo "$1 took $((SECONDS - phase_started))s"
  phase_started=$SECONDS
}

echo "::group::Build this tree's AgentCore bundle"
# shellcheck disable=SC2086
zig build agentcore:rust ${target:+-Dtarget=$target} -Doptimize=ReleaseSafe --prefix "$temp/cli-pty-kernel"
bundle=$(find "$temp/cli-pty-kernel/agentcore" -mindepth 1 -maxdepth 1 -type d | head -n 1)
test -n "$bundle"
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); print("AgentCore", m["version"], "ABI revision", m["contract"]["binary_abi_revision"], "for", m["target"]["id"])' "$bundle/manifest.json"
took "The AgentCore bundle"
echo "::endgroup::"

echo "::group::Build metacodes-tui on that bundle"
(cd apps/cli/tui-rs && METASK_AGENTCORE_BUNDLE_DIR="$bundle" cargo build --locked --features kernel --bin metacodes-tui)
tui_bin="${CARGO_TARGET_DIR:-$root/apps/cli/tui-rs/target}/debug/metacodes-tui"
test -x "$tui_bin"
took "metacodes-tui"
echo "::endgroup::"

echo "::group::Build the launcher, the runner and the test harness"
zig build dev runner test:harness
took "The launcher"
echo "::endgroup::"

status=0
METACODES_TEST_TUI_BIN="$tui_bin" METACODES_TEST_BUNDLE_BIN="$bundle/bin" python3 tests/cli_pty/run_cli_pty_tests.py --bin zig-out/bin/metacodes-debug || status=$?
took "The CLI PTY cases"
exit "$status"
