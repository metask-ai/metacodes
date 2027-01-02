#![cfg(feature = "kernel")]

mod common;
mod kernel_support;

use std::path::Path;
use std::path::PathBuf;

use common::*;
use kernel_support::MockProvider;
use kernel_support::Step;
use serde_json::json;

const TITLES: [(&str, &str); 2] = [("en", "Permission required"), ("zh-CN", "需要你授权")];
const OVERLOADED: &str =
    r#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#;

struct Fixed {
    _root: tempfile::TempDir,
    path: PathBuf,
}

impl Fixed {
    fn new() -> Self {
        let root = tempfile::tempdir().expect("root");
        let path = metacodes_tui::kernel::real_path(root.path())
            .expect("canonical")
            .join("fixed");
        Self { _root: root, path }
    }

    fn fresh(&self) -> (PathBuf, tempfile::TempDir) {
        if self.path.exists() {
            std::fs::remove_dir_all(&self.path).expect("clear");
        }
        std::fs::create_dir_all(self.path.join("state")).expect("state");
        std::fs::create_dir_all(self.path.join("work")).expect("work");
        std::fs::write(self.path.join("work").join("notes.txt"), "alpha\nbeta\n").expect("notes");
        let dir = tempfile::Builder::new()
            .prefix("home")
            .rand_bytes(0)
            .tempdir_in(&self.path)
            .expect("home");
        (self.path.join("state"), dir)
    }
}

fn script(work: &Path) -> Vec<Step> {
    vec![
        Step::Tool(
            "Read".into(),
            json!({"file_path": work.join("notes.txt").display().to_string()}),
        ),
        Step::Tool(
            "Write".into(),
            json!({"file_path": work.join("made.txt").display().to_string(), "content": "made\n"}),
        ),
        Step::Tool(
            "Read".into(),
            json!({"file_path": work.join("missing.txt").display().to_string()}),
        ),
        Step::Status(529, OVERLOADED.into()),
        Step::Text("first turn finished".into()),
        Step::Text("second turn finished".into()),
    ]
}

fn has(s: &Session, needle: &str) -> bool {
    s.lines().iter().any(|l| l.contains(needle))
}

fn say(s: &mut Session, text: &str) {
    let keys: Vec<Vec<u8>> = text.chars().map(|c| c.to_string().into_bytes()).collect();
    let keys: Vec<&[u8]> = keys.iter().map(Vec::as_slice).collect();
    s.send_slowly(&keys);
    s.wait_for("draft", |s| s.draft_lines().concat() == text);
    s.send(ENTER);
}

fn converse(fixed: &Fixed, language: &str) -> (Vec<Vec<u8>>, Vec<String>) {
    let (state, dir) = fixed.fresh();
    let work = fixed.path.join("work");
    let provider = MockProvider::start(script(&work));
    let title = TITLES
        .iter()
        .find(|(tag, _)| *tag == language)
        .expect("a language with a title")
        .1;
    let mut s = Session::start_in(
        Spawn {
            program: bin(),
            args: [
                "--provider",
                "anthropic",
                "--base-url",
                &provider.url,
                "--model",
                "mock-model",
                "--api-key",
                "test-key",
                "--state-dir",
                &state.display().to_string(),
                "--no-kitty",
                "--permission",
                "default",
            ]
            .map(str::to_string)
            .to_vec(),
            cols: 100,
            rows: 30,
            answers: Default::default(),
            env: [(MARKS_ENV, "1"), ("METACODES_LANG", language)]
                .map(|(name, value)| (name.to_string(), value.to_string()))
                .into_iter()
                .chain(kernel_support::bundle_tools_env())
                .collect(),
        },
        dir,
        &work,
    );
    s.wait_for("first frame", |s| s.status().contains("input"));
    say(&mut s, "start");
    s.wait_for("permission box", |s| s.status().contains("dialog"));
    s.wait_to_show("the title in its language", true, |s| has(s, title));
    std::thread::sleep(std::time::Duration::from_millis(450));
    s.send(b"y");
    s.wait_for("the first turn", |s| has(s, "first turn finished"));
    s.wait_for("the run ended", |s| s.status().contains("input"));
    say(&mut s, "again");
    s.wait_for("the second turn", |s| has(s, "second turn finished"));
    s.wait_for("the run ended", |s| s.status().contains("input"));
    s.send(CTRL_C);
    s.wait_for("exit hint", |s| s.footer().contains("Ctrl-C"));
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0);
    let saved = saved_with_chinese(&state);
    (provider.raw_bodies(), saved)
}

fn quarter_hour() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("a clock after 1970")
        .as_secs()
        / 900
}

fn chinese(text: &str) -> bool {
    text.chars().any(|c| ('\u{4e00}'..='\u{9fff}').contains(&c))
}

fn saved_with_chinese(state: &Path) -> Vec<String> {
    let mut found = Vec::new();
    let mut waiting = vec![state.join("projects")];
    let mut transcripts = 0;
    while let Some(dir) = waiting.pop() {
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                waiting.push(path);
                continue;
            }
            transcripts += usize::from(entry.file_name() == "transcript.jsonl");
            if chinese(&String::from_utf8_lossy(
                &std::fs::read(&path).expect("read"),
            )) {
                found.push(path.display().to_string());
            }
        }
    }
    assert!(transcripts > 0, "no saved conversation under {state:?}");
    found
}

