#![cfg(unix)]

mod common;

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::MutexGuard;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::run::Pending;
use metacodes_tui::app::run::finish_terminal_job;
use metacodes_tui::app::terminal::EditOutcome;
use metacodes_tui::app::terminal::EditTarget;
use metacodes_tui::app::terminal::edited;
use metacodes_tui::app::terminal::run_editor;

static ENV: Mutex<()> = Mutex::new(());

fn env_lock() -> MutexGuard<'static, ()> {
    ENV.lock().unwrap_or_else(|e| e.into_inner())
}

fn clear_editors() {
    unsafe {
        std::env::remove_var("VISUAL");
        std::env::remove_var("EDITOR");
    }
}

fn set_var(name: &str, value: &Path) {
    unsafe {
        std::env::set_var(name, value);
    }
}

fn fake_editor(dir: &Path, name: &str, body: &str) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

fn draft_driver(dir: &Path, draft: &str) -> Driver {
    let mut d = Driver::new("await-input\nend\n", 80, 24, dir);
    d.event(Event::Paste(draft.into()));
    d
}

fn last_text(d: &Driver) -> String {
    d.state.transcript.cells().last().unwrap().text.clone()
}

#[test]
fn ctrl_g_without_an_editor_says_so_and_keeps_the_draft() {
    let _env = env_lock();
    clear_editors();
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(
        run_editor(&EditTarget::Draft, "draft"),
        EditOutcome::NoEditor
    );
    let mut d = draft_driver(dir.path(), "draft");
    let cells_before = d.state.transcript.cells().len();
    let outcome = EditOutcome::NoEditor;
    let fx = edited(&mut d.state, EditTarget::Draft, outcome);
    assert_eq!(d.state.composer.text(), "draft");
    assert_eq!(d.state.transcript.cells().len(), cells_before + 1);
    assert!(
        last_text(&d).contains("$VISUAL/$EDITOR not set"),
        "{}",
        last_text(&d)
    );
    assert!(!fx.contains(&Effect::ClearAndRedraw), "{fx:?}");
}

#[test]
fn ctrl_g_without_an_editor_does_not_clear_the_screen() {
    let dir = tempfile::tempdir().unwrap();
    let effect = Effect::ExternalEdit {
        target: EditTarget::Draft,
        text: "draft".into(),
    };
    let mut d = draft_driver(dir.path(), "draft");
    let mut pending = Pending::default();
    finish_terminal_job(
        &mut d.state,
        &effect,
        Some(Event::Edited {
            target: EditTarget::Draft,
            outcome: EditOutcome::NoEditor,
        }),
        &mut d.kernel,
        &mut pending,
    );
    assert!(!pending.clear);
    let mut pending = Pending::default();
    finish_terminal_job(
        &mut d.state,
        &effect,
        Some(Event::Edited {
            target: EditTarget::Draft,
            outcome: EditOutcome::Text("edited".into()),
        }),
        &mut d.kernel,
        &mut pending,
    );
    assert!(pending.clear);
}

#[test]
fn the_editor_saves_the_draft_and_its_text_replaces_it() {
    let _env = env_lock();
    clear_editors();
    let dir = tempfile::tempdir().unwrap();
    let editor = fake_editor(
        dir.path(),
        "save.sh",
        r#"printf 'line one\nline two\n' > "$1""#,
    );
    set_var("VISUAL", &editor);
    let outcome = run_editor(&EditTarget::Draft, "draft");
    clear_editors();
    assert_eq!(outcome, EditOutcome::Text("line one\nline two".into()));
    let mut d = draft_driver(dir.path(), "draft");
    d.event(Event::Edited {
        target: EditTarget::Draft,
        outcome,
    });
    assert_eq!(d.state.composer.text(), "line one\nline two");
}

