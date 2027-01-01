#![cfg(feature = "kernel")]

mod common;
mod kernel_support;

use std::io::Seek;
use std::io::SeekFrom;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::process::Command;
use std::process::Output;
use std::process::Stdio;
use std::time::Duration;

use common::CTRL_C;
use common::ENTER;
use common::MARKS_ENV;
use common::Session;
use common::Spawn;
use kernel_support::MockProvider;
use kernel_support::Step;

const ESC: &[u8] = b"\x1b";
const LIST: &str = "Resume a session";
const STILL_HERE: &str = "You are still in the session you had open.";
const TRANSCRIPT: &str = include_str!("../../../../packages/coding/src/core/transcript.zig");

fn over_the_limit() -> u64 {
    let product = TRANSCRIPT
        .lines()
        .find_map(|line| line.strip_prefix("const MAX_TRANSCRIPT_BYTES: usize = "))
        .and_then(|rest| rest.strip_suffix(';'))
        .expect("the engine's limit");
    product
        .split('*')
        .map(|factor| factor.trim().parse::<u64>().expect("a number"))
        .product::<u64>()
        + 1024 * 1024
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Break {
    Damaged,
    TooLarge,
    Newer,
    #[cfg(unix)]
    Unreadable,
}

impl Break {
    fn all() -> Vec<Self> {
        let mut all = vec![Self::Damaged, Self::TooLarge, Self::Newer];
        #[cfg(unix)]
        if unsafe { libc::geteuid() } != 0 {
            all.push(Self::Unreadable);
        }
        all
    }

    fn told(self) -> &'static [&'static str] {
        match self {
            Self::Damaged => &["its saved file is damaged ("],
            Self::TooLarge => &["it is larger than metacodes can load ("],
            Self::Newer => &["it was saved by a newer version; update metacodes to open it ("],
            #[cfg(unix)]
            Self::Unreadable => &[
                "its saved files could not be opened; check that you may read and write them (",
                "no permission to read ",
            ],
        }
    }

    fn told_after(self, start: &str, shown: &str) -> bool {
        self.told()
            .iter()
            .any(|told| shown.contains(&format!("{start}{told}")))
    }

    fn does(self, session: &Path) {
        let transcript = session.join("transcript.jsonl");
        let opened = || {
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .open(&transcript)
                .expect("open the transcript");
            file.seek(SeekFrom::End(0)).expect("go to the end");
            file
        };
        match self {
            Self::Damaged => opened()
                .write_all(b"{\"role\":\"user\",\"content\"\n")
                .expect("damage the transcript"),
            Self::TooLarge => opened()
                .set_len(over_the_limit())
                .expect("grow the transcript"),
            Self::Newer => {
                let meta = session.join("meta.json");
                let text = std::fs::read_to_string(&meta).expect("read meta");
                assert!(text.contains("\"format_version\":1"), "{text}");
                let newer = text.replace("\"format_version\":1", "\"format_version\":2");
                std::fs::write(&meta, newer).expect("write meta");
            }
            #[cfg(unix)]
            Self::Unreadable => {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&transcript, std::fs::Permissions::from_mode(0o000))
                    .expect("close the transcript");
            }
        }
    }
}

struct World {
    root: tempfile::TempDir,
    provider: MockProvider,
}

impl World {
    fn with_a_saved_session(answers: &[&str]) -> Self {
        let root = tempfile::tempdir().expect("root");
        for name in ["state", "work", "home"] {
            std::fs::create_dir_all(root.path().join(name)).expect("mkdir");
        }
        let script = std::iter::once("saved answer")
            .chain(answers.iter().copied())
            .map(|answer| Step::Text(answer.into()))
            .collect();
        let world = Self {
            root,
            provider: MockProvider::start(script),
        };
        let saved = world.piped(&[], b"saved question\n");
        assert!(saved.status.success(), "{saved:?}");
        assert_eq!(world.asked(), 1);
        world
    }

    fn path(&self, name: &str) -> PathBuf {
        self.root.path().canonicalize().expect("root").join(name)
    }

    fn args(&self) -> Vec<String> {
        [
            "--provider",
            "anthropic",
            "--base-url",
            &self.provider.url,
            "--model",
            "mock-model",
            "--api-key",
            "test-key",
            "--state-dir",
            &self.path("state").display().to_string(),
        ]
        .map(str::to_string)
        .to_vec()
    }

