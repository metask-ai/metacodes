mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::composer::complete::Args;
use metacodes_tui::composer::complete::SlashCmd;

fn press(state: &mut UiState, code: KeyCode, mods: KeyModifiers) -> Vec<Effect> {
    let now = state.clock;
    metacodes_tui::app::dispatch(state, Event::Key(KeyEvent::new(code, mods)), now)
}

fn tap(state: &mut UiState, code: KeyCode) -> Vec<Effect> {
    press(state, code, KeyModifiers::NONE)
}

fn press_repeat(state: &mut UiState, code: KeyCode) -> Vec<Effect> {
    let now = state.clock;
    metacodes_tui::app::dispatch(
        state,
        Event::Key(KeyEvent::new_with_kind(
            code,
            KeyModifiers::NONE,
            KeyEventKind::Repeat,
        )),
        now,
    )
}

fn settle(state: &mut UiState) {
    state.clock += Duration::from_secs(1);
    let now = state.clock;
    metacodes_tui::app::dispatch(state, Event::Tick, now);
}

fn type_str(state: &mut UiState, text: &str) {
    for ch in text.chars() {
        let mods = if ch.is_ascii_uppercase() {
            KeyModifiers::SHIFT
        } else {
            KeyModifiers::NONE
        };
        press(state, KeyCode::Char(ch), mods);
    }
    settle(state);
}

fn paste(state: &mut UiState, text: &str) {
    let now = state.clock;
    metacodes_tui::app::dispatch(state, Event::Paste(text.to_string()), now);
}

fn sent(effects: &[Effect]) -> Option<String> {
    effects.iter().find_map(|fx| match fx {
        Effect::RunInput(text) => Some(text.clone()),
        _ => None,
    })
}

fn driver(cwd: &Path) -> Driver {
    Driver::new("", 100, 30, cwd)
}

fn row(name: &str, arg_of: &'static str) -> SlashCmd {
    SlashCmd {
        name: Box::leak(name.to_string().into_boxed_str()),
        desc: "forget a key",
        hint: "",
        args: Args::None,
        hidden: false,
        arg_of,
        needs_preview: 0,
    }
}

fn logout_row_filled(cwd: &Path) -> Driver {
    let mut d = driver(cwd);
    d.state.slash_rows = vec![row("/logout openrouter", "/logout")];
    type_str(&mut d.state, "/logout");
    tap(&mut d.state, KeyCode::Tab);
    tap(&mut d.state, KeyCode::Enter);
    d
}

fn menu_text(state: &UiState) -> String {
    metacodes_tui::view::menu_lines(state, 80)
        .iter()
        .map(|line| {
            line.spans
                .iter()
                .map(|s| s.content.as_ref())
                .collect::<String>()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn long_paste() -> String {
    (0..6)
        .map(|i| format!("line {i} with some padding to be a large paste block"))
        .collect::<Vec<_>>()
        .join("\n")
}

#[test]
fn logout_tab_enter_never_runs_a_provider_forget_row() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.slash_rows = vec![row("/logout openrouter", "/logout")];
    type_str(&mut d.state, "/logout");
    tap(&mut d.state, KeyCode::Tab);
    tap(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "/logout openrouter");
}

#[test]
fn a_second_enter_in_the_same_batch_does_not_run_a_logout_row() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = logout_row_filled(dir.path());
    tap(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "/logout openrouter");
}

#[test]
fn at_completion_of_a_file_then_enter_sends_instead_of_repeating() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "a").unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "@al");
    tap(&mut d.state, KeyCode::Tab);
    assert_eq!(d.state.composer.text(), "@alpha.txt");
    let effects = tap(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "");
    assert_eq!(sent(&effects).as_deref(), Some("@alpha.txt"));
}

#[test]
fn at_completion_works_on_the_second_line() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "a").unwrap();
    let mut d = driver(dir.path());
    paste(&mut d.state, "first line\n@al");
    tap(&mut d.state, KeyCode::Tab);
    assert_eq!(d.state.composer.text(), "first line\n@alpha.txt");
}

#[test]
fn at_menu_keeps_the_highlighted_row_on_screen() {
    let dir = tempfile::tempdir().unwrap();
    for i in 0..12 {
        std::fs::write(dir.path().join(format!("f{i:02}.txt")), "x").unwrap();
    }
    let mut d = driver(dir.path());
    type_str(&mut d.state, "@f");
    for _ in 0..11 {
        tap(&mut d.state, KeyCode::Down);
    }
    let shown = menu_text(&d.state);
    assert!(
        shown.contains("+ f11.txt"),
        "highlighted row missing:\n{shown}"
    );
}

