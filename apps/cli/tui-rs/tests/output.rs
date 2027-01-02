mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use metacodes_tui::app::Event;
use metacodes_tui::app::run::Pending;
use metacodes_tui::app::run::frame_due;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::text::markdown;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::transcript::Logical;
use metacodes_tui::transcript::tool_card;
use metacodes_tui::view;
use metacodes_tui::view::color;
use metacodes_tui::view::color::ColorCapability;
use metacodes_tui::view::color::ColorEnv;
use metacodes_tui::view::color::WindowsConsole;
use metacodes_tui::view::theme;
use ratatui::Terminal;
use ratatui::backend::TestBackend;
use ratatui::style::Color;
use ratatui::style::Modifier;

fn syn() -> color::Syntax {
    color::syntax_for(ColorCapability::Basic16)
}

fn md(text: &str, open: bool) -> Vec<String> {
    markdown::render_assistant(text, 40, open, &syn())
        .into_iter()
        .map(|l| markdown::plain(&l.spans))
        .collect()
}

fn opts() -> tool_card::Opts {
    tool_card::Opts {
        cols: 80,
        verbose: false,
        transcript: false,
    }
}

fn texts(lines: Vec<Logical>) -> Vec<String> {
    lines
        .into_iter()
        .map(|l| format!("{}{}", l.first_prefix, l.text()))
        .collect()
}

fn driver(script: &str) -> Driver {
    Driver::new(script, 80, 24, Path::new("/work/project"))
}

fn kernel_event(d: &mut Driver, json: &str) {
    d.event(Event::Kernel(KernelMsg::Event(
        CoreEvent::decode(json).unwrap(),
    )));
}

fn end(d: &mut Driver, end: RunEnd) {
    d.event(Event::Kernel(KernelMsg::RunEnded(end)));
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

fn screen(d: &Driver) -> String {
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| view::render(&d.state, f)).unwrap();
    format!("{}", term.backend())
}

#[test]
fn markdown_blocks_render_like_the_zig_renderer() {
    let text = "# Title\nSome **bold** and `code` and [link](https://x.y).\n- item one\n* item two\n```rust\nfn main() { let x = 1; } // hi\n```\n| a | b |\n|---|---|\n| 1 | 22 |\nafter";
    assert_eq!(
        md(text, false),
        vec![
            "Title",
            "Some bold and code and link.",
            "  • item one",
            "  • item two",
            "",
            "fn main() { let x = 1; } // hi",
            "",
            "┌───┬────┐",
            "│ a │ b  │",
            "├───┼────┤",
            "│ 1 │ 22 │",
            "└───┴────┘",
            "after",
        ]
    );
}

#[test]
fn markdown_styles_headings_inline_marks_and_code() {
    let lines = markdown::render_assistant(
        "# Title\n**b** `c` [l](https://x.y)\n```rust\nfn x() {}\n```",
        40,
        false,
        &syn(),
    );
    let title = &lines[0].spans;
    assert!(title.iter().any(|s| s.content.contains("Title")
        && s.style.add_modifier.contains(Modifier::BOLD)
        && s.style.fg == Some(Color::Magenta)));
    let inline = &lines[1].spans;
    let find = |t: &str| inline.iter().find(|s| s.content == t).unwrap().style;
    assert!(find("b").add_modifier.contains(Modifier::BOLD));
    assert!(find("l").add_modifier.contains(Modifier::UNDERLINED));
    assert_eq!(find("l").fg, Some(Color::Magenta));
    assert!(find("c").add_modifier.contains(Modifier::DIM));
    let code = lines
        .iter()
        .find(|l| markdown::plain(&l.spans) == "fn x() {}")
        .unwrap();
    let kw = code.spans.iter().find(|s| s.content == "fn").unwrap();
    assert_eq!(kw.style, syn().keyword);
}

#[test]
fn streaming_shows_the_partial_line_but_holds_back_unconfirmed_tables() {
    assert_eq!(md("line one\npart", true), vec!["line one", "part"]);
    assert_eq!(md("x\n| a | b |\n|---|", true), vec!["x"]);
    assert_eq!(
        md("x\n| a | b |\n|---|---|\n| 1 | 2 |", false),
        vec![
            "x",
            "┌───┬───┐",
            "│ a │ b │",
            "├───┼───┤",
            "│ 1 │ 2 │",
            "└───┴───┘"
        ]
    );
    assert_eq!(md("x\n| a | b |", false), vec!["x", "| a | b |"]);
    assert_eq!(
        md("| not a table |\nplain", false),
        vec!["| not a table |", "plain"]
    );
}

