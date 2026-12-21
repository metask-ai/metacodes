mod common;

use std::path::Path;

use common::Driver;
use metacodes_tui::app::run::RunOptions;
use metacodes_tui::app::run::prepare_state;
use metacodes_tui::app::settings::CliPermissions;
use metacodes_tui::app::startup::RECOVERED_ENV;
use metacodes_tui::app::startup::SuggestionGit;
use metacodes_tui::app::startup::take_recovered_from_process;
use metacodes_tui::transcript::CellKind;

const LINE: &str = "recovered sign-in, settings and 23 sessions from /opt/mc/state (left in place)";

fn options(recovered: Option<&str>) -> RunOptions {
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
        first_choice_allowed: false,
        recovered: recovered.map(str::to_string),
    }
}

fn start(recovered: Option<&str>) -> Driver {
    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    let mut suggestion = SuggestionGit::start(Path::new("/nonexistent"));
    d.state = prepare_state(&mut d.kernel, &options(recovered), 100, 40, &mut suggestion);
    d
}

#[test]
fn state_recovered_at_start_is_shown_once_as_a_plain_notice() {
    let d = start(Some(LINE));
    let shown: Vec<_> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.text.contains("recovered sign-in"))
        .collect();
    assert_eq!(shown.len(), 1, "{:?}", d.state.transcript.plain_lines(100));
    assert_eq!(shown[0].kind, CellKind::Notice);
    assert_eq!(shown[0].text, LINE);
}

#[test]
fn a_start_without_recovered_state_shows_no_notice() {
    let d = start(None);
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .all(|c| !c.text.contains("recovered"))
    );
}

#[test]
fn the_handed_line_is_taken_out_of_the_environment_so_child_processes_never_see_it() {
    unsafe { std::env::set_var(RECOVERED_ENV, LINE) };
    assert_eq!(take_recovered_from_process().as_deref(), Some(LINE));
    assert!(std::env::var_os(RECOVERED_ENV).is_none());
    assert_eq!(take_recovered_from_process(), None);
    unsafe { std::env::set_var(RECOVERED_ENV, " ") };
    assert_eq!(take_recovered_from_process(), None);
    assert!(std::env::var_os(RECOVERED_ENV).is_none());
}
