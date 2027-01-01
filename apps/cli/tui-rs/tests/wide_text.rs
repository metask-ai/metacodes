mod common;

use std::path::Path;
use std::sync::mpsc;
use std::time::Duration;

use common::*;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::HELD_COMMAND_NOTE;
use metacodes_tui::app::UiState;
use metacodes_tui::app::lines::LineMode;
use metacodes_tui::app::lines::Recv;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::fake::FakeKernel;
use metacodes_tui::kernel::fake::Pace;
use metacodes_tui::kernel::fake::Script;
use metacodes_tui::view;
use metacodes_tui::view::pane::Pane;
use metacodes_tui::view::pane::clipped;
use ratatui::style::Style;
use unicode_width::UnicodeWidthStr;

const QUESTION: &str = "你希望导出的报表按部门汇总还是按月份汇总？如果两种都要，我会分成两个工作表，并在第一页放一张总表方便你核对。";
const TITLE: &str = "修复 metacodes 在中文路径下打不开会话列表的问题";
const HINT: &str = "Enter to select · ↑/↓ to navigate · Esc to cancel";
const FAMILY: &str = "👨\u{200d}👩\u{200d}👧\u{200d}👦";

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ask_script(question: serde_json::Value) -> String {
    format!("user q\nask {}\nend\n", serde_json::json!([question]))
}

fn single_choice(question: &str, options: &[(&str, &str, &str)]) -> serde_json::Value {
    let options: Vec<_> = options
        .iter()
        .map(|(label, description, preview)| {
            serde_json::json!({"label": label, "description": description, "preview": preview})
        })
        .collect();
    serde_json::json!({"question": question, "header": "报表", "options": options})
}

fn asked(question: serde_json::Value, cols: u16, rows: u16) -> Driver {
    let mut d = Driver::new(&ask_script(question), cols, rows, Path::new("/work"));
    d.advance(2);
    assert!(d.state.dialog.is_some());
    d
}

fn joined(rows: &[String]) -> String {
    rows.iter().map(|r| r.trim()).collect()
}

fn assert_no_row_starts_with_closing_punctuation(rows: &[String]) {
    for row in rows {
        let first = row.trim_start().chars().next();
        assert!(
            !first.is_some_and(|c| "，。、；：？！）」』】》,.;:?!)".contains(c)),
            "{row:?} in {rows:#?}"
        );
    }
}

fn listing() -> String {
    serde_json::json!({
        "project_dir": "/p",
        "sessions": [
            {"session_id": "aaaa00000000000000000001", "title": TITLE, "auto_title": TITLE, "model": "m1", "last_modified_ns": 1u64, "message_count": 4},
            {"session_id": "bbbb00000000000000000002", "title": "fix the build", "auto_title": "fix the build", "model": "m1", "last_modified_ns": 1u64, "message_count": 2},
        ]
    })
    .to_string()
}

#[test]
fn the_real_screen_shows_a_long_question_whole() {
    let question = single_choice(QUESTION, &[("按部门", "", ""), ("按月份", "", "")]);
    let script = format!("await-input\nask {}\nend\n", serde_json::json!([question]));
    let (spec, dir) = Spawn::demo(&script, 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_for("the first frame", |s| s.status().contains("input"));
    s.send("开始".as_bytes());
    s.wait_for("the draft", |s| s.draft_lines().concat() == "开始");
    s.send(ENTER);
    s.wait_for("the reply to start", |s| s.status().contains("generating"));
    s.send(F12);
    s.wait_for("the question", |s| s.dump().contains(HINT));
    println!("{}", s.dump());
    assert!(joined(&s.lines()).contains(QUESTION), "{}", s.dump());
}

#[test]
fn the_real_screen_shows_a_wide_session_title_up_to_its_column() {
    let script = format!("sessions {}\nawait-input\nend\n", listing());
    let (spec, dir) = Spawn::demo(&script, 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_for("the first frame", |s| s.status().contains("input"));
    s.send(b"/resume ");
    s.wait_for("the draft", |s| {
        s.draft_lines().concat().starts_with("/resume")
    });
    s.send(ENTER);
    s.wait_for("the picker", |s| s.dump().contains("fix the build"));
    println!("{}", s.dump());
    assert!(
        s.lines().iter().any(|l| l.contains("在中文路径下")),
        "{}",
        s.dump()
    );
}

#[test]
fn a_long_question_is_shown_whole_at_80_columns() {
    let d = asked(
        single_choice(QUESTION, &[("按部门", "", ""), ("按月份", "", "")]),
        80,
        24,
    );
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.contains("方便你核对。")), "{rows:#?}");
    assert!(joined(&rows).contains(QUESTION), "{rows:#?}");
    assert_no_row_starts_with_closing_punctuation(&rows);
}

