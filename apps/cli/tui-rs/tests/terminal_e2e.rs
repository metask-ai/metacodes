mod common;

#[cfg(unix)]
use std::path::Path;
#[cfg(unix)]
use std::path::PathBuf;
use std::time::Duration;
#[cfg(unix)]
use std::time::Instant;

use common::*;

#[cfg(unix)]
const MOUSE_ON: &[u8] = b"\x1b[?1002h\x1b[?1006h";
#[cfg(unix)]
const MOUSE_OFF: &[u8] = b"\x1b[?1006l\x1b[?1002l";
const ALT_ON: &[u8] = b"\x1b[?1049h";
#[cfg(unix)]
const ALT_OFF: &[u8] = b"\x1b[?1049l";
#[cfg(unix)]
const KITTY_PUSH: &[u8] = b"\x1b[>1u";
const KITTY_ASK: &[u8] = b"\x1b[?u";
#[cfg(unix)]
const CTRL_Z: &[u8] = b"\x1a";
const CTRL_G: &[u8] = b"\x07";
const LEFT: &[u8] = b"\x1b[D";
const BACKSPACE: &[u8] = b"\x7f";

struct Setup<'a> {
    script: &'a str,
    env: Vec<(&'a str, String)>,
    answers: Answers,
    config: Option<&'a str>,
    #[cfg(unix)]
    editor: Option<&'a str>,
    files: &'a [&'a str],
}

impl Default for Setup<'_> {
    fn default() -> Self {
        Self {
            script: "await-input\nassistant hello\nend\n",
            env: Vec::new(),
            answers: Answers::default(),
            config: None,
            #[cfg(unix)]
            editor: None,
            files: &[],
        }
    }
}

fn launch(setup: Setup<'_>) -> Session {
    let (mut spec, dir) = Spawn::demo(setup.script, 80, 24);
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    if let Some(config) = setup.config {
        std::fs::write(state.join("config.json"), config).unwrap();
    }
    spec.args.push("--state-dir".into());
    spec.args.push(state.to_string_lossy().into_owned());
    spec.answers = setup.answers;
    spec.env
        .push(("TMPDIR".into(), dir.path().to_string_lossy().into_owned()));
    for name in setup.files {
        std::fs::write(dir.path().join(name), "x").unwrap();
    }
    #[cfg(unix)]
    if let Some(body) = setup.editor {
        let path = dir.path().join("editor.sh");
        runnable::script(&path, body);
        spec.env
            .push(("EDITOR".into(), path.to_string_lossy().into_owned()));
    }
    for (k, v) in setup.env {
        spec.env.push((k.to_string(), v));
    }
    Session::start(spec, dir)
}

fn ready(s: &mut Session) {
    s.wait_for("first frame", |s| s.first_frame_at.is_some());
    s.wait_for("placeholder", |s| s.draft_lines() == [""]);
}

fn ready_with_draft(s: &mut Session) {
    s.wait_for("first frame", |s| s.first_frame_at.is_some());
}

fn type_draft(s: &mut Session, text: &str) {
    s.send(text.as_bytes());
    let want = text.to_string();
    s.wait_for("draft", move |s| s.draft_lines() == [want.clone()]);
}

fn quit(s: &mut Session) {
    for _ in 0..4 {
        s.send(CTRL_C);
        s.settle(Duration::from_millis(60));
        if s.try_wait_for(Duration::from_millis(100), |s| {
            find(&s.raw, b"\x1b[?1049l").is_some()
                && s.count(b"\x1b[?1049l") >= s.count(b"\x1b[?1049h")
        }) {
            break;
        }
    }
    s.wait_exit();
}

#[cfg(unix)]
fn columns(line: &str, from: usize, to: usize) -> String {
    let mut out = String::new();
    let mut col = 0;
    for c in line.chars() {
        let w = unicode_width::UnicodeWidthChar::width(c).unwrap_or(0);
        if col >= from && col <= to {
            out.push(c);
        }
        col += w;
    }
    out
}

fn tail_after(raw: &[u8], needle: &[u8]) -> Vec<u8> {
    match find(raw, needle) {
        Some(at) => raw[at + needle.len()..].to_vec(),
        None => Vec::new(),
    }
}

#[cfg(unix)]
#[test]
fn ctrl_z_hands_the_terminal_back_and_redraws_after_resume() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "abc");
    assert_eq!(s.count(ALT_ON), 1);
    s.send(CTRL_Z);
    s.settle(Duration::from_millis(200));
    if let Some(pid) = s.pid() {
        unsafe {
            libc::kill(pid as libc::pid_t, libc::SIGCONT);
        }
    }
    s.wait_for("alternate screen entered again", |s| s.count(ALT_ON) == 2);
    let leave = find(&s.raw, ALT_OFF).expect("left the alternate screen");
    let back = s
        .raw
        .windows(ALT_ON.len())
        .rposition(|w| w == ALT_ON)
        .unwrap();
    assert!(leave < back, "left before coming back");
    s.wait_for("redrawn with the draft", |s| {
        s.draft_lines() == ["abc"] && s.lines().iter().any(|l| l.contains("metacodes v"))
    });
    let lflag = s.termios_lflag().unwrap();
    assert_eq!(lflag & libc::ICANON, 0, "raw again after resume");
    s.send(b"d");
    s.wait_for("typing still works", |s| s.draft_lines() == ["abcd"]);
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn ctrl_g_edits_the_draft_in_the_editor_with_a_private_buffer_file() {
    let mut s = launch(Setup {
        editor: Some(
            "ls -l \"$1\" | cut -c1-10 > \"$(dirname \"$0\")/mode.txt\"\nprintf '%s+edited\\n' \"$(cat \"$1\")\" > \"$1\"",
        ),
        ..Setup::default()
    });
    ready(&mut s);
    type_draft(&mut s, "abc");
    s.send(CTRL_G);
    s.wait_for("screen taken back", |s| s.count(ALT_ON) == 2);
    s.wait_for("edited draft", |s| s.draft_lines() == ["abc+edited"]);
    let dir = s.dir.path().to_path_buf();
    let mode = std::fs::read_to_string(dir.join("mode.txt")).unwrap();
    assert_eq!(mode.trim(), "-rw-------");
    let leftovers: Vec<PathBuf> = std::fs::read_dir(&dir)
        .unwrap()
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.to_string_lossy().contains("metacodes-edit-buffer-"))
        .collect();
    assert!(leftovers.is_empty(), "{leftovers:?}");
    assert_eq!(s.count(ALT_ON), 2, "lent the screen and took it back");
    s.send(ENTER);
    s.wait_for("submitted", |s| {
        s.lines().iter().any(|l| l == "❯ abc+edited")
    });
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn dirty_external_editor_exit_still_restores_terminal_on_tui_exit() {
    let mut s = launch(Setup {
        editor: Some("stty raw -echo\nprintf '\\033[?1049h\\033[?1000h'\nexit 1"),
        ..Setup::default()
    });
    ready(&mut s);
    s.send(CTRL_G);
    s.wait_for("screen taken back after dirty editor", |s| {
        s.count(ALT_ON) >= 3 && s.lines().iter().any(|l| l.contains("metacodes v"))
    });
    type_draft(&mut s, "/exit");
    s.send(ENTER);
    let (code, signal) = s.wait_end();
    assert_eq!(
        (code, signal.as_deref()),
        (0, None),
        "unexpected exit\n{}",
        s.dump()
    );
    assert!(!s.screen().alternate_screen(), "{}", s.dump());
    let after_mouse_1000 = tail_after(&s.raw, b"\x1b[?1000h");
    assert!(
        find(&after_mouse_1000, b"\x1b[?1000l").is_some(),
        "mouse mode 1000 was not disabled on exit"
    );
    let lflag = s.termios_lflag().unwrap();
    assert_ne!(
        lflag & libc::ICANON,
        0,
        "cooked mode not restored after dirty editor"
    );
    assert_ne!(
        lflag & libc::ECHO,
        0,
        "echo not restored after dirty editor"
    );
}

