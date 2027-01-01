mod common;

use std::time::Duration;

use common::*;

fn start(script: &str, cols: u16, rows: u16) -> Session {
    let (spec, dir) = Spawn::demo(script, cols, rows);
    let mut s = Session::start(spec, dir);
    s.wait_step(0);
    s
}

fn transcript_rows(s: &Session) -> Vec<String> {
    s.transcript_rows()
}

#[test]
fn check1_reading_position_survives_streaming_and_resize() {
    let mut s = start(&stream_script(120), 100, 30);
    s.advance(70, 70);
    assert!(s.status().contains("follow"), "{}", s.dump());
    s.send(PGUP);
    s.wait_for("scrolled", |s| s.status().contains("scrolled"));
    s.advance(5, 75);
    let before = transcript_rows(&s);
    let top = before[0].clone();
    assert!(
        top.trim_start().starts_with('L'),
        "top row should be a marked line: {top:?}"
    );
    let marker: String = top.chars().take(6).collect();
    assert!(
        before.iter().any(|l| l.contains("new content below")),
        "hint row missing\n{}",
        s.dump()
    );

    s.resize(60, 30);
    assert!(
        transcript_rows(&s)[0].starts_with(&marker),
        "at 60 cols the anchored line {marker} should stay on top\n{}",
        s.dump()
    );
    s.advance(3, 78);
    assert!(transcript_rows(&s)[0].starts_with(&marker), "{}", s.dump());

    s.resize(100, 30);
    let after = transcript_rows(&s);
    assert_eq!(after, before, "\n{}", s.dump());

    s.send(CTRL_END);
    s.wait_for("follow again", |s| s.status().contains("follow"));
    let newest =
        "  L076 第76行：中文 mixed English 内容，测试阅读位置 reading anchor 76".to_string();
    s.wait_to_show("the newest line at the bottom", true, |s| {
        transcript_rows(s).contains(&newest)
    });
}

fn assert_box_at_bottom(s: &Session, draft_rows: usize) {
    let lines = s.lines();
    let h = lines.len();
    assert!(
        !lines[h - 1].starts_with('─') && lines[h - 1].chars().count() < s.cols as usize,
        "footer row\n{}",
        s.dump()
    );
    assert!(
        lines[h - 2].chars().all(|c| c == '─') && !lines[h - 2].is_empty(),
        "\n{}",
        s.dump()
    );
    let prompt_row = h - 2 - draft_rows;
    assert!(
        lines[prompt_row].starts_with("❯"),
        "prompt row {prompt_row}\n{}",
        s.dump()
    );
    assert!(
        lines[prompt_row - 1].chars().all(|c| c == '─') && !lines[prompt_row - 1].is_empty(),
        "\n{}",
        s.dump()
    );
}

fn assert_box_after_transcript(s: &Session, draft_rows: usize) {
    let lines = s.lines();
    let body = s.body_rows();
    let (top, bottom) = s.input_rows();
    assert_eq!(bottom - top, draft_rows, "\n{}", s.dump());
    assert!(lines[top].starts_with("❯"), "\n{}", s.dump());
    assert!(lines[top - 1].starts_with("──"), "\n{}", s.dump());
    assert!(top >= body + 2, "\n{}", s.dump());
    let activity = &lines[body..top - 2];
    let shown = if body > 0 && activity.len() > 1 && activity[0].is_empty() {
        &activity[1..]
    } else {
        activity
    };
    assert!(
        shown.iter().all(|l| !l.is_empty()),
        "blank rows between the transcript and the box\n{}",
        s.dump()
    );
    assert!(bottom + 2 < lines.len(), "\n{}", s.dump());
    assert!(
        lines[bottom + 2..].iter().all(|l| l.is_empty()),
        "\n{}",
        s.dump()
    );
}

#[test]
fn check2_input_box_follows_a_short_transcript_and_sticks_to_bottom_once_full() {
    let mut s = start(&stream_script(60), 80, 24);
    assert_box_after_transcript(&s, 1);
    s.advance(3, 3);
    assert_box_after_transcript(&s, 1);
    s.advance(40, 43);
    assert_box_at_bottom(&s, 1);
    s.send(b"\x1b[200~one\ntwo\nthree\x1b[201~");
    s.wait_for("three-line draft", |s| s.draft_lines().len() == 3);
    assert_box_at_bottom(&s, 3);
    s.send(PGUP);
    s.wait_for("scrolled", |s| s.status().contains("scrolled"));
    assert_box_at_bottom(&s, 3);
    s.resize(60, 20);
    assert_box_at_bottom(&s, 3);
    s.resize(100, 30);
    assert_box_at_bottom(&s, 3);
    s.send(CTRL_END);
    s.wait_for("follow again", |s| s.status().contains("follow"));
    s.resize(200, 120);
    assert_box_after_transcript(&s, 3);
    s.resize(100, 30);
    assert_box_at_bottom(&s, 3);
    s.advance(5, 48);
    assert_box_at_bottom(&s, 3);
}

fn cursor_char(s: &Session) -> String {
    let (row, col) = s.screen().cursor_position();
    s.screen()
        .cell(row, col)
        .map(|c| c.contents().to_string())
        .unwrap_or_default()
}

#[test]
fn the_screen_parser_takes_a_write_over_a_wide_character_cut_off_by_a_narrower_screen() {
    let mut parser = vt100::Parser::new(2, 61, 0);
    parser.process("\x1b[1;60H你".as_bytes());
    parser.screen_mut().set_size(2, 60);
    parser.process(b"\x1b[1;60H ");
    assert_eq!(parser.screen().contents(), " ".repeat(60));
}

#[test]
fn check3_draft_and_cursor_survive_resize() {
    let mut s = start("user hi\n", 100, 30);
    let draft = "第一段：这是一段很长的草稿，用来测试改宽度以后草稿和光标的位置 the quick brown fox jumps over the lazy dog 再来一些中文字符填满这一行然后折行★继续写到行尾为止";
    s.send(format!("\x1b[200~{draft}\x1b[201~").as_bytes());
    s.wait_for("draft", |s| s.draft_lines().concat().contains("行尾为止"));
    let tail_chars = "继续写到行尾为止".chars().count() + 1;
    let mut lefts = Vec::new();
    for _ in 0..tail_chars {
        lefts.extend_from_slice(LEFT);
    }
    s.send(&lefts);
    s.wait_for("cursor on ★", |s| cursor_char(s) == "★");
    let squash = |v: Vec<String>| {
        v.concat()
            .chars()
            .filter(|c| !c.is_whitespace())
            .collect::<String>()
    };
    let expected: String = draft.chars().filter(|c| !c.is_whitespace()).collect();
    assert_eq!(squash(s.draft_lines()), expected);
    for (cols, rows) in [(60, 20), (41, 18), (100, 30)] {
        s.resize(cols, rows);
        assert_eq!(cursor_char(&s), "★", "at {cols}x{rows}\n{}", s.dump());
        assert_eq!(
            squash(s.draft_lines()),
            expected,
            "at {cols}x{rows}\n{}",
            s.dump()
        );
    }
}

