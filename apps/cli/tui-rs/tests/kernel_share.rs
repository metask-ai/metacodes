#![cfg(feature = "kernel")]

mod common;
mod kernel_support;

use std::io::BufRead;
use std::io::BufReader;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::process::Child;
use std::process::ChildStdin;
use std::process::Command;
use std::process::Stdio;
use std::sync::mpsc;
use std::time::Duration;
use std::time::Instant;

use common::CTRL_C;
use common::ENTER;
use common::MARKS_ENV;
use common::PLACEHOLDER;
use common::Session;
use common::Spawn;
use kernel_support::Gate;
use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::Event;
use metacodes_tui::app::attach;
use metacodes_tui::app::attach::Act;
use metacodes_tui::app::attach::Answer;
use metacodes_tui::app::attach::HandedOver;
use metacodes_tui::app::share_text::COPY_KEPT;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::GoalCall;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::kernel::share::Confirmed;
use metacodes_tui::kernel::share::ContentId;
use metacodes_tui::kernel::share::Exit;
use metacodes_tui::kernel::share::Job;
use metacodes_tui::kernel::share::JobId;
use metacodes_tui::kernel::share::JobResult;
use metacodes_tui::kernel::share::Prepared;
use metacodes_tui::kernel::share_steps::ExitClock;
use metacodes_tui::term::console_log;
use serde_json::Value;
use serde_json::json;

const PEER_ENV: &str = "METACODES_SESSION_PEER";
const LONG: Duration = Duration::from_secs(90);
const PEER_REPLY: Duration = Duration::from_secs(20);
const BUSY: u64 = 3;
const HANDING_OVER: u64 = 37;

fn skipped() -> bool {
    kernel_support::skip_below_abi_revision(38)
}

struct World {
    root: tempfile::TempDir,
    provider: MockProvider,
}

impl World {
    fn new(script: Vec<Step>) -> Self {
        let root = tempfile::tempdir().expect("root");
        for name in ["state", "sessions", "work", "home"] {
            std::fs::create_dir_all(root.path().join(name)).expect("mkdir");
        }
        Self {
            root,
            provider: MockProvider::start(script),
        }
    }

    fn path(&self, name: &str) -> PathBuf {
        metacodes_tui::kernel::real_path(self.root.path())
            .expect("root")
            .join(name)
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
            "--sessions-dir",
            &self.path("sessions").display().to_string(),
        ]
        .map(str::to_string)
        .to_vec()
    }

    fn tui(&self, extra: &[&str]) -> Session {
        self.tui_with(extra, &[])
    }

    fn tui_with(&self, extra: &[&str], env: &[(&str, &str)]) -> Session {
        let mut args = self.args();
        args.extend(["--no-kitty", "--permission", "bypass"].map(str::to_string));
        args.extend(extra.iter().map(|a| a.to_string()));
        let spec = Spawn {
            program: common::bin(),
            args,
            cols: 130,
            rows: 32,
            answers: Default::default(),
            env: [
                (MARKS_ENV.to_string(), "1".to_string()),
                ("TERM_PROGRAM".to_string(), "vscode".to_string()),
            ]
            .into_iter()
            .chain(kernel_support::bundle_tools_env())
            .chain(env.iter().map(|(k, v)| (k.to_string(), v.to_string())))
            .collect(),
        };
        let home = tempfile::tempdir().expect("home");
        let mut s = Session::start_in(spec, home, &self.path("work"));
        s.limit = LONG;
        s.wait_for("first frame", |s| s.first_frame_at.is_some());
        s
    }

    fn piped(&self, extra: &[&str], stdin: &[u8]) -> std::process::Output {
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

    fn session_dirs(&self) -> Vec<PathBuf> {
        let mut found: Vec<PathBuf> = std::fs::read_dir(self.path("sessions").join("projects"))
            .into_iter()
            .flatten()
            .flatten()
            .flat_map(|project| std::fs::read_dir(project.path()).into_iter().flatten())
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| path.join("transcript.jsonl").is_file())
            .collect();
        found.sort();
        found
    }

    fn only_session(&self) -> PathBuf {
        let dirs = self.session_dirs();
        assert_eq!(dirs.len(), 1, "{dirs:?}");
        dirs[0].clone()
    }

    fn session_once_saved(&self) -> PathBuf {
        let limit = Instant::now() + Duration::from_secs(10);
        while self.session_dirs().len() != 1 && Instant::now() < limit {
            std::thread::sleep(Duration::from_millis(20));
        }
        self.only_session()
    }

    fn peer(&self, product: &str) -> Peer {
        Peer::start(self, product)
    }

    fn asked(&self) -> Vec<String> {
        let bodies = self.provider.bodies();
        kernel_support::user_texts(bodies.last().expect("a request"))
    }
}

fn windows_env() -> Vec<(String, String)> {
    ["SystemRoot", "windir", "TEMP", "TMP", "ComSpec", "PATHEXT"]
        .into_iter()
        .filter(|_| cfg!(windows))
        .filter_map(|name| Some((name.to_string(), std::env::var(name).ok()?)))
        .collect()
}

fn id_of(session: &Path) -> String {
    session
        .file_name()
        .expect("session id")
        .to_string_lossy()
        .into_owned()
}

struct Peer {
    child: Child,
    input: ChildStdin,
    replies: mpsc::Receiver<Value>,
    pid: i64,
    roots: Value,
    work: String,
    home: String,
    base_url: String,
}

