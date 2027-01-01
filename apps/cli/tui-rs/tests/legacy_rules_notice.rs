mod common;

use std::io::Write;
use std::path::Path;
use std::process::Command;
use std::process::Stdio;

use common::*;
use metacodes_tui::app::settings::legacy_rule_lines;
use metacodes_tui::app::settings::unenforced_rules_warning;

const SCRIPT: &str = "pace instant\nawait-input\nassistant ok\nend\n";
const NOT_ENFORCED: &str = "not enforced in the interactive interface";
const GUIDE: &str = "https://github.com/metask-ai/metacodes/blob/main/doc/LOCAL_CONFIG.md#permission_rules-in-configjson";
const SESSION: &str = "0123456789abcdef01234567";

const DENY: &str = r#"{"match":{"tool":"Bash","command_prefix":"rm "},"decision":"deny"}"#;
const ASK: &str = r#"{"match":{"tool":"Write","path_glob":"/etc/**"},"decision":"ask"}"#;
const ALLOW: &str = r#"{"match":{"tool":"Bash","command_prefix":"git "},"decision":"allow"}"#;

fn config(rules: &[&str]) -> String {
    format!(
        r#"{{"model":"m","permission_rules":[{}]}}"#,
        rules.join(",")
    )
}

fn warning(state_root: &Path, count: usize) -> String {
    let (rules, are, them) = if count == 1 {
        ("rule", "is", "it")
    } else {
        ("rules", "are", "them")
    };
    format!(
        "{}: {count} deny or ask {rules} in permission_rules {are} {NOT_ENFORCED}; rewrite {them} under permissions in ~/.claude/settings.json. How to: {GUIDE}",
        state_root.join("config.json").display()
    )
}

fn state_with(config: &str) -> tempfile::TempDir {
    let state = tempfile::tempdir().unwrap();
    std::fs::write(state.path().join("config.json"), config).unwrap();
    state
}

fn warned(config: &str) -> Option<String> {
    let state = state_with(config);
    let shown = unenforced_rules_warning(state.path());
    if let Some(text) = &shown {
        assert!(
            (1..=9).any(|count| *text == warning(state.path(), count)),
            "{text}"
        );
    }
    shown
}

#[test]
fn deny_and_ask_rules_are_counted_and_allow_rules_are_not() {
    for (rules, count) in [
        (vec![DENY], 1),
        (vec![ASK], 1),
        (vec![ALLOW, DENY, ALLOW, ASK], 2),
    ] {
        let state = state_with(&config(&rules));
        assert_eq!(
            unenforced_rules_warning(state.path()),
            Some(warning(state.path(), count)),
            "{rules:?}"
        );
    }
    assert_eq!(warned(&config(&[ALLOW])), None);
    assert_eq!(warned(&config(&[])), None);
}

