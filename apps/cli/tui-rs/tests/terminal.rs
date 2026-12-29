mod common;

use std::collections::HashMap;
use std::num::NonZeroUsize;
use std::path::Path;
use std::path::PathBuf;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyEventState;
use crossterm::event::KeyModifiers;
use crossterm::event::MouseButton;
use crossterm::event::MouseEvent;
use crossterm::event::MouseEventKind;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::terminal::EditOutcome;
use metacodes_tui::app::terminal::EditTarget;
use metacodes_tui::app::terminal::Selection;
use metacodes_tui::app::terminal::SelectionState;
use metacodes_tui::term::clipboard;
use metacodes_tui::term::clipboard::CopyNotice;
use metacodes_tui::term::clipboard::NATIVE_TIMEOUT;
use metacodes_tui::term::clipboard::Piped;
use metacodes_tui::term::clipboard::TmuxClipboard;
use metacodes_tui::term::env::KeyboardPolicy;
use metacodes_tui::term::env::Multiplexer;
use metacodes_tui::term::env::TerminalEnv;
use metacodes_tui::term::probe;

fn env_of(pairs: &[(&str, &str)]) -> TerminalEnv {
    let map: HashMap<String, String> = pairs
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
    let mut env = TerminalEnv::from_lookup(|name| map.get(name).cloned());
    env.windows = false;
    env
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ctrl(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

fn mouse(kind: MouseEventKind, column: u16, row: u16) -> Event {
    Event::Mouse(MouseEvent {
        kind,
        column,
        row,
        modifiers: KeyModifiers::NONE,
    })
}

#[test]
fn keyboard_policy_follows_the_terminal_and_the_multiplexer() {
    let p = |pairs: &[(&str, &str)]| env_of(pairs).keyboard_policy();
    assert_eq!(p(&[("TERM", "xterm-256color")]), KeyboardPolicy::Probe);
    assert_eq!(p(&[]), KeyboardPolicy::Disable);
    assert_eq!(p(&[("TERM", "dumb")]), KeyboardPolicy::Disable);
    assert_eq!(
        p(&[("TERM", "tmux-256color"), ("TMUX", "/tmp/x,1,0")]),
        KeyboardPolicy::Enable
    );
    assert_eq!(p(&[("TERM", "xterm-kitty")]), KeyboardPolicy::Enable);
    assert_eq!(
        p(&[("TERM", "xterm-kitty"), ("TERM_PROGRAM", "Apple_Terminal")]),
        KeyboardPolicy::Enable
    );
    assert_eq!(p(&[("TERM", "xterm-ghostty")]), KeyboardPolicy::Enable);
    for deny in ["Apple_Terminal", "vscode", "Hyper"] {
        assert_eq!(
            p(&[("TERM", "xterm-256color"), ("TERM_PROGRAM", deny)]),
            KeyboardPolicy::Disable,
            "{deny}"
        );
    }
    for known in ["iTerm.app", "WezTerm", "ghostty", "WarpTerminal"] {
        assert_eq!(
            p(&[("TERM", "xterm-256color"), ("TERM_PROGRAM", known)]),
            KeyboardPolicy::Enable,
            "{known}"
        );
    }
    assert_eq!(
        p(&[("TERM", "xterm-256color"), ("LC_TERMINAL", "iTerm2")]),
        KeyboardPolicy::Enable
    );
    assert_eq!(
        p(&[("TERM", "screen-256color"), ("TERM_PROGRAM", "iTerm.app")]),
        KeyboardPolicy::Disable
    );
    assert_eq!(
        p(&[("TERM", "xterm-256color"), ("ZELLIJ", "0")]),
        KeyboardPolicy::Disable
    );
    assert_eq!(
        p(&[("TERM", "xterm-kitty"), ("STY", "1.pts")]),
        KeyboardPolicy::Enable
    );
    assert_eq!(
        p(&[
            ("TERM", "xterm-kitty"),
            ("METACODES_NO_KEYBOARD_ENHANCEMENT", "")
        ]),
        KeyboardPolicy::Disable
    );
    let mut windows = env_of(&[("TERM", "xterm-kitty")]);
    windows.windows = true;
    assert_eq!(windows.keyboard_policy(), KeyboardPolicy::Disable);
}

#[test]
fn windows_terminal_is_taken_to_report_shift_enter() {
    let on_windows = |pairs: &[(&str, &str)]| {
        let mut env = env_of(pairs);
        env.windows = true;
        env
    };
    let terminal = [("WT_SESSION", "7f1e8a52-1b0c-4a55-9d0e-3f0c5a8d2b61")];
    assert!(on_windows(&terminal).shift_enter_newline(false));
    assert!(!env_of(&terminal).shift_enter_newline(false));
    assert!(!on_windows(&[]).shift_enter_newline(false));
    assert!(!on_windows(&[("WT_SESSION", "")]).shift_enter_newline(false));
    assert!(
        !on_windows(&[terminal[0], ("TERM_PROGRAM", "vscode")]).shift_enter_newline(false),
        "a VS Code terminal started from Windows Terminal inherits the variable"
    );
    for name in metacodes_tui::term::env::SSH_VARIABLES {
        assert!(
            !on_windows(&[terminal[0], (name, "10.0.0.2 50000 10.0.0.3 22")])
                .shift_enter_newline(false),
            "{name}"
        );
    }
}

#[test]
fn the_handed_newline_state_is_a_key_and_an_optional_reason() {
    use metacodes_tui::term::newline::Fallback;
    use metacodes_tui::term::newline::Newline;
    use metacodes_tui::term::newline::NewlineHint;
    use metacodes_tui::term::newline::Reason;
    assert_eq!(Newline::parse("shift-enter"), Some(Newline::ShiftEnter));
    assert_eq!(
        Newline::parse("ctrl-j"),
        Some(Newline::Fallback(Fallback::CtrlJ, None))
    );
    assert_eq!(
        Newline::parse("backslash"),
        Some(Newline::Fallback(Fallback::Backslash, None))
    );
    for (word, reason) in [
        ("setup-available", Reason::SetupAvailable),
        ("restart-terminal", Reason::RestartTerminal),
        ("vscode-remote", Reason::VscodeRemote),
        ("tmux", Reason::Tmux),
    ] {
        assert_eq!(
            Newline::parse(&format!("ctrl-j:{word}")),
            Some(Newline::Fallback(Fallback::CtrlJ, Some(reason)))
        );
        assert_eq!(
            Newline::parse(&format!("backslash:{word}")),
            Some(Newline::Fallback(Fallback::Backslash, Some(reason)))
        );
    }
    assert_eq!(
        Newline::parse("ctrl-j:a-reason-from-a-newer-launcher"),
        Some(Newline::Fallback(Fallback::CtrlJ, None))
    );
    assert_eq!(
        Newline::parse("shift-enter:tmux"),
        Some(Newline::ShiftEnter)
    );
    for unknown in ["", "enter", "Ctrl-J", "ctrl-j ", ":tmux"] {
        assert_eq!(Newline::parse(unknown), None, "{unknown:?}");
    }
    let unset = NewlineHint::default();
    assert_eq!(
        unset.current(),
        Newline::Fallback(Fallback::Backslash, None)
    );
    assert_eq!(unset.before_first_message(), None);
}

#[test]
fn inside_tmux_shift_enter_is_not_promised_as_a_newline() {
    let plain = env_of(&[("TERM", "xterm-kitty")]);
    assert!(plain.shift_enter_newline(true));
    assert!(!plain.shift_enter_newline(false));
    let tmux = env_of(&[("TERM", "tmux-256color"), ("TMUX", "/tmp/t,1,0")]);
    assert!(!tmux.shift_enter_newline(true));
}

#[test]
fn multiplexer_layers_are_told_apart() {
    let m = |pairs: &[(&str, &str)]| env_of(pairs).inner_multiplexer();
    assert_eq!(m(&[("TERM", "xterm")]), Multiplexer::None);
    assert_eq!(m(&[("TERM", "screen-256color")]), Multiplexer::GnuScreen);
    assert_eq!(
        m(&[("STY", "1.pts"), ("TERM", "xterm")]),
        Multiplexer::GnuScreen
    );
    assert_eq!(
        m(&[("TMUX", "x"), ("STY", "1"), ("TERM", "tmux-256color")]),
        Multiplexer::Tmux
    );
    assert_eq!(
        m(&[("ZELLIJ", "0"), ("TERM", "xterm")]),
        Multiplexer::Zellij
    );
    assert_eq!(m(&[("TERM", "tmux-256color")]), Multiplexer::RemoteTmux);
    assert_eq!(m(&[("TMUX", ""), ("TERM", "xterm")]), Multiplexer::None);
}

#[test]
fn mouse_selection_is_off_under_gnu_screen_and_the_env_switch() {
    assert!(env_of(&[("TERM", "xterm")]).mouse_allowed());
    assert!(!env_of(&[("TERM", "screen")]).mouse_allowed());
    assert!(!env_of(&[("TERM", "xterm"), ("STY", "1.pts")]).mouse_allowed());
    assert!(!env_of(&[("TERM", "xterm"), ("METACODES_NO_MOUSE", "")]).mouse_allowed());
}

#[test]
fn focus_is_asked_for_only_where_it_is_known_to_work() {
    for (pairs, expected) in [
        (
            vec![("TERM", "xterm-256color"), ("TERM_PROGRAM", "iTerm.app")],
            true,
        ),
        (
            vec![("TERM", "xterm-256color"), ("TERM_PROGRAM", "vscode")],
            true,
        ),
        (vec![("TERM", "xterm-kitty")], true),
        (
            vec![("TERM", "tmux-256color"), ("TMUX", "/tmp/s,1,0")],
            true,
        ),
        (
            vec![
                ("TERM", "tmux-256color"),
                ("TMUX", "/tmp/s,1,0"),
                ("TERM_PROGRAM", "Apple_Terminal"),
            ],
            true,
        ),
        (vec![("TERM", "xterm-256color")], false),
        (
            vec![
                ("TERM", "xterm-256color"),
                ("TERM_PROGRAM", "Apple_Terminal"),
            ],
            false,
        ),
        (vec![("TERM", "screen"), ("STY", "1.pts")], false),
        (
            vec![
                ("TERM", "xterm-256color"),
                ("STY", "1.pts"),
                ("TERM_PROGRAM", "iTerm.app"),
            ],
            false,
        ),
        (vec![("TERM", "tmux-256color")], false),
    ] {
        assert_eq!(env_of(&pairs).reports_focus(), expected, "{pairs:?}");
    }
    let mut windows = env_of(&[("TERM_PROGRAM", "vscode")]);
    windows.windows = true;
    assert!(!windows.reports_focus());
}

#[test]
fn the_mouse_is_reported_on_windows_too_unless_the_env_switch_is_set() {
    let windows = |pairs: &[(&str, &str)]| {
        let mut env = env_of(pairs);
        env.windows = true;
        env
    };
    assert!(windows(&[]).mouse_allowed());
    assert!(windows(&[("TERM", "xterm-256color")]).mouse_allowed());
    assert!(windows(&[("WT_SESSION", "1")]).mouse_allowed());
    assert!(!windows(&[("METACODES_NO_MOUSE", "")]).mouse_allowed());
    assert!(!windows(&[("METACODES_NO_MOUSE", "0")]).mouse_allowed());
    assert!(!windows(&[("TERM", "screen")]).mouse_allowed());
}

#[test]
fn ssh_sessions_name_the_host_in_file_links_and_skip_the_native_clipboard() {
    for var in ["SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"] {
        let env = env_of(&[(var, "1")]);
        assert!(env.ssh, "{var}");
        assert!(!env.copies_natively());
        assert!(env.link_host().is_some_and(|h| !h.is_empty()));
    }
    let local = env_of(&[("SSH_TTY", "")]);
    assert!(!local.ssh);
    assert_eq!(local.link_host(), None);
    assert_eq!(
        local.copies_natively(),
        cfg!(target_os = "macos") || cfg!(windows)
    );
    assert_eq!(
        metacodes_tui::text::markdown::file_url_on(Some("box"), "/srv/a b.rs").as_deref(),
        Some("file://box/srv/a%20b.rs")
    );
    assert_eq!(
        metacodes_tui::text::markdown::file_url_on(None, "/srv/a.rs").as_deref(),
        Some("file:///srv/a.rs")
    );
}

#[test]
fn probe_asks_everything_in_one_write_and_only_what_it_needs() {
    let both = probe::Ask {
        background: true,
        kitty: true,
    };
    assert_eq!(both.query().as_deref(), Some("\x1b]11;?\x07\x1b[?u\x1b[c"));
    let kitty = probe::Ask {
        background: false,
        kitty: true,
    };
    assert_eq!(kitty.query().as_deref(), Some("\x1b[?u\x1b[c"));
    assert_eq!(probe::Ask::default().query(), None);
}

#[test]
fn probe_answers_are_taken_out_and_typed_keys_kept() {
    let a = probe::scan(b"h\x1b]11;rgb:ffff/ffff/ffff\x07i\x1b[?5u\x1b[?62;22c!");
    assert_eq!(a.background, Some((255, 255, 255)));
    assert_eq!(a.kitty_flags, Some(5));
    assert!(a.done);
    assert_eq!(a.typed, b"hi!");
    let xtversion = probe::scan(b"a\x1bP>|kitty(0.51.1)\x1b\\b\x1bPq");
    assert_eq!(xtversion.typed, b"ab\x1bPq");
    let half = probe::scan(b"x\x1b]11;rgb:00");
    assert!(!half.done);
    assert_eq!(half.typed, b"x");
    let arrow = probe::scan(b"\x1b[A\x1b[?1u");
    assert_eq!(arrow.typed, b"\x1b[A");
    assert_eq!(arrow.kitty_flags, Some(1));
}

#[test]
fn startup_typing_becomes_text_and_the_settle_wait_follows_the_round_trip() {
    assert_eq!(probe::startup_text(b"ab\rcd\x7fe\x1b[A\tz"), "ab\nce\tz");
    assert_eq!(probe::startup_text("中文\r\n".as_bytes()), "中文\n");
    assert_eq!(probe::startup_text(b"first\x1b\rsecond"), "first\nsecond");
    assert_eq!(probe::startup_text(b"first\x1b\r\nsecond"), "first\nsecond");
    assert_eq!(probe::startup_text(b"first\x1b\nsecond"), "first\nsecond");
    assert_eq!(
        probe::startup_text(b"hello \x1b[31\nworld"),
        "hello [31\nworld"
    );
    assert_eq!(
        probe::startup_text("hi \x1b[31中文\n后面".as_bytes()),
        "hi [31中文\n后面"
    );
    assert_eq!(probe::startup_text(b"up\x1bOAok"), "upok");
    assert_eq!(probe::startup_text(b"end \x1bO"), "end O");
    assert_eq!(probe::settle_for(None), Duration::from_millis(50));
    assert_eq!(
        probe::settle_for(Some(Duration::from_millis(10))),
        Duration::from_millis(50)
    );
    assert_eq!(
        probe::settle_for(Some(Duration::from_millis(80))),
        Duration::from_millis(160)
    );
    assert_eq!(
        probe::settle_for(Some(Duration::from_secs(2))),
        Duration::from_millis(500)
    );
}

#[cfg(unix)]
fn exit_status_programs() -> (PathBuf, PathBuf) {
    ("/usr/bin/true".into(), "/usr/bin/false".into())
}

#[cfg(windows)]
fn exit_status_programs() -> (PathBuf, PathBuf) {
    let system =
        PathBuf::from(std::env::var_os("SystemRoot").expect("SystemRoot")).join("System32");
    (system.join("whoami.exe"), system.join("findstr.exe"))
}

#[test]
fn copy_sends_osc52_and_the_notice_says_where_it_went() {
    assert_eq!(clipboard::base64(b""), "");
    assert_eq!(clipboard::base64(b"f"), "Zg==");
    assert_eq!(clipboard::base64(b"fo"), "Zm8=");
    assert_eq!(clipboard::base64(b"foo"), "Zm9v");
    assert_eq!(clipboard::base64("中".as_bytes()), "5Lit");
    assert_eq!(clipboard::osc52("hi"), "\x1b]52;c;aGk=\x07");
    assert_eq!(clipboard::tmux_clipboard("on\n"), TmuxClipboard::PassesOn);
    assert_eq!(
        clipboard::tmux_clipboard("external\n"),
        TmuxClipboard::Drops
    );
    assert_eq!(clipboard::tmux_clipboard("off"), TmuxClipboard::Drops);
    assert_eq!(clipboard::tmux_clipboard(""), TmuxClipboard::Unknown);
    assert_eq!(
        clipboard::tmux_clipboard("invalid option: set-clipboard"),
        TmuxClipboard::Unknown
    );
    let two = NonZeroUsize::new(2).unwrap();
    assert_eq!(
        clipboard::notice_for(Piped::Copied, TmuxClipboard::Drops, two),
        CopyNotice::SystemClipboard { chars: two }
    );
    assert_eq!(
        clipboard::notice_for(Piped::Failed, TmuxClipboard::Unknown, two),
        CopyNotice::TerminalClipboard { chars: two }
    );
    assert_eq!(
        clipboard::notice_for(Piped::Failed, TmuxClipboard::Drops, two),
        CopyNotice::TmuxDropped
    );
    let chars = NonZeroUsize::new(2_207).unwrap();
    assert_eq!(
        CopyNotice::SystemClipboard { chars }.text(),
        "✓ Copied 2,207 chars"
    );
    assert_eq!(
        CopyNotice::TerminalClipboard { chars }.text(),
        "✓ Sent 2,207 chars to the terminal's clipboard"
    );
    assert_eq!(
        CopyNotice::TmuxDropped.text(),
        "! tmux did not pass it on: set-clipboard on"
    );
    let (succeeds, fails) = exit_status_programs();
    assert_eq!(
        clipboard::pipe_to(&succeeds, "x", NATIVE_TIMEOUT),
        Piped::Copied
    );
    assert_eq!(
        clipboard::pipe_to(&fails, "x", NATIVE_TIMEOUT),
        Piped::Failed
    );
    assert_eq!(
        clipboard::pipe_to(Path::new("/no/such/pbcopy"), "x", NATIVE_TIMEOUT),
        Piped::Failed
    );
    let mut out = Vec::new();
    let notice = clipboard::copy("hi", &env_of(&[("SSH_TTY", "/dev/x")]), &mut out);
    assert_eq!(out, b"\x1b]52;c;aGk=\x07");
    assert_eq!(notice, Some(CopyNotice::TerminalClipboard { chars: two }));
    let mut out = Vec::new();
    let notice = clipboard::copy("中文", &env_of(&[("SSH_TTY", "/dev/x")]), &mut out);
    assert_eq!(out, clipboard::osc52("中文").as_bytes());
    assert_eq!(notice, Some(CopyNotice::TerminalClipboard { chars: two }));
    let mut out = Vec::new();
    let notice = clipboard::copy("", &env_of(&[("SSH_TTY", "/dev/x")]), &mut out);
    assert_eq!(out, b"\x1b]52;c;\x07");
    assert_eq!(notice, None);
}

#[test]
fn a_native_copy_that_succeeds_sends_no_osc52_and_a_failed_one_falls_back_to_it() {
    let two = NonZeroUsize::new(2).unwrap();
    let mut asked = None;
    let mut out = Vec::new();
    let notice = clipboard::copy_with(
        "hi",
        Some(|text: &str| {
            asked = Some(text.to_string());
            Piped::Copied
        }),
        TmuxClipboard::Drops,
        &mut out,
    );
    assert_eq!(asked.as_deref(), Some("hi"));
    assert_eq!(String::from_utf8_lossy(&out), "");
    assert_eq!(notice, Some(CopyNotice::SystemClipboard { chars: two }));
    assert_eq!(notice.unwrap().text(), "✓ Copied 2 chars");

    let mut out = Vec::new();
    let notice = clipboard::copy_with(
        "hi",
        Some(|_: &str| Piped::Failed),
        TmuxClipboard::Unknown,
        &mut out,
    );
    assert_eq!(out, b"\x1b]52;c;aGk=\x07");
    assert_eq!(notice, Some(CopyNotice::TerminalClipboard { chars: two }));

    let mut out = Vec::new();
    let notice = clipboard::copy_with(
        "hi",
        Some(|_: &str| Piped::Failed),
        TmuxClipboard::Drops,
        &mut out,
    );
    assert_eq!(out, b"\x1b]52;c;aGk=\x07");
    assert_eq!(notice, Some(CopyNotice::TmuxDropped));

    let mut out = Vec::new();
    let notice = clipboard::copy_with(
        "hi",
        None::<fn(&str) -> Piped>,
        TmuxClipboard::Unknown,
        &mut out,
    );
    assert_eq!(out, b"\x1b]52;c;aGk=\x07");
    assert_eq!(notice, Some(CopyNotice::TerminalClipboard { chars: two }));

    let mut out = Vec::new();
    let notice = clipboard::copy_with(
        "hi",
        Some(|_: &str| Piped::TimedOut),
        TmuxClipboard::Unknown,
        &mut out,
    );
    assert_eq!(out, b"\x1b]52;c;aGk=\x07");
    assert_eq!(notice, Some(CopyNotice::TimedOut { chars: two }));

    let mut out = Vec::new();
    let notice = clipboard::copy_with(
        "hi",
        Some(|_: &str| Piped::TimedOut),
        TmuxClipboard::Drops,
        &mut out,
    );
    assert_eq!(out, b"\x1b]52;c;aGk=\x07");
    assert_eq!(notice, Some(CopyNotice::TmuxDropped));
}

#[test]
fn a_timed_out_copy_warns_and_says_where_the_text_went() {
    let chars = NonZeroUsize::new(2_207).unwrap();
    let notice = CopyNotice::TimedOut { chars };
    assert!(notice.warns());
    assert_eq!(
        notice.forms(),
        vec![
            "! The system clipboard timed out; sent 2,207 chars to the terminal's clipboard",
            "! Copy timed out; sent 2,207 chars",
            "! Copy timed out",
        ]
    );
    assert!(!CopyNotice::SystemClipboard { chars }.warns());
    assert!(!CopyNotice::TerminalClipboard { chars }.warns());
}

#[test]
fn the_copy_notice_counts_characters_with_thousands_separators() {
    let count = |n: usize| clipboard::char_count(NonZeroUsize::new(n).unwrap());
    assert_eq!(count(1), "1 char");
    assert_eq!(count(2), "2 chars");
    assert_eq!(count(999), "999 chars");
    assert_eq!(count(1_000), "1,000 chars");
    assert_eq!(count(2_207), "2,207 chars");
    assert_eq!(count(999_999), "999,999 chars");
    assert_eq!(count(1_234_567), "1,234,567 chars");
    let mut out = Vec::new();
    let notice = clipboard::copy("中文字符", &env_of(&[("SSH_TTY", "/dev/x")]), &mut out);
    assert_eq!(
        notice.unwrap().text(),
        "✓ Sent 4 chars to the terminal's clipboard"
    );
    let mut out = Vec::new();
    let notice = clipboard::copy("x", &env_of(&[("SSH_TTY", "/dev/x")]), &mut out);
    assert_eq!(
        notice.unwrap().text(),
        "✓ Sent 1 char to the terminal's clipboard"
    );
}

#[test]
fn selection_reads_the_drawn_cells_across_rows_and_wide_characters() {
    use ratatui::buffer::Buffer;
    use ratatui::layout::Rect;
    let mut buf = Buffer::empty(Rect::new(0, 0, 12, 3));
    buf.set_string(0, 0, "hello world", ratatui::style::Style::default());
    buf.set_string(0, 1, "中文 text", ratatui::style::Style::default());
    buf.set_string(0, 2, "last", ratatui::style::Style::default());
    let sel = Selection {
        anchor: (6, 0),
        focus: (5, 1),
    };
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &sel, &[]),
        "world\n中文 t"
    );
    let back = Selection {
        anchor: (3, 2),
        focus: (0, 1),
    };
    assert_eq!(back.ordered(), ((0, 1), (3, 2)));
    assert!(back.contains(11, 1) && back.contains(0, 2) && !back.contains(4, 2));
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &back, &[]),
        "中文 text\nlast"
    );
}

