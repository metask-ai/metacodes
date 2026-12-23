#![cfg(feature = "kernel")]

mod kernel_support;

use std::sync::Once;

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
    let (sandbox, kernel, inbox, state, _provider) = start_with(preview_bits, vec![]);
    (sandbox, kernel, inbox, state)
}

fn start_with(
    preview_bits: u64,
    script: Vec<kernel_support::Step>,
) -> (
    kernel_support::Sandbox,
    RealKernel,
    kernel_support::Inbox,
    UiState,
    MockProvider,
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
    static TEAMWORK_CONFIG: Once = Once::new();
    TEAMWORK_CONFIG.call_once(|| {
        std::fs::write(
            sandbox.state.join("config.json"),
            r#"{"teamwork":{"budget_usd":2,"max_rounds":1}}"#,
        )
        .unwrap();
    });
    let provider = MockProvider::start(script);
    let (sink, inbox) = kernel_support::channel_sink();
    let mut cfg = kernel_support::config(&sandbox, &provider);
    cfg.preview = preview_bits;
    let kernel = RealKernel::start(cfg, sink).expect("start");
    let mut info = kernel.session_info();
    info.cwd = sandbox.workspace.display().to_string();
    let mut state = UiState::new(info, 100, 30);
    state.state_root = kernel.state_root();
    state.preview = preview::TEAMWORK;
    (sandbox, kernel, inbox, state, provider)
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
fn a_request_that_begins_with_status_reaches_prepare_and_a_run_id_reaches_status() {
    kernel_support::run_on_big_stack(|| {
        let (_sandbox, mut kernel, _inbox, mut state) = start(0);
        let fx = metacodes_tui::commands::dispatch(&mut state, "/teamwork status 把状态页重写一遍")
            .unwrap();
        pump(&mut state, &mut kernel, fx);
        let (kind, text) = last(&state);
        assert_eq!(kind, CellKind::ResultDanger, "{text}");
        assert!(
            text.starts_with("/teamwork failed: ") && text.contains("teamwork preview"),
            "{text}"
        );

        let fx =
            metacodes_tui::commands::dispatch(&mut state, "/teamwork status run-none").unwrap();
        pump(&mut state, &mut kernel, fx);
        let (kind, text) = last(&state);
        assert_eq!(kind, CellKind::ResultDanger, "{text}");
        assert!(
            text.starts_with("/teamwork status run-none: ")
                && text.contains("no teamwork run with this id"),
            "{text}"
        );

        let fx = metacodes_tui::commands::dispatch(&mut state, "/teamwork status Bad").unwrap();
        pump(&mut state, &mut kernel, fx);
        assert_eq!(
            last(&state),
            (CellKind::ResultDanger, "Invalid run id: Bad".to_string())
        );
        assert!(state.teamwork.is_none());
    });
}

#[test]
fn teamwork_skip_interview_runs_on_a_worker_thread_and_reject_starts_nothing() {
    if kernel_support::skip_without_teamwork_host() {
        return;
    }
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
        let budget = kernel
            .state_root()
            .unwrap()
            .join("teamwork")
            .join(&run_id)
            .join("budget.jsonl")
            .display()
            .to_string();
        assert_eq!(
            last(&state),
            (
                CellKind::CommandResult,
                format!(
                    "Rejected. Nothing was started. Any interview spend is recorded in {budget}."
                )
            )
        );
        assert!(state.teamwork.is_none());
    });
}

fn interview_done(state: &mut UiState, kernel: &mut RealKernel, inbox: &mut kernel_support::Inbox) {
    let msg = inbox.wait_for(|m| matches!(m, KernelMsg::TeamworkInterviewed(_)));
    let now = state.clock;
    let fx = metacodes_tui::app::dispatch(state, Event::Kernel(msg), now);
    pump(state, kernel, fx);
}

#[test]
fn the_request_reaches_the_proposal_and_the_interviewer_intact() {
    if kernel_support::skip_without_teamwork_host() {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let (_sandbox, mut kernel, mut inbox, mut state, _provider) =
            start_with(preview::TEAMWORK, vec![]);
        let fx = metacodes_tui::commands::dispatch(
            &mut state,
            "/teamwork [skip-interview] tidy the tree",
        )
        .unwrap();
        pump(&mut state, &mut kernel, fx);
        interview_done(&mut state, &mut kernel, &mut inbox);
        let (kind, text) = last(&state);
        assert_eq!(kind, CellKind::CommandResult);
        assert!(
            text.starts_with("Proposed task\n\ntidy the tree\n\n"),
            "{text:?}"
        );
        let now = state.clock;
        let fx = metacodes_tui::app::dispatch(
            &mut state,
            Event::Key(KeyEvent::new(KeyCode::Char('n'), KeyModifiers::NONE)),
            now,
        );
        pump(&mut state, &mut kernel, fx);
        assert!(last(&state).1.starts_with("Rejected."));

        let fx =
            metacodes_tui::commands::dispatch(&mut state, "/teamwork sort the imports").unwrap();
        pump(&mut state, &mut kernel, fx);
        let fx = metacodes_tui::app::submit(&mut state, "are you there?".into());
        pump(&mut state, &mut kernel, fx);
        assert!(!state.is_generating());
        assert_eq!(
            last(&state),
            (
                CellKind::ResultWarn,
                metacodes_tui::app::teamwork::STILL_INTERVIEWING.to_string()
            )
        );
        let run_id = state.teamwork.as_ref().unwrap().run_id.clone();
        interview_done(&mut state, &mut kernel, &mut inbox);
        assert!(!_provider.bodies().is_empty());
        let root = kernel.state_root().unwrap().join("teamwork").join(&run_id);
        let mut seen = Vec::new();
        let mut stack = vec![root];
        while let Some(dir) = stack.pop() {
            for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
                let path = entry.path();
                if path.is_dir() {
                    stack.push(path);
                } else if let Ok(text) = std::fs::read_to_string(&path) {
                    seen.push((path, text));
                }
            }
        }
        assert!(
            seen.iter().any(|(_, t)| t.contains("sort the imports")),
            "{seen:#?}"
        );
        assert!(!seen.iter().any(|(_, t)| t.contains('\0')), "{seen:#?}");
    });
}

