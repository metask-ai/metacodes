mod common;

use std::time::Duration;

use common::CTRL_C;
use common::ENTER;
use common::Session;
use common::Spawn;

const UP: &[u8] = b"\x1b[A";
const ESC: &[u8] = b"\x1b";
const ESC_CR: &[u8] = b"\x1b\r";
const CTRL_R: &[u8] = b"\x12";

fn start_with_state(dir: tempfile::TempDir, state: &std::path::Path) -> Session {
    let script = dir.path().join("demo.script");
    if !script.exists() {
        std::fs::write(&script, "pace manual\n").unwrap();
    }
    let spec = Spawn {
        program: common::bin(),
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
        "plain old entry\n\"two\\nlines\"\n"
    );

    let mut s = start_with_state(tempfile::tempdir().unwrap(), state.path());
    s.send(b"third line");
    s.settle(Duration::from_millis(150));
    s.send(ENTER);
    s.wait_for("echo", |s| {
        s.lines().iter().any(|l| l == "❯ third line") && s.draft_lines() == [""]
    });
    s.settle(Duration::from_millis(150));
    quit(&mut s);
    assert_eq!(
        std::fs::read_to_string(&path).unwrap(),
        "\"plain old entry\"\n\"two\\nlines\"\n\"third line\"\n"
    );
}

#[cfg(unix)]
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

fn echoed(s: &Session, line: &str) -> bool {
    s.transcript_rows().iter().any(|l| l == line)
}

#[test]
fn esc_cr_together_vs_esc_then_enter_apart_in_prompt_and_reverse_search() {
    let state = tempfile::tempdir().unwrap();
    let mut s = start_with_state(tempfile::tempdir().unwrap(), state.path());
    s.send(b"abc");
    s.wait_for("draft abc", |s| s.draft_lines() == ["abc"]);
    s.send(ESC_CR);
    s.settle(Duration::from_millis(150));
    s.send(b"def");
    s.wait_for("esc cr in one write is a line break", |s| {
        s.draft_lines() == ["abc", "def"]
    });
    assert!(!echoed(&s, "❯ abc"), "{}", s.dump());
    s.send(CTRL_C);
    s.wait_for("draft cleared", |s| s.draft_lines() == [""]);
    s.send(b"ghi");
    s.wait_for("draft ghi", |s| s.draft_lines() == ["ghi"]);
    s.send(ESC);
    s.settle(Duration::from_millis(100));
    s.send(ENTER);
    s.wait_for("esc then enter apart submits", |s| {
        echoed(s, "❯ ghi") && s.draft_lines() == [""]
    });
    quit(&mut s);

    let state = tempfile::tempdir().unwrap();
    std::fs::write(state.path().join("history"), "\"hello\"\n").unwrap();
    let mut s = start_with_state(tempfile::tempdir().unwrap(), state.path());
    let search_hel = |s: &mut Session| {
        s.send(CTRL_R);
        s.wait_for("reverse search", |s| s.footer() == "(reverse-search)`':");
        s.send(b"hel");
        s.wait_for("match", |s| s.footer() == "(reverse-search)`hel': hello");
        s.settle(Duration::from_millis(100));
    };
    search_hel(&mut s);
    s.send(ESC_CR);
    s.wait_for("esc cr in one write takes the match", |s| {
        s.draft_lines() == ["hello"] && !s.footer().contains("reverse-search")
    });
    s.settle(Duration::from_millis(150));
    assert!(!echoed(&s, "❯ hello"), "{}", s.dump());
    assert_eq!(s.draft_lines(), ["hello"]);
    s.send(CTRL_C);
    s.wait_for("draft cleared", |s| s.draft_lines() == [""]);
    search_hel(&mut s);
    s.send(ESC);
    s.settle(Duration::from_millis(100));
    s.send(ENTER);
    s.wait_for("esc apart cancels the search", |s| {
        !s.footer().contains("reverse-search")
    });
    s.settle(Duration::from_millis(200));
    assert_eq!(s.draft_lines(), [""], "{}", s.dump());
    assert!(!echoed(&s, "❯ hello"), "{}", s.dump());
    quit(&mut s);
}