#[test]
fn check9_ctrl_l_repairs_stray_stderr() {
    let mut s = start(&format!("{}end\n", stream_script(20)), 80, 24);
    s.advance(23, 23);
    s.send(b"\x1b[200~draft text\x1b[201~");
    s.wait_for("draft", |s| s.draft_lines().concat().contains("draft text"));
    s.settle(Duration::from_millis(60));
    let before = s.lines();
    let cursor_before = s.screen().cursor_position();
    s.send(F9);
    s.wait_for("stray stderr text", |s| {
        s.lines()
            .iter()
            .any(|l| l.contains("a stray line written by another thread"))
    });
    s.send(CTRL_L);
    s.wait_for("clean screen", |s| {
        !s.lines().iter().any(|l| l.contains("stray line"))
    });
    s.settle(Duration::from_millis(60));
    assert_eq!(s.lines(), before, "\n{}", s.dump());
    assert_eq!(s.screen().cursor_position(), cursor_before);
}

const RICH: &str = r"user 给我讲讲这个仓库的终端界面是怎么画的
assistant 终端界面分成三块：
stream 上面是对话区，下面是多行输入框，最下面一行是状态行。
assistant Mixed 中英混排 line: the renderer wraps 中文 by display width, keeps URLs like https://example.com/a/very/long/path/that/should/not/break intact, and treats 全角标点，句号。as wide glyphs.
code fn main() {\n    println!(\x22你好, world\x22);\n}
table ┌────────┬──────────┐\n│ 名字   │ 状态     │\n├────────┼──────────┤\n│ build  │ 通过 ✅  │\n└────────┴──────────┘
assistant 表情行：👨‍👩‍👧‍👦 家庭 · 🏳️‍🌈 彩虹旗 · 🇨🇳 🇺🇸 🇯🇵 国旗 · 👍🏽 肤色 · 🧑‍💻 程序员
assistant 宽字收尾测试：一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十
stream 😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀
user 第二轮
assistant 再来一段：🇨🇳🇨🇳🇨🇳 👨‍👩‍👧‍👦👨‍👩‍👧‍👦 中文中文中文
end
";

fn full_redraw(s: &mut Session) -> Vec<String> {
    let clears = s.count(b"\x1b[2J");
    s.send(CTRL_L);
    s.wait_for("full redraw", |s| s.count(b"\x1b[2J") > clears);
    s.settle(Duration::from_millis(60));
    s.lines()
}

fn expected_rows(
    script: &str,
    cols: u16,
    rows: u16,
    steps: usize,
    cwd: &std::path::Path,
) -> Vec<String> {
    use ratatui::{Terminal, backend::TestBackend};
    let state = drive(script, cols, rows, steps, cwd);
    let mut term = Terminal::new(TestBackend::new(cols, rows)).unwrap();
    term.draw(|f| metacodes_tui::view::render(&state, f))
        .unwrap();
    let buf = term.backend().buffer().clone();
    (0..rows)
        .map(|y| {
            let mut line = String::new();
            let mut skip = 0;
            for x in 0..cols {
                if skip > 0 {
                    skip -= 1;
                    continue;
                }
                let sym = buf[(x, y)].symbol();
                line.push_str(sym);
                skip = unicode_width::UnicodeWidthStr::width(sym).saturating_sub(1);
            }
            line.trim_end().to_string()
        })
        .collect()
}

fn diff_rows(a: &[String], b: &[String]) -> Vec<(usize, String, String)> {
    a.iter()
        .zip(b.iter())
        .enumerate()
        .filter(|(_, (x, y))| x != y)
        .map(|(i, (x, y))| (i, x.clone(), y.clone()))
        .collect()
}

#[test]
fn check4_cjk_and_emoji_leave_no_ghosts() {
    let steps = RICH.lines().count();
    let mut s = start(RICH, 70, 22);
    for i in 1..=steps {
        s.advance(1, i);
    }
    s.send(PGUP);
    s.wait_for("scrolled", |s| s.status().contains("scrolled"));
    s.send(PGDN);
    s.wait_for("follow", |s| s.status().contains("follow"));
    let expected = expected_rows(RICH, 70, 22, steps, s.dir.path());
    let cjk_rows = |rows: Vec<(usize, String, String)>| {
        rows.into_iter()
            .filter(|(_, a, b)| {
                let emoji = |t: &str| t.chars().any(|c| (c as u32) >= 0x1F000 || c == '\u{200d}');
                !emoji(a) && !emoji(b)
            })
            .collect::<Vec<_>>()
    };
    let cjk_only = |rows: &[(usize, String, String)]| cjk_rows(rows.to_vec()).len();
    s.wait_to_show(
        "every row without emoji as the model draws it",
        Vec::new(),
        |s| cjk_rows(diff_rows(&s.lines(), &expected)),
    );
    let incremental = s.lines();
    let redrawn = full_redraw(&mut s);
    let ghosts = diff_rows(&incremental, &redrawn);
    let model_diff = diff_rows(&redrawn, &expected);
    s.save_raw("check4-emoji.bytes");
    let report = format!(
        "incremental-vs-redraw diffs: {ghosts:#?}\nvt100-vs-ratatui-buffer diffs: {model_diff:#?}\n{}",
        s.dump()
    );
    println!("{report}");
    assert!(ghosts.is_empty(), "{report}");
    assert_eq!(cjk_only(&model_diff), 0, "{report}");
    assert_eq!(moves_after_joined_emoji(&s.raw), Vec::<String>::new());
    if let Some(dir) = Session::evidence_dir() {
        let _ = std::fs::write(dir.join("check4-report.txt"), &report);
    }
}

#[cfg(unix)]
fn typed_around(
    s: &mut Session,
    send_key: impl FnOnce(&mut Session),
) -> (&'static str, Vec<String>) {
    let from = s.raw.len();
    s.send(b"a");
    s.wait_for("draft a", |s| {
        s.draft_lines().first().is_some_and(|l| l == "a")
    });
    send_key(s);
    s.send(b"b");
    s.wait_for("key b reported", |s| {
        s.keys_since(from).iter().any(|k| k == "Char('b')")
    });
    let keys = s.keys_since(from);
    let a = keys.iter().position(|k| k == "Char('a')");
    let b = keys.iter().position(|k| k == "Char('b')");
    let between = match (a, b) {
        (Some(a), Some(b)) if a < b => keys[a + 1..b].to_vec(),
        _ => panic!("keys a and b not reported in order: {keys:?}"),
    };
    s.try_wait_for(STEP_TIMEOUT, |s| {
        s.draft_lines() == ["a", "b"]
            || s.draft_lines() == ["ab"]
            || s.transcript_rows().iter().any(|l| l == "❯ a")
    });
    let draft = s.draft_lines();
    let echoed = s.transcript_rows().iter().any(|l| l == "❯ a");
    let outcome = if draft == ["a", "b"] {
        "newline"
    } else if echoed {
        "submitted"
    } else if draft == ["ab"] {
        "dropped"
    } else {
        "other"
    };
    (outcome, between)
}

