mod common;

use std::time::Duration;
use std::time::Instant;

use common::*;

fn reply(pace_ms: u64, rows: usize) -> String {
    let mut script = format!("pace auto {pace_ms}\nuser go\nassistant reply begins\\n\n");
    for i in 0..rows {
        script.push_str(&format!("stream row {i:05} of the reply\\n\n"));
    }
    script.push_str("end\n");
    script
}

fn last_row(s: &Session) -> Option<usize> {
    s.lines()
        .iter()
        .filter_map(|l| {
            let rest = l.trim().strip_prefix("row ")?;
            rest.strip_suffix(" of the reply")?.parse().ok()
        })
        .max()
}

fn start(script: &str) -> Session {
    let (spec, dir) = Spawn::demo(script, 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_for("the reply", |s| last_row(s).is_some());
    s
}

#[test]
fn keys_typed_while_chunks_arrive_faster_than_the_paste_window_echo() {
    let mut s = start(&reply(1, 6000));
    let mut draft = String::new();
    for key in ["x", "y", "z"] {
        let sent = Instant::now();
        s.send(key.as_bytes());
        draft.push_str(key);
        let echoed = s.try_wait_for(Duration::from_secs(2), |s| {
            s.draft_lines().concat() == draft
        });
        assert!(
            echoed,
            "{key:?} not echoed after {:?}\n{}",
            sent.elapsed(),
            s.dump()
        );
        assert!(s.status().contains("generating"), "\n{}", s.dump());
        s.settle(Duration::from_millis(300));
    }
    let burst = " the quick brown fox";
    s.send(burst.as_bytes());
    draft.push_str(burst);
    assert!(
        s.try_wait_for(Duration::from_secs(2), |s| {
            s.draft_lines().concat() == draft
        }),
        "the typed burst was not echoed\n{}",
        s.dump()
    );
    assert!(s.status().contains("generating"), "\n{}", s.dump());
}

#[test]
fn a_long_reply_streamed_every_millisecond_keeps_painting_and_stops_on_esc() {
    let mut s = start(&reply(1, 12000));
    let reached = s.try_wait_for(Duration::from_secs(8), |s| {
        last_row(s).is_some_and(|row| row >= 1500)
    });
    assert!(
        reached,
        "the screen stopped at row {:?}\n{}",
        last_row(&s),
        s.dump()
    );
    for _ in 0..3 {
        let before = last_row(&s);
        let frames = s.count(b"\x1b[?2026h");
        s.settle(Duration::from_millis(400));
        assert!(
            last_row(&s) > before && s.count(b"\x1b[?2026h") > frames,
            "no new rows painted after row {before:?}\n{}",
            s.dump()
        );
    }
    let sent = Instant::now();
    s.send(b"\x1b");
    assert!(
        s.try_wait_for(Duration::from_secs(2), |s| s.status().contains("input")),
        "Esc did not stop the reply within {:?}\n{}",
        sent.elapsed(),
        s.dump()
    );
    let stopped = last_row(&s);
    s.settle(Duration::from_millis(300));
    assert_eq!(last_row(&s), stopped, "\n{}", s.dump());
}

#[test]
fn a_long_reply_in_line_mode_prints_every_row_without_slowing_down() {
    let rows = 4000;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("reply.script");
    let mut script = String::from("await-input\nassistant reply begins\\n\n");
    for i in 0..rows {
        script.push_str(&format!("stream row {i:05} of the reply\\n\n"));
    }
    script.push_str("end\n");
    std::fs::write(&path, script).unwrap();
    let mut child = std::process::Command::new(BIN)
        .args(["--fake-script", path.to_str().unwrap(), "--pace", "instant"])
        .env_clear()
        .env("HOME", dir.path())
        .env("PATH", std::env::var("PATH").unwrap_or_default())
        .env("TERM", "dumb")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    {
        use std::io::Write;
        child.stdin.take().unwrap().write_all(b"go\n").unwrap();
    }
    let mut stdout = child.stdout.take().unwrap();
    let reader = std::thread::spawn(move || {
        use std::io::Read;
        let mut bytes = Vec::new();
        let _ = stdout.read_to_end(&mut bytes);
        bytes
    });
    let started = Instant::now();
    let limit = Duration::from_secs(10);
    while child.try_wait().unwrap().is_none() {
        if started.elapsed() > limit {
            let _ = child.kill();
            let _ = child.wait();
            panic!("line mode still printing the reply after {limit:?}");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let bytes = reader.join().unwrap();
    let text = String::from_utf8_lossy(&bytes);
    let printed: Vec<usize> = text
        .lines()
        .filter_map(|l| {
            let rest = l.trim().strip_prefix("row ")?;
            rest.strip_suffix(" of the reply")?.parse().ok()
        })
        .collect();
    assert_eq!(printed, (0..rows).collect::<Vec<_>>(), "{text}");
}