fn difference(left: &[Vec<u8>], right: &[Vec<u8>]) -> Option<String> {
    if left.len() != right.len() {
        return Some(format!("{} requests and {}", left.len(), right.len()));
    }
    left.iter()
        .zip(right)
        .enumerate()
        .find(|(_, (a, b))| a != b)
        .map(|(index, (a, b))| {
            let at = a.iter().zip(b.iter()).take_while(|(x, y)| x == y).count();
            let near = |body: &[u8]| {
                let from = at.saturating_sub(80);
                String::from_utf8_lossy(&body[from..body.len().min(at + 80)]).into_owned()
            };
            format!(
                "request {} differs at byte {at}\n{}\n{}",
                index + 1,
                near(a),
                near(b)
            )
        })
}

#[test]
fn a_difference_names_the_request_and_the_place() {
    let same = vec![b"one".to_vec(), b"two and more".to_vec()];
    assert_eq!(difference(&same, &same), None);
    let leaked = vec![b"one".to_vec(), "two 需要你授权 more".as_bytes().to_vec()];
    let found = difference(&same, &leaked).expect("a difference");
    assert!(
        found.starts_with("request 2 differs at byte 4\n"),
        "{found}"
    );
    assert!(found.contains("需要你授权"), "{found}");
    assert!(difference(&same, &same[..1]).is_some());
}

#[test]
fn the_model_reads_the_same_bytes_in_every_language() {
    let fixed = Fixed::new();
    for attempt in 0..2 {
        let started = quarter_hour();
        let first = converse(&fixed, "en");
        let second = converse(&fixed, "en");
        let translated = converse(&fixed, "zh-CN");
        if quarter_hour() != started && attempt == 0 {
            continue;
        }
        assert_eq!(first.0.len(), 6);
        assert_eq!(
            difference(&first.0, &second.0),
            None,
            "two English conversations"
        );
        assert_eq!(
            difference(&first.0, &translated.0),
            None,
            "English and Chinese"
        );
        assert_eq!(first.1, Vec::<String>::new());
        assert_eq!(translated.1, Vec::<String>::new());
        return;
    }
}

#[test]
fn switching_language_mid_run_sends_the_same_bytes() {
    let fixed = Fixed::new();
    for attempt in 0..2 {
        let started = quarter_hour();
        let baseline = converse(&fixed, "en");

        let (state, dir) = fixed.fresh();
        let work = fixed.path.join("work");
        let provider = MockProvider::start(script(&work));
        let mut s = Session::start_in(
            Spawn {
                program: bin(),
                args: [
                    "--provider",
                    "anthropic",
                    "--base-url",
                    &provider.url,
                    "--model",
                    "mock-model",
                    "--api-key",
                    "test-key",
                    "--state-dir",
                    &state.display().to_string(),
                    "--no-kitty",
                    "--permission",
                    "default",
                ]
                .map(str::to_string)
                .to_vec(),
                cols: 100,
                rows: 30,
                answers: Default::default(),
                env: [(MARKS_ENV, "1"), ("METACODES_LANG", "en")]
                    .map(|(name, value)| (name.to_string(), value.to_string()))
                    .into_iter()
                    .chain(kernel_support::bundle_tools_env())
                    .collect(),
            },
            dir,
            &work,
        );
        s.wait_for("first frame", |s| s.status().contains("input"));
        say(&mut s, "start");
        s.wait_for("permission box", |s| s.status().contains("dialog"));
        s.wait_to_show("english title", true, |s| has(s, "Permission required"));
        std::thread::sleep(std::time::Duration::from_millis(450));
        s.send(b"y");
        s.wait_for("the first turn", |s| has(s, "first turn finished"));
        s.wait_for("the run ended", |s| s.status().contains("input"));

        say(&mut s, "/language zh");
        s.wait_to_show("switched to Chinese", true, |s| {
            s.footer().contains("快捷键")
        });

        say(&mut s, "again");
        s.wait_for("the second turn", |s| has(s, "second turn finished"));
        s.wait_for("the run ended", |s| s.status().contains("input"));
        s.send(CTRL_C);
        s.wait_for("exit hint", |s| s.footer().contains("Ctrl-C"));
        s.send(CTRL_C);
        assert_eq!(s.wait_exit(), 0);
        let saved = saved_with_chinese(&state);
        if quarter_hour() != started && attempt == 0 {
            continue;
        }
        let bodies = provider.raw_bodies();
        assert_eq!(bodies.len(), 6);
        assert_eq!(
            difference(&baseline.0, &bodies),
            None,
            "English vs mid-run switch to Chinese"
        );
        assert_eq!(saved, Vec::<String>::new());
        return;
    }
}

