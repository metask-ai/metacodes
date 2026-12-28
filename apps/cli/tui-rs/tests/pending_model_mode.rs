mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::attach;
use metacodes_tui::app::calls::Ask;
use metacodes_tui::app::model_picker;
use metacodes_tui::kernel::CompactOutcome;
use metacodes_tui::kernel::CompactReport;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::OpenTarget;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::kernel::fake_share::Disk;
use metacodes_tui::kernel::fake_share::holder;
use metacodes_tui::kernel::share::Holder;
use metacodes_tui::kernel::share::HolderPhase;
use metacodes_tui::transcript::CellKind;

const OWN: &str = "aaaa00000000000000000001";
const OTHER: &str = "bbbb00000000000000000002";

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

fn wait(d: &mut Driver, time: Duration) {
    d.state.clock += time;
    d.event(Event::Tick);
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

fn shared() -> Driver {
    let mut d = Driver::new("", 90, 30, Path::new("/work/project"));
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

fn viewing(held_by: Holder) -> Driver {
    let mut d = shared();
    disk(&mut d, OTHER).holder = Some(held_by);
    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    d.kernel.share.log.clear();
    d
}

fn commit(id: &str, name: &str) -> model_picker::Commit {
    model_picker::Commit {
        offer_id: id.into(),
        revision: 1,
        display_name: name.into(),
        controls: Vec::new(),
        effort_label: None,
        scope: model_picker::Scope::Session,
    }
}

fn screen(d: &Driver) -> String {
    d.rows().join("\n")
}

fn card_command(d: &mut Driver, cmd: &str) {
    d.event(key(KeyCode::Char('/')));
    d.event(Event::Paste(cmd.into()));
    d.event(key(KeyCode::Enter));
}

fn has_notice(d: &Driver, needle: &str) -> bool {
    let in_cells = d
        .state
        .transcript
        .cells()
        .iter()
        .any(|c| c.text.contains(needle));
    let in_notice = d
        .state
        .share
        .notice
        .as_deref()
        .is_some_and(|n| n.contains(needle));
    in_cells || in_notice
}

#[test]
fn selecting_models_while_viewing_keeps_last_choice_announces_it_and_applies_on_takeover() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    assert!(!d.state.share.accepts_work());

    let fx1 = attach::without_session(
        &mut d.state,
        vec![Effect::SelectOffer(commit("m1", "Model One"))],
    );
    d.apply_effects(fx1);
    assert!(d.kernel.selections.is_empty());
    assert!(has_notice(&d, "Model One"));
    assert!(has_notice(&d, "continue this session"));

    let fx2 = attach::without_session(
        &mut d.state,
        vec![Effect::SelectOffer(commit("m2", "Model Two"))],
    );
    d.apply_effects(fx2);
    assert!(d.kernel.selections.is_empty());
    assert!(has_notice(&d, "Model Two"));
    assert!(has_notice(&d, "continue this session"));
    assert!(screen(&d).contains("Model Two"));

    d.event(key(KeyCode::Char('c')));
    disk(&mut d, OTHER).holder = None;
    wait(&mut d, attach::TAKEOVER_PROBE);

    assert!(d.state.share.accepts_work());
    let applied: Vec<&str> = d
        .kernel
        .selections
        .iter()
        .map(|c| c.offer_id.as_str())
        .collect();
    assert_eq!(applied, vec!["m2"]);
    assert!(
        d.state
            .share
            .notice
            .as_deref()
            .is_none_or(|n| !n.contains("Model queued:"))
    );
}

#[test]
fn pending_model_for_viewed_session_is_discarded_when_switching_to_another_session() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    assert!(!d.state.share.accepts_work());

    let fx = attach::without_session(
        &mut d.state,
        vec![Effect::SelectOffer(commit("m1", "Model One"))],
    );
    d.apply_effects(fx);
    assert!(d.kernel.selections.is_empty());
    assert!(has_notice(&d, "Model One"));

    card_command(&mut d, "resume");
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));

    assert!(d.state.share.accepts_work());
    assert!(d.kernel.selections.is_empty());
    assert!(
        d.state
            .share
            .notice
            .as_deref()
            .is_none_or(|n| !n.contains("Model queued:"))
    );
}

#[test]
fn pending_model_for_viewed_session_is_discarded_when_clearing_for_new_session() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    assert!(!d.state.share.accepts_work());

    let fx = attach::without_session(
        &mut d.state,
        vec![Effect::SelectOffer(commit("m1", "Model One"))],
    );
    d.apply_effects(fx);
    assert!(has_notice(&d, "Model One"));

    card_command(&mut d, "clear");

    assert!(d.state.share.accepts_work());
    assert!(d.kernel.selections.is_empty());
    assert!(
        d.state
            .share
            .notice
            .as_deref()
            .is_none_or(|n| !n.contains("Model queued:"))
    );
}

