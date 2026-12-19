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

#[test]
fn a_planted_link_at_the_old_buffer_path_is_not_followed() {
    let _env = env_lock();
    clear_editors();
    let base = tempfile::tempdir().unwrap();
    let victim = base.path().join("victim");
    std::fs::write(&victim, "keep").unwrap();
    let planted = base
        .path()
        .join(format!("metacodes-edit-buffer-{}.txt", std::process::id()));
    std::os::unix::fs::symlink(&victim, &planted).unwrap();
    let editor = fake_editor(base.path(), "planted.sh", r#"printf 'edited' > "$1""#);
    let old = std::env::var_os("TMPDIR");
    unsafe {
        std::env::set_var("TMPDIR", base.path());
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
    assert_eq!(outcome, EditOutcome::Text("edited".into()));
    assert_eq!(std::fs::read_to_string(&victim).unwrap(), "keep");
}

#[test]
fn the_buffer_lives_in_a_directory_only_the_user_can_enter() {
    let _env = env_lock();
    clear_editors();
    let base = tempfile::tempdir().unwrap();
    std::fs::set_permissions(base.path(), std::fs::Permissions::from_mode(0o777)).unwrap();
    let report = base.path().join("report");
    let editor = fake_editor(
        base.path(),
        "where.sh",
        &format!(
            "ls -ld \"$(dirname \"$1\")\" | cut -c1-10 > '{}'\nprintf 'ok' > \"$1\"",
            report.display()
        ),
    );
    let old = std::env::var_os("TMPDIR");
    unsafe {
        std::env::set_var("TMPDIR", base.path());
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
    assert_eq!(outcome, EditOutcome::Text("ok".into()));
    assert_eq!(
        std::fs::read_to_string(&report).unwrap().trim(),
        "drwx------"
    );
    let left: Vec<_> = std::fs::read_dir(base.path())
        .unwrap()
        .filter_map(|e| e.ok())
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with("metacodes-edit-buffer-"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

#[test]
fn an_editor_with_arguments_still_runs_through_the_shell() {
    let _env = env_lock();
    clear_editors();
    let dir = tempfile::tempdir().unwrap();
    let editor = fake_editor(dir.path(), "args.sh", r#"printf '%s' "$1" > "$2""#);
    unsafe {
        std::env::set_var("VISUAL", format!("'{}' --wait", editor.display()));
    }
    let outcome = run_editor(&EditTarget::Draft, "draft");
    clear_editors();
    assert_eq!(outcome, EditOutcome::Text("--wait".into()));
}

#[test]
fn a_memory_file_path_is_quoted_for_the_shell() {
    let _env = env_lock();
    clear_editors();
    let dir = tempfile::tempdir().unwrap();
    let target = dir.path().join("it's $HOME `x`").join("MEMORY.md");
    let editor = fake_editor(dir.path(), "memory.sh", r#"printf 'noted' > "$1""#);
    set_var("EDITOR", &editor);
    let outcome = run_editor(&EditTarget::Memory(target.clone()), "");
    clear_editors();
    assert_eq!(outcome, EditOutcome::Status(0));
    assert_eq!(std::fs::read_to_string(&target).unwrap(), "noted");
}

#[test]
fn a_command_line_editor_without_a_script_runs_through_the_shell() {
    let _env = env_lock();
    clear_editors();
    let dir = tempfile::tempdir().unwrap();
    let source = dir.path().join("source");
    std::fs::write(&source, "from cp").unwrap();
    unsafe {
        std::env::set_var("VISUAL", format!("cp '{}'", source.display()));
    }
    let outcome = run_editor(&EditTarget::Draft, "draft");
    clear_editors();
    assert_eq!(outcome, EditOutcome::Text("from cp".into()));
}