#[cfg(unix)]
fn shift_enter_outcome(s: &mut Session, bytes: &[u8]) -> &'static str {
    let (outcome, keys) = typed_around(s, |s| s.send(bytes));
    assert_eq!(keys, ["shift+Enter"]);
    s.send(CTRL_C);
    s.wait_for("draft cleared", |s| s.draft_lines() == [""]);
    outcome
}

#[cfg(unix)]
const ESC_CR_ATTEMPTS: usize = 5;

#[cfg(unix)]
#[derive(Debug, PartialEq)]
enum Arrival {
    OneRead,
    Split,
}

#[cfg(unix)]
fn esc_cr_attempt() -> (Arrival, &'static str, Vec<String>) {
    let mut s = start("user hi\n", 80, 24);
    let (outcome, keys) = typed_around(&mut s, |s| s.send(b"\x1b\r"));
    let arrival = match keys.as_slice() {
        [only] if only == "alt+Enter" => Arrival::OneRead,
        [esc, enter] if esc == "Esc" && enter == "Enter" => Arrival::Split,
        _ => panic!("ESC CR reached the TUI as {keys:?}"),
    };
    (arrival, outcome, keys)
}

#[cfg(unix)]
fn esc_cr_in_one_read() -> (&'static str, Vec<Vec<String>>) {
    let mut splits = Vec::new();
    for _ in 0..ESC_CR_ATTEMPTS {
        let (arrival, outcome, keys) = esc_cr_attempt();
        match arrival {
            Arrival::OneRead => return (outcome, splits),
            Arrival::Split => splits.push(keys),
        }
    }
    panic!("the pty split ESC CR across two reads in all {ESC_CR_ATTEMPTS} attempts: {splits:?}");
}

#[cfg(unix)]
#[test]
fn check5_shift_enter_bytes_written_straight_to_the_pty() {
    let mut s = start("user hi\n", 80, 24);
    let kitty = shift_enter_outcome(&mut s, b"\x1b[13;2u");
    let xterm = shift_enter_outcome(&mut s, b"\x1b[27;2;13~");
    let (esc_cr, splits) = esc_cr_in_one_read();
    println!(
        "CSI 13;2u -> {kitty}; CSI 27;2;13~ -> {xterm}; ESC CR -> {esc_cr} after {} split reads",
        splits.len()
    );
    assert_eq!(kitty, "newline");
    assert_eq!(esc_cr, "newline");
    assert_eq!(xterm, "newline");
}

#[cfg(unix)]
#[test]
fn check5_shift_enter_xterm_split_between_pty_writes() {
    let mut s = start("user hi\n", 80, 24);
    let (outcome, keys) = typed_around(&mut s, |s| {
        s.send(b"\x1b[27;2;");
        s.settle(Duration::from_millis(40));
        s.send(b"13~");
    });
    assert_eq!(keys, ["shift+Enter"]);
    assert_eq!(outcome, "newline");
}

#[cfg(unix)]
#[test]
fn check5_modify_other_keys_ctrl_letters_reach_the_tui() {
    let mut s = start("user hi\n", 80, 24);
    s.send(b"abc");
    s.wait_for("draft abc", |s| {
        s.draft_lines().first().is_some_and(|l| l == "abc")
    });
    s.send(b"\x1b[27;5;97~");
    s.settle(Duration::from_millis(80));
    s.send(b"x");
    s.wait_for("Ctrl+A moved to the start", |s| {
        s.draft_lines().first().is_some_and(|l| l == "xabc")
    });
    s.send(b"\x1b[27;5;99~");
    s.wait_for("Ctrl+C cleared the draft", |s| s.draft_lines() == [""]);
}

#[cfg(unix)]
struct Tmux {
    socket: String,
    tmpdir: std::path::PathBuf,
}

#[cfg(unix)]
impl Drop for Tmux {
    fn drop(&mut self) {
        let _ = std::process::Command::new("tmux")
            .env_remove("TMUX")
            .env("TMUX_TMPDIR", &self.tmpdir)
            .args(["-L", &self.socket, "kill-server"])
            .output();
    }
}

#[cfg(unix)]
fn tmux_outcomes(
    conf: &str,
    label: &str,
    pane_prefix: &str,
) -> Option<Vec<(&'static str, &'static str)>> {
    let tmux = which("tmux")?;
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("demo.script");
    std::fs::write(&script, "user hi\n").unwrap();
    let conf_path = dir.path().join("tmux.conf");
    std::fs::write(&conf_path, conf).unwrap();
    let socket = format!("mtui-{}-{label}", std::process::id());
    let tmpdir = dir.path().to_path_buf();
    let spec = Spawn {
        program: tmux.to_str().unwrap(),
        args: vec![
            "-L".into(),
            socket.clone(),
            "-f".into(),
            conf_path.to_string_lossy().into_owned(),
            "new-session".into(),
            format!(
                "{pane_prefix}exec {} --fake-script {}",
                bin(),
                script.display()
            ),
        ],
        cols: 80,
        rows: 24,
        answers: Answers::default(),
        env: vec![(
            "TMUX_TMPDIR".into(),
            dir.path().to_string_lossy().into_owned(),
        )],
    };
    let mut s = Session::start(spec, dir);
    let guard = Tmux { socket, tmpdir };
    s.wait_for("app inside tmux", |s| {
        s.lines().iter().any(|l| l.contains(PLACEHOLDER))
    });
    s.settle(Duration::from_millis(200));
    let mut results = Vec::new();
    for (name, bytes) in [
        ("CSI 13;2u", &b"\x1b[13;2u"[..]),
        ("CSI 27;2;13~", &b"\x1b[27;2;13~"[..]),
        ("ESC CR", &b"\x1b\r"[..]),
    ] {
        let outcome = tmux_shift_enter(&mut s, bytes);
        results.push((name, outcome));
    }
    drop(guard);
    drop(s);
    Some(results)
}

#[cfg(unix)]
fn tmux_draft(s: &Session) -> Vec<String> {
    let lines = s.lines();
    let is_rule = |l: &String| !l.is_empty() && l.chars().all(|c| c == '─');
    let Some(bottom) = lines.iter().rposition(is_rule) else {
        return Vec::new();
    };
    let mut top = bottom.saturating_sub(1);
    while top > 0 && !is_rule(&lines[top]) {
        top -= 1;
    }
    lines[top + 1..bottom]
        .iter()
        .map(|l| l.chars().skip(2).collect::<String>())
        .map(|l| if l == PLACEHOLDER { String::new() } else { l })
        .collect()
}