const ESCAPED: &str = "say \"hi\" in C:\\work\nthen stop";

fn run_files(kernel: &RealKernel, run_id: &str) -> Vec<(std::path::PathBuf, String)> {
    let root = kernel.state_root().unwrap().join("teamwork").join(run_id);
    let mut seen = Vec::new();
    let mut stack = vec![root];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                stack.push(path);
            } else if let Ok(text) = std::fs::read_to_string(&path) {
                seen.push((path, text));
            }
        }
    }
    seen
}

#[test]
fn a_request_with_quotes_a_backslash_and_a_newline_comes_back_as_typed() {
    if kernel_support::skip_without_teamwork_host() {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let (_sandbox, mut kernel, mut inbox, mut state, _provider) =
            start_with(preview::TEAMWORK, vec![]);
        let fx = metacodes_tui::commands::dispatch(
            &mut state,
            &format!("/teamwork [skip-interview] {ESCAPED}"),
        )
        .unwrap();
        pump(&mut state, &mut kernel, fx);
        assert_eq!(
            state.teamwork.as_ref().map(|p| p.request.as_str()),
            Some(ESCAPED),
            "{:?}",
            last(&state)
        );
        interview_done(&mut state, &mut kernel, &mut inbox);
        assert_eq!(
            state.teamwork.as_ref().map(|p| p.proposal.as_str()),
            Some(ESCAPED)
        );
        let (kind, text) = last(&state);
        assert_eq!(kind, CellKind::CommandResult);
        assert!(
            text.starts_with(&format!("Proposed task\n\n{ESCAPED}\n\n")),
            "{text:?}"
        );
        let now = state.clock;
        let fx = metacodes_tui::app::dispatch(
            &mut state,
            Event::Key(KeyEvent::new(KeyCode::Char('n'), KeyModifiers::NONE)),
            now,
        );
        pump(&mut state, &mut kernel, fx);
        assert!(last(&state).1.starts_with("Rejected."));

        let fx =
            metacodes_tui::commands::dispatch(&mut state, &format!("/teamwork {ESCAPED}")).unwrap();
        pump(&mut state, &mut kernel, fx);
        let run_id = state
            .teamwork
            .as_ref()
            .map(|p| p.run_id.clone())
            .unwrap_or_default();
        assert!(!run_id.is_empty(), "{:?}", last(&state));
        assert_eq!(
            state.teamwork.as_ref().map(|p| p.request.as_str()),
            Some(ESCAPED)
        );
        interview_done(&mut state, &mut kernel, &mut inbox);
        let seen = run_files(&kernel, &run_id);
        assert!(
            seen.iter()
                .any(|(_, t)| t.ends_with(&format!("## Request\n\n{ESCAPED}"))),
            "{seen:#?}"
        );
    });
}

#[test]
fn leaving_during_the_interview_does_not_wait_for_the_interviewer() {
    if kernel_support::skip_without_teamwork_host() {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let (_sandbox, mut kernel, _inbox, mut state, provider) = start_with(
            preview::TEAMWORK,
            vec![kernel_support::Step::Stall("thinking".into())],
        );
        let fx =
            metacodes_tui::commands::dispatch(&mut state, "/teamwork sort the imports").unwrap();
        pump(&mut state, &mut kernel, fx);
        let deadline = std::time::Instant::now() + kernel_support::TIMEOUT;
        while provider.bodies().is_empty() && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert!(!provider.bodies().is_empty(), "the interviewer is asking");
        let started = std::time::Instant::now();
        drop(kernel);
        assert!(
            started.elapsed() < std::time::Duration::from_secs(2),
            "{:?}",
            started.elapsed()
        );
    });
}

#[cfg(windows)]
#[test]
fn on_windows_teamwork_says_it_cannot_run_here_and_the_session_carries_on() {
    kernel_support::run_on_big_stack(|| {
        let (_sandbox, mut kernel, mut inbox, mut state, provider) = start_with(
            preview::TEAMWORK,
            vec![kernel_support::Step::Text("still here".into())],
        );
        let fx = metacodes_tui::commands::dispatch(
            &mut state,
            "/teamwork [skip-interview] tidy the tree",
        )
        .unwrap();
        pump(&mut state, &mut kernel, fx);
        let (kind, text) = last(&state);
        assert_eq!(kind, CellKind::ResultDanger, "{text}");
        assert!(text.contains("teamwork cannot run on this host"), "{text}");
        assert!(state.teamwork.is_none());
        assert!(!kernel.is_running());
        assert!(provider.bodies().is_empty());

        kernel.run_input("are you there").expect("a plain message");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let reply: String = inbox
            .seen
            .iter()
            .filter_map(|m| match m {
                KernelMsg::Event(metacodes_tui::kernel::CoreEvent::TextChunk(t)) => {
                    Some(t.as_str())
                }
                _ => None,
            })
            .collect();
        assert_eq!(reply, "still here");
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 1);
        assert!(
            kernel_support::user_texts(&bodies[0])
                .iter()
                .any(|t| t.contains("are you there"))
        );
    });
}
