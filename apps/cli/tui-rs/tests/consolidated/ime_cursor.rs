use metacodes_tui::app::Search;
use metacodes_tui::app::UiState;
use metacodes_tui::app::dialog::AskDialog;
use metacodes_tui::app::dialog::Dialog;
use metacodes_tui::app::model_picker;
use metacodes_tui::app::sessions;
use metacodes_tui::app::skills::Catalog;
use metacodes_tui::app::skills::Mode;
use metacodes_tui::app::skills::SkillRow;
use metacodes_tui::app::skills::SkillState;
use metacodes_tui::app::skills::SkillsDialog;
use metacodes_tui::app::teamwork::Pending;
use metacodes_tui::app::teamwork::Stage;
use metacodes_tui::kernel::SessionInfo;
use metacodes_tui::kernel::event::AskOption;
use metacodes_tui::kernel::event::AskQuestion;
use metacodes_tui::view;
use ratatui::Terminal;
use ratatui::backend::Backend;
use ratatui::backend::TestBackend;
use ratatui::layout::Position;
use unicode_width::UnicodeWidthStr;

fn ui_state() -> UiState {
    UiState::new(SessionInfo::default(), 80, 24)
}

fn draw(state: &UiState) -> (Position, Vec<String>) {
    let mut term = Terminal::new(TestBackend::new(state.width, state.height)).unwrap();
    term.draw(|f| view::render(state, f)).unwrap();
    let pos = term.backend_mut().get_cursor_position().unwrap();
    let rows: Vec<String> = (0..state.height)
        .map(|y| {
            let mut line = String::new();
            let mut x = 0;
            while x < state.width {
                let sym = term.backend().buffer()[(x, y)].symbol();
                line.push_str(sym);
                x += sym.width().max(1) as u16;
            }
            line
        })
        .collect();
    (pos, rows)
}

fn find_row(rows: &[String], needle: &str) -> u16 {
    rows.iter()
        .position(|r| r.contains(needle))
        .unwrap_or_else(|| {
            panic!(
                "row containing {needle:?} not found in:\n{}",
                rows.join("\n")
            )
        }) as u16
}

fn session_entry(id: &str, title: &str) -> sessions::SessionEntry {
    sessions::SessionEntry {
        session_id: id.to_string(),
        display_label: String::new(),
        title: title.to_string(),
        title_guess: String::new(),
        custom_title: title.to_string(),
        auto_title: String::new(),
        title_source: String::new(),
        model: "claude-sonnet-4".to_string(),
        message_count: 3,
        byte_size: 120,
        created_at_ms: 0,
        last_modified_ns: 0,
        archived: false,
        format_version: 1,
        writer_product: String::new(),
        creator_product: String::new(),
        folder: None,
        folder_source: String::new(),
        in_current_folder: true,
        diverged: false,
    }
}

fn skill_dialog(mode: Mode, query: &str) -> SkillsDialog {
    let catalog = Catalog {
        skills: vec![SkillRow {
            name: "tidy".to_string(),
            description: "Tidy code".to_string(),
            scope: "project".to_string(),
            user_invocable: true,
        }],
        issue_count: 0,
        issues: Vec::new(),
    };
    let mut d = SkillsDialog::new(Some(catalog), vec![SkillState::On]);
    d.mode = mode;
    d.query = query.to_string();
    d
}

fn ask_dialog_other(other: &str) -> AskDialog {
    let mut d = AskDialog::new(vec![AskQuestion {
        question: "Pick one".to_string(),
        header: "Choice".to_string(),
        multi: false,
        options: vec![
            AskOption {
                label: "Alpha".to_string(),
                description: String::new(),
                preview: String::new(),
            },
            AskOption {
                label: "Beta".to_string(),
                description: String::new(),
                preview: String::new(),
            },
        ],
    }]);
    d.states[0].selected = 2;
    d.states[0].other = other.to_string();
    d
}

fn ask_dialog_preview_note(note: &str) -> AskDialog {
    let mut d = AskDialog::new(vec![AskQuestion {
        question: "Pick design".to_string(),
        header: "Design".to_string(),
        multi: false,
        options: vec![AskOption {
            label: "Compact".to_string(),
            description: String::new(),
            preview: "line 1\nline 2".to_string(),
        }],
    }]);
    d.states[0].selected = 0;
    d.states[0].editing_note = true;
    d.states[0].notes[0] = note.to_string();
    d
}

fn teamwork_editing(edit: &str) -> Pending {
    Pending {
        stage: Stage::Editing,
        request: "ship".to_string(),
        run_id: "run-1".to_string(),
        terms: String::new(),
        proposal: "old".to_string(),
        edit: edit.to_string(),
        cancelled: false,
        approved: None,
    }
}

