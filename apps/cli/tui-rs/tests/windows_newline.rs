#![cfg(windows)]

mod common;

use std::time::Duration;

use common::*;
use metacodes_tui::term::newline::NEWLINE_ENV;

const FIRST_FRAME: Duration = Duration::from_secs(12);
const TYPING_PAUSE: Duration = Duration::from_millis(300);
const A_KEY: [&str; 2] = ["65;30;97;1;0;1", "65;30;97;0;0;1"];
const B_KEY: [&str; 2] = ["66;48;98;1;0;1", "66;48;98;0;0;1"];
const SHIFT_ENTER: [&str; 4] = [
    "16;42;0;1;16;1",
    "13;28;13;1;16;1",
    "13;28;13;0;16;1",
    "16;42;0;0;0;1",
];
const PLAIN_ENTER: [&str; 2] = ["13;28;13;1;0;1", "13;28;13;0;0;1"];
const BACKSLASH: [&str; 2] = ["220;43;92;1;0;1", "220;43;92;0;0;1"];
const WINDOWS_TERMINAL: (&str, &str) = ("WT_SESSION", "7f1e8a52-1b0c-4a55-9d0e-3f0c5a8d2b61");

fn key_records(records: &[&str]) -> Vec<u8> {
    records
        .iter()
        .flat_map(|record| format!("\x1b[{record}_").into_bytes())
        .collect()
}

fn launch(env: &[(&str, &str)]) -> Session {
    let (mut spec, dir) = Spawn::demo("await-input\nassistant hello\nend\n", 100, 30);
    for (name, value) in env {
        spec.env.push((name.to_string(), value.to_string()));
    }
    let mut s = Session::start(spec, dir);
    assert!(
        s.try_wait_for(FIRST_FRAME, |s| s.draft_lines() == [""]),
        "no input box\n{}",
        s.dump()
    );
    s
}

fn newline_lines(s: &Session) -> Vec<String> {
    s.lines()
        .iter()
        .filter(|l| l.contains("for newline"))
        .map(|l| l.trim().to_string())
        .collect()
}

fn sent_messages(s: &Session) -> Vec<String> {
    let lines = s.lines();
    let (first_draft_row, _) = s.input_rows();
    lines[..first_draft_row.saturating_sub(1)]
        .iter()
        .filter(|l| l.starts_with("❯ "))
        .cloned()
        .collect()
}

fn press(s: &mut Session, records: &[&str], draft: &[&str]) {
    s.send(&key_records(records));
    let want: Vec<String> = draft.iter().map(|l| l.to_string()).collect();
    s.wait_for("draft", move |s| s.draft_lines() == want);
    s.settle(TYPING_PAUSE);
}

#[test]
fn a_shift_enter_key_record_is_a_newline_and_moves_the_footer() {
    let mut s = launch(&[(NEWLINE_ENV, "ctrl-j")]);
    assert_eq!(newline_lines(&s), ["ctrl + j for newline"], "{}", s.dump());
    press(&mut s, &A_KEY, &["a"]);
    press(&mut s, &SHIFT_ENTER, &["a", ""]);
    press(&mut s, &B_KEY, &["a", "b"]);
    let hints = newline_lines(&s);
    assert_eq!(hints.len(), 1, "{}", s.dump());
    assert!(hints[0].starts_with("shift + "), "{}", s.dump());
    assert_eq!(sent_messages(&s), Vec::<String>::new(), "{}", s.dump());

    s.send(&key_records(&PLAIN_ENTER));
    s.wait_for("the message is sent", |s| sent_messages(s) == ["❯ a"]);
}

fn footer_of_a_draft_continued_with_a_backslash(env: &[(&str, &str)]) -> (Vec<String>, String) {
    let mut s = launch(env);
    let above = newline_lines(&s);
    press(&mut s, &A_KEY, &["a"]);
    press(&mut s, &BACKSLASH, &["a\\"]);
    press(&mut s, &PLAIN_ENTER, &["a", ""]);
    assert_eq!(sent_messages(&s), Vec::<String>::new(), "{}", s.dump());
    let footer = s
        .footer()
        .trim()
        .split("  ")
        .next()
        .unwrap_or_default()
        .to_string();
    (above, footer)
}

#[test]
fn windows_terminal_shows_shift_enter_before_any_key() {
    let (above, footer) =
        footer_of_a_draft_continued_with_a_backslash(&[(NEWLINE_ENV, "ctrl-j"), WINDOWS_TERMINAL]);
    assert_eq!(above, Vec::<String>::new());
    assert!(footer.starts_with("shift + "), "{footer}");

    let (above, footer) = footer_of_a_draft_continued_with_a_backslash(&[
        (NEWLINE_ENV, "ctrl-j"),
        WINDOWS_TERMINAL,
        ("TERM_PROGRAM", "vscode"),
    ]);
    assert_eq!(above, ["ctrl + j for newline"]);
    assert_eq!(footer, "ctrl + j for newline");
}