#[test]
fn reverse_search_cycles_older_matches_on_repeated_ctrl_r_and_accepts_paste() {
    let state = tempfile::tempdir().unwrap();
    std::fs::write(
        state.path().join("history"),
        "\"HIST older 中文\"\n\"plain\"\n\"HIST newer\"\n",
    )
    .unwrap();
    let mut s = start_with_state(tempfile::tempdir().unwrap(), state.path());
    s.send(CTRL_R);
    s.wait_for("reverse search", |s| s.footer() == "(reverse-search)`':");
    s.send(b"\x1b[200~HIST\x1b[201~");
    s.wait_for("pasted query finds the newest match", |s| {
        s.footer() == "(reverse-search)`HIST': HIST newer"
    });
    s.send(CTRL_R);
    s.wait_for("ctrl r again steps to the older match", |s| {
        s.footer() == "(reverse-search)`HIST': HIST older 中文"
    });
    s.send(ENTER);
    s.wait_for("enter takes the older match", |s| {
        s.draft_lines() == ["HIST older 中文"]
    });
    s.settle(Duration::from_millis(150));
    assert!(
        !s.transcript_rows().iter().any(|l| l.starts_with("❯ HIST")),
        "{}",
        s.dump()
    );

    s.send(CTRL_C);
    s.wait_for("draft cleared", |s| s.draft_lines() == [""]);
    s.send(CTRL_R);
    s.wait_for("reverse search", |s| s.footer() == "(reverse-search)`':");
    s.send("\x1b[200~中文x\x1b[201~".as_bytes());
    s.wait_for("pasted multibyte query", |s| {
        s.footer() == "(reverse-search)`中文x':"
    });
    s.send(b"\x7f");
    s.wait_for("backspace drops the ascii letter", |s| {
        s.footer() == "(reverse-search)`中文': HIST older 中文"
    });
    s.send(b"\x7f");
    s.wait_for("backspace drops one whole multibyte character", |s| {
        s.footer() == "(reverse-search)`中': HIST older 中文"
    });
    s.send("文".as_bytes());
    s.wait_for("typed multibyte character", |s| {
        s.footer() == "(reverse-search)`中文': HIST older 中文"
    });
    s.send(b"\x7f\x7f");
    s.wait_for("query emptied", |s| s.footer() == "(reverse-search)`':");
    s.send(b"\x7f");
    s.settle(Duration::from_millis(150));
    s.send(ESC);
    s.wait_for("search closed", |s| {
        !s.footer().contains("reverse-search") && s.draft_lines() == [""]
    });
    quit(&mut s);
}

#[cfg(unix)]
fn start_with_erase(erase: &str) -> Session {
    let dir = tempfile::tempdir().unwrap();
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    let script = dir.path().join("demo.script");
    std::fs::write(&script, "pace manual\n").unwrap();
    let spec = Spawn {
        program: "/bin/sh",
        args: vec![
            "-c".into(),
            "stty erase \"$1\"; shift; exec \"$@\"".into(),
            "sh".into(),
            erase.into(),
            common::bin().into(),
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

#[cfg(unix)]
#[test]
fn ctrl_backspace_sent_as_bs_deletes_a_word_when_backspace_sends_del() {
    let mut s = start_with_erase("^?");
    s.send(b"one two three");
    s.settle(Duration::from_millis(150));
    s.send(b"\x08");
    s.settle(Duration::from_millis(60));
    s.send(b"X");
    s.settle(Duration::from_millis(150));
    s.send(ENTER);
    s.wait_for("word deleted", |s| {
        s.lines().iter().any(|l| l == "❯ one two X")
    });
    s.wait_for("empty input box", |s| s.draft_lines() == [""]);
    s.settle(Duration::from_millis(150));
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn bs_is_a_plain_backspace_when_the_terminal_erases_with_it() {
    let mut s = start_with_erase("^H");
    s.send(b"one two three");
    s.settle(Duration::from_millis(150));
    s.send(b"\x08");
    s.settle(Duration::from_millis(60));
    s.send(b"X");
    s.settle(Duration::from_millis(150));
    s.send(ENTER);
    s.wait_for("one character deleted", |s| {
        s.lines().iter().any(|l| l == "❯ one two threX")
    });
    s.wait_for("empty input box", |s| s.draft_lines() == [""]);
    s.settle(Duration::from_millis(150));
    s.send(CTRL_R);
    s.wait_for("reverse search", |s| s.footer() == "(reverse-search)`':");
    s.send(b"twx");
    s.wait_for("typed query", |s| s.footer() == "(reverse-search)`twx':");
    s.send(b"\x08");
    s.wait_for("bs drops one letter of the query", |s| {
        s.footer() == "(reverse-search)`tw': one two threX"
    });
    s.send(ESC);
    s.wait_for("search closed", |s| !s.footer().contains("reverse-search"));
    quit(&mut s);
}
