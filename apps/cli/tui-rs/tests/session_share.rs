mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::attach;
use metacodes_tui::app::oversize;
use metacodes_tui::app::run::translate;
use metacodes_tui::app::share_text;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::GoalAction;
use metacodes_tui::kernel::GoalCall;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::OpenTarget;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::kernel::fake_share::Bound;
use metacodes_tui::kernel::fake_share::Disk;
use metacodes_tui::kernel::fake_share::FakeShare;
use metacodes_tui::kernel::fake_share::Logged;
use metacodes_tui::kernel::fake_share::MINE;
use metacodes_tui::kernel::fake_share::THEIRS;
use metacodes_tui::kernel::fake_share::busy;
use metacodes_tui::kernel::fake_share::holder;
use metacodes_tui::kernel::share::BusyReason;
use metacodes_tui::kernel::share::ContentId;
use metacodes_tui::kernel::share::ForkFailure;
use metacodes_tui::kernel::share::ForkProgress;
use metacodes_tui::kernel::share::HandoffAnswer;
use metacodes_tui::kernel::share::HandoffSupport;
use metacodes_tui::kernel::share::Holder;
use metacodes_tui::kernel::share::HolderPhase;
use metacodes_tui::kernel::share::HostReason;
use metacodes_tui::kernel::share::Job;
use metacodes_tui::kernel::share::OpenRefusal;
use metacodes_tui::kernel::share::Prepared;
use metacodes_tui::kernel::share::Refusal;
use metacodes_tui::kernel::share::RequestId;
use metacodes_tui::kernel::share::SeenReply;
use metacodes_tui::kernel::share::SeenRequest;
use metacodes_tui::kernel::share::Wrote;
use metacodes_tui::kernel::share::mark_denied;
use metacodes_tui::kernel::share::open_refusal;
use metacodes_tui::kernel::share_steps::ExitClock;
use metacodes_tui::term::title;

const OWN: &str = "aaaa00000000000000000001";
const OTHER: &str = "bbbb00000000000000000002";

fn key_with(code: KeyCode, modifiers: KeyModifiers) -> Event {
    Event::Key(KeyEvent::new(code, modifiers))
}

fn press(d: &mut Driver, code: KeyCode) {
    d.event(key_with(code, KeyModifiers::NONE));
}

fn char(d: &mut Driver, c: char) {
    press(d, KeyCode::Char(c));
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    press(d, KeyCode::Enter);
}

fn wait(d: &mut Driver, time: Duration) {
    d.state.clock += time;
    d.event(Event::Tick);
}

fn screen(d: &Driver) -> String {
    d.rows().join("\n")
}

#[track_caller]
fn shows(d: &Driver, text: &str) {
    let flat = screen(d).split_whitespace().collect::<Vec<_>>().join(" ");
    let wanted = text.split_whitespace().collect::<Vec<_>>().join(" ");
    assert!(flat.contains(&wanted), "{wanted:?} not in\n{}", screen(d));
}

#[track_caller]
fn hides(d: &Driver, text: &str) {
    let flat = screen(d).split_whitespace().collect::<Vec<_>>().join(" ");
    assert!(!flat.contains(text), "{text:?} in\n{}", screen(d));
}

fn said(role: &str, text: &str) -> SavedMessage {
    SavedMessage {
        role: role.into(),
        origin: "participant".into(),
        blocks: vec![SavedBlock {
            kind: "text".into(),
            text: text.into(),
            ..Default::default()
        }],
        ..Default::default()
    }
}

fn turn(n: usize) -> Vec<SavedMessage> {
    vec![
        said("user", &format!("question {n}")),
        said("assistant", &format!("answer {n}")),
    ]
}

fn called(id: &str) -> SavedMessage {
    SavedMessage {
        role: "assistant".into(),
        origin: "participant".into(),
        blocks: vec![SavedBlock {
            kind: "tool_use".into(),
            id: id.into(),
            name: "Bash".into(),
            input: r#"{"command":"sleep 60"}"#.into(),
            ..Default::default()
        }],
        ..Default::default()
    }
}

fn returned(id: &str) -> SavedMessage {
    SavedMessage {
        role: "user".into(),
        origin: "participant".into(),
        blocks: vec![SavedBlock {
            kind: "tool_result".into(),
            tool_use_id: id.into(),
            content: r#"{"stdout":"done","stderr":"","exit_code":0}"#.into(),
            ..Default::default()
        }],
        ..Default::default()
    }
}

fn shared(script: &str) -> Driver {
    let mut d = Driver::new(script, 90, 30, Path::new("/work/project"));
    d.state.share.on = true;
    d.kernel.share.on = true;
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": OTHER, "title": "their work", "auto_title": "their work", "message_count": 2, "last_modified_ns": 5},
                {"session_id": OWN, "title": "my work", "auto_title": "my work", "message_count": 2, "last_modified_ns": 4},
            ]
        })
        .to_string(),
    );
    let mut other = Disk::new(turn(1));
    other.title = "their work".into();
    d.kernel.share.disk.insert(OTHER.into(), other);
    let mut own = Disk::new(turn(7));
    own.title = "my work".into();
    d.kernel.share.disk.insert(OWN.into(), own);
    d.kernel.history = turn(7);
    d.kernel.resume_id = Some(OWN.into());
    d.state.session_title = Some("my work".into());
    metacodes_tui::app::replay(&mut d.state, &turn(7));
    d
}

fn disk<'a>(d: &'a mut Driver, id: &str) -> &'a mut Disk {
    d.kernel.share.disk.get_mut(id).unwrap()
}

fn choose_other(d: &mut Driver) {
    send(d, "/resume");
    press(d, KeyCode::Enter);
}

fn viewing(held_by: Holder) -> Driver {
    let mut d = shared("");
    disk(&mut d, OTHER).holder = Some(held_by);
    choose_other(&mut d);
    d.kernel.share.log.clear();
    d
}

fn cancels(d: &Driver) -> usize {
    d.kernel
        .share
        .log
        .iter()
        .filter(|entry| **entry == Logged::Cancel(RequestId::new(MINE)))
        .count()
}

fn opens(d: &Driver) -> usize {
    d.kernel.share.starts(|job| matches!(job, Job::Open { .. }))
}

fn count(d: &Driver, wanted: &Logged) -> usize {
    d.kernel.share.log.iter().filter(|e| *e == wanted).count()
}

fn their_request(d: &mut Driver) {
    d.kernel.share.incoming = Some(FakeShare::incoming_from("metawork"));
}

fn writable(d: &Driver) -> bool {
    d.state.share.ready()
        && d.kernel.share.bound
            == (Bound::Session {
                syncing: false,
                yielding: false,
            })
}

fn unharmed(d: &Driver) {
    assert_eq!(d.kernel.share.misuse, Vec::<String>::new());
}

#[test]
fn rows_say_who_holds_each_session_and_nothing_for_this_terminals_own() {
    let mut d = shared("");
    disk(&mut d, OTHER).holder = Some(busy("metawork", BusyReason::Run));
    send(&mut d, "/resume");
    let mark = |d: &Driver, title: &str| {
        let rows = d.rows();
        let row = rows.iter().find(|r| r.contains(title)).unwrap();
        row.split(title).nth(1).unwrap().trim().to_string()
    };
    assert!(mark(&d, "their work").starts_with("● running in MetaWork"));
    assert!(!mark(&d, "my work").contains(['●', '○']));
    let later = |d: &mut Driver| wait(d, attach::LIST_PROBE);
    for (held, expected) in [
        (
            holder("metawork", HolderPhase::Syncing),
            "● running in MetaWork",
        ),
        (holder("metawork", HolderPhase::Idle), "○ open in MetaWork"),
        (
            holder("metawork", HolderPhase::Yielding),
            "○ open in MetaWork",
        ),
        (
            holder("metacodes-agentcore", HolderPhase::Idle),
            "○ open in another MetaCodes window",
        ),
        (
            Holder {
                product: None,
                ..holder("", HolderPhase::Unknown)
            },
            "○ open elsewhere",
        ),
    ] {
        disk(&mut d, OTHER).holder = Some(held);
        later(&mut d);
        let shown = mark(&d, "their work");
        assert!(shown.starts_with(expected), "{shown:?} is not {expected:?}");
    }
    disk(&mut d, OTHER).holder = None;
    disk(&mut d, OTHER).request = Some(FakeShare::incoming_from("metawork"));
    later(&mut d);
    assert!(mark(&d, "their work").starts_with("○ handing over"));
    disk(&mut d, OTHER).request = None;
    later(&mut d);
    assert!(!mark(&d, "their work").contains(['●', '○']));
    unharmed(&d);
}

#[test]
fn the_list_asks_once_for_all_visible_rows_every_five_seconds() {
    let mut d = shared("");
    send(&mut d, "/resume");
    let asked = |d: &Driver| {
        d.kernel
            .share
            .log
            .iter()
            .filter(|e| matches!(e, Logged::Probe(ids) if ids.len() == 2))
            .count()
    };
    assert_eq!(asked(&d), 1);
    wait(&mut d, Duration::from_secs(4));
    assert_eq!(asked(&d), 1);
    wait(&mut d, Duration::from_secs(1));
    assert_eq!(asked(&d), 2);
}

#[test]
fn a_held_row_is_not_renamed() {
    let mut d = shared("");
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    send(&mut d, "/resume");
    d.event(key_with(KeyCode::Char('r'), KeyModifiers::CONTROL));
    shows(&d, "In use in MetaWork. Continue here first.");
    hides(&d, "Rename:");
    press(&mut d, KeyCode::Down);
    d.event(key_with(KeyCode::Char('r'), KeyModifiers::CONTROL));
    shows(&d, "Rename: my work");
}

#[test]
fn a_rename_runs_as_a_job_and_updates_the_list() {
    let mut d = shared("");
    d.kernel.share.hold_jobs = true;
    send(&mut d, "/resume");
    d.event(key_with(KeyCode::Char('r'), KeyModifiers::CONTROL));
    char(&mut d, '2');
    press(&mut d, KeyCode::Enter);
    assert_eq!(
        d.kernel.share.starts(|job| matches!(
            job,
            Job::Rename { session_id, custom_title }
                if session_id == OTHER && custom_title == "their work2"
        )),
        1
    );
    shows(&d, "Rename:");
    assert!(d.kernel.finish_held_job());
    d.drain();
    hides(&d, "Rename:");
    shows(&d, "their work2");
}

fn rename_the_other_and_leave_the_box(d: &mut Driver) {
    d.kernel.share.hold_jobs = true;
    send(d, "/resume");
    d.event(key_with(KeyCode::Char('r'), KeyModifiers::CONTROL));
    char(d, '2');
    press(d, KeyCode::Enter);
    press(d, KeyCode::Esc);
}

fn only_the_other_got(d: &mut Driver, line: &str) {
    d.drain();
    assert_eq!(d.kernel.inputs, vec![line.to_string()]);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OTHER));
    let mut asked = texts(&turn(1));
    asked.push(line.to_string());
    assert_eq!(texts(&d.kernel.history), asked);
    assert_eq!(texts(&disk(d, OWN).messages), texts(&turn(7)));
    unharmed(d);
}

fn texts(messages: &[SavedMessage]) -> Vec<String> {
    messages
        .iter()
        .flat_map(|m| m.blocks.iter().map(|b| b.text.clone()))
        .collect()
}

#[test]
fn a_session_opened_while_it_is_being_renamed_gets_the_next_message() {
    let mut d = shared("");
    rename_the_other_and_leave_the_box(&mut d);
    press(&mut d, KeyCode::Enter);
    while d.kernel.finish_held_job() {
        d.drain();
    }
    shows(&d, "answer 1");
    hides(&d, "answer 7");
    send(&mut d, "for their work");
    while d.kernel.finish_held_job() {
        d.drain();
    }
    only_the_other_got(&mut d, "for their work");
}

#[test]
fn a_session_that_cannot_be_opened_while_it_is_being_renamed_is_only_read_until_it_can() {
    let mut d = shared("");
    rename_the_other_and_leave_the_box(&mut d);
    d.kernel.share.hold_jobs = false;
    press(&mut d, KeyCode::Enter);
    shows(&d, "answer 1");
    assert!(!d.state.share.ready());
    assert!(d.kernel.finish_held_job());
    d.drain();
    wait(&mut d, attach::VIEW_PROBE);
    send(&mut d, "for their work");
    assert!(writable(&d));
    only_the_other_got(&mut d, "for their work");
}

fn in_a_new_session_beside_a_copy(d: &mut Driver) -> String {
    let copy = copies(d)[0].clone();
    press(d, KeyCode::Esc);
    d.drain();
    while !d.state.share.ready() {
        press(d, KeyCode::Esc);
        d.drain();
    }
    d.kernel.resume_id = Some("cccc00000000000000000003".into());
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": copy, "title": "the copy", "auto_title": "the copy", "message_count": 2, "last_modified_ns": 9},
            ]
        })
        .to_string(),
    );
    copy
}

#[test]
fn a_copy_opened_while_its_title_is_written_is_not_taken_for_the_open_session() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.hold_jobs = true;
    d.kernel.share.title_is_slow = true;
    char(&mut d, 'f');
    let copy = in_a_new_session_beside_a_copy(&mut d);
    d.kernel.share.hold_jobs = false;
    choose_other(&mut d);
    shows(&d, "answer 1");
    assert!(!d.state.share.ready(), "{}", screen(&d));
    while d.kernel.finish_held_job() {
        d.drain();
    }
    send(&mut d, "for the copy");
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    assert!(!d.kernel.share.disk.contains_key(&copy));
    assert!(!d.state.share.ready());
    unharmed(&d);
}

#[test]
fn a_copy_opened_while_it_is_being_deleted_is_not_taken_for_the_open_session() {
    for deleted in [true, false] {
        let mut d = forked_with(1, 0);
        d.kernel.share.hold_jobs = true;
        let copy = in_a_new_session_beside_a_copy(&mut d);
        assert_eq!(
            d.kernel
                .share
                .starts(|job| matches!(job, Job::DeleteCopy(_))),
            1
        );
        d.kernel.share.hold_jobs = false;
        choose_other(&mut d);
        shows(&d, "answer 1");
        assert!(!d.state.share.ready(), "{}", screen(&d));
        d.kernel.share.delete_error = (!deleted).then(|| "CORE_ERROR".into());
        while d.kernel.finish_held_job() {
            d.drain();
        }
        send(&mut d, "for the copy");
        if deleted {
            assert_eq!(d.kernel.inputs, Vec::<String>::new());
            assert!(!d.kernel.share.disk.contains_key(&copy));
        } else {
            assert_eq!(d.kernel.inputs, vec!["for the copy".to_string()]);
            assert_eq!(d.kernel.resume_id.as_deref(), Some(copy.as_str()));
            let mut asked = texts(&turn(1));
            asked.push("for the copy".into());
            assert_eq!(texts(&d.kernel.history), asked);
        }
        unharmed(&d);
    }
}

#[test]
fn a_message_is_not_sent_unless_the_session_shown_is_the_one_open() {
    for open in [Some(OWN), None] {
        let mut d = shared("");
        choose_other(&mut d);
        shows(&d, "answer 1");
        assert!(writable(&d));
        d.kernel.resume_id = open.map(str::to_string);
        send(&mut d, "for their work");
        assert_eq!(d.kernel.inputs, Vec::<String>::new(), "{open:?}");
        assert_eq!(d.state.composer.text(), "for their work");
        shows(&d, "Not sent:");
        d.kernel.resume_id = Some(OTHER.into());
        press(&mut d, KeyCode::Enter);
        only_the_other_got(&mut d, "for their work");
    }
}

#[test]
fn the_first_message_of_a_new_session_is_sent_whatever_was_open_before() {
    for open in [Some("cccc00000000000000000003"), None] {
        let mut d = shared("");
        choose_other(&mut d);
        send(&mut d, "/clear");
        d.kernel.resume_id = open.map(str::to_string);
        send(&mut d, "a new one");
        assert_eq!(d.kernel.inputs, vec!["a new one".to_string()], "{open:?}");
        hides(&d, "Not sent:");
    }
}

#[test]
fn choosing_a_held_session_opens_it_read_only_with_its_history() {
    let d = viewing(holder("metawork", HolderPhase::Idle));
    shows(&d, "question 1");
    shows(&d, "answer 1");
    hides(&d, "question 7");
    shows(&d, "○ In use in MetaWork");
    shows(
        &d,
        "Read-only here. Press c to continue here; MetaWork becomes read-only.",
    );
    shows(
        &d,
        "c continue here · f fork · r refresh · esc back · ⌃c exit",
    );
    hides(&d, "Could not open");
    hides(&d, metacodes_tui::view::PLACEHOLDER);
    assert_eq!(opens(&d), 0);
    assert_eq!(
        d.kernel.share.bound,
        Bound::None {
            viewing: OTHER.into()
        }
    );
    unharmed(&d);
}

#[test]
fn another_metacodes_window_is_named_as_a_window() {
    let d = viewing(holder("metacodes-agentcore", HolderPhase::Idle));
    shows(&d, "○ In use in another MetaCodes window");
    shows(
        &d,
        "Press c to continue here; the other window becomes read-only.",
    );
}