fn drawn(d: &Driver) -> ratatui::buffer::Buffer {
    use ratatui::{Terminal, backend::TestBackend};
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| metacodes_tui::view::render(&d.state, f))
        .unwrap();
    term.backend().buffer().clone()
}

fn find_cell(buf: &ratatui::buffer::Buffer, word: &str) -> (u16, u16) {
    let area = buf.area;
    for y in area.top()..area.bottom() {
        let row: String = (0..area.width).map(|x| buf[(x, y)].symbol()).collect();
        if let Some(at) = row.find(word) {
            return (row[..at].chars().count() as u16, y);
        }
    }
    panic!("{word} not drawn")
}

#[test]
fn a_selection_over_a_soft_wrap_copies_the_line_without_the_break() {
    let text = "alpha beta gamma delta epsilon zeta eta theta";
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("await-input\nassistant {text}\nend\n"),
        22,
        24,
        dir.path(),
    );
    d.event(Event::Paste("go".into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    d.advance(4);
    let buf = drawn(&d);
    let joints = metacodes_tui::view::soft_wraps(&d.state);
    let start = find_cell(&buf, "alpha");
    let end = find_cell(&buf, "theta");
    assert!(
        end.1 >= start.1 + 2,
        "wrapped over three rows: {:?}",
        d.rows()
    );
    let sel = Selection {
        anchor: start,
        focus: (end.0 + 4, end.1),
    };
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &sel, &joints),
        text
    );
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &sel, &[])
            .matches('\n')
            .count(),
        (end.1 - start.1) as usize,
        "without the joints every row break is a newline"
    );
}