#[test]
fn at_menu_stays_open_inside_a_directory_whose_name_has_a_space() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("my dir")).unwrap();
    std::fs::write(dir.path().join("my dir").join("inner.txt"), "x").unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "@my");
    tap(&mut d.state, KeyCode::Tab);
    assert_eq!(d.state.composer.text(), "@\"my dir/");
    assert!(
        !d.state.at_menu().is_empty(),
        "menu closed after inserting a directory with a space"
    );
    tap(&mut d.state, KeyCode::Tab);
    assert_eq!(d.state.composer.text(), "@\"my dir/inner.txt\"");
}

#[test]
fn a_directory_with_a_space_is_sent_as_a_quoted_reference() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("my dir")).unwrap();
    std::fs::write(dir.path().join("my dir").join("inner.txt"), "x").unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "@my");
    tap(&mut d.state, KeyCode::Tab);
    tap(&mut d.state, KeyCode::Tab);
    let effects = tap(&mut d.state, KeyCode::Enter);
    assert_eq!(sent(&effects).as_deref(), Some("@\"my dir/inner.txt\""));
}

#[test]
fn shell_mode_enter_expands_pasted_blocks_before_running() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.state_root = Some(root.path().to_path_buf());
    let block = long_paste();
    type_str(&mut d.state, "!");
    paste(&mut d.state, &block);
    let effects = tap(&mut d.state, KeyCode::Enter);
    let command = effects.iter().find_map(|fx| match fx {
        Effect::RunShell(cmd) => Some(cmd.clone()),
        _ => None,
    });
    let command = command.expect("shell command runs");
    assert!(
        !command.contains("[Pasted text #"),
        "placeholder reached shell: {command}"
    );
    assert!(command.contains("line 5 with some padding"));
}

#[test]
fn shell_mode_slash_is_a_shell_command_not_a_tui_command() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "!/clear");
    let effects = tap(&mut d.state, KeyCode::Enter);
    assert!(
        effects
            .iter()
            .any(|fx| matches!(fx, Effect::RunShell(cmd) if cmd == "/clear")),
        "!/clear did not run as shell"
    );
}

#[test]
fn shell_mode_tab_completes_an_absolute_path() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("zzfile.txt"), "x").unwrap();
    let mut d = driver(dir.path());
    let base = metacodes_tui::kernel::real_path(dir.path()).unwrap();
    type_str(&mut d.state, "!");
    let typed = base.join("zz").display().to_string();
    type_str(&mut d.state, &typed);
    tap(&mut d.state, KeyCode::Tab);
    assert_eq!(
        d.state.composer.text(),
        base.join("zzfile.txt").display().to_string()
    );
}

#[test]
fn backspace_on_a_pasted_block_removes_the_whole_placeholder() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.state_root = Some(root.path().to_path_buf());
    paste(&mut d.state, &long_paste());
    assert!(d.state.composer.text().starts_with("[Pasted text #1"));
    tap(&mut d.state, KeyCode::Backspace);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn undo_keeps_a_pasted_block_atomic() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.state_root = Some(root.path().to_path_buf());
    paste(&mut d.state, &long_paste());
    type_str(&mut d.state, "x");
    press(&mut d.state, KeyCode::Char('_'), KeyModifiers::CONTROL);
    assert!(d.state.composer.text().starts_with("[Pasted text #1"));
    tap(&mut d.state, KeyCode::Backspace);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn completing_after_a_pasted_block_keeps_the_block_atomic() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "a").unwrap();
    let mut d = driver(dir.path());
    d.state.state_root = Some(root.path().to_path_buf());
    paste(&mut d.state, &long_paste());
    type_str(&mut d.state, " @al");
    tap(&mut d.state, KeyCode::Tab);
    for _ in 0.." @alpha.txt".len() {
        tap(&mut d.state, KeyCode::Left);
    }
    tap(&mut d.state, KeyCode::Backspace);
    assert_eq!(d.state.composer.text(), " @alpha.txt");
}

