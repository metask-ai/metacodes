mod common;
use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::kernel::protections::AbandonedNotice;
use metacodes_tui::kernel::protections::Reopen;
use metacodes_tui::kernel::protections::ReopenSteps;
use metacodes_tui::kernel::protections::RunJournal;
use metacodes_tui::kernel::protections::RunSource;
use metacodes_tui::kernel::protections::StallGate;
use metacodes_tui::kernel::protections::abandoned_notice;
use metacodes_tui::kernel::protections::run_constraints;
use metacodes_tui::transcript::CellKind;
use serde_json::json;

fn constraints(journal: RunJournal, stall_gate: StallGate) -> serde_json::Value {
    from(RunSource::Prompt, journal, stall_gate)
}

fn from(source: RunSource, journal: RunJournal, stall_gate: StallGate) -> serde_json::Value {
    serde_json::from_str(&run_constraints(source, journal, stall_gate)).unwrap()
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

fn every_source() -> [RunSource; 3] {
    let all = [RunSource::Prompt, RunSource::Skill, RunSource::Macro];
    for source in all {
        match source {
            RunSource::Prompt | RunSource::Skill | RunSource::Macro => {}
        }
    }
    all
}

#[test]
fn every_run_source_carries_project_rules_and_the_journal_on_a_durable_session() {
    for source in every_source() {
        for gate in [
            StallGate::HostDefault,
            StallGate::Enforce,
            StallGate::Observe,
            StallGate::Off,
        ] {
            let durable = from(source, RunJournal::DurableWorkspace, gate);
            assert_eq!(durable["journal"], json!(true), "{source:?} {gate:?}");
            assert_eq!(durable["project_rules"], json!(true), "{source:?} {gate:?}");
            let ephemeral = from(source, RunJournal::Ephemeral, gate);
            assert_eq!(ephemeral["journal"], json!(false), "{source:?} {gate:?}");
            assert_eq!(
                ephemeral["project_rules"],
                json!(false),
                "{source:?} {gate:?}"
            );
        }
    }
}

#[test]
fn skills_and_macros_run_without_the_stall_gate() {
    for gate in [
        StallGate::HostDefault,
        StallGate::Enforce,
        StallGate::Observe,
    ] {
        assert_eq!(
            from(RunSource::Skill, RunJournal::DurableWorkspace, gate),
            json!({
                "journal": true,
                "project_rules": true,
                "policy": { "stall_gate": null },
            })
        );
        assert_eq!(
            from(RunSource::Macro, RunJournal::DurableWorkspace, gate),
            json!({
                "journal": true,
                "project_rules": true,
                "policy": { "stall_gate": null },
            })
        );
    }
    assert_eq!(
        from(
            RunSource::Skill,
            RunJournal::Ephemeral,
            StallGate::default()
        )["journal"],
        json!(false)
    );
}

#[test]
fn the_abandoned_notice_is_remembered_per_session() {
    let notice = "The previous Run ended without closing; it was closed as abandoned.";
    let of = |session: &str| {
        json!({ "session_id": session, "run_control": { "abandoned_notice": notice } }).to_string()
    };
    let mut seen = AbandonedNotice::default();
    assert_eq!(seen.take_new(&of("a")).as_deref(), Some(notice));
    assert_eq!(seen.take_new(&of("a")), None);
    assert_eq!(seen.take_new(&of("b")).as_deref(), Some(notice));
    assert_eq!(seen.take_new(&of("b")), None);
    assert_eq!(seen.take_new(&of("a")).as_deref(), Some(notice));
}

fn type_and_enter(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn sources_after(script: &str, act: impl FnOnce(&mut Driver)) -> Vec<RunSource> {
    let mut d = Driver::new(script, 80, 24, Path::new("/work/project"));
    act(&mut d);
    d.kernel.sources.clone()
}

#[test]
fn each_run_source_reaches_the_kernel_as_the_zig_repl_classes_it() {
    assert_eq!(
        sources_after("assistant ok\nend\n", |d| type_and_enter(d, "hello")),
        vec![RunSource::Prompt]
    );
    for line in ["/commit", "/review", "/init"] {
        assert_eq!(
            sources_after("assistant ok\nend\n", |d| type_and_enter(d, line)),
            vec![RunSource::Macro],
            "{line}"
        );
    }
    assert_eq!(
        sources_after("", |d| {
            d.state.cron_poll = true;
            d.kernel.due = vec!["check the build".into()];
            d.event(Event::Tick);
        }),
        vec![RunSource::Macro]
    );
}

#[derive(Default)]
struct BindSteps {
    opened: u32,
    prepared: u32,
    prepare_fails: u32,
}

impl ReopenSteps for BindSteps {
    fn open_durable(&mut self) -> Result<(), String> {
        self.opened += 1;
        Ok(())
    }

    fn prepare(&mut self) -> Result<(), String> {
        self.prepared += 1;
        if self.prepare_fails > 0 {
            self.prepare_fails -= 1;
            return Err("set_run_policy refused".into());
        }
        Ok(())
    }
}

#[test]
fn a_reopen_whose_preparation_fails_refuses_every_turn_until_it_is_prepared() {
    let mut steps = BindSteps {
        prepare_fails: 2,
        ..BindSteps::default()
    };
    let mut reopen = Reopen::for_journal(RunJournal::Ephemeral);
    assert_eq!(
        reopen.run(&mut steps),
        Err("set_run_policy refused".to_string())
    );
    assert_eq!(reopen, Reopen::Prepare);
    assert_eq!(
        reopen.run(&mut steps),
        Err("set_run_policy refused".to_string())
    );
    assert_eq!((steps.opened, steps.prepared), (1, 2));
    assert_eq!(reopen.run(&mut steps), Ok(()));
    assert_eq!(reopen, Reopen::Settled);
    assert_eq!(reopen.run(&mut steps), Ok(()));
    assert_eq!((steps.opened, steps.prepared), (1, 3));
    assert_eq!(
        Reopen::for_journal(RunJournal::DurableWorkspace),
        Reopen::Settled
    );
}
