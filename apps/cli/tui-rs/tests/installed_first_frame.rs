mod common;

use std::path::PathBuf;
use std::time::Duration;

use common::*;

const INSTALLED_ENV: &str = "METACODES_TUI_INSTALLED";
const FIRST_FRAME: Duration = Duration::from_secs(12);
const SCRIPT: &str = "await-input\n";

#[cfg(not(windows))]
fn exit_keys() -> Vec<Vec<u8>> {
    let mut keys: Vec<Vec<u8>> = b"exit".iter().map(|b| vec![*b]).collect();
    keys.push(ENTER.to_vec());
    keys
}

#[cfg(windows)]
fn exit_keys() -> Vec<Vec<u8>> {
    [
        ["69;18;101;1;0;1", "69;18;101;0;0;1"],
        ["88;45;120;1;0;1", "88;45;120;0;0;1"],
        ["73;23;105;1;0;1", "73;23;105;0;0;1"],
        ["84;20;116;1;0;1", "84;20;116;0;0;1"],
        ["13;28;13;1;0;1", "13;28;13;0;0;1"],
    ]
    .iter()
    .map(|records| {
        records
            .iter()
            .flat_map(|record| format!("\x1b[{record}_").into_bytes())
            .collect()
    })
    .collect()
}

fn program() -> String {
    match std::env::var_os(INSTALLED_ENV) {
        Some(path) => {
            let path = PathBuf::from(path);
            assert!(
                path.is_file(),
                "{INSTALLED_ENV}={} is not a file",
                path.display()
            );
            path.display().to_string()
        }
        None => bin().to_string(),
    }
}

#[test]
fn the_installed_tui_draws_its_first_frame_and_exits() {
    let program = program();
    let (mut spec, dir) = Spawn::demo(SCRIPT, 100, 30);
    spec.program = &program;
    spec.env
        .push(("TTY_SKIP_MODEL".to_string(), "1".to_string()));
    let mut s = Session::start(spec, dir);
    assert!(
        s.try_wait_for(FIRST_FRAME, |s| s.draft_lines() == [""]),
        "{program} drew no input box\n{}",
        s.dump()
    );
    let banner = format!("metacodes v{}", env!("METACODES_VERSION"));
    assert!(
        s.lines().iter().any(|l| l.contains(&banner)),
        "{program} drew no {banner}\n{}",
        s.dump()
    );
    let keys = exit_keys();
    let (typed, enter) = keys.split_at(keys.len() - 1);
    let typed: Vec<&[u8]> = typed.iter().map(Vec::as_slice).collect();
    s.send_slowly(&typed);
    s.wait_for("exit typed", |s| s.draft_lines() == ["exit"]);
    s.send(&enter[0]);
    assert_eq!(s.wait_exit(), 0, "{program} did not exit cleanly");
}