fn assert_box_right_after_transcript(d: &Driver) {
    let areas = metacodes_tui::view::layout(&d.state);
    let content = d.state.transcript.content_rows(d.state.width) as u16;
    assert_eq!(areas.transcript.y, 0);
    assert_eq!(areas.transcript.height, content, "{:#?}", d.screen_rows());
    assert_eq!(areas.activity.y, areas.transcript.bottom());
    assert_eq!(areas.notice.y, areas.activity.bottom());
    assert_eq!(areas.notice.height, 1);
    assert_eq!(areas.top_rule.y, areas.notice.bottom());
    assert_eq!(areas.input.y, areas.top_rule.bottom());
    assert_eq!(areas.bottom_rule.y, areas.input.bottom());
    assert_eq!(areas.menu.y, areas.bottom_rule.bottom());
    assert_eq!(areas.status.y, areas.menu.bottom());
    assert!(areas.status.bottom() < d.state.height);
    let rows = d.screen_rows();
    assert!(
        rows[areas.top_rule.y as usize].starts_with("──"),
        "{rows:#?}"
    );
    assert!(rows[areas.input.y as usize].starts_with('❯'), "{rows:#?}");
    assert!(
        rows[areas.status.bottom() as usize..]
            .iter()
            .all(|r| r.is_empty()),
        "{rows:#?}"
    );
}