#[test]
fn a_block_pasted_after_a_completion_still_expands_on_submit() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "a").unwrap();
    let mut d = driver(dir.path());
    d.state.state_root = Some(root.path().to_path_buf());
    paste(&mut d.state, &long_paste());
    type_str(&mut d.state, " @al");
    tap(&mut d.state, KeyCode::Tab);
    type_str(&mut d.state, " ");
    paste(
        &mut d.state,
        "second block line 0\nline 1\nline 2\nline 3\nline 4",
    );
    let effects = tap(&mut d.state, KeyCode::Enter);
    let text = sent(&effects).expect("input is sent");
    assert!(
        text.contains("line 5 with some padding"),
        "first block lost: {text}"
    );
    assert!(
        text.contains("second block line 0"),
        "second block lost: {text}"
    );
    assert!(!text.contains("[Pasted text #"), "placeholder left: {text}");
}

#[test]
fn a_block_after_a_deleted_one_still_expands_on_submit() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.state_root = Some(root.path().to_path_buf());
    paste(&mut d.state, &long_paste());
    tap(&mut d.state, KeyCode::Backspace);
    let second = format!("second block {}", long_paste());
    paste(&mut d.state, &second);
    let effects = tap(&mut d.state, KeyCode::Enter);
    let text = sent(&effects).expect("input is sent");
    assert!(
        text.contains("second block line 0"),
        "second block lost: {text}"
    );
    assert!(!text.contains("[Pasted text #"), "placeholder left: {text}");
}

#[test]
fn a_typed_placeholder_for_a_paste_from_an_older_session_is_sent_as_typed() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let pastes = root.path().join("pastes");
    std::fs::create_dir_all(&pastes).unwrap();
    std::fs::write(
        pastes.join("1.txt"),
        "old one\nold two\nold three\nold four\nold five\n",
    )
    .unwrap();
    let mut d = driver(dir.path());
    d.state.state_root = Some(root.path().to_path_buf());
    type_str(&mut d.state, "[Pasted text #1 +5 lines]");
    let effects = tap(&mut d.state, KeyCode::Enter);
    assert_eq!(sent(&effects).as_deref(), Some("[Pasted text #1 +5 lines]"));
}

#[test]
fn uppercase_ctrl_letter_from_caps_lock_still_clears_the_draft() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "abc");
    press(&mut d.state, KeyCode::Char('C'), KeyModifiers::CONTROL);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn ctrl_i_completes_an_at_reference_like_tab() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "a").unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "@al");
    press(&mut d.state, KeyCode::Char('i'), KeyModifiers::CONTROL);
    assert_eq!(d.state.composer.text(), "@alpha.txt");
}

#[test]
fn an_i_typed_plain_or_with_alt_or_shift_is_never_taken_for_tab() {
    use metacodes_tui::composer::normalize_key;
    for mods in [
        KeyModifiers::NONE,
        KeyModifiers::SHIFT,
        KeyModifiers::ALT,
        KeyModifiers::CONTROL | KeyModifiers::ALT,
        KeyModifiers::CONTROL | KeyModifiers::SUPER,
    ] {
        let key = KeyEvent::new(KeyCode::Char('i'), mods);
        assert_eq!(normalize_key(key), key, "{mods:?}");
    }
    for mods in [
        KeyModifiers::CONTROL | KeyModifiers::SHIFT,
        KeyModifiers::ALT | KeyModifiers::SHIFT,
    ] {
        let key = KeyEvent::new(KeyCode::Char('I'), mods);
        assert_ne!(normalize_key(key).code, KeyCode::Tab, "{mods:?}");
    }

    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "a").unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "@al");
    press(&mut d.state, KeyCode::Char('i'), KeyModifiers::ALT);
    settle(&mut d.state);
    assert_eq!(d.state.composer.text(), "@al");
    press(&mut d.state, KeyCode::Char('i'), KeyModifiers::NONE);
    settle(&mut d.state);
    assert_eq!(d.state.composer.text(), "@ali");
}