#[cfg(unix)]
fn tmux_shift_enter(s: &mut Session, bytes: &[u8]) -> &'static str {
    s.send(b"a");
    s.wait_for("draft a", |s| {
        tmux_draft(s).first().is_some_and(|l| l == "a")
    });
    s.settle(Duration::from_millis(60));
    s.send(bytes);
    s.settle(Duration::from_millis(150));
    s.send(b"b");
    s.settle(Duration::from_millis(200));
    let draft = tmux_draft(s);
    let echoed = s.lines().iter().any(|l| l == "❯ a");
    let outcome = if draft == ["a", "b"] {
        "newline"
    } else if echoed {
        "submitted"
    } else if draft == ["ab"] {
        "dropped"
    } else {
        "other"
    };
    s.send(CTRL_C);
    s.settle(Duration::from_millis(100));
    if outcome == "submitted" {
        s.send(b"\x1b[200~x\x1b[201~");
        s.settle(Duration::from_millis(60));
        s.send(CTRL_C);
        s.settle(Duration::from_millis(100));
    }
    outcome
}

#[cfg(unix)]
fn tmux_case(i: usize, name: &str, conf: &str, prefix: &str) {
    let Some(outcomes) = tmux_outcomes(conf, &format!("c{i}"), prefix) else {
        println!("tmux not found; skipped");
        return;
    };
    let line = format!("tmux {name}: {outcomes:?}\n");
    println!("{line}");
    if let Some(dir) = Session::evidence_dir() {
        let _ = std::fs::write(dir.join(format!("check5-tmux-{i}.txt")), &line);
    }
    assert!(outcomes.contains(&("ESC CR", "newline")), "{line}");
}

#[cfg(unix)]
const REQUEST_MOK: &str = "printf '\\033[>4;1m'; ";
#[cfg(unix)]
const EK_ON_CSIU: &str = "set -g extended-keys on\nset -g extended-keys-format csi-u\n";

#[cfg(unix)]
#[test]
fn check5_tmux_default() {
    tmux_case(0, "default", "", "");
}

#[cfg(unix)]
#[test]
fn check5_tmux_extended_keys_on_csi_u() {
    tmux_case(1, "on + csi-u", EK_ON_CSIU, "");
}

#[cfg(unix)]
#[test]
fn check5_tmux_extended_keys_always_csi_u() {
    tmux_case(
        2,
        "always + csi-u",
        "set -g extended-keys always\nset -g extended-keys-format csi-u\n",
        "",
    );
}

#[cfg(unix)]
#[test]
fn check5_tmux_csi_u_with_modify_other_keys_request() {
    tmux_case(
        3,
        "on + csi-u, pane asks modifyOtherKeys",
        EK_ON_CSIU,
        REQUEST_MOK,
    );
}

#[cfg(unix)]
#[test]
fn check5_tmux_xterm_format_when_the_tui_asks_for_modified_keys() {
    let Some(outcomes) = tmux_outcomes("set -g extended-keys on\n", "c5", "") else {
        println!("tmux not found; skipped");
        return;
    };
    println!("tmux on + xterm, TUI asks: {outcomes:?}");
    assert_eq!(
        outcomes,
        vec![
            ("CSI 13;2u", "newline"),
            ("CSI 27;2;13~", "newline"),
            ("ESC CR", "newline"),
        ]
    );
}

#[cfg(unix)]
#[test]
fn check5_tmux_xterm_format_with_modify_other_keys_request() {
    tmux_case(
        4,
        "on + xterm, pane asks modifyOtherKeys",
        "set -g extended-keys on\n",
        REQUEST_MOK,
    );
}

fn sent_from(s: &Session, first: &str, rows: usize) -> Vec<String> {
    let lines = transcript_rows(s);
    lines
        .iter()
        .position(|l| l == first)
        .map(|at| lines[at..].iter().take(rows).cloned().collect())
        .unwrap_or_default()
}

#[test]
fn check7_multiline_paste_arrives_in_one_piece() {
    let mut s = start("user hi\n", 80, 24);
    s.send(&bracketed_paste("line one\nline two\nline three"));
    s.wait_to_show(
        "the whole paste in the draft",
        ["line one", "line two", "line three"]
            .map(String::from)
            .to_vec(),
        |s| s.draft_lines(),
    );
    assert!(
        !transcript_rows(&s).iter().any(|l| l == "❯ line one"),
        "{}",
        s.dump()
    );
    s.send(CTRL_C);
    s.wait_for("cleared", |s| s.draft_lines() == [""]);
    s.settle(Duration::from_millis(50));

    s.send(&burst("burst alpha\rburst beta\rburst gamma"));
    s.wait_to_show(
        "the whole burst in the draft",
        ["burst alpha", "burst beta", "burst gamma"]
            .map(String::from)
            .to_vec(),
        |s| s.draft_lines(),
    );
    s.settle(Duration::from_millis(100));
    assert_eq!(
        s.draft_lines(),
        ["burst alpha", "burst beta", "burst gamma"]
    );
    assert!(
        !transcript_rows(&s).iter().any(|l| l.starts_with("❯ burst")),
        "{}",
        s.dump()
    );

    s.send(ENTER);
    s.wait_to_show(
        "submitted as one message",
        ["❯ burst alpha", "  burst beta", "  burst gamma"]
            .map(String::from)
            .to_vec(),
        |s| sent_from(s, "❯ burst alpha", 3),
    );
    assert_eq!(s.draft_lines(), [""]);
}

#[test]
fn check7_line_feeds_pasted_without_markers_stay_one_draft() {
    let mut s = start("user hi\n", 80, 24);
    s.send(&burst("lf alpha\nlf beta\nlf gamma\n"));
    s.wait_to_show(
        "the whole paste in the draft",
        ["lf alpha", "lf beta", "lf gamma", ""]
            .map(String::from)
            .to_vec(),
        |s| s.draft_lines(),
    );
    s.settle(Duration::from_millis(150));
    assert_eq!(s.draft_lines(), ["lf alpha", "lf beta", "lf gamma", ""]);
    assert!(
        !transcript_rows(&s).iter().any(|l| l.starts_with("❯ lf")),
        "{}",
        s.dump()
    );

    s.send(ENTER);
    s.wait_to_show(
        "submitted as one message",
        ["❯ lf alpha", "  lf beta", "  lf gamma"]
            .map(String::from)
            .to_vec(),
        |s| sent_from(s, "❯ lf alpha", 3),
    );
    assert_eq!(s.draft_lines(), [""]);
}

