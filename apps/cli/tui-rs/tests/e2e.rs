mod common;

use std::time::Duration;

use common::*;

const SCRIPT: &str = "await-input
assistant 好的，我来看一下
stream 当前目录。
tool Bash {\"command\":\"ls\"}
permission Bash {\"command\":\"ls\"}
result Cargo.toml\\nsrc
assistant 目录里有 Cargo.toml 和 src 两项。
end
";

fn screen_has(s: &Session, needle: &str) -> bool {
    s.lines().iter().any(|l| l.contains(needle))
}

#[test]
fn full_conversation_from_start_to_exit() {
    let (spec, dir) = Spawn::demo(SCRIPT, 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    let placeholder_row = format!("❯ {PLACEHOLDER}");
    s.wait_to_show("the banner and the empty input box", (true, true), |s| {
        let lines = s.lines();
        (
            lines
                .iter()
                .any(|l| l.starts_with("╭─ metacodes v") && l.ends_with('╮')),
            lines.contains(&placeholder_row),
        )
    });
    let title = |t: &str| format!("\x1b]0;{t}\x07").into_bytes();
    assert_eq!(s.count(b"\x1b[22;0t"), 1);
    s.wait_for("initial title", |s| s.count(&title("metacodes ~")) == 1);
    assert_eq!(s.count(&title("metacodes ~")), 1);

    let keys: Vec<&[u8]> = vec![b"l", b"s", b" ", "看看".as_bytes()];
    s.send_slowly(&keys);
    s.wait_for("typed draft", |s| s.draft_lines().concat() == "ls 看看");
    s.send(ENTER);
    s.wait_for("user echo", |s| screen_has(s, "❯ ls 看看"));
    s.wait_for("generating", |s| s.status().contains("generating"));
    s.wait_to_show("the footer while generating", (true, true), |s| {
        let footer = s.footer();
        (
            footer.trim_start().starts_with("esc to interrupt"),
            footer.ends_with("fake-model · 0"),
        )
    });
    s.wait_for("working title", |s| s.count(&title("✳ metacodes ~")) == 1);

    s.send(F12);
    s.wait_for("first chunk", |s| screen_has(s, "⏺ 好的，我来看一下"));
    assert!(!screen_has(&s, "当前目录"), "{}", s.dump());
    s.send(F12);
    s.wait_for("streamed chunk", |s| {
        screen_has(s, "⏺ 好的，我来看一下当前目录。")
    });
    s.send(F12);
    s.wait_for("live tool card", |s| {
        screen_has(s, "⏺ Running 1 shell command…") && screen_has(s, "⎿ $ ls")
    });
    s.send(F12);
    s.wait_for("permission box", |s| s.status().contains("dialog"));
    s.wait_to_show("the permission box", (true, true), |s| {
        (
            screen_has(s, "Permission required"),
            screen_has(s, "[y] Yes, once"),
        )
    });
    assert_eq!(s.count(&title("● metacodes ~")), 1);
    assert!(screen_has(&s, "{\"command\":\"ls\"}"), "{}", s.dump());

    s.send(b"y");
    std::thread::sleep(std::time::Duration::from_millis(150));
    s.pump();
    assert!(s.status().contains("dialog"), "{}", s.dump());
    std::thread::sleep(std::time::Duration::from_millis(450));
    s.send(b"y");
    s.wait_for("dialog closed", |s| !s.status().contains("dialog"));
    s.wait_to_show("the permission box gone", false, |s| {
        screen_has(s, "Permission required")
    });
    s.send(F12);
    s.wait_for("committed tool card", |s| {
        screen_has(s, "⏺ Ran 1 shell command")
    });
    assert!(!screen_has(&s, "Running 1 shell command"), "{}", s.dump());
    assert!(screen_has(&s, "  ⎿  $ ls"), "{}", s.dump());
    s.send(F12);
    s.wait_for("final answer", |s| {
        screen_has(s, "⏺ 目录里有 Cargo.toml 和 src 两项。")
    });
    s.send(F12);
    s.wait_for("run ended", |s| s.status().contains("input"));
    s.settle(Duration::from_millis(60));
    s.save_raw("e2e-full-conversation.bytes");

    s.send(CTRL_C);
    s.wait_for("exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0);
    assert_eq!(s.count(b"\x1b]0;\x07\x1b[23;0t"), 1);
    assert_eq!(s.count(&title("metacodes ~")), 2);

    assert!(
        !s.screen().alternate_screen(),
        "still on the alternate screen"
    );
    assert!(!s.screen().hide_cursor(), "cursor left hidden");
    assert!(!s.screen().bracketed_paste(), "bracketed paste left on");
    #[cfg(unix)]
    assert!(s.count(b"\x1b[<1u") >= 1, "kitty flags not popped");
    #[cfg(unix)]
    if let Some(lflag) = s.termios_lflag() {
        let mask = (libc::ICANON | libc::ECHO) as libc::tcflag_t;
        assert_eq!(lflag & mask, mask, "raw mode not undone");
    }
    let text = s.screen().contents();
    let order = [
        "metacodes v",
        "❯ ls 看看",
        "⏺ 好的，我来看一下当前目录。",
        "⏺ Ran 1 shell command",
        "⎿  $ ls",
        "⏺ 目录里有 Cargo.toml 和 src 两项。",
    ];
    let mut from = 0;
    for needle in order {
        let at = text[from..]
            .find(needle)
            .unwrap_or_else(|| panic!("`{needle}` missing or out of order in\n{text}"));
        from += at + needle.len();
    }
    assert!(!text.contains("Permission required"), "{text}");
}

const REFUSED_CLEAR: &str = "pace instant
refuse-new-session Busy
await-input
assistant 记住了
end
";

fn type_line(s: &mut Session, text: &str) {
    let keys: Vec<Vec<u8>> = text.chars().map(|c| c.to_string().into_bytes()).collect();
    let refs: Vec<&[u8]> = keys.iter().map(|k| k.as_slice()).collect();
    s.send_slowly(&refs);
    s.wait_for("draft", |s| s.draft_lines().concat() == text);
    s.send(ENTER);
}

#[test]
fn a_refused_clear_keeps_the_conversation_on_the_terminal() {
    let (spec, dir) = Spawn::demo(REFUSED_CLEAR, 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(&mut s, "pineapple");
    s.wait_for("answer", |s| screen_has(s, "⏺ 记住了"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    type_line(&mut s, "/clear");
    s.wait_for("reason", |s| screen_has(s, "/clear failed: Busy"));
    s.settle(Duration::from_millis(60));

    let text = s.screen().contents();
    let order = [
        "metacodes v",
        "❯ pineapple",
        "⏺ 记住了",
        "❯ /clear",
        "/clear failed: Busy",
    ];
    let mut from = 0;
    for needle in order {
        let at = text[from..]
            .find(needle)
            .unwrap_or_else(|| panic!("`{needle}` missing or out of order in\n{text}"));
        from += at + needle.len();
    }

    s.send(CTRL_C);
    s.wait_for("exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0);
}

#[test]
fn session_title_updates_the_pty_window_title_after_first_turn() {
    const TITLE_SCRIPT: &str = "await-input
session-title 美国现代海军装备更新计划
assistant 第一轮回复
end
await-input
assistant 第二轮回复
permission Bash {\"command\":\"ls\"}
end
";
    let (spec, dir) = Spawn::demo(TITLE_SCRIPT, 80, 24);
    let mut s = Session::start(spec, dir);
    let title = |t: &str| format!("\x1b]0;{t}\x07").into_bytes();

    s.wait_for("first frame", |s| s.status().contains("input"));
    let placeholder_row = format!("❯ {PLACEHOLDER}");
    s.wait_to_show("the banner and the empty input box", (true, true), |s| {
        let lines = s.lines();
        (
            lines
                .iter()
                .any(|l| l.starts_with("╭─ metacodes v") && l.ends_with('╮')),
            lines.contains(&placeholder_row),
        )
    });
    s.wait_for("initial title", |s| s.count(&title("metacodes ~")) == 1);
    assert_eq!(s.count(&title("metacodes ~")), 1);

    type_line(&mut s, "介绍美国现代海军装备更新计划");
    s.wait_for("working before title", |s| {
        s.count(&title("✳ metacodes ~")) == 1
    });
    s.send(F12);
    s.send(F12);
    s.wait_for("first turn reply", |s| screen_has(s, "⏺ 第一轮回复"));
    s.send(F12);
    s.wait_for("first turn ended", |s| s.status().contains("input"));
    s.wait_for("first turn session title", |s| {
        s.count(&title("美国现代海军装备更新计划 · metacodes")) == 1
    });

    type_line(&mut s, "继续");
    s.wait_for("working with session title", |s| {
        s.count(&title("✳ 美国现代海军装备更新计划 · metacodes")) == 1
    });
    s.send(F12);
    s.wait_for("second turn reply", |s| screen_has(s, "⏺ 第二轮回复"));
    s.send(F12);
    s.wait_for("permission dialog", |s| s.status().contains("dialog"));
    s.wait_for("needs input with session title", |s| {
        s.count(&title("● 美国现代海军装备更新计划 · metacodes")) == 1
    });

    std::thread::sleep(Duration::from_millis(500));
    s.send(b"n");
    s.wait_for("dialog closed", |s| !s.status().contains("dialog"));
    s.send(F12);
    s.wait_for("second turn ended", |s| s.status().contains("input"));
    s.wait_for("idle with session title again", |s| {
        s.count(&title("美国现代海军装备更新计划 · metacodes")) == 2
    });

    s.send(CTRL_C);
    s.wait_for("exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0);
}

#[test]
fn terminal_title_can_be_turned_off() {
    let (mut spec, dir) = Spawn::demo("await-input\nend\n", 80, 24);
    spec.env
        .push(("METACODES_NO_TERMINAL_TITLE".to_string(), "1".to_string()));
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s.send(CTRL_C);
    s.wait_for("exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0);
    let console_title = cfg!(windows).then(|| BIN.to_string());
    let mut titles = window_titles(&s.raw);
    if let Some(at) = console_title.and_then(|console| titles.iter().position(|t| *t == console)) {
        titles.remove(at);
    }
    assert_eq!(titles, Vec::<String>::new());
    assert_eq!(s.count(b"\x1b[22;0t"), 0);
}

fn window_titles(raw: &[u8]) -> Vec<String> {
    let start = b"\x1b]0;";
    let mut titles = Vec::new();
    let mut rest = raw;
    while let Some(at) = find(rest, start) {
        rest = &rest[at + start.len()..];
        let end = rest.iter().position(|&b| b == 0x07).unwrap_or(rest.len());
        titles.push(String::from_utf8_lossy(&rest[..end]).into_owned());
        rest = &rest[end..];
    }
    titles
}

#[test]
fn escape_sequences_in_tool_output_never_reach_the_terminal() {
    let script = format!(
        "pace instant\nawait-input\ntool Bash {{\"command\":\"printf '\\u001b]52;c;aGk=\\u0007'\"}}\nresult {INJECTED} done\ntool BashOutput {{\"bash_id\":\"1\"}}\nresult {INJECTED} polled\ntool mcp__demo__fetch {{\"url\":\"x\"}}\nresult {INJECTED} fetched\nassistant {INJECTED} said\nend\n"
    );
    let (spec, dir) = Spawn::demo(&script, 100, 30);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    let mark = s.raw.len();
    type_line(&mut s, "go");
    s.wait_for("answer", |s| screen_has(s, "said"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    s.settle(Duration::from_millis(60));
    assert!(screen_has(&s, "]52;c;aGk="), "{}", s.dump());
    assert!(screen_has(&s, "tinted"), "{}", s.dump());
    assert!(screen_has(&s, "polled"), "{}", s.dump());
    assert!(screen_has(&s, "fetched"), "{}", s.dump());

    s.send(CTRL_C);
    s.wait_for("exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0);
    assert!(screen_has(&s, "said"), "{}", s.dump());
    let written = &s.raw[mark..];
    for sequence in INJECTED_SEQUENCES {
        assert_eq!(
            count(written, sequence),
            0,
            "{:?} reached the terminal\n{}",
            String::from_utf8_lossy(sequence),
            s.dump()
        );
    }
}