#[test]
fn live_cards_show_running_titles_and_a_preview() {
    let rows = |name: &str, input: &str| -> Vec<String> {
        tool_card::live_card_lines(name, input, None, 80)
            .into_iter()
            .map(|s| markdown::plain(&s))
            .collect()
    };
    assert_eq!(
        rows("Bash", r#"{"command":"ls"}"#),
        vec!["⏺ Running 1 shell command…", "  ⎿ $ ls"]
    );
    assert_eq!(
        rows("Grep", r#"{"pattern":"x"}"#),
        vec!["⏺ Searching for 1 pattern…", "  ⎿ pattern: \"x\""]
    );
    assert_eq!(
        rows("WebSearch", r#"{"query":"x"}"#),
        vec!["⏺ Web Search", "  ⎿ Searching…"]
    );
}

#[test]
fn committed_live_cards_use_past_tense_and_denials_say_did_not_run() {
    assert_eq!(
        texts(tool_card::live_done_lines(
            "Bash",
            r#"{"command":"ls -la"}"#,
            "a\nb",
            false,
            10,
            opts()
        )),
        vec!["⏺ Ran 1 shell command", "  ⎿  $ ls -la"]
    );
    assert_eq!(
        texts(tool_card::live_done_lines(
            "Read",
            r#"{"file_path":"/a/b/main.rs"}"#,
            "x",
            false,
            10,
            opts()
        )),
        vec!["⏺ Read 1 file", "  ⎿  main.rs"]
    );
    assert_eq!(
        texts(tool_card::live_done_lines(
            "Bash",
            r#"{"command":"rm x"}"#,
            r#"{"code":"permission_denied","message":"no"}"#,
            true,
            10,
            opts()
        ))[0],
        "⏺ Did not run 1 shell command"
    );
    assert_eq!(
        texts(tool_card::live_done_lines(
            "Bash",
            r#"{"command":"sleep 99"}"#,
            r#"{"status":"backgrounded","job_id":"7"}"#,
            false,
            10,
            opts()
        )),
        vec!["⏺ Ran 1 shell command", "  ⎿  ▶ background job 7"]
    );
}

#[test]
fn a_diff_line_that_starts_with_a_non_ascii_character_is_shown_whole() {
    let diff = r#"{"file_path":"src/a.md","gitDiff":"--- a\n+++ b\n@@ -1,2 +1,2 @@\n-é旧\n+工作\n工具\n"}"#;
    let edit = texts(tool_card::result_lines(
        "Edit",
        "{}",
        diff,
        false,
        10,
        opts(),
    ));
    assert_eq!(edit[0].trim_end(), "  ⎿     1 -é旧");
    assert_eq!(edit[1].trim_end(), "        1 +工作");
    assert!(edit[2].trim_end().ends_with("工具"), "{edit:?}");
}

#[test]
fn result_bodies_follow_the_tool_policy() {
    let diff = r#"{"file_path":"src/a.rs","gitDiff":"--- a\n+++ b\n@@ -3,1 +3,2 @@\n-let a = 1;\n+let a = 2;\n+let b = 3;\n"}"#;
    let edit = texts(tool_card::result_lines(
        "Edit",
        "{}",
        diff,
        false,
        10,
        opts(),
    ));
    assert_eq!(edit[0].trim_end(), "  ⎿     3 -let a = 1;");
    assert_eq!(edit[1].trim_end(), "        3 +let a = 2;");
    assert_eq!(edit[2].trim_end(), "        4 +let b = 3;");
    let patch = texts(tool_card::result_lines(
        "ApplyPatch",
        "{}",
        r#"{"added":1,"modified":2,"deleted":0}"#,
        false,
        10,
        opts(),
    ));
    assert_eq!(
        patch[0],
        "  ⎿  Applied patch: 1 added, 2 modified, 0 deleted"
    );
    let aborted = texts(tool_card::result_lines(
        "Edit",
        "{}",
        r#"{"code":"Aborted"}"#,
        true,
        10,
        opts(),
    ));
    assert_eq!(
        aborted,
        vec!["  ⎿  Interrupted · What should metacodes do instead?"]
    );
    let long: String = (1..=20).map(|i| format!("l{i}\n")).collect();
    let folded = texts(tool_card::result_lines(
        "Foo",
        "{}",
        &long,
        false,
        10,
        opts(),
    ));
    assert_eq!(folded.len(), 11);
    assert_eq!(folded[10].trim(), "… +10 lines");
    assert!(tool_card::result_lines("AskUserQuestion", "{}", "x", false, 10, opts()).is_empty());
    assert_eq!(
        texts(tool_card::start_lines(
            "WebFetch",
            r#"{"url":"https://a.b"}"#
        )),
        vec!["⏺ WebFetch(https://a.b)"]
    );
}

#[test]
fn markdown_links_are_the_accent_underlined_at_every_color_level() {
    for cap in [
        ColorCapability::Truecolor,
        ColorCapability::Extended256,
        ColorCapability::Basic16,
        ColorCapability::None,
    ] {
        let lines =
            markdown::render_assistant("[l](https://x.y)", 40, false, &color::syntax_for(cap));
        let link = lines[0]
            .spans
            .iter()
            .find(|s| s.content == "l")
            .unwrap_or_else(|| panic!("{cap:?}: no link span"))
            .style;
        assert_eq!(link.fg, Some(color::accent_color(cap)), "{cap:?}");
        assert!(link.add_modifier.contains(Modifier::UNDERLINED), "{cap:?}");
        assert_ne!(link.fg, Some(Color::Blue), "{cap:?}");
    }
}

#[test]
fn diff_backgrounds_follow_the_color_capability() {
    assert_eq!(
        color::diff_add_bg(ColorCapability::Truecolor),
        Some(Color::Rgb(33, 58, 43))
    );
    assert_eq!(
        color::diff_del_bg(ColorCapability::Truecolor),
        Some(Color::Rgb(74, 34, 29))
    );
    assert_eq!(
        color::diff_add_bg(ColorCapability::Extended256),
        Some(Color::Indexed(22))
    );
    assert_eq!(
        color::diff_del_bg(ColorCapability::Extended256),
        Some(Color::Indexed(52))
    );
    assert_eq!(color::diff_add_bg(ColorCapability::Basic16), None);
}

#[test]
fn color_capability_follows_the_environment() {
    let env = |f: &dyn Fn(&mut ColorEnv)| {
        let mut e = ColorEnv {
            tty: true,
            term: Some("xterm".into()),
            ..ColorEnv::default()
        };
        f(&mut e);
        color::detect(&e)
    };
    assert_eq!(env(&|_| {}), ColorCapability::Basic16);
    assert_eq!(
        env(&|e| e.term = Some("xterm-256color".into())),
        ColorCapability::Extended256
    );
    assert_eq!(
        env(&|e| e.colorterm = Some("truecolor".into())),
        ColorCapability::Truecolor
    );
    assert_eq!(
        env(&|e| e.no_color = Some("1".into())),
        ColorCapability::None
    );
    assert_eq!(
        env(&|e| {
            e.no_color = Some("1".into());
            e.force_color = Some("3".into());
        }),
        ColorCapability::Truecolor
    );
    let forced = |level: &str| {
        let level = level.to_string();
        env(&move |e| {
            e.term = Some("xterm-256color".into());
            e.colorterm = Some("truecolor".into());
            e.tty = false;
            e.force_color = Some(level.clone());
        })
    };
    assert_eq!(forced("0"), ColorCapability::None);
    assert_eq!(forced("1"), ColorCapability::Basic16);
    assert_eq!(forced("2"), ColorCapability::Extended256);
    assert_eq!(forced("3"), ColorCapability::Truecolor);
    assert_eq!(forced("yes"), ColorCapability::Basic16);
    assert_eq!(
        env(&|e| {
            e.term = Some("xterm-256color".into());
            e.force_color = Some(String::new());
        }),
        ColorCapability::Extended256
    );
    assert_eq!(env(&|e| e.tty = false), ColorCapability::None);
    assert_eq!(
        env(&|e| e.term = Some("dumb".into())),
        ColorCapability::None
    );
    assert_eq!(
        env(&|e| {
            e.sty = true;
            e.colorterm = Some("truecolor".into());
        }),
        ColorCapability::Basic16
    );
}

#[test]
fn gnu_screen_drops_an_inherited_truecolor_to_its_term_and_tmux_keeps_it() {
    let env = |term: &str, sty: bool, tmux: bool| {
        color::detect(&ColorEnv {
            tty: true,
            term: Some(term.into()),
            colorterm: Some("truecolor".into()),
            sty,
            tmux,
            ..ColorEnv::default()
        })
    };
    assert_eq!(
        env("screen-256color", false, false),
        ColorCapability::Extended256
    );
    assert_eq!(
        env("screen-256color", true, false),
        ColorCapability::Extended256
    );
    assert_eq!(env("screen", false, false), ColorCapability::Basic16);
    assert_eq!(env("screen", true, false), ColorCapability::Basic16);
    assert_eq!(
        env("screen-256color", false, true),
        ColorCapability::Truecolor
    );
    assert_eq!(env("screen", false, true), ColorCapability::Truecolor);
}

#[test]
fn run_end_notices_match_the_zig_wording() {
    let cases = [
        (
            RunEnd::stopped(StopReason::MaxTurns, 8, 12),
            CellKind::Warning,
            "Stopped after 8 turns (12 tool calls); the task may be unfinished.\nType your next step to continue, or change direction.",
        ),
        (
            RunEnd::stopped(StopReason::ToolLoop, 1, 1),
            CellKind::Warning,
            "Stopped: the last tool rounds kept failing or brought back nothing new (see above).\nChange direction or give it a new lead, then type your next step.",
        ),
        (
            RunEnd::stopped(StopReason::ToolError, 1, 1),
            CellKind::Error,
            "A tool failed in a way that cannot be retried; the turn stopped. See the error above.",
        ),
        (
            RunEnd::stopped(StopReason::ApiError, 1, 0),
            CellKind::Error,
            "API request failed (retries exhausted, server error, or context too long); the turn stopped.\nRetry with /retry, or switch models or compact the context first.",
        ),
        (
            RunEnd::stopped(StopReason::Budget, 1, 0),
            CellKind::Warning,
            "Cost budget reached after 0 input and 0 output tokens this session; the turn stopped.\nType your next step to continue, or raise METACODES_COST_BUDGET.",
        ),
        (
            RunEnd::stopped(StopReason::Aborted, 1, 0),
            CellKind::Notice,
            "  ⎿  Interrupted · What should metacodes do instead?",
        ),
        (
            RunEnd::stopped(StopReason::CheckpointBudgetExhausted, 1, 0),
            CellKind::Error,
            "Stopped: the session exceeded its checkpoint budget. Run /compact or start a new session.",
        ),
    ];
    for (run_end, kind, text) in cases {
        let mut d = driver("");
        d.state.feedback.prompt = false;
        let asks_for_a_report = run_end.stop == Some(StopReason::ApiError);
        end(&mut d, run_end);
        let cells = d.state.transcript.cells();
        let notice = &cells[cells.len() - 1 - usize::from(asks_for_a_report)];
        assert_eq!((notice.kind, notice.text.clone()), (kind, text.to_string()));
        if asks_for_a_report {
            assert_eq!(last(&d).1, metacodes_tui::app::feedback::HINT_BUG);
        }
    }
    let mut d = driver("");
    let before = d.state.transcript.cells().len();
    end(&mut d, RunEnd::stopped(StopReason::EndTurn, 1, 0));
    assert_eq!(d.state.transcript.cells().len(), before);
}

#[test]
fn kernel_notices_become_warning_cells() {
    let mut d = driver("");
    kernel_event(
        &mut d,
        r#"{"auto_compact":{"dropped":4,"kept":6,"cause":"threshold"}}"#,
    );
    assert_eq!(
        last(&d),
        (
            CellKind::Warning,
            "[auto-compacted 4 old messages, kept last 6; cause=threshold]".into()
        )
    );
    kernel_event(
        &mut d,
        r#"{"auto_compact":{"dropped":2,"kept":3,"cause":"context_window_exceeded"}}"#,
    );
    assert_eq!(
        last(&d).1,
        "[context-window recovery (context_window_exceeded): dropped 2 oldest messages, kept 3]"
    );
    kernel_event(
        &mut d,
        r#"{"context_warning":{"current_tokens":150,"warning_threshold":100,"auto_compact_threshold":180,"blocking_limit":200}}"#,
    );
    assert_eq!(
        last(&d).1,
        "[context warning: 150/100 tokens, auto-compact at 180, blocking at 200]"
    );
    kernel_event(
        &mut d,
        r#"{"environment_fault":{"tool":"Bash","code":"spawn_failed","detail":"no sh","count":3,"limit":3}}"#,
    );
    assert_eq!(
        last(&d).1,
        "⚠ environment fault 3/3 [Bash · spawn_failed]: no sh — stopping this run; fix the environment, then continue."
    );
    kernel_event(
        &mut d,
        r#"{"retry_notice":{"attempt":3,"max":4,"delay_ms":2000}}"#,
    );
    assert_eq!(
        last(&d),
        (
            CellKind::Warning,
            "⚠ environment fault 3/3 [Bash · spawn_failed]: no sh — stopping this run; fix the environment, then continue.".into()
        )
    );
}

#[test]
fn live_tool_card_sits_in_the_activity_area_until_the_result() {
    let mut d = driver("user q\ntool Bash {\"command\":\"ls\"}\nresult a\nend\n");
    d.advance(2);
    let shown = screen(&d);
    assert!(shown.contains("⏺ Running 1 shell command…"), "{shown}");
    assert!(shown.contains("⎿ $ ls"), "{shown}");
    assert!(
        !d.state
            .transcript
            .plain_lines(80)
            .iter()
            .any(|l| l.contains("shell command"))
    );
    d.advance(1);
    let shown = screen(&d);
    assert!(!shown.contains("Running 1 shell command"), "{shown}");
    assert!(shown.contains("⏺ Ran 1 shell command"), "{shown}");
}

#[test]
fn urgent_frames_skip_the_merge_window() {
    let p = |dirty, urgent| Pending {
        dirty,
        urgent,
        clear: false,
        quit: false,
        jobs: Vec::new(),
        after_frame: Vec::new(),
        ..Pending::default()
    };
    let soon = Duration::from_millis(2);
    let later = Duration::from_millis(20);
    assert!(!frame_due(&p(true, false), true, soon));
    assert!(frame_due(&p(true, false), true, later));
    assert!(frame_due(&p(true, true), true, soon));
    assert!(frame_due(&p(true, false), false, soon));
    assert!(!frame_due(&p(false, true), true, later));
}

#[test]
fn tool_results_ask_for_an_immediate_frame() {
    use metacodes_tui::app::Effect;
    let mut d = driver("");
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::Kernel(KernelMsg::Event(
            CoreEvent::decode(
                r#"{"tool_result":{"id":"t1","name":"Bash","input":"{}","content":"x"}}"#,
            )
            .unwrap(),
        )),
        now,
    );
    assert_eq!(fx, vec![Effect::RedrawNow]);
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::Kernel(KernelMsg::Event(CoreEvent::TextChunk("hi".into()))),
        now,
    );
    assert_eq!(fx, vec![Effect::Redraw]);
}

fn snap_driver(cols: u16, rows: u16) -> Driver {
    let script = concat!(
        "user show me\n",
        "assistant # Plan\\nUse **bold** and `code`.\\n- one\\n- two\\n```rust\\nfn main() {}\\n```\\n| name | size |\\n|---|---|\\n| a.rs | 12 |\\n| 很长的名字.rs | 3 |\n",
        "tool Bash {\"command\":\"cargo test\"}\n",
        "result ok\n",
        "tool Edit {\"file_path\":\"src/a.rs\"}\n",
        "result {\"file_path\":\"src/a.rs\",\"gitDiff\":\"@@ -1,1 +1,1 @@\\n-old\\n+new\\n\"}\n",
        "end max_turns 3 2\n",
    );
    let mut d = Driver::new(script, cols, rows, Path::new("/work/project"));
    d.advance(7);
    d
}

#[test]
fn output_80x24() {
    insta::assert_snapshot!(screen(&snap_driver(80, 24)));
}

#[test]
fn output_60x20() {
    insta::assert_snapshot!(screen(&snap_driver(60, 20)));
}

#[test]
fn verbose_mode_expands_folded_output() {
    let long: String = (1..=20).map(|i| format!("l{i}\\n")).collect();
    let script = format!("user q\ntool Foo {{}}\nresult {long}\nend\n");
    let mut quiet = driver(&script);
    quiet.advance(4);
    let mut loud = driver(&script);
    loud.state.verbose = true;
    loud.advance(4);
    let count = |d: &Driver| {
        d.state
            .transcript
            .plain_lines(80)
            .iter()
            .filter(|l| {
                l.trim_start()
                    .trim_start_matches("⎿")
                    .trim()
                    .starts_with('l')
            })
            .count()
    };
    assert_eq!(count(&quiet), 10);
    assert_eq!(count(&loud), 20);
}

#[test]
fn terminal_title_is_composed_and_sanitized_like_zig() {
    use metacodes_tui::term::title;
    assert_eq!(
        title::compose("cc-zig", title::Phase::Idle),
        "metacodes cc-zig"
    );
    assert_eq!(
        title::compose("cc-zig", title::Phase::Working),
        "✳ metacodes cc-zig"
    );
    assert_eq!(
        title::compose("cc-zig", title::Phase::ActionRequired),
        "● metacodes cc-zig"
    );
    assert_eq!(title::dir_label("/a/b/proj/"), "proj");
    assert_eq!(title::dir_label("/"), "/");
    assert_eq!(title::dir_label(""), "metacodes");
    assert_eq!(
        title::compose_for("proj", Some("美国现代海军装备更新计划"), title::Phase::Idle),
        "美国现代海军装备更新计划 · metacodes"
    );
    assert_eq!(
        title::compose_for(
            "proj",
            Some("美国现代海军装备更新计划"),
            title::Phase::Working
        ),
        "✳ 美国现代海军装备更新计划 · metacodes"
    );
    assert_eq!(
        title::compose_for(
            "proj",
            Some("美国现代海军装备更新计划"),
            title::Phase::ActionRequired
        ),
        "● 美国现代海军装备更新计划 · metacodes"
    );
    assert_eq!(
        title::compose_for("~", Some("   "), title::Phase::Working),
        "✳ metacodes ~"
    );
    assert_eq!(
        title::compose_for("~", Some("\x1b\x07\u{202E}"), title::Phase::Idle),
        "metacodes ~"
    );
    assert_eq!(
        title::compose_for(
            "proj",
            Some(
                "  Pro\u{202E}j\t|\nWork\x1b\x07\u{009D}\u{009C}\u{2066}\u{200F}\u{061C}\u{200B}\u{FEFF}\u{2060}ing  "
            ),
            title::Phase::Idle
        ),
        "Proj | Working · metacodes"
    );
    let long_ascii = "a".repeat(300);
    let composed_ascii = title::compose_for("proj", Some(&long_ascii), title::Phase::Idle);
    assert!(composed_ascii.ends_with(" · metacodes"), "{composed_ascii}");
    assert_eq!(composed_ascii.chars().count(), title::MAX_TITLE_CHARS);
    assert_eq!(title::sanitize(&composed_ascii), composed_ascii);
    let long_cjk = "海".repeat(300);
    let composed_cjk = title::compose_for("proj", Some(&long_cjk), title::Phase::ActionRequired);
    assert!(composed_cjk.starts_with("● "), "{composed_cjk}");
    assert!(composed_cjk.ends_with(" · metacodes"), "{composed_cjk}");
    assert_eq!(composed_cjk.chars().count(), title::MAX_TITLE_CHARS);
    assert_eq!(title::sanitize(&composed_cjk), composed_cjk);
    let spaced = format!("{} rest", "x".repeat(225));
    let composed_spaced = title::compose_for("proj", Some(&spaced), title::Phase::Working);
    assert!(composed_spaced.starts_with("✳ "), "{composed_spaced}");
    assert!(
        composed_spaced.ends_with(" · metacodes"),
        "{composed_spaced}"
    );
    assert!(
        !composed_spaced.ends_with("  · metacodes"),
        "{composed_spaced}"
    );
    assert!(composed_spaced.chars().count() <= title::MAX_TITLE_CHARS);
    assert_eq!(
        title::sanitize("  Project\t|\nWorking\x1b\x07\u{009D}\u{009C} |  Thread  "),
        "Project | Working | Thread"
    );
    assert_eq!(
        title::sanitize("Pro\u{202E}j\u{2066}e\u{200F}c\u{061C}t\u{200B} \u{FEFF}T\u{2060}itle"),
        "Project Title"
    );
    assert_eq!(title::sanitize(&"a".repeat(250)).chars().count(), 240);
    assert_eq!(title::sequence("\x1b\x07"), None);
    assert_eq!(title::sequence("x").as_deref(), Some("\x1b]0;x\x07"));
    assert!(!title::enabled(false, false));
    assert!(!title::enabled(true, true));
}

#[test]
fn terminal_title_sanitize_matches_shared_fixture() {
    use metacodes_tui::term::title;
    #[derive(serde::Deserialize)]
    struct Vector {
        name: String,
        input: String,
        expected: String,
    }
    let raw = include_str!("../../../../tests/fixtures/terminal_title_sanitize_vectors.json");
    let vectors: Vec<Vector> = serde_json::from_str(raw).expect("parse sanitize vectors");
    assert!(!vectors.is_empty());
    for v in vectors {
        assert_eq!(title::sanitize(&v.input), v.expected, "vector {}", v.name);
    }
}

#[test]
fn terminal_title_truncation_keeps_zwj_emoji_intact() {
    use metacodes_tui::term::title;
    let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}";
    let coder = "\u{1F469}\u{200D}\u{1F4BB}";

    let san_cut = format!("{}{family}", "a".repeat(238));
    assert_eq!(title::sanitize(&san_cut), "a".repeat(238));

    let san_fit = format!("{}{coder}", "a".repeat(237));
    assert_eq!(title::sanitize(&san_fit), san_fit);

    let compose_cut = format!("{}{family}", "a".repeat(226));
    assert_eq!(
        title::compose_for("proj", Some(&compose_cut), title::Phase::Idle),
        format!("{} · metacodes", "a".repeat(226))
    );

    let compose_fit = format!("{}{coder}", "a".repeat(225));
    assert_eq!(
        title::compose_for("proj", Some(&compose_fit), title::Phase::Idle),
        format!("{compose_fit} · metacodes")
    );

    let tagged = format!("hi\u{E0000}\u{E0041}\u{E007F}{coder}");
    assert_eq!(title::sanitize(&tagged), format!("hi{coder}"));
}

