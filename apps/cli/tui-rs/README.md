# metacodes-tui (Rust)

A full-screen terminal UI for metacodes, built on ratatui and crossterm. It runs
against a scripted fake kernel by default, or against the real AgentCore kernel
through its C ABI (revision 31) when built with the `kernel` feature.

## Module layout

| Module | Role |
|---|---|
| `src/main.rs` | Argument parsing; starts the run loop with a `FakeKernel` or, with `--kernel`, a `RealKernel` |
| `src/app/mod.rs` | `UiState`, `Event`, `Effect` and the pure `dispatch(state, event, now)` |
| `src/app/dialog.rs` | Permission and question dialogs: selection, keys, responses |
| `src/app/run.rs` | Run loop: terminal events, kernel messages, frame pacing, effects, exit |
| `src/kernel/mod.rs` | `Kernel` trait, `KernelMsg`, `SessionInfo`, run outcomes |
| `src/kernel/event.rs` | AgentCore ABI events, UI requests and UI responses (JSON codec) |
| `src/kernel/fake.rs` | `FakeKernel` and its line-based script format |
| `src/kernel/real.rs` | `RealKernel` (feature `kernel`): Runtime and Session lifetimes, callbacks into the run loop, Runs on a 64 MiB stack thread, abort, submit, resume, `spawn_locked` |
| `agentcore-sys/` | Build-time shim over an AgentCore bundle's `bindings/rust` sources; links the bundle's static library |
| `src/transcript/` | Transcript cells, per-width layout cache, reading anchor and viewport |
| `src/composer/` | Multi-line input editor, paste-burst detection, key helpers |
| `src/commands/` | Slash command registry (`/clear`, `/cost`, `/exit`) |
| `src/view/` | Pure rendering of a `UiState` into a ratatui frame; dialogs; theme |
| `src/term/` | Terminal setup and restore: raw mode, alternate screen, keyboard protocol, panic hook |
| `src/text/` | Display-width helpers and wrapping |

State changes only in `dispatch`; rendering only reads `UiState`. Side effects
(kernel calls, redraws, quitting) are returned as `Effect` values and executed
by the run loop.

## Running

```sh
cargo run -- --demo
cargo run -- --fake-script path/to/script --pace auto:300
```

`--pace` is `manual` (default for a script file; F12 advances one step),
`instant`, or `auto:<ms>`. `--no-kitty` skips the keyboard protocol probe.

### Real kernel

Build an AgentCore bundle for the host target from the repository root, then
point `METASK_AGENTCORE_BUNDLE_DIR` at it:

```sh
zig build agentcore:rust -Dtarget=aarch64-macos -Doptimize=ReleaseSafe --prefix zig-out/tui-rs-kernel
export METASK_AGENTCORE_BUNDLE_DIR="$PWD/zig-out/tui-rs-kernel/agentcore/<bundle triple>"
cd apps/cli/tui-rs
cargo run --features kernel -- --kernel --base-url <endpoint> --model <model> --state-dir <dir>
```

`--provider anthropic|openai` (default `anthropic`), `--permission-mode <mode>`,
`--resume <session id>`; the credential comes from `METACODES_TUI_API_KEY`.
These flags are a stopgap until `/login` and `/model` are ported. The kernel
writes its state under `--state-dir` (or `METACODES_HOME`) and saves the
transcript there. Without the feature the crate builds and tests without any
bundle.

### Fake script format

One step per line; `#` starts a comment line. Text arguments accept `\n`,
`\t`, `\s` and `\\` escapes.

| Line | Effect |
|---|---|
| `pace manual\|instant\|auto:<ms>` | Default pace for the script |
| `user <text>` | Submits `<text>` as if typed |
| `await-input` | Waits for the user to submit input |
| `assistant <text>` | Starts a new reply segment with `<text>` |
| `stream <text>` | Appends to the current reply segment |
| `think <text>` | Thinking chunk |
| `tool <name> <input>` | Tool call starts |
| `result <text>` / `error <text>` | Tool result (success / failure) |
| `usage <in> <out>` | Token usage |
| `permission <tool> <args>` | Permission request (`permission-hard` marks it hard to undo) |
| `ask <json>` | Question request (`ask_question` array) |
| `end [completed\|aborted\|failed <msg>]` | Ends the run |
| `notice <text>` / `stderr <text>` / `event <json>` / `panic` | Test hooks |

## Tests

```sh
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
```

| File | Layer |
|---|---|
| `tests/dispatch.rs` | `dispatch` unit tests driven through a `FakeKernel` in manual pace |
| `tests/model.rs` | Transcript, codec and fake kernel tests |
| `tests/render.rs` | `TestBackend` + insta snapshots (80x24, 60x20, CJK, long lines, dialogs) |
| `tests/single_screen.rs` | Real binary in a pty, parsed with vt100; tmux cases run when tmux is installed |
| `tests/e2e.rs` | Full conversation in a pty: type, submit, stream, permission, exit |
| `tests/startup.rs` | Startup timing |
| `tests/kernel_turn.rs`, `kernel_permission.rs`, `kernel_abort.rs`, `kernel_resume.rs` | Feature `kernel`: `RealKernel` against a loopback mock Anthropic SSE server (`tests/kernel_support/`) |
| `tests/kernel_protections.rs` | Feature `kernel`: project rules and the run journal are on for a bound or resumed session and off for a new unbound one, and a Run takes the stall gate and journal constraints |
| `tests/kernel_e2e.rs` | Feature `kernel`: the real binary in a pty with `--kernel`: permission, interrupt, resume, `/clear` |

Kernel tests run with `cargo test --features kernel` and need
`METASK_AGENTCORE_BUNDLE_DIR`. Runtime settings are process-wide, so the
kernel tests of one binary share one state root.

Snapshots live in `tests/snapshots/`. To accept changed snapshots, run
`INSTA_UPDATE=always cargo test --test render` and review the diff.

Process tests set `METACODES_TUI_TEST_MARKS=1`, which makes every frame carry
an `OSC 7717` mark with the frame number, kernel step count, size and phase;
tests wait on those marks instead of sleeping. Set `TUI_RS_EVIDENCE_DIR` to a
directory to keep the raw pty bytes of selected tests.

Tests do not write the programs they run; `tests/common/runnable.rs` places
them. `script` links the path to the checked-in `tests/common/script.sh`,
which reads the commands beside the link (`<path>.body`), and `copy` has `cp`
copy a program. Linux refuses to start a file that any process has open for
writing (`ETXTBSY`), and a child that another test thread forks keeps a copy
of such a descriptor until it execs, so a script or a copy that one test
binary writes and then runs fails to start now and then (#1304).
`tests/runnable.rs` runs both while other threads fork.
`route::openrouter_listing::Fault` carries why a fetch failed (the spawn
error, the exit status); the picker shows only its `Failure`.

Third-party code is listed in `THIRD_PARTY.md`.