#[test]
fn text_and_writing_commands_do_nothing_while_reading() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    let refused = "Read-only: in use in MetaWork. Continue here first.";
    hides(&d, refused);
    char(&mut d, 'x');
    shows(&d, refused);
    wait(&mut d, attach::FLASH);
    hides(&d, refused);
    d.event(Event::Paste("run the tests".into()));
    shows(&d, refused);
    assert!(d.state.composer.is_empty());
    wait(&mut d, attach::FLASH);
    for command in ["compact", "retry", "goal set x", "mode plan", "effort high"] {
        char(&mut d, '/');
        shows(&d, "❯ /");
        d.event(Event::Paste(command.into()));
        press(&mut d, KeyCode::Enter);
        shows(&d, &format!("/{command}"));
        press(&mut d, KeyCode::Esc);
        shows(&d, refused);
        wait(&mut d, attach::FLASH);
    }
    d.event(key_with(KeyCode::BackTab, KeyModifiers::SHIFT));
    assert_eq!(d.kernel.modes, Vec::<String>::new());
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    assert!(
        d.kernel.calls.iter().all(|c| matches!(
            c,
            Call::ListSessionsQuery(_) | Call::Json(Slot::McpDescribe, _)
        )),
        "{:?}",
        d.kernel.calls
    );
    unharmed(&d);
}

#[test]
fn plain_text_in_the_command_box_is_refused_and_kept() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    char(&mut d, '/');
    press(&mut d, KeyCode::Backspace);
    shows(&d, share_text::COMMAND_PLACEHOLDER);
    d.event(Event::Paste("hello there".into()));
    press(&mut d, KeyCode::Enter);
    assert_eq!(d.state.composer.text(), "hello there");
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
}

#[test]
fn reading_commands_work_while_reading() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    let run = |d: &mut Driver, command: &str| {
        char(d, '/');
        d.event(Event::Paste(command.into()));
        press(d, KeyCode::Enter);
    };
    run(&mut d, "help");
    assert!(d.state.help_dialog.is_some());
    press(&mut d, KeyCode::Esc);
    run(&mut d, "status");
    shows(&d, "Permissions:");
    run(&mut d, "transcript");
    let viewer = d.state.viewer.as_ref().expect("transcript viewer");
    assert!(
        viewer
            .doc
            .cells()
            .iter()
            .any(|c| c.text.contains("question 1")
                || format!("{:?}", c.lines).contains("question 1"))
    );
    press(&mut d, KeyCode::Char('q'));
    run(&mut d, "resume");
    assert!(d.state.resume_picker.is_some());
    press(&mut d, KeyCode::Esc);
    shows(&d, "○ In use in MetaWork");
    unharmed(&d);
}

#[test]
fn the_command_menu_offers_only_reading_commands() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    char(&mut d, '/');
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert!(names.contains(&"/resume") && names.contains(&"/model"));
    assert!(!names.contains(&"/compact") && !names.contains(&"/goal"));
    press(&mut d, KeyCode::Esc);
    shows(&d, "○ In use in MetaWork");
    assert!(d.state.composer.is_empty());
}

#[test]
fn each_busy_reason_has_its_own_words_and_ends_when_the_reason_does() {
    for (reason, expected) in [
        (
            BusyReason::Run,
            "Read-only here. You can continue here when the run finishes.",
        ),
        (
            BusyReason::Compact,
            "MetaWork is compacting this session. You can continue here when it finishes.",
        ),
        (
            BusyReason::AwaitingUser,
            "MetaWork is waiting for your answer in this session. Answer it there first.",
        ),
        (
            BusyReason::BackgroundJob,
            "MetaWork still has background tasks in this session. Stop them there first.",
        ),
        (
            BusyReason::Migrating,
            "This session is being reorganized. It will be available in a moment.",
        ),
    ] {
        let mut d = viewing(busy("metawork", reason));
        shows(&d, expected);
        shows(&d, "●");
        hides(&d, "c continue here");
        char(&mut d, 'c');
        assert_eq!(count(&d, &Logged::Request(OTHER.into())), 0, "{reason:?}");
        disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
        wait(&mut d, attach::VIEW_PROBE);
        shows(&d, "c continue here");
        hides(&d, expected);
        unharmed(&d);
    }
}

#[test]
fn a_run_elsewhere_shows_how_long_it_has_been_going() {
    let mut running = busy("metawork", BusyReason::Run);
    running.phase_since_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64
        - 42_000;
    let mut d = viewing(running);
    shows(&d, "● Running in MetaWork · 42s");
    d.state.clock += Duration::from_secs(1);
    d.event(Event::Tick);
    shows(&d, "● Running in MetaWork · 43s");
}

#[test]
fn a_holder_that_cannot_hand_over_offers_a_fork_only() {
    let mut old = holder("", HolderPhase::Unknown);
    old.product = None;
    old.handoff = HandoffSupport::Unsupported;
    let mut d = viewing(old);
    shows(&d, "○ In use elsewhere");
    shows(
        &d,
        "Another app (pid 4821) has this session open and cannot hand it over. Close it there, or press f to fork.",
    );
    hides(&d, "c continue here");
    let mut known = holder("metawork", HolderPhase::Idle);
    known.handoff = HandoffSupport::Unsupported;
    disk(&mut d, OTHER).holder = Some(known);
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "○ In use in MetaWork");
    shows(
        &d,
        "It cannot hand over from there (pid 4821). Close the session there, or press f to fork.",
    );
    hides(&d, "c continue here");
}

#[test]
fn a_holder_still_loading_is_not_said_to_be_unable_to_hand_over() {
    let mut loading = holder("metawork", HolderPhase::Syncing);
    loading.handoff = HandoffSupport::Unsupported;
    let mut d = viewing(loading);
    shows(&d, "In use in MetaWork");
    shows(&d, share_text::CHECKING);
    hides(&d, "hand over");
    hides(&d, "c continue here");
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "c continue here");
}

fn hand_over_with(d: &mut Driver, messages: Option<Vec<SavedMessage>>) {
    let disk = disk(d, OTHER);
    disk.holder = None;
    if let Some(messages) = messages {
        disk.write(messages);
    }
    wait(d, attach::TAKEOVER_PROBE);
}

#[test]
fn continuing_here_asks_waits_opens_and_syncs() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    char(&mut d, 'c');
    assert_eq!(count(&d, &Logged::Request(OTHER.into())), 1);
    shows(&d, "Asking MetaWork to release this session…");
    shows(&d, "esc cancel");
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Yielding));
    wait(&mut d, attach::TAKEOVER_PROBE);
    shows(&d, "Asking MetaWork to release this session…");
    let mut grown = turn(1);
    grown.extend(turn(2));
    hand_over_with(&mut d, Some(grown));
    assert!(writable(&d), "{}", screen(&d));
    shows(&d, "answer 2");
    shows(
        &d,
        "Continued here. MetaWork is now read-only. Loaded 2 new messages.",
    );
    assert_eq!(cancels(&d), 0);
    send(&mut d, "go on");
    assert_eq!(d.kernel.inputs, vec!["go on".to_string()]);
    unharmed(&d);
}

#[test]
fn continuing_with_nothing_new_does_not_mention_messages() {
    let mut d = viewing(holder("metacodes-agentcore", HolderPhase::Idle));
    char(&mut d, 'c');
    hand_over_with(&mut d, None);
    assert!(writable(&d));
    shows(&d, "Continued here. The other window is now read-only.");
    hides(&d, "Loaded");
}

#[test]
fn a_free_answer_opens_at_once() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    disk(&mut d, OTHER).holder = None;
    char(&mut d, 'c');
    assert!(writable(&d));
    unharmed(&d);
}

#[test]
fn every_way_out_of_asking_withdraws_the_request() {
    let asked = || {
        let mut d = viewing(holder("metawork", HolderPhase::Idle));
        char(&mut d, 'c');
        assert_eq!(cancels(&d), 0);
        d
    };

    let mut d = asked();
    disk(&mut d, OTHER).reply = Some(SeenReply {
        request_id: RequestId::new(MINE),
        reason: Refusal::HostQueue,
    });
    wait(&mut d, attach::TAKEOVER_PROBE);
    assert_eq!(cancels(&d), 1);
    shows(&d, "MetaWork still has queued messages in this session.");
    shows(&d, "c continue here");

    let mut d = asked();
    disk(&mut d, OTHER).holder = Some(busy("metawork", BusyReason::Run));
    wait(&mut d, attach::TAKEOVER_PROBE);
    assert_eq!(cancels(&d), 1);
    shows(
        &d,
        "MetaWork started a run. You can continue here when it finishes.",
    );
    hides(&d, "c continue here");
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    wait(&mut d, attach::VIEW_PROBE);
    hides(&d, "started a run");
    shows(&d, "c continue here");

    let mut d = asked();
    for _ in 0..19 {
        wait(&mut d, attach::TAKEOVER_PROBE);
    }
    assert_eq!(cancels(&d), 0);
    wait(&mut d, attach::TAKEOVER_PROBE);
    assert_eq!(cancels(&d), 1);
    shows(
        &d,
        "MetaWork did not respond (pid 4821). Close the session there, or press f to fork.",
    );
    shows(&d, "c continue here");

    let mut d = asked();
    press(&mut d, KeyCode::Esc);
    assert_eq!(cancels(&d), 1);
    shows(&d, "Read-only here. Press c to continue here");
    assert_eq!(opens(&d), 0);
    unharmed(&d);
}

#[test]
fn other_answers_to_a_request_each_have_their_state() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.handoff_answer = Some(HandoffAnswer::HolderBusy(BusyReason::Run));
    char(&mut d, 'c');
    shows(&d, "● Running in MetaWork · 0s");
    shows(&d, "MetaWork started a run.");
    hides(&d, "c continue here");

    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.handoff_answer = Some(HandoffAnswer::Unsupported);
    char(&mut d, 'c');
    shows(&d, "It cannot hand over from there (pid 4821).");

    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.handoff_answer = Some(HandoffAnswer::Pending);
    char(&mut d, 'c');
    shows(&d, "○ Being handed over");
    shows(&d, "This session is being handed to another app.");
    hides(&d, "f fork");

    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.handoff_answer = Some(HandoffAnswer::Failed("disk full".into()));
    char(&mut d, 'c');
    shows(&d, "disk full");
    shows(&d, "c continue here");
}

#[test]
fn a_loop_elsewhere_is_stopped_only_after_a_second_yes() {
    let mut looping = holder("metawork", HolderPhase::Idle);
    looping.wakeups = 1;
    let mut d = viewing(looping);
    char(&mut d, 'c');
    shows(
        &d,
        "MetaWork has a loop or scheduled wake-up running in this session.",
    );
    shows(
        &d,
        "Continuing here stops it. It will not restart by itself.",
    );
    shows(&d, "enter continue here · esc cancel");
    press(&mut d, KeyCode::Esc);
    hides(&d, "scheduled wake-up");
    assert_eq!(count(&d, &Logged::Request(OTHER.into())), 0);
    char(&mut d, 'c');
    press(&mut d, KeyCode::Enter);
    assert_eq!(count(&d, &Logged::Request(OTHER.into())), 1);
    hand_over_with(&mut d, None);
    assert!(writable(&d));
}

#[test]
fn syncing_shows_a_card_reads_again_when_the_disk_moved_and_ignores_repairs() {
    let mut d = shared("");
    d.kernel.share.hold_jobs = true;
    d.kernel.share.wrote = Wrote::Repaired;
    choose_other(&mut d);
    shows(&d, share_text::OPENING);
    let mut grown = turn(1);
    grown.extend(turn(2));
    d.kernel.share.written_before_confirm.push_back(grown);
    assert!(d.kernel.finish_held_job());
    d.drain();
    shows(&d, share_text::SYNCING_TITLE);
    shows(&d, share_text::SYNCING);
    hides(&d, metacodes_tui::view::PLACEHOLDER);
    char(&mut d, 'x');
    press(&mut d, KeyCode::Enter);
    let mut confirms = 0;
    while let Some((_, job)) = d.kernel.share.held.front() {
        confirms += usize::from(matches!(job, Job::ConfirmSynced { .. }));
        assert!(!writable(&d));
        d.kernel.finish_held_job();
        d.drain();
    }
    assert_eq!(confirms, 2);
    assert!(writable(&d));
    shows(&d, "answer 2");
    hides(&d, "just wrote new content");
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    unharmed(&d);
}

fn released_there() -> Driver {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    disk(&mut d, OTHER).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    d
}

#[test]
fn after_a_release_nothing_takes_the_lock_until_enter() {
    let mut d = released_there();
    shows(&d, "MetaWork released this session. You can continue here.");
    shows(&d, metacodes_tui::view::PLACEHOLDER);
    hides(&d, "In use in MetaWork");
    for _ in 0..10 {
        wait(&mut d, attach::VIEW_PROBE);
    }
    d.event(Event::Paste("half a thought".into()));
    assert_eq!(opens(&d), 0);
    assert!(!d.state.share.ready());
    unharmed(&d);
}

#[test]
fn a_message_sent_after_a_release_goes_out_once_the_lock_is_held() {
    let mut d = released_there();
    send(&mut d, "run the tests");
    assert!(writable(&d));
    assert_eq!(opens(&d), 1);
    assert_eq!(d.kernel.inputs, vec!["run the tests".to_string()]);
    hides(&d, "released this session");
    unharmed(&d);
}

#[test]
fn a_message_is_kept_back_when_new_content_arrived_just_before_the_lock() {
    let mut d = released_there();
    let mut grown = turn(1);
    grown.extend(turn(2));
    d.kernel.share.written_before_confirm.push_back(grown);
    send(&mut d, "run the tests");
    assert!(writable(&d));
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    assert_eq!(d.state.composer.text(), "run the tests");
    shows(&d, "answer 2");
    shows(
        &d,
        "MetaWork just wrote new content; it is loaded above. Your message was not sent.",
    );
    press(&mut d, KeyCode::Enter);
    assert_eq!(d.kernel.inputs, vec!["run the tests".to_string()]);
    unharmed(&d);
}

#[test]
fn a_message_comes_back_when_the_session_cannot_be_opened() {
    for (refusal, held, expected) in [
        (
            OpenRefusal::InUse,
            Some(holder("metawork", HolderPhase::Syncing)),
            "In use in MetaWork",
        ),
        (OpenRefusal::HandingOver, None, "Being handed over"),
        (
            OpenRefusal::Failed("CHECKPOINT_IO".into()),
            None,
            "Could not load the latest content",
        ),
    ] {
        let mut d = released_there();
        d.kernel.share.hold_jobs = true;
        send(&mut d, "run the tests");
        shows(&d, share_text::OPENING);
        d.kernel.share.hold_jobs = false;
        d.kernel.share.open_refusals.push_back(refusal.clone());
        disk(&mut d, OTHER).holder = held;
        d.kernel.finish_held_job();
        d.drain();
        shows(&d, expected);
        shows(&d, "Draft kept: \"run the tests\"");
        assert_eq!(d.kernel.inputs, Vec::<String>::new());
        disk(&mut d, OTHER).holder = None;
        if matches!(refusal, OpenRefusal::Failed(_)) {
            char(&mut d, 'r');
            assert!(writable(&d));
        } else {
            wait(&mut d, attach::VIEW_PROBE);
        }
        assert_eq!(d.state.composer.text(), "run the tests", "{refusal:?}");
        unharmed(&d);
    }
}

#[test]
fn a_message_comes_back_when_the_latest_content_cannot_be_loaded() {
    let mut d = released_there();
    d.kernel
        .share
        .confirm_errors
        .push_back("CHECKPOINT_IO: disk full".into());
    d.event(Event::Paste("typed first".into()));
    press(&mut d, KeyCode::Enter);
    shows(&d, "Could not load the latest content");
    shows(
        &d,
        "Could not load the session. Press r to try again. (CHECKPOINT_IO: disk full)",
    );
    shows(&d, "Draft kept: \"typed first\"");
    assert_eq!(count(&d, &Logged::Release(OTHER.into())), 1);
    char(&mut d, 'r');
    assert!(writable(&d));
    assert_eq!(d.state.composer.text(), "typed first");
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    unharmed(&d);
}

#[test]
fn a_read_failure_while_syncing_drops_the_session() {
    let mut d = shared("");
    d.kernel
        .share
        .read_errors
        .push_back("transcript_unreadable".into());
    choose_other(&mut d);
    assert_eq!(count(&d, &Logged::Release(OTHER.into())), 1);
    assert_eq!(
        d.kernel.share.bound,
        Bound::None {
            viewing: OTHER.into()
        }
    );
    shows(&d, "Could not load the latest content");
    shows(&d, "r retry · f fork · esc back · ⌃c exit");
    char(&mut d, 'r');
    assert!(writable(&d));
    shows(&d, "answer 1");
    unharmed(&d);
}