#[cfg(unix)]
#[test]
fn a_bracket_typed_plain_or_with_alt_or_shift_is_never_taken_for_esc() {
    use metacodes_tui::composer::normalize_key;
    for mods in [
        KeyModifiers::NONE,
        KeyModifiers::SHIFT,
        KeyModifiers::ALT,
        KeyModifiers::CONTROL | KeyModifiers::SHIFT,
        KeyModifiers::CONTROL | KeyModifiers::ALT,
        KeyModifiers::CONTROL | KeyModifiers::SUPER,
    ] {
        let key = KeyEvent::new(KeyCode::Char('['), mods);
        assert_eq!(normalize_key(key), key, "{mods:?}");
    }

    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "a[b");
    assert_eq!(d.state.composer.text(), "a[b");
    for mods in [
        KeyModifiers::ALT,
        KeyModifiers::CONTROL | KeyModifiers::SHIFT,
        KeyModifiers::CONTROL | KeyModifiers::ALT,
    ] {
        press(&mut d.state, KeyCode::Char('['), mods);
        assert!(d.state.above_box_notice().is_none(), "{mods:?}");
        assert_eq!(d.state.composer.text(), "a[b", "{mods:?}");
    }
    press(&mut d.state, KeyCode::Char('['), KeyModifiers::SHIFT);
    settle(&mut d.state);
    assert_eq!(d.state.composer.text(), "a[b[");
}

#[test]
fn alt_shift_letter_moves_by_word_like_alt_letter() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "ab cd");
    press(
        &mut d.state,
        KeyCode::Char('B'),
        KeyModifiers::ALT | KeyModifiers::SHIFT,
    );
    assert_eq!(d.state.composer.cursor(), 3);
}

#[test]
fn shift_letter_still_inserts_an_uppercase_character() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    press(&mut d.state, KeyCode::Char('A'), KeyModifiers::SHIFT);
    settle(&mut d.state);
    assert_eq!(d.state.composer.text(), "A");
}

#[test]
fn ctrl_h_leaves_shell_mode_when_the_draft_is_empty() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "!");
    assert!(d.state.shell_mode);
    press(&mut d.state, KeyCode::Char('h'), KeyModifiers::CONTROL);
    assert!(!d.state.shell_mode);
}

#[test]
fn switching_into_shell_mode_keeps_the_undo_stack() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "x");
    tap(&mut d.state, KeyCode::Backspace);
    let before = d.state.composer.undo_depth();
    type_str(&mut d.state, "!");
    assert!(d.state.shell_mode);
    assert!(d.state.composer.undo_depth() > before);
}

#[test]
fn undo_after_leaving_shell_mode_restores_the_shell_mode() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "!ls");
    tap(&mut d.state, KeyCode::Backspace);
    tap(&mut d.state, KeyCode::Backspace);
    tap(&mut d.state, KeyCode::Backspace);
    assert!(!d.state.shell_mode);
    assert_eq!(d.state.composer.text(), "");
    press(&mut d.state, KeyCode::Char('_'), KeyModifiers::CONTROL);
    assert_eq!(d.state.composer.text(), "");
    assert!(d.state.shell_mode, "undo did not restore shell mode");
}

#[test]
fn quick_backslash_enter_then_text_is_pasted_text_and_keeps_the_backslash() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    press(&mut d.state, KeyCode::Char('a'), KeyModifiers::NONE);
    press(&mut d.state, KeyCode::Char('\\'), KeyModifiers::NONE);
    tap(&mut d.state, KeyCode::Enter);
    press(&mut d.state, KeyCode::Char('b'), KeyModifiers::NONE);
    settle(&mut d.state);
    assert_eq!(d.state.composer.text(), "a\\\nb");
}

#[test]
fn a_typed_backslash_then_a_later_enter_continues_the_line() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "a\\");
    let fx = tap(&mut d.state, KeyCode::Enter);
    assert_eq!(sent(&fx), None);
    type_str(&mut d.state, "b");
    assert_eq!(d.state.composer.text(), "a\nb");
}

#[test]
fn unbracketed_multiline_typing_is_neither_submitted_nor_split() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    let mut submitted = Vec::new();
    for (i, line) in ["line1", "line2", "line3"].iter().enumerate() {
        for ch in line.chars() {
            press(&mut d.state, KeyCode::Char(ch), KeyModifiers::NONE);
        }
        if i < 2 {
            submitted.extend(tap(&mut d.state, KeyCode::Enter));
        }
    }
    settle(&mut d.state);
    assert!(
        sent(&submitted).is_none(),
        "a line break inside typed text submitted it"
    );
    assert_eq!(d.state.composer.text(), "line1\nline2\nline3");
}

