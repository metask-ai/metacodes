#!/usr/bin/env bash
set -euo pipefail

dist=${1:?usage: ci_python_wheel.sh <directory with one wheel> [unittest discover options]}
shift
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/python-wheel.XXXXXX")
trap 'rm -rf "$work"' EXIT

fail() {
  echo "::error::ci_python_wheel.sh: $1 ($(python3 --version 2>&1), $(uname -sm))" >&2
  exit 1
}

python="$work/venv/bin/python"
if python3 -m venv "$work/venv"; then
  pip=("$python" -m pip)
elif python3 -m venv --clear --without-pip "$work/venv"; then
  echo "python3 has no ensurepip; installing the wheel with its own pip"
  pip=(python3 -m pip --python "$python")
else
  fail "python3 cannot create a virtual environment; install its venv module"
fi
"${pip[@]}" install --no-index "$dist"/metacodes-*.whl || fail "the wheel in $dist does not install"
mkdir "$work/home"
cd "$work"
env -u METACODES_AGENTCORE_LIB -u METACODES_AGENTCORE_SDK -u METACODES_SANDBOX_HELPER \
  HOME="$work/home" METACODES_HOME="$work/home/.metacodes" PYTHONDONTWRITEBYTECODE=1 METACODES_PY_SDK_REQUIRE_LIB=1 METACODES_PY_SDK_TEST_INSTALLED=1 \
  "$python" -m unittest discover -s "$root/sdk/python/tests" -v "$@"
