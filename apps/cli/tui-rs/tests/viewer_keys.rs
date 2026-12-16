mod common;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::viewer::Viewer;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;

fn text_message(role: &str, text: &str) -> SavedMessage {
    SavedMessage {
        index: 0,
        role: role.into(),
        origin: String::new(),
        blocks: vec![SavedBlock {
            kind: "text".into(),
            text: text.into(),
            ..Default::default()
        }],
    }
}

fn long_conversation(n: usize) -> Vec<SavedMessage> {
    (0..n)
        .map(|i| text_message("assistant", &format!("paragraph {i} with some words")))
        .collect()
}

fn viewer_at(messages: &[SavedMessage], top: usize) -> Viewer {
    let mut v = Viewer::build(messages, 80);
    v.top = Some(top);
    v
}

fn viewer_driver(dir: &std::path::Path, viewer: Viewer) -> Driver {
    let mut d = Driver::new("user go\nassistant done\nend\n", 80, 20, dir);
    d.state.viewer = Some(viewer);
    d
}

fn press(d: &mut Driver, code: KeyCode, modifiers: KeyModifiers) {
    d.event(Event::Key(KeyEvent::new(code, modifiers)));
}

#[test]
fn space_pages_the_transcript_viewer_by_a_screenful() {
    let dir = tempfile::tempdir().unwrap();
    let msgs = long_conversation(60);
    let mut d = viewer_driver(dir.path(), viewer_at(&msgs, 0));
    press(&mut d, KeyCode::Char(' '), KeyModifiers::NONE);
    let v = d.state.viewer.as_ref().unwrap();
    assert_eq!(v.top(80, 20), Viewer::view_rows(20));
}

#[test]
fn shift_g_and_alt_g_do_not_jump_to_the_top_or_bottom() {
    let dir = tempfile::tempdir().unwrap();
    let msgs = long_conversation(60);
    let mut d = viewer_driver(dir.path(), viewer_at(&msgs, 5));
    press(&mut d, KeyCode::Char('g'), KeyModifiers::SHIFT);
    assert_eq!(d.state.viewer.as_ref().unwrap().top(80, 20), 5);
    press(&mut d, KeyCode::Char('G'), KeyModifiers::ALT);
    assert_eq!(d.state.viewer.as_ref().unwrap().top(80, 20), 5);
}

#[test]
fn prompt_jumps_only_find_real_user_prompts() {
    let msgs = vec![text_message("assistant", "a ❯ b inside the answer")];
    let v = Viewer::build(&msgs, 80);
    assert!(v.prompts(80).is_empty());
}

fn tool_result(content: &str) -> SavedMessage {
    SavedMessage {
        index: 0,
        role: "user".into(),
        origin: String::new(),
        blocks: vec![SavedBlock {
            kind: "tool_result".into(),
            tool_use_id: "t1".into(),
            content: content.into(),
            ..Default::default()
        }],
    }
}

#[test]
fn a_resize_reflows_the_open_transcript_viewer() {
    let dir = tempfile::tempdir().unwrap();
    let msgs = vec![tool_result(&"y".repeat(300))];
    let mut d = viewer_driver(dir.path(), Viewer::build(&msgs, 80));
    d.event(Event::Resize(30, 20));
    let open = d.state.viewer.as_ref().unwrap();
    let fresh = Viewer::build(&msgs, 30);
    assert_eq!(open.doc.plain_lines(30), fresh.doc.plain_lines(30));
}

#[test]
fn a_resize_keeps_the_same_text_at_the_top_of_the_viewer() {
    let dir = tempfile::tempdir().unwrap();
    let words: Vec<String> = (0..600).map(|i| format!("w{i:03}")).collect();
    let msgs = vec![text_message("assistant", &words.join(" "))];
    let mut v = Viewer::build(&msgs, 80);
    let lines = v.doc.plain_lines(80);
    let index = (20..lines.len())
        .find(|&i| lines[i].split_whitespace().next().is_some())
        .unwrap();
    v.top = Some(index);
    let token = lines[index].split_whitespace().next().unwrap().to_string();
    let mut d = viewer_driver(dir.path(), v);
    d.event(Event::Resize(30, 20));
    let open = d.state.viewer.as_ref().unwrap();
    let top = open.top.unwrap();
    let line = open.doc.plain_lines(30)[top].clone();
    assert!(line.contains(&token), "top line {line:?} lost {token:?}");
}

#[test]
fn alt_q_and_alt_esc_do_not_close_the_viewer_but_plain_q_and_esc_do() {
    let dir = tempfile::tempdir().unwrap();
    let msgs = long_conversation(60);
    let mut d = viewer_driver(dir.path(), viewer_at(&msgs, 0));
    press(&mut d, KeyCode::Char('q'), KeyModifiers::ALT);
    assert!(d.state.viewer.is_some(), "Alt+q closed the viewer");
    press(&mut d, KeyCode::Esc, KeyModifiers::ALT);
    assert!(d.state.viewer.is_some(), "Alt+Esc closed the viewer");
    press(&mut d, KeyCode::Char('q'), KeyModifiers::NONE);
    assert!(d.state.viewer.is_none(), "plain q should close the viewer");

    let mut d = viewer_driver(dir.path(), viewer_at(&msgs, 0));
    press(&mut d, KeyCode::Esc, KeyModifiers::NONE);
    assert!(
        d.state.viewer.is_none(),
        "plain Esc should close the viewer"
    );
}