#[test]
fn sending_waits_while_the_read_only_history_is_still_loading() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.hold_jobs = true;
    let mut grown = turn(1);
    grown.extend(turn(2));
    disk(&mut d, OTHER).write(grown);
    disk(&mut d, OTHER).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    send(&mut d, "run the tests");
    shows(&d, share_text::SYNCING_TITLE);
    assert_eq!(d.state.composer.text(), "run the tests");
    assert_eq!(opens(&d), 0);
    d.kernel.share.hold_jobs = false;
    d.kernel.finish_held_job();
    d.drain();
    shows(&d, "answer 2");
    press(&mut d, KeyCode::Enter);
    assert_eq!(d.kernel.inputs, vec!["run the tests".to_string()]);
    unharmed(&d);
}

#[test]
fn an_idle_holder_gives_way_and_keeps_the_draft() {
    let mut d = shared("");
    d.event(Event::Paste("run the tests again and".into()));
    wait(&mut d, attach::HANDOFF_POLL);
    their_request(&mut d);
    d.kernel.share.hold_jobs = true;
    wait(&mut d, attach::HANDOFF_POLL);
    shows(&d, "Handing over to MetaWork…");
    press(&mut d, KeyCode::Enter);
    char(&mut d, '!');
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    d.kernel.share.hold_jobs = false;
    d.kernel.finish_held_job();
    d.drain();
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 1);
    shows(&d, "Handing over to MetaWork…");
    shows(&d, "question 7");
    let mine = disk(&mut d, OWN);
    mine.request = None;
    mine.holder = Some(holder("metawork", HolderPhase::Syncing));
    wait(&mut d, attach::VIEW_PROBE);
    hides(&d, "c continue here");
    disk(&mut d, OWN).holder = Some(holder("metawork", HolderPhase::Idle));
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "○ Continued in MetaWork");
    shows(
        &d,
        "Read-only here. Your draft is kept. Press c to continue here.",
    );
    shows(&d, "Draft kept: \"run the tests again and!\"");
    char(&mut d, 'c');
    disk(&mut d, OWN).holder = None;
    wait(&mut d, attach::TAKEOVER_PROBE);
    assert!(writable(&d));
    assert_eq!(d.state.composer.text(), "run the tests again and!");
    unharmed(&d);
}

#[test]
fn a_holder_with_waiting_work_or_an_open_panel_declines() {
    let declined = |d: &mut Driver, reason: HostReason| {
        their_request(d);
        wait(d, attach::HANDOFF_POLL);
        assert_eq!(
            count(d, &Logged::Decline(RequestId::new(THEIRS), reason)),
            1,
            "{:?}",
            d.kernel.share.log
        );
        assert!(d.state.share.ready());
        assert_eq!(
            d.kernel
                .share
                .starts(|job| matches!(job, Job::PrepareYield { .. })),
            0
        );
    };

    let mut d = shared("");
    send(&mut d, "/resume");
    d.state.queued.push(metacodes_tui::app::Queued {
        local: 99,
        text: "third".into(),
        sent: false,
        input_id: None,
    });
    declined(&mut d, HostReason::Queue);

    let mut d = shared("");
    d.state.picker = Some(
        metacodes_tui::app::model_picker::Picker::open_with_remembered(
            None,
            &std::collections::BTreeMap::new(),
        ),
    );
    declined(&mut d, HostReason::Busy);

    let mut d = shared("");
    d.state.pending_cron.push_back("check the build".into());
    d.state.info.unbound = Some("no model".into());
    declined(&mut d, HostReason::Queue);
}

#[test]
fn a_holder_told_to_retry_stays_and_asks_again_a_second_later() {
    let mut d = shared("");
    d.kernel.share.prepared.push_back(Prepared::RetryLater);
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(writable(&d));
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 0);
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 1);
}

#[test]
fn a_request_withdrawn_while_preparing_leaves_the_session_here() {
    let mut d = shared("");
    d.kernel.share.withdrawn_while_preparing = true;
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(count(&d, &Logged::AbortYield), 1);
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 0);
    assert!(writable(&d));
    send(&mut d, "still mine");
    assert_eq!(d.kernel.inputs, vec!["still mine".to_string()]);
    unharmed(&d);
}

#[test]
fn a_busy_engine_leaves_the_session_here() {
    let mut d = shared("");
    d.kernel
        .share
        .prepared
        .push_back(Prepared::NotReady(Refusal::Busy(BusyReason::BackgroundJob)));
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(writable(&d));
    hides(&d, "Not released");
}

#[test]
fn both_sides_can_go_on_when_a_handoff_falls_through() {
    let mut d = shared("");
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    shows(&d, "Handing over to MetaWork…");
    disk(&mut d, OWN).request = None;
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "MetaWork did not take over. You can continue here.");
    send(&mut d, "carry on");
    assert_eq!(d.kernel.inputs, vec!["carry on".to_string()]);
    unharmed(&d);

    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    char(&mut d, 'c');
    disk(&mut d, OTHER).holder = None;
    press(&mut d, KeyCode::Esc);
    shows(
        &d,
        "MetaWork had already released this session. You can continue here.",
    );
    assert_eq!(opens(&d), 0);

    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    char(&mut d, 'c');
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Yielding));
    press(&mut d, KeyCode::Esc);
    disk(&mut d, OTHER).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "MetaWork had already released this session.");
}

#[test]
fn a_loop_ends_with_the_handover_and_says_so() {
    let mut d = shared("");
    d.state.loop_remaining = Some(3);
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(count(&d, &Logged::Poll(1)) >= 1);
    assert_eq!(d.state.loop_remaining, None);
    shows(&d, "Loop stopped: this session was continued in MetaWork.");

    let mut d = shared("");
    d.kernel.share.engine_wakeups = 2;
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    shows(
        &d,
        "Scheduled wake-up cancelled: this session was continued in MetaWork.",
    );
}

#[test]
fn a_holder_that_crashed_gives_the_box_and_the_draft_back() {
    let mut d = shared("");
    d.event(Event::Paste("half a thought".into()));
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    disk(&mut d, OWN).request = None;
    disk(&mut d, OWN).holder = Some(busy("metawork", BusyReason::Run));
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "Draft kept: \"half a thought\"");
    disk(&mut d, OWN).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    hides(&d, "Draft kept");
    assert_eq!(d.state.composer.text(), "half a thought");
    shows(&d, "MetaWork released this session. You can continue here.");
}

const NOT_FOUND: &str = "InvalidArgument: no saved session with this id in this directory";

#[test]
fn a_session_the_engine_cannot_find_is_not_called_deleted() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.unreachable = true;
    char(&mut d, 'c');
    for _ in 0..3 {
        shows(&d, "○ Session unavailable");
        shows(
            &d,
            "The session was not found, or it cannot be read; check permissions.",
        );
        hides(&d, "deleted");
        hides(&d, "c continue here");
        hides(&d, "f fork");
        shows(&d, "Press r to check again, or esc to start a new session.");
        shows(&d, "r refresh · esc back · ⌃c exit");
        wait(&mut d, attach::VIEW_PROBE);
    }
    d.kernel.share.unreachable = false;
    char(&mut d, 'r');
    shows(&d, "○ In use in MetaWork");
    hides(&d, "not found");

    d.kernel.share.fork_error = Some(ForkFailure::Failed(NOT_FOUND.into()));
    char(&mut d, 'f');
    shows(
        &d,
        "Fork failed: session not found, or it cannot be read; check permissions.",
    );
    hides(&d, "no saved session");
    assert_eq!(
        share_text::load_failed(NOT_FOUND),
        "Could not load the session. Press r to try again. (session not found, or it cannot be read; check permissions)"
    );
    unharmed(&d);
}

#[test]
fn the_reason_a_request_failed_stays_while_the_session_is_still_seen_elsewhere() {
    let dir = "/work/sessions/0001";
    let refused = format!(
        "CoreError: {}",
        mark_denied("this process may not read them", dir)
    );
    for (answer, told) in [
        (
            HandoffAnswer::NotFound,
            "session not found, or it cannot be read; check permissions".to_string(),
        ),
        (
            HandoffAnswer::Failed(refused),
            format!("no permission to read {dir}: CoreError: this process may not read them"),
        ),
    ] {
        let mut d = viewing(holder("metawork", HolderPhase::Idle));
        d.kernel.share.handoff_answer = Some(answer);
        char(&mut d, 'c');
        for _ in 0..3 {
            shows(&d, "○ In use in MetaWork");
            shows(&d, &told);
            shows(
                &d,
                "c continue here · f fork · r refresh · esc back · ⌃c exit",
            );
            hides(&d, "deleted");
            hides(&d, "session_access_denied");
            wait(&mut d, attach::VIEW_PROBE);
        }
        char(&mut d, 'r');
        hides(&d, &told);
        unharmed(&d);
    }
}

#[test]
fn a_long_directory_is_shown_whole_on_the_card() {
    let dir = format!(
        "/work/{}/{}",
        "0123456789abcdef".repeat(4),
        "long/".repeat(12)
    );
    let refused = format!("CoreError: {}", mark_denied("refused", &dir));
    let whole = |d: &Driver| {
        let shown: String = screen(d).split_whitespace().collect();
        assert!(shown.contains(&dir), "{dir} not in\n{}", screen(d));
    };
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.fork_error = Some(ForkFailure::Failed(refused.clone()));
    char(&mut d, 'f');
    whole(&d);
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.handoff_answer = Some(HandoffAnswer::Failed(refused.clone()));
    char(&mut d, 'c');
    whole(&d);
    d.kernel.share.probe_error = Some(refused);
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "○ Session unavailable");
    whole(&d);
}

#[test]
fn a_deleted_session_can_only_be_left() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.disk.remove(OTHER);
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "○ Session deleted");
    shows(&d, "This session was deleted in another app.");
    hides(&d, "c continue here");
    hides(&d, "f fork");
    char(&mut d, 'c');
    char(&mut d, 'f');
    assert_eq!(count(&d, &Logged::Request(OTHER.into())), 0);
    press(&mut d, KeyCode::Esc);
    assert!(writable(&d));
    unharmed(&d);
}

#[test]
fn a_session_that_is_out_of_reach_is_checked_again_and_never_called_deleted() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.unreachable = true;
    for _ in 0..4 {
        wait(&mut d, attach::VIEW_PROBE);
        hides(&d, "Session deleted");
    }
    shows(&d, "○ Checking…");
    shows(&d, "Read-only here until the session state is confirmed.");
    hides(&d, "c continue here");
    d.kernel.share.unreachable = false;
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "In use in MetaWork");
    shows(&d, "c continue here");
    unharmed(&d);
}

#[test]
fn a_request_for_a_session_that_is_out_of_reach_says_so_and_keeps_checking() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.unreachable = true;
    char(&mut d, 'c');
    assert_eq!(count(&d, &Logged::Request(OTHER.into())), 1);
    hides(&d, "Session deleted");
    shows(&d, "○ Session unavailable");
    d.kernel.share.unreachable = false;
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "c continue here");
    unharmed(&d);
}

#[test]
fn a_session_that_may_not_be_read_any_more_says_which_directory_and_comes_back() {
    let refused = format!(
        "CoreError: {}",
        mark_denied("this process may not read them", "/work/sessions/0001")
    );
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.handoff_answer = Some(HandoffAnswer::Failed(refused.clone()));
    d.kernel.share.probe_error = Some(refused.clone());
    char(&mut d, 'c');
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "○ Session unavailable");
    shows(&d, "No permission to read /work/sessions/0001.");
    shows(&d, "Press r to check again, or esc to start a new session.");
    hides(&d, "session_access_denied");
    hides(&d, "CoreError");
    d.kernel.share.probe_error = None;
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "c continue here");

    d.kernel.share.denied = true;
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "No permission to read its saved files.");
    d.kernel.share.denied = false;
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "c continue here");

    d.kernel.share.fork_error = Some(ForkFailure::Failed(refused.clone()));
    char(&mut d, 'f');
    shows(
        &d,
        "Fork failed: no permission to read /work/sessions/0001: CoreError: this process may not read them.",
    );
    assert_eq!(
        share_text::load_failed(&refused),
        "Could not load the session. Press r to try again. (no permission to read /work/sessions/0001: CoreError: this process may not read them)"
    );
    unharmed(&d);
}

#[test]
fn commands_waiting_behind_a_session_in_use_elsewhere_are_not_mixed_into_the_draft() {
    let mut d = choosing_with_one_more_thing_queued();
    send(&mut d, "/compact");
    send(&mut d, "and this");
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    d.advance(4);
    shows(&d, "In use in MetaWork");
    shows(&d, "/compact was cancelled");
    assert_eq!(d.state.share.draft(), Some("one more thing\n\nand this"));
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
    unharmed(&d);
}

#[test]
fn new_content_follows_at_the_bottom_and_waits_while_scrolled_up() {
    let mut d = viewing(busy("metawork", BusyReason::Run));
    let mut grown = turn(1);
    grown.extend((2..20).flat_map(turn));
    disk(&mut d, OTHER).write(grown.clone());
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "answer 19");
    shows(&d, "Loaded 36 new messages.");
    assert_eq!(
        d.kernel
            .share
            .starts(|job| matches!(job, Job::Read { offset: 1, .. })),
        1
    );
    press(&mut d, KeyCode::PageUp);
    let before: Vec<String> = d.rows().into_iter().take(10).collect();
    grown.extend(turn(20));
    disk(&mut d, OTHER).write(grown);
    wait(&mut d, attach::VIEW_PROBE);
    let after: Vec<String> = d.rows().into_iter().take(10).collect();
    assert_eq!(before, after);
    shows(&d, "↓ 2 new messages");
    hides(&d, "answer 20");
    press(&mut d, KeyCode::PageDown);
    press(&mut d, KeyCode::PageDown);
    shows(&d, "answer 20");
    hides(&d, "↓ 2 new messages");
}

#[test]
fn a_rewound_history_is_replayed_and_said() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    let mut grown = turn(1);
    grown.extend(turn(2));
    disk(&mut d, OTHER).write(grown);
    wait(&mut d, attach::VIEW_PROBE);
    let mut rewritten = turn(1);
    rewritten.extend(turn(3));
    disk(&mut d, OTHER).write(rewritten);
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "answer 3");
    hides(&d, "answer 2");
    shows(&d, "History changed in MetaWork.");
    disk(&mut d, OTHER).write(turn(1));
    wait(&mut d, attach::VIEW_PROBE);
    hides(&d, "answer 3");
    shows(&d, "answer 1");
}

#[test]
fn an_unreadable_update_keeps_the_old_content_and_is_retried() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    let mut grown = turn(1);
    grown.extend(turn(2));
    disk(&mut d, OTHER).write(grown);
    d.kernel
        .share
        .read_errors
        .push_back("transcript_unreadable".into());
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "Cannot load the latest messages. Retrying…");
    shows(&d, "answer 1");
    wait(&mut d, attach::VIEW_PROBE);
    hides(&d, "Retrying");
    shows(&d, "answer 2");
}

#[test]
fn a_tool_call_without_a_result_says_so_until_the_result_comes() {
    let mut d = shared("");
    let mut cut = turn(1);
    cut.push(called("toolu_1"));
    disk(&mut d, OTHER).write(cut.clone());
    disk(&mut d, OTHER).holder = Some(busy("metawork", BusyReason::Run));
    choose_other(&mut d);
    shows(&d, "sleep 60");
    shows(&d, share_text::NO_RESULT);
    assert!(d.state.live_cards.is_empty());
    cut.push(returned("toolu_1"));
    disk(&mut d, OTHER).write(cut);
    wait(&mut d, attach::VIEW_PROBE);
    hides(&d, share_text::NO_RESULT);
    shows(&d, "Ran 1 shell command");
    assert_eq!(
        d.state
            .transcript
            .cells()
            .iter()
            .filter(|c| c.tool.is_some())
            .count(),
        1
    );
}

fn with_goal(status: &str, anchored: impl Fn(&Disk) -> Option<ContentId>) -> Driver {
    let mut d = shared("");
    d.kernel.saved_goals.insert(
        OTHER.into(),
        Some(serde_json::json!({
            "id": "0123456789abcdef01234567",
            "objective": "ship it",
            "status": status,
            "token_budget": null,
            "tokens_used": 0,
        })),
    );
    d.kernel.share.anchor = anchored(&d.kernel.share.disk[OTHER]);
    choose_other(&mut d);
    assert!(writable(&d));
    d
}

fn paused(d: &Driver) -> bool {
    d.kernel
        .calls
        .contains(&Call::Goal(GoalCall::Action(GoalAction::Pause)))
}

#[test]
fn a_goal_is_paused_unless_the_anchor_matches_what_was_opened() {
    let d = with_goal("active", |disk| Some(disk.content_id()));
    assert!(!paused(&d));
    assert_eq!(d.state.goal_status.as_deref(), Some("active"));
    hides(&d, "Goal paused");

    for anchor in [Some(ContentId::new("other")), None] {
        let d = with_goal("active", |_| anchor.clone());
        assert!(paused(&d), "{anchor:?}");
        assert_eq!(d.state.goal_status.as_deref(), Some("paused"));
        shows(
            &d,
            "Goal paused: this session may have been continued elsewhere. /goal resume to continue it.",
        );
    }

    let d = with_goal("complete", |_| None);
    assert!(!paused(&d));
    hides(&d, "Goal paused");
}