#[test]
fn long_options_checkboxes_and_a_typed_answer_continue_under_their_text() {
    let label = "先按部门汇总，再把每个部门按月份拆开，最后在第一页附上全年的对比图";
    let mut question = single_choice(QUESTION, &[(label, "", "")]);
    question["multi"] = true.into();
    let mut d = asked(question, 40, 24);
    d.event(key(KeyCode::Down));
    let typed = "两种都要，另外请把没有归属部门的记录单独列在最后一页，谢谢";
    d.event(Event::Paste(typed.into()));
    let rows = d.rows();
    let text = joined(&rows);
    assert!(text.contains(label), "{rows:#?}");
    assert!(text.contains(&format!("{typed}▏")), "{rows:#?}");
    let first = rows.iter().position(|r| r.contains("1. [ ] ")).unwrap();
    assert!(rows[first + 1].starts_with("         "), "{rows:#?}");
    assert_ne!(rows[first + 1].as_bytes()[9], b' ', "{rows:#?}");
    assert!(rows.iter().all(|r| r.width() <= 40), "{rows:#?}");
    assert_no_row_starts_with_closing_punctuation(&rows);
}

#[test]
fn a_long_english_question_and_option_wrap_at_spaces() {
    let question = "Should the exported report be grouped by department or by month, and do you also want a summary sheet in front?";
    let label =
        "Group by department first and then split every department by month in its own sheet";
    let d = asked(single_choice(question, &[(label, "", "")]), 60, 24);
    let rows = d.rows();
    let text = rows.iter().map(|r| r.trim()).collect::<Vec<_>>().join(" ");
    assert!(text.contains(question), "{rows:#?}");
    assert!(text.contains(label), "{rows:#?}");
}

#[test]
fn a_preview_stays_on_screen_beside_options_that_wrap() {
    let label = "先按部门汇总，再把每个部门按月份拆开，最后在第一页附上全年的对比图";
    let d = asked(
        single_choice(
            "选哪个？",
            &[(label, "", "preview body"), ("按月份", "", "")],
        ),
        80,
        24,
    );
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.contains("preview body")), "{rows:#?}");
    let left: Vec<String> = rows
        .iter()
        .map(|r| {
            let end = r.find(['┌', '│', '└', 'N']).unwrap_or(r.len());
            r[..end].trim().to_string()
        })
        .collect();
    assert!(joined(&left).contains(label), "{rows:#?}");
}