#[test]
fn ctrl_g_without_an_editor_leaves_the_draft_alone() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "abc");
    s.send(CTRL_G);
    s.settle(Duration::from_millis(150));
    assert_eq!(s.draft_lines(), ["abc"]);
    assert_eq!(s.count(ALT_ON), 1);
    quit(&mut s);
}

#[cfg(unix)]
fn memory_file(dir: &Path) -> PathBuf {
    dir.join("CLAUDE.md")
}

#[cfg(unix)]
fn shows_wrapped(s: &Session, text: &str) -> bool {
    let squeeze = |t: &str| t.split_whitespace().collect::<String>();
    squeeze(&s.lines().concat()).contains(&squeeze(text))
}

#[cfg(unix)]
#[test]
fn memory_edit_opens_the_editor_on_the_slot_file() {
    let mut s = launch(Setup {
        editor: Some("printf 'remember this\\n' >> \"$1\""),
        ..Setup::default()
    });
    ready(&mut s);
    s.send(b"/memory edit project");
    s.settle(Duration::from_millis(60));
    s.send(ENTER);
    s.wait_for("edited note", |s| {
        shows_wrapped(s, "CLAUDE.md (restart or /clear to reload into context)")
    });
    let body = std::fs::read_to_string(memory_file(s.dir.path())).unwrap();
    assert_eq!(body, "remember this\n");
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn memory_edit_reports_an_editor_that_fails() {
    let mut s = launch(Setup {
        editor: Some("exit 3"),
        ..Setup::default()
    });
    ready(&mut s);
    s.send(b"/memory edit local");
    s.settle(Duration::from_millis(60));
    s.send(ENTER);
    s.wait_for("failure note", |s| {
        shows_wrapped(s, "editor exited non-zero (rc=3); file is at:")
    });
    assert!(s.dir.path().join("CLAUDE.local.md").exists());
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn mouse_reporting_is_on_by_default_and_off_by_config_or_env() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    quit(&mut s);
    assert!(s.count(MOUSE_ON) >= 1);
    assert!(s.count(MOUSE_OFF) >= 1);
    for (config, env) in [
        (Some(r#"{"mouse": false}"#), vec![]),
        (None, vec![("STY", "1.pts".to_string())]),
        (None, vec![("METACODES_NO_MOUSE", "1".to_string())]),
    ] {
        let mut s = launch(Setup {
            config,
            env,
            ..Setup::default()
        });
        ready(&mut s);
        quit(&mut s);
        assert_eq!(s.count(MOUSE_ON), 0);
    }
}

#[cfg(unix)]
#[test]
fn mouse_on_scrolls_with_the_wheel_and_copies_a_drag_through_osc52() {
    let script = format!("{}end\n", stream_script(60));
    let mut s = launch(Setup {
        script: &script,
        config: Some(r#"{"theme": "dark", "mouse": true}"#),
        env: vec![("SSH_TTY", "/dev/pts/9".to_string())],
        ..Setup::default()
    });
    s.wait_step(0);
    assert_eq!(s.count(MOUSE_ON), 1);
    s.advance(63, 63);
    s.send(b"\x1b[<64;5;5M");
    s.wait_for("scrolled by the wheel", |s| s.status().contains("scrolled"));
    s.send(b"\x1b[<65;5;5M\x1b[<65;5;5M\x1b[<65;5;5M");
    s.wait_for("back at the bottom", |s| s.status().contains("follow"));
    s.settle(Duration::from_millis(60));
    let before_transcript = s.transcript_rows();
    let copy_mark = s.raw.len();
    let row = columns(&s.lines()[3], 2, 11);
    s.send(b"\x1b[<0;3;4M\x1b[<32;8;4M\x1b[<32;12;4M\x1b[<0;12;4m");
    s.wait_for("osc 52", |s| find(&s.raw, b"\x1b]52;c;").is_some());
    let payload = tail_after(&s.raw, b"\x1b]52;c;");
    let end = payload.iter().position(|&b| b == 0x07).unwrap();
    let sent = String::from_utf8(payload[..end].to_vec()).unwrap();
    assert_eq!(
        sent,
        metacodes_tui::term::clipboard::base64(row.trim_end().as_bytes())
    );
    let notice = format!(
        "✓ Sent {} to the terminal's clipboard",
        metacodes_tui::term::clipboard::char_count(
            std::num::NonZeroUsize::new(row.trim_end().chars().count()).unwrap()
        )
    );
    s.wait_for("copy notice", |s| {
        s.lines().iter().any(|l| l.ends_with(notice.as_str()))
    });
    assert_eq!(
        s.transcript_rows(),
        before_transcript,
        "copy notice should not shift the transcript\n{}",
        s.dump()
    );
    assert!(
        find(&s.raw[copy_mark..], b"\x1b[2J").is_none(),
        "mouse copy should not trigger a full-screen clear"
    );
    s.send(b"x");
    s.wait_for("notice gone after a key", |s| {
        !s.lines().iter().any(|l| l.contains(notice.as_str()))
    });
    assert_eq!(
        s.transcript_rows(),
        before_transcript,
        "clearing the copy notice should not shift the transcript\n{}",
        s.dump()
    );
    quit(&mut s);
    let tail = tail_after(&s.raw, b"\x1b]52;c;");
    assert!(
        find(&tail, MOUSE_OFF).is_some(),
        "mouse reporting turned off on exit"
    );
}

fn reversed_span(s: &Session, row: u16, from: u16, to: u16) -> bool {
    let screen = s.screen();
    (from..=to)
        .filter_map(|col| screen.cell(row, col))
        .filter(|c| !c.is_wide_continuation())
        .all(|c| c.inverse())
        && !screen
            .cell(row, from.saturating_sub(1))
            .is_some_and(|c| c.inverse())
        && !(to + 1..s.cols)
            .filter_map(|col| screen.cell(row, col))
            .filter(|c| !c.is_wide_continuation())
            .any(|c| c.inverse())
}

fn no_reversed_in_span(s: &Session, row: u16, from: u16, to: u16) -> bool {
    let screen = s.screen();
    (from..=to).all(|col| !screen.cell(row, col).is_some_and(|c| c.inverse()))
}

#[test]
fn drag_release_keeps_reversed_highlight_until_click_scroll_or_key() {
    let script = format!("{}end\n", stream_script(60));
    let mut s = launch(Setup {
        script: &script,
        config: Some(r#"{"theme": "dark", "mouse": true}"#),
        env: vec![("SSH_TTY", "/dev/pts/9".to_string())],
        ..Setup::default()
    });
    s.wait_step(0);
    s.advance(63, 63);
    s.settle(Duration::from_millis(60));

    let drag_seq = b"\x1b[<0;3;4M\x1b[<32;8;4M\x1b[<32;12;4M\x1b[<0;12;4m";
    s.send(drag_seq);
    s.wait_for("osc 52 copy", |s| find(&s.raw, b"\x1b]52;c;").is_some());
    s.wait_for("highlight kept after release", |s| {
        reversed_span(s, 3, 2, 11)
    });

    s.send(b"\x1b[<0;5;5M\x1b[<0;5;5m");
    s.wait_for("highlight cleared by plain click", |s| {
        no_reversed_in_span(s, 3, 2, 11)
    });

    s.send(drag_seq);
    s.wait_for("highlight shown again", |s| reversed_span(s, 3, 2, 11));
    s.send(b"\x1b[<64;5;5M");
    s.wait_for("highlight cleared by scroll", |s| {
        no_reversed_in_span(s, 3, 2, 11)
    });

    s.send(drag_seq);
    s.wait_for("highlight shown third time", |s| reversed_span(s, 3, 2, 11));
    s.send(b"x");
    s.wait_for("highlight cleared by key", |s| {
        no_reversed_in_span(s, 3, 2, 11)
    });
    quit(&mut s);
}

#[test]
fn keys_typed_while_the_probe_waits_land_in_the_draft_without_submitting() {
    let mut s = launch(Setup {
        answers: Answers {
            kitty: false,
            da1: false,
        },
        ..Setup::default()
    });
    s.send(b"hi\rthere");
    s.wait_for("first frame", |s| s.first_frame_at.is_some());
    s.wait_for("typed text kept as a draft", |s| {
        s.draft_lines() == ["hi", "there"]
    });
    assert!(
        !s.transcript_rows().iter().any(|l| l == "❯ hi"),
        "{}",
        s.dump()
    );
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn a_late_probe_answer_is_swallowed_not_typed() {
    let mut s = launch(Setup {
        answers: Answers {
            kitty: false,
            da1: false,
        },
        ..Setup::default()
    });
    s.wait_for("query", |s| find(&s.raw, b"\x1b[c").is_some());
    s.settle(Duration::from_millis(170));
    assert!(s.first_frame_at.is_none(), "still inside the late tail");
    s.send(b"\x1b]11;rgb:ffff/ffff/ffff\x1b\\\x1b[?62;22c");
    ready(&mut s);
    s.settle(Duration::from_millis(100));
    assert_eq!(s.draft_lines(), [""]);
    assert!(
        !s.lines()
            .iter()
            .any(|l| l.contains("rgb:") || l.contains("62;22"))
    );
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn answers_that_arrive_long_after_the_probe_never_reach_the_draft() {
    let mut s = launch(Setup {
        editor: Some("echo opened > \"$1.opened\""),
        ..Setup::default()
    });
    ready(&mut s);
    s.settle(Duration::from_millis(1000));
    s.send(b"\x1b]11;rgb:ffff/ffff/ffff\x07");
    s.settle(Duration::from_millis(30));
    s.send(b"\x1b]11;rgb:1e1e/1e1e/1e1e\x1b\\");
    s.settle(Duration::from_millis(30));
    s.send(b"\x1b[?62;22c\x1b[?1u\x1b[12;40R\x1bP>|kitty(0.51.1)\x1b\\");
    s.settle(Duration::from_millis(300));
    assert_eq!(s.draft_lines(), [""], "{}", s.dump());
    assert!(
        !s.lines()
            .iter()
            .any(|l| l.contains("rgb") || l.contains("kitty")),
        "{}",
        s.dump()
    );
    type_draft(&mut s, "ok");
    quit(&mut s);
    let opened = std::fs::read_dir(s.dir.path())
        .unwrap()
        .filter_map(Result::ok)
        .any(|e| e.file_name().to_string_lossy().ends_with(".opened"));
    assert!(!opened, "the BEL that ends an answer is not Ctrl+G");
}

#[cfg(unix)]
#[test]
fn ctrl_bracket_in_both_csi_u_encodings_acts_as_esc_in_pty() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    assert!(
        find(&s.raw, KITTY_PUSH).is_some(),
        "the keyboard protocol is on"
    );
    for esc in [&b"\x1b[91;5u"[..], b"\x1b[27;5;91~", b"\x1b[91;69u"] {
        draft_after(&mut s, &[b"keep me"], &["keep me"]);
        s.send(esc);
        s.wait_for("esc hint", esc_hint);
        assert_eq!(s.draft_lines(), ["keep me"]);
        s.send(esc);
        s.wait_for("second esc clears", |s| s.draft_lines() == [""]);
        s.settle(Duration::from_millis(60));
    }
    quit(&mut s);
}

#[test]
fn alt_backspace_during_a_reply_deletes_a_word_and_does_not_interrupt_in_pty() {
    let mut s = launch(Setup {
        script: "pace auto 20000\nawait-input\nassistant one\nassistant two\nend\n",
        ..Setup::default()
    });
    ready(&mut s);
    s.send(b"go\r");
    s.wait_for("reply running", |s| s.footer().contains("esc to interrupt"));
    draft_after(&mut s, &[b"keep this word"], &["keep this word"]);
    s.send(b"\x1b\x7f");
    s.wait_for("word deleted", |s| s.draft_lines() == ["keep this"]);
    s.settle(Duration::from_millis(300));
    assert!(
        s.footer().contains("esc to interrupt"),
        "the reply goes on: {}",
        s.footer()
    );
    assert_eq!(s.draft_lines(), ["keep this"]);
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn ctrl_i_in_both_csi_u_encodings_completes_an_at_reference_like_tab_in_pty() {
    let mut s = launch(Setup {
        files: &["README.md"],
        ..Setup::default()
    });
    ready(&mut s);
    assert!(
        find(&s.raw, KITTY_PUSH).is_some(),
        "the keyboard protocol is on"
    );
    for tab in [&b"\x1b[105;5u"[..], b"\x1b[27;5;105~", b"\x1b[105;69u"] {
        type_draft(&mut s, "@R");
        s.wait_for("file menu", |s| {
            s.lines().iter().any(|l| l.contains("+ README.md"))
        });
        s.send(tab);
        s.wait_for("completed reference", |s| s.draft_lines() == ["@README.md"]);
        clear_draft(&mut s);
    }
    quit(&mut s);
}

#[test]
fn esc_cr_inside_a_bracketed_paste_stays_a_line_break_in_pty() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    s.send(b"\x1b[200~first\x1b\rsecond\x1b[201~");
    s.wait_for("two draft lines", |s| {
        s.draft_lines() == ["first", "second"]
    });
    s.settle(Duration::from_millis(300));
    assert_eq!(
        s.draft_lines(),
        ["first", "second"],
        "the paste is not sent"
    );
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn unterminated_bracketed_paste_flushes_after_idle_and_allows_typing_enter_and_ctrl_c() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    s.send(b"\x1b[200~unterminated paste body");
    let flushed = s.try_wait_for(Duration::from_secs(6), |s| {
        s.draft_lines().concat().contains("unterminated paste body")
    });
    assert!(
        flushed,
        "unterminated bracketed paste was not flushed after idle\n{}",
        s.dump()
    );
    s.send(b" more");
    s.wait_for("typed after flushed paste", |s| {
        s.draft_lines().concat() == "unterminated paste body more"
    });
    s.send(ENTER);
    s.wait_for("submitted after flushed paste", |s| {
        s.lines()
            .iter()
            .any(|l| l.contains("unterminated paste body more"))
    });
    s.wait_for("reply after submitted paste", |s| {
        s.lines().iter().any(|l| l.contains("hello"))
    });
    s.send(CTRL_C);
    let armed = s.try_wait_for(Duration::from_secs(2), |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    assert!(armed, "Ctrl+C was not received after paste\n{}", s.dump());
    s.send(CTRL_C);
    let (code, signal) = s.wait_end();
    assert_eq!(
        (code, signal.as_deref()),
        (0, None),
        "unexpected exit\n{}",
        s.dump()
    );
}

#[cfg(unix)]
#[test]
fn ctrl_c_breaks_out_of_unterminated_bracketed_paste_immediately_in_pty() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    s.send(b"\x1b[200~stuck paste");
    s.settle(Duration::from_millis(50));
    s.send(CTRL_C);
    let armed = s.try_wait_for(Duration::from_secs(2), |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    assert!(
        armed,
        "Ctrl+C did not break out of unterminated bracketed paste\n{}",
        s.dump()
    );
    s.send(CTRL_C);
    let (code, signal) = s.wait_end();
    assert_eq!(
        (code, signal.as_deref()),
        (0, None),
        "unexpected exit\n{}",
        s.dump()
    );
}

#[cfg(unix)]
#[test]
fn late_paste_tail_with_newline_and_end_marker_after_timeout_does_not_submit_in_pty() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    s.send(b"\x1b[200~first half");
    let flushed = s.try_wait_for(Duration::from_secs(6), |s| {
        s.draft_lines().concat().contains("first half")
    });
    assert!(
        flushed,
        "first half did not flush after idle timeout\n{}",
        s.dump()
    );
    s.send(b"\rsecond line\nthird line\r\x1b[201~");
    s.wait_for("late paste tail inserted into draft", |s| {
        s.draft_lines().concat().contains("third line")
    });
    s.settle(Duration::from_millis(400));
    let screen = s.lines().join("\n");
    assert!(
        !screen.contains("hello"),
        "late paste tail triggered a message submission\n{}",
        s.dump()
    );
    assert!(
        !screen.contains("201~"),
        "late closing marker leaked into screen\n{}",
        s.dump()
    );
    let draft = s.draft_lines().join("\n");
    assert!(draft.contains("first half"), "{draft}");
    assert!(draft.contains("second line"), "{draft}");
    assert!(draft.contains("third line"), "{draft}");
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn late_paste_tail_over_1024_bytes_chunked_and_split_end_marker_does_not_submit_in_pty() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    s.send(b"\x1b[200~first");
    let flushed = s.try_wait_for(Duration::from_secs(6), |s| {
        s.draft_lines().concat().contains("first")
    });
    assert!(
        flushed,
        "first half did not flush after idle timeout\n{}",
        s.dump()
    );
    let big_chunk = format!("\r{}\n{}", "x".repeat(700), "y".repeat(600));
    s.send(big_chunk.as_bytes());
    std::thread::sleep(Duration::from_millis(30));
    s.send(b"\rtail-end\x1b[20");
    std::thread::sleep(Duration::from_millis(30));
    s.send(b"1~");
    s.wait_for("late chunked paste inserted into draft", |s| {
        s.draft_lines().concat().contains("[Pasted text #1")
    });
    s.send(b"!");
    s.wait_for("typing resumes after split closing marker", |s| {
        s.draft_lines().concat().ends_with('!')
    });
    s.settle(Duration::from_millis(400));
    let screen = s.lines().join("\n");
    assert!(
        !screen.contains("hello"),
        "late chunked paste tail triggered a message submission\n{}",
        s.dump()
    );
    assert!(
        !screen.contains("201~"),
        "split closing marker leaked into screen\n{}",
        s.dump()
    );
    quit(&mut s);
}

#[test]
fn a_tab_in_a_paste_without_markers_stays_in_the_draft_in_pty() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    s.send(b"col1\tcol2");
    s.wait_for("pasted text", |s| {
        s.draft_lines()
            .first()
            .is_some_and(|l| l.starts_with("col1") && l.trim_end().ends_with("col2"))
    });
    s.settle(Duration::from_millis(100));
    assert_eq!(s.draft_lines(), ["col1    col2"]);
    s.send_slowly(&[LEFT, LEFT, LEFT, LEFT, BACKSPACE]);
    s.wait_for("the Tab before col2 deleted", |s| {
        s.draft_lines() == ["col1col2"]
    });
    s.settle(Duration::from_millis(100));
    assert_eq!(s.draft_lines(), ["col1col2"]);
    quit(&mut s);
}

#[cfg(unix)]
fn keyboard_bytes(env: Vec<(&str, String)>) -> (bool, bool) {
    let mut s = launch(Setup {
        env,
        ..Setup::default()
    });
    ready(&mut s);
    quit(&mut s);
    let pushed = s.count(KITTY_PUSH) > 0;
    assert_eq!(
        s.count(b"\x1b[>4;2m") > 0,
        pushed,
        "modifyOtherKeys goes on exactly with the Kitty protocol"
    );
    assert_eq!(
        s.count(b"\x1b[>4m") > 0,
        pushed,
        "and goes off when the TUI leaves"
    );
    (s.count(KITTY_ASK) > 0, pushed)
}

#[cfg(unix)]
#[test]
fn keyboard_protocol_is_asked_pushed_or_left_alone_by_terminal() {
    assert_eq!(keyboard_bytes(Vec::new()), (true, true));
    assert_eq!(
        keyboard_bytes(vec![("TERM_PROGRAM", "Apple_Terminal".into())]),
        (false, false)
    );
    assert_eq!(
        keyboard_bytes(vec![("TERM_PROGRAM", "iTerm.app".into())]),
        (false, true)
    );
    assert_eq!(
        keyboard_bytes(vec![("METACODES_NO_KEYBOARD_ENHANCEMENT", "1".into())]),
        (false, false)
    );
    assert_eq!(
        keyboard_bytes(vec![("TERM", "screen-256color".into())]),
        (false, false)
    );
    assert_eq!(
        keyboard_bytes(vec![("METACODES_NO_PROBE", "1".into())]),
        (false, false)
    );
    assert_eq!(
        keyboard_bytes(vec![
            ("METACODES_NO_PROBE", "1".into()),
            ("TERM_PROGRAM", "iTerm.app".into())
        ]),
        (false, true)
    );
}

#[test]
fn no_probe_asks_the_terminal_nothing() {
    let mut s = launch(Setup {
        env: vec![("METACODES_NO_PROBE", "1".into())],
        ..Setup::default()
    });
    ready(&mut s);
    quit(&mut s);
    assert_eq!(s.count(b"\x1b[c"), 0);
    assert_eq!(s.count(b"\x1b]11;?"), 0);
    assert_eq!(s.count(KITTY_ASK), 0);
}

#[test]
fn a_stale_answer_queued_before_the_query_is_dropped_and_the_typing_kept() {
    let mut s = launch(Setup::default());
    s.send(b"\x1b]11;rgb:1e1e/1e1e/1e1e\x07\x1bP>|old(1)\x1b\\hi");
    ready_with_draft(&mut s);
    s.wait_for("typing kept", |s| s.draft_lines() == ["hi"]);
    assert!(
        !s.lines()
            .iter()
            .any(|l| l.contains("rgb") || l.contains("old(1)"))
    );
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn a_probe_that_times_out_waits_for_typing_as_long_as_it_waited_for_the_answer() {
    let mut s = launch(Setup {
        answers: Answers {
            kitty: false,
            da1: false,
        },
        ..Setup::default()
    });
    s.send(b"x");
    s.wait_for("query", |s| find(&s.raw, b"\x1b[c").is_some());
    s.settle(Duration::from_millis(430));
    assert!(
        s.first_frame_at.is_none(),
        "still collecting startup typing"
    );
    s.send(b"\ry");
    ready_with_draft(&mut s);
    s.wait_for("one draft of two lines", |s| s.draft_lines() == ["x", "y"]);
    assert!(
        !s.transcript_rows().iter().any(|l| l == "❯ x"),
        "{}",
        s.dump()
    );
    quit(&mut s);
}

#[test]
fn refused_full_screen_falls_back_to_the_line_prompt() {
    let (mut spec, dir) = Spawn::demo("await-input\nassistant hello\nend\n", 80, 24);
    spec.args.push("--pace".into());
    spec.args.push("instant".into());
    spec.env
        .push(("METACODES_TUI_TEST_FAIL_RAW".into(), "1".into()));
    let mut s = Session::start(spec, dir);
    s.wait_for("line prompt", |s| s.lines().iter().any(|l| l == ">"));
    assert_eq!(s.count(ALT_ON), 0);
    s.send(b"hi\r");
    s.wait_for("answer", |s| s.lines().iter().any(|l| l.contains("hello")));
    s.send(b"/exit\r");
    s.wait_for("goodbye", |s| {
        s.lines().iter().any(|l| l.contains("Goodbye!"))
    });
    assert_eq!(s.wait_exit(), 0);
}

#[cfg(unix)]
#[test]
fn a_stop_and_continue_from_outside_takes_the_terminal_back() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "abc");
    let pid = s.pid().expect("pid") as libc::pid_t;
    unsafe {
        libc::kill(pid, libc::SIGSTOP);
    }
    s.settle(Duration::from_millis(100));
    unsafe {
        libc::kill(pid, libc::SIGCONT);
    }
    s.wait_for("alternate screen entered again", |s| s.count(ALT_ON) == 2);
    s.wait_for("redrawn with the draft", |s| s.draft_lines() == ["abc"]);
    s.send(b"d");
    s.wait_for("typing still works", |s| s.draft_lines() == ["abcd"]);
    quit(&mut s);
    assert_eq!(s.count(ALT_OFF), 2);
    assert_eq!(
        s.count(b"\x1b[<1u"),
        s.count(KITTY_PUSH),
        "every push popped"
    );
}

#[cfg(unix)]
fn cooked(s: &Session) -> bool {
    let lflag = s.termios_lflag().expect("termios");
    lflag & libc::ICANON != 0 && lflag & libc::ECHO != 0
}

#[cfg(unix)]
#[test]
fn a_fatal_signal_gives_the_terminal_back_before_the_process_dies() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "abc");
    assert!(!cooked(&s), "raw while running");
    let mark = s.raw.len();
    let pid = s.pid().expect("pid") as libc::pid_t;
    unsafe {
        libc::kill(pid, libc::SIGABRT);
    }
    s.wait_exit();
    let tail = s.raw[mark..].to_vec();
    let want = metacodes_tui::term::rescue::sequence(true, true);
    assert!(
        find(&tail, want.as_bytes()).is_some(),
        "{:?}",
        String::from_utf8_lossy(&tail)
    );
    assert!(cooked(&s), "terminal mode restored");
}

#[cfg(unix)]
#[test]
fn a_stop_signal_from_outside_gives_the_terminal_back_until_continued() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "abc");
    let mark = s.raw.len();
    let pid = s.pid().expect("pid") as libc::pid_t;
    unsafe {
        libc::kill(pid, libc::SIGTSTP);
    }
    let want = metacodes_tui::term::rescue::sequence(true, true);
    s.wait_for("rescue bytes", |s| {
        find(&s.raw[mark..], want.as_bytes()).is_some()
    });
    s.settle(Duration::from_millis(100));
    assert!(cooked(&s), "cooked while stopped");
    unsafe {
        libc::kill(pid, libc::SIGCONT);
    }
    s.wait_for("alternate screen entered again", |s| s.count(ALT_ON) == 2);
    s.wait_for("redrawn with the draft", |s| s.draft_lines() == ["abc"]);
    assert!(!cooked(&s), "raw again");
    s.send(b"d");
    s.wait_for("typing still works", |s| s.draft_lines() == ["abcd"]);
    let offs = s.count(ALT_OFF);
    s.send(CTRL_C);
    s.wait_for("draft cleared", |s| s.draft_lines() == [""]);
    s.send(CTRL_C);
    if !s.try_wait_for(Duration::from_millis(400), |s| s.count(ALT_OFF) > offs) {
        s.send(CTRL_C);
    }
    s.wait_for("left the screen", |s| s.count(ALT_OFF) > offs);
    s.wait_exit();
    assert!(cooked(&s));
}

