mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use metacodes_tui::app::Event;
use metacodes_tui::app::dispatch;
use ratatui::Terminal;
use ratatui::backend::TestBackend;

fn screen(d: &Driver) -> String {
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| metacodes_tui::view::render(&d.state, f))
        .unwrap();
    let cursor = term.get_cursor_position().ok();
    format!("{}\ncursor: {cursor:?}", term.backend())
}

fn driver(script: &str, w: u16, h: u16, steps: usize, draft: &str) -> Driver {
    let mut d = Driver::new(script, w, h, Path::new("/work/project"));
    d.advance(steps);
    if !draft.is_empty() {
        d.event(Event::Paste(draft.into()));
    }
    d
}

const CONVERSATION: &str = "user 你好，帮我看看这个很长的问题，它会在窄屏上折行，看看提示符后面的缩进对不对\nassistant 好的。This is a long English sentence mixed with 中文字符 that must wrap on a sixty column screen without breaking words in half.\ntool Read {\"file_path\":\"src/main.rs\"}\nresult fn main() {}\nassistant 读完了。\nend\n";

#[test]
fn idle_80x24() {
    let d = driver(CONVERSATION, 80, 24, 6, "");
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn idle_60x20_with_draft() {
    let d = driver(
        CONVERSATION,
        60,
        20,
        6,
        "很长很长的草稿内容会在六十列的输入框里折行显示出来看看光标和折行是否正确",
    );
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn multiline_draft_80x24() {
    let d = driver(CONVERSATION, 80, 24, 6, "草稿第一行\n第二行");
    let mut settings = insta::Settings::clone_current();
    if metacodes_tui::text::ENTER_SIGN_IS_WIDE {
        settings.set_snapshot_suffix("windows");
    }
    settings.bind(|| insta::assert_snapshot!(screen(&d)));
}

#[test]
fn very_long_line_60x20() {
    let long = "超长行".repeat(40) + &"x".repeat(150);
    let script = format!("user {long}\nassistant {long}\nend\n");
    let d = driver(&script, 60, 20, 3, "");
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn generating_80x24() {
    let mut d = driver(
        "user 生成期的布局\nthink 第一行思考\\n第二行思考\\n第三行思考\\n第四行思考\nusage 5 4321\n",
        80,
        24,
        3,
        "",
    );
    d.event(Event::Paste("排队的消息".into()));
    d.event(Event::Key(crossterm::event::KeyEvent::new(
        crossterm::event::KeyCode::Enter,
        crossterm::event::KeyModifiers::NONE,
    )));
    let later = d.state.clock + Duration::from_millis(5_300);
    dispatch(&mut d.state, Event::Tick, later);
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn generating_60x20_scrolled_with_new_content() {
    let mut script = String::from("user 翻页\nassistant L000\n");
    for i in 1..40 {
        script.push_str(&format!("stream \\nL{i:03} 第{i}行\n"));
    }
    let mut d = driver(&script, 60, 20, 20, "");
    d.event(Event::Key(crossterm::event::KeyEvent::new(
        crossterm::event::KeyCode::PageUp,
        crossterm::event::KeyModifiers::NONE,
    )));
    d.advance(5);
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn permission_80x24() {
    let args = (1..=14)
        .map(|i| format!("line {i}"))
        .collect::<Vec<_>>()
        .join("\\n");
    let d = driver(
        &format!("user 删掉\npermission-hard Bash {args}\n"),
        80,
        24,
        2,
        "",
    );
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn permission_60x20() {
    let d = driver(
        "user 改文件\npermission Edit {\"file_path\":\"src/中文路径.rs\",\"old\":\"a\",\"new\":\"b\"}\n",
        60,
        20,
        2,
        "",
    );
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn ask_question_60x20() {
    let d = driver(
        r#"user 问我
ask [{"question":"用哪种颜色？","header":"颜色","multi":false,"options":[{"label":"红色","description":"暖色调","preview":""},{"label":"Green","description":"","preview":""}]}]
"#,
        60,
        20,
        2,
        "",
    );
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn ask_two_questions_80x24() {
    let d = driver(
        r#"user 问两个
ask [{"question":"Which color?","header":"Color","multi":false,"options":[{"label":"Red","description":"","preview":""}]},{"question":"Sizes?","header":"Size","multi":true,"options":[{"label":"S","description":"","preview":""}]}]
"#,
        80,
        24,
        2,
        "",
    );
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn exit_hint_and_esc_notice_80x24() {
    let mut d = driver("", 80, 24, 0, "草稿");
    d.event(Event::Key(crossterm::event::KeyEvent::new(
        crossterm::event::KeyCode::Esc,
        crossterm::event::KeyModifiers::NONE,
    )));
    let esc = screen(&d);
    d.event(Event::Key(crossterm::event::KeyEvent::new(
        crossterm::event::KeyCode::Char('c'),
        crossterm::event::KeyModifiers::CONTROL,
    )));
    insta::assert_snapshot!(format!("{esc}\n\n{}", screen(&d)));
}

#[test]
fn copy_notices_above_the_box_60x12() {
    use metacodes_tui::term::clipboard::CopyNotice;
    let chars = std::num::NonZeroUsize::new(2_207).unwrap();
    let mut screens = Vec::new();
    for notice in [
        CopyNotice::SystemClipboard { chars },
        CopyNotice::TerminalClipboard { chars },
        CopyNotice::TmuxDropped,
    ] {
        let mut d = driver("", 60, 12, 0, "");
        d.event(Event::Copied(Some(notice)));
        screens.push(screen(&d));
    }
    insta::assert_snapshot!(screens.join("\n\n"));
}

#[test]
fn copy_notices_fit_a_narrow_terminal() {
    use metacodes_tui::term::clipboard::CopyNotice;
    use unicode_width::UnicodeWidthStr;
    let chars = std::num::NonZeroUsize::new(2_207).unwrap();
    let notices = [
        CopyNotice::SystemClipboard { chars },
        CopyNotice::TerminalClipboard { chars },
        CopyNotice::TmuxDropped,
    ];
    for (width, expected) in [
        (
            40,
            [
                "✓ Copied 2,207 chars",
                "✓ Sent 2,207 chars",
                "! tmux: set-clipboard on",
            ],
        ),
        (
            20,
            [
                "✓ Copied 2,207 chars",
                "✓ Sent 2,207 chars",
                "! set-clipboard on",
            ],
        ),
    ] {
        for (notice, text) in notices.into_iter().zip(expected) {
            let mut d = driver("", width, 12, 0, "");
            d.event(Event::Copied(Some(notice)));
            assert_eq!(d.notice().as_deref(), Some(text), "{width} columns");
            let y = usize::from(metacodes_tui::view::layout(&d.state).notice.y);
            let rows = d.rows();
            assert!(rows[y].ends_with(text), "{width}: {:?}", rows[y]);
            assert!(rows[y + 1].starts_with('─'), "{width}: {:?}", rows[y + 1]);
            assert!(rows.iter().all(|r| r.width() <= usize::from(width)));
        }
    }
}

#[test]
fn a_notice_wider_than_every_form_is_cut_by_display_width() {
    use metacodes_tui::app::fit_notice;
    use metacodes_tui::term::clipboard::CopyNotice;
    let chars = std::num::NonZeroUsize::new(1_234_567).unwrap();
    assert_eq!(
        fit_notice(CopyNotice::SystemClipboard { chars }.forms(), 8),
        "✓ 1,234,"
    );
    assert_eq!(
        fit_notice(CopyNotice::TerminalClipboard { chars }.forms(), 17),
        "✓ 1,234,567 chars"
    );
    assert_eq!(fit_notice(vec!["中文中文".to_string()], 5), "中文");
    assert_eq!(fit_notice(CopyNotice::TmuxDropped.forms(), 0), "");
}
