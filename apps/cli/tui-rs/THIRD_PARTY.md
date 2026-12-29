# Third-party code

Files below were copied from the earlier Rust implementation of Metacode CLI
("metacode-rust"). That code is licensed under Apache-2.0; the license text and
NOTICE are kept in `third_party/metacode-rust/`. Several of these files are in
turn derived from OpenAI Codex (Apache-2.0), as recorded in that project.

Source version for every entry: metacode-rust 0.2.33 (top entry of its
`CHANGELOG.md`; the source tree is not under git, so there is no commit id).
Source paths are relative to the metacode-rust root.

| File here | Source | Changes |
|---|---|---|
| `src/text/wrapping.rs` | `metacode-rs/tui/src/wrapping.rs` | Import path of `push_owned_lines`; removed the `tracing::warn!` call in `map_owned_wrapped_line_to_range`; replaced `url::Url::parse` in `is_absolute_url_like` with a plain `scheme://host` split (no `url` dependency); tests: dropped `itertools` and `pretty_assertions`, join via `Vec` |
| `src/text/line_utils.rs` | `metacode-rs/tui/src/render/line_utils.rs` | None |
| `src/composer/textarea.rs` | `metacode-rs/tui/src/bottom_pane/textarea.rs` | Import paths (`key_hint`, `text_element`, `wrapping`); removed the `debug-logs` tracing call in the unhandled-key arm; `cursor_visual_row`, and Up/Down onto a soft-wrapped row stop before its last grapheme (`visual_row_end`); tests: removed the `rand`-based fuzz test and its helper, `pretty_assertions` replaced by `std` `assert_eq!` |
| `src/composer/paste_burst.rs` | `metacode-rs/tui/src/bottom_pane/paste_burst.rs` | Tests use `std` `assert_eq!` instead of `pretty_assertions` |
| `src/composer/key_hint.rs` | `metacode-rs/tui/src/key_hint.rs` | Only `has_ctrl_or_alt` and `is_altgr` kept |
| `src/composer/text_element.rs` | `metacode-rs/protocol/src/user_input.rs` | Only `TextElement` (fields and `new`) and `ByteRange` kept; serde/schemars derives and doc comments removed |

`src/composer/mod.rs` is new code; its paste-burst call sequence follows
`ChatComposer::handle_input_basic_with_time` in
`metacode-rs/tui/src/bottom_pane/chat_composer.rs`.

## In-repository sources

`agentcore-sys/build.rs` adapts the link step and `parse_link_config` /
`valid_name` of this repository's `sdk/rust/build.rs` (baseline `c6d3b991c`):
it reads the bundle root from `METASK_AGENTCORE_BUNDLE_DIR` only and, instead of
building the bundle's crate, includes the bundle's `bindings/rust/src` files at
build time. Nothing from the bundle is checked in here.

## crossterm

`third_party/crossterm/` is crossterm 0.29.0 from crates.io (MIT, license text
in `third_party/crossterm/LICENSE`), the `.crate` whose SHA-256 is
`d8b9f2e4c67f833b660cdb0a3523065869fb35570177239812ed4c905aeff87b` (the
checksum `Cargo.lock` recorded for it), upstream commit
`36d95b26a26e64b0f8c12edfe11f410a6d56a812`
(`third_party/crossterm/.cargo_vcs_info.json`). `Cargo.toml` puts it in place
of the registry crate with `[patch.crates-io]`, so ratatui uses it too. The
files are those of the 0.29.0 `.crate` with line endings normalized to LF
(upstream ships most of them with CRLF), less the upstream repository files
`.github/`, `.gitignore`, `.travis.yml`, `docs/`, `README.md`, `CHANGELOG.md`
and `examples/README.md`, plus these patches:

- `src/event/sys/unix/parse.rs`, `parse_csi_special_key_code`: a sequence
  `CSI 27 ; <modifiers> ; <code> ~` (xterm modifyOtherKeys, and tmux's
  default `extended-keys-format`) is parsed as the CSI u sequence
  `CSI <code> ; <modifiers> u`, so Shift+Enter (`CSI 27;2;13~`) and Ctrl+letter
  (`CSI 27;5;99~`) become key events; crossterm 0.29.0 rejects it and drops
  the bytes. Three lines, before `let mut split`.