fn assert_box_at_bottom(d: &Driver) {
    let areas = metacodes_tui::view::layout(&d.state);
    assert_eq!(areas.transcript.y, 0);
    assert_eq!(areas.activity.y, areas.transcript.bottom());
    assert_eq!(areas.top_rule.y, areas.notice.bottom());
    assert_eq!(areas.status.y, areas.menu.bottom());
    assert_eq!(areas.status.bottom(), d.state.height);
    let content = d.state.transcript.content_rows(d.state.width) as u16;
    assert!(content > areas.transcript.height);
}

#[test]
fn a_tab_in_the_draft_draws_four_columns_and_a_selection_over_it_copies_the_tab() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("await-input\nassistant hi there\nend\n", 80, 24, dir.path());
    d.event(Event::Paste("col1\tcol2 end".into()));
    let buf = drawn(&d);
    let areas = metacodes_tui::view::layout(&d.state);
    let joints = metacodes_tui::view::soft_wraps(&d.state);
    let start = find_cell(&buf, "col1");
    let end = find_cell(&buf, "end");
    assert_eq!(start, (areas.input.x, areas.input.y));
    assert_eq!(find_cell(&buf, "col2"), (start.0 + 8, start.1));
    assert!(joints.contains(&metacodes_tui::app::terminal::Joint::Tab {
        row: start.1,
        col: start.0 + 4,
        width: 4,
    }));
    let whole = Selection {
        anchor: start,
        focus: (end.0 + 2, end.1),
    };
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &whole, &joints),
        "col1\tcol2 end"
    );
    let from_inside = Selection {
        anchor: (start.0 + 6, start.1),
        focus: (start.0 + 11, start.1),
    };
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &from_inside, &joints),
        "\tcol2"
    );
    let before = Selection {
        anchor: start,
        focus: (start.0 + 3, start.1),
    };
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &before, &joints),
        "col1"
    );
}

#[test]
fn a_short_transcript_puts_the_input_right_after_it() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("await-input\nassistant hi there\nend\n", 80, 24, dir.path());
    assert_box_right_after_transcript(&d);
    let banner_rows = metacodes_tui::view::layout(&d.state).transcript.height;
    d.event(Event::Paste("go".into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    d.advance(4);
    assert_box_right_after_transcript(&d);
    assert!(metacodes_tui::view::layout(&d.state).transcript.height > banner_rows);
    assert!(d.rows().iter().any(|r| r.contains("hi there")));
}

#[test]
fn a_full_transcript_keeps_the_box_pinned_to_the_bottom() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(&common::stream_script(80), 80, 24, dir.path());
    d.advance(200);
    assert_box_at_bottom(&d);
    let areas = metacodes_tui::view::layout(&d.state);
    let below = d.state.height - areas.top_rule.y;
    assert_eq!(
        areas.transcript.height + areas.activity.height + areas.notice.height + below,
        d.state.height
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::PageUp,
        KeyModifiers::NONE,
    )));
    assert!(!d.state.transcript.is_following());
    assert_box_at_bottom(&d);
}

#[test]
fn a_resize_from_short_to_full_and_back_moves_the_box() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(&common::stream_script(6), 80, 24, dir.path());
    d.advance(20);
    assert_box_right_after_transcript(&d);
    let short = d.rows();
    d.event(Event::Resize(80, 10));
    assert_box_at_bottom(&d);
    assert!(
        d.rows()[..metacodes_tui::view::layout(&d.state).transcript.height as usize]
            .iter()
            .any(|r| r.contains("L006"))
    );
    d.event(Event::Resize(30, 24));
    assert_box_at_bottom(&d);
    d.event(Event::Resize(80, 24));
    assert_box_right_after_transcript(&d);
    assert_eq!(d.rows(), short);
}

#[test]
fn selection_and_soft_wrap_joints_follow_the_moved_box() {
    let text = "alpha beta gamma delta epsilon zeta eta theta";
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("await-input\nassistant {text}\nend\n"),
        22,
        24,
        dir.path(),
    );
    d.event(Event::Paste("go".into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    d.advance(4);
    d.event(Event::Paste("draft".into()));
    assert_box_right_after_transcript(&d);
    let areas = metacodes_tui::view::layout(&d.state);
    let joints = metacodes_tui::view::soft_wraps(&d.state);
    assert!(!joints.is_empty());
    assert!(
        joints
            .iter()
            .all(|j| j.row() > areas.transcript.y && j.row() < areas.transcript.bottom())
    );
    let buf = drawn(&d);
    let start = find_cell(&buf, "alpha");
    let end = find_cell(&buf, "theta");
    let sel = Selection {
        anchor: start,
        focus: (end.0 + 4, end.1),
    };
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &sel, &joints),
        text
    );
    let draft = Selection {
        anchor: (areas.input.x, areas.input.y),
        focus: (areas.input.x + 4, areas.input.y),
    };
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &draft, &joints),
        "draft"
    );
}

#[cfg(unix)]
#[test]
fn ctrl_z_suspends_in_both_phases() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("await-input\nassistant hi\nend\n", 80, 24, dir.path());
    d.event(ctrl('z'));
    assert_eq!(d.terminal, vec![Effect::Suspend]);
    d.event(Event::Paste("go".into()));
    d.event(key(KeyCode::Enter));
    assert!(d.state.is_generating());
    d.event(ctrl('z'));
    assert_eq!(d.terminal, vec![Effect::Suspend, Effect::Suspend]);
}

#[test]
fn ctrl_g_hands_the_draft_to_the_editor_and_takes_the_text_back() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("await-input\nassistant hi\nend\n", 80, 24, dir.path());
    d.event(Event::Paste("draft".into()));
    d.event(ctrl('g'));
    assert_eq!(
        d.terminal,
        vec![Effect::ExternalEdit {
            target: EditTarget::Draft,
            text: "draft".into()
        }]
    );
    d.event(Event::Edited {
        target: EditTarget::Draft,
        outcome: EditOutcome::Text("line one\nline two".into()),
    });
    assert_eq!(d.state.composer.text(), "line one\nline two");
    d.event(Event::Edited {
        target: EditTarget::Draft,
        outcome: EditOutcome::NoEditor,
    });
    assert_eq!(d.state.composer.text(), "line one\nline two");
    d.event(key(KeyCode::Enter));
    assert!(d.state.is_generating());
    d.terminal.clear();
    d.event(ctrl('g'));
    assert!(
        d.terminal.is_empty(),
        "Ctrl+G does nothing while generating"
    );
}

const PREVIEW: &str = r#"ask [{"question":"Pick a layout","header":"Layout","multi":false,"options":[{"label":"Grid","description":"","preview":"a\nb"},{"label":"List","description":"","preview":""}]}]"#;

#[test]
fn ctrl_g_in_a_note_edits_it_in_the_editor_and_keeps_the_first_line() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(&format!("user q\n{PREVIEW}\nend\n"), 80, 24, dir.path());
    d.advance(2);
    d.event(ctrl('g'));
    assert!(
        d.terminal.is_empty(),
        "outside a note Ctrl+G is not the editor"
    );
    d.event(key(KeyCode::Char('n')));
    d.event(key(KeyCode::Char('x')));
    d.event(ctrl('g'));
    assert_eq!(
        d.terminal,
        vec![Effect::ExternalEdit {
            target: EditTarget::Note,
            text: "x".into()
        }]
    );
    d.event(Event::Edited {
        target: EditTarget::Note,
        outcome: EditOutcome::Text("roomy grid\nignored".into()),
    });
    let lines: Vec<String> = metacodes_tui::view::dialog::lines(&d.state, 80)
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect();
    assert!(lines.iter().any(|l| l.contains("roomy grid")), "{lines:#?}");
    assert!(!lines.iter().any(|l| l.contains("ignored")));
}

