# metacodes-tui (Rust)

The default terminal interface of metacodes, built on ratatui and crossterm.
An interactive `metacodes` hands the terminal to the `metacodes-tui` beside
it, with the same arguments ([doc/API.md](../../../doc/API.md#cli-surface)).
Built with the `kernel` feature it runs the AgentCore kernel in-process
through its C ABI; without it, it only runs against a scripted fake kernel.

## Module layout

| Module | Role |
|---|---|
| `src/main.rs` | Argument parsing, the refusals of what it does not take, and the start of a `RealKernel` (feature `kernel`) or `FakeKernel` |
| `src/app/mod.rs` | `UiState`, `Event`, `Effect` and the pure `dispatch(state, event, now)` |
| `src/app/run.rs` | Run loop: terminal events, kernel messages, frame pacing, effects, exit; picks line mode when stdin is no terminal, `TERM=dumb` or the full screen cannot start |
| `src/app/lines.rs` | Line mode: a `> ` prompt read a line at a time, plain output |
| `src/app/answer_queue.rs` | `METACODES_ANSWERS` answers for permission requests and questions in line mode |
| `src/app/dialog.rs` | Permission and question dialogs: selection, keys, responses |
| `src/app/` (other files) | Login, model picker, sessions, skills, agents, Teamwork, feedback, goal, settings and the other dialogs and flows |
| `src/commands/` | Slash commands; `REGISTRY` in `src/commands/mod.rs` lists them all |
| `src/composer/` | Multi-line input editor, completion, history, paste-burst detection |
| `src/kernel/mod.rs` | `Kernel` trait, `KernelMsg`, `SessionInfo`, state root and install lookup |
| `src/kernel/event.rs` | AgentCore ABI events, UI requests and UI responses (JSON codec) |
| `src/kernel/fake.rs` | `FakeKernel` and its line-based script format |
| `src/kernel/real.rs` | `RealKernel` (feature `kernel`): Runtime and Session lifetimes, callbacks into the run loop, runs, abort, resume |
| `src/route/` | Provider route at start: flags, environment, `config.json`, stored credentials |
| `src/transcript/` | Transcript cells, tool cards, per-width layout |
| `src/view/` | Pure rendering of a `UiState` into a ratatui frame; dialogs; theme |
| `src/term/` | Terminal setup and restore, keyboard protocol, input, clipboard, Windows console, the newline key the launcher handed over (`newline.rs`) |
| `src/text/` | Display width, wrapping, Markdown |
| `src/l10n.rs`, `l10n/*.json`, `build/l10n.rs` | The interface's texts by language and the language of this start |
| `agentcore-sys/` | Build-time shim over an AgentCore bundle's `bindings/rust` sources; links the bundle's static library |

State changes only in `dispatch`; rendering only reads `UiState`. Side effects
(kernel calls, redraws, quitting) are returned as `Effect` values and executed
by the run loop.

## Texts

`l10n/en.json` holds the English and `l10n/zh-CN.json` the Chinese. The build
turns each key into a function: `"permission.allow_in_project"` with a `{tool}`
in its text is `l10n::permission_allow_in_project(&tool)`. A text that counts
is a pair of `one` and `other` in English and takes `n`; Chinese has one form.
A key without Chinese is shown in English. A constant table names
`l10n::english::MODE_AUTO_RULES` and the screen shows `l10n::here(text)`.
`zig build test:tui-l10n` compares
the two tables and counts the texts still written in the files it lists.

Most texts are not in the tables yet, so the language stays out of the user
documentation. The full screen takes it from `METACODES_LANG`, then from
`language` in `config.json`; line mode, the logs and everything the model reads
stay English. `tests/kernel_l10n.rs` holds one conversation in each language and
compares every byte the model was sent.

## Arguments

`metacodes-tui --help` prints the flags it takes. They are the `metacodes`
flags of the same names: `--provider`, `--channel`, `--offer`,
`--preset`, `--model`, `--base-url`, `--api-key`, `--reasoning-effort`,
`--temperature`, `--top-p`, `--max-tokens`, `--openai-protocol`,
`--auth-precedence`, `--permission`, `--settings`,
`--allowedTools`, `--disallowedTools`, `--add-dir`, `--state-dir`,
`--resume`, the stall-gate and preview switches, `--no-theme`, `--verbose`
and `--version`. A flag without its value, or with a bad one, exits 2 with
`error: ... (use --help to list supported flags)`.

Any other argument exits 2 with `error: unknown flag '<argument>' (use
--help to list supported flags)`, and so does an argument that is not UTF-8.
`METACODES_API_KEY_FD`, `METACODES_RECORD_DIR` and
`METACODES_LONG_HORIZON_ARM` exit 2 when set, even to an empty value, with
`error: an interactive session does not read <name>; unset it, or pass
-p/--print to run headless`: only a headless run reads them. The TUI starts
nothing else in either case. `METACODES_OPENAI_PROTOCOL` and
`METACODES_AUTH_PRECEDENCE` are read here and apply when their flag is not
given, as in `metacodes -p`.

The state root is `--state-dir`, else `METACODES_HOME`, else the one the
install's `etc/metacodes/install.json` records, else `~/.metacodes`. The
route and its credential come from the flags, the provider environment
variables, `config.json` and the stored logins, by the rules `metacodes -p`
follows ([doc/LOCAL_CONFIG.md](../../../doc/LOCAL_CONFIG.md)).

On Windows the home directory is `HOME` when it is a drive path (`X:\...` or
`X:/...`), a UNC path, or an MSYS path (`/c/home/name`, `/cygdrive/c/...`),
which is translated to `C:\home\name`. Any other `HOME` (for example
`/home/a` or a relative path) falls back to `USERPROFILE`. When there is no
`USERPROFILE`, `HOMEDRIVE` and `HOMEPATH` are joined instead; if that does not
give an absolute Windows path, the state root cannot be resolved and the TUI
stops with an error rather than using a guessed directory. Unix paths are used
as they are.

A `HOME` that resolves differently from earlier builds moves the state
directory: the login and sessions kept under the old directory are not found
under the new one.

The launcher says which key inserts a newline in this terminal in
`METACODES_TUI_NEWLINE`: `shift-enter`, `ctrl-j` or `backslash`, then
optionally `:` and why Shift+Enter is not the key yet (`setup-available`,
`restart-terminal`, `vscode-remote`, `tmux`). The TUI reads the variable and
removes it from its environment, so no child process inherits it. The footer,
the shortcut list and the `Newline:` line of `/doctor` name that key, and
until the first message a line above the input box names it with the reason.
From then on the key only moves to Shift+Enter: when the keyboard protocol is
on outside tmux, once a Shift+Enter key arrives, or from the start on Windows
when `WT_SESSION` is set outside VS Code and SSH. After `/terminal-setup`
changes something, the TUI asks `metacodes terminal-setup --newline-state`
for the state again. Without the variable the key is `\` then Enter and the
line above the box is not shown.

When stdin is not a terminal, `TERM` is `dumb`, or the full screen cannot start
(a Windows console without VT processing, for example), the TUI draws nothing
and reads a line at a time. Permission requests and questions are then refused,
unless `METACODES_ANSWERS` names a file of answers, one per line, which they
take in order.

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
zig build agentcore:archive -Dtarget=aarch64-macos -Doptimize=ReleaseSafe --prefix zig-out/tui-rs-kernel
export METASK_AGENTCORE_BUNDLE_DIR="$(find "$PWD/zig-out/tui-rs-kernel/agentcore" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
cd apps/cli/tui-rs
cargo run --features kernel -- --state-dir /absolute/state/dir
```

Without the feature the crate builds and tests without any bundle.
`scripts/release-build.sh` builds the release executable for a target.
`scripts/first-frame.sh <metacodes-tui>` starts the given executable in a
pseudo terminal with a fake kernel, waits for its first frame and exits it
with `exit`; the release job runs it on the installed executable, and the
`TUI (Rust, …)` jobs of `ci.yml` on the one `cargo test` built.

### Fake script format

One step per line; `#` starts a comment line. Text arguments accept `\n`,
`\t`, `\s` and `\\` escapes.

| Line | Effect |
|---|---|
| `pace manual\|instant\|auto <ms>` | Default pace for the script |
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
| `sharing` | The kernel supports shared sessions (occupancy, handover, sync) |
| `held-session <id> <product> <text>` | A saved session that `<product>` holds |
| `exit-unsaved` | Leaving finds the last turn missing from the shared folder |
| `notice <text>` / `stderr <text>` / `event <json>` / `panic` / `callback-panic` | Test hooks |

`src/kernel/fake.rs` has the full list.

## Tests

```sh
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
cargo clippy --all-targets --features kernel -- -D warnings
cargo test --features kernel
```

The default tests run the real binary or the library against a `FakeKernel`.
`tests/consolidated_unit_suite.rs` includes `tests/consolidated/dispatch.rs`,
which drives `dispatch` directly. `render.rs` takes `TestBackend` and insta
snapshots, `cli_args.rs`, `zig_interface.rs` and `line_mode.rs` start the binary,
and `e2e.rs`, `single_screen.rs` and the other pty tests drive it in a
pseudo-terminal parsed with vt100. Tests gated by the `kernel` feature need
`METASK_AGENTCORE_BUNDLE_DIR` and run a `RealKernel` against a loopback mock
provider (`tests/kernel_support/`). Runtime settings are process-wide, so the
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