#[test]
fn the_anchor_follows_goal_changes_turns_and_the_handover() {
    let mut d = shared("");
    send(&mut d, "/goal set ship it");
    let first = d.kernel.share.anchor.clone();
    assert_eq!(first, Some(d.kernel.share.disk[OWN].content_id()));
    send(&mut d, "work");
    let second = d.kernel.share.anchor.clone();
    assert_ne!(first, second);
    assert_eq!(second, Some(d.kernel.share.disk[OWN].content_id()));
    d.kernel.share.anchor = None;
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(
        d.kernel.share.anchor,
        Some(d.kernel.share.disk[OWN].content_id())
    );
}

#[test]
fn the_anchor_follows_a_compaction_and_a_shell_command() {
    let mut d = shared("");
    d.kernel.compact_report = Some(metacodes_tui::kernel::CompactReport::default());
    send(&mut d, "/goal set ship it");
    for line in ["/compact", "!ls"] {
        d.kernel.share.anchor = None;
        send(&mut d, line);
        assert_eq!(
            d.kernel.share.anchor,
            Some(d.kernel.share.disk[OWN].content_id()),
            "{line}"
        );
    }
}

#[test]
fn a_title_still_awaited_at_the_handover_is_awaited_again_after_the_next_turn() {
    let mut d = shared("");
    d.state.auto_title_ever_armed = false;
    send(&mut d, "first question");
    assert!(d.state.auto_title_pending);
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(!d.state.auto_title_pending);
    disk(&mut d, OWN).request = None;
    wait(&mut d, attach::VIEW_PROBE);
    send(&mut d, "second question");
    assert!(d.state.auto_title_pending);
    unharmed(&d);
}

#[test]
fn a_failed_compaction_keeps_the_session_here_and_its_words() {
    let mut d = shared("");
    d.kernel.compact_failure = Some("CoreError: summary refused".into());
    d.kernel.compact_held = true;
    their_request(&mut d);
    send(&mut d, "/compact");
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(count(&d, &Logged::Poll(0)), 0);
    d.kernel.release_compact();
    d.drain();
    shows(&d, "/compact failed: CoreError: summary refused");
    assert!(writable(&d));
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 1);
    unharmed(&d);
}

#[test]
fn a_failed_turn_ends_the_loop_and_the_session_can_then_be_handed_over() {
    let mut d = shared("await-input\nend failed boom\n");
    send(&mut d, "/goal set ship it");
    send(&mut d, "/goal run 3");
    d.advance(1);
    assert_eq!(d.state.loop_remaining, None);
    shows(&d, "[loop continuation stopped]");
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(count(&d, &Logged::Poll(0)) >= 1);
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 1);
    hides(&d, "Loop stopped: this session");
}

#[test]
fn a_paused_goal_holds_back_the_box_until_the_pause_is_done() {
    let mut d = released_there();
    d.kernel.saved_goals.insert(
        OTHER.into(),
        Some(serde_json::json!({"objective": "x", "status": "active"})),
    );
    send(&mut d, "run the tests");
    let at = |wanted: &dyn Fn(&Call) -> bool| d.kernel.calls.iter().position(wanted);
    assert!(at(&|c| *c == Call::Goal(GoalCall::Action(GoalAction::Pause))).is_some());
    assert_eq!(d.kernel.inputs, vec!["run the tests".to_string()]);
    let goal = screen(&d).find("Goal paused").expect("goal line");
    let sent = screen(&d).rfind("run the tests").expect("sent line");
    assert!(goal < sent, "{}", screen(&d));
}

#[test]
fn release_leaves_the_session_free_and_the_next_message_takes_it_back() {
    let mut d = shared("");
    send(&mut d, "/release");
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 1);
    shows(
        &d,
        "Released. This session can now be continued in another app.",
    );
    shows(&d, "Send a message to continue here.");
    shows(&d, metacodes_tui::view::PLACEHOLDER);
    hides(&d, "did not take over");
    wait(&mut d, attach::VIEW_PROBE);
    send(&mut d, "back again");
    assert_eq!(d.kernel.inputs, vec!["back again".to_string()]);
    unharmed(&d);
}

#[test]
fn release_during_a_reply_is_refused_with_the_reason() {
    let mut d = shared("await-input\nassistant working\nassistant still\nend");
    send(&mut d, "go");
    assert!(d.state.is_generating());
    send(&mut d, "/release");
    shows(&d, "Not released: a reply is still running.");
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 0);

    let mut d = shared("");
    d.kernel
        .share
        .prepared
        .push_back(Prepared::NotReady(Refusal::Busy(BusyReason::BackgroundJob)));
    send(&mut d, "/release");
    shows(&d, "Not released: background tasks are still running");
    assert!(writable(&d));
}

fn leave(d: &mut Driver) -> Option<String> {
    attach::leave(
        &mut d.state,
        &mut d.kernel,
        attach::EXIT_WAIT,
        &mut |_, wait| {
            std::thread::sleep(wait);
            false
        },
    )
}

#[test]
fn leaving_warns_when_the_last_turn_was_not_shared() {
    let mut d = shared("");
    let unsaved = Prepared::NotReady(Refusal::ShareCopyUnsaved);
    d.kernel.share.prepared.push_back(unsaved.clone());
    assert_eq!(
        leave(&mut d).expect("warning"),
        "Warning: the last turn could not be saved to the shared session folder.\nOther apps will not see it. (share_copy_unsaved)"
    );
    d.kernel
        .share
        .prepared
        .push_back(Prepared::NotReadyUnsaved(Refusal::Busy(
            BusyReason::BackgroundJob,
        )));
    assert_eq!(
        leave(&mut d).expect("warning"),
        "Warning: the last turn could not be saved to the shared session folder.\nOther apps will not see it. (share_copy_unsaved)"
    );
    for quiet in [
        Prepared::NotReady(Refusal::Busy(BusyReason::BackgroundJob)),
        Prepared::RetryLater,
        Prepared::Ready {
            wakeups: 0,
            content_id: ContentId::new("x"),
        },
    ] {
        d.kernel.share.prepared.push_back(quiet);
        assert_eq!(leave(&mut d), None);
    }

    send(&mut d, "/goal set ship it");
    d.kernel.share.goal_save_error = Some("disk full".into());
    d.kernel.share.anchor = None;
    assert_eq!(
        leave(&mut d).as_deref(),
        Some("Warning: the goal could not be saved: disk full.")
    );
    assert_eq!(d.kernel.share.anchor, None);
    d.kernel.share.prepared.push_back(unsaved);
    let both = leave(&mut d).expect("warnings");
    assert_eq!(both.lines().count(), 3, "{both}");
}

#[test]
fn leaving_during_a_reply_anchors_the_goal_at_what_the_stopped_turn_left_on_disk() {
    use metacodes_tui::kernel::Kernel;
    let mut d = shared("await-input\nassistant working\nassistant still\nend");
    send(&mut d, "/goal set ship it");
    let before = d.kernel.share.anchor.clone();
    send(&mut d, "go");
    assert!(d.state.is_generating());
    d.kernel.abort();
    assert_eq!(leave(&mut d), None);
    let on_disk = disk(&mut d, OWN).content_id();
    assert_ne!(before, Some(on_disk.clone()));
    assert_eq!(d.kernel.share.anchor, Some(on_disk));

    let goal = d.kernel.saved_goals[OWN].clone();
    let content = d.kernel.share.disk[OWN].messages.clone();
    for (written_elsewhere, expected) in [(false, "active"), (true, "paused")] {
        let mut again = shared("");
        again.kernel.saved_goals.insert(OTHER.into(), goal.clone());
        again.kernel.share.anchor = d.kernel.share.anchor.clone();
        let mut content = content.clone();
        if written_elsewhere {
            content.extend(turn(9));
        }
        disk(&mut again, OTHER).write(content);
        choose_other(&mut again);
        assert_eq!(again.state.goal_status.as_deref(), Some(expected));
        assert_eq!(paused(&again), written_elsewhere);
    }
}

#[test]
fn leaving_gives_up_at_once_when_told_and_at_the_limit_otherwise_without_an_anchor() {
    use metacodes_tui::kernel::Kernel;
    let mut d = shared("");
    send(&mut d, "/goal set ship it");
    d.kernel.share.anchor = None;
    d.kernel.share.exit_hangs = true;
    let started = std::time::Instant::now();
    assert_eq!(
        attach::leave(
            &mut d.state,
            &mut d.kernel,
            attach::EXIT_WAIT,
            &mut |_, _| true
        ),
        None
    );
    assert!(started.elapsed() < attach::EXIT_WAIT / 2);
    assert_eq!(d.kernel.share.anchor, None);

    let exit =
        d.kernel
            .settle_for_exit(&ExitClock::fixed(Duration::from_millis(60)), &mut |wait| {
                std::thread::sleep(wait);
                false
            });
    assert_eq!(exit, metacodes_tui::kernel::share::Exit::Unfinished);
    assert_eq!(d.kernel.share.anchor, None);
}

#[test]
fn a_slow_exit_says_what_it_waits_for_after_half_a_second() {
    let mut d = shared("");
    d.kernel.share.exit_hangs = true;
    let started = std::time::Instant::now();
    let mut first_hint = None;
    let warning = attach::leave(
        &mut d.state,
        &mut d.kernel,
        attach::EXIT_WAIT,
        &mut |state, wait| {
            let hint = state.exit_hint();
            assert!(hint.is_none() || started.elapsed() >= attach::SAVING_AFTER);
            first_hint = hint;
            std::thread::sleep(wait);
            hint.is_some()
        },
    );
    assert_eq!(warning, None);
    assert_eq!(first_hint, Some("Saving before exit… · ctrl+c exit now"));
    shows(&d, "Saving before exit… · ctrl+c exit now");
}

#[test]
fn leaving_while_the_session_is_being_handed_over_does_not_call_the_goal_unsaved() {
    let mut d = shared("");
    send(&mut d, "/goal set ship it");
    their_request(&mut d);
    d.kernel.share.hold_jobs = true;
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(d.state.share.yielding().is_some());
    d.kernel.share.bound = Bound::Session {
        syncing: false,
        yielding: true,
    };
    assert_eq!(leave(&mut d), None);
    assert_eq!(count(&d, &Logged::AbortYield), 1);
}

#[test]
fn leaving_while_asking_withdraws_the_request() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    char(&mut d, 'c');
    assert_eq!(leave(&mut d), None);
    assert_eq!(cancels(&d), 1);
    assert_eq!(count(&d, &Logged::ExitSettled), 0);
}

#[test]
fn the_screen_scrolls_and_quits_while_a_session_opens() {
    let mut d = shared("");
    d.kernel.share.hold_jobs = true;
    d.kernel.history = (0..40).flat_map(turn).collect();
    for n in 0..40 {
        d.state.echo_user(&format!("line {n}"));
    }
    choose_other(&mut d);
    shows(&d, share_text::OPENING);
    press(&mut d, KeyCode::PageUp);
    hides(&d, "line 39");
    send(&mut d, "/resume");
    assert_eq!(opens(&d), 1);
    d.event(key_with(KeyCode::Char('c'), KeyModifiers::CONTROL));
    d.event(key_with(KeyCode::Char('c'), KeyModifiers::CONTROL));
    assert!(d.quit);
    unharmed(&d);
}

#[test]
fn a_message_typed_while_another_session_opens_stays_in_the_box() {
    let mut d = shared("");
    d.kernel.share.hold_jobs = true;
    choose_other(&mut d);
    send(&mut d, "for the new one");
    assert_eq!(d.state.composer.text(), "for the new one");
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    d.kernel.share.hold_jobs = false;
    while d.kernel.finish_held_job() {
        d.drain();
    }
    assert!(writable(&d));
    assert_eq!(d.state.composer.text(), "for the new one");
}

#[test]
fn status_codes_lead_to_reading_or_to_a_handover() {
    for (status, expected) in [
        (23, "○ In use in MetaWork"),
        (37, "○ Being handed over"),
        (4242, "○ In use in MetaWork"),
    ] {
        let mut d = shared("");
        d.kernel.share.hold_jobs = true;
        choose_other(&mut d);
        d.kernel.share.hold_jobs = false;
        d.kernel
            .share
            .open_refusals
            .push_back(open_refusal(status, "refused".into()));
        if status != 37 {
            disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
        }
        d.kernel.finish_held_job();
        d.drain();
        shows(&d, expected);
        shows(&d, "answer 1");
        hides(&d, "Could not open");
        assert_eq!(opens(&d), 1, "{status}");
    }
}

#[test]
fn an_open_that_fails_outright_keeps_the_current_session() {
    let mut d = shared("");
    d.kernel
        .share
        .open_refusals
        .push_back(OpenRefusal::Failed("CoreError: broken".into()));
    choose_other(&mut d);
    shows(
        &d,
        "Could not open 'their work': CoreError: broken. You are still in the session you had open.",
    );
    assert!(writable(&d));
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OWN));
}

const MOVING: &str =
    "saved sessions are being moved to the shared directory; try again in a moment";

#[test]
fn a_session_chosen_while_sessions_move_leads_back_to_the_list_and_opens_later() {
    let mut d = shared("");
    d.kernel
        .share
        .open_refusals
        .push_back(OpenRefusal::Busy(MOVING.into()));
    choose_other(&mut d);
    shows(&d, "Resume a session");
    shows(&d, MOVING);
    hides(&d, "Could not open");
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OWN));

    press(&mut d, KeyCode::Enter);
    assert!(writable(&d));
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OTHER));
    shows(&d, "answer 1");
    unharmed(&d);

    send(&mut d, "/resume");
    hides(&d, MOVING);
}

#[test]
fn messages_queued_behind_a_session_that_is_being_moved_go_back_to_the_box() {
    let mut d = choosing_with_one_more_thing_queued();
    send(&mut d, "/compact");
    d.kernel
        .share
        .open_refusals
        .push_back(OpenRefusal::Busy(MOVING.into()));
    d.advance(4);
    shows(&d, "Resume a session");
    shows(&d, MOVING);
    press(&mut d, KeyCode::Esc);
    assert_eq!(d.state.composer.text(), "one more thing");
    shows(&d, "/compact was cancelled");
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OWN));
    unharmed(&d);
}

#[test]
fn a_session_named_at_startup_while_sessions_move_says_so_and_opens_from_the_list() {
    let mut d = shared("");
    d.kernel
        .share
        .open_refusals
        .push_back(OpenRefusal::Busy(MOVING.into()));
    d.kernel.share.bound = Bound::None {
        viewing: OTHER.into(),
    };
    d.kernel.resume_id = Some(OTHER.into());
    let fx = attach::start_up(&mut d.state, named_at_startup());
    d.apply_effects(fx);
    d.drain();
    shows(&d, &format!("Could not open 'their work': {MOVING}."));
    shows(&d, "Resume a session");
    assert!(!writable(&d));
    assert_eq!(d.kernel.inputs, Vec::<String>::new());

    press(&mut d, KeyCode::Enter);
    assert!(writable(&d));
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OTHER));
    shows(&d, "answer 1");
    unharmed(&d);
}

#[test]
fn the_tab_title_is_marked_only_while_reading() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    let shown = |d: &Driver| {
        title::marked(
            &title::compose_for("p", d.state.session_title.as_deref(), title::Phase::Idle),
            d.state.share.read_only(),
        )
    };
    assert_eq!(shown(&d), "[read-only] their work · metacodes");
    disk(&mut d, OTHER).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(shown(&d), "their work · metacodes");
}

#[test]
fn a_fork_opens_a_copy_with_the_draft() {
    let mut d = shared("");
    d.event(Event::Paste("half a thought".into()));
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    disk(&mut d, OWN).request = None;
    disk(&mut d, OWN).holder = Some(holder("metawork", HolderPhase::Idle));
    wait(&mut d, attach::VIEW_PROBE);
    char(&mut d, 'f');
    assert!(writable(&d));
    assert_eq!(d.state.session_title.as_deref(), Some("my work (fork)"));
    assert_ne!(d.kernel.resume_id.as_deref(), Some(OWN));
    assert_eq!(d.state.composer.text(), "half a thought");
    shows(&d, "answer 7");
    unharmed(&d);

    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.fork_error = Some(ForkFailure::Failed("disk full".into()));
    char(&mut d, 'f');
    shows(&d, "Fork failed: disk full.");
    shows(&d, "In use in MetaWork");
}

#[test]
fn esc_leaves_for_a_new_session_and_takes_the_draft_along() {
    let mut d = shared("");
    d.event(Event::Paste("half a thought".into()));
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    press(&mut d, KeyCode::Esc);
    assert!(writable(&d));
    assert_eq!(d.kernel.resume_id, None);
    assert_eq!(d.state.composer.text(), "half a thought");
    unharmed(&d);
}

#[test]
fn a_silent_engine_shows_checking_and_offers_no_takeover() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.probe_error = Some("broken".into());
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "In use in MetaWork");
    wait(&mut d, attach::VIEW_PROBE);
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "○ Checking…");
    shows(&d, "Read-only here until the session state is confirmed.");
    hides(&d, "c continue here");
    char(&mut d, 'c');
    assert_eq!(count(&d, &Logged::Request(OTHER.into())), 0);
    d.kernel.share.probe_error = None;
    char(&mut d, 'r');
    shows(&d, "c continue here");
}

