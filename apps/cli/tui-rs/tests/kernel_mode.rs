#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::kernel::real::RealKernel;
use serde_json::json;

#[test]
fn accept_edits_set_between_runs_lets_a_write_through_without_asking() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let target = sandbox.workspace.join("note.txt");
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Write".into(),
                json!({"file_path": target.display().to_string(), "content": "ok\n"}),
            ),
            Step::Text("done".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        assert!(kernel.set_permission_mode("nonsense").is_err());
        kernel.set_permission_mode("accept_edits").expect("mode");
        assert_eq!(kernel.session_info().permission_mode, "accept_edits");
        kernel.run_input("write it").expect("run");
        let KernelMsg::RunEnded(end) =
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_) | KernelMsg::UiRequest(_)))
        else {
            panic!("asked for permission: {:#?}", inbox.seen);
        };
        assert_eq!(end.outcome, RunOutcome::Completed);
        assert_eq!(std::fs::read_to_string(&target).unwrap(), "ok\n");
    });
}

#[test]
fn accept_edits_set_while_a_reply_waits_on_a_prompt_lets_the_next_write_through() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let first = sandbox.workspace.join("first.txt");
        let second = sandbox.workspace.join("second.txt");
        let write = |path: &std::path::Path| {
            Step::Tool(
                "Write".into(),
                json!({"file_path": path.display().to_string(), "content": "ok\n"}),
            )
        };
        let provider = MockProvider::start(vec![
            write(&first),
            write(&second),
            Step::Text("done".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("write both").expect("run");
        let KernelMsg::UiRequest(UiRequest::Permission(request)) =
            inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)))
        else {
            panic!("expected a permission request, saw {:#?}", inbox.seen);
        };
        kernel
            .set_permission_mode("accept_edits")
            .expect("mode during a reply");
        assert_eq!(kernel.session_info().permission_mode, "accept_edits");
        kernel.answer(UiResponse::Permission {
            choice: PermissionChoice::AllowOnce,
            request_id: request.request_id.clone(),
            policy_generation: request.policy_generation,
            rule_id: None,
        });
        let KernelMsg::RunEnded(end) =
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_) | KernelMsg::UiRequest(_)))
        else {
            panic!("asked again: {:#?}", inbox.seen);
        };
        assert_eq!(end.outcome, RunOutcome::Completed);
        assert!(first.exists());
        assert_eq!(std::fs::read_to_string(&second).unwrap(), "ok\n");
    });
}

#[test]
fn a_mode_set_on_the_session_carries_into_a_cleared_session() {
    use crossterm::event::KeyCode;
    use crossterm::event::KeyEvent;
    use crossterm::event::KeyModifiers;
    use metacodes_tui::app::Event;
    use metacodes_tui::app::UiState;
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::apply_all;
    use std::time::Instant;

    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let target = sandbox.workspace.join("after-clear.txt");
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Write".into(),
                json!({"file_path": target.display().to_string(), "content": "ok\n"}),
            ),
            Step::Text("done".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.permission_mode = "full_access".into();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        assert_eq!(kernel.session_info().permission_mode, "full_access");
        let mut state = UiState::new(kernel.session_info(), 100, 30);
        let mut pending = Pending::default();
        for _ in 0..2 {
            let fx = metacodes_tui::app::dispatch(
                &mut state,
                Event::Key(KeyEvent::new(KeyCode::BackTab, KeyModifiers::SHIFT)),
                Instant::now(),
            );
            apply_all(&mut state, fx, &mut kernel, &mut pending);
        }
        assert_eq!(state.info.permission_mode, "accept_edits");
        assert_eq!(kernel.session_info().permission_mode, "accept_edits");

        let fx = metacodes_tui::app::submit(&mut state, "/clear".into());
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        assert_eq!(kernel.session_info().permission_mode, "accept_edits");
        assert_eq!(state.info.permission_mode, "accept_edits");
        assert_eq!(state.pending_mode, None);
        let footer = metacodes_tui::view::footer_line(&state).to_string();
        assert!(footer.contains("accept edits on"), "{footer:?}");

        let fx = metacodes_tui::app::submit(&mut state, "/status".into());
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        let status = state.transcript.cells().last().unwrap().text.clone();
        assert!(status.contains("Permissions: accept edits"), "{status}");

        kernel.run_input("write it").expect("run");
        let KernelMsg::RunEnded(end) =
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_) | KernelMsg::UiRequest(_)))
        else {
            panic!(
                "asked for permission in the cleared session: {:#?}",
                inbox.seen
            );
        };
        assert_eq!(end.outcome, RunOutcome::Completed);
        assert_eq!(std::fs::read_to_string(&target).unwrap(), "ok\n");
    });
}