#[test]
fn ctrl_c_clears_history_position_and_menu_dismissal() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.history = vec!["first".into(), "second".into()];
    tap(&mut d.state, KeyCode::Up);
    assert_eq!(d.state.composer.text(), "second");
    type_str(&mut d.state, "/cl");
    tap(&mut d.state, KeyCode::Esc);
    press(&mut d.state, KeyCode::Char('c'), KeyModifiers::CONTROL);
    assert_eq!(d.state.history_pos, None);
    assert_eq!(d.state.menu_dismissed, None);
    type_str(&mut d.state, "/cl");
    assert!(!metacodes_tui::app::UiState::slash_menu(&d.state).is_empty());
}

#[test]
fn ctrl_c_resets_history_browsing_so_up_recalls_the_latest_entry() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.history = vec!["first".into(), "second".into()];
    tap(&mut d.state, KeyCode::Up);
    press(&mut d.state, KeyCode::Char('c'), KeyModifiers::CONTROL);
    tap(&mut d.state, KeyCode::Up);
    assert_eq!(d.state.composer.text(), "second");
}

#[test]
fn double_escape_on_an_empty_shell_draft_does_not_record_a_bare_bang() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "!");
    tap(&mut d.state, KeyCode::Esc);
    tap(&mut d.state, KeyCode::Esc);
    assert!(!d.state.history.iter().any(|h| h == "!"));
}

#[test]
fn alt_and_shift_up_do_not_recall_history() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.history = vec!["older".into()];
    press(&mut d.state, KeyCode::Up, KeyModifiers::ALT);
    press(&mut d.state, KeyCode::Up, KeyModifiers::SHIFT);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn ctrl_backspace_deletes_a_word() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "hello world");
    press(&mut d.state, KeyCode::Backspace, KeyModifiers::CONTROL);
    assert_eq!(d.state.composer.text(), "hello ");
}

#[test]
fn ctrl_delete_deletes_a_word_forward() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "hello world");
    press(&mut d.state, KeyCode::Left, KeyModifiers::CONTROL);
    press(&mut d.state, KeyCode::Delete, KeyModifiers::CONTROL);
    assert_eq!(d.state.composer.text(), "hello ");
}

#[test]
fn backslash_enter_mid_line_keeps_the_backslash_and_submits() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "C:\\dir");
    press(&mut d.state, KeyCode::Left, KeyModifiers::NONE);
    press(&mut d.state, KeyCode::Left, KeyModifiers::NONE);
    press(&mut d.state, KeyCode::Left, KeyModifiers::NONE);
    let fx = tap(&mut d.state, KeyCode::Enter);
    assert_eq!(sent(&fx).as_deref(), Some("C:\\dir"));
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn backslash_enter_at_the_end_of_an_inner_line_continues_only_that_line() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    paste(&mut d.state, "one\\\ntwo");
    settle(&mut d.state);
    tap(&mut d.state, KeyCode::Up);
    press(&mut d.state, KeyCode::End, KeyModifiers::NONE);
    let fx = tap(&mut d.state, KeyCode::Enter);
    assert_eq!(sent(&fx), None);
    assert_eq!(d.state.composer.text(), "one\n\ntwo");
}

#[test]
fn ctrl_j_after_a_mid_line_backslash_keeps_the_backslash() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "a\\b");
    press(&mut d.state, KeyCode::Left, KeyModifiers::NONE);
    press(&mut d.state, KeyCode::Char('j'), KeyModifiers::CONTROL);
    assert_eq!(d.state.composer.text(), "a\\\nb");
}

#[test]
fn ctrl_c_on_a_draft_leaves_no_menu_state_for_the_next_slash() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "/cl");
    tap(&mut d.state, KeyCode::Esc);
    press(&mut d.state, KeyCode::Char('c'), KeyModifiers::CONTROL);
    type_str(&mut d.state, "/cl");
    assert!(!metacodes_tui::app::UiState::slash_menu(&d.state).is_empty());
}

#[test]
fn expand_skips_a_broken_placeholder_without_losing_later_blocks() {
    let root = tempfile::tempdir().unwrap();
    let pastes = root.path().join("pastes");
    std::fs::create_dir_all(&pastes).unwrap();
    std::fs::write(pastes.join("1.txt"), "one\ntwo\nthree\n").unwrap();
    std::fs::write(pastes.join("2.txt"), "a\nb\n").unwrap();
    let input = "x [Pasted text #9 +1 lines y [Pasted text #2 +2 lines] z";
    let out = metacodes_tui::composer::paste::expand(Some(root.path()), input, &[1, 2, 9]);
    assert_eq!(out, "x [Pasted text #9 +1 lines y a\nb\n z");
}