#[test]
fn rules_that_a_headless_run_drops_are_not_counted() {
    let dropped = [
        r#""deny""#,
        "null",
        "{}",
        r#"{"decision":"deny"}"#,
        r#"{"match":{"tool":"Bash"}}"#,
        r#"{"match":"Bash","decision":"deny"}"#,
        r#"{"match":{"command_prefix":"rm "},"decision":"deny"}"#,
        r#"{"match":{"tool":7},"decision":"deny"}"#,
        r#"{"match":{"tool":"Bash"},"decision":"Deny"}"#,
        r#"{"match":{"tool":"Bash"},"decision":"block"}"#,
        r#"{"match":{"tool":"Bash"},"decision":true}"#,
    ];
    let state = state_with(&config(&dropped));
    assert_eq!(unenforced_rules_warning(state.path()), None);
    assert_eq!(legacy_rule_lines(state.path()), Some(Vec::new()));

    let mut with_real = dropped.to_vec();
    with_real.push(r#"{"match":{"tool":"Bash","command_prefix":7},"decision":"deny"}"#);
    let state = state_with(&config(&with_real));
    assert_eq!(
        unenforced_rules_warning(state.path()),
        Some(warning(state.path(), 1))
    );
    assert_eq!(
        legacy_rule_lines(state.path()),
        Some(vec!["  [deny] tool=Bash · not enforced here".to_string()])
    );
}

#[test]
fn a_config_json_that_a_headless_run_takes_no_rules_from_gives_no_warning() {
    let rules = config(&[DENY]);
    for text in [
        "",
        "not json",
        "[]",
        "null",
        r#"{"permission_rules":null}"#,
        r#"{"permission_rules":{"match":{"tool":"Bash"},"decision":"deny"}}"#,
        r#"{"permission_rules":"deny"}"#,
        r#"{"presets":{"x":{"permission_rules":[{"match":{"tool":"Bash"},"decision":"deny"}]}}}"#,
        &rules[..rules.len() - 1],
        &rules.replace(r#""model":"m""#, r#""model":"m","model":"n""#),
        &rules.replace(r#""tool":"Bash""#, r#""tool":"Read","tool":"Bash""#),
    ] {
        assert_eq!(warned(text), None, "{text}");
    }
    let empty = tempfile::tempdir().unwrap();
    assert_eq!(unenforced_rules_warning(empty.path()), None);
    assert!(warned(&rules).is_some());
}

#[cfg(unix)]
#[test]
fn control_characters_in_the_path_do_not_reach_the_warning() {
    let dir = tempfile::tempdir().unwrap();
    let state = dir.path().join("a\u{1b}]0;x\u{7}b\nc\td");
    std::fs::create_dir_all(&state).unwrap();
    std::fs::write(state.join("config.json"), config(&[DENY])).unwrap();
    let text = unenforced_rules_warning(&state).unwrap();
    assert!(!text.chars().any(char::is_control), "{text:?}");
    assert!(
        text.contains("a\u{FFFD}]0;x\u{FFFD}b\u{FFFD}c\u{FFFD}d"),
        "{text:?}"
    );
}

fn full_screen(config: Option<&str>, script: &str, args: &[&str]) -> Session {
    let (mut spec, dir) = Spawn::demo(script, 500, 30);
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    if let Some(text) = config {
        std::fs::write(state.join("config.json"), text).unwrap();
    }
    spec.args
        .extend(["--state-dir".to_string(), state.display().to_string()]);
    spec.args.extend(args.iter().map(|a| a.to_string()));
    Session::start(spec, dir)
}

fn ending_with(s: &Session, text: &str) -> usize {
    s.lines().iter().filter(|l| l.ends_with(text)).count()
}

#[test]
fn the_full_screen_shows_the_warning_once_at_start() {
    for (rules, count) in [(vec![DENY, ALLOW], 1), (vec![ASK], 1), (vec![DENY, ASK], 2)] {
        let mut s = full_screen(Some(&config(&rules)), SCRIPT, &[]);
        let text = warning(&s.dir.path().join("state"), count);
        s.wait_to_show("the whole warning", 1, |s| ending_with(s, &text));
    }
}

#[test]
fn the_full_screen_shows_no_warning_without_a_deny_or_ask_rule() {
    let allow_only = config(&[ALLOW]);
    let not_an_array = r#"{"permission_rules":7}"#;
    for config in [
        Some(allow_only.as_str()),
        Some(not_an_array),
        Some("not json"),
        None,
    ] {
        let mut s = full_screen(config, SCRIPT, &[]);
        s.wait_for("first frame", |s| s.status().contains("input"));
        assert!(
            !s.lines().iter().any(|l| l.contains("permission_rules")),
            "{config:?}\n{}",
            s.dump()
        );
    }
}

#[test]
fn a_session_picked_at_start_still_shows_the_warning() {
    let script = format!(
        "sessions {{\"project_dir\":\"/p\",\"sessions\":[{{\"session_id\":\"{SESSION}\",\"title\":\"fix the build\",\"auto_title\":\"fix the build\",\"model\":\"m1\",\"last_modified_ns\":1,\"message_count\":2}}]}}\nsaved-session {SESSION} question from before\n{SCRIPT}"
    );
    let mut s = full_screen(Some(&config(&[DENY])), &script, &["--resume"]);
    s.wait_for("the picker", |s| {
        s.lines().iter().any(|l| l.contains("fix the build"))
    });
    s.send(b"\r");
    s.wait_for("the picked session", |s| {
        s.lines().iter().any(|l| l.contains("Resumed session"))
    });
    let text = warning(&s.dir.path().join("state"), 1);
    s.wait_to_show("the whole warning", 1, |s| ending_with(s, &text));
}

#[test]
fn escaping_startup_picker_does_not_repeat_the_warning_on_later_resume() {
    for prefix in ["", "sharing\n"] {
        let script = format!(
            "{prefix}sessions {{\"project_dir\":\"/p\",\"sessions\":[{{\"session_id\":\"{SESSION}\",\"title\":\"fix the build\",\"auto_title\":\"fix the build\",\"model\":\"m1\",\"last_modified_ns\":1,\"message_count\":2}}]}}\nsaved-session {SESSION} question from before\n{SCRIPT}"
        );
        let mut s = full_screen(Some(&config(&[DENY])), &script, &["--resume"]);
        s.wait_for("the picker", |s| {
            s.lines().iter().any(|l| l.contains("fix the build"))
        });
        s.send(b"\x1b");
        s.wait_for("started new session", |s| {
            s.lines()
                .iter()
                .any(|l| l.contains("Started a new session."))
        });
        let text = warning(&s.dir.path().join("state"), 1);
        s.wait_to_show("the warning once after esc", 1, |s| ending_with(s, &text));
        s.send(b"/resume");
        s.wait_for("resume draft", |s| s.draft_lines().concat() == "/resume");
        s.send(b"\r");
        s.wait_for("the picker again", |s| {
            s.lines().iter().any(|l| l.contains("fix the build"))
        });
        s.send(b"\r");
        s.wait_for("resumed session", |s| {
            s.lines().iter().any(|l| l.contains("Resumed session"))
        });
        s.settle(std::time::Duration::from_millis(150));
        assert_eq!(
            ending_with(&s, &text),
            0,
            "legacy rules warning repeated on later /resume\n{}",
            s.dump()
        );
    }
}

#[test]
fn a_shared_session_picked_at_start_still_shows_the_warning_once() {
    for (saved, opened) in [
        ("saved-session", "Resumed session"),
        ("held-session", "In use in MetaWork"),
    ] {
        let holder = if saved == "held-session" {
            "metawork "
        } else {
            ""
        };
        let script = format!(
            "sharing\nsessions {{\"project_dir\":\"/p\",\"sessions\":[{{\"session_id\":\"{SESSION}\",\"title\":\"fix the build\",\"auto_title\":\"fix the build\",\"model\":\"m1\",\"last_modified_ns\":1,\"message_count\":2}}]}}\n{saved} {SESSION} {holder}question from before\n{SCRIPT}"
        );
        let mut s = full_screen(Some(&config(&[DENY])), &script, &["--resume"]);
        s.wait_for("the picker", |s| {
            s.lines().iter().any(|l| l.contains("fix the build"))
        });
        s.send(b"\r");
        s.wait_for(opened, |s| s.lines().iter().any(|l| l.contains(opened)));
        s.wait_for("the question", |s| {
            s.lines().iter().any(|l| l.contains("question from before"))
        });
        let text = warning(&s.dir.path().join("state"), 1);
        s.wait_to_show("the whole warning", 1, |s| ending_with(s, &text));
    }
}

fn piped(config: Option<&str>, input: &str) -> (tempfile::TempDir, String, String) {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("s.script");
    std::fs::write(&script, SCRIPT).unwrap();
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    if let Some(text) = config {
        std::fs::write(state.join("config.json"), text).unwrap();
    }
    let mut child = Command::new(bin())
        .arg("--fake-script")
        .arg(&script)
        .arg("--state-dir")
        .arg(&state)
        .env_clear()
        .env("HOME", dir.path())
        .env("METACODES_HOME", &state)
        .env("PATH", std::env::var("PATH").unwrap_or_default())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    match stdin.write_all(input.as_bytes()) {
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
    let out = child.wait_with_output().unwrap();
    let text = |bytes: &[u8]| String::from_utf8_lossy(bytes).into_owned();
    let (stdout, stderr) = (text(&out.stdout), text(&out.stderr));
    assert_eq!(out.status.code(), Some(0), "{stdout}{stderr}");
    (dir, stdout, stderr)
}

#[test]
fn piped_line_mode_warns_on_stderr_and_leaves_stdout_as_it_was() {
    let (_plain, stdout_without, stderr_without) = piped(None, "hi\n");
    assert_eq!(stderr_without, "");
    for (rules, count) in [(vec![DENY], 1), (vec![ASK], 1), (vec![DENY, ALLOW, ASK], 2)] {
        let (dir, stdout, stderr) = piped(Some(&config(&rules)), "hi\n");
        let text = warning(&dir.path().join("state"), count);
        assert_eq!(stderr, format!("warning: {text}\n"));
        assert_eq!(stdout, stdout_without);
    }
    let allow_only = config(&[ALLOW]);
    for config in [
        allow_only.as_str(),
        "not json",
        r#"{"permission_rules":"deny"}"#,
        r#"{"permission_rules":[{"decision":"deny"},7]}"#,
    ] {
        let (_dir, stdout, stderr) = piped(Some(config), "hi\n");
        assert_eq!(
            (stdout.as_str(), stderr.as_str()),
            (stdout_without.as_str(), ""),
            "{config}"
        );
    }
}

#[test]
fn piped_permissions_marks_each_config_json_rule_as_not_enforced() {
    let (_dir, stdout, _) = piped(Some(&config(&[ALLOW, DENY, ASK])), "/permissions\n");
    for line in [
        r#"[allow] tool=Bash command_prefix="git " · not enforced here"#,
        r#"[deny] tool=Bash command_prefix="rm " · not enforced here"#,
        r#"[ask] tool=Write path_glob="/etc/**" · not enforced here"#,
    ] {
        assert!(stdout.contains(line), "{line}\n{stdout}");
    }
}

#[test]
fn a_dumb_terminal_shows_the_warning_once() {
    let (mut spec, dir) = Spawn::demo(SCRIPT, 500, 30);
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    std::fs::write(state.join("config.json"), config(&[DENY])).unwrap();
    spec.args
        .extend(["--state-dir".to_string(), state.display().to_string()]);
    spec.env = vec![("TERM".to_string(), "dumb".to_string())];
    let mut s = Session::start(spec, dir);
    let text = format!("warning: {}", warning(&state, 1));
    s.wait_for("line prompt", |s| s.lines().iter().any(|l| l == ">"));
    assert_eq!(
        s.lines().iter().filter(|l| **l == text).count(),
        1,
        "{}",
        s.dump()
    );
    assert_eq!(
        s.lines()
            .iter()
            .filter(|l| l.contains(NOT_ENFORCED))
            .count(),
        1,
        "{}",
        s.dump()
    );
}
