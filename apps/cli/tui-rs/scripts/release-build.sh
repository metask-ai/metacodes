#!/bin/sh
set -eu
if [ "$#" -ne 4 ]; then
  echo "usage: release-build.sh <rust target> <zig target> <AgentCore bundle dir> <output dir>" >&2
  exit 2
fi
rust_target=$1
zig_target=$2
bundle=$3
out=$4
crate=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$crate/../../.." && pwd)
work=${METACODES_TUI_WORK:-$out/work}
mkdir -p "$out" "$work"
export METASK_AGENTCORE_BUNDLE_DIR="$bundle"
case "$rust_target" in
  *-linux-* | *-windows-gnu*)
    target_env=$(printf '%s' "$rust_target" | tr 'a-z-' 'A-Z_')
    export "CARGO_TARGET_${target_env}_LINKER=$crate/scripts/cross/zig-cc"
    export "CARGO_TARGET_${target_env}_AR=$crate/scripts/cross/zig-ar"
    export METACODES_TUI_ZIG_TARGET="$zig_target"
    PATH="$crate/scripts/cross:$PATH"
    ;;
  *-apple-darwin)
    MACOSX_DEPLOYMENT_TARGET=${zig_target#*-macos.}
    export MACOSX_DEPLOYMENT_TARGET
    ;;
esac
case "$rust_target" in
  *windows*) exe=metacodes-tui.exe ;;
  *) exe=metacodes-tui ;;
esac
cd "$crate"
cargo build --release --locked --features kernel --target "$rust_target" --target-dir "$work/target"
CARGO_PROFILE_RELEASE_STRIP=none cargo build --release --locked --features kernel --target "$rust_target" --target-dir "$work/target-symbols"
case "$rust_target" in
  *-linux-*) python3 "$repo/scripts/check_binary_baseline.py" --target "$zig_target" "$work/target-symbols/$rust_target/release/$exe" ;;
  *-apple-darwin)
    minos=$(otool -l "$work/target/$rust_target/release/$exe" | awk '/LC_BUILD_VERSION/ { found = 1 } found && $1 == "minos" { print $2; exit }')
    if [ "$minos" != "$MACOSX_DEPLOYMENT_TARGET" ]; then
      echo "$exe needs macOS $minos, the release supports $MACOSX_DEPLOYMENT_TARGET" >&2
      exit 1
    fi
    ;;
esac
cp "$work/target/$rust_target/release/$exe" "$out/$exe"
python3 "$crate/scripts/notices.py" --target "$rust_target" "$out/metacodes-tui-NOTICES.md"