fn strip_escapes(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == 0x1b && i + 1 < bytes.len() {
            match bytes[i + 1] {
                b'[' => {
                    i += 2;
                    while i < bytes.len() && !(0x40..=0x7e).contains(&bytes[i]) {
                        i += 1;
                    }
                    i += 1;
                }
                b']' | b'P' | b'_' => {
                    i += 2;
                    while i < bytes.len()
                        && bytes[i] != 0x07
                        && !(bytes[i] == 0x1b && bytes.get(i + 1) == Some(&b'\\'))
                    {
                        i += 1;
                    }
                    i += if i < bytes.len() && bytes[i] == 0x07 {
                        1
                    } else {
                        2
                    };
                }
                _ => i += 2,
            }
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    out
}

#[cfg(unix)]
fn python_replay(
    raw: &[u8],
    rows: u16,
    cols: u16,
    dir: &std::path::Path,
) -> Option<(Vec<String>, String)> {
    let python = which("python3")?;
    let support_dir = manifest_dir().join("tests/support");
    if !support_dir.join("screen.py").is_file() {
        return None;
    }
    let bytes_path = dir.join("frames.bytes");
    std::fs::write(&bytes_path, raw).unwrap();
    let code = format!(
        "import sys, json\nsys.path.insert(0, {support:?})\nfrom screen import Screen\ns = Screen({rows}, {cols})\ns.feed(open({path:?}, 'rb').read())\nprint(json.dumps(s.lines()))\ntry:\n    s.resize({rows}, {cols2})\n    print('resize ok')\nexcept NotImplementedError as e:\n    print('NotImplementedError: ' + str(e))\n",
        support = support_dir.to_string_lossy(),
        path = bytes_path.to_string_lossy(),
        cols2 = cols - 10,
    );
    let out = std::process::Command::new(python)
        .arg("-I")
        .arg("-c")
        .arg(code)
        .output()
        .expect("start Python screen replay");
    assert!(
        out.status.success(),
        "Python screen replay exited with {}: {}",
        out.status,
        String::from_utf8_lossy(&out.stderr)
    );
    let text = std::str::from_utf8(&out.stdout).expect("UTF-8 screen replay output");
    let mut it = text.lines();
    let first = it.next().expect("screen replay produced no rows");
    let rows: Vec<String> = serde_json::from_str(first).expect("JSON array of screen rows");
    let lines = rows.iter().map(|row| row.trim_end().to_owned()).collect();
    Some((lines, it.collect::<Vec<_>>().join("\n")))
}

#[cfg(unix)]
const NO_EMOJI: &str = r"user 同步输出测试
assistant 终端界面分成三块：
stream 上面是对话区，下面是多行输入框，最下面一行是状态行。
code fn main() {\n    println!(\x22你好, world\x22);\n}
table ┌────────┬──────────┐\n│ 名字   │ 状态     │\n└────────┴──────────┘
assistant Mixed 中英混排 line that is long enough to wrap 宽字符 at the right edge of an eighty column screen 再多写一点
";

#[cfg(unix)]
#[test]
fn check8_every_frame_is_synchronized_and_hides_cursor_first() {
    let steps = NO_EMOJI.lines().count();
    let mut s = start(NO_EMOJI, 80, 12);
    s.advance(steps, steps);
    s.send(b"\x1b[200~typed text \xe4\xb8\xad\xe6\x96\x87\x1b[201~");
    s.wait_for("draft", |s| s.draft_lines().concat().contains("typed text"));
    s.send(PGUP);
    s.wait_for("scrolled", |s| s.status().contains("scrolled"));
    s.send(CTRL_END);
    s.wait_for("follow", |s| s.status().contains("follow"));
    let clears = s.count(b"\x1b[2J");
    s.send(CTRL_L);
    s.wait_for("redraw", |s| s.count(b"\x1b[2J") > clears);
    s.settle(Duration::from_millis(80));
    let raw = s.raw.clone();
    s.save_raw("check8-frames.bytes");

    let begin: &[u8] = b"\x1b[?2026h";
    let end: &[u8] = b"\x1b[?2026l";
    let enter_alt = find(&raw, b"\x1b[?1049h").expect("alt screen entered");
    let mut outside = raw[..enter_alt].to_vec();
    let mut frames = 0;
    let mut pos = enter_alt;
    while let Some(off) = find(&raw[pos..], begin) {
        let start = pos + off;
        outside.extend_from_slice(&raw[pos..start]);
        let after = &raw[start + begin.len()..];
        assert!(
            after.starts_with(b"\x1b[?25l"),
            "frame {frames} does not hide the cursor first"
        );
        let close = find(after, end).expect("frame closed");
        assert!(find(&after[..close], begin).is_none(), "nested frame");
        frames += 1;
        pos = start + begin.len() + close + end.len();
    }
    outside.extend_from_slice(&raw[pos..]);
    let printable = strip_escapes(&outside);
    assert!(
        printable.is_empty(),
        "bytes drawn outside synchronized frames: {:?}",
        String::from_utf8_lossy(&printable)
    );
    assert!(frames >= 5, "only {frames} frames");

    let vt = s.lines();
    let dir = tempfile::tempdir().unwrap();
    let Some((py, resize_note)) = python_replay(&raw, 12, 80, dir.path()) else {
        assert!(
            std::env::var_os("CI").is_none(),
            "CI screen replay requires python3 and tests/support/screen.py"
        );
        println!("python3 or tests/support/screen.py not available; replay skipped");
        return;
    };
    println!("frames: {frames}; screen.py resize: {resize_note}");
    assert_eq!(py, vt, "screen.py replay differs from vt100\n{}", s.dump());
    assert!(
        resize_note.starts_with("NotImplementedError"),
        "{resize_note}"
    );
}

#[test]
fn exit_restores_terminal_and_prints_transcript() {
    let (spec, dir) = Spawn::demo(
        "user 退出前的最后一句\nassistant 再见 goodbye\nend\n",
        80,
        24,
    );
    let mut s = Session::start(spec, dir);
    s.wait_step(0);
    s.advance(3, 3);
    assert!(s.screen().alternate_screen());
    #[cfg(unix)]
    if let Some(lflag) = s.termios_lflag() {
        assert_eq!(
            lflag & libc::ICANON as libc::tcflag_t,
            0,
            "pty should be raw while running"
        );
    }
    s.send(CTRL_C);
    s.wait_for("exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    let code = s.wait_exit();
    assert_eq!(code, 0);
    assert!(
        !s.screen().alternate_screen(),
        "still on the alternate screen"
    );
    assert!(!s.screen().hide_cursor(), "cursor left hidden");
    assert!(!s.screen().bracketed_paste(), "bracketed paste left on");
    #[cfg(unix)]
    assert!(s.count(b"\x1b[<1u") >= 1, "kitty flags not popped");
    let text = s.screen().contents();
    assert!(text.contains("❯ 退出前的最后一句"), "{text}");
    assert!(text.contains("再见 goodbye"), "{text}");
    #[cfg(unix)]
    if let Some(lflag) = s.termios_lflag() {
        let mask = (libc::ICANON | libc::ECHO) as libc::tcflag_t;
        assert_eq!(lflag & mask, mask, "raw mode not undone");
    }
}

#[test]
fn panic_restores_terminal() {
    let (spec, dir) = Spawn::demo("user 崩溃之前\npanic\n", 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_step(0);
    s.advance(1, 1);
    s.send(F12);
    let code = s.wait_exit();
    assert_ne!(code, 0);
    assert!(
        !s.screen().alternate_screen(),
        "still on the alternate screen"
    );
    assert!(!s.screen().hide_cursor(), "cursor left hidden");
    assert!(!s.screen().bracketed_paste(), "bracketed paste left on");
    let text = s.screen().contents();
    assert!(text.contains("demo script requested a panic"), "{text}");
    let restore = find(&s.raw, b"\x1b[?1049l").expect("left alt screen");
    let message = find(&s.raw, b"demo script requested a panic").expect("panic message");
    assert!(
        restore < message,
        "panic message printed before the terminal was restored"
    );
    let echoed = s.raw[restore..]
        .windows("崩溃之前".len())
        .position(|w| w == "崩溃之前".as_bytes())
        .map(|at| at + restore)
        .expect("the conversation is written to the main screen");
    assert!(
        echoed < message,
        "the conversation comes before the panic message"
    );
    #[cfg(unix)]
    if let Some(lflag) = s.termios_lflag() {
        let mask = (libc::ICANON | libc::ECHO) as libc::tcflag_t;
        assert_eq!(lflag & mask, mask, "raw mode not undone after panic");
    }
}

#[test]
fn a_panic_caught_in_a_kernel_callback_ends_the_session_cleanly() {
    let message = metacodes_tui::kernel::fake::CALLBACK_PANIC;
    let (spec, dir) = Spawn::demo("user 回调之前\ncallback-panic\n", 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_step(0);
    s.advance(1, 1);
    assert!(s.screen().alternate_screen());
    s.send(&[F12, CTRL_C].concat());
    let (code, signal) = s.wait_end();
    assert_eq!(signal, None, "ended by a signal\n{}", s.dump());
    assert_ne!(code, 0);
    assert!(
        !s.screen().alternate_screen(),
        "still on the alternate screen"
    );
    assert!(!s.screen().hide_cursor(), "cursor left hidden");
    assert!(!s.screen().bracketed_paste(), "bracketed paste left on");
    assert_eq!(s.count(b"\x1b[?1049l"), 1, "{}", s.dump());
    let restore = find(&s.raw, b"\x1b[?1049l").expect("left alt screen");
    let echoed = s.raw[restore..]
        .windows("回调之前".len())
        .position(|w| w == "回调之前".as_bytes())
        .map(|at| at + restore)
        .expect("the conversation is written to the main screen");
    let printed = find(&s.raw[restore..], message.as_bytes())
        .map(|at| at + restore)
        .expect("panic message after the terminal was restored");
    assert!(
        echoed < printed,
        "the conversation comes before the panic message"
    );
    #[cfg(unix)]
    if let Some(lflag) = s.termios_lflag() {
        let mask = (libc::ICANON | libc::ECHO) as libc::tcflag_t;
        assert_eq!(lflag & mask, mask, "raw mode not undone after the panic");
    }
}

#[cfg(unix)]
fn banner_rows(s: &Session) -> (String, String) {
    let lines = s.lines();
    let bottom = lines
        .iter()
        .find(|l| l.starts_with('╰'))
        .cloned()
        .unwrap_or_default();
    (lines[0].clone(), bottom)
}

#[cfg(unix)]
fn assert_banner_whole(s: &Session) {
    let (top, bottom) = banner_rows(s);
    let width = s.cols as usize - 1;
    assert!(
        top.starts_with('╭') && top.ends_with('╮') && top.chars().count() == width,
        "top border at {}x{}\n{}",
        s.cols,
        s.rows,
        s.dump()
    );
    assert!(
        bottom.ends_with('╯') && bottom.chars().count() == width,
        "bottom border at {}x{}\n{}",
        s.cols,
        s.rows,
        s.dump()
    );
}

#[cfg(unix)]
#[test]
fn a_resize_that_brings_no_event_still_lays_the_screen_out_again() {
    let Some(perl) = which("perl") else {
        return;
    };
    let (mut spec, dir) = Spawn::demo("user hi\n", 80, 24);
    let mut args = vec![
        "-e".to_string(),
        "use strict; use POSIX qw(sigprocmask SIG_BLOCK); use Config; my %n; \
         @n{split ' ', $Config{sig_name}} = split ' ', $Config{sig_num}; \
         sigprocmask(SIG_BLOCK, POSIX::SigSet->new($n{WINCH})) or die; exec @ARGV or die"
            .to_string(),
        "--".to_string(),
        bin().to_string(),
    ];
    args.append(&mut spec.args);
    spec.args = args;
    let perl = perl.to_string_lossy().into_owned();
    spec.program = &perl;
    let mut s = Session::start(spec, dir);
    s.wait_step(0);
    assert_banner_whole(&s);
    assert_box_after_transcript(&s, 1);
    s.resize(60, 20);
    assert_banner_whole(&s);
    assert_box_after_transcript(&s, 1);
    s.resize(80, 24);
    assert_banner_whole(&s);
    assert_box_after_transcript(&s, 1);
}

fn word_fg(s: &Session, row_text: &str, word: &str) -> vt100::Color {
    let lines = s.lines();
    let row = lines
        .iter()
        .position(|l| l.contains(row_text))
        .unwrap_or_else(|| panic!("no row with {row_text:?}\n{}", s.dump()));
    let line = &lines[row];
    let byte = line
        .find(&format!("{word} "))
        .or_else(|| line.rfind(word))
        .unwrap_or_else(|| panic!("{word:?} not in {line:?}"));
    let col = line[..byte].chars().count() as u16;
    s.screen()
        .cell(row as u16, col)
        .unwrap_or_else(|| panic!("no cell at {row},{col}"))
        .fgcolor()
}

fn assert_one_whole_box(s: &Session) {
    let lines = s.lines();
    let h = lines.len();
    let cols = s.cols as usize;
    let footer = &lines[h - 1];
    assert!(
        !footer.starts_with('─') && unicode_width::UnicodeWidthStr::width(footer.as_str()) <= cols,
        "footer row\n{}",
        s.dump()
    );
    let borders: Vec<usize> = lines
        .iter()
        .enumerate()
        .filter(|(_, l)| l.chars().count() >= cols - 1 && l.chars().all(|c| c == '─'))
        .map(|(i, _)| i)
        .collect();
    assert_eq!(borders.len(), 2, "two box borders\n{}", s.dump());
    assert_eq!(
        borders[1],
        h - 2,
        "the box sits on the footer\n{}",
        s.dump()
    );
    assert!(
        lines[borders[0] + 1].starts_with("❯"),
        "prompt row\n{}",
        s.dump()
    );
}

const FENCED_STREAM: &str = "user code please
assistant Here:\\n
stream ```python\\n
stream lambda_marker = 1\\n
stream if f: return lambda y: y\\n
stream ```\\n
stream ```rust\\n
stream let mut rust_marker = 1;\\n
stream ```\\n
stream line 00 of the reply\\nline 01 of the reply\\n
stream line 02 of the reply\\nline 03 of the reply\\n
stream line 04 of the reply\\nline 05 of the reply\\n
stream line 06 of the reply\\nline 07 of the reply\\n
stream Done.\\n
end
";

#[test]
fn streamed_fenced_code_highlights_language_and_narrow_footer_holds() {
    let mut s = start(FENCED_STREAM, 40, 12);
    s.send(b"\x1b[Z");
    s.wait_for("accept edits mode", |s| s.footer().contains("⏵⏵"));
    let mut step = 0;
    let mut next = |s: &mut Session| {
        step += 1;
        s.advance(1, step);
        assert_one_whole_box(s);
    };
    for _ in 0..5 {
        next(&mut s);
    }
    assert_eq!(
        s.footer(),
        " ⏵⏵ accept edits on · esc to interrupt",
        "\n{}",
        s.dump()
    );
    let keyword = word_fg(&s, "return lambda", "return");
    assert_ne!(keyword, vt100::Color::Default, "\n{}", s.dump());
    assert_eq!(
        word_fg(&s, "return lambda", "lambda"),
        keyword,
        "lambda is not highlighted like return: the fence language was lost\n{}",
        s.dump()
    );
    assert_ne!(word_fg(&s, "lambda_marker", "lambda_marker"), keyword);
    for _ in 0..3 {
        next(&mut s);
    }
    let rust_keyword = word_fg(&s, "rust_marker", "let");
    assert_ne!(rust_keyword, vt100::Color::Default, "\n{}", s.dump());
    assert_eq!(
        word_fg(&s, "rust_marker", "mut"),
        rust_keyword,
        "mut is not highlighted like let: the fence language was lost\n{}",
        s.dump()
    );
    assert_ne!(word_fg(&s, "rust_marker", "rust_marker"), rust_keyword);
    for _ in 0..7 {
        next(&mut s);
    }
    s.wait_for("back to input", |s| s.status().contains("input"));
    assert_one_whole_box(&s);
    assert!(
        s.footer().starts_with(" ⏵⏵ accept edits on "),
        "\n{}",
        s.dump()
    );
    let shown = s.lines();
    assert!(shown.iter().any(|l| l.trim() == "Done."), "\n{}", s.dump());
}

fn steps_run(s: &Session) -> usize {
    s.mark()
        .split(';')
        .find_map(|f| f.strip_prefix("steps=").and_then(|v| v.parse().ok()))
        .unwrap_or(0)
}

fn burst_rows(text: &str) -> Vec<usize> {
    text.lines()
        .filter_map(|l| {
            let rest = l.trim().strip_prefix("row ")?;
            let n = rest.strip_suffix(" of the burst")?;
            n.parse().ok()
        })
        .collect()
}

#[test]
fn burst_stream_coalesces_redraws_and_keeps_every_line_through_resize_and_esc() {
    let chunks = 3000;
    let mut script = String::from("pace auto 4\nuser go\nassistant burst begins\\n\n");
    for i in 0..chunks {
        script.push_str(&format!(
            "stream row {:04} of the burst\\nrow {:04} of the burst\\n\n",
            2 * i,
            2 * i + 1
        ));
    }
    script.push_str("end\n");
    let (spec, dir) = Spawn::demo(&script, 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_for("the burst", |s| {
        s.lines().iter().any(|l| l.contains("of the burst"))
    });
    let frames_before = s.count(b"\x1b[?2026h");
    let since = std::time::Instant::now();
    let steps_before = steps_run(&s);
    s.wait_for("25 more chunks", |s| steps_run(s) >= steps_before + 25);
    assert!(s.status().contains("generating"), "\n{}", s.dump());
    assert_one_whole_box(&s);
    s.resize(60, 24);
    assert!(s.status().contains("generating"), "\n{}", s.dump());
    assert_one_whole_box(&s);
    s.wait_for("50 more chunks", |s| steps_run(s) >= steps_before + 50);

    let frames = s.count(b"\x1b[?2026h") - frames_before;
    let windows = since.elapsed().as_millis() as usize / 16;
    let steps = steps_run(&s) - steps_before;
    assert!(steps >= 50, "only {steps} chunks streamed\n{}", s.dump());
    assert!(
        frames <= windows + 8,
        "{frames} frames for {steps} streamed chunks in {windows} merge windows: the stream was not coalesced"
    );

    s.send(b"\x1b");
    s.wait_for("the interrupt", |s| s.status().contains("input"));
    s.settle(Duration::from_millis(150));
    assert_one_whole_box(&s);
    assert!(
        !s.lines().iter().any(|l| l.contains("esc to interrupt")),
        "\n{}",
        s.dump()
    );

    s.send(CTRL_C);
    s.wait_for("the exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0);
    let left = s
        .raw
        .windows(8)
        .rposition(|w| w == b"\x1b[?1049l")
        .expect("left the alternate screen");
    let printed = String::from_utf8_lossy(&strip_escapes(&s.raw[left..])).into_owned();
    let rows = burst_rows(&printed);
    let last = *rows.last().expect("the printed transcript has the burst");
    assert!(last + 1 < 2 * chunks, "the burst was not interrupted");
    assert_eq!(
        rows,
        (0..=last).collect::<Vec<_>>(),
        "every streamed row once, in order"
    );
}

const DIALOGS: &str = "user q\npermission Bash {\"command\":\"ls -la /tmp\"}\nask [{\"question\":\"Which sizes?\",\"header\":\"Size\",\"multi\":true,\"options\":[{\"label\":\"Small\",\"description\":\"\",\"preview\":\"\"},{\"label\":\"Medium\",\"description\":\"\",\"preview\":\"\"},{\"label\":\"Large\",\"description\":\"\",\"preview\":\"\"}]}]\nend\n";

fn permission_box(s: &Session) -> Vec<String> {
    let lines = s.lines();
    let top = lines
        .iter()
        .position(|l| l.starts_with("╭─ Permission required"))
        .unwrap_or_else(|| panic!("no permission box\n{}", s.dump()));
    let bottom = top
        + lines[top..]
            .iter()
            .position(|l| l.starts_with('╰'))
            .unwrap_or_else(|| panic!("an open box\n{}", s.dump()));
    let width = lines[top].chars().count();
    for l in &lines[top + 1..bottom] {
        assert!(l.starts_with('│') && l.ends_with('│'), "{}", s.dump());
        assert_eq!(l.chars().count(), width, "{}", s.dump());
    }
    assert!(lines[top].ends_with('╮') && lines[bottom].ends_with('╯'));
    assert_eq!(lines[bottom].chars().count(), width, "{}", s.dump());
    assert!(
        lines[bottom + 1..].iter().all(|l| l.is_empty()),
        "{}",
        s.dump()
    );
    lines[top..=bottom].to_vec()
}

fn still_asking(s: &Session, step: usize) {
    let status = s.status();
    assert!(status.contains(&format!("steps={step};")), "{status}");
    assert!(status.ends_with(";dialog;"), "{status}");
}

fn ask_rows(s: &Session) -> Vec<String> {
    let lines = s.lines();
    let from = lines
        .iter()
        .position(|l| l == "Which sizes?")
        .unwrap_or_else(|| panic!("no question\n{}", s.dump()));
    lines[from..from + 9].to_vec()
}

#[test]
fn resizing_pty_during_permission_and_ask_dialogs_preserves_state_and_layout() {
    let mut s = start(DIALOGS, 80, 24);
    s.advance(2, 2);
    s.wait_for("permission dialog", |s| s.status().contains("dialog"));
    let before = permission_box(&s);
    assert!(before.iter().any(|l| l.contains("[y] Yes, once")));
    for (cols, rows) in [(50, 20), (100, 30), (44, 18), (80, 24)] {
        s.resize(cols, rows);
        still_asking(&s, 2);
        let rows = permission_box(&s);
        assert!(rows[0].chars().count() <= cols as usize, "{}", s.dump());
        assert!(
            rows.iter().any(|l| l.contains("[y] Yes, once")),
            "{}",
            s.dump()
        );
    }
    assert_eq!(permission_box(&s), before);
    s.settle(Duration::from_millis(450));
    s.send(b"y");
    s.wait_for("answered", |s| s.status().contains("generating"));

    s.advance(1, 3);
    s.wait_for("ask dialog", |s| s.status().contains("dialog"));
    s.settle(Duration::from_millis(450));
    s.send(b" ");
    for _ in 0..3 {
        s.settle(Duration::from_millis(450));
        s.send(b"\x1b[B");
    }
    s.settle(Duration::from_millis(450));
    s.send(b"draft-other");
    s.wait_for("the other answer", |s| {
        s.lines().iter().any(|l| l == "❯ 4. [✔] draft-other▏")
    });
    let before = ask_rows(&s);
    assert_eq!(before[2], "  1. [✔] Small");
    for (cols, rows) in [(50, 20), (100, 30), (44, 18), (80, 24)] {
        s.resize(cols, rows);
        still_asking(&s, 3);
        let rows = ask_rows(&s);
        assert_eq!(rows[2], "  1. [✔] Small", "{}", s.dump());
        assert_eq!(rows[5], "❯ 4. [✔] draft-other▏", "{}", s.dump());
        assert!(
            rows[8].starts_with("Type your answer · Enter to submit"),
            "{}",
            s.dump()
        );
    }
    assert_eq!(ask_rows(&s), before);
    s.send(b"!");
    s.wait_for("typing after the resizes", |s| {
        s.lines().iter().any(|l| l == "❯ 4. [✔] draft-other!▏")
    });
    s.settle(Duration::from_millis(450));
    s.send(ENTER);
    s.wait_for("answered", |s| !s.status().contains("dialog"));
}

fn pasted_with(separator: &str, filler: usize) -> (Vec<String>, String) {
    let (mut spec, dir) = Spawn::demo("user hi\n", 80, 24);
    let state = dir.path().join("state");
    spec.args.push("--state-dir".into());
    spec.args.push(state.to_string_lossy().into_owned());
    let mut s = Session::start(spec, dir);
    s.wait_step(0);
    let lines: Vec<String> = (0..80)
        .map(|i| format!("pasted line {i:02}{}", "x".repeat(filler)))
        .collect();
    s.send(&bracketed_paste(&lines.join(separator)));
    s.wait_for("the placeholder", |s| {
        s.draft_lines()
            .iter()
            .any(|l| l.starts_with("[Pasted text #1"))
    });
    let stored =
        std::fs::read_to_string(s.dir.path().join("state").join("pastes").join("1.txt")).unwrap();
    (
        s.draft_lines(),
        stored.replace(&lines.join("\n"), "<the lines joined by LF>"),
    )
}

#[test]
fn a_large_paste_with_carriage_returns_counts_its_lines_and_stores_line_feeds() {
    for (separator, filler) in [("\r", 0), ("\r\n", 0), ("\r", 60), ("\r\n", 60)] {
        let (draft, stored) = pasted_with(separator, filler);
        assert_eq!(
            draft,
            ["[Pasted text #1 +79 lines]"],
            "{separator:?} {filler}"
        );
        assert_eq!(stored, "<the lines joined by LF>", "{separator:?} {filler}");
    }
}

#[cfg(unix)]
fn screen_at_first_mark(s: &Session, step: usize) -> Vec<String> {
    let needle = format!("steps={step};");
    let at = s
        .raw
        .windows(needle.len())
        .position(|w| w == needle.as_bytes())
        .unwrap_or_else(|| panic!("no mark {needle}"));
    let mut p = vt100::Parser::new(s.rows, s.cols, 0);
    p.process(&s.raw[..at]);
    p.screen()
        .rows(0, s.cols)
        .map(|r| r.trim_end().to_string())
        .collect()
}

#[cfg(unix)]
#[test]
fn the_frame_marked_with_a_step_shows_what_the_step_streamed() {
    let mut s = start(FENCED_STREAM, 40, 12);
    for step in 1..=14 {
        s.advance(1, step);
        s.settle(Duration::from_millis(60));
    }
    let missing: Vec<String> = [
        (4, "lambda_marker"),
        (5, "return lambda"),
        (8, "rust_marker"),
        (10, "line 01"),
        (11, "line 03"),
        (12, "line 05"),
        (13, "line 07"),
        (14, "Done."),
    ]
    .into_iter()
    .filter_map(|(step, want)| {
        let shown = screen_at_first_mark(&s, step);
        (!shown.iter().any(|l| l.contains(want)))
            .then(|| format!("steps={step} without {want:?}\n{}", shown.join("\n")))
    })
    .collect();
    assert!(missing.is_empty(), "{}", missing.join("\n\n"));
}