#[test]
fn resume_hint_matches_the_zig_exit_lines() {
    use metacodes_tui::app::run::HintShell;
    use metacodes_tui::app::run::resume_hint_for;
    let label = "fix the build";
    assert_eq!(
        resume_hint_for(HintShell::Posix, label, None, None, true),
        "\n\x1b[2mResume this session with:\x1b[0m\n\x1b[2mmetacodes --resume 'fix the build'\x1b[0m\n"
    );
    assert_eq!(
        resume_hint_for(HintShell::Posix, label, Some("/srv/state"), None, false),
        "\nResume this session with:\nmetacodes --state-dir /srv/state --resume 'fix the build'\n"
    );
    assert_eq!(
        resume_hint_for(
            HintShell::Posix,
            "it's broken · 12-19 16:56",
            Some("/srv/state"),
            Some("/srv/shared sessions"),
            false,
        ),
        "\nResume this session with:\nmetacodes --state-dir /srv/state --sessions-dir '/srv/shared sessions' --resume 'it'\\''s broken · 12-19 16:56'\n"
    );
    assert_eq!(
        resume_hint_for(HintShell::Posix, "-leading-dash", None, None, false),
        "\nResume this session with:\nmetacodes --resume='-leading-dash'\n"
    );
    assert_eq!(
        resume_hint_for(
            HintShell::Posix,
            "",
            Some("/home/a b/it's $HOME"),
            None,
            false
        ),
        "\nResume this session with:\nmetacodes --state-dir '/home/a b/it'\\''s $HOME' --resume\n"
    );
    assert_eq!(
        resume_hint_for(HintShell::Windows, "it's broken", None, None, true),
        "\n\x1b[2mResume this session with:\x1b[0m\n\x1b[2mmetacodes --resume \"it's broken\"\x1b[0m\n"
    );
    assert_eq!(
        resume_hint_for(HintShell::Windows, "100% done", None, None, false),
        format!(
            "\nResume this session with:\nmetacodes --resume\n{}\n",
            metacodes_tui::app::run::RESUME_FALLBACK_NOTE
        )
    );
    assert_eq!(
        resume_hint_for(HintShell::Windows, "x", Some("C:\\a%b c"), None, false),
        ""
    );
    for curly in ["say \u{201C}hi\u{201D}", "low \u{201E}quote"] {
        assert_eq!(
            resume_hint_for(HintShell::Windows, curly, None, None, false),
            format!(
                "\nResume this session with:\nmetacodes --resume\n{}\n",
                metacodes_tui::app::run::RESUME_FALLBACK_NOTE
            ),
            "{curly}"
        );
        assert!(
            resume_hint_for(HintShell::Posix, curly, None, None, false)
                .contains(&format!("--resume '{curly}'")),
            "{curly}"
        );
    }
}

