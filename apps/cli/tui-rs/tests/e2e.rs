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
    assert!(screen_has(&s, "metacodes v"), "{}", s.dump());
    assert!(screen_has(&s, PLACEHOLDER), "{}", s.dump());

    let keys: Vec<&[u8]> = vec![b"l", b"s", b" ", "看看".as_bytes()];
    s.send_slowly(&keys);
    s.wait_for("typed draft", |s| s.draft_lines().concat() == "ls 看看");
    s.send(ENTER);
    s.wait_for("user echo", |s| screen_has(s, "❯ ls 看看"));
    s.wait_for("generating", |s| s.status().contains("generating"));
    assert!(s.footer().contains("esc to interrupt"), "{}", s.dump());

    s.send(F12);
    s.wait_for("first chunk", |s| screen_has(s, "⏺ 好的，我来看一下"));
    assert!(!screen_has(&s, "当前目录"), "{}", s.dump());
    s.send(F12);
    s.wait_for("streamed chunk", |s| {
        screen_has(s, "⏺ 好的，我来看一下当前目录。")
    });
    s.send(F12);
    s.wait_for("tool card", |s| screen_has(s, "⏺ Bash"));
    s.send(F12);
    s.wait_for("permission box", |s| s.status().contains("dialog"));
    assert!(screen_has(&s, "Permission required"), "{}", s.dump());
    assert!(screen_has(&s, "[y] Yes, once"), "{}", s.dump());
    assert!(screen_has(&s, "{\"command\":\"ls\"}"), "{}", s.dump());

    s.send(b"y");
    s.wait_for("dialog closed", |s| !s.status().contains("dialog"));
    assert!(!screen_has(&s, "Permission required"), "{}", s.dump());
    s.send(F12);
    s.wait_for("tool result", |s| screen_has(s, "⎿  Cargo.toml"));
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

    assert!(
        !s.screen().alternate_screen(),
        "still on the alternate screen"
    );
    assert!(!s.screen().hide_cursor(), "cursor left hidden");
    assert!(!s.screen().bracketed_paste(), "bracketed paste left on");
    assert!(s.count(b"\x1b[<1u") >= 1, "kitty flags not popped");
    if let Some(lflag) = s.termios_lflag() {
        let mask = (libc::ICANON | libc::ECHO) as libc::tcflag_t;
        assert_eq!(lflag & mask, mask, "raw mode not undone");
    }
    let text = s.screen().contents();
    let order = [
        "metacodes v",
        "❯ ls 看看",
        "⏺ 好的，我来看一下当前目录。",
        "⏺ Bash",
        "⎿  Cargo.toml",
        "src",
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
