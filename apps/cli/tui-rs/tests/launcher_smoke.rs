#![cfg(feature = "kernel")]

mod common;
mod kernel_support;

use std::path::Path;
use std::path::PathBuf;

use common::*;
use kernel_support::MockProvider;
use kernel_support::Step;

const LAUNCHER_ENV: &str = "METACODES_TEST_CLI_BIN";
const LAUNCHER: &str = if cfg!(windows) {
    "metacodes.exe"
} else {
    "metacodes"
};
const TUI: &str = if cfg!(windows) {
    "metacodes-tui.exe"
} else {
    "metacodes-tui"
};
const REPLY: &str = "the kernel of this tree answered";

struct Install {
    _dir: tempfile::TempDir,
    launcher: PathBuf,
}

fn install() -> Install {
    let built = std::env::var_os(LAUNCHER_ENV)
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            panic!(
                "{LAUNCHER_ENV} names the metacodes launcher built from this tree (zig build dev)"
            )
        });
    assert!(
        built.is_file(),
        "{LAUNCHER_ENV}={} is not a file",
        built.display()
    );
    let dir = tempfile::tempdir().expect("prefix");
    let bin = dir.path().canonicalize().expect("canonical").join("bin");
    std::fs::create_dir_all(&bin).expect("bin");
    let launcher = bin.join(LAUNCHER);
    runnable::copy(&built, &launcher);
    runnable::copy(Path::new(common::bin()), &bin.join(TUI));
    Install {
        _dir: dir,
        launcher,
    }
}

fn screen_has(s: &Session, needle: &str) -> bool {
    s.lines().iter().any(|l| l.contains(needle))
}

#[test]
#[ignore = "needs METACODES_TEST_CLI_BIN, the metacodes launcher built from this tree"]
fn the_launcher_hands_over_to_the_tui_and_a_session_answers() {
    let install = install();
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let provider = MockProvider::start(vec![Step::Text(REPLY.into())]);
    let launcher = install.launcher.display().to_string();
    let spawn = Spawn {
        program: &launcher,
        args: [
            "--provider",
            "anthropic",
            "--base-url",
            &provider.url,
            "--model",
            "mock-model",
            "--api-key",
            "test-key",
            "--state-dir",
            &state.path().display().to_string(),
        ]
        .map(str::to_string)
        .to_vec(),
        cols: 80,
        rows: 24,
        answers: Default::default(),
        env: [
            (MARKS_ENV, "1"),
            ("METACODES_NO_PROBE", "1"),
            ("METACODES_NO_UPDATE_CHECK", "1"),
            ("METACODES_NO_TERMINAL_SETUP_OFFER", "1"),
            ("METACODES_KG_AUTOSTART", "0"),
            ("METACODES_JEV_URL", "off"),
        ]
        .iter()
        .map(|(name, value)| (name.to_string(), value.to_string()))
        .chain(kernel_support::bundle_tools_env())
        .collect(),
    };
    let mut s = Session::start(spawn, home);
    s.wait_for("the first frame of the handed-over TUI", |s| {
        s.status().contains("input")
    });
    assert!(s.screen().alternate_screen(), "{}", s.dump());
    assert!(screen_has(&s, "mock-model"), "{}", s.dump());

    s.send_slowly(&[b"h", b"i"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "hi");
    s.send(ENTER);
    s.wait_for("answer", |s| screen_has(s, REPLY));
    s.wait_for("back to input", |s| s.status().contains("input"));

    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 1, "{bodies:#?}");
    assert_eq!(bodies[0]["model"], "mock-model", "{:#}", bodies[0]);
    assert!(bodies[0].to_string().contains("hi"), "{:#}", bodies[0]);

    s.send(CTRL_C);
    s.wait_for("exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
    assert!(!s.screen().alternate_screen(), "{}", s.dump());
    let main_screen = s.lines().join("\n");
    assert!(
        main_screen.contains("Resume this session with:"),
        "{main_screen}"
    );
    assert!(
        main_screen.contains("metacodes --state-dir ")
            && main_screen.contains(if cfg!(windows) {
                " --resume \"hi\""
            } else {
                " --resume 'hi'"
            }),
        "{main_screen}"
    );
    let hint_line = main_screen
        .lines()
        .find(|line| line.contains("--resume"))
        .expect("resume hint line");
    assert!(
        !hint_line
            .split_whitespace()
            .any(|tok| tok.len() == 24 && tok.bytes().all(|b| b.is_ascii_hexdigit())),
        "resume hint must not expose 24-hex session id: {hint_line}"
    );
}