#[test]
fn resume_picker_places_cursor_in_search_and_rename_rows() {
    let mut state = ui_state();
    let entries = vec![session_entry("s1", "hello")];

    state.resume_picker = Some(sessions::Picker::with_query(
        entries.clone(),
        String::new(),
        0,
    ));
    let (pos, rows) = draw(&state);
    let search_y = find_row(&rows, "Search: ");
    assert_eq!(
        pos,
        Position::new(10, search_y),
        "empty query:\n{}",
        rows.join("\n")
    );

    state.resume_picker = Some(sessions::Picker::with_query(
        entries.clone(),
        "abc".to_string(),
        0,
    ));
    let (pos, rows) = draw(&state);
    let search_y = find_row(&rows, "Search: abc");
    assert_eq!(pos, Position::new(13, search_y));

    state.resume_picker = Some(sessions::Picker::with_query(
        entries.clone(),
        "测试".to_string(),
        0,
    ));
    let (pos, rows) = draw(&state);
    let search_y = find_row(&rows, "Search: 测试");
    assert_eq!(pos, Position::new(14, search_y));

    let long_query = "a".repeat(120);
    state.resume_picker = Some(sessions::Picker::with_query(entries.clone(), long_query, 0));
    let (pos, rows) = draw(&state);
    let search_y = find_row(&rows, "Search: …");
    assert_eq!(pos, Position::new(78, search_y));

    let mut renaming = sessions::Picker::with_query(entries.clone(), "abc".to_string(), 0);
    renaming.renaming = Some(sessions::RenameDraft {
        session_id: "s1".to_string(),
        input: "新标题".to_string(),
        hint: None,
        folder: None,
    });
    state.resume_picker = Some(renaming);
    let (pos, rows) = draw(&state);
    let rename_y = find_row(&rows, "Rename: 新标题");
    assert_eq!(pos, Position::new(16, rename_y));

    let mut long_ascii_rename = sessions::Picker::with_query(entries.clone(), "abc".to_string(), 0);
    long_ascii_rename.renaming = Some(sessions::RenameDraft {
        session_id: "s1".to_string(),
        input: "r".repeat(120),
        hint: None,
        folder: None,
    });
    state.resume_picker = Some(long_ascii_rename);
    let (pos, rows) = draw(&state);
    let rename_y = find_row(&rows, "Rename: …");
    assert_eq!(pos, Position::new(78, rename_y));

    let mut long_cjk_rename = sessions::Picker::with_query(entries, "abc".to_string(), 0);
    long_cjk_rename.renaming = Some(sessions::RenameDraft {
        session_id: "s1".to_string(),
        input: "重命名会话测试".repeat(20),
        hint: None,
        folder: None,
    });
    state.resume_picker = Some(long_cjk_rename);
    let (pos, rows) = draw(&state);
    let rename_y = find_row(&rows, "Rename: …");
    assert_eq!(pos.y, rename_y);
    assert!(pos.x > 10 && pos.x < 79, "pos = {pos:?}");
}

#[test]
fn skills_dialog_places_cursor_in_search_row_only_when_searching() {
    let mut state = ui_state();
    state.skills_dialog = Some(skill_dialog(Mode::List, ""));
    assert_eq!(view::overlay_cursor(&state, 80), None);

    state.skills_dialog = Some(skill_dialog(Mode::Search, ""));
    let (pos, rows) = draw(&state);
    let search_y = find_row(&rows, "Search: ");
    assert_eq!(
        pos,
        Position::new(10, search_y),
        "empty:\n{}",
        rows.join("\n")
    );

    state.skills_dialog = Some(skill_dialog(Mode::Search, "ti"));
    let (pos, rows) = draw(&state);
    let search_y = find_row(&rows, "Search: ti");
    assert_eq!(pos, Position::new(12, search_y));

    state.skills_dialog = Some(skill_dialog(Mode::Search, "技能"));
    let (pos, rows) = draw(&state);
    let search_y = find_row(&rows, "Search: 技能");
    assert_eq!(pos, Position::new(14, search_y));
}

#[test]
fn model_picker_keeps_hardware_cursor_in_search_row() {
    let mut state = ui_state();
    let mut picker = model_picker::Picker::open(Some("claude-sonnet-4".to_string()), None);
    picker.status = model_picker::Status::Ready;
    picker.offers = vec![model_picker::Offer {
        offer_id: "o1".to_string(),
        provider: "anthropic".to_string(),
        channel: "api".to_string(),
        model: "claude-sonnet-4".to_string(),
        display_name: "Claude Sonnet 4".to_string(),
        context_window: Some(200_000),
        is_default: true,
        ..Default::default()
    }];
    picker.filter = "测试".to_string();
    state.picker = Some(picker);
    let (pos, rows) = draw(&state);
    let search_y = find_row(&rows, "Search: 测试");
    assert_eq!(pos, Position::new(14, search_y));
}