#[test]
fn a_small_screen_always_shows_the_selected_option_and_the_keys() {
    let long = QUESTION.repeat(4);
    let options = [
        ("按部门汇总并附上总表", "每个部门一行", ""),
        ("按月份汇总并附上总表", "每个月一行", ""),
        ("两种都要，分成两个工作表", "多花一点时间", ""),
        ("先不导出，只在屏幕上看", "不写文件", ""),
    ];
    for question in [QUESTION, long.as_str()] {
        for rows_high in [10, 14, 20] {
            let mut d = asked(single_choice(question, &options), 60, rows_high);
            for picked in 0..options.len() + 2 {
                let rows = d.rows();
                let label = options.get(picked).map_or(
                    ["Type something", "Chat about this"][picked.saturating_sub(4).min(1)],
                    |o| o.0,
                );
                assert!(
                    rows.iter()
                        .any(|r| r.starts_with("❯ ") && r.contains(label)),
                    "{rows_high} rows, option {picked}: {rows:#?}"
                );
                assert!(
                    rows.iter().any(|r| r.contains("Esc to cancel")),
                    "{rows_high} rows, option {picked}: {rows:#?}"
                );
                assert!(rows.iter().any(|r| r.contains("你希望导出")), "{rows:#?}");
                d.event(key(KeyCode::Down));
            }
        }
    }
}

#[test]
fn a_wide_title_is_clipped_at_its_column_and_not_at_its_first_space() {
    let (shown, used) = clipped(TITLE, 38);
    assert_eq!(shown.width(), used);
    assert!((36..=38).contains(&used), "{used}: {shown:?}");
    assert!(shown.ends_with('…'), "{shown:?}");
}

#[test]
fn clipping_english_still_ends_at_a_space() {
    assert_eq!(clipped("fix the build", 13), ("fix the build".into(), 13));
    assert_eq!(clipped("fix the build", 11), ("fix the …".into(), 9));
    assert_eq!(clipped("fix the build", 8), ("fix the…".into(), 8));
    assert_eq!(clipped("abcdefghij", 5), ("abcd…".into(), 5));
    assert_eq!(clipped("fix abcdefghij", 9), ("fix …".into(), 5));
}

#[test]
fn clipping_never_splits_a_joined_character_or_shows_less_than_before() {
    assert_eq!(
        clipped(&format!("家{FAMILY}{FAMILY}{FAMILY}"), 5).0,
        format!("家{FAMILY}…")
    );
    assert_eq!(clipped("e\u{301}e\u{301}e\u{301}", 2).0, "e\u{301}…");
    assert_eq!(clipped("中文abcdefghijkl", 9).0, "中文abcd…");
    assert_eq!(clipped("한국어 제목이 아주 깁니다", 12).0, "한국어 제목…");
}

fn paragraph(text: &str, cols: usize) -> Vec<String> {
    let mut pane = Pane::new(cols);
    pane.paragraph(Style::default(), text);
    pane.lines.iter().map(|l| l.to_string()).collect()
}

#[test]
fn a_wide_paragraph_without_spaces_wraps_inside_the_pane() {
    let text = QUESTION.repeat(2);
    let rows = paragraph(&text, 60);
    assert!(rows.len() > 1, "{rows:#?}");
    for row in &rows {
        assert!(row.trim_start().width() <= 57, "{row:?}");
        assert!(row.starts_with("  "), "{row:?}");
    }
    assert_eq!(joined(&rows), text);
    assert_no_row_starts_with_closing_punctuation(&rows);
}

#[test]
fn a_word_wider_than_the_pane_is_shown_to_its_end() {
    let path = "/a/very/long/path/that/has/no/spaces/and/is/wider/than/the/screen";
    let rows = paragraph(&format!("Saved to {path} just now."), 40);
    assert_eq!(rows[0], "  Saved to");
    assert_eq!(format!("{}{}", rows[1], rows[2]), path);
    assert_eq!(rows[3], "  just now.");
    assert!(rows.iter().all(|r| r.width() <= 40), "{rows:#?}");
    let fits = "/a/path/of/exactly/thirty/nine/letters_";
    assert_eq!(fits.width(), 39);
    assert_eq!(paragraph(fits, 40), [fits]);
}

