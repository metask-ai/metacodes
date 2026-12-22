#!/bin/sh
set -eu
staticlib=0
if [ "${1:-}" = "--staticlib" ]; then
  staticlib=1
  shift
fi
if [ "$staticlib" -eq 1 ]; then
  if [ "$#" -ne 3 ]; then
    echo "usage: release-build.sh --staticlib <rust target> <zig target> <output dir>" >&2
    exit 2
  fi
  rust_target=$1
  zig_target=$2
  out=$3
  bundle=""
else
  if [ "$#" -ne 4 ]; then
    echo "usage: release-build.sh <rust target> <zig target> <AgentCore bundle dir> <output dir>" >&2
    exit 2
  fi
  rust_target=$1
  zig_target=$2
  bundle=$3
  out=$4
fi
crate=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "$crate/../../.." && pwd)
work=${METACODES_TUI_WORK:-$out/work}
mkdir -p "$out" "$work"
if [ "$staticlib" -eq 1 ]; then
  bundle="$work/agentcore-bindings"
  rm -rf "$bundle"
  mkdir -p "$bundle/bindings/rust/src"
  cp "$repo/sdk/rust/src/lib.rs" "$repo/sdk/rust/src/constraints.rs" "$repo/sdk/rust/src/raw.rs" "$bundle/bindings/rust/src/"
  sdk_version=$(tr -d '[:space:]' < "$repo/sdk/VERSION")
  printf '[package]\nname = "metask-agentcore-sys"\nversion = "%s"\n' "$sdk_version" > "$bundle/bindings/rust/Cargo.toml"
  export METASK_AGENTCORE_LINK=external
fi
export METASK_AGENTCORE_BUNDLE_DIR="$bundle"
export METACODES_TUI_RELEASE=1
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
cd "$crate"
if [ "$staticlib" -eq 1 ]; then
  case "$rust_target" in
    *windows-msvc*) lib_name=metacodes_tui.lib ;;
    *) lib_name=libmetacodes_tui.a ;;
  esac
  cargo rustc --lib --crate-type=staticlib --release --locked --features kernel --target "$rust_target" --target-dir "$work/target"
  cp "$work/target/$rust_target/release/$lib_name" "$out/$lib_name"
  case "$rust_target" in
    *-apple-darwin | *-linux-*)
      python3 "$crate/scripts/hide_archive_symbols.py" "$out/$lib_name" metacodes_tui_main rust_eh_personality
      ;;
  esac
  python3 "$crate/scripts/notices.py" --target "$rust_target" "$out/metacodes-tui-NOTICES.md"
  exit 0
fi
case "$rust_target" in
  *windows*) exe=metacodes-tui.exe ;;
  *) exe=metacodes-tui ;;
esac
cargo build --release --locked --features kernel --target "$rust_target" --target-dir "$work/target"
case "$rust_target" in
  *-linux-*)
    python3 - "$repo/scripts" "$zig_target" "$work/target/$rust_target/release/$exe" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
import check_binary_baseline as baseline

target = baseline.parse_target(sys.argv[2])
versions = baseline.elf_glibc_needs(Path(sys.argv[3]).read_bytes())
newest = versions[-1] if versions else None
if target.glibc_max is not None and newest is not None and newest > target.glibc_max:
    print(f"{sys.argv[3]} needs GLIBC_{baseline.show(newest)}, the release supports glibc {baseline.show(target.glibc_max)}", file=sys.stderr)
    sys.exit(1)
print(f"ok {sys.argv[3]} needs GLIBC_{baseline.show(newest) if newest else 'none'}")
PY
    ;;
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
