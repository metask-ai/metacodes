#![cfg(feature = "kernel")]

mod kernel_support;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use kernel_support::MockProvider;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::app::preview;
use metacodes_tui::app::teamwork::APPROVE_PROMPT;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::transcript::CellKind;

fn pump(state: &mut UiState, kernel: &mut RealKernel, mut effects: Vec<Effect>) {
    while let Some(effect) = effects.pop() {
        if let Effect::Kernel(ask) = effect {
            let event = metacodes_tui::app::calls::perform(kernel, ask);
            let now = state.clock;
            effects.extend(metacodes_tui::app::dispatch(state, event, now));
        }
    }
}

fn last(state: &UiState) -> (CellKind, String) {
    let cell = state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

fn shows(state: &UiState, text: &str) -> bool {
    metacodes_tui::view::overlay_lines(state, 100)
        .unwrap_or_default()
        .iter()
        .any(|l| {
            l.spans
                .iter()
                .map(|s| s.content.as_ref())
                .collect::<String>()
                .trim()
                == text
        })
}

fn start(
    preview_bits: u64,
) -> (
    kernel_support::Sandbox,
    RealKernel,
    kernel_support::Inbox,
    UiState,
) {
    let sandbox = kernel_support::sandbox();
    std::fs::write(sandbox.workspace.join("README"), "fixture\n").unwrap();
    for args in [
        &["init", "-q"][..],
        &["add", "README"][..],
        &[
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@example.invalid",
            "-c",
            "commit.gpgSign=false",
            "commit",
            "-qm",
            "init",
        ][..],
    ] {
        let status = std::process::Command::new("git")
            .args(args)
            .current_dir(&sandbox.workspace)
            .status()
            .unwrap();
        assert!(status.success());
    }
    std::fs::write(
        sandbox.state.join("config.json"),
        r#"{"teamwork":{"budget_usd":2,"max_rounds":1}}"#,
    )
    .unwrap();
    let provider = MockProvider::start(vec![]);
    let (sink, inbox) = kernel_support::channel_sink();
    let mut cfg = kernel_support::config(&sandbox, &provider);
    cfg.preview = preview_bits;
    let kernel = RealKernel::start(cfg, sink).expect("start");
    let mut info = kernel.session_info();
    info.cwd = sandbox.workspace.display().to_string();
    let mut state = UiState::new(info, 100, 30);
    state.state_root = kernel.state_root();
    state.preview = preview::TEAMWORK;
    (sandbox, kernel, inbox, state)
}

#[test]
fn teamwork_needs_the_runtime_preview_bit() {
    kernel_support::run_on_big_stack(|| {
        let (_sandbox, mut kernel, _inbox, mut state) = start(0);
        let fx = metacodes_tui::commands::dispatch(&mut state, "/teamwork tidy the tree").unwrap();
        pump(&mut state, &mut kernel, fx);
        let (kind, text) = last(&state);
        assert_eq!(kind, CellKind::ResultDanger, "{text}");
        assert!(
            text.starts_with("/teamwork failed: ") && text.contains("teamwork preview"),
            "{text}"
        );
        assert!(state.teamwork.is_none());
    });
}

#[test]
fn teamwork_skip_interview_runs_on_a_worker_thread_and_reject_starts_nothing() {
    kernel_support::run_on_big_stack(|| {
        let (_sandbox, mut kernel, mut inbox, mut state) = start(preview::TEAMWORK);
        let fx = metacodes_tui::commands::dispatch(
            &mut state,
            "/teamwork [skip-interview] tidy the tree",
        )
        .unwrap();
        pump(&mut state, &mut kernel, fx);
        let run_id = state
            .teamwork
            .as_ref()
            .map(|p| p.run_id.clone())
            .unwrap_or_default();
        assert!(!run_id.is_empty(), "{:?}", last(&state));
        let msg = inbox.wait_for(|m| matches!(m, KernelMsg::TeamworkInterviewed(_)));
        let now = state.clock;
        let fx = metacodes_tui::app::dispatch(&mut state, Event::Kernel(msg), now);
        pump(&mut state, &mut kernel, fx);
        let (kind, text) = last(&state);
        assert_eq!(kind, CellKind::CommandResult);
        assert!(text.starts_with("Proposed task\n\n"), "{text}");
        assert!(
            text.contains("Approving also authorizes spend up to $2"),
            "{text}"
        );
        assert!(shows(&state, APPROVE_PROMPT.trim_end()));

        let now = state.clock;
        let fx = metacodes_tui::app::dispatch(
            &mut state,
            Event::Key(KeyEvent::new(KeyCode::Char('n'), KeyModifiers::NONE)),
            now,
        );
        pump(&mut state, &mut kernel, fx);
        let root = kernel.state_root().unwrap().display().to_string();
        assert_eq!(
            last(&state),
            (
                CellKind::CommandResult,
                format!(
                    "Rejected. Nothing was started. Any interview spend is recorded in {root}/teamwork/{run_id}/budget.jsonl."
                )
            )
        );
        assert!(state.teamwork.is_none());
    });
}
