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

fn mark_number(mark: &str, key: &str) -> Option<usize> {
    mark.split(';')
        .find_map(|f| f.strip_prefix(key)?.parse().ok())
}

fn stop_frame_ready(mark: &str, lines: &[String]) -> bool {
    let notice = metacodes_tui::app::INTERRUPTED.trim();
    mark.contains("input") && lines.iter().any(|l| l.contains(notice))
}

fn last_row_in(lines: &[String]) -> Option<usize> {
    lines
        .iter()
        .filter_map(|l| {
            let rest = l.trim().strip_prefix("row ")?;
            rest.strip_suffix(" of the reply")?.parse().ok()
        })
        .max()
}

fn last_row(s: &Session) -> Option<usize> {
    last_row_in(&s.lines())
}

fn start(script: &str) -> Session {
    let (spec, dir) = Spawn::demo(script, 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_for("the reply", |s| last_row(s).is_some());
    s
}

#[test]
fn keys_typed_while_chunks_arrive_faster_than_the_paste_window_echo() {
    let mut s = start(&reply(1, 20000));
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
    let mut script = String::from("pace auto 1\nuser go\nassistant reply begins\\n\n");
    for chunk in 0..4000 {
        script.push_str("stream ");
        for row in chunk * 4..chunk * 4 + 4 {
            script.push_str(&format!("row {row:05} of the reply\\n"));
        }
        script.push('\n');
    }
    script.push_str("end\n");
    let mut s = start(&script);
    while last_row(&s).is_none_or(|row| row < 3000) {
        let before = last_row(&s);
        let frames = s.count(b"\x1b[?2026h");
        assert!(
            s.try_wait_for(Duration::from_secs(2), |s| {
                last_row(s) > before && s.count(b"\x1b[?2026h") > frames
            }),
            "no new rows painted for 2 s after row {before:?}\n{}",
            s.dump()
        );
    }
    let sent = Instant::now();
    s.send(b"\x1b");
    assert!(
        s.try_wait_for(Duration::from_secs(2), |s| {
            stop_frame_ready(&s.status(), &s.lines())
        }),
        "Esc did not stop the reply within {:?}\n{}",
        sent.elapsed(),
        s.dump()
    );
    let stopped_mark = s.status();
    let stopped_steps = mark_number(&stopped_mark, "steps=");
    let stopped_frame = mark_number(&stopped_mark, "frame=");
    assert!(
        stopped_steps.is_some() && stopped_frame.is_some(),
        "{stopped_mark}"
    );
    let stopped = last_row(&s);
    assert!(stopped.is_some(), "\n{}", s.dump());
    s.settle(Duration::from_millis(300));
    let after_mark = s.status();
    assert!(after_mark.contains("input"), "{after_mark}\n{}", s.dump());
    assert_eq!(
        mark_number(&after_mark, "steps="),
        stopped_steps,
        "{after_mark}\n{}",
        s.dump()
    );
    assert_eq!(
        mark_number(&after_mark, "frame="),
        stopped_frame,
        "{after_mark}\n{}",
        s.dump()
    );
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
    let text = line_mode_output(&path, Duration::from_secs(10));
    let printed: Vec<usize> = text
        .lines()
        .filter_map(|l| {
            let rest = l.trim().strip_prefix("row ")?;
            rest.strip_suffix(" of the reply")?.parse().ok()
        })
        .collect();
    assert_eq!(printed, (0..rows).collect::<Vec<_>>(), "{text}");
}

fn line_mode_output(path: &std::path::Path, limit: Duration) -> String {
    let dir = path.parent().unwrap();
    let mut child = std::process::Command::new(bin())
        .args(["--fake-script", path.to_str().unwrap(), "--pace", "instant"])
        .env_clear()
        .env("HOME", dir)
        .env("PATH", std::env::var("PATH").unwrap_or_default())
        .env("TERM", "dumb")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    {
        use std::io::Write;
        let mut stdin = child.stdin.take().unwrap();
        match stdin.write_all(b"go\n") {
            Ok(()) => {}
            Err(err) if err.kind() == std::io::ErrorKind::BrokenPipe => {}
            Err(err) => panic!("write: {err}"),
        }
        match stdin.flush() {
            Ok(()) => {}
            Err(err) if err.kind() == std::io::ErrorKind::BrokenPipe => {}
            Err(err) => panic!("flush: {err}"),
        }
        drop(stdin);
    }
    let mut stdout = child.stdout.take().unwrap();
    let reader = std::thread::spawn(move || {
        use std::io::Read;
        let mut bytes = Vec::new();
        let _ = stdout.read_to_end(&mut bytes);
        bytes
    });
    let started = Instant::now();
    while child.try_wait().unwrap().is_none() {
        if started.elapsed() > limit {
            let _ = child.kill();
            let _ = child.wait();
            panic!("line mode still printing the reply after {limit:?}");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let bytes = reader.join().unwrap();
    String::from_utf8_lossy(&bytes).into_owned()
}

fn esc_stops_within(s: &mut Session, limit: Duration) {
    assert!(s.status().contains("generating"), "\n{}", s.dump());
    let sent = Instant::now();
    s.send(b"\x1b");
    assert!(
        s.try_wait_for(limit, |s| s.status().contains("input")),
        "Esc did not stop the reply within {:?}\n{}",
        sent.elapsed(),
        s.dump()
    );
}

#[test]
fn a_reply_laid_out_slower_than_a_frame_still_joins_chunks_and_stops_on_esc() {
    let mut script = String::from("pace auto 1\nuser go\nassistant ");
    for i in 0..8000 {
        script.push_str(&format!("- listed item {i:04} with **bold** and `code`\\n"));
    }
    script.push('\n');
    for i in 0..20000 {
        script.push_str(&format!("stream row {i:05} of the reply\\n\n"));
    }
    script.push_str("end\n");
    let mut s = start(&script);
    let reached = s.try_wait_for(Duration::from_secs(8), |s| {
        last_row(s).is_some_and(|row| row >= 300)
    });
    assert!(
        reached,
        "the screen stopped at row {:?}\n{}",
        last_row(&s),
        s.dump()
    );
    esc_stops_within(&mut s, Duration::from_secs(2));
}

fn thought(s: &Session) -> Option<usize> {
    s.lines()
        .iter()
        .filter_map(|l| {
            let at = l.find("thought ")?;
            l[at + 8..].split_whitespace().next()?.parse().ok()
        })
        .max()
}

#[test]
fn a_flood_of_thinking_chunks_keeps_painting_and_stops_on_esc() {
    let mut script = String::from("pace auto 1\nuser go\n");
    for i in 0..20000 {
        script.push_str(&format!("think thought {i:05} goes on\\n\n"));
    }
    script.push_str("assistant done\nend\n");
    let (spec, dir) = Spawn::demo(&script, 80, 24);
    let mut s = Session::start(spec, dir);
    s.wait_for("the thinking", |s| thought(s).is_some());
    while thought(&s).is_none_or(|n| n < 1000) {
        let before = thought(&s);
        assert!(
            s.try_wait_for(Duration::from_secs(2), |s| thought(s) > before),
            "the thinking stopped at {before:?} for 2 s\n{}",
            s.dump()
        );
    }
    esc_stops_within(&mut s, Duration::from_secs(2));
}

#[test]
fn a_flood_of_thinking_chunks_in_line_mode_finishes_promptly() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("think.script");
    let mut script = String::from("await-input\n");
    for i in 0..4000 {
        script.push_str(&format!("think thought {i:05} goes on\\n\n"));
    }
    script.push_str("assistant thinking is over\nend\n");
    std::fs::write(&path, script).unwrap();
    let text = line_mode_output(&path, Duration::from_secs(10));
    assert!(text.contains("thinking is over"), "{text}");
}

#[test]
fn stop_frame_waits_for_the_interrupted_notice_after_an_input_mark() {
    let stale_screen = vec!["  row 03011 of the reply".to_string()];
    let input_mark = "frame=11;steps=762;size=80x24;body=20;follow;input;";
    assert!(!stop_frame_ready(input_mark, &stale_screen));
    assert_eq!(last_row_in(&stale_screen), Some(3011));

    let repainted_screen = vec![
        "  row 03047 of the reply".to_string(),
        metacodes_tui::app::INTERRUPTED.to_string(),
    ];
    assert!(stop_frame_ready(input_mark, &repainted_screen));
    assert_eq!(last_row_in(&repainted_screen), Some(3047));
    assert_eq!(mark_number(input_mark, "steps="), Some(762));
    assert_eq!(mark_number(input_mark, "frame="), Some(11));
}