#[test]
fn expand_keeps_a_placeholder_whose_line_count_does_not_match_its_file() {
    let root = tempfile::tempdir().unwrap();
    let pastes = root.path().join("pastes");
    std::fs::create_dir_all(&pastes).unwrap();
    std::fs::write(pastes.join("1.txt"), "one\ntwo\nthree\nfour\n").unwrap();
    let input = "[Pasted text #1 +1 lines]";
    let out = metacodes_tui::composer::paste::expand(Some(root.path()), input, &[1]);
    assert_eq!(out, input);
}

#[test]
fn expand_does_not_swallow_text_when_the_closing_bracket_is_gone() {
    let root = tempfile::tempdir().unwrap();
    let pastes = root.path().join("pastes");
    std::fs::create_dir_all(&pastes).unwrap();
    std::fs::write(pastes.join("1.txt"), "p\n").unwrap();
    let input = "[Pasted text #1 +0 lines tail";
    let out = metacodes_tui::composer::paste::expand(Some(root.path()), input, &[1]);
    assert_eq!(out, input);
}

#[test]
fn an_enter_right_after_a_redraw_does_not_run_a_logout_row() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = logout_row_filled(dir.path());
    let mut term = ratatui::Terminal::new(ratatui::backend::TestBackend::new(80, 24)).unwrap();
    term.draw(|frame| metacodes_tui::view::render(&d.state, frame))
        .unwrap();
    tap(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "/logout openrouter");
}

#[test]
fn an_enter_after_escape_does_not_run_a_logout_row() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = logout_row_filled(dir.path());
    tap(&mut d.state, KeyCode::Esc);
    tap(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "/logout openrouter");
}

#[test]
fn ctrl_m_does_not_run_a_logout_row() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = logout_row_filled(dir.path());
    press(&mut d.state, KeyCode::Char('m'), KeyModifiers::CONTROL);
    assert_eq!(d.state.composer.text(), "/logout openrouter");
}

#[test]
fn an_enter_after_the_delay_runs_the_logout_row() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = logout_row_filled(dir.path());
    d.state.clock += Duration::from_secs(2);
    tap(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn a_repeated_enter_never_runs_a_logout_row() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = logout_row_filled(dir.path());
    d.state.clock += Duration::from_secs(2);
    press_repeat(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "/logout openrouter");
}

#[test]
fn a_logout_row_typed_out_in_full_runs_on_enter() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.slash_rows = vec![row("/logout openrouter", "/logout")];
    type_str(&mut d.state, "/logout openrouter");
    tap(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn a_quote_in_prose_does_not_hide_an_at_mention() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "a").unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "say \"see @al");
    assert_eq!(d.state.at_menu(), vec!["alpha.txt".to_string()]);
}

#[test]
fn a_closed_quote_before_an_at_mention_keeps_the_menu() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "a").unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "\"hello\" @al");
    assert_eq!(d.state.at_menu(), vec!["alpha.txt".to_string()]);
}

#[test]
fn an_unclosed_quote_mid_sentence_keeps_the_at_menu() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "a").unwrap();
    let mut d = driver(dir.path());
    type_str(&mut d.state, "she said \"x @al");
    assert_eq!(d.state.at_menu(), vec!["alpha.txt".to_string()]);
}

#[test]
fn a_held_enter_every_400_ms_runs_nothing_and_a_pause_lets_the_next_enter_run() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = logout_row_filled(dir.path());
    for _ in 0..8 {
        d.state.clock += Duration::from_millis(400);
        tap(&mut d.state, KeyCode::Enter);
    }
    assert_eq!(d.state.composer.text(), "/logout openrouter");
    d.state.clock += Duration::from_millis(1100);
    tap(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn a_repeated_enter_after_escape_never_runs_the_row_at_any_time() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = logout_row_filled(dir.path());
    tap(&mut d.state, KeyCode::Esc);
    d.state.clock += Duration::from_secs(5);
    press_repeat(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "/logout openrouter");
}