#[test]
fn an_unfocused_window_asks_less_often_and_catches_up_on_focus() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    let probes = |d: &Driver| count(d, &Logged::Probe(vec![OTHER.into()]));
    d.event(Event::Focus(false));
    let start = probes(&d);
    for _ in 0..4 {
        wait(&mut d, attach::VIEW_PROBE);
    }
    assert_eq!(probes(&d), start);
    hides(&d, "Checking…");
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(probes(&d), start + 1);
    d.event(Event::Focus(true));
    assert_eq!(probes(&d), start + 2);
    d.event(Event::Focus(true));
    assert_eq!(probes(&d), start + 2);
}

#[test]
fn a_session_named_at_startup_opens_or_is_viewed_like_a_chosen_one() {
    let target = OpenTarget {
        id: OTHER.into(),
        line: "/resume their work".into(),
        title: Some("their work".into()),
        untitled: false,
    };
    let start = |d: &mut Driver| {
        d.kernel.share.bound = Bound::None {
            viewing: OTHER.into(),
        };
        d.kernel.resume_id = Some(OTHER.into());
        let fx = attach::start_up(&mut d.state, target.clone());
        d.apply_effects(fx);
        d.drain();
    };
    let mut d = shared("");
    start(&mut d);
    assert!(writable(&d));
    shows(&d, "answer 1");

    let mut d = shared("");
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    start(&mut d);
    shows(&d, "○ In use in MetaWork");
    shows(&d, "answer 1");
    unharmed(&d);
}

#[test]
fn commands_after_a_release_take_the_lock_only_when_they_need_it() {
    let mut d = released_there();
    d.event(key_with(KeyCode::BackTab, KeyModifiers::SHIFT));
    assert!(writable(&d));
    assert_eq!(d.kernel.modes.len(), 1);

    let mut d = released_there();
    send(&mut d, "/status");
    assert_eq!(opens(&d), 0);
    send(&mut d, "/goal set ship it");
    assert!(writable(&d));
    assert!(
        d.kernel
            .calls
            .contains(&Call::Goal(GoalCall::Set("ship it".into())))
    );
    unharmed(&d);
}

#[test]
fn a_box_that_returns_while_a_command_is_typed_does_not_mix_in_the_draft() {
    let mut d = shared("");
    d.event(Event::Paste("half a thought".into()));
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    disk(&mut d, OWN).request = None;
    disk(&mut d, OWN).holder = Some(holder("metawork", HolderPhase::Idle));
    wait(&mut d, attach::VIEW_PROBE);
    char(&mut d, '/');
    d.event(Event::Paste("stat".into()));
    disk(&mut d, OWN).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(d.state.composer.text(), "/stat");
    d.event(Event::Paste("us".into()));
    press(&mut d, KeyCode::Enter);
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    assert_eq!(d.state.composer.text(), "half a thought");
}

fn card_appears_while_typing() -> Driver {
    let mut d = released_there();
    d.state.answer_timing = metacodes_tui::app::gate::Timing::INTERACTIVE;
    d.event(Event::Paste("please ".into()));
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "In use in MetaWork");
    d
}

fn acted(d: &Driver) -> usize {
    count(d, &Logged::Request(OTHER.into()))
        + d.kernel.share.starts(|j| matches!(j, Job::Fork { .. }))
}

#[test]
fn keys_typed_as_the_card_appears_go_to_the_draft_and_do_not_act() {
    let mut d = card_appears_while_typing();
    for c in "fix cr/ 好".chars() {
        d.state.clock += Duration::from_millis(80);
        char(&mut d, c);
        d.event(Event::Tick);
    }
    press(&mut d, KeyCode::Enter);
    assert_eq!(acted(&d), 0);
    shows(&d, "Draft kept: \"please fix cr/ 好\"");
    d.state.clock += Duration::from_secs(1);
    char(&mut d, 'c');
    d.state.clock += Duration::from_millis(50);
    d.event(Event::Tick);
    assert_eq!(count(&d, &Logged::Request(OTHER.into())), 1);
    hand_over_with(&mut d, None);
    assert!(writable(&d));
    assert_eq!(d.state.composer.text(), "please fix cr/ 好");
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    unharmed(&d);
}

#[test]
fn a_paste_as_the_card_appears_goes_to_the_draft_whole_and_a_later_one_is_refused() {
    let mut d = card_appears_while_typing();
    d.state.clock += Duration::from_millis(100);
    d.event(Event::Paste("cf\nsecond line".into()));
    assert_eq!(acted(&d), 0);
    hides(&d, "Read-only: in use");
    d.state.clock += Duration::from_secs(1);
    d.event(Event::Paste("too late".into()));
    shows(&d, "Read-only: in use in MetaWork. Continue here first.");
    disk(&mut d, OTHER).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(d.state.composer.text(), "please cf\nsecond line");
}

#[test]
fn text_typed_into_the_middle_of_a_draft_stays_there_when_the_card_appears() {
    let mut d = released_there();
    d.state.answer_timing = metacodes_tui::app::gate::Timing::INTERACTIVE;
    d.event(Event::Paste("run tests".into()));
    for _ in 0.."tests".len() {
        press(&mut d, KeyCode::Left);
    }
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    wait(&mut d, attach::VIEW_PROBE);
    for c in "the ".chars() {
        char(&mut d, c);
    }
    disk(&mut d, OTHER).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(d.state.composer.text(), "run the tests");
    assert_eq!(d.state.composer.cursor(), "run the ".len());
}

#[test]
fn a_character_still_held_back_as_a_possible_paste_is_not_lost_to_the_card() {
    let mut d = released_there();
    char(&mut d, 'h');
    char(&mut d, 'i');
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "Draft kept: \"hi\"");
}

#[test]
fn a_handover_seen_from_outside_names_who_gets_the_session() {
    let mut d = shared("");
    disk(&mut d, OTHER).request = Some(SeenRequest {
        request_id: RequestId::new(THEIRS),
        requester_product: "metawork".into(),
        mine: false,
    });
    choose_other(&mut d);
    shows(&d, "○ Being handed over");
    shows(&d, "This session is being handed to MetaWork.");
    shows(&d, "r refresh · esc back · ⌃c exit");
    assert_eq!(opens(&d), 0);
}

#[test]
fn without_engine_support_nothing_is_probed_and_resume_works_as_before() {
    let mut d = shared("");
    d.state.share.on = false;
    d.kernel.share.on = false;
    d.kernel.saved_sessions.insert(OTHER.into(), turn(1));
    choose_other(&mut d);
    shows(&d, "Resumed session (2 messages)");
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(d.kernel.share.log, Vec::new());
    send(&mut d, "/release");
    shows(&d, "/release needs a newer engine.");
}

#[test]
fn a_narrow_terminal_keeps_the_mark_the_question_and_the_keys() {
    let mut looping = holder("metacodes", HolderPhase::Idle);
    looping.wakeups = 1;
    let mut d = shared("");
    d.state.width = 80;
    disk(&mut d, OTHER).holder = Some(looping);
    send(&mut d, "/resume");
    shows(&d, "their work ○ open in another");
    d.state.width = 44;
    shows(&d, "○");
    press(&mut d, KeyCode::Enter);
    shows(&d, "r refresh");
    shows(&d, "esc back · ⌃c exit");
    char(&mut d, 'c');
    shows(
        &d,
        "Another MetaCodes window has a loop or scheduled wake-up running in this session.",
    );
    press(&mut d, KeyCode::Esc);
    disk(&mut d, OTHER).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    shows(
        &d,
        "Another MetaCodes window released this session. You can continue here.",
    );
}

#[test]
fn three_refused_confirmations_count_as_a_failed_load_and_keep_the_message() {
    let versions = |count: usize| -> Vec<Vec<SavedMessage>> {
        (2..2 + count)
            .map(|n| turn(1).into_iter().chain(turn(n)).collect())
            .collect()
    };
    let confirms = |d: &Driver| {
        d.kernel
            .share
            .starts(|job| matches!(job, Job::ConfirmSynced { .. }))
    };

    let mut d = released_there();
    d.kernel.share.written_before_confirm.extend(versions(2));
    send(&mut d, "run the tests");
    assert_eq!(confirms(&d), 3);
    assert!(writable(&d));
    assert_eq!(count(&d, &Logged::Release(OTHER.into())), 0);
    assert_eq!(d.state.composer.text(), "run the tests");
    unharmed(&d);

    let mut d = released_there();
    d.kernel.share.written_before_confirm.extend(versions(3));
    send(&mut d, "run the tests");
    assert_eq!(confirms(&d), 3);
    assert_eq!(count(&d, &Logged::Release(OTHER.into())), 1);
    assert_eq!(
        d.kernel.share.bound,
        Bound::None {
            viewing: OTHER.into()
        }
    );
    shows(&d, share_text::LOAD_FAILED_TITLE);
    shows(&d, "r retry");
    shows(&d, "Draft kept: \"run the tests\"");
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    unharmed(&d);
}

#[test]
fn focus_events_nobody_asked_for_leave_the_probe_interval_alone() {
    use crossterm::event::Event as Terminal;
    let probes_in_ten_seconds = |asked: bool| {
        let mut d = viewing(holder("metawork", HolderPhase::Idle));
        let window = || Ok((90, 30));
        if let Some(event) = translate(Terminal::FocusLost, asked, window) {
            d.event(event);
        }
        d.kernel.share.log.clear();
        for _ in 0..5 {
            wait(&mut d, attach::VIEW_PROBE);
        }
        let probes = count(&d, &Logged::Probe(vec![OTHER.into()]));
        assert_eq!(
            translate(Terminal::FocusGained, asked, window),
            asked.then_some(Event::Focus(true))
        );
        probes
    };
    assert_eq!(probes_in_ten_seconds(false), 5);
    assert_eq!(probes_in_ten_seconds(true), 1);
}

fn position(d: &Driver, wanted: impl Fn(&Logged) -> bool) -> usize {
    d.kernel
        .share
        .log
        .iter()
        .position(wanted)
        .unwrap_or_else(|| panic!("not logged: {:?}", d.kernel.share.log))
}

fn repaired() -> Vec<SavedMessage> {
    let mut messages = turn(1);
    messages.push(said("assistant", "repaired"));
    messages
}

fn goal_opened_with_a_repair(anchored: bool, save_error: Option<&str>) -> Driver {
    let mut d = shared("");
    d.kernel.saved_goals.insert(
        OTHER.into(),
        Some(serde_json::json!({"objective": "ship it", "status": "active"})),
    );
    let opened = disk(&mut d, OTHER).content_id();
    d.kernel.share.anchor = Some(if anchored {
        opened
    } else {
        ContentId::new("before the other app wrote")
    });
    d.kernel.share.goal_save_error = save_error.map(str::to_string);
    d.kernel.share.repaired_on_confirm.push_back(repaired());
    choose_other(&mut d);
    assert!(writable(&d));
    d
}

#[test]
fn a_goal_written_elsewhere_is_paused_even_when_the_confirmation_changes_the_content_again() {
    let mut d = goal_opened_with_a_repair(false, None);
    assert_eq!(d.state.goal_status.as_deref(), Some("paused"));
    shows(&d, "Goal paused: this session may have been continued");
    let saved = position(
        &d,
        |e| matches!(e, Logged::GoalSaved(Some(status)) if status == "paused"),
    );
    let anchored = position(&d, |e| matches!(e, Logged::Anchored(_)));
    assert!(saved < anchored, "{:?}", d.kernel.share.log);
    let now = disk(&mut d, OTHER).content_id();
    assert_eq!(d.kernel.share.anchor, Some(now));
    unharmed(&d);
}

#[test]
fn a_confirmation_that_changes_the_content_moves_the_anchor_and_pauses_nothing() {
    let mut d = goal_opened_with_a_repair(true, None);
    assert!(!paused(&d));
    let now = disk(&mut d, OTHER).content_id();
    assert_eq!(d.kernel.share.anchor, Some(now));
    send(&mut d, "/release");
    wait(&mut d, attach::VIEW_PROBE);
    send(&mut d, "go on");
    assert!(!paused(&d));
    assert_eq!(d.state.goal_status.as_deref(), Some("active"));
    unharmed(&d);
}

#[test]
fn a_pause_that_cannot_be_saved_leaves_the_old_anchor_to_be_judged_again() {
    let d = goal_opened_with_a_repair(false, Some("disk full"));
    assert_eq!(
        d.kernel.share.anchor,
        Some(ContentId::new("before the other app wrote"))
    );
    shows(&d, "Goal paused: this session may have been continued");
    shows(
        &d,
        "Warning: the goal change is in effect here but could not be saved: disk full.",
    );
    hides(&d, "/goal failed");
    assert_eq!(d.state.goal_status.as_deref(), Some("paused"));
}

#[test]
fn a_goal_change_that_cannot_be_saved_is_in_effect_and_moves_no_anchor() {
    let mut d = shared("assistant done\nend\n");
    send(&mut d, "/goal set ship it");
    let anchor = d.kernel.share.anchor.clone();
    assert!(anchor.is_some());
    d.kernel.share.goal_save_error = Some("disk full".into());
    send(&mut d, "/goal set write the docs");
    shows(&d, "write the docs");
    shows(
        &d,
        "Warning: the goal change is in effect here but could not be saved: disk full.",
    );
    hides(&d, "/goal failed");
    assert_eq!(d.state.goal_status.as_deref(), Some("active"));
    send(&mut d, "/goal pause");
    assert_eq!(d.state.goal_status.as_deref(), Some("paused"));
    send(&mut d, "go on");
    d.advance(2);
    assert_eq!(d.kernel.share.anchor, anchor);

    d.kernel.share.goal_save_error = None;
    send(&mut d, "/goal resume");
    assert_ne!(d.kernel.share.anchor, anchor);
    unharmed(&d);
}

#[test]
fn a_goal_that_cannot_be_saved_keeps_the_session_here_and_declines() {
    let mut d = shared("");
    send(&mut d, "/goal set ship it");
    d.kernel.share.goal_save_error = Some("disk full".into());
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    let declined = Logged::Decline(RequestId::new(THEIRS), HostReason::Busy);
    assert_eq!(count(&d, &declined), 1);
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 0);
    assert!(writable(&d));

    send(&mut d, "/release");
    shows(&d, "Not released: the goal could not be saved.");
    assert!(writable(&d));

    d.kernel.share.goal_save_error = None;
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 1);
    unharmed(&d);
}

#[test]
fn a_goal_set_just_before_the_handover_is_on_disk_when_the_session_is_released() {
    let mut d = shared("");
    send(&mut d, "/goal set ship it");
    d.kernel.saved_goals.clear();
    d.kernel.share.log.clear();
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    let saved = position(&d, |e| matches!(e, Logged::GoalSaved(Some(_))));
    let released = position(&d, |e| matches!(e, Logged::Release(_)));
    assert!(saved < released);
    assert_eq!(
        d.kernel.saved_goals[OWN].as_ref().unwrap()["objective"],
        "ship it"
    );
    assert_eq!(
        d.kernel.share.anchor,
        Some(d.kernel.share.disk[OWN].content_id())
    );
}

#[test]
fn a_job_that_dies_ends_every_waiting_state() {
    let died = || "the job panicked".to_string();
    let mut d = shared("");
    d.kernel.share.job_failures.push_back(died());
    choose_other(&mut d);
    shows(&d, "Could not open 'their work': the job panicked.");
    assert!(writable(&d));

    let mut d = shared("");
    d.kernel.share.hold_jobs = true;
    choose_other(&mut d);
    d.kernel.finish_held_job();
    d.drain();
    for step in ["read", "confirm"] {
        assert!(d.state.share.syncing().is_some(), "{step}");
        if step == "confirm" {
            d.kernel.share.job_failures.push_back(died());
        }
        d.kernel.finish_held_job();
        d.drain();
    }
    shows(&d, share_text::LOAD_FAILED_TITLE);

    let mut d = shared("");
    their_request(&mut d);
    d.kernel.share.job_failures.push_back(died());
    wait(&mut d, attach::HANDOFF_POLL);
    let declined = Logged::Decline(RequestId::new(THEIRS), HostReason::Busy);
    assert_eq!(count(&d, &declined), 1);
    assert!(writable(&d));
    d.kernel.share.job_failures.push_back(died());
    send(&mut d, "/release");
    shows(&d, "Not released: it is busy; try again in a moment.");
    assert!(writable(&d));

    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.job_failures.push_back(died());
    char(&mut d, 'f');
    shows(&d, "Fork failed: the job panicked.");
    shows(&d, "In use in MetaWork");
}

#[test]
fn a_goal_answer_while_the_content_is_still_loading_opens_nothing() {
    let mut d = shared("");
    d.kernel.share.hold_jobs = true;
    choose_other(&mut d);
    d.kernel.finish_held_job();
    d.drain();
    assert!(d.state.share.syncing().is_some());
    d.event(Event::Share(
        attach::Answer::GoalSettled(Default::default()),
    ));
    assert!(d.state.share.syncing().is_some());
}

