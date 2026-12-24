#!/usr/bin/env bash
set -euo pipefail

target=${1:?usage: ci_tui_kernel.sh <zig target>}
root=$(cd "$(dirname "$0")/.." && pwd)
temp=${RUNNER_TEMP:-$(mktemp -d)}
smoke=the_launcher_hands_over_to_the_tui_and_a_session_answers
cd "$root"

case "$target" in
  *-windows-*) windows=1 ;;
  *) windows=0 ;;
esac
python=python3
command -v "$python" >/dev/null 2>&1 || python=python

native_path() {
  if [ "$windows" = 1 ]; then cygpath -w "$1"; else printf '%s\n' "$1"; fi
}
if [ "$windows" = 1 ]; then temp=$(cygpath -u "$temp"); fi

echo "::group::Build this tree's AgentCore bundle and link its Rust crate"
zig build agentcore:rust -Dtarget="$target" -Doptimize=ReleaseSafe --prefix "$(native_path "$temp/tui-kernel")"
bundle=$(find "$temp/tui-kernel/agentcore" -mindepth 1 -maxdepth 1 -type d | head -n 1)
test -n "$bundle"
"$python" -c 'import json,sys; m=json.load(open(sys.argv[1])); print("AgentCore", m["version"], "ABI revision", m["contract"]["binary_abi_revision"], "for", m["target"]["id"])' "$(native_path "$bundle/manifest.json")"
echo "::endgroup::"

echo "::group::Build session_peer, the second application kernel_share runs beside the TUI"
zig build session-peer -Dtarget="$target" -Doptimize=ReleaseSafe --prefix "$(native_path "$temp/tui-kernel-peer")"
peer="$temp/tui-kernel-peer/bin/session_peer"
if [ "$windows" = 1 ]; then peer="$peer.exe"; fi
if [ ! -f "$peer" ]; then
  echo "::error::zig build session-peer left no $peer"
  exit 1
fi
export METACODES_SESSION_PEER
METACODES_SESSION_PEER=$(native_path "$peer")
echo "::endgroup::"

echo "::group::Put the bundle's ripgrep on PATH"
export PATH="$bundle/bin:$PATH"
rg --version
echo "::endgroup::"

export METASK_AGENTCORE_BUNDLE_DIR
METASK_AGENTCORE_BUNDLE_DIR=$(native_path "$bundle")
export TTY_SKIP_MODEL=1
skips="$temp/tui-kernel-skips.log"
: > "$skips"
export METACODES_TUI_SKIP_LOG
METACODES_TUI_SKIP_LOG=$(native_path "$skips")
status=0

if [ "$windows" = 1 ]; then
  echo "The launcher smoke drives a Unix pseudo terminal; CLI PTY (Windows) covers the Windows start."
else
  echo "::group::Build this tree's launcher"
  zig build dev
  echo "::endgroup::"

  echo "::group::The launcher hands over to the Rust TUI and a session answers"
  log="$temp/tui-kernel-smoke.log"
  if (cd apps/cli/tui-rs && METACODES_TEST_CLI_BIN="$root/zig-out/bin/metacodes-debug" cargo test --locked --features kernel --test launcher_smoke -- --ignored --exact "$smoke") 2>&1 | tee "$log"; then
    grep -q "^test $smoke \.\.\. ok$" "$log" || { echo "the launcher smoke $smoke did not run" >&2; status=1; }
  else
    status=1
  fi
  echo "::endgroup::"
fi

echo "::group::Rust TUI tests on this tree's kernel"
(cd apps/cli/tui-rs && cargo test --locked --no-fail-fast --features kernel) || status=1
echo "::endgroup::"

echo "::group::Tests this tree's kernel skipped"
if [ -s "$skips" ]; then cut -f1,3 "$skips" | sort | uniq -c; else echo "none"; fi
echo "::endgroup::"
if grep -v $'^environment\t' "$skips" >&2; then
  echo "::error::this tree's kernel skipped the tests above for its ABI revision or version; they must run here"
  status=1
fi

exit "$status"
