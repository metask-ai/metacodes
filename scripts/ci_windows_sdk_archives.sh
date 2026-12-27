#!/usr/bin/env bash
set -euo pipefail

dist=$(cygpath -u "${1:?usage: ci_windows_sdk_archives.sh <dist>}")
root=$(cd "$(dirname "$0")/.." && pwd)
temp=$(cygpath -u "${RUNNER_TEMP:-$(mktemp -d)}")/sdk-archives
mkdir -p "$temp/sdk" "$temp/node"
cd "$root"

echo "::group::Vendored TinyKG"
python scripts/verify_tinykg_binary.py
echo "::endgroup::"

echo "::group::Runner from the SDK archive"
python -m zipfile -e "$dist"/metask-agentcore-*.zip "$temp/sdk"
runner=("$temp"/sdk/*/bin/metacodes-runner.exe)
"${runner[0]}" doctor --strict
echo "::endgroup::"

echo "::group::Separate runner archive on the SDK archive"
bundle=("$temp"/sdk/*/)
addon=("$dist"/agentcore-runner-*.zip)
python scripts/agentcore_release.py check-runner --bundle "${bundle[0]}" --runner "${addon[0]}"
echo "::endgroup::"

echo "::group::Node package end-to-end suite"
node -p 'process.version + " " + process.arch'
tar -xzf "$dist"/metacodes-node-*.tgz -C "$temp/node"
mkdir -p sdk/node/prebuilds
cp -r "$temp"/node/package/prebuilds/. sdk/node/prebuilds/
METACODES_NODE_SDK_REQUIRE_LIB=1 node --test sdk/node/test/metacodes.test.js
echo "::endgroup::"

echo "::group::Python wheel end-to-end suite"
python -m venv "$temp/venv"
"$temp/venv/Scripts/python" -m pip install --no-index "$dist"/metacodes-*.whl
METACODES_PY_SDK_REQUIRE_LIB=1 METACODES_PY_SDK_TEST_INSTALLED=1 \
  "$temp/venv/Scripts/python" -m unittest discover -s sdk/python/tests -v
echo "::endgroup::"
