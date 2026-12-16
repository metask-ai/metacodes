#!/usr/bin/env bash
set -euo pipefail

target=${1:?usage: ci_sdk_bindings.sh <zig target>}
root=$(cd "$(dirname "$0")/.." && pwd)
temp=${RUNNER_TEMP:-$(mktemp -d)}
cd "$root"

case "$target" in
  *windows*) ;;
  *)
    echo "::group::AgentCore ABI tests"
    zig build agentcore:test -Dtarget="$target" -Doptimize=ReleaseSafe --test-timeout 5m --summary all
    echo "::endgroup::"
    ;;
esac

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
    echo "::group::Python package end-to-end suite"
    METACODES_PY_SDK_REQUIRE_LIB=1 METACODES_AGENTCORE_LIB="$lib" python3 -m unittest discover -s sdk/python/tests -v
    echo "::endgroup::"

    echo "::group::Python wheel installs and passes the suite from site-packages"
    python3 sdk/python/build_wheel.py --bundle "$bundle" --out "$temp/wheels"
    python3 -m venv "$temp/venv"
    "$temp/venv/bin/python" -m pip install --no-index "$temp"/wheels/*.whl
    mkdir -p "$temp/empty-home"
    (cd "$temp" && HOME="$temp/empty-home" METACODES_PY_SDK_REQUIRE_LIB=1 METACODES_PY_SDK_TEST_INSTALLED=1 \
      "$temp/venv/bin/python" -m unittest discover -s "$root/sdk/python/tests" -v)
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

case "$target" in
  *windows*) ;;
  *)
    echo "::group::Rehearse a formal AgentCore release"
    python3 scripts/agentcore_release.py rehearse --target "$target" --work "$temp/rehearsal"
    echo "::endgroup::"
    ;;
esac