#[test]
fn a_wide_skill_description_is_not_cut_in_line_mode() {
    let description =
        "把会议记录整理成要点并标出每一项的负责人和截止日期方便大家在下周例会之前核对进度";
    assert_eq!(description.width(), 80);
    let long = "好".repeat(60);
    let catalog = serde_json::json!({"skills": [
        {"invocation_name": "notes", "description": description, "source": {"source_scope": "workspace"}, "user_invocable": true},
        {"invocation_name": "long", "description": long, "source": {"source_scope": "workspace"}, "user_invocable": true},
        {"invocation_name": "ascii", "description": "a".repeat(100), "source": {"source_scope": "workspace"}, "user_invocable": true},
    ], "issues": []});
    let (tx, rx) = mpsc::channel::<KernelMsg>();
    let mut kernel = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Instant,
        std::sync::Arc::new(move |m| {
            let _ = tx.send(m);
        }),
    );
    kernel
        .json
        .insert(Slot::SkillCatalog, Ok(catalog.to_string()));
    kernel.json.insert(
        Slot::SkillOverrides,
        Ok(r#"{"states":[{"name":"notes","state":"on"},{"name":"long","state":"on"},{"name":"ascii","state":"on"}]}"#.into()),
    );
    let mut state = UiState::new(kernel.session_info(), 80, 24);
    let mut out = Vec::new();
    let mut reader = std::io::Cursor::new(b"/skills\n".to_vec());
    let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
        Ok(m) => Recv::Msg(m),
        Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
        Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
    };
    LineMode::new(&mut state, &mut kernel, 80)
        .run(&mut reader, &mut out, &mut recv)
        .unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(
        out.contains(&format!("/notes (project) {description}\n")),
        "{out}"
    );
    assert!(
        out.contains(&format!("/long (project) {}\n", "好".repeat(48))),
        "{out}"
    );
    assert!(
        out.contains(&format!("/ascii (project) {}\n", "a".repeat(96))),
        "{out}"
    );
}

fn held(command: &str) -> String {
    let mut d = Driver::new(
        "user q\nassistant a\nstream b\nend\n",
        100,
        30,
        Path::new("/work"),
    );
    d.advance(2);
    assert!(d.state.is_generating());
    d.event(Event::Paste(command.into()));
    d.event(key(KeyCode::Enter));
    d.state
        .transcript
        .cells()
        .iter()
        .find_map(|c| c.text.strip_suffix(HELD_COMMAND_NOTE).map(str::to_string))
        .unwrap_or_else(|| panic!("no held note"))
        .trim_end()
        .to_string()
}

#[test]
fn a_held_wide_command_takes_no_more_columns_than_an_english_one() {
    let wide = format!("/bug {}", "很".repeat(80));
    let shown = held(&wide);
    let command = shown.strip_suffix('…').expect("a cut command");
    assert!(command.width() <= 60, "{}: {shown}", command.width());
    assert!(command.width() >= 58, "{}: {shown}", command.width());

    let english = format!("/bug {}", "a".repeat(80));
    assert_eq!(held(&english), format!("{}…", &english[..60]));
}

#[test]
fn wrapped_wide_thinking_never_starts_a_row_with_closing_punctuation() {
    let thinking = "先看一下目录，再读配置。用户要的是报表（按部门），不是图表；所以第一步：找到导出的函数，然后改它的参数。最后跑一遍测试！";
    for width in 8..=60 {
        for end in thinking.char_indices().map(|(i, c)| i + c.len_utf8()) {
            let rows = view::thinking_rows(&thinking[..end], width);
            assert_no_row_starts_with_closing_punctuation(&rows);
            for (i, row) in rows.iter().enumerate() {
                assert!(row.width() <= width, "{width}: {rows:#?}");
                if i + 1 < rows.len() {
                    assert!(!row.ends_with('（'), "{width}: {rows:#?}");
                }
            }
        }
    }
}

#[test]
fn japanese_and_korean_thinking_wraps_inside_the_row() {
    assert_eq!(
        view::thinking_rows("ファイルを、確認します。", 10),
        ["ファイル", "を、確認し", "ます。"]
    );
    assert_eq!(
        view::thinking_rows("파일을 확인합니다.", 12),
        ["파일을 확인", "합니다."]
    );
}