#[test]
fn a_blocked_enter_leaves_the_draft_cursor_and_undo_history_alone() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = logout_row_filled(dir.path());
    press(&mut d.state, KeyCode::Char('x'), KeyModifiers::NONE);
    tap(&mut d.state, KeyCode::Backspace);
    let depth = d.state.composer.undo_depth();
    let cursor = d.state.composer.cursor();
    assert!(depth >= 2, "expected undo records, got {depth}");
    let effects = tap(&mut d.state, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "/logout openrouter");
    assert_eq!(d.state.composer.cursor(), cursor);
    assert_eq!(d.state.composer.undo_depth(), depth);
    assert!(effects.iter().all(|fx| matches!(fx, Effect::Redraw)));
    press(&mut d.state, KeyCode::Char('_'), KeyModifiers::CONTROL);
    assert_eq!(d.state.composer.text(), "/logout openrouterx");
    assert_eq!(d.state.composer.undo_depth(), depth - 1);
    press(&mut d.state, KeyCode::Char('_'), KeyModifiers::CONTROL);
    assert_eq!(d.state.composer.text(), "/logout openrouter");
    assert_eq!(d.state.composer.undo_depth(), depth - 2);
}

#[test]
fn a_blocked_menu_enter_keeps_the_selected_row_and_the_menu_open() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    d.state.slash_rows = vec![
        row("/logout openrouter2", "/logout"),
        row("/logout openrouter", "/logout"),
    ];
    type_str(&mut d.state, "/logout openrouter");
    tap(&mut d.state, KeyCode::Down);
    tap(&mut d.state, KeyCode::Tab);
    press(&mut d.state, KeyCode::Char('x'), KeyModifiers::NONE);
    tap(&mut d.state, KeyCode::Backspace);
    tap(&mut d.state, KeyCode::Down);
    assert_eq!(d.state.menu_sel, 1);
    let depth = d.state.composer.undo_depth();
    let cursor = d.state.composer.cursor();
    assert!(depth >= 2, "expected undo records, got {depth}");
    let effects = tap(&mut d.state, KeyCode::Enter);
    assert_eq!(
        d.state.menu_sel, 1,
        "a blocked Enter reset the menu selection"
    );
    assert!(
        !d.state.slash_menu().is_empty(),
        "a blocked Enter closed the menu"
    );
    assert_eq!(d.state.composer.text(), "/logout openrouter");
    assert_eq!(d.state.composer.cursor(), cursor);
    assert_eq!(d.state.composer.undo_depth(), depth);
    assert!(effects.iter().all(|fx| matches!(fx, Effect::Redraw)));
}

#[test]
fn a_bracketed_paste_keeps_a_backslash_at_the_end_of_its_lines() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    paste(&mut d.state, "one \\\ntwo \\\nthree");
    settle(&mut d.state);
    assert_eq!(d.state.composer.text(), "one \\\ntwo \\\nthree");
}

#[test]
fn an_unbracketed_paste_keeps_a_backslash_at_the_end_of_its_lines() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    let mut submitted = Vec::new();
    for (i, line) in ["one \\", "two \\", "three"].iter().enumerate() {
        for ch in line.chars() {
            press(&mut d.state, KeyCode::Char(ch), KeyModifiers::NONE);
        }
        if i < 2 {
            submitted.extend(tap(&mut d.state, KeyCode::Enter));
        }
    }
    settle(&mut d.state);
    assert!(sent(&submitted).is_none());
    assert_eq!(d.state.composer.text(), "one \\\ntwo \\\nthree");
}

#[test]
fn a_quick_backslash_enter_that_settles_alone_continues_the_line() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver(dir.path());
    press(&mut d.state, KeyCode::Char('a'), KeyModifiers::NONE);
    press(&mut d.state, KeyCode::Char('\\'), KeyModifiers::NONE);
    let fx = tap(&mut d.state, KeyCode::Enter);
    assert_eq!(sent(&fx), None);
    settle(&mut d.state);
    press(&mut d.state, KeyCode::Char('b'), KeyModifiers::NONE);
    settle(&mut d.state);
    assert_eq!(d.state.composer.text(), "a\nb");
}

fn handed(effects: &[Effect]) -> Option<String> {
    effects.iter().find_map(|fx| match fx {
        Effect::RunInput(text) | Effect::SubmitInput { text, .. } => Some(text.clone()),
        _ => None,
    })
}

