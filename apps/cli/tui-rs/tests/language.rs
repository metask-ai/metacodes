mod common;

use std::io::Write;
use std::process::Command;
use std::process::Stdio;

use common::*;

const SCRIPT: &str =
    "pace instant\nawait-input\npermission Bash {\"command\":\"ls\"}\nassistant done\nend\n";
const TITLE: &str = "Permission required";
const TITLE_ZH: &str = "需要你授权";
const REFUSED: &str = "is not supported; the interface stays in English. Use en or zh-CN.";

fn start(config: Option<&str>, language: Option<&str>) -> Session {
    let (mut spec, dir) = Spawn::demo(SCRIPT, 160, 30);
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    if let Some(text) = config {
        std::fs::write(state.join("config.json"), text).unwrap();
    }
    spec.args
        .extend(["--state-dir".to_string(), state.display().to_string()]);
    if let Some(tag) = language {
        spec.env.push(("METACODES_LANG".into(), tag.into()));
    }
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s
}

fn has(s: &Session, needle: &str) -> bool {
    s.lines().iter().any(|l| l.contains(needle))
}

fn ask_permission(s: &mut Session) {
    s.send_slowly(&[b"g", b"o"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "go");
    s.send(ENTER);
    s.wait_for("permission box", |s| s.status().contains("dialog"));
}

fn titles(config: Option<&str>, language: Option<&str>) -> (bool, bool) {
    let mut s = start(config, language);
    ask_permission(&mut s);
    s.wait_to_show("one title", true, |s| has(s, TITLE) || has(s, TITLE_ZH));
    (has(&s, TITLE), has(&s, TITLE_ZH))
}

#[test]
fn the_configured_language_is_the_one_on_screen() {
    let english = (true, false);
    let chinese = (false, true);
    for (config, language, want) in [
        (None, None, english),
        (Some(r#"{"language":"zh-CN"}"#), None, chinese),
        (Some(r#"{"language":"en"}"#), None, english),
        (None, Some("zh_CN.UTF-8"), chinese),
        (Some(r#"{"language":"zh-CN"}"#), Some("en"), english),
        (Some(r#"{"language":"zh-CN"}"#), Some(""), chinese),
    ] {
        assert_eq!(titles(config, language), want, "{config:?} {language:?}");
    }
}

#[test]
fn an_answer_key_works_in_every_language() {
    let mut s = start(None, Some("zh-CN"));
    ask_permission(&mut s);
    std::thread::sleep(std::time::Duration::from_millis(450));
    s.send(b"y");
    s.wait_for("run ended", |s| s.status().contains("input"));
    s.wait_to_show("the answer", true, |s| has(s, "done"));
}

fn joined_text(s: &Session) -> String {
    s.lines()
        .iter()
        .map(|l| l.trim())
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

#[test]
fn an_unknown_language_is_named_once_and_english_stays() {
    let mut s = start(Some(r#"{"language":"fr"}"#), None);
    let config = s.dir.path().join("state").join("config.json");
    let notice = format!("{}: language \"fr\" {REFUSED}", config.display());
    s.wait_to_show("the notice", 1, |s| {
        joined_text(s).matches(REFUSED).count()
    });
    assert!(joined_text(&s).contains(&notice), "{notice}\n{}", s.dump());
    ask_permission(&mut s);
    s.wait_to_show("the English title", true, |s| has(s, TITLE));
}

fn piped(language: Option<&str>) -> (Vec<u8>, Vec<u8>) {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("demo.script");
    std::fs::write(&script, SCRIPT).unwrap();
    let mut command = Command::new(BIN);
    command
        .arg("--fake-script")
        .arg(&script)
        .current_dir(dir.path())
        .env("HOME", dir.path())
        .env_remove("METACODES_LANG")
        .env("LC_ALL", "zh_CN.UTF-8")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if let Some(tag) = language {
        command.env("METACODES_LANG", tag);
    }
    let mut child = command.spawn().unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(b"/help\ngo\n")
        .unwrap();
    let out = child.wait_with_output().unwrap();
    (out.stdout, out.stderr)
}

#[test]
fn piped_input_and_output_stay_english_whatever_the_language() {
    let english = piped(None);
    assert!(!english.0.is_empty());
    for tag in ["zh-CN", "fr"] {
        assert_eq!(piped(Some(tag)), english, "{tag}");
    }
}
