mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::goal::WAKEUP_CANCELLED;
use metacodes_tui::kernel::ScheduledWakeup;
use metacodes_tui::kernel::Wakeup;
use metacodes_tui::kernel::wakeup_in;
use metacodes_tui::transcript::CellKind;

const REPLY: &str = "user q\nassistant a\nstream b\nend\n";
const STOPPED: &str = "Loop continuation stopped.";

fn driver(script: &str) -> Driver {
    Driver::new(script, 100, 30, Path::new("/work/project"))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn cells(d: &Driver) -> Vec<(CellKind, String)> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| (c.kind, c.text.clone()))
        .collect()
}

fn count(d: &Driver, text: &str) -> usize {
    cells(d).iter().filter(|(_, t)| t == text).count()
}

fn scheduled(id: &str) -> Result<Wakeup, String> {
    Ok(Wakeup::Pending(ScheduledWakeup {
        id: id.to_string(),
        next_fire_unix: 4_102_444_800,
    }))
}

fn later(d: &mut Driver) {
    d.state.clock += Duration::from_secs(1);
    d.event(Event::Tick);
}

#[test]
fn loop_off_and_goal_stop_cancel_the_scheduled_wakeup() {
    for command in ["/loop off", "/loop stop", "/goal stop"] {
        let mut d = driver("");
        d.state.loop_remaining = Some(4);
        d.kernel.wakeup = scheduled("wake-1");
        send(&mut d, command);
        assert_eq!(d.kernel.cancelled_wakeups, vec!["wake-1"], "{command}");
        assert_eq!(d.state.loop_remaining, None, "{command}");
        assert!(!d.state.wakeup_stop_owed, "{command}");
        let shown = cells(&d);
        assert_eq!(
            &shown[shown.len() - 2..],
            [
                (CellKind::CommandResult, STOPPED.to_string()),
                (CellKind::ResultDim, WAKEUP_CANCELLED.to_string()),
            ],
            "{command}"
        );
    }
}

#[test]
fn stopping_with_no_wakeup_scheduled_cancels_nothing_and_says_nothing_more() {
    for command in ["/loop off", "/goal stop"] {
        let mut d = driver("");
        d.state.loop_remaining = Some(4);
        send(&mut d, command);
        assert!(d.kernel.cancelled_wakeups.is_empty(), "{command}");
        assert!(!d.state.wakeup_stop_owed, "{command}");
        assert_eq!(cells(&d).last().unwrap().1, STOPPED, "{command}");
        assert_eq!(count(&d, WAKEUP_CANCELLED), 0, "{command}");
    }
}

#[test]
fn a_stop_typed_during_a_reply_cancels_the_wakeup_once_the_reply_ends() {
    for command in ["/loop off", "/goal stop"] {
        let mut d = driver(REPLY);
        d.state.cron_poll = true;
        d.advance(2);
        assert!(d.state.is_generating(), "{command}");
        d.kernel.wakeup = scheduled("wake-2");
        d.kernel.due = vec!["wake up".into()];
        send(&mut d, command);
        assert_eq!(count(&d, STOPPED), 1, "{command}");
        assert!(d.state.wakeup_stop_owed, "{command}");
        later(&mut d);
        assert!(d.kernel.cancelled_wakeups.is_empty(), "{command}");
        assert!(d.state.wakeup_stop_owed, "{command}");
        d.advance(2);
        assert!(!d.state.is_generating(), "{command}");
        assert_eq!(d.kernel.cancelled_wakeups, vec!["wake-2"], "{command}");
        assert!(!d.state.wakeup_stop_owed, "{command}");
        assert_eq!(count(&d, WAKEUP_CANCELLED), 1, "{command}");
        assert_eq!(d.kernel.due, vec!["wake up".to_string()], "{command}");
        assert_eq!(d.kernel.inputs, vec!["q".to_string()], "{command}");
    }
}

#[test]
fn a_stop_the_kernel_cannot_take_yet_is_retried_before_any_due_prompt_is_taken() {
    let mut d = driver("");
    d.state.cron_poll = true;
    d.kernel.wakeup = Ok(Wakeup::Unlisted);
    d.kernel.due = vec!["wake up".into()];
    send(&mut d, "/loop off");
    assert!(d.state.wakeup_stop_owed);
    later(&mut d);
    later(&mut d);
    assert!(d.state.wakeup_stop_owed);
    assert_eq!(d.kernel.due, vec!["wake up".to_string()]);
    assert!(d.kernel.inputs.is_empty());

    d.kernel.wakeup = scheduled("wake-3");
    later(&mut d);
    assert_eq!(d.kernel.cancelled_wakeups, vec!["wake-3"]);
    assert!(!d.state.wakeup_stop_owed);
    assert_eq!(count(&d, WAKEUP_CANCELLED), 1);
    assert_eq!(d.kernel.due, vec!["wake up".to_string()]);

    later(&mut d);
    assert_eq!(d.kernel.inputs, vec!["wake up".to_string()]);
}