impl Peer {
    fn start(world: &World, product: &str) -> Self {
        let program = std::env::var_os(PEER_ENV).unwrap_or_else(|| {
            panic!("{PEER_ENV} names session_peer (zig build session-peer --prefix <dir>)")
        });
        let mut child = Command::new(program)
            .env_clear()
            .env("HOME", world.path("home"))
            .envs(kernel_support::bundle_tools_env())
            .envs(windows_env())
            .current_dir(world.path("work"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("session_peer");
        let input = child.stdin.take().expect("stdin");
        let output = BufReader::new(child.stdout.take().expect("stdout"));
        let (tx, replies) = mpsc::channel();
        std::thread::spawn(move || {
            for line in output.lines().map_while(Result::ok) {
                let reply = serde_json::from_str(&line).expect("a peer reply is json");
                if tx.send(reply).is_err() {
                    return;
                }
            }
        });
        let ready = replies.recv_timeout(PEER_REPLY).expect("peer is ready");
        Self {
            child,
            input,
            replies,
            pid: ready["ready"]["pid"].as_i64().expect("pid"),
            roots: json!({
                "state_dir": world.path("state"),
                "sessions_dir": world.path("sessions"),
                "product": product,
            }),
            work: world.path("work").display().to_string(),
            home: world.path("home").display().to_string(),
            base_url: world.provider.url.clone(),
        }
    }

    fn tell(&mut self, command: Value) -> Value {
        writeln!(self.input, "{command}").expect("tell the peer");
        self.input.flush().expect("flush");
        self.replies
            .recv_timeout(PEER_REPLY)
            .unwrap_or_else(|_| panic!("no reply to {command}"))
    }

    #[track_caller]
    fn does(&mut self, command: Value, expected: &str) -> Value {
        let reply = self.tell(command.clone());
        assert!(!reply[expected].is_null(), "{command}: {reply}");
        reply[expected].clone()
    }

    fn look(&mut self) {
        let roots = self.roots.clone();
        self.does(json!({ "look": roots }), "looking");
    }

    fn try_open(&mut self, id: &str) -> Value {
        self.tell(json!({ "open": {
            "roots": self.roots,
            "workspace": self.work,
            "home": self.home,
            "base_url": self.base_url,
            "session": { "saved": id },
        }}))
    }

    #[track_caller]
    fn open(&mut self, id: &str) {
        let reply = self.try_open(id);
        assert!(!reply["opened"].is_null(), "{reply}");
    }

    fn call(&mut self, call: &str, request: Value) -> (u64, Value) {
        let answered = self.does(
            json!({ "shared": { "call": call, "request": request.to_string() } }),
            "answered",
        );
        answer_of(&answered)
    }

    fn handoff(&mut self, request: Value) -> (u64, Value) {
        let answered = self.does(
            json!({ "handoff": { "request": request.to_string() } }),
            "answered",
        );
        answer_of(&answered)
    }

    fn becomes_ready_to_hand_over(&mut self) {
        let (status, _) = self.handoff(json!({ "action": "poll", "host_wakeups": 0 }));
        assert_eq!(status, 0);
    }

    fn seen(&mut self, id: &str) -> Value {
        let (status, json) = self.call(
            "session_occupancy",
            json!({ "cwd": self.work, "session_ids": [id] }),
        );
        assert_eq!(status, 0, "{json}");
        json["sessions"][0].clone()
    }

    fn ask(&mut self, id: &str) -> (u64, Value) {
        self.call(
            "request_handoff",
            json!({ "cwd": self.work, "session_id": id, "action": "request" }),
        )
    }

    fn wait_seen(&mut self, id: &str, what: &str, wanted: impl Fn(&Value) -> bool) -> Value {
        let until = Instant::now() + Duration::from_secs(8);
        loop {
            let seen = self.seen(id);
            if wanted(&seen) {
                return seen;
            }
            assert!(Instant::now() < until, "{what}: {seen}");
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn runs(&mut self, text: &str) {
        self.does(json!({ "run": { "text": text } }), "started");
        let settled = self.does(json!({ "settle": {} }), "settled");
        assert_eq!(settled["status"], 0, "{settled}");
    }

    fn close(&mut self) {
        self.does(json!({ "close": {} }), "closed");
    }

    fn takes(&mut self, s: &mut Session, id: &str) {
        let (status, answer) = self.ask(id);
        assert_eq!(
            (status, &answer["outcome"]),
            (0, &json!("requested")),
            "{answer}\n{}",
            s.dump()
        );
        self.wait_seen(id, "the session is let go", |seen| {
            seen["occupancy"]["state"] == "free"
        });
        self.open(id);
        self.becomes_ready_to_hand_over();
    }
}

fn answer_of(answered: &Value) -> (u64, Value) {
    let json = answered["json"].as_str().unwrap_or_default();
    (
        answered["status"].as_u64().expect("status"),
        serde_json::from_str(json).unwrap_or(Value::Null),
    )
}

impl Drop for Peer {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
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
    within(s, Duration::from_secs(8), needle);
}

#[track_caller]
fn within(s: &mut Session, limit: Duration, needle: &str) {
    let shown = s.try_wait_for(limit, |s| has(s, needle));
    assert!(shown, "{needle:?} not shown\n{}", s.dump());
}

fn say(s: &mut Session, text: &str) {
    s.send(text.as_bytes());
    s.wait_for("the draft", |s| s.draft_lines().concat().ends_with(text));
    s.settle(Duration::from_millis(250));
    s.send(ENTER);
}

fn turn(s: &mut Session, question: &str, answer: &str) {
    say(s, question);
    until(s, &format!("⏺ {answer}"));
    s.wait_for("the run ended", |s| s.status().contains("input"));
}

fn resume_first(s: &mut Session) {
    say(s, "/resume");
    until(s, "enter resume");
    s.settle(Duration::from_millis(200));
    s.send(ENTER);
}

fn card_key(s: &mut Session, key: &[u8]) {
    s.settle(Duration::from_millis(600));
    s.send(key);
}

fn quit(s: &mut Session) {
    say(s, "/exit");
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
}

fn stop_the_reply_and_quit(s: &mut Session) {
    s.wait_for("the reply runs", |s| s.status().contains("generating"));
    s.send(if cfg!(windows) { b"\x1b" } else { CTRL_C });
    s.wait_for("the run ended", |s| s.status().contains("input"));
    if cfg!(windows) {
        return quit(s);
    }
    s.send(CTRL_C);
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
}

fn text(answer: &str) -> Step {
    Step::Text(answer.into())
}

const OTHER_WINDOW: &str = "In use in another MetaCodes window";

#[test]
fn a_session_open_in_another_window_is_marked_and_read_only() {
    if skipped() {
        return;
    }
    let world = World::new(vec![text("first answer")]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    let mut b = world.tui(&[]);
    say(&mut b, "/resume");
    until(&mut b, "○ open in another MetaCodes window");
    b.send(ENTER);
    until(&mut b, OTHER_WINDOW);
    until(&mut b, "❯ first question");
    until(&mut b, "⏺ first answer");
    card_key(&mut b, b"x");
    until(&mut b, "Read-only: in use in another MetaCodes window.");
    assert_eq!(world.provider.bodies().len(), 1);
}

#[test]
fn a_session_goes_to_the_other_window_and_back_and_keeps_every_turn_and_the_draft() {
    if skipped() {
        return;
    }
    let world = World::new(vec![
        text("first answer"),
        text("second answer"),
        text("third answer"),
    ]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    a.send(b"third question");
    a.wait_for("the draft", |s| {
        s.draft_lines().concat() == "third question"
    });

    let mut b = world.tui(&[]);
    resume_first(&mut b);
    until(&mut b, OTHER_WINDOW);
    card_key(&mut b, b"c");
    until(&mut b, "Continued here. The other window is now read-only.");
    until(&mut a, "Continued in another MetaCodes window");
    until(&mut a, "Draft kept: \"third question\"");
    turn(&mut b, "second question", "second answer");

    until(&mut a, "⏺ second answer");
    card_key(&mut a, b"c");
    until(&mut a, "Continued here. The other window is now read-only.");
    a.wait_for("the draft is back", |s| {
        s.draft_lines().concat() == "third question"
    });
    until(&mut b, "Continued in another MetaCodes window");
    a.settle(Duration::from_millis(200));
    a.send(ENTER);
    until(&mut a, "⏺ third answer");
    let asked = world.asked();
    for wanted in [
        "first question",
        "first answer",
        "second question",
        "second answer",
        "third question",
    ] {
        assert!(asked.iter().any(|t| t.contains(wanted)), "{asked:#?}");
    }
    until(&mut b, "⏺ third answer");
    assert_eq!(world.session_dirs().len(), 1);
}

#[test]
fn a_running_session_is_not_taken_and_the_next_owner_can_run_at_once() {
    if skipped() {
        return;
    }
    let (first, second) = (Gate::new(), Gate::new());
    let world = World::new(vec![
        text("first answer"),
        Step::Gated(first.clone(), Box::new(text("second answer"))),
        Step::Gated(second.clone(), Box::new(text("third answer"))),
    ]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    let mut b = world.tui(&[]);
    resume_first(&mut b);
    until(&mut b, OTHER_WINDOW);

    say(&mut a, "second question");
    first.wait_arrived();
    until(&mut b, "Running in another MetaCodes window");
    until(&mut b, "You can continue here when the run finishes.");
    card_key(&mut b, b"c");
    b.settle(Duration::from_secs(2));
    assert!(
        has(&b, "Running in another MetaCodes window"),
        "{}",
        b.dump()
    );
    assert!(!has(&b, "Asking"), "{}", b.dump());
    first.open();
    until(&mut a, "⏺ second answer");
    within(&mut b, Duration::from_secs(4), "Press c to continue here");
    card_key(&mut b, b"c");
    until(&mut b, "Continued here.");

    say(&mut b, "third question");
    second.wait_arrived();
    until(&mut a, "Running in another MetaCodes window");
    assert!(!has(&a, "cannot hand over"), "{}", a.dump());
    second.open();
    until(&mut b, "⏺ third answer");
    until(&mut a, "⏺ third answer");
}

#[test]
fn a_killed_holder_gives_the_box_back_within_five_seconds() {
    if skipped() {
        return;
    }
    let world = World::new(vec![text("first answer"), text("second answer")]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    let mut b = world.tui(&[]);
    resume_first(&mut b);
    until(&mut b, OTHER_WINDOW);
    a.kill_hard();
    within(&mut b, Duration::from_secs(5), "You can continue here.");
    turn(&mut b, "second question", "second answer");
    assert!(world.asked().iter().any(|t| t.contains("first question")));
}

#[test]
fn a_holder_that_does_not_answer_keeps_the_session() {
    if skipped() {
        return;
    }
    let world = World::new(vec![text("first answer")]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    quit(&mut a);
    let id = id_of(&world.only_session());
    let mut peer = world.peer("metawork");
    peer.open(&id);
    peer.becomes_ready_to_hand_over();
    let mut b = world.tui(&["--resume", "first question"]);
    until(&mut b, "In use in MetaWork");
    card_key(&mut b, b"c");
    until(&mut b, "Asking MetaWork to release this session");
    within(
        &mut b,
        Duration::from_secs(13),
        &format!("MetaWork did not respond (pid {}).", peer.pid),
    );
    let report = peer.does(json!({ "report": {} }), "report");
    assert_eq!(report["phase"], "idle");
    let mut looker = world.peer("other");
    looker.look();
    let seen = looker.seen(&id);
    assert_eq!(seen["occupancy"]["state"], "held", "{seen}");
    assert!(seen["handoff_request"].is_null(), "{seen}");
}

#[test]
fn a_stopped_window_did_not_let_go_when_it_continues() {
    if skipped() {
        return;
    }
    let world = World::new(vec![text("first answer"), text("second answer")]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    let mut b = world.tui(&[]);
    resume_first(&mut b);
    until(&mut b, OTHER_WINDOW);
    a.pause();
    card_key(&mut b, b"c");
    within(&mut b, Duration::from_secs(13), "did not respond (pid");
    a.unpause();
    a.settle(Duration::from_millis(1500));
    assert!(!has(&a, "Read-only here"), "{}", a.dump());
    turn(&mut a, "second question", "second answer");
}

fn read_beside_a_writer(path: &Path) -> String {
    let until = Instant::now() + Duration::from_secs(2);
    loop {
        match std::fs::read_to_string(path) {
            Ok(text) => return text,
            Err(why) if Instant::now() >= until => panic!("{}: {why}", path.display()),
            Err(_) => std::thread::sleep(Duration::from_millis(20)),
        }
    }
}

fn goal_of(session: &Path) -> Value {
    let text = read_beside_a_writer(&session.join("goal.json"));
    serde_json::from_str(&text).expect("goal json")
}

fn anchor_of(session: &Path) -> String {
    read_beside_a_writer(&session.join("goal.anchor"))
        .trim()
        .to_string()
}

fn transcript_of(session: &Path) -> String {
    read_beside_a_writer(&session.join("transcript.jsonl"))
}

fn on_disk(peer: &mut Peer, id: &str) -> String {
    let (status, page) = peer.call(
        "read_messages",
        json!({ "cwd": peer.work.clone(), "session_id": id, "offset": 0, "limit": 1 }),
    );
    assert_eq!(status, 0, "{page}");
    page["content_id"].as_str().expect("content_id").to_string()
}

const GOAL_PAUSED: &str = "Goal paused: this session may have been continued elsewhere.";

#[test]
fn a_goal_is_paused_after_another_application_continued_the_session() {
    if skipped() {
        return;
    }
    let world = World::new(vec![
        text("first answer"),
        text("peer answer"),
        text("last answer"),
    ]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    let session = world.session_once_saved();
    let id = id_of(&session);
    let mut peer = world.peer("metawork");
    peer.look();
    peer.wait_seen(&id, "supported", |seen| {
        seen["occupancy"]["handoff"] == "supported"
    });
    say(&mut a, "/goal set ship it");
    until(&mut a, "Goal set.");
    peer.takes(&mut a, &id);
    assert_eq!(goal_of(&session)["objective"], "ship it");
    assert_eq!(goal_of(&session)["status"], "active");
    assert_eq!(anchor_of(&session), on_disk(&mut peer, &id));
    until(&mut a, "Continued in MetaWork");
    peer.runs("peer question");
    until(&mut a, "⏺ peer answer");
    peer.close();
    until(&mut a, "You can continue here.");
    turn(&mut a, "last question", "last answer");
    until(&mut a, GOAL_PAUSED);
    assert_eq!(goal_of(&session)["status"], "paused");
    say(&mut a, "/goal resume");
    let resumed = a.try_wait_for(Duration::from_secs(8), |_| {
        goal_of(&session)["status"] == "active"
    });
    assert!(resumed, "{}\n{}", goal_of(&session), a.dump());
}

#[test]
fn a_goal_that_cannot_be_written_keeps_the_session_and_the_request_is_declined() {
    if skipped() {
        return;
    }
    let world = World::new(vec![text("first answer")]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    say(&mut a, "/goal set ship it");
    until(&mut a, "Goal set.");
    let session = world.session_once_saved();
    let id = id_of(&session);
    std::fs::remove_file(session.join("goal.json")).expect("remove");
    std::fs::create_dir(session.join("goal.json")).expect("block the file");
    std::fs::write(session.join("goal.json").join("x"), "x").expect("fill");
    let mut peer = world.peer("metawork");
    peer.look();
    let (status, answer) = peer.ask(&id);
    assert_eq!(status, 0, "{answer}");
    let seen = peer.wait_seen(&id, "a refusal", |seen| !seen["handoff_reply"].is_null());
    assert_eq!(seen["handoff_reply"]["reason"], "host_busy", "{seen}");
    assert_eq!(seen["occupancy"]["state"], "held", "{seen}");
    say(&mut a, "/release");
    until(&mut a, "Not released: the goal could not be saved.");
    say(&mut a, "/clear");
    until(&mut a, "Warning: the goal could not be saved:");
}

#[test]
fn a_session_opened_while_it_is_being_renamed_gets_the_next_message() {
    if skipped() {
        return;
    }
    let world = World::new(vec![
        text("first answer"),
        text("second answer"),
        text("third answer"),
    ]);
    let mut s = world.tui(&[]);
    turn(&mut s, "first question", "first answer");
    let first = world.session_once_saved();
    say(&mut s, "/clear");
    s.wait_for("a new session", |s| !has(s, "first answer"));
    turn(&mut s, "second question", "second answer");
    let second = world
        .session_dirs()
        .into_iter()
        .find(|dir| *dir != first)
        .expect("a second session");
    let untouched = transcript_of(&second);
    say(&mut s, "/resume first");
    until(&mut s, "enter");
    s.settle(Duration::from_millis(300));
    s.send(b"\x12");
    until(&mut s, "Rename:");
    s.send(b"2");
    s.settle(Duration::from_millis(300));
    let kept = first.join("transcript.jsonl.lock");
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("clock")
        .as_millis();
    std::fs::write(&kept, format!("{} {now}", std::process::id())).expect("lock");
    s.send(ENTER);
    s.settle(Duration::from_millis(150));
    s.send(b"\x1b");
    s.settle(Duration::from_millis(150));
    s.send(ENTER);
    s.settle(Duration::from_millis(600));
    std::fs::remove_file(&kept).expect("unlock");
    until(&mut s, "⏺ first answer");
    s.settle(Duration::from_millis(1500));
    turn(&mut s, "for the first", "third answer");
    let asked: Vec<String> = world
        .asked()
        .into_iter()
        .filter(|text| !text.starts_with("<system-reminder>"))
        .collect();
    assert_eq!(asked, ["first question", "first answer", "for the first"]);
    assert!(transcript_of(&first).contains("for the first"));
    assert_eq!(transcript_of(&second), untouched);
    quit(&mut s);
}

#[test]
fn a_message_sent_onto_unseen_content_comes_back_and_the_content_is_shown() {
    if skipped() {
        return;
    }
    let attempts = if cfg!(windows) { 5 } else { 1 };
    assert!(
        (0..attempts).any(|_| sent_onto_unseen_content()),
        "the content was always seen before the message was sent"
    );
}

fn sent_onto_unseen_content() -> bool {
    let world = World::new(vec![text("first answer"), text("peer answer")]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    let id = id_of(&world.session_once_saved());
    let mut peer = world.peer("metawork");
    say(&mut a, "/release");
    until(&mut a, "Released.");
    a.settle(Duration::from_millis(2500));
    a.send(b"my next question");
    a.wait_for("the draft", |s| {
        s.draft_lines().concat() == "my next question"
    });
    a.send(b"\x1b[O");
    a.settle(Duration::from_millis(2500));
    peer.open(&id);
    peer.runs("peer question");
    peer.close();
    a.pump();
    let seen = has(&a, "peer answer");
    assert!(!seen || cfg!(windows), "{}", a.dump());
    a.send(ENTER);
    let told = "Another app just wrote new content; it is loaded above. Your message was not sent.";
    let came_back = a.try_wait_for(Duration::from_secs(8), |s| has(s, told));
    if !came_back && cfg!(windows) {
        eprintln!("seen before it was sent: {seen}\n{}", a.dump());
        return false;
    }
    assert!(came_back, "{told:?} not shown\n{}", a.dump());
    until(&mut a, "⏺ peer answer");
    a.wait_to_show("the draft", "my next question".to_string(), |s| {
        s.draft_lines().concat()
    });
    assert_eq!(world.provider.bodies().len(), 2);
    true
}

#[test]
fn a_session_open_in_metawork_is_named_in_the_list_and_on_the_card() {
    if skipped() {
        return;
    }
    let gate = Gate::new();
    let world = World::new(vec![
        text("first answer"),
        Step::Gated(gate.clone(), Box::new(text("peer answer"))),
    ]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    quit(&mut a);
    let id = id_of(&world.only_session());
    let mut peer = world.peer("metawork");
    peer.open(&id);
    let mut b = world.tui(&[]);
    say(&mut b, "/resume");
    until(&mut b, "○ open in MetaWork");
    b.send(ENTER);
    until(&mut b, "○ In use in MetaWork");
    until(&mut b, "It cannot hand over from there");
    peer.becomes_ready_to_hand_over();
    until(&mut b, "Press c to continue here");
    peer.does(json!({ "run": { "text": "peer question" } }), "started");
    gate.wait_arrived();
    until(&mut b, "● Running in MetaWork");
    gate.open();
    peer.does(json!({ "settle": {} }), "settled");
    until(&mut b, "⏺ peer answer");
}

#[test]
fn without_a_terminal_a_held_session_is_refused_and_the_holder_is_named() {
    if skipped() {
        return;
    }
    let world = World::new(vec![text("first answer")]);
    let first = world.piped(&[], b"first question\n");
    assert!(first.status.success(), "{first:?}");
    let id = id_of(&world.only_session());
    let mut peer = world.peer("metawork");
    peer.open(&id);
    let refused = world.piped(&["--resume", "first question"], b"more\n");
    let stderr = String::from_utf8_lossy(&refused.stderr);
    assert!(!refused.status.success(), "{stderr}");
    let wanted = format!(
        "session is in use in MetaWork (pid {}); close it there, or run interactively to continue here",
        peer.pid
    );
    assert!(stderr.contains(&wanted), "{stderr}");
    assert_eq!(world.provider.bodies().len(), 1);
    let seen = {
        let mut looker = world.peer("other");
        looker.look();
        looker.seen(&id)
    };
    assert!(seen["handoff_request"].is_null(), "{seen}");
}

#[test]
fn quitting_after_a_reply_was_stopped_does_not_make_the_session_look_continued_elsewhere() {
    if skipped() {
        return;
    }
    for elsewhere in [false, true] {
        let gate = Gate::new();
        let world = World::new(vec![
            text("first answer"),
            Step::Gated(gate.clone(), Box::new(text("never shown"))),
            text("peer answer"),
        ]);
        let mut a = world.tui(&[]);
        turn(&mut a, "first question", "first answer");
        say(&mut a, "/goal set ship it");
        until(&mut a, "Goal set.");
        let session = world.session_once_saved();
        let id = id_of(&session);
        say(&mut a, "second question");
        gate.wait_arrived();
        stop_the_reply_and_quit(&mut a);
        gate.open();
        let mut peer = world.peer("metawork");
        peer.look();
        assert_eq!(anchor_of(&session), on_disk(&mut peer, &id));
        if elsewhere {
            peer.open(&id);
            peer.runs("peer question");
            peer.close();
        }
        let mut again = world.tui(&["--resume", "first question"]);
        until(&mut again, "⏺ first answer");
        again.wait_for("writable", |s| has(s, PLACEHOLDER));
        again.wait_to_show("the paused goal", elsewhere, |s| has(s, GOAL_PAUSED));
        let expected = if elsewhere { "paused" } else { "active" };
        assert_eq!(goal_of(&session)["status"], expected);
        quit(&mut again);
    }
}

fn files_under(dir: &Path, found: &mut Vec<PathBuf>) {
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let path = entry.path();
        if path.is_dir() {
            files_under(&path, found);
        } else {
            found.push(path);
        }
    }
}

const LONG_OUTPUT: &str = "i=0; while [ $i -lt 4000 ]; do echo \"line $i ----------------------------------------------------------------------------------------\"; i=$((i+1)); done";

fn stored_results(session: &Path) -> Vec<PathBuf> {
    let mut files = Vec::new();
    files_under(&session.join("tool-results"), &mut files);
    files.sort();
    files
}

fn why_a_copy_stays(world: &World, copy: &Path, log: &str, s: &Session) -> String {
    let told = std::fs::read_to_string(log).unwrap_or_default();
    let refusals: Vec<&str> = told.lines().filter(|l| l.contains("not deleted")).collect();
    let marker = world
        .path("sessions")
        .join(".deleted-sessions")
        .join(id_of(copy));
    format!(
        "the copy is still there; the refusals to delete it: {refusals:?}; its deletion marker is there: {}\n{}its tool outputs: {:?}\n{}",
        marker.exists(),
        kernel_support::session_files::describe(copy),
        stored_results(copy),
        s.dump()
    )
}

#[test]
fn a_fork_brings_the_stored_tool_outputs_and_says_when_some_are_gone() {
    if skipped() {
        return;
    }
    for lost in [false, true] {
        let world = World::new(vec![
            Step::Tool("Bash".into(), json!({ "command": LONG_OUTPUT })),
            text("first answer"),
            text("copied answer"),
        ]);
        let mut a = world.tui(&[]);
        turn(&mut a, "first question", "first answer");
        quit(&mut a);
        let original = world.only_session();
        let stored = stored_results(&original);
        assert!(!stored.is_empty(), "nothing was stored in {original:?}");
        let mut peer = world.peer("metawork");
        peer.open(&id_of(&original));
        if lost {
            for file in &stored {
                std::fs::remove_file(file).expect("remove");
            }
        }
        let log = world.path("tui.log").display().to_string();
        let mut b = world.tui_with(&["--resume", "first question"], &[(console_log::ENV, &log)]);
        until(&mut b, "In use in MetaWork");
        card_key(&mut b, b"f");
        let copy = |world: &World| {
            world
                .session_dirs()
                .into_iter()
                .find(|dir| *dir != original)
        };
        if lost {
            until(
                &mut b,
                "The copy is missing 1 saved file (image or tool output) that the original no longer has.",
            );
            card_key(&mut b, b"\x1b");
            until(&mut b, "In use in MetaWork");
            let refused = |s: &Session| has(s, COPY_KEPT);
            b.try_wait_for(Duration::from_secs(10), |s| {
                copy(&world).is_none() || refused(s)
            });
            if let Some(left) = copy(&world) {
                panic!("{}", why_a_copy_stays(&world, &left, &log, &b));
            }
            b.settle(Duration::from_millis(500));
            assert_eq!(copy(&world), None, "{}", b.dump());
            assert!(!has(&b, "session list"), "{}", b.dump());
            card_key(&mut b, b"f");
            until(
                &mut b,
                "The copy is missing 1 saved file (image or tool output)",
            );
            card_key(&mut b, ENTER);
        }
        b.wait_for("the copy is writable", |s| has(s, PLACEHOLDER));
        let copy = copy(&world).expect("a copy");
        if !lost {
            assert_eq!(stored_results(&copy).len(), stored.len());
            for (from, to) in stored.iter().zip(stored_results(&copy)) {
                assert_eq!(
                    from.strip_prefix(&original).unwrap(),
                    to.strip_prefix(&copy).unwrap()
                );
                assert_eq!(std::fs::read(from).unwrap(), std::fs::read(to).unwrap());
            }
        }
        turn(&mut b, "second question", "copied answer");
        assert!(world.asked().iter().any(|t| t.contains("first question")));
        assert_eq!(
            peer.does(json!({ "report": {} }), "report")["phase"],
            "idle"
        );
    }
}

#[test]
fn a_new_session_can_be_handed_over_from_its_first_turn_on() {
    if skipped() {
        return;
    }
    let (first, second) = (Gate::new(), Gate::new());
    let world = World::new(vec![
        Step::Gated(first.clone(), Box::new(text("first answer"))),
        Step::Gated(second.clone(), Box::new(text("second answer"))),
    ]);
    let mut a = world.tui(&[]);
    let mut peer = world.peer("metawork");
    peer.look();
    let mut known: Vec<PathBuf> = Vec::new();
    for (gate, question, answer) in [
        (&first, "first question", "⏺ first answer"),
        (&second, "second question", "⏺ second answer"),
    ] {
        say(&mut a, question);
        gate.wait_arrived();
        let fresh = held_sessions(&world)
            .into_iter()
            .find(|dir| !known.contains(dir))
            .expect("the new session's directory");
        let seen = peer.seen(&id_of(&fresh));
        assert_eq!(seen["occupancy"]["handoff"], "supported", "{seen}");
        assert_eq!(seen["occupancy"]["phase"], "busy", "{seen}");
        gate.open();
        until(&mut a, answer);
        a.wait_for("the run ended", |s| s.status().contains("input"));
        known.push(fresh);
        say(&mut a, "/clear");
        a.wait_for("a new session", |s| !has(s, answer) && has(s, PLACEHOLDER));
    }
}

fn held_sessions(world: &World) -> Vec<PathBuf> {
    std::fs::read_dir(world.path("sessions").join("projects"))
        .into_iter()
        .flatten()
        .flatten()
        .flat_map(|project| std::fs::read_dir(project.path()).into_iter().flatten())
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.join("session.lock").is_file())
        .collect()
}

#[test]
fn one_can_go_from_one_read_only_session_to_another_and_then_start_a_new_one() {
    if skipped() {
        return;
    }
    let world = World::new(vec![
        text("alpha answer"),
        text("beta answer"),
        text("gamma answer"),
    ]);
    for (question, answer) in [
        ("alpha question", "alpha answer"),
        ("beta question", "beta answer"),
    ] {
        let mut a = world.tui(&[]);
        turn(&mut a, question, answer);
        quit(&mut a);
    }
    let dirs = world.session_dirs();
    assert_eq!(dirs.len(), 2);
    let mut peers: Vec<Peer> = dirs
        .iter()
        .map(|dir| {
            let mut peer = world.peer("metawork");
            peer.open(&id_of(dir));
            peer
        })
        .collect();
    let mut b = world.tui(&["--resume", "alpha question"]);
    until(&mut b, "In use in MetaWork");
    until(&mut b, "⏺ alpha answer");
    card_key(&mut b, b"/");
    b.wait_for("the command box", |s| s.draft_lines().concat() == "/");
    say(&mut b, "resume");
    until(&mut b, "beta question");
    b.settle(Duration::from_millis(200));
    b.send(ENTER);
    until(&mut b, "⏺ beta answer");
    until(&mut b, "In use in MetaWork");
    card_key(&mut b, b"\x1b");
    b.wait_for("a new session", |s| has(s, PLACEHOLDER));
    turn(&mut b, "gamma question", "gamma answer");
    let asked = world.asked();
    assert!(!asked.iter().any(|t| t.contains("beta")), "{asked:#?}");
    assert_eq!(world.session_dirs().len(), 3);
    for peer in &mut peers {
        assert_eq!(
            peer.does(json!({ "report": {} }), "report")["phase"],
            "idle"
        );
    }
}

fn job(kernel: &mut RealKernel, inbox: &mut kernel_support::Inbox, id: u64, job: Job) -> JobResult {
    kernel.start_job(JobId(id), &job).expect("start the job");
    let KernelMsg::Share(done) =
        inbox.wait_for(|m| matches!(m, KernelMsg::Share(done) if done.job == JobId(id)))
    else {
        unreachable!()
    };
    done.result
}

fn content_of(
    kernel: &mut RealKernel,
    inbox: &mut kernel_support::Inbox,
    id: u64,
    session: &str,
) -> ContentId {
    let read = Job::Read {
        session_id: session.to_string(),
        offset: 0,
        image_data: false,
    };
    match job(kernel, inbox, id, read) {
        JobResult::Read(Ok(text)) => text.content_id,
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_compaction_finished_just_before_the_exit_moves_the_anchor_with_the_content() {
    compact_then_leave(true);
}

#[test]
fn a_compaction_still_running_at_the_exit_moves_the_anchor_with_the_content() {
    compact_then_leave(false);
}

fn what_was_left(
    kernel: &mut RealKernel,
    inbox: &mut kernel_support::Inbox,
    exit: &Exit,
    session: &str,
) -> String {
    let reported = |m: &KernelMsg| matches!(m, KernelMsg::Compacted(_));
    let compaction = match inbox.seen.iter().find(|m| reported(m)) {
        Some(seen) => seen.clone(),
        None => inbox.wait_for(reported),
    };
    let project = match kernel.call(&Call::ListSessions) {
        Ok(Reply::Json(json)) => serde_json::from_str::<Value>(&json)
            .ok()
            .and_then(|listed| listed["project_dir"].as_str().map(PathBuf::from)),
        _ => None,
    };
    let files = match project {
        Some(project) => kernel_support::session_files::describe(&project.join(session)),
        None => "the project directory is unknown".to_string(),
    };
    format!(
        "the compaction reported: {compaction:?}\nthe exit: {exit:?}\nthe goal anchor: {:?}\n{files}",
        kernel.goal_anchor()
    )
}

fn compact_then_leave(finished_first: bool) {
    if skipped() {
        return;
    }
    kernel_support::run_on_big_stack(move || {
        const SESSION: &str = "0123456789abcdef01234567";
        let long = (0..1_100)
            .map(|i| {
                format!("line {i} of an early message that is long enough to be worth compacting")
            })
            .collect::<Vec<_>>()
            .join("\n");
        let gate = Gate::new();
        let mut steps: Vec<Step> = (0..5).map(|i| text(&format!("ANSWER-{i}"))).collect();
        steps.push(Step::Usage(120_000, "ANSWER-5".into()));
        steps.push(Step::Gated(gate.clone(), Box::new(text("SUMMARY"))));
        let provider = MockProvider::start(steps);
        let sandbox = kernel_support::sandbox();

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION.into());
        let mut first = RealKernel::start(cfg, sink).expect("start");
        for i in 0..6 {
            let question = format!("question {i}\n{long}");
            first.run_input(&question).expect("run");
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        }
        first
            .call(&Call::Goal(GoalCall::Set("ship it".into())))
            .expect("goal");
        drop(first);

        let (sink, mut inbox) = kernel_support::channel_sink();
        let cfg = kernel_support::config(&sandbox, &provider);
        let mut kernel = RealKernel::start(cfg, sink).expect("start again");
        assert!(kernel.begin_sharing());
        let open = Job::Open {
            session_id: SESSION.into(),
        };
        assert_eq!(
            job(&mut kernel, &mut inbox, 1, open),
            JobResult::Opened(Ok(()))
        );
        kernel.adopt_opened(JobId(1)).expect("adopt");
        let before = content_of(&mut kernel, &mut inbox, 2, SESSION);
        assert_eq!(kernel.goal_anchor().as_ref(), Some(&before));
        let confirm = Job::ConfirmSynced {
            content_id: before.clone(),
        };
        let JobResult::Confirmed(Ok(Confirmed::Synced { content_id, .. })) =
            job(&mut kernel, &mut inbox, 3, confirm)
        else {
            panic!("not confirmed: {:#?}", inbox.seen);
        };
        assert_eq!(content_id, before);

        kernel.call(&Call::Compact).expect("compact");
        gate.wait_arrived();
        if finished_first {
            gate.open();
            inbox.wait_for(|m| matches!(m, KernelMsg::Compacted(Ok(_))));
        } else {
            let gate = gate.clone();
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(400));
                gate.open();
            });
        }
        let exit =
            kernel.settle_for_exit(&ExitClock::fixed(Duration::from_secs(20)), &mut |wait| {
                std::thread::sleep(wait);
                false
            });
        assert!(matches!(exit, Exit::Settled(_)), "{exit:?}");
        let after = content_of(&mut kernel, &mut inbox, 4, SESSION);
        assert_ne!(
            after,
            before,
            "the compaction left the content as it was\n{}",
            what_was_left(&mut kernel, &mut inbox, &exit, SESSION)
        );
        assert_eq!(kernel.goal_anchor(), Some(after));
    });
}

#[test]
fn a_session_named_at_the_start_keeps_what_the_start_had_to_say() {
    if skipped() {
        return;
    }
    let world = World::new(vec![text("first answer")]);
    let first = world.piped(&[], b"first question\n");
    assert!(first.status.success(), "{first:?}");
    std::fs::write(
        world.path("state").join("config.json"),
        r#"{"permission_rules":[{"match":{"tool":"Bash","command_prefix":"rm "},"decision":"deny"}]}"#,
    )
    .expect("config.json");
    let told = |s: &Session| {
        flat(s)
            .matches("not enforced in the interactive interface")
            .count()
    };
    let mut a = world.tui(&["--resume", "first question"]);
    until(&mut a, "Resumed session (");
    a.wait_for("writable", |s| has(s, PLACEHOLDER));
    until(&mut a, "⏺ first answer");
    a.wait_to_show("the notice once", 1, told);
    let mut b = world.tui(&["--resume", "first question"]);
    until(&mut b, OTHER_WINDOW);
    until(&mut b, "⏺ first answer");
    b.wait_to_show("the notice once", 1, told);
}

fn enter(kernel: &mut RealKernel, inbox: &mut kernel_support::Inbox, first: u64, session: &str) {
    kernel.adopt_opened(JobId(first)).expect("adopt");
    let content_id = content_of(kernel, inbox, first + 1, session);
    let confirmed = job(kernel, inbox, first + 2, Job::ConfirmSynced { content_id });
    assert!(
        matches!(
            confirmed,
            JobResult::Confirmed(Ok(Confirmed::Synced { .. }))
        ),
        "{confirmed:?}"
    );
}

#[test]
fn a_session_taken_up_after_it_was_opened_uses_the_settings_of_that_moment() {
    use metacodes_tui::kernel::PermissionRules;
    use metacodes_tui::kernel::UiRequest;
    if skipped() {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        const SESSION: &str = "0123456789abcdef01234567";
        for by_rule in [false, true] {
            let sandbox = kernel_support::sandbox();
            let target = sandbox.workspace.join("note.txt");
            let provider = MockProvider::start(vec![
                text("first answer"),
                Step::Tool(
                    "Write".into(),
                    json!({ "file_path": target.display().to_string(), "content": "x" }),
                ),
                text("second answer"),
            ]);
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = kernel_support::config(&sandbox, &provider);
            cfg.new_session_id = Some(SESSION.into());
            let mut saved = RealKernel::start(cfg, sink).expect("start");
            saved.run_input("first question").expect("run");
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
            drop(saved);

            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = kernel_support::config(&sandbox, &provider);
            cfg.permission_mode = "bypassPermissions".into();
            let mut kernel = RealKernel::start(cfg, sink).expect("start again");
            assert!(kernel.begin_sharing());
            let open = Job::Open {
                session_id: SESSION.into(),
            };
            assert_eq!(
                job(&mut kernel, &mut inbox, 1, open),
                JobResult::Opened(Ok(()))
            );
            if by_rule {
                kernel
                    .update_permission_rules(&PermissionRules {
                        deny: vec!["Write".into()],
                        ..Default::default()
                    })
                    .expect("rules");
            } else {
                kernel.set_permission_mode("default").expect("mode");
            }
            enter(&mut kernel, &mut inbox, 1, SESSION);
            kernel.run_input("write it").expect("run");
            let next = inbox.wait_for(|m| {
                matches!(
                    m,
                    KernelMsg::UiRequest(UiRequest::Permission(_)) | KernelMsg::RunEnded(_)
                )
            });
            let asked = matches!(next, KernelMsg::UiRequest(_));
            assert_eq!(asked, !by_rule, "{:#?}", inbox.seen);
            assert!(!target.exists());
            if asked {
                kernel.abort();
                inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
            }
            assert!(!target.exists());
        }
    });
}

#[test]
fn closing_the_window_during_a_reply_saves_the_turn_and_leaves_the_goal_running() {
    if skipped() {
        return;
    }
    let world = World::new(vec![
        text("first answer"),
        Step::Stall("counting".into()),
        text("last answer"),
    ]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    say(&mut a, "/goal set ship it");
    until(&mut a, "Goal set.");
    let session = world.session_once_saved();
    let before = anchor_of(&session);
    say(&mut a, "second question");
    until(&mut a, "counting");
    assert!(a.status().contains("generating"), "{}", a.dump());
    #[cfg(unix)]
    a.signal(libc::SIGHUP);
    #[cfg(windows)]
    a.close_window();
    a.wait_end();

    let saved = transcript_of(&session);
    assert!(saved.contains("second question"), "{saved}");
    let mut peer = world.peer("metawork");
    peer.look();
    let anchor = anchor_of(&session);
    assert_ne!(anchor, before);
    assert_eq!(anchor, on_disk(&mut peer, &id_of(&session)));

    let mut again = world.tui(&["--resume", "first question"]);
    until(&mut again, "Resumed session (");
    again.wait_for("writable", |s| has(s, PLACEHOLDER));
    again.settle(Duration::from_millis(300));
    assert!(!has(&again, "Goal paused"), "{}", again.dump());
    assert_eq!(goal_of(&session)["status"], "active");
    turn(&mut again, "last question", "last answer");
    assert!(world.asked().iter().any(|t| t.contains("second question")));
}

struct Background {
    dir: tempfile::TempDir,
}

impl Background {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("tempdir");
        std::fs::write(dir.path().join("go"), "").expect("go");
        Self { dir }
    }

    fn step(&self) -> Step {
        let at = |name: &str| {
            let path = self.dir.path().join(name).display().to_string();
            path.replace('\\', "/")
        };
        Step::Tool(
            "Bash".into(),
            json!({
                "command": format!(
                    "while [ -e '{}' ]; do echo beat >> '{}'; sleep 1; done",
                    at("go"),
                    at("beats")
                ),
                "run_in_background": true,
            }),
        )
    }

    fn beats(&self) -> u64 {
        std::fs::metadata(self.dir.path().join("beats")).map_or(0, |file| file.len())
    }

    #[track_caller]
    fn is_running(&self) {
        let (before, until) = (self.beats(), Instant::now() + Duration::from_secs(8));
        while self.beats() == before {
            assert!(Instant::now() < until, "the background command never ran");
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn stopped(&self) -> bool {
        (0..3).any(|_| {
            let before = self.beats();
            std::thread::sleep(Duration::from_millis(2_500));
            self.beats() == before
        })
    }
}

#[cfg(unix)]
const HANGUP_GAP: Duration = Duration::from_micros(624);

#[cfg(unix)]
fn close_like_a_terminal(s: &mut Session) {
    let first = Instant::now();
    s.signal(libc::SIGHUP);
    while first.elapsed() < HANGUP_GAP {
        std::hint::spin_loop();
    }
    s.signal(libc::SIGHUP);
    let (_, died_of) = s.wait_end();
    assert!(died_of.unwrap_or_default().contains("Hangup"));
}

#[cfg(windows)]
fn close_like_a_terminal(s: &mut Session) {
    s.close_window();
    s.wait_end();
}

#[test]
fn a_terminal_closed_during_a_reply_still_saves_the_turn() {
    if skipped() {
        return;
    }
    let world = World::new(vec![text("first answer"), Step::Stall("counting".into())]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    let session = world.session_once_saved();
    let saved = || transcript_of(&session);
    say(&mut a, "second question");
    until(&mut a, "counting");
    assert!(!saved().contains("counting"), "{}", saved());
    close_like_a_terminal(&mut a);
    assert!(saved().contains("second question"), "{}", saved());
    assert!(saved().contains("counting"), "{}", saved());
}

#[test]
fn a_terminal_closed_during_a_reply_still_stops_the_background_commands() {
    if skipped() {
        return;
    }
    let background = Background::new();
    let world = World::new(vec![
        text("first answer"),
        background.step(),
        Step::Stall("counting".into()),
    ]);
    let mut a = world.tui(&[]);
    turn(&mut a, "first question", "first answer");
    say(&mut a, "second question");
    until(&mut a, "counting");
    background.is_running();
    close_like_a_terminal(&mut a);
    assert!(background.stopped(), "the background command still runs");
}

#[test]
fn an_exit_that_gives_up_on_a_reply_writes_no_anchor_and_stops_the_background_commands() {
    if skipped() {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        const SESSION: &str = "0123456789abcdef01234567";
        let sandbox = kernel_support::sandbox();
        let background = Background::new();
        let provider = MockProvider::start(vec![
            background.step(),
            text("started"),
            Step::Stall("counting".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION.into());
        cfg.permission_mode = "bypassPermissions".into();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        assert!(kernel.begin_sharing());
        kernel.run_input("start it").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        kernel
            .call(&Call::Goal(GoalCall::Set("ship it".into())))
            .expect("goal");
        let anchor = kernel.goal_anchor();
        assert!(anchor.is_some());
        background.is_running();

        kernel.run_input("count").expect("run");
        inbox.wait_for(|m| {
            matches!(
                m,
                KernelMsg::Event(metacodes_tui::kernel::CoreEvent::TextChunk(_))
            )
        });
        let exit =
            kernel.settle_for_exit(&ExitClock::fixed(Duration::from_millis(500)), &mut |wait| {
                std::thread::sleep(wait);
                false
            });
        assert_eq!(exit, Exit::Unfinished);
        assert!(
            cfg!(windows) || background.stopped(),
            "the background command still runs"
        );
        assert_eq!(kernel.goal_anchor(), anchor);
    });
}

#[test]
fn a_goal_that_was_not_saved_moves_no_anchor_until_it_is() {
    if skipped() {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        const SESSION: &str = "0123456789abcdef01234567";
        let provider = MockProvider::start(vec![text("one"), text("two"), text("three")]);
        let sandbox = kernel_support::sandbox();
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION.into());
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        assert!(kernel.begin_sharing());
        let mut run = |kernel: &mut RealKernel, line: &str| {
            kernel.run_input(line).expect("run");
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
            kernel.run_finished();
            kernel.store_goal_anchor(None);
        };
        run(&mut kernel, "first");
        let set = |kernel: &mut RealKernel, goal: &str| {
            kernel
                .call(&Call::Goal(GoalCall::Set(goal.into())))
                .expect("goal")
        };
        assert!(matches!(set(&mut kernel, "ship it"), Reply::Json(_)));
        let anchor = kernel.goal_anchor();
        assert!(anchor.is_some());
        let Ok(Reply::Json(list)) = kernel.call(&Call::ListSessions) else {
            panic!("expected the session list");
        };
        let list: Value = serde_json::from_str(&list).expect("list");
        let project = PathBuf::from(list["project_dir"].as_str().expect("project_dir"));
        let session = project.join(SESSION);
        let in_the_way = session.join(format!("goal.json.{}.tmp", std::process::id()));
        std::fs::create_dir(&in_the_way).expect("block the file");
        std::fs::write(in_the_way.join("x"), "x").expect("fill");

        let Reply::GoalUnsaved { json, .. } = set(&mut kernel, "write the docs") else {
            panic!("the goal was saved");
        };
        assert!(json.contains("write the docs"), "{json}");
        run(&mut kernel, "second");
        assert_eq!(goal_of(&session)["objective"], "ship it");
        assert_eq!(kernel.goal_anchor(), anchor);

        std::fs::remove_dir_all(&in_the_way).expect("clear the way");
        run(&mut kernel, "third");
        assert_eq!(goal_of(&session)["objective"], "write the docs");
        assert_ne!(kernel.goal_anchor(), anchor);
    });
}

#[test]
fn a_session_asked_for_again_while_it_is_handed_over_is_let_go_without_another_ask() {
    if skipped() {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        const SESSION: &str = "0123456789abcdef01234567";
        let world = World::new(vec![text("first answer"), text("second answer")]);
        let mut sandbox = kernel_support::sandbox();
        sandbox.workspace = world.path("work");
        let mut peer = world.peer("metawork");
        peer.roots["state_dir"] = json!(sandbox.state);
        peer.roots["sessions_dir"] = json!(sandbox.state);
        peer.look();

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &world.provider);
        cfg.new_session_id = Some(SESSION.into());
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        assert!(kernel.begin_sharing());
        kernel.run_input("first question").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        kernel.run_finished();
        assert_eq!(kernel.poll_handoff(0), Ok(None));

        let (status, answer) = peer.ask(SESSION);
        assert_eq!((status, &answer["outcome"]), (0, &json!("requested")));
        let request = kernel
            .poll_handoff(0)
            .expect("poll")
            .expect("the request")
            .request_id;
        let prepare = Job::PrepareYield {
            request: Some(request.clone()),
        };
        let JobResult::Prepared(Ok(Prepared::Ready {
            wakeups,
            content_id,
        })) = job(&mut kernel, &mut inbox, 1, prepare)
        else {
            panic!("not ready: {:#?}", inbox.seen);
        };
        assert_eq!(peer.seen(SESSION)["occupancy"]["phase"], "yielding");
        let (status, answer) = peer.ask(SESSION);
        assert_eq!(
            (status, &answer["error"]),
            (HANDING_OVER, &json!("request_pending"))
        );

        let hand_over = Act::HandOver {
            request: Some(request),
            content_id,
            wakeups,
        };
        let done = attach::perform(&mut kernel, hand_over);
        assert!(
            matches!(
                done,
                Some(Event::Share(Answer::HandedOver(
                    HandedOver::Released { .. }
                )))
            ),
            "{done:?}"
        );
        assert_eq!(peer.seen(SESSION)["occupancy"]["state"], "free");
        peer.open(SESSION);
        peer.runs("second question");
        let asked = world.asked();
        for question in ["first question", "second question"] {
            assert!(asked.iter().any(|t| t.contains(question)), "{asked:#?}");
        }
        peer.close();
    });
}

#[test]
fn wakeups_that_keep_coming_due_do_not_keep_the_session_from_the_other_application() {
    if skipped() {
        return;
    }
    let create = |n: usize| {
        (
            "CronCreate".to_string(),
            json!({ "prompt": format!("WAKE-{n}"), "delaySeconds": 0 }),
        )
    };
    let mut script = vec![Step::Tools((0..6).map(create).collect()), text("scheduled")];
    script.extend((0..8).map(|n| text(&format!("woke {n}"))));
    let world = World::new(script);
    let mut a = world.tui(&[]);
    let mut peer = world.peer("metawork");
    peer.look();
    say(&mut a, "first question");
    until(&mut a, "⏺ scheduled");
    let id = id_of(&world.session_once_saved());

    let limit = Instant::now() + Duration::from_secs(12);
    let mut requested = false;
    while peer.seen(&id)["occupancy"]["state"] != "free" {
        assert!(Instant::now() < limit, "still held\n{}", a.dump());
        a.pump();
        let mark = b"\x1b]7717;";
        let last_mark = a.raw.windows(mark.len()).rposition(|w| w == mark);
        let (status, answer) = peer.ask(&id);
        if status == BUSY {
            assert_eq!(answer["error"], "holder_busy", "{answer}");
            assert_eq!(answer["busy_reason"], "run", "{answer}");
            a.wait_for("the run that keeps it busy", |s| {
                String::from_utf8_lossy(&s.raw[last_mark.unwrap_or(0)..])
                    .contains(";generating\x07")
            });
        } else if status == HANDING_OVER && requested {
            assert_eq!(answer["error"], "request_pending", "{answer}");
        } else {
            assert_eq!(status, 0, "{answer}");
            requested |= answer["outcome"] == "requested";
        }
        std::thread::sleep(Duration::from_millis(300));
    }
    peer.open(&id);
    peer.becomes_ready_to_hand_over();
    until(
        &mut a,
        "Scheduled wake-up cancelled: this session was continued in MetaWork.",
    );
    a.wait_for("nothing is running", |s| s.status().contains("input"));
    peer.runs("the next question");
    let fired = world
        .asked()
        .iter()
        .filter(|text| text.contains("WAKE-"))
        .count();
    assert!(fired < 6, "{:?}", world.asked());
    peer.close();
}

mod stuck_tool {
    use super::*;
    #[cfg(unix)]
    use metacodes_tui::app::attach::EXIT_WAIT;
    use metacodes_tui::kernel::real::STUCK_TOOL_ENV;

    const MARGIN: Duration = Duration::from_millis(2500);

    fn world() -> World {
        World::new(vec![
            text("first answer"),
            Step::Tool("Glob".into(), json!({ "pattern": "*.md" })),
            text("second answer"),
        ])
    }

    fn stuck_holder(world: &World) -> Session {
        let mut a = world.tui_with(&[], &[(STUCK_TOOL_ENV, "Glob")]);
        turn(&mut a, "first question", "first answer");
        say(&mut a, "look around");
        until(&mut a, "Glob");
        a.wait_for("the run", |s| s.status().contains("generating"));
        a.send(b"\x1b");
        within(
            &mut a,
            Duration::from_secs(1),
            "Stopping… Glob has not responded yet",
        );
        a
    }

    fn watcher(world: &World) -> Session {
        let mut b = world.tui(&[]);
        resume_first(&mut b);
        until(&mut b, "Running in another MetaCodes window");
        b
    }

    fn left_the_screen(s: &Session) {
        assert!(!s.screen().alternate_screen(), "{}", s.dump());
        #[cfg(unix)]
        if let Some(lflag) = s.termios_lflag() {
            assert_ne!(lflag & libc::ICANON, 0, "{}", s.dump());
            assert_ne!(lflag & libc::ECHO, 0, "{}", s.dump());
        }
    }

    #[cfg(unix)]
    fn nothing_left_of(pid: u32) {
        let group = -(pid as libc::pid_t);
        let alive = unsafe { libc::kill(group, 0) } == 0;
        assert!(!alive, "a process of the window's group is still alive");
    }

    fn continued_elsewhere(world: &World, b: &mut Session) {
        within(b, Duration::from_secs(5), "You can continue here.");
        turn(b, "second question", "second answer");
        assert!(world.asked().iter().any(|t| t.contains("second question")));
    }

    #[cfg(unix)]
    fn ended_while_stuck(signal: libc::c_int, name: &str) {
        let world = world();
        let mut a = stuck_holder(&world);
        let mut b = watcher(&world);
        let pid = a.pid().expect("pid");
        let sent = Instant::now();
        a.signal(signal);
        let (_, died_of) = a.wait_end();
        let took = sent.elapsed();
        assert!(
            took < EXIT_WAIT + MARGIN,
            "left after {took:?}\n{}",
            a.dump()
        );
        assert!(died_of.unwrap_or_default().contains(name), "{}", a.dump());
        left_the_screen(&a);
        nothing_left_of(pid);
        continued_elsewhere(&world, &mut b);
    }

    #[cfg(unix)]
    #[test]
    fn a_terminated_window_stuck_in_a_tool_ends_in_time_and_lets_the_session_go() {
        if skipped() {
            return;
        }
        ended_while_stuck(libc::SIGTERM, "Terminated");
    }

    #[cfg(unix)]
    #[test]
    fn a_closed_window_stuck_in_a_tool_ends_in_time_and_lets_the_session_go() {
        if skipped() {
            return;
        }
        ended_while_stuck(libc::SIGHUP, "Hangup");
    }

    #[test]
    fn a_window_stuck_in_a_tool_is_forced_out_by_exit_and_lets_the_session_go() {
        if skipped() {
            return;
        }
        let world = world();
        let mut a = stuck_holder(&world);
        let mut b = watcher(&world);
        let exit = |s: &mut Session| say(s, "/exit");
        exit(&mut a);
        within(&mut a, Duration::from_secs(6), "ctrl+c to quit");
        exit(&mut a);
        until(
            &mut a,
            "This turn is not saved yet. Run /exit again to force quit",
        );
        let forced = Instant::now();
        exit(&mut a);
        assert_eq!(a.wait_exit(), 0, "{}", a.dump());
        assert!(forced.elapsed() < MARGIN, "{:?}", forced.elapsed());
        left_the_screen(&a);
        continued_elsewhere(&world, &mut b);
    }
}

fn add_skill(world: &World, name: &str, description: &str, body: &str) {
    let dir = world.path("work").join(".claude/skills").join(name);
    std::fs::create_dir_all(&dir).expect("mkdir");
    std::fs::write(
        dir.join("SKILL.md"),
        format!("---\nname: {name}\ndescription: {description}\n---\n{body}\n"),
    )
    .expect("skill");
}

#[track_caller]
fn skill_works(world: &World, s: &mut Session, skill: &str, answer: &str, sent: &str) {
    turn(s, &format!("/{skill}"), answer);
    let body = world
        .provider
        .bodies()
        .last()
        .expect("a request")
        .to_string();
    assert!(body.contains(sent), "{sent:?} not in {body}\n{}", s.dump());
}

#[test]
fn skills_work_after_a_start_that_names_the_session_and_after_clear() {
    if skipped() {
        return;
    }
    for by_title in [false, true] {
        let world = World::new(vec![
            text("first answer"),
            text("hello there"),
            text("second answer"),
            text("hello again"),
        ]);
        add_skill(
            &world,
            "greet",
            "Greets people warmly",
            "Say hello politely.",
        );
        let mut a = world.tui(&[]);
        turn(&mut a, "first question", "first answer");
        quit(&mut a);
        let id = id_of(&world.only_session());
        let named = if by_title { "first question" } else { &id };
        let mut b = world.tui(&["--resume", named]);
        until(&mut b, "⏺ first answer");
        b.wait_for("the session is writable", |s| has(s, PLACEHOLDER));
        skill_works(
            &world,
            &mut b,
            "greet",
            "hello there",
            "Say hello politely.",
        );
        turn(&mut b, "second question", "second answer");
        let body = world
            .provider
            .bodies()
            .last()
            .expect("a request")
            .to_string();
        assert!(body.contains("Greets people warmly"), "{body}");
        say(&mut b, "/clear");
        b.wait_for("a new session", |s| !has(s, "second answer"));
        skill_works(
            &world,
            &mut b,
            "greet",
            "hello again",
            "Say hello politely.",
        );
        quit(&mut b);
    }
}

#[test]
fn skills_work_after_a_session_named_at_the_start_is_taken_over() {
    if skipped() {
        return;
    }
    for let_go in [false, true] {
        let world = World::new(vec![
            text("first answer"),
            text("hello there"),
            text("a wave back"),
        ]);
        add_skill(
            &world,
            "greet",
            "Greets people warmly",
            "Say hello politely.",
        );
        let mut a = world.tui(&[]);
        turn(&mut a, "first question", "first answer");
        let id = id_of(&world.only_session());
        let mut b = world.tui(&["--resume", &id]);
        until(&mut b, OTHER_WINDOW);
        add_skill(&world, "wave", "Waves back", "Wave with both hands.");
        if let_go {
            quit(&mut a);
            until(&mut b, "You can continue here.");
            b.wait_for("the box", |s| has(s, PLACEHOLDER));
        } else {
            until(&mut b, "Press c to continue here");
            card_key(&mut b, b"c");
            until(&mut b, "Continued here.");
        }
        skill_works(
            &world,
            &mut b,
            "greet",
            "hello there",
            "Say hello politely.",
        );
        skill_works(
            &world,
            &mut b,
            "wave",
            "a wave back",
            "Wave with both hands.",
        );
        quit(&mut b);
    }
}
