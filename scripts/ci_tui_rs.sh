#!/usr/bin/env bash
set -euo pipefail

target=${1:?usage: ci_tui_rs.sh <zig target>}
root=$(cd "$(dirname "$0")/.." && pwd)
temp=${RUNNER_TEMP:-$(mktemp -d)}
crate="$root/apps/cli/tui-rs"
cd "$crate"
export TTY_SKIP_MODEL=1
status=0

run() {
  local title=$1
  shift
  echo "::group::$title"
  if ! "$@"; then
    echo "::error::$title failed"
    status=1
  fi
  echo "::endgroup::"
}

case "$target" in
  *-windows-*)
    exe=.exe
    windows_tests=(--test windows_paths --test windows_home --test windows_newline --test windows_conhost --test windows_suggestion_git)
    run "Clippy" cargo clippy --locked --lib --bins -- -D warnings
    run "Clippy (tests)" cargo clippy --locked --profile test --lib --bins "${windows_tests[@]}" --test installed_first_frame -- -D warnings
    run "Tests" cargo test --locked --no-fail-fast --lib --bins "${windows_tests[@]}"
    run "Tests (crossterm console input)" cargo test --locked --manifest-path third_party/crossterm/Cargo.toml --lib unknown_input_record
    run "Tests (crossterm key parser)" cargo test --locked --manifest-path third_party/crossterm/Cargo.toml --lib surrogate
    run "Tests (crossterm alt codes)" cargo test --locked --manifest-path third_party/crossterm/Cargo.toml --lib alt_code
    ;;
  *)
    exe=
    if [ -z "${METASK_AGENTCORE_BUNDLE_DIR:-}" ]; then
      echo "ci_tui_rs.sh: METASK_AGENTCORE_BUNDLE_DIR names the AgentCore bundle apps/cli/tui-rs/agentcore-lock/$target.json pins" >&2
      exit 2
    fi
    run "Format" cargo fmt --check
    run "Clippy" cargo clippy --locked --all-targets -- -D warnings
    run "Clippy (kernel)" cargo clippy --locked --all-targets --features kernel -- -D warnings
    run "Tests" cargo test --locked --no-fail-fast
    run "Tests (kernel)" cargo test --locked --no-fail-fast --features kernel
    run "Tests (crossterm event parser)" cargo test --locked --no-fail-fast --manifest-path third_party/crossterm/Cargo.toml --lib event::
    ;;
esac

built="${CARGO_TARGET_DIR:-$crate/target}/debug/metacodes-tui$exe"
installed="$temp/tui-rs-installed/metacodes-tui$exe"
if [ -f "$built" ]; then
  mkdir -p "$(dirname "$installed")"
  cp "$built" "$installed"
  run "The built TUI draws its first frame" scripts/first-frame.sh "$installed"
else
  echo "ci_tui_rs.sh: no $built to start" >&2
  status=1
fi

exit "$status"