    fn spawn(&self, extra: &[&str], term: &str) -> Session {
        let mut args = self.args();
        args.extend(["--no-kitty", "--permission", "bypass"].map(str::to_string));
        args.extend(extra.iter().map(|a| a.to_string()));
        let spec = Spawn {
            program: common::bin(),
            args,
            cols: 100,
            rows: 30,
            answers: Default::default(),
            env: [(MARKS_ENV.to_string(), "1".to_string())]
                .into_iter()
                .chain([("TERM".to_string(), term.to_string())])
                .chain(kernel_support::bundle_tools_env())
                .collect(),
        };
        let mut s = Session::start_in(spec, tempfile::tempdir().expect("home"), &self.path("work"));
        s.limit = Duration::from_secs(60);
        s
    }

    fn tui(&self, extra: &[&str]) -> Session {
        self.spawn(extra, "xterm-256color")
    }

    fn piped(&self, extra: &[&str], stdin: &[u8]) -> Output {
        let mut child = Command::new(common::bin())
            .args(self.args())
            .args(extra)
            .env_clear()
            .env("HOME", self.path("home"))
            .env("TERM", "xterm-256color")
            .envs(kernel_support::bundle_tools_env())
            .envs(windows_env())
            .current_dir(self.path("work"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn");
        let mut input = child.stdin.take().expect("stdin");
        let _ = input.write_all(stdin);
        drop(input);
        child.wait_with_output().expect("run")
    }

    fn session(&self) -> PathBuf {
        let mut pending = vec![self.path("state")];
        let mut found = Vec::new();
        while let Some(dir) = pending.pop() {
            if dir.join("transcript.jsonl").is_file() {
                found.push(dir);
                continue;
            }
            for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
                if entry.path().is_dir() {
                    pending.push(entry.path());
                }
            }
        }
        assert_eq!(found.len(), 1, "{found:?}");
        found.remove(0)
    }

    fn asked(&self) -> usize {
        self.provider.bodies().len()
    }

    fn last_asked(&self) -> Vec<String> {
        kernel_support::user_texts(self.provider.bodies().last().expect("a request"))
    }
}

fn windows_env() -> Vec<(String, String)> {
    ["SystemRoot", "windir", "TEMP", "TMP", "ComSpec", "PATHEXT"]
        .into_iter()
        .filter(|_| cfg!(windows))
        .filter_map(|name| Some((name.to_string(), std::env::var(name).ok()?)))
        .collect()
}

fn flat(s: &Session) -> String {
    s.lines()
        .join(" ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn has(s: &Session, needle: &str) -> bool {
    flat(s).contains(needle)
}

#[track_caller]
fn until(s: &mut Session, needle: &str) {
    let shown = s.try_wait_for(Duration::from_secs(10), |s| has(s, needle));
    assert!(shown, "{needle:?} not shown\n{}", s.dump());
}

#[track_caller]
fn until_told(s: &mut Session, broken: Break) {
    let start = "Could not open 'saved question': ";
    let shown = s.try_wait_for(Duration::from_secs(10), |s| {
        broken.told_after(start, &flat(s))
    });
    assert!(shown, "{broken:?} not told\n{}", s.dump());
}

fn say(s: &mut Session, text: &str) {
    s.send(text.as_bytes());
    s.wait_for("the draft", |s| s.draft_lines().concat().ends_with(text));
    s.settle(Duration::from_millis(150));
    s.send(ENTER);
}

fn turn(s: &mut Session, question: &str, answer: &str) {
    say(s, question);
    until(s, &format!("⏺ {answer}"));
    s.wait_for("the run ended", |s| s.status().contains("input"));
}

fn quit(s: &mut Session) {
    s.send(CTRL_C);
    s.settle(Duration::from_millis(150));
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
}

fn choose(s: &mut Session) {
    until(s, LIST);
    until(s, "saved question");
    s.settle(Duration::from_millis(200));
    s.send(ENTER);
}

#[track_caller]
fn only_a_chosen_new_session_takes_messages(world: &World, s: &mut Session) {
    let context = |s: &Session| s.dump();
    assert!(has(s, LIST), "{}", context(s));
    s.send(b"zzz");
    s.settle(Duration::from_millis(300));
    s.send(ENTER);
    s.settle(Duration::from_millis(500));
    assert_eq!(world.asked(), 1, "{}", context(s));
    assert!(has(s, LIST), "{}", context(s));
    s.send(ESC);
    s.settle(Duration::from_millis(300));
    assert!(has(s, LIST), "{}", context(s));
    s.send(ESC);
    until(s, "Started a new session.");
    assert!(!has(s, LIST), "{}", context(s));
    turn(s, "fresh question", "fresh answer");
    assert_eq!(world.asked(), 2, "{}", context(s));
    let asked = world.last_asked();
    assert!(asked.iter().any(|t| t == "fresh question"), "{asked:#?}");
    assert!(!asked.iter().any(|t| t.contains("saved")), "{asked:#?}");
    quit(s);
}

#[test]
fn a_session_named_at_startup_that_does_not_open_leads_to_the_list_with_the_reason() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    for broken in Break::all() {
        let world = World::with_a_saved_session(&["fresh answer"]);
        broken.does(&world.session());
        let mut s = world.tui(&["--resume", "saved question"]);
        until_told(&mut s, broken);
        only_a_chosen_new_session_takes_messages(&world, &mut s);
    }
}

#[test]
fn a_title_that_no_session_has_leads_to_the_list_with_the_reason() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    let world = World::with_a_saved_session(&["fresh answer"]);
    let mut s = world.tui(&["--resume", "no such title"]);
    until(
        &mut s,
        "Could not open 'no such title': no session matching 'no such title' (1 sessions in this directory).",
    );
    until(&mut s, "saved question");
    only_a_chosen_new_session_takes_messages(&world, &mut s);
}