#[test]
fn a_drag_over_a_soft_wrap_copies_one_line() {
    let words: Vec<String> = (0..24).map(|i| format!("word{i:02}")).collect();
    let text = words.join(" ");
    let script = format!("assistant {text}\nend\n");
    let mut s = launch(Setup {
        script: &script,
        config: Some(r#"{"theme": "dark", "mouse": true}"#),
        env: vec![("SSH_TTY", "/dev/pts/9".to_string())],
        ..Setup::default()
    });
    s.wait_step(0);
    s.advance(2, 2);
    s.wait_for("answer drawn", |s| {
        s.lines().iter().any(|l| l.contains("word23"))
    });
    s.settle(Duration::from_millis(60));
    let lines = s.lines();
    let top = lines.iter().position(|l| l.contains("word00")).unwrap();
    let bottom = lines.iter().position(|l| l.contains("word23")).unwrap();
    assert!(bottom > top, "wrapped: {}", s.dump());
    let col = |line: &str, word: &str| line[..line.find(word).unwrap()].chars().count();
    let from = col(&lines[top], "word00");
    let to = col(&lines[bottom], "word23") + "word23".len() - 1;
    let press = format!("\x1b[<0;{};{}M", from + 1, top + 1);
    let drag = format!("\x1b[<32;{};{}M", to + 1, bottom + 1);
    let release = format!("\x1b[<0;{};{}m", to + 1, bottom + 1);
    s.send(format!("{press}{drag}{release}").as_bytes());
    s.wait_for("osc 52", |s| find(&s.raw, b"\x1b]52;c;").is_some());
    let payload = tail_after(&s.raw, b"\x1b]52;c;");
    let end = payload.iter().position(|&b| b == 0x07).unwrap();
    let sent = String::from_utf8(payload[..end].to_vec()).unwrap();
    assert_eq!(
        sent,
        metacodes_tui::term::clipboard::base64(text.as_bytes())
    );
    quit(&mut s);
}

fn this_host() -> String {
    let out = std::process::Command::new("hostname")
        .output()
        .expect("run hostname");
    assert!(out.status.success(), "hostname: {}", out.status);
    String::from_utf8(out.stdout).unwrap().trim().to_string()
}

fn link_in_reply(env: Vec<(&str, String)>) -> Session {
    let mut s = launch(Setup {
        script: "assistant see `/srv/app/main.rs` now\nend\n",
        env,
        ..Setup::default()
    });
    s.wait_step(0);
    s.advance(2, 2);
    s.wait_for("link written", |s| find(&s.raw, b"\x1b]8;").is_some());
    s
}

#[test]
fn over_ssh_a_file_link_names_this_host() {
    let mut s = link_in_reply(vec![(
        "SSH_CONNECTION",
        "10.0.0.1 5 10.0.0.2 22".to_string(),
    )]);
    let want = format!("file://{}/srv/app/main.rs", this_host());
    assert!(
        find(&s.raw, want.as_bytes()).is_some(),
        "link with host {want} in {:?}",
        String::from_utf8_lossy(&tail_after(&s.raw, b"\x1b]8;"))
    );
    quit(&mut s);
}

#[test]
fn without_ssh_a_file_link_has_no_host() {
    let mut s = link_in_reply(Vec::new());
    assert!(find(&s.raw, b"file:///srv/app/main.rs").is_some());
    quit(&mut s);
}

#[cfg(unix)]
fn ended_by_signal(signal: libc::c_int, name: &str) {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "abc");
    assert!(!cooked(&s), "raw while running");
    let pid = s.pid().expect("pid") as libc::pid_t;
    unsafe {
        libc::kill(pid, signal);
    }
    let (_, died_of) = s.wait_end();
    assert_eq!(s.count(ALT_OFF), s.count(ALT_ON), "left the screen");
    assert_eq!(
        s.count(b"\x1b[<1u"),
        s.count(KITTY_PUSH),
        "every push popped"
    );
    assert_eq!(s.count(MOUSE_OFF), s.count(MOUSE_ON), "mouse reporting off");
    assert!(cooked(&s), "terminal mode restored");
    let died_of = died_of.unwrap_or_default();
    assert!(died_of.contains(name), "ends like the signal: {died_of:?}");
}

