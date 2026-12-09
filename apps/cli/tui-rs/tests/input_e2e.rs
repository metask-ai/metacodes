mod common;

use std::time::Duration;

use common::CTRL_C;
use common::ENTER;
use common::Session;
use common::Spawn;

const UP: &[u8] = b"\x1b[A";

fn start_with_state(dir: tempfile::TempDir, state: &std::path::Path) -> Session {
    let script = dir.path().join("demo.script");
    if !script.exists() {
        std::fs::write(&script, "pace manual\n").unwrap();
    }
    let spec = Spawn {
        program: common::BIN,
        args: vec![
            "--fake-script".into(),
            script.to_string_lossy().into_owned(),
            "--state-dir".into(),
            state.to_string_lossy().into_owned(),
            "--no-kitty".into(),
        ],
        cols: 80,
        rows: 24,
        answers: Default::default(),
        env: vec![(common::MARKS_ENV.into(), "1".into())],
    };
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("frame="));
    s
}

fn quit(s: &mut Session) {
    s.send(CTRL_C);
    s.settle(Duration::from_millis(30));
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0);
}

#[test]
fn history_is_written_to_the_state_root_on_exit_and_read_back_on_start() {
    let state = tempfile::tempdir().unwrap();
    let mut s = start_with_state(tempfile::tempdir().unwrap(), state.path());
    s.send(b"  first line  ");
    s.settle(Duration::from_millis(150));
    s.send(ENTER);
    s.wait_for("echo", |s| s.lines().iter().any(|l| l == "❯ first line"));
    quit(&mut s);
    let path = state.path().join("history");
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "\"first line\"\n");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    std::fs::write(&path, "plain old entry\n\"two\\nlines\"\n").unwrap();
    let mut s = start_with_state(tempfile::tempdir().unwrap(), state.path());
    s.send(UP);
    s.wait_for("history entry", |s| s.draft_lines() == vec!["two", "lines"]);
    s.send(UP);
    s.settle(Duration::from_millis(60));
    s.send(UP);
    s.wait_for("older entry", |s| {
        s.draft_lines() == vec!["plain old entry"]
    });
    quit(&mut s);
    assert_eq!(
        std::fs::read_to_string(&path).unwrap(),
        "\"plain old entry\"\n\"two\\nlines\"\n"
    );
}

#[test]
fn legacy_key_sequences_edit_the_input_box() {
    let state = tempfile::tempdir().unwrap();
    let mut s = start_with_state(tempfile::tempdir().unwrap(), state.path());
    s.send_slowly(&[
        b"abc def", b"\x1b[1~", b"X", b"\x1b[4~", b"Y", b"\x1bb", b"Z", b"\x1b[3~",
    ]);
    s.settle(Duration::from_millis(150));
    s.send(ENTER);
    s.wait_for("tilde and alt forms", |s| {
        s.lines().iter().any(|l| l == "❯ Xabc ZefY")
    });
    s.send_slowly(&[b"ab", b"\x1b[7~", b"!", b"\x1b[8~", b"?"]);
    s.settle(Duration::from_millis(150));
    s.send(ENTER);
    s.wait_for("rxvt home and end", |s| {
        s.lines().iter().any(|l| l == "❯ !ab?")
    });
    quit(&mut s);
}
