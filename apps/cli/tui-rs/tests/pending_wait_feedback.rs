mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::AgentJob;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::agents::AgentView;
use metacodes_tui::app::attach;
use metacodes_tui::app::model_picker;
use metacodes_tui::app::share_text;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::kernel::fake_share::Disk;
use metacodes_tui::kernel::fake_share::holder;
use metacodes_tui::kernel::share::HolderPhase;
use metacodes_tui::transcript::CellKind;

const OWN: &str = "aaaa00000000000000000001";
const OTHER: &str = "bbbb00000000000000000002";

fn dispatch_raw(d: &mut Driver, ev: Event) -> Vec<Effect> {
    let now = d.state.clock;
    metacodes_tui::app::dispatch(&mut d.state, ev, now)
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ctrl(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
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
    static NEXT_ROOT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let mut d = Driver::new("", 90, 30, Path::new("/work/project"));
    let root = std::env::temp_dir().join(format!(
        "wait-test-{}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos(),
        NEXT_ROOT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
    ));
    let _ = std::fs::create_dir_all(&root);
    d.state.state_root = Some(root);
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

fn state_viewing() -> Driver {
    let mut d = shared();
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    assert!(d.state.share.viewer().is_some());
    assert!(d.state.share.shows_card());
    d.state.clock += Duration::from_secs(1);
    d
}

fn state_requesting() -> Driver {
    let mut d = state_viewing();
    d.event(key(KeyCode::Char('c')));
    assert!(matches!(
        d.state.share.viewer().unwrap().takeover(),
        attach::Takeover::Requesting { .. }
    ));
    d.state.clock += Duration::from_secs(1);
    d
}

fn state_opening_viewing() -> Driver {
    let mut d = shared();
    disk(&mut d, OTHER).holder = Some(holder("metawork", HolderPhase::Idle));
    d.kernel.share.hold_jobs = true;
    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    assert!(d.state.share.opening());
    assert!(!d.state.share.shows_card());
    d
}

fn count_notices(d: &Driver, needle: &str) -> usize {
    d.state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Notice && c.text.contains(needle))
        .count()
}

fn screen(d: &Driver) -> String {
    d.rows().join("\n")
}

fn cleanup(d: &Driver) {
    if let Some(root) = &d.state.state_root {
        let _ = std::fs::remove_dir_all(root);
    }
}

#[test]
fn opening_submit_shows_single_notice_and_keeps_atomic_paste_delete() {
    let mut d = state_opening_viewing();
    d.event(Event::Paste("line1\nline2\nline3\nline4\nline5".into()));
    assert_eq!(d.state.composer.text(), "[Pasted text #1 +4 lines]");

    d.event(key(KeyCode::Enter));
    d.event(key(KeyCode::Enter));
    d.event(key(KeyCode::Enter));

    assert_eq!(d.state.composer.text(), "[Pasted text #1 +4 lines]");
    assert_eq!(d.state.session_pastes, vec![1]);
    assert_eq!(
        d.state.share.notice.as_deref(),
        Some(share_text::OPENING_WAIT_NOTICE)
    );
    assert_eq!(count_notices(&d, share_text::OPENING_WAIT_NOTICE), 1);
    assert!(
        screen(&d).contains(share_text::OPENING_WAIT_NOTICE),
        "expected opening wait notice on screen:\n{}",
        screen(&d)
    );

    d.event(key(KeyCode::Backspace));
    assert_eq!(d.state.composer.text(), "");

    d.event(Event::Paste("!echo hello".into()));
    d.event(key(KeyCode::Enter));
    assert!(d.state.shell_mode);
    assert_eq!(d.state.composer.text(), "echo hello");
    assert_eq!(count_notices(&d, share_text::OPENING_WAIT_NOTICE), 1);

    d.event(key(KeyCode::Esc));
    assert!(!d.state.share.opening());
    assert_ne!(
        d.state.share.notice.as_deref(),
        Some(share_text::OPENING_WAIT_NOTICE)
    );
    cleanup(&d);
}

#[test]
fn opening_submit_preserves_pending_model_notice() {
    let mut d = state_opening_viewing();
    let offer = model_picker::Commit {
        offer_id: "m1".into(),
        revision: 1,
        display_name: "Model One".into(),
        controls: Vec::new(),
        effort_label: None,
        scope: model_picker::Scope::Session,
    };
    let fx = attach::without_session(&mut d.state, vec![Effect::SelectOffer(offer)]);
    assert_eq!(fx, vec![Effect::RedrawNow]);
    let model_notice = d.state.share.notice.clone().unwrap();
    assert!(model_notice.starts_with(share_text::PENDING_MODEL_PREFIX));

    d.event(Event::Paste("hello".into()));
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.share.notice.as_deref(), Some(model_notice.as_str()));
    assert_eq!(count_notices(&d, share_text::OPENING_WAIT_NOTICE), 1);
    cleanup(&d);
}