#[test]
fn a_session_chosen_at_startup_that_does_not_open_brings_the_list_back_with_the_reason() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    for broken in Break::all().into_iter().filter(|b| *b != Break::Newer) {
        let world = World::with_a_saved_session(&["fresh answer"]);
        broken.does(&world.session());
        let mut s = world.tui(&["--resume"]);
        choose(&mut s);
        until_told(&mut s, broken);
        only_a_chosen_new_session_takes_messages(&world, &mut s);
    }
    let world = World::with_a_saved_session(&["fresh answer"]);
    let mut s = world.tui(&["--resume"]);
    until(&mut s, "saved question");
    std::fs::remove_dir_all(world.session()).expect("remove the session");
    choose(&mut s);
    until(
        &mut s,
        "Could not open 'saved question': session not found, or it cannot be read; check permissions.",
    );
    assert!(!has(&s, "no saved session"), "{}", s.dump());
    only_a_chosen_new_session_takes_messages(&world, &mut s);
}

#[test]
fn a_resume_that_fails_during_a_session_says_so_and_the_session_goes_on() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    for broken in Break::all().into_iter().filter(|b| *b != Break::Newer) {
        let world = World::with_a_saved_session(&["open answer", "next answer"]);
        broken.does(&world.session());
        let mut s = world.tui(&[]);
        s.wait_for("first frame", |s| s.first_frame_at.is_some());
        turn(&mut s, "open question", "open answer");
        say(&mut s, "/resume saved question");
        choose(&mut s);
        until_told(&mut s, broken);
        until(&mut s, STILL_HERE);
        assert!(!has(&s, LIST), "{}", s.dump());
        turn(&mut s, "next question", "next answer");
        assert_eq!(world.asked(), 3, "{}", s.dump());
        let asked = world.last_asked();
        for text in ["open question", "open answer", "next question"] {
            assert!(asked.iter().any(|t| t.contains(text)), "{asked:#?}");
        }
        assert!(!asked.iter().any(|t| t.contains("saved")), "{asked:#?}");
        quit(&mut s);
    }
}

#[test]
fn without_a_full_screen_a_session_that_does_not_open_ends_the_command_and_nothing_is_sent() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    for broken in Break::all() {
        let world = World::with_a_saved_session(&["never"]);
        broken.does(&world.session());
        for extra in [&["--resume", "saved question"][..], &["--resume"][..]] {
            let out = world.piped(extra, b"meant for the saved session\n");
            let stderr = String::from_utf8_lossy(&out.stderr);
            assert_eq!(out.status.code(), Some(1), "{broken:?} {extra:?} {stderr}");
            assert!(
                broken.told_after("error: cannot resume session 'saved question': ", &stderr),
                "{broken:?} {extra:?} {stderr}"
            );
            assert_eq!(world.asked(), 1, "{broken:?} {extra:?}");
        }
    }
}

#[test]
fn a_dumb_terminal_ends_the_command_when_the_named_session_does_not_open() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    let world = World::with_a_saved_session(&["never"]);
    Break::Damaged.does(&world.session());
    let mut s = world.spawn(&["--resume", "saved question"], "dumb");
    s.try_send(b"meant for the saved session\r");
    assert_eq!(s.wait_exit(), 1, "{}", s.dump());
    assert!(
        has(
            &s,
            "error: cannot resume session 'saved question': its saved file is damaged ("
        ),
        "{}",
        s.dump()
    );
    assert_eq!(world.asked(), 1);
}