#[test]
fn a_list_that_cannot_be_checked_is_asked_again_only_five_seconds_later() {
    let mut d = shared("");
    d.kernel.share.probe_error = Some("CoreError".into());
    let asked = |d: &Driver| {
        d.kernel
            .share
            .log
            .iter()
            .filter(|e| matches!(e, Logged::Probe(ids) if ids.len() == 2))
            .count()
    };
    send(&mut d, "/resume");
    assert_eq!(asked(&d), 1);
    for _ in 0..4 {
        wait(&mut d, Duration::from_secs(1));
    }
    assert_eq!(asked(&d), 1);
    wait(&mut d, Duration::from_secs(1));
    assert_eq!(asked(&d), 2);
}

fn late(d: &mut Driver) {
    d.kernel.share.hold_jobs = false;
    while d.kernel.finish_held_job() {
        d.drain();
    }
}

#[test]
fn esc_while_another_session_opens_keeps_this_one() {
    let mut d = shared("");
    d.kernel.share.hold_jobs = true;
    choose_other(&mut d);
    shows(&d, share_text::OPENING);
    shows(&d, "esc cancel");
    press(&mut d, KeyCode::Esc);
    hides(&d, share_text::OPENING);
    assert!(writable(&d));
    late(&mut d);
    assert_eq!(count(&d, &Logged::Discard), 1);
    assert_eq!(d.kernel.still_open(), 0);
    assert_eq!(count(&d, &Logged::Adopt), 0);
    send(&mut d, "still here");
    assert_eq!(d.kernel.inputs, vec!["still here".to_string()]);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OWN));
    unharmed(&d);
}

#[test]
fn choosing_a_cancelled_session_again_waits_for_the_same_open() {
    let mut d = shared("");
    d.kernel.share.hold_jobs = true;
    choose_other(&mut d);
    press(&mut d, KeyCode::Esc);
    choose_other(&mut d);
    assert_eq!(opens(&d), 1);
    late(&mut d);
    assert!(writable(&d));
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OTHER));
    assert_eq!(count(&d, &Logged::Discard), 0);
    unharmed(&d);
}

#[test]
fn esc_while_a_message_waits_for_the_lock_gives_the_message_back() {
    let mut d = released_there();
    d.kernel.share.hold_jobs = true;
    send(&mut d, "run the tests");
    assert_eq!(d.state.composer.text(), "");
    press(&mut d, KeyCode::Esc);
    assert_eq!(d.state.composer.text(), "run the tests");
    late(&mut d);
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    assert_eq!(d.kernel.still_open(), 0);
    shows(&d, "answer 1");
    unharmed(&d);
}

#[test]
fn esc_while_taking_over_withdraws_the_request_and_lets_the_session_go() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    char(&mut d, 'c');
    disk(&mut d, OTHER).holder = None;
    d.kernel.share.hold_jobs = true;
    wait(&mut d, attach::TAKEOVER_PROBE);
    assert_eq!(opens(&d), 1);
    shows(&d, "esc cancel");
    press(&mut d, KeyCode::Esc);
    assert_eq!(cancels(&d), 1);
    late(&mut d);
    assert_eq!(count(&d, &Logged::Discard), 1);
    assert_eq!(d.kernel.still_open(), 0);
    assert!(d.state.share.viewer().is_some());
    shows(&d, metacodes_tui::view::PLACEHOLDER);
    unharmed(&d);
}

#[test]
fn esc_while_the_startup_session_opens_goes_to_the_list_where_esc_starts_a_new_one() {
    for held in [false, true] {
        let mut d = shared("");
        if held {
            disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
        }
        d.kernel.share.hold_jobs = true;
        d.kernel.share.bound = Bound::None {
            viewing: OTHER.into(),
        };
        d.kernel.resume_id = Some(OTHER.into());
        let fx = attach::start_up(
            &mut d.state,
            OpenTarget {
                id: OTHER.into(),
                line: "/resume their work".into(),
                title: Some("their work".into()),
                untitled: false,
            },
        );
        d.apply_effects(fx);
        d.drain();
        press(&mut d, KeyCode::Esc);
        assert!(d.state.resume_picker.is_some(), "{held}");
        assert!(!writable(&d), "{held}");
        press(&mut d, KeyCode::Esc);
        assert!(d.state.resume_picker.is_none(), "{held}");
        assert!(writable(&d), "{held}");
        shows(&d, "Started a new session.");
        assert_eq!(d.kernel.resume_id, None);
        late(&mut d);
        assert!(writable(&d), "{held}");
        assert_eq!(d.kernel.still_open(), 0);
        send(&mut d, "a fresh start");
        assert_eq!(d.kernel.inputs, vec!["a fresh start".to_string()]);
        unharmed(&d);
    }
}

fn copies(d: &Driver) -> Vec<String> {
    let mut ids: Vec<_> = d
        .kernel
        .share
        .disk
        .keys()
        .filter(|id| *id != OWN && *id != OTHER)
        .cloned()
        .collect();
    ids.sort();
    ids
}

fn forked_with(missing: usize, failed: usize) -> Driver {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.fork_losses.push_back((missing, failed));
    char(&mut d, 'f');
    d
}

#[test]
fn copying_shows_how_far_it_is_and_asks_twice_a_second() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.hold_jobs = true;
    char(&mut d, 'f');
    shows(&d, "Copying session…");
    hides(&d, "file");
    let progress = |files_done, files_total, bytes_done, bytes_total| ForkProgress {
        files_done,
        files_total,
        bytes_done,
        bytes_total,
    };
    for (now, expected) in [
        (
            progress(12, Some(40), 35, Some(100)),
            "Copying session… 12 of 40 files (35%)",
        ),
        (
            progress(0, Some(1), 0, Some(9)),
            "Copying session… 0 of 1 file (0%)",
        ),
        (
            progress(3, Some(40), 7, None),
            "Copying session… 3 of 40 files",
        ),
        (progress(1, None, 5, None), "Copying session… 1 file"),
        (
            progress(2, Some(2), 0, Some(0)),
            "Copying session… 2 of 2 files",
        ),
        (progress(12, None, 5, None), "Copying session… 12 files"),
    ] {
        d.kernel.share.fork_progress = Some(now);
        wait(&mut d, attach::COPY_PROBE);
        shows(&d, expected);
        hides(&d, &format!("{expected}s"));
        if !expected.contains('%') {
            hides(&d, "%");
        }
    }
    d.kernel.share.fork_progress = Some(progress(0, Some(0), 0, Some(0)));
    wait(&mut d, attach::COPY_PROBE);
    shows(&d, share_text::COPYING);
    hides(&d, "0 of 0");
    hides(&d, "%");
    late(&mut d);
    assert!(writable(&d));
    unharmed(&d);
}

#[test]
fn an_incomplete_copy_is_explained_before_it_is_opened() {
    for (missing, failed, told, again) in [
        (
            3,
            0,
            "The copy is missing 3 saved files (images or tool outputs) that the original no longer has.",
            false,
        ),
        (
            1,
            0,
            "The copy is missing 1 saved file (image or tool output) that the original no longer has.",
            false,
        ),
        (
            0,
            3,
            "3 saved files (images or tool outputs) could not be copied.",
            true,
        ),
        (
            0,
            1,
            "1 saved file (image or tool output) could not be copied.",
            true,
        ),
        (
            2,
            1,
            "The copy is missing 2 saved files (images or tool outputs)",
            true,
        ),
    ] {
        let mut d = forked_with(missing, failed);
        shows(&d, told);
        shows(&d, "enter open copy");
        shows(&d, "esc back");
        assert_eq!(screen(&d).contains("copy again"), again);
        assert_eq!(opens(&d), 0);
        for c in ['c', 'f', 'x', '/'] {
            char(&mut d, c);
        }
        if !again {
            char(&mut d, 'r');
        }
        assert_eq!(copies(&d).len(), 1);
        shows(&d, told);
        press(&mut d, KeyCode::Enter);
        assert!(writable(&d));
        assert_eq!(d.kernel.resume_id, copies(&d).first().cloned());
        assert_eq!(d.state.session_title.as_deref(), Some("their work (fork)"));
        unharmed(&d);
    }
}

#[test]
fn copying_again_replaces_the_old_copy_only_once_the_new_one_exists() {
    let mut d = forked_with(0, 2);
    let old = copies(&d);
    d.kernel.share.fork_error = Some(ForkFailure::NoSpace);
    char(&mut d, 'r');
    shows(&d, "Fork failed: not enough disk space.");
    shows(
        &d,
        "2 saved files (images or tool outputs) could not be copied.",
    );
    assert_eq!(copies(&d), old);

    d.kernel.share.fork_error = None;
    char(&mut d, 'r');
    assert!(writable(&d));
    let new = copies(&d);
    assert_eq!(new.len(), 1);
    assert_ne!(new, old);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(new[0].as_str()));
    unharmed(&d);
}

#[test]
fn a_kept_copy_still_opens_after_copying_again_failed_or_was_cancelled() {
    let mut d = forked_with(0, 2);
    let old = copies(&d);
    d.kernel.share.hold_jobs = true;
    char(&mut d, 'r');
    press(&mut d, KeyCode::Esc);
    shows(
        &d,
        "2 saved files (images or tool outputs) could not be copied.",
    );
    late(&mut d);
    assert_eq!(copies(&d), old);
    press(&mut d, KeyCode::Enter);
    assert!(writable(&d));
    assert_eq!(d.kernel.resume_id.as_deref(), Some(old[0].as_str()));
    unharmed(&d);
}

#[test]
fn going_back_deletes_the_incomplete_copy_and_nothing_else() {
    let mut d = forked_with(1, 1);
    let copy = copies(&d)[0].clone();
    let copied = disk(&mut d, &copy).content_id();
    press(&mut d, KeyCode::Esc);
    let expects = |job: &Job| matches!(job, Job::DeleteCopy(asked) if asked.session_id == copy && asked.content_id == copied);
    assert_eq!(d.kernel.share.starts(expects), 1);
    assert_eq!(copies(&d), Vec::<String>::new());
    let deleted: Vec<_> = d
        .kernel
        .share
        .log
        .iter()
        .filter(|e| matches!(e, Logged::Deleted(_)))
        .cloned()
        .collect();
    assert_eq!(deleted, vec![Logged::Deleted(copy)]);
    assert!(d.kernel.share.disk.contains_key(OTHER));
    shows(&d, "In use in MetaWork");
    hides(&d, "session list");
    unharmed(&d);
}

#[test]
fn a_copy_that_changed_or_is_open_elsewhere_is_kept_and_said() {
    type Spoil = fn(&mut Driver, &str);
    let changed: Spoil = |d, id| disk(d, id).write(turn(5));
    let opened: Spoil = |d, id| {
        disk(d, id).holder = Some(holder("metawork", HolderPhase::Idle));
    };
    let refused: Spoil =
        |d, _| d.kernel.share.delete_error = Some("transcript_delete_failed".into());
    for spoil in [changed, opened, refused] {
        let mut d = forked_with(1, 0);
        let copy = copies(&d)[0].clone();
        spoil(&mut d, &copy);
        press(&mut d, KeyCode::Esc);
        assert_eq!(copies(&d), vec![copy]);
        shows(&d, share_text::COPY_KEPT);
        shows(&d, "In use in MetaWork");
        unharmed(&d);
    }
}

#[test]
fn an_engine_without_sharing_is_never_told_to_delete_a_copy() {
    let mut d = forked_with(1, 0);
    let copy = copies(&d)[0].clone();
    d.kernel.share.on = false;
    press(&mut d, KeyCode::Esc);
    let deletes = |job: &Job| matches!(job, Job::DeleteCopy(_));
    assert_eq!(d.kernel.share.starts(deletes), 0);
    assert_eq!(copies(&d), vec![copy]);
    shows(&d, share_text::COPY_KEPT);
}

#[test]
fn esc_while_copying_leaves_no_copy_behind() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.hold_jobs = true;
    char(&mut d, 'f');
    press(&mut d, KeyCode::Esc);
    shows(&d, "In use in MetaWork");
    late(&mut d);
    assert_eq!(copies(&d), Vec::<String>::new());

    d.kernel.share.hold_jobs = true;
    char(&mut d, 'f');
    d.kernel.finish_held_job();
    d.drain();
    assert_eq!(copies(&d).len(), 1);
    shows(&d, share_text::OPENING);
    press(&mut d, KeyCode::Esc);
    late(&mut d);
    assert_eq!(copies(&d), Vec::<String>::new());
    assert_eq!(d.kernel.still_open(), 0);
    unharmed(&d);
}

#[test]
fn going_back_while_the_copy_is_still_closing_deletes_it_afterwards() {
    let mut d = forked_with(1, 0);
    d.kernel.share.hold_jobs = true;
    press(&mut d, KeyCode::Enter);
    shows(&d, share_text::OPENING);
    press(&mut d, KeyCode::Esc);
    shows(
        &d,
        "The copy is missing 1 saved file (image or tool output)",
    );
    press(&mut d, KeyCode::Esc);
    shows(&d, "In use in MetaWork");
    assert_eq!(copies(&d).len(), 1);
    late(&mut d);
    assert_eq!(copies(&d), Vec::<String>::new());
    assert_eq!(d.kernel.still_open(), 0);
    hides(&d, share_text::COPY_KEPT);
    unharmed(&d);
}

#[test]
fn an_incomplete_copy_that_does_not_open_can_be_tried_again() {
    let mut d = forked_with(1, 0);
    d.kernel
        .share
        .open_refusals
        .push_back(OpenRefusal::Failed("CoreError: broken".into()));
    press(&mut d, KeyCode::Enter);
    shows(
        &d,
        "The copy is missing 1 saved file (image or tool output)",
    );
    assert_eq!(copies(&d).len(), 1);
    press(&mut d, KeyCode::Enter);
    assert!(writable(&d));
    unharmed(&d);
}

#[test]
fn a_new_session_and_an_opened_one_can_be_taken_over_before_their_first_run() {
    let mut d = shared("");
    send(&mut d, "/clear");
    send(&mut d, "first words");
    unharmed(&d);

    let mut d = shared("");
    choose_other(&mut d);
    send(&mut d, "first words");
    assert_eq!(d.kernel.inputs, vec!["first words".to_string()]);
    unharmed(&d);
}

fn named_at_startup() -> OpenTarget {
    OpenTarget {
        id: OTHER.into(),
        line: "/resume their work".into(),
        title: Some("their work".into()),
        untitled: false,
    }
}

#[test]
fn what_the_start_had_to_say_stays_visible_once_the_named_session_is_shown() {
    use metacodes_tui::transcript::CellKind;
    let warning = "the shared sessions folder cannot be written";
    let times = |d: &Driver| {
        d.state
            .transcript
            .cells()
            .iter()
            .filter(|cell| cell.text == warning)
            .count()
    };
    for way in ["opened", "held", "left"] {
        let mut d = shared("");
        d.state.transcript.push(CellKind::ResultWarn, warning);
        if way == "held" {
            disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
        }
        d.kernel.share.hold_jobs = way == "left";
        d.kernel.share.bound = Bound::None {
            viewing: OTHER.into(),
        };
        d.kernel.resume_id = Some(OTHER.into());
        let fx = attach::start_up(&mut d.state, named_at_startup());
        d.apply_effects(fx);
        d.drain();
        if way == "left" {
            press(&mut d, KeyCode::Esc);
            shows(&d, warning);
            press(&mut d, KeyCode::Esc);
            hides(&d, "answer 1");
        } else {
            shows(&d, "answer 1");
        }
        assert_eq!(times(&d), 1, "{way}");
        shows(&d, warning);
        if way != "held" {
            d.kernel.share.hold_jobs = false;
            send(&mut d, "/clear");
            assert_eq!(times(&d), 0, "{way}");
        }
    }
}

#[test]
fn a_session_named_at_startup_is_not_called_resumed_before_it_is_open() {
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::startup::SuggestionGit;
    let state = tempfile::tempdir().unwrap();
    let options = RunOptions {
        auto_interval: None,
        probe_kitty: false,
        debug_keys: false,
        verbose: false,
        state_dir: None,
        sessions_dir: None,
        state_root: Some(state.path().to_path_buf()),
        preview: 0,
        no_theme: true,
        cli_permissions: CliPermissions::default(),
        add_dirs: Vec::new(),
        newline: None,
        first_choice_allowed: false,
        recovered: None,
    };
    for later in [false, true] {
        let mut d = shared("");
        d.kernel.share.startup_target = later.then(named_at_startup);
        let started = prepare_state(&mut d.kernel, &options, 90, 30, &mut SuggestionGit::off());
        let said = started
            .transcript
            .cells()
            .iter()
            .any(|cell| cell.text.contains("Resumed session"));
        assert_eq!(said, !later);
    }
}

#[test]
fn a_handover_that_fails_after_the_engine_agreed_gives_the_session_back() {
    for asked in [true, false] {
        let mut d = shared("");
        send(&mut d, "/goal set ship it");
        d.kernel
            .share
            .late_job_failures
            .push_back("the job panicked".into());
        if asked {
            their_request(&mut d);
            wait(&mut d, attach::HANDOFF_POLL);
            let declined = Logged::Decline(RequestId::new(THEIRS), HostReason::Busy);
            assert_eq!(count(&d, &declined), 1);
        } else {
            send(&mut d, "/release");
            shows(&d, "Not released: it is busy; try again in a moment.");
        }
        assert_eq!(count(&d, &Logged::AbortYield), 1, "{asked}");
        assert!(writable(&d), "{asked}");
        send(&mut d, "still mine");
        assert_eq!(d.kernel.inputs, vec!["still mine".to_string()]);
        send(&mut d, "/goal pause");
        assert_eq!(d.state.goal_status.as_deref(), Some("paused"));
        send(&mut d, "/release");
        assert_eq!(count(&d, &Logged::Release(OWN.into())), 1, "{asked}");
        unharmed(&d);
    }
}