#[test]
fn model_chosen_while_opening_a_session_applies_when_that_session_finishes_opening() {
    let mut d = shared();
    d.kernel.share.hold_jobs = true;
    let target = OpenTarget {
        id: OTHER.into(),
        line: "/resume their work".into(),
        title: Some("their work".into()),
        untitled: false,
    };
    let fx = attach::open(&mut d.state, target);
    d.apply_effects(fx);
    assert!(d.state.share.opening());
    assert!(!d.state.share.accepts_work());

    let fx = attach::without_session(
        &mut d.state,
        vec![Effect::SelectOffer(commit("m1", "Model One"))],
    );
    d.apply_effects(fx);
    assert!(d.kernel.selections.is_empty());
    assert!(has_notice(&d, "Model One"));
    assert!(has_notice(&d, "once the session opens"));

    d.kernel.share.hold_jobs = false;
    while d.kernel.finish_held_job() {
        d.drain();
    }

    let applied: Vec<&str> = d
        .kernel
        .selections
        .iter()
        .map(|c| c.offer_id.as_str())
        .collect();
    assert_eq!(applied, vec!["m1"]);
    assert!(
        d.state
            .share
            .notice
            .as_deref()
            .is_none_or(|n| !n.contains("Model queued:"))
    );
}

#[test]
fn mode_command_while_compacting_queues_pending_mode_instead_of_error() {
    let mut d = Driver::new("", 90, 30, Path::new("/work/project"));
    d.state.start_compacting();
    d.kernel.refuse_mode = Some("Busy: compacting".into());

    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::KernelReply {
            ask: Ask::Mode(Some("acceptEdits".into())),
            result: Err("Busy: compacting".into()),
        },
        now,
    );
    d.apply_effects(fx);
    assert_eq!(d.state.pending_mode.as_deref(), Some("accept_edits"));
    assert!(
        !d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.kind == CellKind::ResultDanger)
    );
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.kind == CellKind::Notice && c.text.contains("accept edits"))
    );

    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::KernelReply {
            ask: Ask::Mode(Some("bypassPermissions".into())),
            result: Err("Busy: compacting".into()),
        },
        now,
    );
    d.apply_effects(fx);
    assert_eq!(d.state.pending_mode.as_deref(), Some("full_access"));

    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::KernelReply {
            ask: Ask::Mode(Some("default".into())),
            result: Err("Busy: compacting".into()),
        },
        now,
    );
    d.apply_effects(fx);
    assert_eq!(d.state.pending_mode, None);

    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::KernelReply {
            ask: Ask::Mode(Some("acceptEdits".into())),
            result: Err("Busy: compacting".into()),
        },
        now,
    );
    d.apply_effects(fx);
    assert_eq!(d.state.pending_mode.as_deref(), Some("accept_edits"));

    d.kernel.refuse_mode = None;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::Kernel(KernelMsg::Compacted(Ok(CompactReport {
            outcome: CompactOutcome::Compacted,
            before_tokens: 1000,
            after_tokens: 400,
            messages: 4,
            window_tokens: 10000,
            threshold: 8000,
            reason: String::new(),
        }))),
        now,
    );
    d.apply_effects(fx);

    assert_eq!(d.state.pending_mode, None);
    assert_eq!(d.kernel.modes, vec!["accept_edits".to_string()]);
    assert_eq!(d.state.info.permission_mode, "accept_edits");
}

#[test]
fn pending_model_is_discarded_when_opening_a_session_fails() {
    let mut d = shared();
    d.kernel.share.hold_jobs = true;
    let target = OpenTarget {
        id: OTHER.into(),
        line: "/resume their work".into(),
        title: Some("their work".into()),
        untitled: false,
    };
    let fx = attach::open(&mut d.state, target);
    d.apply_effects(fx);
    assert!(d.state.share.opening());

    let fx = attach::without_session(
        &mut d.state,
        vec![Effect::SelectOffer(commit("m1", "Model One"))],
    );
    d.apply_effects(fx);
    assert!(d.state.share.pending_model.is_some());
    assert!(has_notice(&d, "Model queued:"));

    d.kernel
        .share
        .read_errors
        .push_back("disk read failed".into());
    d.kernel.share.hold_jobs = false;
    while d.kernel.finish_held_job() {
        d.drain();
    }

    assert!(d.state.share.pending_model.is_none());
    assert!(d.kernel.selections.is_empty());
    assert!(
        d.state
            .share
            .notice
            .as_deref()
            .is_none_or(|n| !n.contains("Model queued:"))
    );
}

#[test]
fn pending_model_notice_survives_background_probe_while_read_only() {
    let mut d = viewing(holder("metawork", HolderPhase::Idle));
    assert!(d.state.share.read_only());

    let fx = attach::without_session(
        &mut d.state,
        vec![Effect::SelectOffer(commit("m1", "Model One"))],
    );
    d.apply_effects(fx);
    assert!(
        d.state
            .share
            .notice
            .as_deref()
            .is_some_and(|n| n.contains("Model queued:") && n.contains("Model One"))
    );

    wait(&mut d, attach::VIEW_PROBE);

    assert!(d.state.share.read_only());
    assert!(d.state.share.pending_model.is_some());
    assert!(
        d.state
            .share
            .notice
            .as_deref()
            .is_some_and(|n| n.contains("Model queued:") && n.contains("Model One"))
    );
}
