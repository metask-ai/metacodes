mod common;

use std::path::Path;

use common::Driver;
use metacodes_tui::app::metask;
use metacodes_tui::app::run::RunOptions;
use metacodes_tui::app::run::prepare_state;
use metacodes_tui::app::settings::CliPermissions;
use metacodes_tui::app::startup::SuggestionGit;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Slot;
use serde_json::json;

fn options(first_choice_allowed: bool) -> RunOptions {
    RunOptions {
        auto_interval: None,
        probe_kitty: false,
        debug_keys: false,
        verbose: false,
        state_dir: None,
        sessions_dir: None,
        state_root: None,
        preview: 0,
        no_theme: true,
        cli_permissions: CliPermissions::default(),
        add_dirs: Vec::new(),
        newline: None,
        first_choice_allowed,
        recovered: None,
    }
}

fn status(model: Option<&str>) -> String {
    let auth = match model {
        Some(model) => json!({"state": "stored", "model": model}),
        None => json!({"state": "absent"}),
    };
    json!({"metask": {"session": {"path": "p", "gateway": "https://gw.example"}, "auth_file": auth}, "providers": []})
        .to_string()
}

fn begun(d: &Driver) -> bool {
    d.kernel.calls.iter().any(|c| matches!(c, Call::Json(Slot::LoginBegin, request) if request.contains("stored_session")))
}

fn start(pending: bool, allowed: bool, auth_model: Option<&str>) -> Driver {
    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    d.kernel
        .json
        .insert(Slot::AuthStatus, Ok(status(auth_model)));
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.model_choice_pending = pending;
    let mut suggestion = SuggestionGit::start(Path::new("/nonexistent"));
    d.state = prepare_state(&mut d.kernel, &options(allowed), 100, 40, &mut suggestion);
    d
}

#[test]
fn the_first_start_on_a_terminal_with_a_sign_in_and_no_model_opens_the_chooser() {
    let d = start(true, true, None);
    assert!(begun(&d), "{:?}", d.kernel.calls);
    assert!(d.state.metask_dialog.is_some());
    assert!(metask::first_choice_due(
        true,
        &serde_json::from_str(&status(None)).unwrap()
    ));
}

#[test]
fn a_start_with_a_model_given_on_the_command_line_does_not_open_the_chooser() {
    let d = start(false, true, None);
    assert!(!begun(&d));
    assert!(d.state.metask_dialog.is_none());
}

#[test]
fn a_start_that_is_not_on_a_terminal_does_not_open_the_chooser() {
    let d = start(true, false, None);
    assert!(!begun(&d));
    assert!(d.state.metask_dialog.is_none());
}

#[test]
fn a_sign_in_that_already_chose_a_model_does_not_open_the_chooser() {
    let d = start(true, true, Some("glm-5"));
    assert!(!begun(&d));
    assert!(d.state.metask_dialog.is_none());
}