#[cfg(target_os = "macos")]
#[test]
fn unsupported_proxy_shows_one_sanitized_notice_in_english_and_chinese_only_when_used() {
    let fixed = Fixed::new();
    let cases = [
        (
            "en",
            "Unsupported socks5 proxy; connecting directly for this session.",
        ),
        ("zh-CN", "不支持 socks5 代理，这次直接连接。"),
    ];

    for (language, expected_notice) in cases {
        let (state, dir) = fixed.fresh();
        let work = fixed.path.join("work");
        let provider = MockProvider::start(vec![
            Step::Text("first turn finished".into()),
            Step::Text("second turn finished".into()),
        ]);
        let target_url = provider.url.replace("127.0.0.1", "127.1");
        let mut s = Session::start_in(
            Spawn {
                program: bin(),
                args: [
                    "--provider",
                    "anthropic",
                    "--base-url",
                    &target_url,
                    "--model",
                    "mock-model",
                    "--api-key",
                    "test-key",
                    "--state-dir",
                    &state.display().to_string(),
                    "--no-kitty",
                ]
                .map(str::to_string)
                .to_vec(),
                cols: 100,
                rows: 30,
                answers: Default::default(),
                env: [
                    (MARKS_ENV, "1"),
                    ("METACODES_LANG", language),
                    (
                        "HTTP_PROXY",
                        "socks5://proxyuser:proxysecret@proxy.example.com:1080",
                    ),
                ]
                .map(|(name, value)| (name.to_string(), value.to_string()))
                .into_iter()
                .chain(kernel_support::bundle_tools_env())
                .collect(),
            },
            dir,
            &work,
        );

        s.wait_for("first frame", |s| s.status().contains("input"));
        assert!(
            !has(&s, "socks5") && !has(&s, expected_notice),
            "idle session before any request must not warn ({language}): {:?}",
            s.lines()
        );

        say(&mut s, "first");
        s.wait_for("first turn", |s| has(s, "first turn finished"));
        s.wait_for("first turn idle", |s| s.status().contains("input"));
        assert!(
            has(&s, expected_notice),
            "missing proxy notice ({language}): {:?}",
            s.lines()
        );

        say(&mut s, "second");
        s.wait_for("second turn", |s| has(s, "second turn finished"));
        s.wait_for("second turn idle", |s| s.status().contains("input"));

        let joined_lines = s.lines().join("\n");
        let notice_count = joined_lines.matches(expected_notice).count();
        assert_eq!(
            notice_count, 1,
            "notice must appear once across multiple turns ({language}):\n{joined_lines}"
        );
        let raw_output = String::from_utf8_lossy(&s.raw);
        for forbidden in [
            "proxyuser",
            "proxysecret",
            "proxy.example.com",
            "1080",
            "warning: Unsupported",
        ] {
            assert!(
                !joined_lines.contains(forbidden) && !raw_output.contains(forbidden),
                "leaked or raw-stderr text {forbidden:?} in {language}"
            );
        }

        s.send(CTRL_C);
        s.wait_for("exit hint", |s| s.footer().contains("Ctrl-C"));
        s.send(CTRL_C);
        assert_eq!(s.wait_exit(), 0);
    }

    for extra_env in [
        vec![
            (
                "HTTP_PROXY",
                "socks5://proxyuser:proxysecret@proxy.example.com:1080",
            ),
            ("NO_PROXY", "127.1"),
        ],
        vec![(
            "HTTPS_PROXY",
            "socks5://proxyuser:proxysecret@proxy.example.com:1080",
        )],
    ] {
        let (state, dir) = fixed.fresh();
        let work = fixed.path.join("work");
        let provider = MockProvider::start(vec![Step::Text("bypass turn finished".into())]);
        let target_url = provider.url.replace("127.0.0.1", "127.1");
        let mut env: Vec<(String, String)> = [(MARKS_ENV, "1"), ("METACODES_LANG", "en")]
            .into_iter()
            .chain(extra_env)
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .chain(kernel_support::bundle_tools_env())
            .collect();
        env.shrink_to_fit();
        let mut s = Session::start_in(
            Spawn {
                program: bin(),
                args: [
                    "--provider",
                    "anthropic",
                    "--base-url",
                    &target_url,
                    "--model",
                    "mock-model",
                    "--api-key",
                    "test-key",
                    "--state-dir",
                    &state.display().to_string(),
                    "--no-kitty",
                ]
                .map(str::to_string)
                .to_vec(),
                cols: 100,
                rows: 30,
                answers: Default::default(),
                env,
            },
            dir,
            &work,
        );
        s.wait_for("first frame", |s| s.status().contains("input"));
        say(&mut s, "check");
        s.wait_for("bypass turn", |s| has(s, "bypass turn finished"));
        s.wait_for("bypass idle", |s| s.status().contains("input"));
        assert!(
            !has(&s, "socks5") && !has(&s, "Unsupported"),
            "unexpected proxy notice when bypassed or unused: {:?}",
            s.lines()
        );
        s.send(CTRL_C);
        s.wait_for("exit hint", |s| s.footer().contains("Ctrl-C"));
        s.send(CTRL_C);
        assert_eq!(s.wait_exit(), 0);
    }
}