#[test]
fn memory_edit_reports_what_the_editor_did() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("await-input\nend\n", 80, 24, dir.path());
    let path = dir.path().join("CLAUDE.md");
    d.event(Event::Edited {
        target: EditTarget::Memory(path.clone()),
        outcome: EditOutcome::Status(0),
    });
    d.event(Event::Edited {
        target: EditTarget::Memory(path.clone()),
        outcome: EditOutcome::Status(3),
    });
    let text: String = d
        .state
        .transcript
        .cells()
        .iter()
        .map(|c| format!("{}\n", c.text))
        .collect();
    assert!(
        text.contains(&format!(
            "edited {} (restart or /clear to reload into context)",
            path.display()
        )),
        "{text}"
    );
    assert!(
        text.contains(&format!(
            "editor exited non-zero (rc=3); file is at:\n  {}",
            path.display()
        )),
        "{text}"
    );
}

#[test]
fn mouse_events_do_nothing_unless_the_mouse_is_on() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(&common::stream_script(80), 80, 24, dir.path());
    d.advance(200);
    d.event(mouse(MouseEventKind::ScrollUp, 5, 5));
    assert!(d.state.transcript.is_following());
    d.event(mouse(MouseEventKind::Down(MouseButton::Left), 1, 1));
    assert!(d.state.selection.is_none());
    assert!(d.terminal.is_empty());
}

#[test]
fn wheel_scrolls_one_line_per_notch_and_a_drag_copies_on_release() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("{}end\n", common::stream_script(80)),
        80,
        24,
        dir.path(),
    );
    d.state.mouse = true;
    d.advance(200);
    let body = metacodes_tui::view::layout(&d.state).transcript.height as usize;
    let before = d.rows();
    d.event(mouse(MouseEventKind::ScrollUp, 5, 5));
    assert!(!d.state.transcript.is_following());
    let after = d.rows();
    assert_eq!(
        after[1..body],
        before[..body - 1],
        "one notch moves the text down exactly one row"
    );
    assert_ne!(after[0], before[0]);
    d.event(mouse(MouseEventKind::ScrollUp, 5, 5));
    let twice = d.rows();
    assert_eq!(twice[2..body], before[..body - 2]);
    d.event(mouse(MouseEventKind::ScrollDown, 5, 5));
    assert_eq!(d.rows()[..body], after[..body]);
    d.event(mouse(MouseEventKind::ScrollDown, 5, 5));
    assert!(d.state.transcript.is_following());
    d.event(mouse(MouseEventKind::Down(MouseButton::Left), 2, 1));
    d.event(mouse(MouseEventKind::Drag(MouseButton::Left), 9, 2));
    assert_eq!(
        d.state.selection,
        Some(SelectionState::Dragging(Selection {
            anchor: (2, 1),
            focus: (9, 2)
        }))
    );
    d.event(mouse(MouseEventKind::Up(MouseButton::Left), 10, 2));
    let expected = Selection {
        anchor: (2, 1),
        focus: (10, 2),
    };
    assert_eq!(d.terminal, vec![Effect::CopySelection(expected)]);
    assert_eq!(d.state.selection, Some(SelectionState::Kept(expected)));
    d.event(mouse(MouseEventKind::Down(MouseButton::Left), 4, 4));
    d.event(mouse(MouseEventKind::Up(MouseButton::Left), 4, 4));
    assert!(d.state.selection.is_none());
    assert_eq!(d.terminal.len(), 1, "a click without a drag copies nothing");
    d.event(Event::Copied(Some(CopyNotice::SystemClipboard {
        chars: NonZeroUsize::new(2_207).unwrap(),
    })));
    assert_eq!(d.notice().as_deref(), Some("✓ Copied 2,207 chars"));
    d.event(key(KeyCode::Char('a')));
    assert_eq!(d.state.above_box_notice(), None);
}

#[test]
fn a_right_click_asks_for_the_clipboard_and_the_text_lands_as_one_paste() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(&common::stream_script(3), 80, 24, dir.path());
    d.state.mouse = true;
    d.event(mouse(MouseEventKind::Down(MouseButton::Right), 5, 5));
    assert!(
        d.terminal.is_empty(),
        "off where the terminal pastes itself"
    );
    d.state.right_click_pastes = true;
    d.event(mouse(MouseEventKind::Down(MouseButton::Right), 5, 5));
    d.event(mouse(MouseEventKind::Up(MouseButton::Right), 5, 5));
    assert_eq!(d.terminal, vec![Effect::PasteClipboard]);
    d.event(mouse(MouseEventKind::Down(MouseButton::Left), 2, 1));
    d.event(mouse(MouseEventKind::Down(MouseButton::Right), 5, 5));
    assert_eq!(d.terminal.len(), 1, "a drag in progress is not pasted into");
    d.event(mouse(MouseEventKind::Up(MouseButton::Left), 2, 1));
    let cells = d.state.transcript.cells().len();
    d.event(Event::Paste("first line\r\nsecond line\r\n".into()));
    assert_eq!(d.state.composer.text(), "first line\nsecond line\n");
    assert_eq!(
        d.state.transcript.cells().len(),
        cells,
        "the pasted newlines submit nothing"
    );
    d.state.mouse = false;
    d.event(mouse(MouseEventKind::Down(MouseButton::Right), 5, 5));
    assert_eq!(d.terminal.len(), 1);
}

#[test]
fn only_a_local_windows_console_pastes_on_a_right_click() {
    let mut local = env_of(&[]);
    local.windows = true;
    assert!(local.pastes_natively());
    let mut remote = env_of(&[("SSH_CONNECTION", "1")]);
    remote.windows = true;
    assert!(!remote.pastes_natively());
    assert!(!env_of(&[("TERM", "xterm")]).pastes_natively());
}

#[test]
fn an_empty_visual_falls_back_to_editor() {
    use metacodes_tui::app::terminal::editor_from;
    let s = |v: &str| Some(v.to_string());
    assert_eq!(editor_from(s("code -w"), s("vi")), s("code -w"));
    assert_eq!(editor_from(s(""), s("vi")), s("vi"));
    assert_eq!(editor_from(None, s("vi")), s("vi"));
    assert_eq!(editor_from(s(""), s("")), None);
    assert_eq!(editor_from(None, None), None);
}

