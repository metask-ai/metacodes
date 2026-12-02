#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 && $# -ne 3 ]] || [[ $# -eq 3 && $2 != --source ]]; then
  echo "usage: $0 <dest> [--source <git url or path>]" >&2
  exit 2
fi
dest=$1
upstream=https://github.com/Tencent/WorkBuddy-Bench.git
source=${3:-$upstream}

package_root=$(cd "$(dirname "$0")/../.." && pwd)
commit=$(PYTHONPATH="$package_root" python3 -c 'from bench.workbuddy import WORKBUDDY_PINNED_COMMIT as c; print(c)')

if [[ -e $dest ]] && [[ -n $(ls -A "$dest") ]]; then
  echo "error: $dest exists and is not empty" >&2
  exit 1
fi
mkdir -p "$dest"
dest=$(cd "$dest" && pwd)

git init -q "$dest"
git -C "$dest" remote add origin "$upstream"
for delay in 10 30 ""; do
  git -C "$dest" fetch -q --depth 1 "$source" "$commit" && break
  [[ -n $delay ]] || exit 1
  echo "git fetch failed; retrying in ${delay}s" >&2
  sleep "$delay"
done
git -C "$dest" checkout -q --detach FETCH_HEAD
if [[ $(git -C "$dest" rev-parse HEAD) != "$commit" ]]; then
  echo "error: fetched $(git -C "$dest" rev-parse HEAD), expected $commit" >&2
  exit 1
fi

PYTHONPATH="$package_root" python3 -m bench.workbuddy.install_overlay "$dest" >&2
uv sync --quiet --frozen --python 3.12 --project "$dest" >&2

echo "$dest"
