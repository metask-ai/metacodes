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