#[cfg(unix)]
#[test]
fn a_termination_signal_leaves_the_screen_the_normal_way() {
    ended_by_signal(libc::SIGTERM, "Terminated");
}

#[cfg(unix)]
#[test]
fn a_hangup_leaves_the_screen_the_normal_way() {
    ended_by_signal(libc::SIGHUP, "Hangup");
}

#[cfg(unix)]
#[test]
fn a_termination_signal_ignored_by_the_parent_stays_ignored() {
    let (mut spec, dir) = Spawn::demo("await-input\nassistant hello\nend\n", 80, 24);
    let mut args = vec![
        "-c".to_string(),
        "trap '' TERM HUP; exec \"$0\" \"$@\"".to_string(),
        BIN.to_string(),
    ];
    args.append(&mut spec.args);
    spec.program = "/bin/sh";
    spec.args = args;
    let mut s = Session::start(spec, dir);
    ready(&mut s);
    type_draft(&mut s, "abc");
    let pid = s.pid().expect("pid") as libc::pid_t;
    unsafe {
        libc::kill(pid, libc::SIGTERM);
        libc::kill(pid, libc::SIGHUP);
    }
    s.settle(Duration::from_millis(200));
    s.send(b"d");
    s.wait_for("still running", |s| s.draft_lines() == ["abcd"]);
    quit(&mut s);
    assert!(cooked(&s));
}