#[test]
fn resume_hint_quoting_matches_the_shared_vectors() {
    use metacodes_tui::app::run::HintShell;
    use metacodes_tui::app::run::RESUME_FALLBACK_NOTE;
    use metacodes_tui::app::run::resume_command;
    #[derive(serde::Deserialize)]
    struct Case {
        name: String,
        platform: String,
        label: String,
        state_dir: Option<String>,
        sessions_dir: Option<String>,
        command: Option<String>,
        fallback: bool,
    }
    #[derive(serde::Deserialize)]
    struct Vectors {
        fallback_note: String,
        cases: Vec<Case>,
    }
    let raw = include_str!("../../../../tests/fixtures/resume_hint_quote_vectors.json");
    let vectors: Vectors = serde_json::from_str(raw).expect("parse resume hint vectors");
    assert_eq!(vectors.fallback_note, RESUME_FALLBACK_NOTE);
    assert!(vectors.cases.iter().any(|c| c.platform == "posix"));
    assert!(vectors.cases.iter().any(|c| c.platform == "windows"));
    for case in vectors.cases {
        let shell = match case.platform.as_str() {
            "posix" => HintShell::Posix,
            "windows" => HintShell::Windows,
            other => panic!("unknown platform {other} in {}", case.name),
        };
        let got = resume_command(
            shell,
            &case.label,
            case.state_dir.as_deref(),
            case.sessions_dir.as_deref(),
        );
        assert_eq!(
            got.as_ref().map(|r| r.command.as_str()),
            case.command.as_deref(),
            "vector {}",
            case.name
        );
        assert_eq!(
            got.is_some_and(|r| r.fallback),
            case.fallback,
            "vector {}",
            case.name
        );
    }
}

