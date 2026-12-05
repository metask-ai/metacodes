use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::app::dispatch;
use metacodes_tui::demo::Script;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::transcript::Transcript;
use ratatui::Terminal;
use ratatui::backend::TestBackend;

fn key(code: KeyCode, modifiers: KeyModifiers) -> Event {
    Event::Key(KeyEvent::new(code, modifiers))
}

fn long_transcript(n: usize) -> Transcript {
    let mut t = Transcript::new();
    t.push(CellKind::Assistant, "L000 head");
    for i in 1..=n {
        t.append_to_last(&format!(
            "\nL{i:03} 中文 mixed English 内容，测试阅读位置 reading anchor {i}"
        ));
    }
    t
}

fn top_text(t: &Transcript, width: u16, height: u16) -> String {
    let vp = t.viewport(width, height);
    vp.lines.first().map(|l| l.text.clone()).unwrap_or_default()
}

#[test]
fn anchor_is_width_independent() {
    let mut t = long_transcript(120);
    t.page_up(100, 20);
    t.page_up(100, 20);
    let top = top_text(&t, 100, 20);
    let anchor = t.anchor().unwrap();
    t.append_to_last("\nmore");
    assert!(t.has_unseen());
    assert!(top_text(&t, 60, 20).starts_with(&top[..4]));
    assert_eq!(t.anchor(), Some(anchor));
    assert_eq!(top_text(&t, 100, 20), top);
}

#[test]
fn page_down_back_to_bottom_resumes_following() {
    let mut t = long_transcript(50);
    t.page_up(80, 10);
    assert!(!t.is_following());
    for _ in 0..20 {
        t.page_down(80, 10);
    }
    assert!(t.is_following());
    assert!(!t.has_unseen());
}

#[test]
fn page_up_at_top_stays_at_top() {
    let mut t = long_transcript(5);
    for _ in 0..5 {
        t.page_up(80, 4);
    }
    assert_eq!(top_text(&t, 80, 4), "L000 head");
}

fn state(script: &str) -> UiState {
    UiState::new(Script::parse(script).unwrap(), 80, 24)
}

#[test]
fn submit_appends_user_cell_and_clears_draft() {
    let mut s = state("");
    let now = Instant::now();
    dispatch(&mut s, Event::Paste("hello 世界".into()), now);
    let fx = dispatch(&mut s, key(KeyCode::Enter, KeyModifiers::NONE), now);
    assert_eq!(fx, vec![Effect::Redraw]);
    assert_eq!(s.composer.text(), "");
    assert_eq!(s.transcript.cells().last().unwrap().text, "hello 世界");
}

#[test]
fn newline_keys_do_not_submit() {
    let now = Instant::now();
    for ev in [
        key(KeyCode::Enter, KeyModifiers::SHIFT),
        key(KeyCode::Enter, KeyModifiers::ALT),
    ] {
        let mut s = state("");
        dispatch(&mut s, Event::Paste("a".into()), now);
        dispatch(&mut s, ev, now);
        assert_eq!(s.composer.text(), "a\n");
        assert!(s.transcript.cells().is_empty());
    }
}

#[test]
fn backslash_enter_inserts_newline() {
    let mut s = state("");
    let now = Instant::now();
    dispatch(&mut s, Event::Paste("a\\".into()), now);
    dispatch(&mut s, key(KeyCode::Enter, KeyModifiers::NONE), now);
    assert_eq!(s.composer.text(), "a\n");
    assert!(s.transcript.cells().is_empty());
}

#[test]
fn ctrl_j_submits_like_enter() {
    let mut s = state("");
    let now = Instant::now();
    dispatch(&mut s, Event::Paste("go".into()), now);
    dispatch(&mut s, key(KeyCode::Char('j'), KeyModifiers::CONTROL), now);
    assert_eq!(s.transcript.cells().len(), 1);
}

#[test]
fn ctrl_l_and_stderr_effects() {
    let mut s = state("stderr hello\n");
    let now = Instant::now();
    assert_eq!(
        dispatch(&mut s, key(KeyCode::Char('l'), KeyModifiers::CONTROL), now),
        vec![Effect::ClearAndRedraw]
    );
    assert_eq!(
        dispatch(&mut s, Event::Advance, now),
        vec![Effect::WriteStderr("hello".into()), Effect::Redraw]
    );
    assert_eq!(dispatch(&mut s, Event::Advance, now), vec![]);
}

#[test]
fn ctrl_c_clears_then_quits() {
    let mut s = state("");
    let now = Instant::now();
    dispatch(&mut s, Event::Paste("x".into()), now);
    let ctrl_c = key(KeyCode::Char('c'), KeyModifiers::CONTROL);
    assert_eq!(dispatch(&mut s, ctrl_c.clone(), now), vec![Effect::Redraw]);
    assert_eq!(dispatch(&mut s, ctrl_c, now), vec![Effect::Quit]);
}

#[test]
fn script_parses_escapes_and_rejects_unknown_steps() {
    let mut script = Script::parse("assistant a\\nb\\\\c\n# note\nstream x\n").unwrap();
    assert_eq!(script.len(), 2);
    assert_eq!(
        script.advance(),
        Some(metacodes_tui::demo::Step::Push(
            CellKind::Assistant,
            "a\nb\\c".into()
        ))
    );
    assert!(Script::parse("bogus line\n").is_err());
}

fn render(script: &str, steps: usize, draft: &str, w: u16, h: u16) -> String {
    let mut s = UiState::new(Script::parse(script).unwrap(), w, h);
    let now = Instant::now();
    for _ in 0..steps {
        dispatch(&mut s, Event::Advance, now);
    }
    if !draft.is_empty() {
        dispatch(&mut s, Event::Paste(draft.into()), now);
    }
    let mut term = Terminal::new(TestBackend::new(w, h)).unwrap();
    term.draw(|f| metacodes_tui::view::render(&s, f)).unwrap();
    term.backend().to_string()
}

const SNAP: &str = "user 你好，帮我看看这个很长的问题，它会在窄屏上折行，看看提示符后面的缩进对不对\nassistant 好的。This is a long English sentence mixed with 中文字符 that must wrap on a sixty column screen without breaking words in half.\ncode let x = 1;\n";

#[test]
fn snapshot_80x24() {
    insta::assert_snapshot!(render(SNAP, 3, "草稿第一行\n第二行", 80, 24));
}

#[test]
fn snapshot_60x20() {
    insta::assert_snapshot!(render(
        SNAP,
        3,
        "很长很长的草稿内容会在六十列的输入框里折行显示出来看看光标和折行是否正确",
        60,
        20
    ));
}