#[cfg(unix)]
#[test]
fn a_fatal_signal_while_the_terminal_is_asked_restores_its_mode() {
    let mut s = launch(Setup {
        answers: Answers {
            kitty: false,
            da1: false,
        },
        ..Setup::default()
    });
    s.wait_for("query", |s| find(&s.raw, b"\x1b[c").is_some());
    assert!(!cooked(&s), "raw while asking");
    assert!(s.first_frame_at.is_none(), "still asking");
    let pid = s.pid().expect("pid") as libc::pid_t;
    unsafe {
        libc::kill(pid, libc::SIGABRT);
    }
    s.wait_exit();
    assert!(cooked(&s), "terminal mode restored");
}

#[cfg(unix)]
fn open_help(s: &mut Session) {
    s.send(b"/help\r");
    s.wait_for("help", |s| {
        s.lines()
            .iter()
            .any(|l| l.contains("←/→ or tab to switch · ↑/↓ to scroll · Esc to close"))
    });
}

fn open_transcript(s: &mut Session) {
    s.send(b"/transcript\r");
    s.wait_for("the transcript viewer", |s| {
        s.lines()
            .iter()
            .any(|l| l.contains("Showing detailed transcript"))
    });
}

#[cfg(unix)]
fn open_search(s: &mut Session) {
    s.send(b"\x12");
    s.wait_for("reverse search", |s| {
        s.lines().iter().any(|l| l.contains("(reverse-search)"))
    });
}