#[test]
fn a_newline_notice_that_fills_the_row_keeps_its_last_letter() {
    let s = launch(&[(NEWLINE_ENV, "ctrl-j:setup-available")]);
    let notice = newline_lines(&s);
    let words: Vec<Vec<&str>> = notice
        .iter()
        .map(|l| l.split_whitespace().collect())
        .collect();
    let want: Vec<&str> = "ctrl + j for newline · /terminal-setup makes shift + ⏎ work here"
        .split_whitespace()
        .collect();
    assert_eq!(words, [want], "{}", s.dump());
}

fn pasted_records(text: &str) -> Vec<u8> {
    let records: Vec<String> = text
        .chars()
        .flat_map(|c| {
            let (vk, scan, unit) = match c {
                '\r' | '\n' => (13, 28, 13),
                '\x1b' => (27, 1, 27),
                _ => (0, 0, c as u32),
            };
            [1, 0].map(|down| format!("{vk};{scan};{unit};{down};0;1"))
        })
        .collect();
    let records: Vec<&str> = records.iter().map(String::as_str).collect();
    key_records(&records)
}

#[test]
fn esc_cr_in_a_paste_is_one_line_break_and_nothing_is_sent() {
    for paste in [
        b"\x1b[200~first\x1b\rsecond\x1b[201~".to_vec(),
        pasted_records("first\x1b\rsecond"),
    ] {
        let mut s = launch(&[]);
        s.send(&paste);
        s.wait_for("two draft lines", |s| {
            s.draft_lines() == ["first", "second"]
        });
        s.settle(TYPING_PAUSE);
        assert_eq!(s.draft_lines(), ["first", "second"], "{}", s.dump());
        assert_eq!(sent_messages(&s), Vec::<String>::new(), "{}", s.dump());
    }
}

#[test]
fn a_paste_of_key_records_ending_in_a_line_break_folds_and_sends_nothing() {
    let (mut spec, dir) = Spawn::demo("await-input\nassistant hello\nend\n", 100, 30);
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    spec.args.push("--state-dir".into());
    spec.args.push(state.to_string_lossy().into_owned());
    let mut s = Session::start(spec, dir);
    assert!(
        s.try_wait_for(FIRST_FRAME, |s| s.draft_lines() == [""]),
        "no input box\n{}",
        s.dump()
    );
    s.send(&pasted_records("lf alpha\rlf beta\rlf gamma\r"));
    s.wait_for("the folded paste", |s| {
        s.draft_lines() == ["[Pasted text #1 +3 lines]"]
    });
    s.settle(TYPING_PAUSE);
    assert_eq!(s.draft_lines(), ["[Pasted text #1 +3 lines]"]);
    assert_eq!(sent_messages(&s), Vec::<String>::new(), "{}", s.dump());
    let stored = s.dir.path().join("state").join("pastes").join("1.txt");
    assert_eq!(
        std::fs::read_to_string(stored).unwrap(),
        "lf alpha\nlf beta\nlf gamma\n"
    );

    s.send(&key_records(&PLAIN_ENTER));
    s.wait_for("the message is sent", |s| {
        sent_messages(s) == ["❯ [Pasted text #1 +3 lines]"]
    });
}

#[test]
fn a_reply_row_that_ends_with_a_wide_character_in_the_last_column_keeps_it() {
    let row = "一二三四五六七八九十一二三四五六七八九";
    let (spec, dir) = Spawn::demo(&format!("user hi\nassistant {row}\nend\n"), 40, 12);
    let mut s = Session::start(spec, dir);
    s.wait_step(0);
    s.advance(1, 1);
    s.advance(1, 2);
    let want = format!("⏺ {row}");
    s.wait_for("the whole reply row", |s| s.lines().contains(&want));
}

#[test]
fn a_draft_whose_rows_reach_the_last_column_keeps_every_character() {
    let squash = |s: &Session| -> String {
        s.draft_lines()
            .concat()
            .chars()
            .filter(|c| !c.is_whitespace())
            .collect()
    };
    for (cols, rows) in [(60, 20), (100, 30)] {
        let full_row: String = "一二三四五六七八九十"
            .chars()
            .cycle()
            .take(usize::from(cols - 2) / 2)
            .collect();
        let draft = format!("{full_row}然后折行继续写到行尾为止");
        let (spec, dir) = Spawn::demo("user hi\n", cols, rows);
        let mut s = Session::start(spec, dir);
        s.wait_step(0);
        s.send(format!("\x1b[200~{draft}\x1b[201~").as_bytes());
        s.wait_for(&format!("the whole draft at {cols}x{rows}"), |s| {
            squash(s) == draft
        });
    }
}