#[test]
fn a_sign_in_address_wider_than_the_screen_is_shown_whole_and_copies_as_one_line() {
    use metacodes_tui::kernel::Slot;
    let url = format!(
        "https://sign-in.example/oauth/authorize?response_type=code&client_id=metacodes&state={}",
        "s".repeat(90)
    );
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 60, 30, dir.path());
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.event(Event::Paste("/login metask".into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    d.kernel.json.insert(
        Slot::LoginPoll,
        Ok(serde_json::json!({
            "state": "running",
            "transcript": format!("Open this URL to authenticate:\n{url}\n"),
            "accepts_pasted_address": true,
        })
        .to_string()),
    );
    d.event(Event::Tick);
    let buf = drawn(&d);
    let start = find_cell(&buf, "https://sign-in");
    assert_eq!(start.0, 0);
    let pieces = url.len().div_ceil(60);
    let shown: String = (0..pieces as u16)
        .map(|r| {
            (0..60)
                .map(|x| {
                    metacodes_tui::term::backend::visible_symbol(buf[(x, start.1 + r)].symbol())
                })
                .collect::<String>()
                .trim_end()
                .to_string()
        })
        .collect();
    assert_eq!(shown, url, "the whole address is on screen");
    let joints = metacodes_tui::view::soft_wraps(&d.state);
    let sel = Selection {
        anchor: start,
        focus: (((url.len() - 1) % 60) as u16, start.1 + pieces as u16 - 1),
    };
    assert_eq!(
        metacodes_tui::app::terminal::selected_text(&buf, &sel, &joints),
        url
    );
}

#[test]
fn a_resize_takes_the_window_size_not_the_size_the_event_reports() {
    use crossterm::event::Event as Ce;
    use metacodes_tui::app::run::translate;
    let window = translate(Ce::Resize(121, 9001), false, || Ok((120, 30)));
    assert!(matches!(window, Some(Event::Resize(120, 30))), "{window:?}");
    let unknown = translate(Ce::Resize(81, 25), false, || {
        Err(std::io::Error::other("no console"))
    });
    assert!(
        matches!(unknown, Some(Event::Resize(81, 25))),
        "{unknown:?}"
    );
    let empty = translate(Ce::Resize(81, 25), false, || Ok((0, 0)));
    assert!(matches!(empty, Some(Event::Resize(81, 25))), "{empty:?}");
}

fn assert_copy_notice_keeps_layout_invariant(d: &mut Driver, label: &str) {
    assert_eq!(d.state.above_box_notice(), None, "{label}");
    let before_areas = metacodes_tui::view::layout(&d.state);
    let before_rows = d.screen_rows();
    let transcript_end = before_areas.transcript.bottom() as usize;

    d.event(Event::Copied(Some(CopyNotice::SystemClipboard {
        chars: NonZeroUsize::new(42).unwrap(),
    })));
    assert_eq!(d.notice().as_deref(), Some("✓ Copied 42 chars"), "{label}");
    let copied_areas = metacodes_tui::view::layout(&d.state);
    let copied_rows = d.screen_rows();
    assert_eq!(
        copied_areas.transcript, before_areas.transcript,
        "{label}: transcript rect shifted on copy"
    );
    assert_eq!(
        copied_areas.notice, before_areas.notice,
        "{label}: notice rect shifted on copy"
    );
    assert_eq!(
        copied_areas.top_rule, before_areas.top_rule,
        "{label}: top_rule shifted on copy"
    );
    assert_eq!(
        copied_areas.input, before_areas.input,
        "{label}: input rect shifted on copy"
    );
    assert_eq!(
        copied_rows[..transcript_end],
        before_rows[..transcript_end],
        "{label}: visible transcript rows shifted on copy"
    );
    if before_areas.notice.height > 0 {
        assert!(
            copied_rows[before_areas.notice.y as usize].contains("Copied 42 chars"),
            "{label}: {:?}",
            copied_rows[before_areas.notice.y as usize]
        );
    }

    d.event(key(KeyCode::Char('a')));
    assert_eq!(d.state.above_box_notice(), None, "{label}");
    let after_areas = metacodes_tui::view::layout(&d.state);
    let after_rows = d.screen_rows();
    assert_eq!(
        after_areas.transcript, before_areas.transcript,
        "{label}: transcript rect shifted on dismiss"
    );
    assert_eq!(
        after_areas.notice, before_areas.notice,
        "{label}: notice rect shifted on dismiss"
    );
    assert_eq!(
        after_areas.top_rule, before_areas.top_rule,
        "{label}: top_rule shifted on dismiss"
    );
    assert_eq!(
        after_areas.input, before_areas.input,
        "{label}: input rect shifted on dismiss"
    );
    assert_eq!(
        after_rows[..transcript_end],
        before_rows[..transcript_end],
        "{label}: visible transcript rows shifted on dismiss"
    );
}

#[test]
fn copy_notice_never_shifts_transcript_or_box_rows() {
    let dir = tempfile::tempdir().unwrap();

    let mut full_follow = Driver::new(
        &format!("{}end\n", common::stream_script(80)),
        80,
        24,
        dir.path(),
    );
    full_follow.advance(200);
    assert!(full_follow.state.transcript.is_following());
    assert_box_at_bottom(&full_follow);
    assert_copy_notice_keeps_layout_invariant(&mut full_follow, "full bottom-following");

    let mut full_scrolled = Driver::new(
        &format!("{}end\n", common::stream_script(80)),
        80,
        24,
        dir.path(),
    );
    full_scrolled.state.mouse = true;
    full_scrolled.advance(200);
    full_scrolled.event(mouse(MouseEventKind::ScrollUp, 5, 5));
    full_scrolled.event(mouse(MouseEventKind::ScrollUp, 5, 5));
    assert!(!full_scrolled.state.transcript.is_following());
    assert_box_at_bottom(&full_scrolled);
    assert_copy_notice_keeps_layout_invariant(&mut full_scrolled, "full scrolled-up");

    let mut short = Driver::new("await-input\nassistant hi there\nend\n", 80, 24, dir.path());
    short.event(Event::Paste("go".into()));
    short.event(key(KeyCode::Enter));
    short.advance(4);
    assert_box_right_after_transcript(&short);
    assert_copy_notice_keeps_layout_invariant(&mut short, "short transcript");

    for (width, height) in [(20, 6), (20, 5), (40, 12)] {
        let mut tiny = Driver::new(
            &format!("{}end\n", common::stream_script(40)),
            width,
            height,
            dir.path(),
        );
        tiny.advance(100);
        assert_copy_notice_keeps_layout_invariant(&mut tiny, &format!("tiny {width}x{height}"));
    }
}

#[test]
fn clipboard_jobs_do_not_request_full_screen_clear_unlike_alt_screen_jobs() {
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::finish_terminal_job;
    use metacodes_tui::app::run::job_needs_clear;

    let dir = tempfile::tempdir().unwrap();
    let chars = NonZeroUsize::new(12).unwrap();
    let cases = [
        (
            Effect::CopySelection(Selection {
                anchor: (0, 0),
                focus: (4, 0),
            }),
            Some(Event::Copied(Some(CopyNotice::SystemClipboard { chars }))),
            false,
        ),
        (
            Effect::CopyText("hello".into()),
            Some(Event::Copied(Some(CopyNotice::TerminalClipboard { chars }))),
            false,
        ),
        (
            Effect::PasteClipboard,
            Some(Event::Paste("pasted".into())),
            false,
        ),
        (Effect::Suspend, None, true),
        (
            Effect::ExternalEdit {
                target: EditTarget::Draft,
                text: "draft".into(),
            },
            None,
            true,
        ),
        (
            Effect::ExternalEdit {
                target: EditTarget::Draft,
                text: "draft".into(),
            },
            Some(Event::Edited {
                target: EditTarget::Draft,
                outcome: EditOutcome::Text("edited".into()),
            }),
            true,
        ),
    ];

    for (job, event, expected_clear) in cases {
        assert_eq!(job_needs_clear(&job), expected_clear, "{job:?}");
        let mut d = Driver::new("await-input\nend\n", 80, 24, dir.path());
        let mut pending = Pending::default();
        finish_terminal_job(&mut d.state, &job, event, &mut d.kernel, &mut pending);
        assert!(pending.dirty, "{job:?}");
        assert!(pending.urgent, "{job:?}");
        assert_eq!(pending.clear, expected_clear, "{job:?}");
    }
}

fn drag(d: &mut Driver, from: (u16, u16), to: (u16, u16)) -> Selection {
    d.event(mouse(
        MouseEventKind::Down(MouseButton::Left),
        from.0,
        from.1,
    ));
    d.event(mouse(MouseEventKind::Drag(MouseButton::Left), to.0, to.1));
    d.event(mouse(MouseEventKind::Up(MouseButton::Left), to.0, to.1));
    Selection {
        anchor: from,
        focus: to,
    }
}

fn assert_reversed_matches(buf: &ratatui::buffer::Buffer, expected: Option<Selection>) {
    use ratatui::buffer::CellWidth;
    use ratatui::style::Modifier;
    let area = buf.area;
    for row in area.top()..area.bottom() {
        let mut col = area.left();
        while col < area.right() {
            let cell = &buf[(col, row)];
            let want = expected.is_some_and(|sel| sel.contains(col, row));
            let got = cell.modifier.contains(Modifier::REVERSED);
            assert_eq!(got, want, "cell ({col}, {row}) REVERSED mismatch");
            col += cell.cell_width().max(1);
        }
    }
}

#[test]
fn drag_release_copies_and_keeps_reversed_highlight_until_plain_click() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("{}end\n", common::stream_script(40)),
        80,
        24,
        dir.path(),
    );
    d.state.mouse = true;
    d.advance(200);
    let sel = drag(&mut d, (2, 1), (10, 2));
    assert_eq!(d.terminal, vec![Effect::CopySelection(sel)]);
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    assert_reversed_matches(&drawn(&d), Some(sel));

    d.event(Event::Copied(Some(CopyNotice::SystemClipboard {
        chars: NonZeroUsize::new(12).unwrap(),
    })));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    assert_reversed_matches(&drawn(&d), Some(sel));

    d.event(Event::Copied(None));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));

    d.event(mouse(MouseEventKind::Drag(MouseButton::Left), 20, 4));
    d.event(mouse(MouseEventKind::Up(MouseButton::Left), 20, 4));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    assert_eq!(d.terminal.len(), 1);

    d.event(mouse(MouseEventKind::Down(MouseButton::Left), 4, 4));
    d.event(mouse(MouseEventKind::Up(MouseButton::Left), 4, 4));
    assert!(d.state.selection.is_none());
    assert_eq!(d.terminal.len(), 1);
    assert_reversed_matches(&drawn(&d), None);
}