#[test]
fn ask_dialog_places_cursor_for_other_and_preview_note() {
    let mut state = ui_state();

    state.dialog = Some(Dialog::Ask(ask_dialog_other("")));
    let (pos, rows) = draw(&state);
    let other_y = find_row(&rows, "❯ 3. ");
    assert_eq!(
        pos,
        Position::new(5, other_y),
        "empty other:\n{}",
        rows.join("\n")
    );

    state.dialog = Some(Dialog::Ask(ask_dialog_other("自定义")));
    let (pos, rows) = draw(&state);
    let other_y = find_row(&rows, "❯ 3. 自定义");
    assert_eq!(pos, Position::new(5 + "自定义".width() as u16, other_y));

    state.dialog = Some(Dialog::Ask(ask_dialog_preview_note("")));
    let (pos, rows) = draw(&state);
    let note_y = find_row(&rows, "Add notes on this design…");
    let note_col = rows[note_y as usize]
        .find("Add notes on this design…")
        .unwrap();
    let note_x = rows[note_y as usize][..note_col].width() as u16;
    assert_eq!(pos, Position::new(note_x, note_y));

    state.dialog = Some(Dialog::Ask(ask_dialog_preview_note("备注")));
    let (pos, rows) = draw(&state);
    let note_y = find_row(&rows, "  备注");
    let note_col = rows[note_y as usize].find("备注").unwrap();
    let note_x = rows[note_y as usize][..note_col].width() as u16;
    assert_eq!(pos, Position::new(note_x + "备注".width() as u16, note_y));
}

#[test]
fn teamwork_editing_places_cursor_at_end_of_edit_text() {
    let mut state = ui_state();

    state.teamwork = Some(teamwork_editing(""));
    let (pos, rows) = draw(&state);
    let edit_y = find_row(&rows, "▏");
    assert_eq!(pos, Position::new(2, edit_y), "empty:\n{}", rows.join("\n"));

    state.teamwork = Some(teamwork_editing("任务"));
    let (pos, rows) = draw(&state);
    let edit_y = find_row(&rows, "任务▏");
    assert_eq!(pos, Position::new(2 + "任务".width() as u16, edit_y));
}

#[test]
fn bottom_reverse_search_moves_cursor_to_status_bar_query_end() {
    let mut state = ui_state();
    let status_y = view::layout(&state).status.y;
    let prefix_w = "(reverse-search)`".width() as u16;

    state.search = Some(Search::default());
    let (pos, rows) = draw(&state);
    assert_eq!(
        pos,
        Position::new(prefix_w, status_y),
        "{}",
        rows.join("\n")
    );

    state.search = Some(Search {
        query: "中文".to_string(),
        matched: Some("echo 中文".to_string()),
        skip: 0,
    });
    let (pos, rows) = draw(&state);
    assert_eq!(
        pos,
        Position::new(prefix_w + "中文".width() as u16, status_y),
        "{}",
        rows.join("\n")
    );
}

#[test]
fn wrapped_three_line_ask_dialog_places_cursor_on_other_and_preview_note() {
    let mut state = ui_state();
    let long_question = "This is a deliberately long question designed to wrap cleanly across exactly three rows inside the eighty column terminal dialog frame so we catch cursor row drift.";

    let mut other_dialog = AskDialog::new(vec![AskQuestion {
        question: long_question.to_string(),
        header: "Choice".to_string(),
        multi: false,
        options: vec![
            AskOption {
                label: "Alpha".to_string(),
                description: String::new(),
                preview: String::new(),
            },
            AskOption {
                label: "Beta".to_string(),
                description: String::new(),
                preview: String::new(),
            },
        ],
    }]);
    other_dialog.states[0].selected = 2;
    other_dialog.states[0].other = "中文输入测试".to_string();
    state.dialog = Some(Dialog::Ask(other_dialog));
    let (pos, rows) = draw(&state);
    let q_start = find_row(&rows, "This is a deliberately");
    let q_end = find_row(&rows, "drift.");
    assert_eq!(q_end - q_start, 2, "question rows:\n{}", rows.join("\n"));
    let other_y = find_row(&rows, "❯ 3. 中文输入测试");
    assert_eq!(
        pos,
        Position::new(5 + "中文输入测试".width() as u16, other_y),
        "{}",
        rows.join("\n")
    );

    let mut note_dialog = AskDialog::new(vec![AskQuestion {
        question: long_question.to_string(),
        header: "Design".to_string(),
        multi: false,
        options: vec![AskOption {
            label: "Compact".to_string(),
            description: String::new(),
            preview: "line 1\nline 2".to_string(),
        }],
    }]);
    note_dialog.states[0].selected = 0;
    note_dialog.states[0].editing_note = true;
    note_dialog.states[0].notes[0] = "备注中文光标".to_string();
    state.dialog = Some(Dialog::Ask(note_dialog));
    let (pos, rows) = draw(&state);
    let q_start = find_row(&rows, "This is a deliberately");
    let q_end = find_row(&rows, "drift.");
    assert_eq!(q_end - q_start, 2, "question rows:\n{}", rows.join("\n"));
    let note_y = find_row(&rows, "  备注中文光标");
    let note_col = rows[note_y as usize].find("备注中文光标").unwrap();
    let note_x = rows[note_y as usize][..note_col].width() as u16;
    assert_eq!(
        pos,
        Position::new(note_x + "备注中文光标".width() as u16, note_y),
        "{}",
        rows.join("\n")
    );
}