#[test]
fn an_owed_stop_is_not_asked_again_within_the_poll_interval() {
    let mut d = driver("");
    d.kernel.wakeup = Ok(Wakeup::Unlisted);
    send(&mut d, "/loop off");
    later(&mut d);
    d.kernel.wakeup = scheduled("wake-4");
    d.state.clock += Duration::from_millis(200);
    d.event(Event::Tick);
    assert!(d.kernel.cancelled_wakeups.is_empty());
    later(&mut d);
    assert_eq!(d.kernel.cancelled_wakeups, vec!["wake-4"]);
}

#[test]
fn a_wakeup_the_kernel_refuses_to_cancel_is_reported_once() {
    let mut d = driver("");
    d.state.loop_remaining = Some(2);
    d.kernel.wakeup = scheduled("wake-5");
    d.kernel.refuse_wakeup_cancel = Some("job_not_found".into());
    send(&mut d, "/loop off");
    assert_eq!(
        cells(&d).last().unwrap(),
        &(
            CellKind::ResultDanger,
            "could not cancel the scheduled wakeup: job_not_found".to_string()
        )
    );
    assert_eq!(d.state.loop_remaining, None);
    assert!(!d.state.wakeup_stop_owed);
    let before = cells(&d).len();
    later(&mut d);
    assert_eq!(cells(&d).len(), before);
}

#[test]
fn a_listing_that_cannot_tell_which_job_is_the_wakeup_is_reported() {
    let mut d = driver("");
    d.kernel.wakeup = Err("WakeupIdentityUnavailable".into());
    send(&mut d, "/goal stop");
    assert_eq!(
        cells(&d).last().unwrap(),
        &(
            CellKind::ResultDanger,
            "could not cancel the scheduled wakeup: WakeupIdentityUnavailable".to_string()
        )
    );
    assert!(d.kernel.cancelled_wakeups.is_empty());
}

#[test]
fn the_wakeup_is_the_one_scheduled_job_the_listing_marks_dynamic() {
    let listing = r#"{"revision":7,"changed":true,"shell":[],"scheduled":[
        {"kind":"scheduled","id":"once","next_fire_unix":10,"recurring":null,"dynamic_wakeup":false},
        {"kind":"scheduled","id":"every","next_fire_unix":20,"recurring":"* * * * *","dynamic_wakeup":false},
        {"kind":"scheduled","id":"wake","next_fire_unix":30,"recurring":null,"dynamic_wakeup":true}
    ],"agent":[]}"#;
    assert_eq!(
        wakeup_in(listing),
        Ok(Wakeup::Pending(ScheduledWakeup {
            id: "wake".into(),
            next_fire_unix: 30,
        }))
    );
    let ordinary = r#"{"revision":7,"changed":true,"shell":[],"scheduled":[
        {"kind":"scheduled","id":"once","next_fire_unix":10,"recurring":null,"dynamic_wakeup":false}
    ],"agent":[]}"#;
    assert_eq!(wakeup_in(ordinary), Ok(Wakeup::Absent));
    assert_eq!(
        wakeup_in(r#"{"revision":1,"changed":true,"shell":[],"scheduled":[],"agent":[]}"#),
        Ok(Wakeup::Absent)
    );
}

#[test]
fn a_listing_taken_during_a_run_does_not_say_whether_a_wakeup_is_scheduled() {
    assert_eq!(
        wakeup_in(r#"{"revision":1,"changed":true,"shell":[],"scheduled":null,"agent":[]}"#),
        Ok(Wakeup::Unlisted)
    );
    assert_eq!(
        wakeup_in(r#"{"revision":1,"changed":false}"#),
        Ok(Wakeup::Unlisted)
    );
}

#[test]
fn a_listing_without_the_wakeup_mark_or_with_two_wakeups_is_refused() {
    let unmarked = r#"{"revision":1,"changed":true,"scheduled":[
        {"kind":"scheduled","id":"wake","next_fire_unix":30,"recurring":null,"dynamic_wakeup":true},
        {"kind":"scheduled","id":"old","next_fire_unix":1,"recurring":null}
    ]}"#;
    assert_eq!(
        wakeup_in(unmarked),
        Err("WakeupIdentityUnavailable".to_string())
    );
    let two = r#"{"revision":1,"changed":true,"scheduled":[
        {"kind":"scheduled","id":"one","next_fire_unix":0,"recurring":null,"dynamic_wakeup":true},
        {"kind":"scheduled","id":"two","next_fire_unix":0,"recurring":null,"dynamic_wakeup":true}
    ]}"#;
    assert_eq!(wakeup_in(two), Err("InvalidResponse".to_string()));
    assert_eq!(wakeup_in("not json"), Err("InvalidResponse".to_string()));
}
