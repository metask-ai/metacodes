mod common;
use std::path::Path;

use common::Driver;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::kernel::protections::AbandonedNotice;
use metacodes_tui::kernel::protections::RunJournal;
use metacodes_tui::kernel::protections::StallGate;
use metacodes_tui::kernel::protections::abandoned_notice;
use metacodes_tui::kernel::protections::run_constraints;
use metacodes_tui::transcript::CellKind;
use serde_json::json;

fn constraints(journal: RunJournal, stall_gate: StallGate) -> serde_json::Value {
    serde_json::from_str(&run_constraints(journal, stall_gate)).unwrap()
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

#[test]
fn every_run_asks_for_the_stall_gate_project_rules_and_the_journal_like_the_zig_repl() {
    assert_eq!(
        constraints(RunJournal::DurableWorkspace, StallGate::default()),
        json!({
            "journal": true,
            "project_rules": true,
            "policy": { "stall_gate": { "mode": "enforce" } },
        })
    );
    assert_eq!(
        constraints(RunJournal::DurableWorkspace, StallGate::Enforce)["policy"]["stall_gate"],
        json!({ "mode": "enforce" })
    );
    assert_eq!(
        constraints(RunJournal::DurableWorkspace, StallGate::Observe)["policy"]["stall_gate"],
        json!({ "mode": "observe" })
    );
    let off = constraints(RunJournal::DurableWorkspace, StallGate::Off);
    assert_eq!(off["policy"], json!({ "stall_gate": null }));
    assert_eq!(off["journal"], json!(true));
}

#[test]
fn the_stall_gate_flags_are_the_zig_ones() {
    assert_eq!(
        StallGate::from_flag("--no-stall-gate"),
        Some(StallGate::Off)
    );
    assert_eq!(
        StallGate::from_flag("--stall-gate-observe"),
        Some(StallGate::Observe)
    );
    assert_eq!(
        StallGate::from_flag("--stall-gate"),
        Some(StallGate::Enforce)
    );
    assert_eq!(StallGate::from_flag("--stall"), None);
}

#[test]
fn a_session_runs_with_the_durable_journal_unless_it_is_new_and_unbound() {
    assert_eq!(
        RunJournal::for_session(false, false),
        RunJournal::DurableWorkspace
    );
    assert_eq!(
        RunJournal::for_session(false, true),
        RunJournal::DurableWorkspace
    );
    assert_eq!(
        RunJournal::for_session(true, true),
        RunJournal::DurableWorkspace
    );
    assert_eq!(RunJournal::for_session(true, false), RunJournal::Ephemeral);
    assert!(RunJournal::DurableWorkspace.run_control());
    assert!(!RunJournal::Ephemeral.run_control());
    let ephemeral = constraints(RunJournal::Ephemeral, StallGate::default());
    assert_eq!(ephemeral["journal"], json!(false));
    assert_eq!(ephemeral["project_rules"], json!(false));
    assert_eq!(
        ephemeral["policy"]["stall_gate"],
        json!({ "mode": "enforce" })
    );
}

#[test]
fn a_run_the_stall_gate_stopped_says_why_in_the_transcript() {
    let mut d = Driver::new("", 80, 24, Path::new("/work/project"));
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
        StopReason::ToolLoop,
        9,
        24,
    ))));
    let (kind, text) = last(&d);
    assert_eq!(kind, CellKind::Warning);
    assert!(text.contains("brought back nothing new"), "{text}");
    assert!(text.contains("type your next step"), "{text}");
}

#[test]
fn an_abandoned_run_is_reported_once_as_a_warning() {
    let notice =
        "The previous Run of this session ended without closing; it was closed as abandoned.";
    let describe = json!({ "run_control": { "abandoned_notice": notice } }).to_string();
    assert_eq!(abandoned_notice(&describe).as_deref(), Some(notice));
    assert_eq!(
        abandoned_notice(r#"{"run_control":{"abandoned_notice":null}}"#),
        None
    );
    assert_eq!(abandoned_notice(r#"{"run_control":{}}"#), None);
    let mut seen = AbandonedNotice::default();
    let fresh = seen.take_new(&describe).unwrap();
    assert_eq!(seen.take_new(&describe), None);
    assert_eq!(seen.take_new("{}"), None);
    assert_eq!(seen.take_new(&describe).as_deref(), Some(notice));
    let mut d = Driver::new("", 80, 24, Path::new("/work/project"));
    d.event(Event::Kernel(KernelMsg::Warning(fresh)));
    assert_eq!(last(&d), (CellKind::Warning, notice.to_string()));
}