#[cfg(unix)]
const EXIT_LIMIT: Duration = Duration::from_secs(4);

#[cfg(unix)]
fn signalled_with_open(open: fn(&mut Session), signal: libc::c_int, name: &str) -> Timing {
    let stalls = Stalls::watch();
    let mut s = launch(Setup::default());
    ready(&mut s);
    open(&mut s);
    let pid = s.pid().expect("pid") as libc::pid_t;
    let sent = std::time::Instant::now();
    unsafe {
        libc::kill(pid, signal);
    }
    let (_, died_of) = s.wait_end();
    let took = sent.elapsed();
    let stall = stalls.longest_since(sent);
    assert!(
        took.saturating_sub(stall) < EXIT_LIMIT,
        "{name} took {took:?} to end the process; the test process stalled for at most {stall:?} meanwhile"
    );
    assert_eq!(s.count(ALT_OFF), s.count(ALT_ON), "left the screen");
    assert!(!s.screen().alternate_screen(), "{}", s.dump());
    assert_eq!(
        s.count(b"\x1b[<1u"),
        s.count(KITTY_PUSH),
        "every push popped"
    );
    assert_eq!(s.count(MOUSE_OFF), s.count(MOUSE_ON), "mouse reporting off");
    assert!(s.count(b"\x1b[?2004l") >= 1, "bracketed paste off");
    assert!(cooked(&s), "terminal mode restored");
    let died_of = died_of.unwrap_or_default();
    assert!(died_of.contains(name), "ends like the signal: {died_of:?}");
    if took < EXIT_LIMIT {
        Timing::Kept
    } else {
        Timing::Stalled(format!(
            "{name} took {took:?}, the test process stalled for {stall:?}"
        ))
    }
}

#[cfg(unix)]
#[test]
fn sigterm_and_sighup_while_help_the_viewer_or_search_is_open_restore_the_terminal() {
    for open in [open_help, open_transcript, open_search] {
        retry_stalled(3, || signalled_with_open(open, libc::SIGTERM, "Terminated"));
        retry_stalled(3, || signalled_with_open(open, libc::SIGHUP, "Hangup"));
    }
}

#[test]
fn a_lone_esc_closes_the_transcript_viewer_without_another_key() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    open_transcript(&mut s);
    s.send(b"\x1b");
    s.wait_for("the viewer closed", |s| {
        !s.lines()
            .iter()
            .any(|l| l.contains("Showing detailed transcript"))
    });
    s.settle(Duration::from_millis(100));
    assert_eq!(s.draft_lines(), [""]);
    s.send(b"x");
    s.wait_for("typing reaches the box", |s| s.draft_lines() == ["x"]);
    quit(&mut s);
}

#[cfg(unix)]
fn clear_draft(s: &mut Session) {
    s.send(CTRL_C);
    s.wait_for("draft cleared", |s| s.draft_lines() == [""]);
    s.settle(Duration::from_millis(60));
}

fn draft_after(s: &mut Session, keys: &[&[u8]], want: &[&str]) {
    for key in keys {
        s.send(key);
        s.settle(Duration::from_millis(40));
    }
    let want: Vec<String> = want.iter().map(|l| l.to_string()).collect();
    let what = format!("draft {want:?}");
    s.wait_for(&what, move |s| s.draft_lines() == want);
}

#[cfg(unix)]
fn esc_hint(s: &Session) -> bool {
    s.lines().iter().any(|l| l.contains("Esc again to clear"))
}

