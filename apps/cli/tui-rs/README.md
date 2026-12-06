# metacodes-tui (Rust)

A full-screen terminal UI for metacodes, built on ratatui and crossterm. At this
stage it runs against a scripted fake kernel; the real AgentCore kernel is wired
in a later step.

## Module layout

| Module | Role |
|---|---|
| `src/main.rs` | Argument parsing; starts the run loop with a `FakeKernel` |
| `src/app/mod.rs` | `UiState`, `Event`, `Effect` and the pure `dispatch(state, event, now)` |
| `src/app/dialog.rs` | Permission and question dialogs: selection, keys, responses |
| `src/app/run.rs` | Run loop: terminal events, kernel messages, frame pacing, effects, exit |
| `src/kernel/mod.rs` | `Kernel` trait, `KernelMsg`, `SessionInfo`, run outcomes |
| `src/kernel/event.rs` | AgentCore ABI events, UI requests and UI responses (JSON codec) |
| `src/kernel/fake.rs` | `FakeKernel` and its line-based script format |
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

Snapshots live in `tests/snapshots/`. To accept changed snapshots, run
`INSTA_UPDATE=always cargo test --test render` and review the diff.

Process tests set `METACODES_TUI_TEST_MARKS=1`, which makes every frame carry
an `OSC 7717` mark with the frame number, kernel step count, size and phase;
tests wait on those marks instead of sleeping. Set `TUI_RS_EVIDENCE_DIR` to a
directory to keep the raw pty bytes of selected tests.

Third-party code is listed in `THIRD_PARTY.md`.
