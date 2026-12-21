#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: first-frame.sh <metacodes-tui to start>" >&2
  exit 2
fi
tui=$1
if [ ! -f "$tui" ]; then
  echo "first-frame.sh: $tui is not a file" >&2
  exit 2
fi
name=the_installed_tui_draws_its_first_frame_and_exits
crate=$(cd "$(dirname "$0")/.." && pwd)
log=$(mktemp)
trap 'rm -f "$log"' EXIT
cd "$crate"
status=0
TTY_SKIP_MODEL=1 METACODES_TUI_INSTALLED="$tui" cargo test --locked --test installed_first_frame -- --exact "$name" 2>&1 | tee "$log" || status=$?
if [ "$status" -ne 0 ]; then
  echo "first-frame.sh: $tui did not draw its first frame and exit (cargo test exited with $status)" >&2
  exit "$status"
fi
if ! grep -q "^test $name \.\.\. ok" "$log"; then
  echo "first-frame.sh: the test $name did not run" >&2
  exit 1
fi