#[test]
fn a_second_session_paste_claims_next_number_and_history_recall_stays_safe() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let session = |root: &Path| {
        let mut d = driver(dir.path());
        d.state.state_root = Some(root.to_path_buf());
        d
    };
    let first: String = (0..5)
        .map(|i| format!("FIRST_SESSION_LINE_{i}"))
        .collect::<Vec<_>>()
        .join("\n");
    let second: String = (0..6)
        .map(|i| format!("SECOND_SESSION_LINE_{i}"))
        .collect::<Vec<_>>()
        .join("\n");

    let mut a = session(root.path());
    paste(&mut a.state, &first);
    assert_eq!(a.state.composer.text(), "[Pasted text #1 +4 lines]");

    let mut b = session(root.path());
    paste(&mut b.state, &second);
    assert_eq!(b.state.composer.text(), "[Pasted text #2 +5 lines]");
    let effects = tap(&mut b.state, KeyCode::Enter);
    assert_eq!(handed(&effects).as_deref(), Some(second.as_str()));

    let pastes = root.path().join("pastes");
    assert_eq!(
        std::fs::read_to_string(pastes.join("1.txt")).unwrap(),
        first
    );
    assert_eq!(
        std::fs::read_to_string(pastes.join("2.txt")).unwrap(),
        second
    );
    let effects = tap(&mut a.state, KeyCode::Enter);
    assert_eq!(handed(&effects).as_deref(), Some(first.as_str()));
    assert_eq!(
        a.state.history.last().map(String::as_str),
        Some("[Pasted text #1 +4 lines]")
    );

    tap(&mut a.state, KeyCode::Up);
    assert_eq!(a.state.composer.text(), "[Pasted text #1 +4 lines]");
    let effects = tap(&mut a.state, KeyCode::Enter);
    assert_eq!(handed(&effects), None);
    let effects = press(&mut a.state, KeyCode::Enter, KeyModifiers::CONTROL);
    assert_eq!(handed(&effects).as_deref(), Some(first.as_str()));

    let mut c = session(root.path());
    c.state.history = vec![
        "[Pasted text #1 +4 lines]".to_string(),
        "[Pasted text #2 +5 lines]".to_string(),
    ];
    tap(&mut c.state, KeyCode::Up);
    tap(&mut c.state, KeyCode::Up);
    assert_eq!(c.state.composer.text(), "[Pasted text #1 +4 lines]");
    let effects = tap(&mut c.state, KeyCode::Enter);
    assert_eq!(
        handed(&effects).as_deref(),
        Some("[Pasted text #1 +4 lines]")
    );
    paste(&mut c.state, &first);
    assert_eq!(c.state.composer.text(), "[Pasted text #3 +4 lines]");
    let effects = press(&mut c.state, KeyCode::Enter, KeyModifiers::CONTROL);
    assert_eq!(handed(&effects).as_deref(), Some(first.as_str()));
    assert_eq!(
        std::fs::read_to_string(pastes.join("1.txt")).unwrap(),
        first
    );
    assert_eq!(
        std::fs::read_to_string(pastes.join("2.txt")).unwrap(),
        second
    );
}

#[test]
fn history_recall_suppresses_at_menu_and_restores_stashed_menu_dismissal() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("alpha.txt"), "hi").unwrap();
    let mut d = driver(dir.path());
    d.state.history = vec!["first question".into(), "check @al".into()];

    // Dismiss slash menu on current draft, then browse history past an @path entry and back.
    type_str(&mut d.state, "/cl");
    assert!(!d.state.slash_menu().is_empty());
    tap(&mut d.state, KeyCode::Esc);
    assert!(d.state.slash_menu().is_empty());

    tap(&mut d.state, KeyCode::Up);
    assert_eq!(d.state.composer.text(), "check @al");
    assert!(d.state.at_menu().is_empty());

    // Next Up is not hijacked by the @ menu.
    tap(&mut d.state, KeyCode::Up);
    assert_eq!(d.state.composer.text(), "first question");

    // Down returns to @path (still suppressed), then restores the stashed draft with its menu dismissal intact.
    tap(&mut d.state, KeyCode::Down);
    assert_eq!(d.state.composer.text(), "check @al");
    assert!(d.state.at_menu().is_empty());
    tap(&mut d.state, KeyCode::Down);
    assert_eq!(d.state.composer.text(), "/cl");
    assert!(d.state.slash_menu().is_empty());

    // Editing a recalled @path entry re-opens the @ menu.
    tap(&mut d.state, KeyCode::Up);
    assert!(d.state.at_menu().is_empty());
    tap(&mut d.state, KeyCode::Backspace);
    assert_eq!(d.state.composer.text(), "check @a");
    assert_eq!(d.state.at_menu(), vec!["alpha.txt".to_string()]);
}