- `src/event/source/windows.rs` and `Cargo.toml` (#1561): `try_read` reads
  each console input record with `ReadConsoleInputW` itself and drops a record
  whose `EventType` is not one of the five crossterm_winapi 0.9.1 knows, instead
  of calling `Console::read_single_input_event`, whose
  `From<INPUT_RECORD> for InputRecord` panics on any other type. The `winapi`
  dependency enables `consoleapi`, `wincon` and `impl-default` for it. The
  test `unknown_input_record_type_is_skipped` in that file writes an
  `EventType` 0 record and a key press to the console input buffer.
- `src/event/source/unix/mio.rs` (`Parser`, `try_read`,
  `release_held_escape`), `src/event/source.rs`, `src/event/read.rs` and
  `src/event.rs`: a read that ends in a lone ESC no longer yields the Esc key
  at once. The parser holds the ESC for up to 100 ms (`LONE_ESC_WAIT`). If the
  next read starts with `[` or `O` within that time, it continues the ESC as a
  CSI or SS3 sequence, so `ESC` and `[A` read apart are still the Up key; any
  other byte (Enter, a letter, Backspace, another ESC) first yields the held
  ESC as Esc, so a quick Esc then Enter or `y` is never read as Alt+Enter or
  Alt+y. ESC and a letter in one read stay Alt with that letter, as upstream.
  When the wait has run out, the source first asks `FIONREAD` whether bytes
  have already arrived: if so it reads them and a `[` or `O` still continues
  the sequence, so a reader thread scheduled late does not split a key that
  came in time; if not, the ESC is yielded as Esc and joins nothing read
  later. End of input yields it as well. The new public function
  `crossterm::event::release_held_escape` (a no-op `EventSource` default,
  implemented by this source) yields a held ESC as Esc at once and tells
  whether there was one; the TUI's input thread calls it before it lends the
  terminal (Ctrl+G editor, Ctrl+Z) and reads that Esc only when there was one,
  so nothing typed after the terminal comes back joins it. While an ESC is
  held, the source reads again only when `FIONREAD` reports waiting bytes and
  otherwise goes back to poll, because the terminal fd is blocking. crossterm
  0.29.0 yields Esc whenever a read ends right after the ESC of a sequence,
  which ended Ctrl+R search and closed the transcript viewer and typed the
  rest of the sequence into the prompt. The tests in `mio.rs` cover the parser
  and the source; the split-key tests in `tests/terminal_e2e.rs` cover the TUI
  end to end.
- `src/event/sys/windows/parse.rs`, `parse_key_event_record`: an Alt code,
  a `VK_MENU` release whose `uChar` holds a character, is reported as a
  press of that character. ConPTY delivers a character that is not on the
  keyboard layout, such as ★, typed or pasted, only this way: an Alt press
  without a character, then this release, and no press of the character.
  crossterm 0.29.0 reports it as `KeyEventKind::Release`, though the comment
  above that code says the release is kept as an exception to ignoring
  releases; the TUI ignores every release, so the character was lost. A plain
  Alt press or release (`uChar` 0) still yields no event. The tests
  `alt_code_release_is_a_press_of_its_character` and
  `alt_code_plain_alt_press_and_release_stay_no_event` in that file cover
  both, and `tests/single_screen.rs` (`check3_draft_and_cursor_survive_resize`,
  which pastes a ★) covers the TUI end to end.
- `src/event/sys/unix/parse.rs`, `parse_event`: the byte `0x08` read on its
  own is reported as Backspace with Control (and `ESC 0x08` as Backspace with
  Control and Alt), not as Ctrl+H. xterm, VTE, kitty, Ghostty, Windows
  Terminal and tmux send Ctrl+Backspace as that byte, the Kitty keyboard
  protocol included, and crossterm 0.29.0 reports it as `Char('h')` with
  Control, so the TUI deleted one character for it instead of a word. Ctrl+H
  sent as `CSI 104;5u` or `CSI 27;5;104~` still parses as `Char('h')` with
  Control. Where the tty's erase character is `^H`, the byte is the Backspace
  key itself; the TUI, not this patch, then takes Control off
  (`term::input::erase_key`). The test `test_parse_bs_byte_as_ctrl_backspace`
  in that file covers the parser, and `tests/input_e2e.rs`
  (`ctrl_backspace_sent_as_bs_deletes_a_word_when_backspace_sends_del`,
  `bs_is_a_plain_backspace_when_the_terminal_erases_with_it`) and
  `csi_u_key_matrix_and_capslock_numlock_bits_work_in_pty` in
  `tests/terminal_e2e.rs` cover the TUI end to end.
- `src/event/source/unix/mio.rs` and `src/event/source/unix/tty.rs` (`Parser`,
  `try_read`, #1791): when a terminal drops the bracketed-paste closing marker
  `ESC[201~`, crossterm 0.29.0 keeps buffering every subsequent byte forever
  (including Ctrl+C). The Unix parsers now track `paste_last_byte` while inside
  `ESC[200~...`: after 3 s of input silence (`PASTE_IDLE_WAIT`, reset per
  received byte so active chunked pastes are preserved; `mio.rs` first checks
  `FIONREAD` so an already-arrived `ESC[201~` completes normally), the buffered
  body is flushed as `Event::Paste` and normal key parsing resumes. While a
  paste is open, `Ctrl+C` (`0x03`, Kitty `ESC[99;5u` / `ESC[99;5:1u`, and
  modifyOtherKeys `ESC[27;5;99~`) breaks out immediately by flushing any
  preceding paste body as `Event::Paste` and emitting `Event::Key(Ctrl+C)`, and
  a nested `ESC[200~` flushes the prior unterminated body and begins a fresh
  paste. If a delayed paste remainder arrives after the 3 s timeout as a chunk
  (multi-byte, containing a newline, or with more input waiting),
  `after_paste_timeout` re-enters paste state until `ESC[201~` (including a
  split `ESC[201~` or tails exceeding 1024 bytes across multiple reads) or
  another 3 s idle, while a single manual keystroke returns to normal input.
  The bracketed-paste tests in `mio.rs` cover the parser and source;
  `unterminated_bracketed_paste_flushes_after_idle_and_allows_typing_enter_and_ctrl_c`,
  `ctrl_c_breaks_out_of_unterminated_bracketed_paste_immediately_in_pty`,
  `late_paste_tail_with_newline_and_end_marker_after_timeout_does_not_submit_in_pty`,
  and
  `late_paste_tail_over_1024_bytes_chunked_and_split_end_marker_does_not_submit_in_pty`
  in `tests/terminal_e2e.rs` cover the TUI end to end.

Drop the directory and the `[patch.crates-io]` entry when an upgrade to a
crossterm that parses this form on its own and no longer panics on an unknown
input record type, that waits for the rest of a sequence after a lone ESC,
that reports an Alt code as a press of its character, that reports a
lone `0x08` as Ctrl+Backspace, and that recovers from an unterminated bracketed
paste, lands; `tests/single_screen.rs` (`check5_*`),
`unknown_input_record_type_is_skipped`, the `alt_code_*` tests,
`test_parse_bs_byte_as_ctrl_backspace`, and the split-arrow and
unterminated-bracketed-paste tests in `tests/terminal_e2e.rs` show whether it
does.