#[test]
fn kill_background_shows_single_wait_notice_in_all_blocked_states() {
    let mut viewing = state_viewing();
    for _ in 0..3 {
        let fx1 = dispatch_raw(&mut viewing, ctrl('x'));
        let fx2 = dispatch_raw(&mut viewing, ctrl('k'));
        assert!(fx1.is_empty());
        assert!(!fx2.iter().any(|e| matches!(e, Effect::KillBackground)));
    }
    assert_eq!(
        viewing.state.share.notice.as_deref(),
        Some(share_text::TAKEOVER_WAIT_NOTICE)
    );
    assert_eq!(count_notices(&viewing, share_text::TAKEOVER_WAIT_NOTICE), 1);
    cleanup(&viewing);

    let mut requesting = state_requesting();
    for _ in 0..3 {
        let fx1 = dispatch_raw(&mut requesting, ctrl('x'));
        let fx2 = dispatch_raw(&mut requesting, ctrl('k'));
        assert!(fx1.is_empty());
        assert!(!fx2.iter().any(|e| matches!(e, Effect::KillBackground)));
    }
    assert_eq!(
        requesting.state.share.notice.as_deref(),
        Some(share_text::TAKEOVER_WAIT_NOTICE)
    );
    assert_eq!(
        count_notices(&requesting, share_text::TAKEOVER_WAIT_NOTICE),
        1
    );
    cleanup(&requesting);

    let mut opening = state_opening_viewing();
    for _ in 0..3 {
        let fx1 = dispatch_raw(&mut opening, ctrl('x'));
        let fx2 = dispatch_raw(&mut opening, ctrl('k'));
        assert!(fx1.is_empty());
        assert!(!fx2.iter().any(|e| matches!(e, Effect::KillBackground)));
    }
    assert_eq!(
        opening.state.share.notice.as_deref(),
        Some(share_text::OPENING_WAIT_NOTICE)
    );
    assert_eq!(count_notices(&opening, share_text::OPENING_WAIT_NOTICE), 1);
    assert!(
        screen(&opening).contains(share_text::OPENING_WAIT_NOTICE),
        "expected opening wait notice on screen:\n{}",
        screen(&opening)
    );
    cleanup(&opening);
}

#[test]
fn opening_agent_manual_actions_notify_while_tick_poll_stays_silent() {
    let mut d = state_opening_viewing();
    d.state.agents.push(AgentJob {
        id: "agent-1".into(),
        agent_type: "general".into(),
        desc: "worker".into(),
        state: "running".into(),
        tool_calls: 0,
        tokens: 0,
        started: d.state.clock,
        ended: None,
    });
    d.state.switcher.view = AgentView::Viewing;
    d.state.switcher.viewing_id = Some("agent-1".into());
    d.state.switcher.selection_active = true;
    d.state.switcher.sel = 1;

    for _ in 0..3 {
        d.state.clock += Duration::from_secs(1);
        let fx = dispatch_raw(&mut d, Event::Tick);
        assert!(!fx.iter().any(|e| matches!(e, Effect::FetchAgentOutput(_))));
    }
    assert_eq!(d.state.share.notice, None);
    assert_eq!(count_notices(&d, share_text::OPENING_WAIT_NOTICE), 0);

    let stop_fx = dispatch_raw(&mut d, key(KeyCode::Char('x')));
    assert!(
        !stop_fx
            .iter()
            .any(|e| matches!(e, Effect::StopAgent { .. }))
    );
    assert_eq!(count_notices(&d, share_text::OPENING_WAIT_NOTICE), 1);

    d.state.switcher.view = AgentView::List;
    d.state.switcher.sel = 1;
    let fetch_fx = dispatch_raw(&mut d, key(KeyCode::Enter));
    assert!(
        !fetch_fx
            .iter()
            .any(|e| matches!(e, Effect::FetchAgentOutput(_)))
    );
    assert_eq!(count_notices(&d, share_text::OPENING_WAIT_NOTICE), 1);
    cleanup(&d);
}

#[test]
fn takeover_requesting_flashes_card_on_plain_and_slash_keys() {
    let mut d = state_requesting();
    for code in [KeyCode::Char('/'), KeyCode::Char('a'), KeyCode::Enter] {
        d.state.clock += Duration::from_secs(2);
        assert!(!d.state.share.viewer().unwrap().flashing(d.state.clock));
        d.event(key(code));
        assert!(
            d.state.share.viewer().unwrap().flashing(d.state.clock),
            "expected flash for {code:?}"
        );
    }
    d.event(key(KeyCode::Esc));
    assert!(!matches!(
        d.state.share.viewer().unwrap().takeover(),
        attach::Takeover::Requesting { .. }
    ));
    cleanup(&d);
}

#[test]
fn opening_rereading_clears_wait_notice_when_read_finishes() {
    let mut d = shared();
    d.kernel.share.hold_jobs = true;
    send(&mut d, "/resume");
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    assert!(d.state.share.opening());
    assert!(!d.state.share.shows_card());

    d.event(Event::Paste("hello".into()));
    d.event(key(KeyCode::Enter));
    assert_eq!(
        d.state.share.notice.as_deref(),
        Some(share_text::OPENING_WAIT_NOTICE)
    );
    assert_eq!(count_notices(&d, share_text::OPENING_WAIT_NOTICE), 1);

    d.kernel.share.hold_jobs = false;
    while d.kernel.finish_held_job() {
        d.drain();
    }

    assert!(!d.state.share.opening());
    assert_eq!(d.state.share.notice, None);
    assert!(!screen(&d).contains(share_text::OPENING_WAIT_NOTICE));
    cleanup(&d);
}

#[test]
fn opening_submit_keeps_atomic_paste_delete_after_cjk_prefix() {
    let mut d = state_opening_viewing();
    d.event(Event::Paste("请看这段：".into()));
    d.event(Event::Paste("line1\nline2\nline3\nline4\nline5".into()));
    assert_eq!(
        d.state.composer.text(),
        "请看这段：[Pasted text #1 +4 lines]"
    );

    d.event(key(KeyCode::Enter));
    assert_eq!(
        d.state.composer.text(),
        "请看这段：[Pasted text #1 +4 lines]"
    );
    assert_eq!(
        d.state.share.notice.as_deref(),
        Some(share_text::OPENING_WAIT_NOTICE)
    );

    d.event(key(KeyCode::Backspace));
    assert_eq!(d.state.composer.text(), "请看这段：");
    cleanup(&d);
}