#[cfg(unix)]
#[test]
fn csi_u_key_matrix_and_capslock_numlock_bits_work_in_pty() {
    let mut s = launch(Setup {
        script: "pace instant\nawait-input\nassistant one\nend\nawait-input\ntasks {\"tasks\":[{\"id\":\"1\",\"subject\":\"Ship it\",\"status\":\"pending\"}]}\nassistant two\nend\n",
        ..Setup::default()
    });
    ready(&mut s);
    assert!(
        find(&s.raw, KITTY_PUSH).is_some(),
        "the keyboard protocol is on"
    );

    draft_after(
        &mut s,
        &[
            b"hello world",
            b"\x1b[1;65D",
            b"X",
            b"\x1b[1;129H",
            b"Y",
            b"\x1b[1;193F",
            b"Z",
            b"\x1b[1;65H",
            b"\x1b[3;129~",
        ],
        &["hello worlXdZ"],
    );
    clear_draft(&mut s);

    draft_after(
        &mut s,
        &[
            b"hello worlds",
            b"\x1b[127;2u",
            b"\x1b[27;2;127~",
            b"\x1b[104;5u",
            b"\x1b[27;5;104~",
            b"\x1b[127;66u",
        ],
        &["hello w"],
    );
    clear_draft(&mut s);

    for undo in [
        &b"\x1b[95;5u"[..],
        b"\x1b[45;6u",
        b"\x1b[47;5u",
        b"\x1b[27;6;45~",
        b"\x1b[27;5;95~",
        b"\x1b[95;69u",
    ] {
        draft_after(&mut s, &[b"hello", b"\x7f"], &["hell"]);
        draft_after(&mut s, &[undo], &["hello"]);
        clear_draft(&mut s);
    }

    draft_after(
        &mut s,
        &[
            b"a",
            b"\x1b[27;2;32~",
            b"b",
            b"\x1b[32;2u",
            b"c",
            b"\x1b[27;66;32~",
            b"d",
            b"\x1b[32;130u",
            b"e",
        ],
        &["a b c d e"],
    );
    clear_draft(&mut s);

    draft_after(
        &mut s,
        &[
            b"line1",
            b"\x1b[13;3u",
            b"line2",
            b"\x1b[27;3;13~",
            b"line3",
            b"\x1b[13;67u",
            b"line4",
        ],
        &["line1", "line2", "line3", "line4"],
    );
    clear_draft(&mut s);

    draft_after(
        &mut s,
        &[
            b"line1",
            b"\x1b[106;5u",
            b"line2",
            b"\x1b[27;5;106~",
            b"line3",
            b"\x1b[106;133u",
            b"line4",
        ],
        &["line1", "line2", "line3", "line4"],
    );
    clear_draft(&mut s);

    for esc in [&b"\x1b[27u"[..], b"\x1b[27;1u", b"\x1b[27;65u"] {
        draft_after(&mut s, &[b"keep me"], &["keep me"]);
        s.send(esc);
        s.wait_for("esc hint", esc_hint);
        assert_eq!(s.draft_lines(), ["keep me"]);
        s.send(esc);
        s.wait_for("second esc clears", |s| s.draft_lines() == [""]);
        s.settle(Duration::from_millis(60));
    }

    draft_after(&mut s, &[b"first"], &["first"]);
    s.send(b"\x1b[109;5u");
    s.wait_for("ctrl m submits", |s| {
        s.transcript_rows().iter().any(|l| l == "❯ first")
            && s.lines().iter().any(|l| l.contains("one"))
    });
    s.wait_for("turn over", |s| s.status().contains(";input"));
    s.send(b"\x1b[1;65A");
    s.wait_for("up with caps lock recalls history", |s| {
        s.draft_lines() == ["first"]
    });
    clear_draft(&mut s);
    draft_after(&mut s, &[b"second"], &["second"]);
    s.send(b"\x1b[27;5;109~");
    s.wait_for("ctrl m in the xterm form submits", |s| {
        s.transcript_rows().iter().any(|l| l == "❯ second")
            && s.lines().iter().any(|l| l.contains("two"))
    });
    s.wait_for("turn over", |s| s.status().contains(";input"));

    let task_row = |s: &Session| s.lines().iter().any(|l| l == "  ◻ Ship it");
    s.wait_for("task list shown", task_row);
    s.send(b"\x1b[116;5u");
    s.wait_for("ctrl t hides the task list", |s| !task_row(s));
    s.send(b"\x1b[116;69u");
    s.wait_for("ctrl t with caps lock shows it again", task_row);

    s.send(b"\x1b[114;5u");
    s.wait_for("ctrl r opens the search", |s| {
        s.footer() == "(reverse-search)`':"
    });
    s.send(b"fir");
    s.wait_for("search match", |s| {
        s.footer() == "(reverse-search)`fir': first"
    });
    s.send(b"\x1b[27u");
    s.wait_for("csi u esc closes the search", |s| {
        !s.footer().contains("reverse-search") && s.draft_lines() == [""]
    });
    assert!(
        !s.lines()
            .iter()
            .any(|l| l.contains("27u") || l.contains("[27")),
        "{}",
        s.dump()
    );

    s.send(b"\x1b[111;5u");
    s.wait_for("ctrl o opens the model picker", |s| {
        s.lines().iter().any(|l| l.contains("esc cancel"))
    });
    s.send(b"\x1b[27u");
    s.wait_for("csi u esc closes the picker", |s| {
        !s.lines().iter().any(|l| l.contains("esc cancel")) && s.draft_lines() == [""]
    });

    quit(&mut s);
}

#[cfg(unix)]
const CTRL_R: &[u8] = b"\x12";
const ESC: &[u8] = b"\x1b";

#[cfg(unix)]
fn searching(s: &Session) -> bool {
    s.lines().iter().any(|l| l.contains("(reverse-search)"))
}

fn viewer_open(s: &Session) -> bool {
    s.lines()
        .iter()
        .any(|l| l.contains("Showing detailed transcript"))
}

fn open_viewer(s: &mut Session) {
    type_draft(s, "/transcript");
    s.send(ENTER);
    s.wait_for("transcript viewer", viewer_open);
}

#[cfg(unix)]
const LONE_ESC_WAIT: Duration = Duration::from_millis(100);
#[cfg(unix)]
const FRAME_MARK: &[u8] = b"\x1b]7717;";

#[cfg(unix)]
fn split_arrow(s: &mut Session, stalls: &Stalls, resize: bool, rest: &[u8]) -> Option<String> {
    let esc_sent = Instant::now();
    s.send(ESC);
    std::thread::sleep(Duration::from_millis(5));
    if resize {
        let cols = if s.cols == 80 { 70 } else { 80 };
        s.parser.screen_mut().set_size(s.rows, cols);
        s.cols = cols;
        s.master()
            .resize(portable_pty::PtySize {
                rows: s.rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .expect("resize");
    }
    std::thread::sleep(Duration::from_millis(5));
    s.send(rest);
    let apart = esc_sent.elapsed();
    (apart >= LONE_ESC_WAIT).then(|| {
        format!(
            "ESC and {:?} were written {apart:?} apart, the test process stalled for {:?}",
            String::from_utf8_lossy(rest),
            stalls.longest_since(esc_sent)
        )
    })
}

#[cfg(unix)]
fn arrow_split_in_search_and_viewer(resize: bool, rest: &[u8]) -> Timing {
    let stalls = Stalls::watch();
    let mut s = launch(Setup::default());
    ready(&mut s);
    s.send(CTRL_R);
    s.wait_for("reverse search", searching);
    s.send(b"zz");
    s.wait_for("query", |s| {
        s.lines().iter().any(|l| l.contains("(reverse-search)`zz'"))
    });
    if let Some(why) = split_arrow(&mut s, &stalls, resize, rest) {
        return Timing::Stalled(why);
    }
    s.wait_for("search ended", |s| !searching(s));
    s.settle(Duration::from_millis(300));
    assert_eq!(s.draft_lines(), [""], "{}", s.dump());

    open_viewer(&mut s);
    if let Some(why) = split_arrow(&mut s, &stalls, resize, rest) {
        return Timing::Stalled(why);
    }
    s.settle(Duration::from_millis(300));
    assert!(viewer_open(&s), "{}", s.dump());
    let frames = s.count(FRAME_MARK);
    s.send(b"q");
    s.wait_for("viewer closed by q", |s| !viewer_open(s));
    s.settle(Duration::from_millis(100));
    s.wait_for("the prompt drawn in a frame after q", |s| {
        let (a, b) = s.input_rows();
        !viewer_open(s) && s.count(FRAME_MARK) > frames && a < b && s.lines()[a].starts_with('❯')
    });
    assert_eq!(s.draft_lines(), [""], "{}", s.dump());
    quit(&mut s);
    Timing::Kept
}

#[cfg(unix)]
#[test]
fn an_arrow_key_split_by_a_resize_does_not_end_search_or_close_the_viewer() {
    retry_stalled(3, || arrow_split_in_search_and_viewer(true, b"[A"));
}

#[cfg(unix)]
#[test]
fn an_arrow_key_split_without_a_resize_does_not_end_search_or_close_the_viewer() {
    retry_stalled(3, || arrow_split_in_search_and_viewer(false, b"[A"));
}

#[cfg(unix)]
#[test]
fn an_ss3_arrow_key_split_after_its_esc_does_not_end_search_or_close_the_viewer() {
    retry_stalled(3, || arrow_split_in_search_and_viewer(false, b"OA"));
}

#[test]
fn a_lone_esc_still_closes_the_viewer_at_once() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    open_viewer(&mut s);
    s.settle(Duration::from_millis(100));
    let sent = std::time::Instant::now();
    s.send(ESC);
    s.wait_for("viewer closed by Esc", |s| !viewer_open(s));
    let took = sent.elapsed();
    assert!(took < Duration::from_millis(300), "Esc took {took:?}");
    s.settle(Duration::from_millis(200));
    assert_eq!(s.draft_lines(), [""], "{}", s.dump());
    quit(&mut s);
}

#[test]
fn esc_and_a_letter_in_one_write_are_still_alt_with_that_letter() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "ab cd");
    s.settle(Duration::from_millis(100));
    s.send(b"\x1bb");
    s.settle(Duration::from_millis(200));
    s.send(b"X");
    s.wait_for("X typed before the last word", |s| {
        s.draft_lines() == ["ab Xcd"]
    });
    quit(&mut s);
}

