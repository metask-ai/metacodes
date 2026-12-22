#!/usr/bin/env bash
set -euo pipefail

target=${1:?usage: ci_tui_kernel.sh <zig target>}
root=$(cd "$(dirname "$0")/.." && pwd)
temp=${RUNNER_TEMP:-$(mktemp -d)}
smoke=the_launcher_hands_over_to_the_tui_and_a_session_answers
cd "$root"

echo "::group::Build this tree's AgentCore bundle and link its Rust crate"
zig build agentcore:rust -Dtarget="$target" -Doptimize=ReleaseSafe --prefix "$temp/tui-kernel"
bundle=$(find "$temp/tui-kernel/agentcore" -mindepth 1 -maxdepth 1 -type d | head -n 1)
test -n "$bundle"
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); print("AgentCore", m["version"], "ABI revision", m["contract"]["binary_abi_revision"], "for", m["target"]["id"])' "$bundle/manifest.json"
echo "::endgroup::"

echo "::group::Build this tree's launcher"
zig build dev
echo "::endgroup::"

echo "::group::Put the repository's pinned ripgrep on PATH"
rg_arch=${target%%-*}
rg_os=${target#*-}
rg_os=${rg_os%%-*}
python3 scripts/stage_ripgrep_binary.py "$rg_arch" "$rg_os" "$temp/tui-kernel-rg"
export PATH="$temp/tui-kernel-rg:$PATH"
rg --version
echo "::endgroup::"

export METASK_AGENTCORE_BUNDLE_DIR="$bundle"
export TTY_SKIP_MODEL=1
cd apps/cli/tui-rs
status=0

echo "::group::The launcher hands over to the Rust TUI and a session answers"
log="$temp/tui-kernel-smoke.log"
if METACODES_TEST_CLI_BIN="$root/zig-out/bin/metacodes-debug" cargo test --locked --features kernel --test launcher_smoke -- --ignored --exact "$smoke" 2>&1 | tee "$log"; then
  grep -q "^test $smoke \.\.\. ok$" "$log" || { echo "the launcher smoke $smoke did not run" >&2; status=1; }
else
  status=1
fi
echo "::endgroup::"

echo "::group::Rust TUI tests on this tree's kernel"
cargo test --locked --no-fail-fast --features kernel || status=1
echo "::endgroup::"

exit "$status"