#[test]
fn words_set_aside_while_looking_through_the_history_come_back_after_a_handover() {
    for (typed, edited, kept) in [
        ("half a thought", "", "half a thought"),
        ("", "", ""),
        (
            "half a thought",
            " again",
            "half a thought\nolder message again",
        ),
        ("", " again", "older message again"),
        ("!ls -la", "", "!ls -la"),
    ] {
        let mut d = shared("");
        d.state.history = vec!["oldest message".into(), "older message".into()];
        d.state.set_draft(typed);
        press(&mut d, KeyCode::Up);
        assert_eq!(d.state.composer.text(), "older message");
        if !edited.is_empty() {
            d.event(Event::Paste(edited.into()));
        }
        their_request(&mut d);
        wait(&mut d, attach::HANDOFF_POLL);
        assert_eq!(d.state.share.draft().unwrap_or_default(), kept);
        disk(&mut d, OWN).request = None;
        wait(&mut d, attach::VIEW_PROBE);
        assert_eq!(d.state.draft_text(), kept);
        press(&mut d, KeyCode::Up);
        press(&mut d, KeyCode::Down);
        assert_eq!(d.state.draft_text(), kept);
        unharmed(&d);
    }
}

#[test]
fn a_message_queued_behind_a_session_that_cannot_be_loaded_goes_back_to_the_box() {
    let mut d = shared("assistant working\nend\n");
    send(&mut d, "go");
    assert!(d.state.is_generating());
    choose_other(&mut d);
    send(&mut d, "one more thing");
    assert_eq!(opens(&d), 0);
    d.kernel
        .share
        .read_errors
        .push_back("CoreError: gone".into());
    d.advance(4);
    assert_eq!(opens(&d), 1);
    shows(&d, share_text::LOAD_FAILED_TITLE);
    shows(&d, "Draft kept: \"one more thing\"");
    assert!(!d.kernel.inputs.contains(&"one more thing".to_string()));

    char(&mut d, 'r');
    assert!(writable(&d));
    assert_eq!(d.state.composer.text(), "one more thing");
    unharmed(&d);
}

fn choosing_with_one_more_thing_queued() -> Driver {
    let mut d = shared("assistant working\nend\n");
    send(&mut d, "go");
    assert!(d.state.is_generating());
    choose_other(&mut d);
    send(&mut d, "one more thing");
    assert_eq!(opens(&d), 0);
    d
}

#[test]
fn esc_while_another_session_opens_gives_the_queued_messages_back() {
    let mut d = choosing_with_one_more_thing_queued();
    d.kernel.share.hold_jobs = true;
    d.advance(4);
    shows(&d, share_text::OPENING);
    press(&mut d, KeyCode::Esc);
    assert!(writable(&d));
    assert_eq!(d.state.composer.text(), "one more thing");
    late(&mut d);
    d.advance(4);
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OWN));
    unharmed(&d);
}

#[test]
fn a_session_that_cannot_be_opened_gives_the_queued_messages_back() {
    let mut d = choosing_with_one_more_thing_queued();
    d.kernel
        .share
        .open_refusals
        .push_back(OpenRefusal::Failed("CoreError: gone".into()));
    d.advance(4);
    d.advance(4);
    shows(&d, "Could not open 'their work': CoreError: gone.");
    assert_eq!(d.state.composer.text(), "one more thing");
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OWN));
    unharmed(&d);
}

#[test]
fn a_session_in_use_elsewhere_keeps_the_queued_messages_as_the_draft() {
    let mut d = choosing_with_one_more_thing_queued();
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    d.advance(4);
    shows(&d, "In use in MetaWork");
    shows(&d, "Draft kept: \"one more thing\"");
    hides(&d, "was cancelled");
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
    unharmed(&d);
}

#[test]
fn a_released_session_that_cannot_be_read_says_so_without_the_card() {
    let mut d = released_there();
    let mut grown = turn(1);
    grown.extend(turn(2));
    disk(&mut d, OTHER).write(grown);
    for _ in 0..2 {
        d.kernel
            .share
            .read_errors
            .push_back("transcript_unreadable".into());
    }
    wait(&mut d, attach::VIEW_PROBE);
    shows(&d, "Cannot load the latest messages. Retrying…");
    send(&mut d, "go on");
    assert_eq!(d.state.composer.text(), "go on");
    shows(&d, "Cannot load the latest messages. Retrying…");
    hides(&d, share_text::SYNCING_TITLE);
    wait(&mut d, attach::VIEW_PROBE);
    wait(&mut d, attach::VIEW_PROBE);
    hides(&d, "Retrying");
    shows(&d, "answer 2");
    unharmed(&d);
}

#[test]
fn a_message_waiting_for_the_lock_is_already_in_the_history_and_only_once() {
    let mut d = released_there();
    d.kernel.share.hold_jobs = true;
    let known = |d: &Driver| {
        d.state
            .history
            .iter()
            .filter(|line| *line == "run the tests")
            .count()
    };
    send(&mut d, "run the tests");
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    assert_eq!(known(&d), 1);
    late(&mut d);
    assert_eq!(d.kernel.inputs, vec!["run the tests".to_string()]);
    assert_eq!(known(&d), 1);
    unharmed(&d);
}

#[test]
fn the_name_another_app_gives_itself_cannot_steer_the_terminal() {
    use share_text::App;
    let long = "x".repeat(500);
    let cut = format!("{}…", "x".repeat(share_text::NAME_MAX));
    for (given, shown) in [
        ("\u{1b}[2J\u{1b}]0;owned\u{7}Evil\u{9b}31m App", "Evil App"),
        ("\u{1b}[2J\u{7}\u{0}", "another app"),
        ("  ", "another app"),
        ("Some\r\nApp", "Some App"),
        (long.as_str(), cut.as_str()),
    ] {
        assert_eq!(App::of(Some(given)).name(), shown, "{given:?}");

        let mut d = shared("");
        disk(&mut d, OTHER).holder = Some(holder(given, HolderPhase::Idle));
        send(&mut d, "/resume");
        let listed = screen(&d);
        press(&mut d, KeyCode::Enter);
        let card = screen(&d);
        for drawn in [&listed, &card] {
            assert!(
                !drawn.chars().any(|c| c.is_control() && c != '\n'),
                "{drawn:?}"
            );
            assert!(!drawn.contains("owned"), "{drawn}");
        }
        assert!(card.contains("In use"), "{card}");
        let refused = share_text::refusal_without_terminal(&holder(given, HolderPhase::Idle));
        assert!(!refused.chars().any(char::is_control), "{refused:?}");
        assert!(refused.chars().count() < 200, "{refused}");
    }
}

#[test]
fn a_warning_that_comes_while_the_next_session_loads_is_still_there_afterwards() {
    use metacodes_tui::transcript::CellKind;
    let warning = share_text::goal_unsaved("disk full");
    for first_read_fails in [false, true] {
        let mut d = shared("");
        d.kernel.share.adopt_warning = Some(warning.clone());
        if first_read_fails {
            d.kernel.share.read_errors.push_back("CoreError".into());
        }
        choose_other(&mut d);
        if first_read_fails {
            shows(&d, "Warning: the goal could not be saved: disk full.");
            char(&mut d, 'r');
        }
        assert!(writable(&d));
        shows(&d, "answer 1");
        let times = d
            .state
            .transcript
            .cells()
            .iter()
            .filter(|cell| cell.kind == CellKind::Warning && cell.text == warning)
            .count();
        assert_eq!(times, 1, "{}", screen(&d));
        unharmed(&d);
    }
}

#[test]
fn a_session_that_is_not_let_go_says_so_until_a_later_try_works() {
    const STUCK: &str = "Warning: the previous session is still open here, so other apps can only read it for now (Busy). Trying again.";
    let releases = |d: &Driver| count(d, &Logged::Release(OTHER.into()));
    let stuck = || {
        let mut d = shared("");
        disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
        d.kernel.share.release_error = Some("Busy".into());
        choose_other(&mut d);
        assert_eq!(releases(&d), 1);
        shows(&d, STUCK);
        d
    };
    let said = |d: &Driver| screen(d).matches("still open here").count();
    let mut d = stuck();
    d.event(Event::Kernel(metacodes_tui::kernel::KernelMsg::Warning(
        "another warning".into(),
    )));
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(releases(&d), 2);
    assert_eq!(said(&d), 1);
    d.kernel.share.release_error = None;
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(releases(&d), 3);
    assert!(matches!(d.kernel.share.bound, Bound::None { .. }));
    assert_eq!(said(&d), 0, "{}", screen(&d));
    shows(&d, "another warning");
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(releases(&d), 3);

    let mut d = stuck();
    disk(&mut d, OTHER).holder = None;
    wait(&mut d, attach::VIEW_PROBE);
    assert_eq!(said(&d), 1);
    d.kernel.share.release_error = None;
    let before = releases(&d);
    send(&mut d, "go on");
    assert_eq!(releases(&d), before + 1);
    assert_eq!(said(&d), 0, "{}", screen(&d));
    assert_eq!(d.kernel.inputs, vec!["go on".to_string()]);
    unharmed(&d);
}

#[test]
fn every_exit_has_one_limit_that_only_progress_extends_up_to_the_ceiling() {
    let clock = attach::exit_clock(true, true);
    assert_eq!(
        (clock.limit(), clock.ceiling()),
        (attach::CLOSED_WINDOW_WAIT, attach::CLOSED_WINDOW_WAIT)
    );
    for (ended, on_windows) in [(false, true), (true, false), (false, false)] {
        let clock = attach::exit_clock(ended, on_windows);
        assert_eq!(
            (clock.limit(), clock.ceiling()),
            (attach::EXIT_WAIT, attach::EXIT_CEILING)
        );
        assert!(clock.left() <= attach::EXIT_WAIT);
    }
}

#[test]
fn a_turn_still_unsaved_when_the_exit_gives_up_is_known_to_be_at_risk() {
    for replying in [true, false] {
        let mut d = shared("await-input\nassistant working\nassistant still\nend");
        if replying {
            send(&mut d, "go");
        }
        assert_eq!(d.state.is_generating(), replying);
        d.kernel.share.exit_hangs = true;
        let warning = attach::leave(
            &mut d.state,
            &mut d.kernel,
            attach::EXIT_WAIT,
            &mut |_, _| true,
        );
        assert_eq!(warning, None);
        assert_eq!(d.state.share.turn_at_risk, replying);
    }
    let mut d = shared("await-input\nassistant working\nend");
    d.kernel.share.exit_hangs = true;
    d.kernel.share.save_unsaved = true;
    let warning = attach::leave(
        &mut d.state,
        &mut d.kernel,
        attach::EXIT_WAIT,
        &mut |_, _| true,
    );
    assert_eq!(
        warning.as_deref(),
        Some(
            "Warning: the last turn could not be saved to the shared session folder.\nOther apps will not see it. (share_copy_unsaved)"
        )
    );
    assert!(d.state.share.turn_at_risk);
    d.kernel.new_session().unwrap();
    assert!(!d.kernel.save_unsaved());
    let warning = attach::leave(
        &mut d.state,
        &mut d.kernel,
        attach::EXIT_WAIT,
        &mut |_, _| true,
    );
    assert_eq!(warning, None);
    assert!(!d.state.share.turn_at_risk);
    d.kernel.share.save_unsaved = true;
    d.kernel.release_session("other").unwrap();
    assert!(!d.kernel.save_unsaved());
}

const RUN: &str = "await-input\nassistant done\nend\n";

fn waking(runs: usize, due: &[&str]) -> Driver {
    let mut d = shared(&RUN.repeat(runs));
    d.state.cron_poll = true;
    d.kernel.due = due.iter().map(|prompt| prompt.to_string()).collect();
    d.kernel.share.hold_jobs = true;
    d
}

#[track_caller]
fn run_ends(d: &mut Driver) {
    assert!(d.state.is_generating(), "{}", screen(d));
    for _ in 0..8 {
        d.advance(1);
        if !d.state.is_generating() {
            return;
        }
    }
    panic!("the run goes on\n{}", screen(d));
}

fn declines(d: &Driver, reason: HostReason) -> usize {
    count(d, &Logged::Decline(RequestId::new(THEIRS), reason))
}

fn being_handed_over() -> Driver {
    being_handed_over_with("")
}

fn being_handed_over_with(script: &str) -> Driver {
    let mut d = shared(script);
    d.kernel.share.hold_jobs = true;
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(d.state.share.yielding().is_some());
    d
}

#[track_caller]
fn goes_over(d: &mut Driver) {
    late(d);
    assert_eq!(count(d, &Logged::Release(OWN.into())), 1);
    assert!(d.state.share.viewer().is_some());
    assert!(!d.state.is_generating(), "{}", screen(d));
    unharmed(d);
}

const CANCELLED_THERE: &str = "Scheduled wake-up cancelled: this session was continued in";

#[test]
fn a_wakeup_due_in_the_same_tick_as_a_request_runs_and_then_the_session_goes_over() {
    let mut d = waking(1, &["check the build"]);
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(declines(&d, HostReason::Queue), 1);
    assert_eq!(d.kernel.inputs, vec!["check the build".to_string()]);
    run_ends(&mut d);

    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(d.state.share.yielding().is_some());
    goes_over(&mut d);
    hides(&d, "Scheduled wake-up cancelled");
    assert_eq!(d.kernel.inputs.len(), 1);
}

#[test]
fn wakeups_that_keep_coming_due_turn_a_request_away_only_once() {
    let mut d = waking(8, &["one", "two", "three", "four", "five", "six"]);
    d.kernel.share.engine_wakeups = 5;
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(declines(&d, HostReason::Queue), 1);
    run_ends(&mut d);
    for _ in 0..50 {
        wait(&mut d, Duration::from_secs(1));
    }
    assert_eq!(d.kernel.inputs, vec!["one".to_string()]);

    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    goes_over(&mut d);
    shows(&d, &format!("{CANCELLED_THERE} MetaWork."));
    assert_eq!(declines(&d, HostReason::Queue), 1);
    assert_eq!(d.kernel.inputs, vec!["one".to_string()]);
}

#[test]
fn the_next_wakeup_leaves_time_to_ask_and_then_runs() {
    let mut d = waking(3, &["one", "two", "three"]);
    wait(&mut d, attach::HANDOFF_POLL);
    run_ends(&mut d);
    wait(&mut d, attach::WAKEUP_REST - Duration::from_secs(1));
    assert_eq!(d.kernel.inputs.len(), 1);
    wait(&mut d, Duration::from_secs(1));
    assert_eq!(d.kernel.inputs, vec!["one".to_string(), "two".to_string()]);
    run_ends(&mut d);

    wait(&mut d, Duration::from_secs(2));
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    goes_over(&mut d);
    assert_eq!(declines(&d, HostReason::Queue), 0);
    assert_eq!(d.kernel.inputs.len(), 2);
}

#[test]
fn a_wakeup_that_arrives_during_the_handover_is_cancelled_by_it_or_runs_when_it_fails() {
    let mut d = being_handed_over();
    d.event(Event::CronDue(Ok(vec!["check the build".into()])));
    assert!(!d.state.is_generating());
    goes_over(&mut d);
    shows(&d, &format!("{CANCELLED_THERE} MetaWork."));
    assert!(d.state.pending_cron.is_empty());
    assert_eq!(d.kernel.inputs, Vec::<String>::new());

    let mut d = being_handed_over_with(RUN);
    d.kernel.share.prepared.push_back(Prepared::RetryLater);
    d.event(Event::CronDue(Ok(vec!["check the build".into()])));
    late(&mut d);
    assert!(writable(&d));
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(d.kernel.inputs, vec!["check the build".to_string()]);
    assert!(d.state.is_generating());
    hides(&d, "Scheduled wake-up cancelled");
    unharmed(&d);
}

#[test]
fn a_wakeup_that_arrives_in_a_read_only_session_is_cancelled_with_a_line() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.event(Event::CronDue(Ok(vec!["check the build".into()])));
    assert!(!d.state.is_generating());
    assert!(d.state.pending_cron.is_empty());
    shows(&d, &format!("{CANCELLED_THERE} MetaWork."));
    unharmed(&d);
}

const STARTS: [&str; 8] = [
    "hello",
    "/retry",
    "/commit",
    "/review",
    "/init",
    "/compact",
    "/goal run 2",
    "!ls",
];

#[test]
fn nothing_typed_during_a_handover_starts_a_turn_or_gets_lost() {
    for line in STARTS {
        let mut d = being_handed_over();
        for c in line.chars() {
            char(&mut d, c);
        }
        press(&mut d, KeyCode::Enter);
        wait(&mut d, Duration::from_millis(100));
        assert!(!d.state.is_generating(), "{line}");
        shows(&d, "Handing over to MetaWork…");
        goes_over(&mut d);
        assert_eq!(d.kernel.inputs, Vec::<String>::new(), "{line}");
        shows(&d, &format!("Draft kept: \"{line}\""));
    }
}