fn esc_then(s: &mut Session, key: &[u8]) {
    s.send(ESC);
    s.settle(Duration::from_millis(30));
    s.send(key);
}

#[test]
fn esc_then_enter_in_separate_writes_submits_instead_of_adding_a_line() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "abc");
    s.settle(Duration::from_millis(100));
    esc_then(&mut s, ENTER);
    s.wait_for("abc submitted", |s| {
        s.transcript_rows().iter().any(|l| l == "❯ abc")
    });
    s.settle(Duration::from_millis(200));
    assert_ne!(s.draft_lines(), ["abc", ""], "{}", s.dump());
    quit(&mut s);
}

#[test]
fn esc_then_a_letter_in_separate_writes_types_the_letter() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "ab cd");
    s.settle(Duration::from_millis(100));
    esc_then(&mut s, b"b");
    s.settle(Duration::from_millis(300));
    assert_eq!(s.draft_lines(), ["ab cdb"], "{}", s.dump());
    quit(&mut s);
}

const PERMISSION_SCRIPT: &str =
    "await-input\npermission Bash {\"command\":\"ls\"}\nassistant done\nend\n";

fn permission_box_open(draft: &str) -> Session {
    let mut s = launch(Setup {
        script: PERMISSION_SCRIPT,
        ..Setup::default()
    });
    ready(&mut s);
    type_draft(&mut s, "go");
    s.send(ENTER);
    s.wait_for("generating", |s| s.status().contains("generating"));
    if !draft.is_empty() {
        type_draft(&mut s, draft);
    }
    s.send(F12);
    s.wait_for("permission box", |s| s.status().contains("dialog"));
    s.settle(Duration::from_millis(700));
    s
}

#[test]
fn esc_then_y_in_separate_writes_denies_the_permission_and_types_y() {
    let mut s = permission_box_open("");
    esc_then(&mut s, b"y");
    s.wait_for("permission box closed", |s| !s.status().contains("dialog"));
    s.wait_for("y in the prompt", |s| s.draft_lines() == ["y"]);
    quit(&mut s);
}

#[test]
fn esc_then_enter_in_separate_writes_denies_the_permission_and_enter_reaches_the_prompt() {
    let mut s = permission_box_open("abc");
    esc_then(&mut s, ENTER);
    s.wait_for("permission box closed", |s| !s.status().contains("dialog"));
    s.wait_for("enter took the draft", |s| s.draft_lines() == [""]);
    quit(&mut s);
}

#[cfg(unix)]
const TITLE_SAVE: &[u8] = b"\x1b[22;0t";
#[cfg(unix)]
const TITLE_RESTORE: &[u8] = b"\x1b]0;\x07\x1b[23;0t";
#[cfg(unix)]
const TITLE_SET: &[u8] = b"\x1b]0;";

#[cfg(unix)]
fn title_set_after_last_save(s: &Session) -> bool {
    let Some(at) = s
        .raw
        .windows(TITLE_SAVE.len())
        .rposition(|w| w == TITLE_SAVE)
    else {
        return false;
    };
    let tail = &s.raw[at + TITLE_SAVE.len()..];
    tail.windows(TITLE_SET.len() + 1)
        .any(|w| w.starts_with(TITLE_SET) && w[TITLE_SET.len()] != 0x07)
}

#[cfg(unix)]
#[test]
fn ctrl_z_gives_the_title_back_while_stopped_and_sets_it_again_on_resume() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    assert_eq!(s.count(TITLE_SAVE), 1);
    assert!(title_set_after_last_save(&s));
    let mark = s.raw.len();
    s.send(CTRL_Z);
    s.wait_for("left the screen", |s| {
        find(&s.raw[mark..], ALT_OFF).is_some()
    });
    s.settle(Duration::from_millis(200));
    assert!(
        find(&s.raw[mark..], TITLE_RESTORE).is_some(),
        "{:?}",
        String::from_utf8_lossy(&s.raw[mark..])
    );
    let pid = s.pid().expect("pid") as libc::pid_t;
    unsafe {
        libc::kill(pid, libc::SIGCONT);
    }
    s.wait_for("alternate screen entered again", |s| s.count(ALT_ON) == 2);
    s.wait_for("title saved and set again", |s| {
        s.count(TITLE_SAVE) == 2 && title_set_after_last_save(s)
    });
    quit(&mut s);
    assert_eq!(s.count(TITLE_RESTORE), 2);
}

#[cfg(unix)]
#[test]
fn a_stop_signal_from_outside_gives_the_title_back_until_continued() {
    let mut s = launch(Setup::default());
    ready(&mut s);
    type_draft(&mut s, "abc");
    let mark = s.raw.len();
    let pid = s.pid().expect("pid") as libc::pid_t;
    unsafe {
        libc::kill(pid, libc::SIGTSTP);
    }
    let want = metacodes_tui::term::rescue::sequence(true, true);
    s.wait_for("rescue bytes", |s| {
        find(&s.raw[mark..], want.as_bytes()).is_some()
    });
    s.settle(Duration::from_millis(100));
    assert!(
        find(&s.raw[mark..], TITLE_RESTORE).is_some(),
        "{:?}",
        String::from_utf8_lossy(&s.raw[mark..])
    );
    unsafe {
        libc::kill(pid, libc::SIGCONT);
    }
    s.wait_for("alternate screen entered again", |s| s.count(ALT_ON) == 2);
    s.wait_for("title saved and set again", |s| {
        s.count(TITLE_SAVE) == 2 && title_set_after_last_save(s)
    });
    quit(&mut s);
    assert_eq!(s.count(TITLE_RESTORE), 2);
}

#[cfg(unix)]
#[test]
fn ctrl_z_writes_no_title_when_titles_are_off() {
    let mut s = launch(Setup {
        env: vec![("METACODES_NO_TERMINAL_TITLE", "1".to_string())],
        ..Setup::default()
    });
    ready(&mut s);
    let pid = s.pid().expect("pid") as libc::pid_t;
    let mark = s.raw.len();
    s.send(CTRL_Z);
    s.wait_for("left the screen", |s| {
        find(&s.raw[mark..], ALT_OFF).is_some()
    });
    s.settle(Duration::from_millis(200));
    unsafe {
        libc::kill(pid, libc::SIGCONT);
    }
    s.wait_for("back after ctrl z", |s| s.count(ALT_ON) == 2);
    let mark = s.raw.len();
    unsafe {
        libc::kill(pid, libc::SIGTSTP);
    }
    s.wait_for("left on the outside stop", |s| {
        find(&s.raw[mark..], ALT_OFF).is_some()
    });
    s.settle(Duration::from_millis(100));
    unsafe {
        libc::kill(pid, libc::SIGCONT);
    }
    s.wait_for("back after the outside stop", |s| s.count(ALT_ON) == 3);
    quit(&mut s);
    assert_eq!(s.count(TITLE_SAVE), 0);
    assert_eq!(s.count(TITLE_SET), 0);
}