#[test]
fn non_release_key_clears_kept_selection_and_copy_notice() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("{}end\n", common::stream_script(20)),
        80,
        24,
        dir.path(),
    );
    d.state.mouse = true;
    d.advance(200);
    let sel = drag(&mut d, (1, 1), (8, 1));
    d.event(Event::Copied(Some(CopyNotice::SystemClipboard {
        chars: NonZeroUsize::new(8).unwrap(),
    })));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    assert!(d.state.copied.is_some());

    d.event(Event::Key(KeyEvent {
        code: KeyCode::Char('a'),
        modifiers: KeyModifiers::NONE,
        kind: KeyEventKind::Release,
        state: KeyEventState::NONE,
    }));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    assert!(d.state.copied.is_some());

    let fx =
        metacodes_tui::app::dispatch(&mut d.state, key(KeyCode::F(20)), std::time::Instant::now());
    assert!(d.state.selection.is_none());
    assert!(d.state.copied.is_none());
    assert!(fx.contains(&Effect::Redraw));
    assert_reversed_matches(&drawn(&d), None);

    let sel2 = drag(&mut d, (1, 2), (6, 2));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel2)));
    d.event(key(KeyCode::Char('a')));
    assert!(d.state.selection.is_none());
    assert_reversed_matches(&drawn(&d), None);
}

#[test]
fn scroll_clears_kept_selection_in_main_transcript_and_viewer() {
    use metacodes_tui::app::viewer::Viewer;
    use metacodes_tui::kernel::event::SavedBlock;
    use metacodes_tui::kernel::event::SavedMessage;

    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("{}end\n", common::stream_script(60)),
        80,
        24,
        dir.path(),
    );
    d.state.mouse = true;
    d.advance(200);

    let sel = drag(&mut d, (2, 2), (10, 2));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    d.event(mouse(MouseEventKind::ScrollDown, 5, 5));
    assert!(d.state.selection.is_none());

    let sel = drag(&mut d, (2, 2), (10, 2));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    d.event(mouse(MouseEventKind::ScrollUp, 5, 5));
    assert!(d.state.selection.is_none());

    let sel = drag(&mut d, (2, 2), (10, 2));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    d.event(mouse(MouseEventKind::ScrollDown, 5, 5));
    assert!(d.state.selection.is_none());

    let messages: Vec<SavedMessage> = (0..40)
        .map(|i| SavedMessage {
            index: i,
            role: "assistant".into(),
            origin: String::new(),
            blocks: vec![SavedBlock {
                kind: "text".into(),
                text: format!("viewer line {i}"),
                name: String::new(),
                input: String::new(),
                id: String::new(),
                tool_use_id: String::new(),
                content: String::new(),
                is_error: false,
                thinking: String::new(),
                media_type: String::new(),
                data: String::new(),
                host_injected: false,
            }],
        })
        .collect();
    d.state.viewer = Some(Viewer::build(&messages, 80));

    let sel = drag(&mut d, (1, 1), (12, 1));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    assert_reversed_matches(&drawn(&d), Some(sel));
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        mouse(MouseEventKind::ScrollDown, 5, 5),
        std::time::Instant::now(),
    );
    assert!(d.state.selection.is_none());
    assert!(fx.contains(&Effect::Redraw));
    assert_reversed_matches(&drawn(&d), None);

    let sel = drag(&mut d, (1, 1), (12, 1));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    d.event(mouse(MouseEventKind::ScrollUp, 5, 5));
    assert!(d.state.selection.is_none());

    let sel = drag(&mut d, (1, 1), (12, 1));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    d.event(mouse(MouseEventKind::ScrollDown, 5, 5));
    assert!(d.state.selection.is_none());
}

#[test]
fn resize_and_paste_clear_kept_selection() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("{}end\n", common::stream_script(20)),
        80,
        24,
        dir.path(),
    );
    d.state.mouse = true;
    d.advance(200);

    let sel = drag(&mut d, (2, 1), (10, 1));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    d.event(Event::Resize(90, 28));
    assert!(d.state.selection.is_none());
    assert_reversed_matches(&drawn(&d), None);

    let sel = drag(&mut d, (2, 1), (10, 1));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    d.event(Event::Paste("pasted".into()));
    assert!(d.state.selection.is_none());
    assert_eq!(d.state.composer.text(), "pasted");
    assert_reversed_matches(&drawn(&d), None);
}

#[test]
fn right_click_pastes_while_selection_is_kept_but_not_while_dragging() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(&common::stream_script(5), 80, 24, dir.path());
    d.state.mouse = true;
    d.state.right_click_pastes = true;
    d.advance(20);

    d.event(mouse(MouseEventKind::Down(MouseButton::Left), 2, 1));
    d.event(mouse(MouseEventKind::Drag(MouseButton::Left), 8, 1));
    assert!(d.state.is_dragging_selection());
    d.event(mouse(MouseEventKind::Down(MouseButton::Right), 5, 5));
    assert!(d.terminal.is_empty());

    d.event(mouse(MouseEventKind::Up(MouseButton::Left), 8, 1));
    assert!(!d.state.is_dragging_selection());
    assert!(d.state.has_kept_selection());
    d.terminal.clear();

    d.event(mouse(MouseEventKind::Down(MouseButton::Right), 5, 5));
    assert_eq!(d.terminal, vec![Effect::PasteClipboard]);
    d.event(Event::Paste("from clipboard".into()));
    assert!(d.state.selection.is_none());
    assert_eq!(d.state.composer.text(), "from clipboard");
}

#[test]
fn incoming_transcript_stream_and_modal_open_clear_kept_selection() {
    use metacodes_tui::kernel::CoreEvent;
    use metacodes_tui::kernel::KernelMsg;
    use metacodes_tui::kernel::UiRequest;
    use metacodes_tui::kernel::event::PermissionChoice;
    use metacodes_tui::kernel::event::PermissionRequest;
    use metacodes_tui::kernel::event::PermissionTool;

    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("await-input\nassistant hello\nend\n", 80, 24, dir.path());
    d.state.mouse = true;
    d.event(Event::Paste("hi".into()));
    d.event(key(KeyCode::Enter));
    assert!(d.state.is_generating());

    let sel = drag(&mut d, (1, 1), (8, 1));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));

    d.event(Event::Tick);
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));

    d.event(Event::Kernel(KernelMsg::Event(CoreEvent::TextChunk(
        "streamed text\n".into(),
    ))));
    assert!(d.state.selection.is_none());
    assert_reversed_matches(&drawn(&d), None);

    let sel = drag(&mut d, (1, 1), (8, 1));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    d.event(Event::Kernel(KernelMsg::UiRequest(UiRequest::Permission(
        Box::new(PermissionRequest {
            request_id: "req-1".into(),
            tool_call_id: "call-1".into(),
            hard_to_undo: false,
            tool: PermissionTool {
                namespace: String::new(),
                name: "Bash".into(),
                binding: String::new(),
                server: None,
            },
            policy_generation: 1,
            arguments_json: r#"{"command":"ls"}"#.into(),
            responses: vec![PermissionChoice::AllowOnce, PermissionChoice::DenyOnce],
            candidate: None,
            reason: None,
        }),
    ))));
    assert!(d.state.dialog.is_some());
    assert!(d.state.selection.is_none());
    assert_reversed_matches(&drawn(&d), None);

    d.event(Event::Kernel(KernelMsg::RunEnded(
        metacodes_tui::kernel::RunEnd::new(metacodes_tui::kernel::RunOutcome::Completed, None),
    )));
    let sel = drag(&mut d, (1, 1), (8, 1));
    assert_eq!(d.state.selection, Some(SelectionState::Kept(sel)));
    d.event(Event::SessionCleared(Ok(())));
    assert!(d.state.selection.is_none());
    assert_reversed_matches(&drawn(&d), None);
}

#[test]
fn linux_desktops_list_their_clipboard_programs_in_order() {
    use metacodes_tui::term::env::WL_COPY;
    use metacodes_tui::term::env::XCLIP;
    use metacodes_tui::term::env::XSEL;
    let both = env_of(&[("WAYLAND_DISPLAY", "wayland-0"), ("DISPLAY", ":0")]);
    assert_eq!(both.clipboard_programs(), vec![WL_COPY, XCLIP, XSEL]);
    assert_eq!(
        env_of(&[("WAYLAND_DISPLAY", "wayland-0")]).clipboard_programs(),
        vec![WL_COPY]
    );
    assert_eq!(
        env_of(&[("DISPLAY", ":0")]).clipboard_programs(),
        vec![XCLIP, XSEL]
    );
    assert!(
        env_of(&[("DISPLAY", ""), ("WAYLAND_DISPLAY", "")])
            .clipboard_programs()
            .is_empty()
    );
    assert!(env_of(&[]).clipboard_programs().is_empty());
    assert!(
        env_of(&[("DISPLAY", ":0"), ("SSH_CONNECTION", "1 2 3 4")])
            .clipboard_programs()
            .is_empty()
    );
    let mut windows = both.clone();
    windows.windows = true;
    assert!(windows.clipboard_programs().is_empty());
}