#[test]
fn nothing_typed_in_a_read_only_session_starts_a_turn() {
    for line in STARTS {
        let mut d = viewing(holder("metawork", HolderPhase::Idle));
        d.state.clock += Duration::from_secs(2);
        d.event(Event::Tick);
        for c in line.chars().filter(|c| !matches!(c, 'c' | 'f' | 'r')) {
            char(&mut d, c);
        }
        press(&mut d, KeyCode::Enter);
        wait(&mut d, Duration::from_millis(100));
        assert!(!d.state.is_generating(), "{line}");
        assert_eq!(d.kernel.inputs, Vec::<String>::new(), "{line}");
        assert!(d.state.share.viewer().is_some(), "{line}");
        unharmed(&d);
    }
}

#[test]
fn a_message_that_waits_in_the_queue_does_not_start_during_a_handover() {
    let mut d = being_handed_over();
    d.state.queued.push(metacodes_tui::app::Queued {
        local: 99,
        text: "third".into(),
        sent: false,
        input_id: None,
    });
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(!d.state.is_generating());
    assert_eq!(d.state.queued.len(), 1);
    goes_over(&mut d);
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
}

#[test]
fn a_command_from_the_queue_starts_before_a_request_is_looked_at() {
    let mut d = shared("");
    d.kernel.compact_failure = Some("CoreError: summary refused".into());
    d.kernel.compact_held = true;
    d.kernel.share.hold_jobs = true;
    d.state.queued.push(metacodes_tui::app::Queued {
        local: 99,
        text: "/compact".into(),
        sent: false,
        input_id: None,
    });
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(d.state.is_compacting());
    assert!(d.state.share.ready());
    unharmed(&d);
}

#[test]
fn a_turn_whose_start_was_held_back_goes_back_to_the_box() {
    use metacodes_tui::app::Effect;
    let commit = {
        let mut d = shared("");
        send(&mut d, "/commit");
        d.kernel.inputs.remove(0)
    };
    for (effect, box_text, waiting) in [
        (Effect::RunInput("hello".into()), "hello", 0),
        (Effect::RunMacro(commit), "/commit", 0),
        (Effect::RunMacro("check the build".into()), "", 1),
    ] {
        let mut d = being_handed_over();
        d.state.start_generating();
        d.apply_effects(vec![effect]);
        assert!(!d.state.is_generating());
        assert_eq!(d.state.composer.text(), box_text);
        assert_eq!(d.state.pending_cron.len(), waiting);
        assert_eq!(d.kernel.inputs, Vec::<String>::new());
        goes_over(&mut d);
    }

    let mut d = shared("");
    wait(&mut d, attach::HANDOFF_POLL);
    d.state.start_generating();
    wait(&mut d, Duration::from_secs(5));
    assert!(d.state.is_generating());
    d.apply_effects(vec![Effect::RunInput("hello".into())]);
    assert!(d.state.is_generating());
    assert_eq!(d.kernel.inputs, vec!["hello".to_string()]);
    unharmed(&d);
}

fn is_too_large(d: &mut Driver) {
    let event = serde_json::json!({
        "model_error": {
            "category": "context_window",
            "code": oversize::MESSAGE_TOO_LARGE,
            "message": "The message is too large.",
        }
    });
    d.event(Event::Kernel(KernelMsg::Event(
        CoreEvent::decode(&event.to_string()).unwrap(),
    )));
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
        StopReason::ApiError,
        0,
        0,
    ))));
    assert!(!d.state.is_generating());
    shows(d, "Not sent: The message is too large.");
}

#[test]
fn a_message_that_never_started_does_not_come_back_again_with_a_later_turn_that_is_too_large() {
    use metacodes_tui::app::Effect;
    for (later, box_text) in [(None, ""), (Some("second"), "second")] {
        let mut d = being_handed_over_with(RUN);
        d.kernel.share.prepared.push_back(Prepared::RetryLater);
        d.state.start_generating();
        d.state.run_draft = Some("first".into());
        d.apply_effects(vec![Effect::RunInput("first".into())]);
        assert_eq!(d.state.composer.text(), "first");
        assert_eq!(d.kernel.inputs, Vec::<String>::new());

        late(&mut d);
        assert!(d.state.share.accepts_work());
        d.state.set_draft("");
        match later {
            Some(text) => send(&mut d, text),
            None => {
                d.state.start_generating();
                d.apply_effects(vec![Effect::RunMacro("check the build".into())]);
            }
        }
        assert_eq!(d.kernel.inputs.len(), 1);
        is_too_large(&mut d);
        assert_eq!(d.state.composer.text(), box_text);
    }
}

fn not_opened_while_replying(due: &str) -> Driver {
    let mut d = shared("assistant working\nend\nawait-input\nassistant done\nend\n");
    d.state.cron_poll = true;
    d.kernel
        .share
        .open_refusals
        .push_back(OpenRefusal::Failed("CoreError: gone".into()));
    send(&mut d, "go");
    choose_other(&mut d);
    send(&mut d, "one more thing");
    d.kernel.due.push(due.into());
    d.advance(4);
    shows(&d, "Could not open 'their work': CoreError: gone.");
    d
}

#[test]
fn a_wakeup_after_a_failed_resume_runs_here_and_leaves_the_returned_message_in_the_box() {
    let mut d = not_opened_while_replying("check the build");
    assert_eq!(d.state.composer.text(), "one more thing");
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
    wait(&mut d, attach::WAKEUP_REST);
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(
        d.kernel.inputs,
        vec!["go".to_string(), "check the build".to_string()]
    );
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OWN));
    assert_eq!(d.state.composer.text(), "one more thing");
    run_ends(&mut d);
    assert_eq!(d.state.composer.text(), "one more thing");
    assert_eq!(d.kernel.inputs.len(), 2);
    unharmed(&d);
}

#[test]
fn a_request_after_a_failed_resume_takes_the_session_with_the_returned_message_as_the_draft() {
    let mut d = not_opened_while_replying("check the build");
    d.kernel.due.clear();
    d.kernel.share.hold_jobs = true;
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(d.state.share.yielding().is_some());
    goes_over(&mut d);
    shows(&d, "Draft kept: \"one more thing\"");
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
}

#[test]
fn a_wakeup_after_a_failed_takeover_is_cancelled_and_the_reason_stays() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    d.kernel.share.handoff_answer = Some(HandoffAnswer::NotFound);
    char(&mut d, 'c');
    let told = "session not found, or it cannot be read; check permissions";
    shows(&d, told);
    d.event(Event::CronDue(Ok(vec!["check the build".into()])));
    wait(&mut d, attach::VIEW_PROBE);
    assert!(!d.state.is_generating());
    assert!(d.state.pending_cron.is_empty());
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    shows(&d, &format!("{CANCELLED_THERE} MetaWork."));
    shows(&d, told);
    unharmed(&d);
}

#[test]
fn a_request_right_after_esc_takes_the_session_and_drops_the_one_being_opened() {
    let mut d = choosing_with_one_more_thing_queued();
    d.kernel.share.hold_jobs = true;
    d.advance(4);
    shows(&d, share_text::OPENING);
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(d.state.share.yielding().is_none());
    press(&mut d, KeyCode::Esc);
    assert_eq!(d.state.composer.text(), "one more thing");
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert!(d.state.share.yielding().is_some());
    goes_over(&mut d);
    assert_eq!(count(&d, &Logged::Discard), 1);
    assert_eq!(d.kernel.still_open(), 0);
    shows(&d, "Draft kept: \"one more thing\"");
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
}

fn wakeup_of_the_new_session() -> Result<metacodes_tui::kernel::Wakeup, String> {
    Ok(metacodes_tui::kernel::Wakeup::Pending(
        metacodes_tui::kernel::ScheduledWakeup {
            id: "new-wakeup".into(),
            next_fire_unix: 1_900_000_000,
        },
    ))
}

type Leave = fn(&mut Driver);

const LEAVES: [(&str, bool, Leave); 5] = [
    ("resume", true, choose_other),
    ("read only", true, |d| {
        disk(d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
        choose_other(d);
        assert!(d.state.share.viewer().is_some());
        disk(d, OTHER).holder = None;
        wait(d, attach::VIEW_PROBE);
        press(d, KeyCode::Enter);
    }),
    ("clear", true, |d| send(d, "/clear")),
    ("clear alone", false, |d| send(d, "/clear")),
    ("resume alone", false, |d| {
        metacodes_tui::app::sessions::resumed(&mut d.state, "/resume x", &turn(1), false);
    }),
];

#[test]
fn a_wakeup_of_the_session_left_behind_does_not_run_in_the_next_one() {
    for (how, sharing, leave) in LEAVES {
        let mut d = shared("");
        d.state.share.on = sharing;
        d.kernel.share.on = sharing;
        d.state.cron_poll = true;
        d.state.pending_cron.push_back("old work".into());
        leave(&mut d);
        shows(&d, share_text::WAKEUP_LEFT_BEHIND);
        for _ in 0..3 {
            wait(&mut d, Duration::from_secs(2));
        }
        assert_eq!(d.kernel.inputs, Vec::<String>::new(), "{how}");
        assert!(!d.state.is_generating(), "{how}");
        unharmed(&d);
    }
}

#[test]
fn a_stop_owed_to_the_session_left_behind_does_not_cancel_a_wakeup_of_the_next_one() {
    for (how, sharing, leave) in LEAVES {
        let mut d = shared("");
        d.state.share.on = sharing;
        d.kernel.share.on = sharing;
        d.kernel.wakeup = Ok(metacodes_tui::kernel::Wakeup::Unlisted);
        d.state.wakeup_stop_owed = true;
        leave(&mut d);
        d.kernel.wakeup = wakeup_of_the_new_session();
        for _ in 0..3 {
            wait(&mut d, Duration::from_secs(2));
        }
        assert_eq!(d.kernel.cancelled_wakeups, Vec::<String>::new(), "{how}");
        hides(&d, "Scheduled wake-up cancelled");
        unharmed(&d);
    }
}

#[test]
fn a_stop_still_owed_ends_with_the_handover() {
    let mut d = shared("");
    d.kernel.wakeup = Ok(metacodes_tui::kernel::Wakeup::Unlisted);
    d.kernel.share.engine_wakeups = 1;
    d.state.wakeup_stop_owed = true;
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 1);
    assert!(!d.state.wakeup_stop_owed);
    shows(&d, &format!("{CANCELLED_THERE} MetaWork."));
    unharmed(&d);
}

fn list_open(sharing: bool) -> Driver {
    let mut d = waking(2, &["one"]);
    d.kernel.share.hold_jobs = false;
    d.state.share.on = sharing;
    d.kernel.share.on = sharing;
    send(&mut d, "/resume");
    assert!(d.state.resume_picker.is_some());
    for _ in 0..3 {
        wait(&mut d, Duration::from_secs(2));
    }
    d
}

#[test]
fn a_wakeup_due_behind_the_session_list_runs_once_when_the_list_is_closed() {
    for sharing in [true, false] {
        let mut d = list_open(sharing);
        assert_eq!(d.kernel.inputs, Vec::<String>::new());
        assert!(!d.state.is_generating());
        press(&mut d, KeyCode::Esc);
        assert!(d.state.resume_picker.is_none());
        wait(&mut d, Duration::from_secs(1));
        assert_eq!(d.kernel.inputs, vec!["one".to_string()]);
        run_ends(&mut d);
        for _ in 0..3 {
            wait(&mut d, attach::WAKEUP_REST);
        }
        assert_eq!(d.kernel.inputs.len(), 1);
        hides(&d, "Scheduled wake-up cancelled");
        unharmed(&d);
    }
}

#[test]
fn a_wakeup_due_behind_the_session_list_does_not_run_in_the_session_chosen_there() {
    let mut d = list_open(true);
    press(&mut d, KeyCode::Enter);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OTHER));
    shows(&d, share_text::WAKEUP_LEFT_BEHIND);
    for _ in 0..3 {
        wait(&mut d, attach::WAKEUP_REST);
    }
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    unharmed(&d);
}

#[test]
fn a_request_is_answered_while_a_wakeup_waits_behind_the_session_list() {
    let mut d = list_open(true);
    for asked in 1..=2 {
        their_request(&mut d);
        wait(&mut d, attach::HANDOFF_POLL);
        assert_eq!(declines(&d, HostReason::Queue), asked);
        assert!(d.state.share.ready());
    }
    assert_eq!(count(&d, &Logged::Release(OWN.into())), 0);
    press(&mut d, KeyCode::Esc);
    wait(&mut d, attach::HANDOFF_POLL);
    assert_eq!(d.kernel.inputs, vec!["one".to_string()]);
    run_ends(&mut d);
    their_request(&mut d);
    wait(&mut d, attach::HANDOFF_POLL);
    goes_over(&mut d);
}

#[test]
fn a_wakeup_waits_only_behind_a_box_that_takes_an_answer() {
    use metacodes_tui::app::help::HelpDialog;
    use metacodes_tui::app::model_picker::Picker;
    use metacodes_tui::app::skills::SkillsDialog;
    use metacodes_tui::app::viewer::Viewer;
    type Open = fn(&mut Driver);
    let boxes: [(&str, bool, Open); 6] = [
        ("a proposed Teamwork task", false, |d| {
            d.state.teamwork = Some(metacodes_tui::app::teamwork::Pending {
                stage: metacodes_tui::app::teamwork::Stage::Deciding,
                run_id: "run-1".into(),
                request: "tidy the tree".into(),
                terms: String::new(),
                proposal: "Tidy the tree.".into(),
                approved: None,
                edit: String::new(),
                cancelled: false,
            });
        }),
        ("transcript", true, |d| {
            d.state.viewer = Some(Viewer::build(&[], 90));
        }),
        ("help", true, |d| {
            d.state.help_dialog = Some(HelpDialog::new(0));
        }),
        ("models", false, |d| {
            d.state.picker = Some(Picker::open_with_remembered(
                None,
                &std::collections::BTreeMap::new(),
            ));
        }),
        ("skills", false, |d| {
            d.state.skills_dialog = Some(SkillsDialog::new(None, Vec::new()));
        }),
        ("feedback", false, |d| send(d, "/feedback it is slow")),
    ];
    for (name, runs, open) in boxes {
        let mut d = waking(1, &["one"]);
        d.kernel.share.hold_jobs = false;
        open(&mut d);
        assert!(!attach::surface_clear(&d.state), "{name}");
        wait(&mut d, Duration::from_secs(2));
        wait(&mut d, Duration::from_secs(2));
        assert_eq!(d.kernel.inputs.len(), usize::from(runs), "{name}");
        unharmed(&d);
    }
}

#[test]
fn choosing_the_session_that_is_already_open_keeps_its_wakeup() {
    let mut d = list_open(true);
    press(&mut d, KeyCode::Down);
    press(&mut d, KeyCode::Enter);
    assert!(d.state.resume_picker.is_none());
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OWN));
    shows(&d, "Resumed");
    hides(&d, "Scheduled wake-up cancelled");
    wait(&mut d, Duration::from_secs(1));
    assert_eq!(d.kernel.inputs, vec!["one".to_string()]);
    run_ends(&mut d);

    d.state.wakeup_stop_owed = true;
    d.kernel.wakeup = Ok(metacodes_tui::kernel::Wakeup::Unlisted);
    send(&mut d, "/resume");
    press(&mut d, KeyCode::Down);
    press(&mut d, KeyCode::Enter);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(OWN));
    assert!(d.state.wakeup_stop_owed);
    unharmed(&d);
}

#[test]
fn release_failed_hides_raw_engine_error_names_while_preserving_readable_words() {
    assert_eq!(
        share_text::release_failed("disk full: ENOSPC"),
        "Not released: disk full."
    );
    assert!(!share_text::release_failed("\u{202E}disk is full").contains('\u{202E}'));
    assert!(!share_text::release_failed("\u{202E}CoreError: ReleaseFailed").contains("CoreError"));
    assert_eq!(
        share_text::release_failed("CoreError: ReleaseFailed"),
        "Not released: could not hand over this session; try again in a moment."
    );
    assert_eq!(
        share_text::release_failed("CoreError: core error: ReleaseFailed"),
        "Not released: could not hand over this session; try again in a moment."
    );
    assert_eq!(
        share_text::release_failed("InvalidState: SessionOpen"),
        "Not released: could not hand over this session; try again in a moment."
    );
    assert_eq!(
        share_text::release_failed("InvalidState: invalid state: SessionOpen"),
        "Not released: could not hand over this session; try again in a moment."
    );
    assert_eq!(
        share_text::release_failed("InternalError: FooBar"),
        "Not released: could not hand over this session; try again in a moment."
    );
    assert_eq!(
        share_text::release_failed("CoreError: core error: OutOfMemory"),
        "Not released: could not hand over this session; try again in a moment."
    );
    assert_eq!(
        share_text::release_failed("disk is full"),
        "Not released: disk is full."
    );
    assert_eq!(
        share_text::release_failed("CoreError: OpenFailed"),
        "Not released: its saved files could not be opened; check that you may read and write them."
    );
}
