#!/usr/bin/env bash
set -euo pipefail

target=${1:?usage: ci_sdk_bindings.sh <zig target> [all|abi-unit|agentcore-test|packages|rehearsal|packages-rehearsal]}
mode=${2:-all}
case "$mode" in
  all|abi-unit|agentcore-test|packages|rehearsal|packages-rehearsal) ;;
  *) echo "unknown mode: $mode (expected all, abi-unit, agentcore-test, packages, rehearsal, or packages-rehearsal)" >&2; exit 2 ;;
esac
case "$target:$mode" in
  *windows*:all) ;;
  *windows*:*) echo "mode $mode is not supported for Windows target $target" >&2; exit 2 ;;
esac
root=$(cd "$(dirname "$0")/.." && pwd)
temp_root=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
if command -v cygpath >/dev/null 2>&1; then temp_root=$(cygpath -u "$temp_root"); fi
temp=$(mktemp -d "$temp_root/sdk-bindings.XXXXXX")
trap 'rm -rf "$temp" || true' EXIT
cd "$root"

case "$target" in
  *windows*) ;;
  *)
    if ! command -v rg >/dev/null 2>&1; then
      echo "::group::Stage the vendored ripgrep"
      case "$target" in
        x86_64-*) rg_arch=x86_64 ;;
        aarch64-*) rg_arch=aarch64 ;;
        *) echo "no vendored ripgrep for $target" >&2; exit 1 ;;
      esac
      case "$target" in
        *-linux*) rg_os=linux ;;
        *-macos*) rg_os=macos ;;
        *) echo "no vendored ripgrep for $target" >&2; exit 1 ;;
      esac
      python3 scripts/stage_ripgrep_binary.py "$rg_arch" "$rg_os" "$temp/ripgrep"
      export PATH="$temp/ripgrep:$PATH"
      echo "::endgroup::"
    fi
    case "$mode" in
      all)
        echo "::group::AgentCore ABI tests"
        zig build agentcore:test -Dtarget="$target" -Doptimize=ReleaseSafe --test-timeout 5m --summary all
        echo "::endgroup::"
        ;;
      agentcore-test)
        echo "::group::AgentCore ABI tests"
        zig build agentcore:test -Dtarget="$target" -Doptimize=ReleaseSafe --test-timeout 5m --summary all
        echo "::endgroup::"
        exit 0
        ;;
      abi-unit)
        echo "::group::AgentCore ABI unit and symbol tests"
        zig build test:agentcore -Dtarget="$target" -Doptimize=ReleaseSafe --test-timeout 5m --summary all
        echo "::endgroup::"
        exit 0
        ;;
      packages)
        echo "::group::AgentCore ABI contract tests"
        zig build agentcore:abi-contract -Dtarget="$target" -Doptimize=ReleaseSafe --test-timeout 5m --summary all
        echo "::endgroup::"
        ;;
      rehearsal|packages-rehearsal) ;;
    esac
    ;;
esac

if [ "$mode" = all ] || [ "$mode" = packages ] || [ "$mode" = packages-rehearsal ]; then
  echo "::group::Build the AgentCore bundle"
  zig build agentcore:bundle -Dtarget="$target" -Doptimize=ReleaseSafe --prefix "$temp/sdk"
  bundle=$(ls -d "$temp"/sdk/agentcore/*/ | head -n 1)
  echo "::endgroup::"

  case "$target" in
    *windows*)
      echo "::group::Node-API headers"
      npm install --no-save --prefix "$temp/node-api-headers" node-api-headers@1.9.0
      export NODE_INCLUDE_DIR="$temp/node-api-headers/node_modules/node-api-headers/include"
      echo "::endgroup::"
      ;;
    *)
      lib=$(python3 -c 'import json,os,sys; b=sys.argv[1]; print(os.path.join(b, json.load(open(os.path.join(b, "manifest.json")))["shared_library"]["path"]))' "$bundle")
      if [ "${GITHUB_ACTIONS:-}" = true ]; then
        echo "::group::Install bubblewrap for the sandboxed Write test"
        bash scripts/ci/install-bubblewrap.sh
        echo "::endgroup::"
      fi

      echo "::group::Python package end-to-end suite"
      METACODES_PY_SDK_REQUIRE_LIB=1 METACODES_AGENTCORE_LIB="$lib" python3 -m unittest discover -s sdk/python/tests -v
      echo "::endgroup::"

      echo "::group::Python wheel installs and passes the suite from site-packages"
      python3 sdk/python/build_wheel.py --bundle "$bundle" --out "$temp/wheels"
      scripts/ci_python_wheel.sh "$temp/wheels"
      echo "::endgroup::"
      ;;
  esac

  echo "::group::Node addon builds against this Node's headers"
  node --version
  node sdk/node/scripts/build.js --bundle "$bundle"
  echo "::endgroup::"

  echo "::group::Node package end-to-end suite"
  METACODES_NODE_SDK_REQUIRE_LIB=1 node --test sdk/node/test/metacodes.test.js
  echo "::endgroup::"
fi

if [ "$mode" = all ] || [ "$mode" = rehearsal ] || [ "$mode" = packages-rehearsal ]; then
  case "$target" in
    *windows*) ;;
    *)
      echo "::group::Rehearse a formal AgentCore release"
      python3 scripts/agentcore_release.py rehearse --target "$target" --work "$temp/rehearsal"
      echo "::endgroup::"
      ;;
  esac
fi