fn body(name: &str, input: &str, content: &str, is_error: bool, o: tool_card::Opts) -> String {
    texts(tool_card::result_lines(
        name, input, content, is_error, 0, o,
    ))
    .join("\n")
}

#[test]
fn json_tools_read_as_one_line_like_zig() {
    let cases = [
        (
            "NotebookEdit",
            r#"{"success":true,"path":"nb.ipynb","mode":"replace","cells_after":5}"#,
            "replace nb.ipynb",
        ),
        (
            "KillShell",
            r#"{"job_id":"j1","status":"killed"}"#,
            "shell killed",
        ),
        (
            "Monitor",
            r#"{"job_id":"j1","status":"running","description":"watch log"}"#,
            "monitoring: watch log",
        ),
        (
            "CronCreate",
            r#"{"id":"c1","recurring":true,"scheduled":true}"#,
            "recurring=true",
        ),
        (
            "CronDelete",
            r#"{"deleted":true,"id":"c1"}"#,
            "deleted=true",
        ),
        ("CronList", r#"{"jobs":[],"count":3}"#, "3 scheduled"),
        (
            "PushNotification",
            r#"{"sent":true,"message":"x"}"#,
            "notification sent",
        ),
    ];
    for (name, json, want) in cases {
        let out = body(name, "{}", json, false, opts());
        assert!(out.contains(want), "{name}: {out}");
        assert!(
            !out.contains("\"success\"") && !out.contains("\"job_id\""),
            "{name}: {out}"
        );
    }
}

#[test]
fn web_search_and_task_cards_match_zig() {
    let transcript = tool_card::Opts {
        transcript: true,
        ..opts()
    };
    let res = body(
        "WebSearch",
        r#"{"query":"zig news"}"#,
        "Web search results for query: \"zig news\"\n\nsome summary\n\nREMINDER: ...",
        false,
        transcript,
    );
    assert!(res.contains("Web Search"), "{res}");
    assert!(res.contains("Did 1 search"), "{res}");
    let ab = body(
        "WebSearch",
        r#"{"query":"q"}"#,
        r#"{"error":{"code":"Aborted","detail":"user interrupted"}}"#,
        true,
        opts(),
    );
    assert!(
        ab.contains("Interrupted · What should metacodes do instead?"),
        "{ab}"
    );
    assert_eq!(
        body(
            "Task",
            r#"{"description":"x"}"#,
            r#"{"task_id":"agent_1","result":"done"}"#,
            false,
            transcript
        ),
        ""
    );
}

#[test]
fn mcp_results_and_errors_match_zig() {
    let content = r#"{"content":[{"type":"text","text":"line 3 set\nspeed 900"},{"type":"image","data":"AAAA","mimeType":"image/png"}]}"#;
    let s = body("mcp__plc__echo", "{}", content, false, opts());
    assert!(
        s.contains("line 3 set") && s.contains("speed 900") && s.contains("[image]"),
        "{s}"
    );
    assert!(!s.contains("\"content\""), "{s}");
    let mut many = String::from(r#"{"content":[{"type":"text","text":""#);
    for i in 0..15 {
        many.push_str(&format!("row {i}\\n"));
    }
    many.push_str(r#""}]}"#);
    let folded = body("mcp__plc__echo", "{}", &many, false, opts());
    assert!(
        folded.contains("row 9") && !folded.contains("row 10"),
        "{folded}"
    );
    assert!(folded.contains("… +5 lines"), "{folded}");
    let ctl = body(
        "mcp__plc__echo",
        "{}",
        r#"{"content":[{"type":"text","text":"ok\u001b]0;title\u0007\r\nnext\u009b2J"}]}"#,
        false,
        opts(),
    );
    assert!(
        !ctl.contains('\u{1b}') && !ctl.contains('\u{7}') && !ctl.contains('\r'),
        "{ctl:?}"
    );
    assert!(ctl.contains("ok\u{FFFD}]0;title\u{FFFD}"), "{ctl:?}");
    let direct = body(
        "mcp__plc__echo",
        "{}",
        r#"{"content":[{"type":"text","text":"line 3 is locked\ncall the operator"}],"isError":true}"#,
        true,
        opts(),
    );
    assert!(
        direct.contains("line 3 is locked") && !direct.contains("call the operator"),
        "{direct}"
    );
    let structured = body(
        "mcp__plc__echo",
        "{}",
        r#"{"error":{"code":"other","detail":"server went away"}}"#,
        true,
        opts(),
    );
    assert!(structured.contains("server went away"), "{structured}");
    assert_eq!(
        texts(tool_card::start_lines("mcp__plc__echo", r#"{"line":3}"#))[0],
        "⏺ mcp__plc__echo(line: 3)"
    );
}

#[test]
fn agent_and_task_results_match_zig() {
    let line = |name: &str, content: &str, ms: u64| {
        texts(tool_card::result_lines(
            name,
            "{}",
            content,
            false,
            ms,
            opts(),
        ))
        .join("\n")
    };
    assert_eq!(
        line(
            "Agent",
            r#"{"final_text":"x","tool_calls":3,"tokens":12345}"#,
            4400
        ),
        "  ⎿  Done (3 tool uses · 12.3k tokens · 4s)"
    );
    assert_eq!(
        line(
            "Agent",
            r#"{"subagent_type":"explore","agent_job_id":"a7"}"#,
            0
        ),
        "  ⎿  ◆ explore subagent started (a7)"
    );
    assert_eq!(
        line("TaskCreate", r#"{"id":"4","subject":"write docs"}"#, 0),
        "  ⎿  ✓ created task #4: write docs"
    );
    assert_eq!(
        line("TaskUpdate", r#"{"ok":true,"status":"completed"}"#, 0),
        "  ⎿  ✓ task completed"
    );
}

#[test]
fn tables_align_columns_and_wrap_cells_when_narrow() {
    let syn = syn();
    let rows = |avail: usize| -> Vec<String> {
        markdown::render_table(
            &[
                "| a | b |",
                "|:-|-:|",
                "| x | yy |",
                "| long words here | 1 |",
            ],
            avail,
            &syn,
        )
        .into_iter()
        .map(|s| markdown::plain(&s))
        .collect()
    };
    let wide = rows(40);
    assert!(
        wide.contains(&"│ a               │  b │".to_string()),
        "{wide:#?}"
    );
    assert!(
        wide.contains(&"│ x               │ yy │".to_string()),
        "{wide:#?}"
    );
    let narrow = rows(16);
    assert!(
        narrow
            .iter()
            .all(|l| unicode_width::UnicodeWidthStr::width(l.as_str()) <= 16),
        "{narrow:#?}"
    );
    assert!(narrow.len() > wide.len(), "{narrow:#?}");
}

#[test]
fn hidden_tools_show_neither_a_start_card_nor_a_result() {
    for name in [
        "AskUserQuestion",
        "Skill",
        "TaskGet",
        "TaskList",
        "TaskOutput",
        "TaskBatch",
    ] {
        assert!(!tool_card::show_start_card(name), "{name}");
        assert!(
            tool_card::result_lines(name, "{}", r#"{"ok":true}"#, false, 10, opts()).is_empty(),
            "{name}"
        );
    }
    assert!(tool_card::show_start_card("Task"));
    assert!(tool_card::result_lines("Task", "{}", r#"{"ok":true}"#, false, 10, opts()).is_empty());
    assert!(!tool_card::show_start_card("TaskCreate"));
    assert!(tool_card::show_start_card("Read"));
}

#[test]
fn bash_headers_mark_a_failed_exit_and_a_command_moved_to_the_background() {
    let transcript = tool_card::Opts {
        transcript: true,
        ..opts()
    };
    let input = r#"{"command":"make"}"#;
    let failed = texts(tool_card::result_lines(
        "Bash",
        input,
        r#"{"stdout":"","stderr":"boom","exit_code":2}"#,
        false,
        1200,
        transcript,
    ));
    assert!(failed[0].ends_with("✗ 1.2s"), "{failed:?}");
    let ok = texts(tool_card::result_lines(
        "Bash",
        input,
        r#"{"stdout":"done","stderr":"","exit_code":0}"#,
        false,
        1200,
        transcript,
    ));
    assert!(ok[0].ends_with("✓ 1.2s"), "{ok:?}");
    let moved = r#"{"job_id":"7","auto_backgrounded":true}"#;
    let auto = texts(tool_card::result_lines(
        "Bash", input, moved, false, 15000, transcript,
    ));
    assert!(auto[0].ends_with("⏺ 15.0s"), "{auto:?}");
    let live = texts(tool_card::live_done_lines(
        "Bash",
        input,
        moved,
        false,
        15000,
        opts(),
    ));
    assert!(
        live.iter()
            .any(|l| l.contains("▶ moved to background job 7 (exceeded 15s)")),
        "{live:?}"
    );
}

fn mcp_error(detail: &str) -> String {
    serde_json::json!({"error": {"code": "other", "category": "user_error", "detail": detail, "recoverable": true}})
        .to_string()
}

#[test]
fn a_cut_mcp_error_shows_its_first_text_like_zig() {
    let note = "\n[MCP error truncated: original_bytes=70000]";
    let cut = mcp_error(&format!(
        "{}{note}",
        r#"{"content":[{"type":"text","text":"disk \u001b[2J full\nfirst block goes on and o"#
    ));
    let s = body("mcp__plc__echo", "{}", &cut, true, opts());
    assert!(s.contains("disk \u{FFFD}[2J full"), "{s}");
    assert!(!s.contains('\x1b'), "{s}");
    assert!(!s.contains("first block"), "{s}");
    assert!(!s.contains("truncated"), "{s}");
    let paired = mcp_error(&format!(
        "{}{note}",
        r#"{"content":[{"type":"text","text":"build 😀 failed; lone \ud83d, \ude00; doubled \ud83d😀\nmore text goes o"#
    ));
    let s = body("mcp__plc__echo", "{}", &paired, true, opts());
    assert!(
        s.contains("build \u{1F600} failed; lone \u{FFFD}, \u{FFFD}; doubled \u{FFFD}\u{1F600}"),
        "{s}"
    );
    assert!(!s.contains("more text"), "{s}");
    let half = mcp_error(&format!(
        "{}{note}",
        r#"{"content":[{"type":"text","text":"ends in \ud83d\ude"#
    ));
    let s = body("mcp__plc__echo", "{}", &half, true, opts());
    assert!(s.contains("ends in \u{FFFD}"), "{s}");
}

fn tool_start(d: &mut Driver, id: &str, name: &str, input: &str) {
    let json = serde_json::json!({"tool_start": {"id": id, "name": name, "input": input}});
    kernel_event(d, &json.to_string());
}

fn tool_result(d: &mut Driver, id: &str, name: &str, input: &str, content: &str, is_error: bool) {
    let json = serde_json::json!({"tool_result": {
        "id": id, "name": name, "input": input, "content": content, "is_error": is_error}});
    kernel_event(d, &json.to_string());
}

fn plain(d: &Driver) -> Vec<String> {
    d.state.transcript.plain_lines(80)
}

const ABORTED: &str = r#"{"error":{"code":"aborted","category":"interrupted","detail":"Edit failed with Aborted","recoverable":true}}"#;

#[test]
fn an_interrupted_edit_reads_as_interrupted_whatever_the_code_case() {
    for code in ["aborted", "Aborted", "ABORTED"] {
        let mut d = driver("");
        let input = r#"{"file_path":"/work/project/a.txt","old_string":"a","new_string":"b"}"#;
        tool_start(&mut d, "t1", "Edit", input);
        let content = ABORTED.replace("\"aborted\"", &format!("\"{code}\""));
        tool_result(&mut d, "t1", "Edit", input, &content, true);
        let lines = plain(&d);
        assert!(
            lines
                .iter()
                .any(|l| l.contains("Interrupted · What should metacodes do instead?")),
            "{code}: {lines:#?}"
        );
        assert!(
            !lines.iter().any(|l| l.contains("failed with Aborted")),
            "{lines:#?}"
        );
        assert!(!lines.iter().any(|l| l.contains("Claude")), "{lines:#?}");
    }
}

#[test]
fn parallel_edits_take_their_own_results_in_any_order() {
    let mut d = driver("");
    let a = r#"{"file_path":"/work/project/a.txt","old_string":"alpha","new_string":"ALPHA"}"#;
    let b = r#"{"file_path":"/work/project/b.txt","old_string":"beta","new_string":"BETA"}"#;
    let patch = |path: &str, old: &str, new: &str| {
        serde_json::json!({"file_path": path, "success": true,
            "gitDiff": format!("--- a/{path}\n+++ b/{path}\n@@ -1,1 +1,1 @@\n-{old}\n+{new}\n")})
        .to_string()
    };
    tool_start(&mut d, "e_a", "Edit", a);
    tool_start(&mut d, "e_b", "Edit", b);
    tool_result(
        &mut d,
        "e_b",
        "Edit",
        b,
        &patch("/work/project/b.txt", "beta", "BETA"),
        false,
    );
    tool_result(
        &mut d,
        "e_a",
        "Edit",
        a,
        &patch("/work/project/a.txt", "alpha", "ALPHA"),
        false,
    );
    let lines = plain(&d);
    let at = |needle: &str| {
        let hits: Vec<usize> = lines
            .iter()
            .enumerate()
            .filter(|(_, l)| l.contains(needle))
            .map(|(i, _)| i)
            .collect();
        assert_eq!(hits.len(), 1, "{needle}: {lines:#?}");
        hits[0]
    };
    let (head_a, head_b) = (at("a.txt"), at("b.txt"));
    let (diff_a, diff_b) = (at("ALPHA"), at("BETA"));
    assert!(
        head_a < diff_a && diff_a < head_b && head_b < diff_b,
        "{lines:#?}"
    );
}

#[test]
fn esc_on_two_queued_commands_marks_both_unfinished() {
    let mut d = driver("");
    let first = r#"{"command":"sleep 5; touch FIRST"}"#;
    let second = r#"{"command":"touch SECOND"}"#;
    tool_start(&mut d, "b1", "Bash", first);
    tool_start(&mut d, "b2", "Bash", second);
    let aborted = ABORTED.replace("Edit failed", "Bash failed");
    tool_result(&mut d, "b1", "Bash", first, &aborted, true);
    tool_result(&mut d, "b2", "Bash", second, &aborted, true);
    end(&mut d, RunEnd::stopped(StopReason::Aborted, 1, 2));
    let lines = plain(&d);
    let unfinished = lines
        .iter()
        .filter(|l| l.contains("Did not finish 1 shell command"))
        .count();
    assert_eq!(unfinished, 2, "{lines:#?}");
    assert!(
        !lines.iter().any(|l| l.contains("Ran 1 shell command")),
        "{lines:#?}"
    );
    assert!(
        lines.iter().any(|l| l.contains("$ touch SECOND")),
        "{lines:#?}"
    );
    assert_eq!(
        last(&d),
        (
            CellKind::Notice,
            metacodes_tui::app::INTERRUPTED.to_string()
        )
    );
}

#[test]
fn every_running_command_gets_a_card_and_a_finished_one_stops_turning() {
    let mut d = Driver::new("", 80, 40, Path::new("/work/project"));
    d.state.start_generating();
    for i in 0..8 {
        tool_start(
            &mut d,
            &format!("b{i}"),
            "Bash",
            &format!(r#"{{"command":"step {i}"}}"#),
        );
    }
    let ids: Vec<&str> = d.state.live_cards.iter().map(|c| c.id.as_str()).collect();
    assert_eq!(ids.len(), 8, "{ids:?} {:?}", d.state.phase);
    let shown = screen(&d);
    assert!(
        shown.matches("Running 1 shell command").count() == 8,
        "{shown}"
    );
    tool_result(
        &mut d,
        "b0",
        "Bash",
        r#"{"command":"step 0"}"#,
        r#"{"stdout":"ok","stderr":"","exit_code":0}"#,
        false,
    );
    assert_eq!(d.state.live_cards.len(), 7);
    assert!(!d.state.live_cards.iter().any(|c| c.id == "b0"));
    assert!(plain(&d).iter().any(|l| l.contains("Ran 1 shell command")));
}

#[test]
fn windows_consoles_get_colour_by_host_and_build_and_no_color_still_wins() {
    let conhost = |build: Option<u32>| WindowsConsole { vt: true, build };
    let on = |vars: &[(&str, &str)], console: Option<WindowsConsole>| {
        let vars: Vec<(String, String)> = vars
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        color::detect(&ColorEnv::from_lookup(
            true,
            |k| vars.iter().find(|(n, _)| n == k).map(|(_, v)| v.clone()),
            console,
        ))
    };
    let recent = Some(conhost(Some(22631)));
    assert_eq!(
        on(&[("WT_SESSION", "8f1c")], Some(conhost(None))),
        ColorCapability::Truecolor
    );
    assert_eq!(
        on(&[("TERM_PROGRAM", "vscode")], Some(conhost(Some(14393)))),
        ColorCapability::Truecolor
    );
    assert_eq!(
        on(&[("ConEmuANSI", "ON")], Some(conhost(Some(14393)))),
        ColorCapability::Extended256
    );
    assert_eq!(on(&[], recent), ColorCapability::Truecolor);
    assert_eq!(
        on(&[], Some(conhost(Some(color::TRUECOLOR_CONHOST_BUILD)))),
        ColorCapability::Truecolor
    );
    assert_eq!(
        on(&[], Some(conhost(Some(14393)))),
        ColorCapability::Basic16
    );
    assert_eq!(on(&[], Some(conhost(None))), ColorCapability::Basic16);
    assert_eq!(
        on(
            &[("WT_SESSION", "8f1c")],
            Some(WindowsConsole {
                vt: false,
                build: Some(22631)
            })
        ),
        ColorCapability::None
    );
    assert_eq!(
        on(&[("WT_SESSION", "8f1c"), ("NO_COLOR", "1")], recent),
        ColorCapability::None
    );
    assert_eq!(
        on(&[("WT_SESSION", "8f1c"), ("TERM", "dumb")], recent),
        ColorCapability::None
    );
    assert_eq!(
        on(&[("WT_SESSION", "8f1c"), ("FORCE_COLOR", "1")], recent),
        ColorCapability::Basic16
    );
    assert_eq!(
        on(&[("TERM", "xterm-256color")], recent),
        ColorCapability::Extended256
    );
    assert_eq!(
        color::detect(&ColorEnv::from_lookup(
            false,
            |k| (k == "WT_SESSION").then(|| "8f1c".to_string()),
            recent
        )),
        ColorCapability::None
    );
    assert_eq!(
        on(
            &[
                ("WT_SESSION", "8f1c"),
                ("TERM_PROGRAM", "vscode"),
                ("ConEmuANSI", "ON")
            ],
            None
        ),
        ColorCapability::None
    );
}

#[test]
fn a_hidden_shell_command_shows_its_note_not_a_blank_output() {
    let note = "Output hidden: this command read a stored password. Exit code 0. To use the password, pass it to the target program within the same command.";
    let wrapped = serde_json::json!({ "result": note }).to_string();
    assert_eq!(metacodes_tui::app::shell_output_text(&wrapped), note);
    assert_eq!(metacodes_tui::app::shell_output_text(note), note);
}

fn summary_rows(lines: &[String]) -> Vec<usize> {
    lines
        .iter()
        .enumerate()
        .filter(|(_, l)| l.starts_with("✻ Thought for "))
        .map(|(i, _)| i)
        .collect()
}

fn row_of(lines: &[String], prefix: &str) -> usize {
    lines
        .iter()
        .position(|l| l.starts_with(prefix))
        .unwrap_or_else(|| panic!("{prefix:?} missing: {lines:#?}"))
}

fn thinking_left(lines: &[String], thoughts: &[&str]) -> Vec<String> {
    lines
        .iter()
        .filter(|l| thoughts.iter().any(|t| l.contains(t)))
        .cloned()
        .collect()
}

fn later(d: &mut Driver, ms: u64) {
    d.state.clock += Duration::from_millis(ms);
    d.event(Event::Tick);
}

#[test]
fn thinking_multi_segment_thinking_only_discarded_and_viewer_full_text() {
    let read = r#"{"file_path":"/work/project/notes.txt"}"#;
    let mut d = driver(&format!(
        "user q\nthink look before touching\\nand then the tail\ntool Read {read}\nresult one\\ntwo\nthink now the second look\nassistant All done.\nend\n"
    ));
    d.advance(2);
    later(&mut d, 1_200);
    assert!(
        screen(&d).contains("look before touching"),
        "{}",
        screen(&d)
    );
    d.advance(5);
    let lines = plain(&d);
    let summaries = summary_rows(&lines);
    let tool = row_of(&lines, "⏺ Read 1 file");
    let answer = row_of(&lines, "⏺ All done.");
    assert_eq!(summaries.len(), 2, "{lines:#?}");
    assert!(
        summaries[0] < tool && tool < summaries[1] && summaries[1] < answer,
        "{lines:#?}"
    );
    let thoughts = [
        "look before touching",
        "and then the tail",
        "now the second look",
    ];
    assert!(thinking_left(&lines, &thoughts).is_empty(), "{lines:#?}");
    assert!(
        !screen(&d).contains("look before touching"),
        "{}",
        screen(&d)
    );

    d.event(Event::Paste("/transcript".into()));
    d.event(Event::Key(crossterm::event::KeyEvent::new(
        crossterm::event::KeyCode::Enter,
        crossterm::event::KeyModifiers::NONE,
    )));
    let viewer = d
        .state
        .viewer
        .as_ref()
        .expect("the transcript viewer opened");
    let shown = viewer.doc.plain_lines(80);
    let order: Vec<usize> = thoughts
        .iter()
        .map(|t| {
            shown
                .iter()
                .position(|l| l.contains(t))
                .unwrap_or_else(|| panic!("{t:?} missing from the viewer: {shown:#?}"))
        })
        .collect();
    assert!(order.windows(2).all(|w| w[0] < w[1]), "{shown:#?}");
    let screen_text = screen(&d);
    assert!(
        screen_text.contains("look before touching"),
        "{screen_text}"
    );

    let mut d = driver("user q\nthink nothing to say yet\nend\n");
    d.advance(3);
    let lines = plain(&d);
    assert_eq!(summary_rows(&lines).len(), 1, "{lines:#?}");
    assert!(
        thinking_left(&lines, &["nothing to say yet"]).is_empty(),
        "{lines:#?}"
    );
    assert!(!d.state.is_generating());

    let mut d = driver(concat!(
        "user q\n",
        "think halfway through a thought\n",
        "event {\"output_segment_end\":{\"index\":0,\"turn\":1,\"group\":0,\"disposition\":\"discarded\",\"bytes\":0}}\n",
        "event {\"stream_done\":{}}\n",
        "event {\"thinking_discarded\":{\"index\":0,\"turn\":1,\"group\":0,\"bytes\":25}}\n",
        "event {\"retry_notice\":{\"attempt\":1,\"max\":4,\"delay_ms\":1500,\"retracted_visible_output\":true}}\n",
        "think a whole thought\n",
        "assistant clean answer\n",
        "end\n",
    ));
    d.advance(2);
    later(&mut d, 1_200);
    assert!(
        screen(&d).contains("halfway through a thought"),
        "{}",
        screen(&d)
    );
    d.advance(4);
    later(&mut d, 1_200);
    assert!(
        !screen(&d).contains("halfway through a thought"),
        "{}",
        screen(&d)
    );
    d.advance(1);
    later(&mut d, 1_200);
    let live = screen(&d);
    assert!(live.contains("a whole thought"), "{live}");
    assert!(!live.contains("halfway"), "{live}");
    d.advance(2);
    let lines = plain(&d);
    let summaries = summary_rows(&lines);
    let notice = row_of(&lines, "The reply above was cut off. Starting it again.");
    let answer = row_of(&lines, "⏺ clean answer");
    assert_eq!(summaries.len(), 2, "{lines:#?}");
    assert!(
        summaries[0] < notice && notice < summaries[1] && summaries[1] < answer,
        "{lines:#?}"
    );
    assert!(
        thinking_left(&lines, &["halfway through a thought", "a whole thought"]).is_empty(),
        "{lines:#?}"
    );

    let mut d = driver(
        "user q\nassistant Let me check\nthink weighing the parser\nassistant Then the file.\nend\n",
    );
    d.advance(5);
    let lines = plain(&d);
    let earlier = row_of(&lines, "⏺ Let me check");
    let summaries = summary_rows(&lines);
    let after = lines
        .iter()
        .position(|l| l.contains("Then the file."))
        .unwrap_or_else(|| panic!("{lines:#?}"));
    assert_eq!(summaries.len(), 1, "{lines:#?}");
    assert!(earlier < summaries[0] && summaries[0] < after, "{lines:#?}");
    assert!(!lines[earlier].contains("Then the file."), "{lines:#?}");
    assert!(
        thinking_left(&lines, &["weighing the parser"]).is_empty(),
        "{lines:#?}"
    );
}

fn script_arg(json: &serde_json::Value) -> String {
    json.to_string().replace('\\', "\\\\")
}

fn cell_at(d: &Driver, needle: &str) -> ratatui::buffer::Cell {
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| view::render(&d.state, f)).unwrap();
    let buf = term.backend().buffer().clone();
    for y in 0..buf.area.height {
        let row: String = (0..buf.area.width)
            .map(|x| buf[(x, y)].symbol().to_string())
            .collect();
        if let Some(byte) = row.find(needle) {
            let x = row[..byte].chars().count() as u16;
            return buf[(x, y)].clone();
        }
    }
    panic!("{needle:?} not on screen\n{}", screen(d));
}

fn contiguous(lines: &[String], block: &[&str]) -> bool {
    lines
        .windows(block.len())
        .any(|w| w.iter().zip(block).all(|(l, b)| l == b))
}

#[test]
fn write_and_edit_file_changes_render_inline_unified_diffs_and_in_viewer() {
    let write_path = "/work/project/src/hello.py";
    let body: Vec<String> = (1..=12).map(|i| format!("print({i})")).collect();
    let mut write_diff = format!("--- a/{write_path}\n+++ b/{write_path}\n@@ -0,0 +1,12 @@\n");
    for l in &body {
        write_diff.push_str(&format!("+{l}\n"));
    }
    let write_input =
        serde_json::json!({"file_path": write_path, "content": format!("{}\n", body.join("\n"))});
    let write_result = serde_json::json!({
        "success": true,
        "path": write_path,
        "structuredPatch": [{"oldStart": 0, "oldLines": 0, "newStart": 1, "newLines": 12,
            "lines": body.iter().map(|l| format!("+{l}")).collect::<Vec<_>>()}],
        "gitDiff": write_diff,
    });
    let edit_path = "/work/project/f.txt";
    let context: Vec<String> = (2..=11).map(|i| format!("keep{i:02}")).collect();
    let mut edit_diff =
        format!("--- a/{edit_path}\n+++ b/{edit_path}\n@@ -1,11 +1,11 @@\n-foo\n+BAR\n");
    for l in &context {
        edit_diff.push_str(&format!(" {l}\n"));
    }
    let edit_input =
        serde_json::json!({"file_path": edit_path, "old_string": "foo", "new_string": "BAR"});
    let edit_result = serde_json::json!({
        "file_path": edit_path,
        "success": true,
        "structuredPatch": [{"oldStart": 1, "oldLines": 11, "newStart": 1, "newLines": 11,
            "lines": ["-foo", "+BAR"]}],
        "gitDiff": edit_diff,
        "final_newlines": 1,
    });
    let script = format!(
        "user write and edit\ntool Write {}\nresult {}\ntool Edit {}\nresult {}\nassistant Done.\nend\n",
        script_arg(&write_input),
        script_arg(&write_result),
        script_arg(&edit_input),
        script_arg(&edit_result),
    );
    let mut d = Driver::new(&script, 80, 50, Path::new("/work/project"));
    d.advance(7);
    let lines = plain(&d);
    let mut write_block = vec![
        "⏺ Write(hello.py)".to_string(),
        "  ⎿  Wrote 12 lines to hello.py".to_string(),
    ];
    write_block.extend((1..=10).map(|i| format!("     {i:>4} print({i})")));
    write_block.push("     … +2 lines".to_string());
    let write_block: Vec<&str> = write_block.iter().map(String::as_str).collect();
    assert!(contiguous(&lines, &write_block), "{lines:#?}");
    assert!(!lines.iter().any(|l| l.contains("print(11)")), "{lines:#?}");
    let mut edit_block = vec![
        "⏺ Update(f.txt)".to_string(),
        "  ⎿     1 -foo".to_string(),
        "        1 +BAR".to_string(),
    ];
    edit_block.extend((2..=9).map(|i| format!("     {i:>4}  keep{i:02}")));
    edit_block.push("     … +2 lines".to_string());
    let edit_block: Vec<&str> = edit_block.iter().map(String::as_str).collect();
    assert!(contiguous(&lines, &edit_block), "{lines:#?}");
    assert!(!lines.iter().any(|l| l.contains("keep10")), "{lines:#?}");

    let del = cell_at(&d, "-foo");
    assert_eq!(del.fg, theme::danger().fg.unwrap(), "{del:?}");
    let add = cell_at(&d, "+BAR");
    assert_eq!(add.fg, theme::success().fg.unwrap(), "{add:?}");

    d.event(Event::Paste("/transcript".into()));
    d.event(Event::Key(crossterm::event::KeyEvent::new(
        crossterm::event::KeyCode::Enter,
        crossterm::event::KeyModifiers::NONE,
    )));
    let viewer = d
        .state
        .viewer
        .as_ref()
        .expect("the transcript viewer opened");
    let shown: Vec<String> = viewer
        .doc
        .plain_lines(80)
        .into_iter()
        .map(|l| l.trim_end().to_string())
        .collect();
    let trimmed: Vec<String> = shown
        .iter()
        .map(|l| {
            l.trim_start()
                .trim_start_matches('⎿')
                .trim_start()
                .to_string()
        })
        .collect();
    for i in 1..=12 {
        let want = format!("{i} print({i})");
        assert!(trimmed.contains(&want), "{want:?}: {shown:#?}");
    }
    for want in ["1 -foo", "1 +BAR", "10  keep10", "11  keep11"] {
        assert!(trimmed.iter().any(|l| l == want), "{want:?}: {shown:#?}");
    }
    assert!(!shown.iter().any(|l| l.contains("… +")), "{shown:#?}");
}