#[test]
fn editor_is_taken_from_editor_when_visual_is_not_set() {
    let _env = env_lock();
    clear_editors();
    let dir = tempfile::tempdir().unwrap();
    let editor = fake_editor(dir.path(), "fallback.sh", r#"printf 'from editor' > "$1""#);
    set_var("EDITOR", &editor);
    let outcome = run_editor(&EditTarget::Draft, "draft");
    clear_editors();
    assert_eq!(outcome, EditOutcome::Text("from editor".into()));
}

#[test]
fn a_non_zero_editor_exit_keeps_the_draft_untouched() {
    let _env = env_lock();
    clear_editors();
    let dir = tempfile::tempdir().unwrap();
    let editor = fake_editor(
        dir.path(),
        "cancel.sh",
        r#"printf 'half typed' > "$1"; exit 3"#,
    );
    set_var("VISUAL", &editor);
    let outcome = run_editor(&EditTarget::Draft, "draft");
    clear_editors();
    assert_eq!(outcome, EditOutcome::Status(3));
    let mut d = draft_driver(dir.path(), "draft");
    let fx = edited(&mut d.state, EditTarget::Draft, outcome);
    assert_eq!(d.state.composer.text(), "draft");
    assert!(last_text(&d).contains("draft kept"), "{}", last_text(&d));
    assert!(fx.contains(&Effect::ClearAndRedraw), "{fx:?}");
}

#[test]
fn an_editor_killed_by_a_signal_reports_128_plus_the_signal_number() {
    let _env = env_lock();
    clear_editors();
    let dir = tempfile::tempdir().unwrap();
    let editor = fake_editor(dir.path(), "killed.sh", "kill -TERM $$");
    set_var("VISUAL", &editor);
    let outcome = run_editor(&EditTarget::Draft, "draft");
    clear_editors();
    assert_eq!(outcome, EditOutcome::Status(143));
}

#[test]
fn a_non_zero_note_exit_keeps_the_note() {
    let _env = env_lock();
    clear_editors();
    let dir = tempfile::tempdir().unwrap();
    let editor = fake_editor(dir.path(), "note.sh", r#"printf 'changed' > "$1"; exit 2"#);
    set_var("EDITOR", &editor);
    let outcome = run_editor(&EditTarget::Note, "x");
    clear_editors();
    assert_eq!(outcome, EditOutcome::Status(2));
    let mut d = Driver::new(&format!("user q\n{PREVIEW}\nend\n"), 80, 24, dir.path());
    d.advance(2);
    d.event(key(KeyCode::Char('n')));
    d.event(key(KeyCode::Char('x')));
    d.event(Event::Edited {
        target: EditTarget::Note,
        outcome,
    });
    let lines: Vec<String> = metacodes_tui::view::dialog::lines(&d.state, 80)
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect();
    assert!(lines.iter().any(|l| l.contains("x")), "{lines:#?}");
    assert!(!lines.iter().any(|l| l.contains("changed")), "{lines:#?}");
}

const PREVIEW: &str = r#"ask [{"question":"Pick a layout","header":"Layout","multi":false,"options":[{"label":"Grid","description":"","preview":"a\nb"},{"label":"List","description":"","preview":""}]}]"#;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

#[test]
fn the_buffer_path_is_quoted_for_the_shell() {
    let _env = env_lock();
    clear_editors();
    let base = tempfile::tempdir().unwrap();
    let tmp = base.path().join("it's a $HOME \"dir\" `x`");
    std::fs::create_dir_all(&tmp).unwrap();
    let editor = fake_editor(base.path(), "quoted.sh", r#"printf 'quoted' > "$1""#);
    let old = std::env::var_os("TMPDIR");
    unsafe {
        std::env::set_var("TMPDIR", &tmp);
    }
    set_var("VISUAL", &editor);
    let outcome = run_editor(&EditTarget::Draft, "draft");
    clear_editors();
    unsafe {
        match old {
            Some(value) => std::env::set_var("TMPDIR", value),
            None => std::env::remove_var("TMPDIR"),
        }
    }
    assert_eq!(outcome, EditOutcome::Text("quoted".into()));
}