#[cfg(unix)]
#[test]
fn osc52_goes_out_first_and_the_first_clipboard_program_that_works_wins() {
    let two = NonZeroUsize::new(2).unwrap();
    let mut out = Vec::new();
    let notice = clipboard::copy_then_programs(
        "hi",
        &[&["/usr/bin/false"], &["/no/such/xclip"], &["/usr/bin/true"]],
        TmuxClipboard::Drops,
        NATIVE_TIMEOUT,
        &mut out,
    );
    assert_eq!(out, b"\x1b]52;c;aGk=\x07");
    assert_eq!(notice, Some(CopyNotice::SystemClipboard { chars: two }));

    let mut out = Vec::new();
    let notice = clipboard::copy_then_programs(
        "hi",
        &[&["/usr/bin/false"], &[]],
        TmuxClipboard::Unknown,
        NATIVE_TIMEOUT,
        &mut out,
    );
    assert_eq!(out, b"\x1b]52;c;aGk=\x07");
    assert_eq!(notice, Some(CopyNotice::TerminalClipboard { chars: two }));

    let mut out = Vec::new();
    let notice =
        clipboard::copy_then_programs("hi", &[], TmuxClipboard::Drops, NATIVE_TIMEOUT, &mut out);
    assert_eq!(out, b"\x1b]52;c;aGk=\x07");
    assert_eq!(notice, Some(CopyNotice::TmuxDropped));

    let mut out = Vec::new();
    let notice = clipboard::copy_then_programs(
        "",
        &[&["/usr/bin/true"]],
        TmuxClipboard::Unknown,
        NATIVE_TIMEOUT,
        &mut out,
    );
    assert_eq!(out, b"\x1b]52;c;\x07");
    assert_eq!(notice, None);
}

#[cfg(unix)]
#[test]
fn a_timed_out_clipboard_helper_does_not_prevent_the_next_helper_from_copying() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let stuck = dir.path().join("stuck-copy");
    let next = dir.path().join("next-copy");
    let started = dir.path().join("started");
    let called = dir.path().join("called");
    std::fs::write(&stuck, "#!/bin/sh\n/bin/sleep 3600\n").unwrap();
    std::fs::write(
        &next,
        format!(
            "#!/bin/sh\nprintf started > '{}'\n/bin/sleep 0.05\nprintf called > '{}'\n",
            started.display(),
            called.display()
        ),
    )
    .unwrap();
    for path in [&stuck, &next] {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let mut out = Vec::new();
    let notice = clipboard::copy_then_programs(
        "hi",
        &[&[stuck.to_str().unwrap()], &[next.to_str().unwrap()]],
        TmuxClipboard::Unknown,
        NATIVE_TIMEOUT,
        &mut out,
    );
    assert_eq!(out, clipboard::osc52("hi").as_bytes());
    assert!(started.exists(), "the next clipboard helper was not called");
    assert!(
        called.exists(),
        "the next clipboard helper did not finish before its own timeout"
    );
    assert_eq!(std::fs::read_to_string(called).unwrap(), "called");
    assert_eq!(
        notice,
        Some(CopyNotice::SystemClipboard {
            chars: NonZeroUsize::new(2).unwrap()
        })
    );
}

#[cfg(unix)]
#[test]
fn a_clipboard_program_that_never_reads_or_exits_is_abandoned_at_the_injected_deadline() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let stuck = dir.path().join("stuck-copy");
    std::fs::write(&stuck, "#!/bin/sh\n/bin/sleep 3600\n").unwrap();
    std::fs::set_permissions(&stuck, std::fs::Permissions::from_mode(0o755)).unwrap();
    let stuck = stuck.to_str().unwrap().to_string();
    let text = "x".repeat(4 << 20);
    let limit = Duration::from_millis(300);
    let (done, finished) = std::sync::mpsc::channel();
    let started = std::time::Instant::now();
    std::thread::spawn(move || {
        let mut out = Vec::new();
        let notice = clipboard::copy_then_programs(
            &text,
            &[&[stuck.as_str()]],
            TmuxClipboard::Unknown,
            limit,
            &mut out,
        );
        let piped = clipboard::pipe_to(Path::new(&stuck), &text, limit);
        let _ = done.send((notice, out == clipboard::osc52(&text).as_bytes(), piped));
    });
    let (notice, sent_osc52, piped) = finished
        .recv_timeout(Duration::from_secs(60))
        .expect("the copy returned instead of blocking on the helper's full stdin pipe");
    assert!(started.elapsed() >= limit * 2);
    let chars = NonZeroUsize::new(4 << 20).unwrap();
    assert_eq!(notice, Some(CopyNotice::TimedOut { chars }));
    assert!(sent_osc52);
    assert_eq!(piped, Piped::TimedOut);
    assert_eq!(
        notice.unwrap().text(),
        "! The system clipboard timed out; sent 4,194,304 chars to the terminal's clipboard"
    );
}

#[test]
fn ctrl_backspace_is_a_plain_backspace_only_where_the_terminal_erases_with_bs() {
    use metacodes_tui::term::input::BS;
    use metacodes_tui::term::input::Erase;
    use metacodes_tui::term::input::erase_key;
    let ctrl = KeyEvent::new(KeyCode::Backspace, KeyModifiers::CONTROL);
    let ctrl_alt = KeyEvent::new(
        KeyCode::Backspace,
        KeyModifiers::CONTROL | KeyModifiers::ALT,
    );
    let plain = KeyEvent::new(KeyCode::Backspace, KeyModifiers::NONE);
    let alt = KeyEvent::new(KeyCode::Backspace, KeyModifiers::ALT);
    for bs_erases in [Erase::Known(BS), Erase::Unknown] {
        assert_eq!(erase_key(ctrl, bs_erases), plain, "{bs_erases:?}");
        assert_eq!(erase_key(ctrl_alt, bs_erases), alt, "{bs_erases:?}");
    }
    let released = KeyEvent::new_with_kind(
        KeyCode::Backspace,
        KeyModifiers::CONTROL,
        KeyEventKind::Release,
    );
    assert_eq!(
        erase_key(released, Erase::Known(BS)).kind,
        KeyEventKind::Release
    );
    for keeps in [Erase::Known(0x7f), Erase::Known(0x15), Erase::NoTermios] {
        assert_eq!(erase_key(ctrl, keeps), ctrl, "{keeps:?}");
        assert_eq!(erase_key(ctrl_alt, keeps), ctrl_alt, "{keeps:?}");
    }
    for other in [
        KeyEvent::new(KeyCode::Char('h'), KeyModifiers::CONTROL),
        plain,
        alt,
        KeyEvent::new(KeyCode::Delete, KeyModifiers::CONTROL),
    ] {
        for erase in [
            Erase::Known(BS),
            Erase::Known(0x7f),
            Erase::Unknown,
            Erase::NoTermios,
        ] {
            assert_eq!(erase_key(other, erase), other);
        }
    }
}

#[test]
fn the_erase_character_comes_from_stdin_then_the_controlling_terminal() {
    use metacodes_tui::term::input::BS;
    use metacodes_tui::term::input::Erase;
    assert_eq!(
        Erase::from_tty(Some(0x7f), || panic!("stdin was enough")),
        Erase::Known(0x7f)
    );
    assert_eq!(Erase::from_tty(None, || Some(BS)), Erase::Known(BS));
    assert_eq!(Erase::from_tty(None, || None), Erase::Unknown);
}

#[test]
fn the_rescue_bytes_give_the_title_back_only_when_titles_are_on() {
    let restore = metacodes_tui::term::title::RESTORE;
    for (mouse, kitty) in [(false, false), (true, true)] {
        let with = metacodes_tui::term::undo::rescue_bytes(mouse, kitty, true, false);
        let without = metacodes_tui::term::undo::rescue_bytes(mouse, kitty, false, false);
        let modes = metacodes_tui::term::undo::sequence(mouse, kitty);
        assert_eq!(with, format!("{modes}{restore}"));
        assert_eq!(without, modes);
    }
    assert!(metacodes_tui::term::undo::rescue_bytes(true, true, true, true).len() <= 128);
}

#[cfg(unix)]
#[test]
fn an_unknown_erase_character_on_unix_reads_bs_as_a_plain_backspace() {
    use metacodes_tui::term::input::Erase;
    use metacodes_tui::term::input::erase_key;
    let ctrl = KeyEvent::new(KeyCode::Backspace, KeyModifiers::CONTROL);
    assert_eq!(
        erase_key(ctrl, Erase::from_tty(None, || None)),
        KeyEvent::new(KeyCode::Backspace, KeyModifiers::NONE)
    );
}
