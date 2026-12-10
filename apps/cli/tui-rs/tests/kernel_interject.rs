#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::kernel::real::RealKernel;
use serde_json::json;

#[test]
fn input_submitted_mid_run_is_adopted_at_the_next_turn_boundary() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let target = sandbox.workspace.join("note.txt");
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Write".into(),
                json!({"file_path": target.display().to_string(), "content": "x\n"}),
            ),
            Step::Text("noted".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        assert!(kernel.submit_input("too early").is_err());
        kernel.run_input("write a note").expect("run");
        let KernelMsg::UiRequest(UiRequest::Permission(request)) =
            inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)))
        else {
            panic!("expected a permission request, saw {:#?}", inbox.seen);
        };
        let id = kernel.submit_input("also say hi").expect("accepted");
        kernel.answer(UiResponse::Permission {
            choice: PermissionChoice::AllowOnce,
            request_id: request.request_id.clone(),
            policy_generation: request.policy_generation,
            rule_id: None,
        });
        let KernelMsg::Event(CoreEvent::InputAdopted(adopted)) = inbox.wait_for(|m| {
            matches!(
                m,
                KernelMsg::Event(CoreEvent::InputAdopted(_)) | KernelMsg::RunEnded(_)
            )
        }) else {
            panic!("expected input_adopted, saw {:#?}", inbox.seen);
        };
        assert_eq!(adopted.input_id, id);
        assert_eq!(adopted.sequence, 1);
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 2);
        assert!(
            kernel_support::user_texts(&bodies[1])
                .iter()
                .any(|t| t == "also say hi"),
            "{}",
            bodies[1]
        );
    });
}

#[test]
fn runtime_reads_pass_beside_an_active_run_and_session_changes_stay_busy() {
    use metacodes_tui::kernel::Call;
    use metacodes_tui::kernel::Reply;
    use metacodes_tui::kernel::Slot;
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let target = sandbox.workspace.join("note.txt");
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Write".into(),
                json!({"file_path": target.display().to_string(), "content": "x\n"}),
            ),
            Step::Text("noted".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("write a note").expect("run");
        let KernelMsg::UiRequest(UiRequest::Permission(request)) =
            inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)))
        else {
            panic!("expected a permission request, saw {:#?}", inbox.seen);
        };
        assert!(kernel.is_running());
        let root = json!({ "workspace_root": sandbox.workspace.display().to_string() }).to_string();
        let cwd = json!({ "cwd": sandbox.workspace.display().to_string() }).to_string();
        for (slot, request) in [
            (Slot::Agents, root.clone()),
            (Slot::McpConfiguration, root.clone()),
            (Slot::Offers, "{}".to_string()),
            (
                Slot::ResolveSelection,
                json!({ "input": "mock-model", "provider": null }).to_string(),
            ),
            (Slot::KgStatus, cwd.clone()),
        ] {
            let reply = kernel.call(&Call::Json(slot, request));
            assert!(matches!(reply, Ok(Reply::Json(_))), "{slot:?}: {reply:?}");
        }
        for (slot, request) in [
            (Slot::McpDescribe, "{}".to_string()),
            (Slot::KgPlan, cwd.clone()),
            (
                Slot::McpConnect,
                json!({
                    "workspace_root": sandbox.workspace.display().to_string(),
                    "cwd": sandbox.workspace.display().to_string(),
                })
                .to_string(),
            ),
            (
                Slot::SkillCatalog,
                metacodes_tui::app::skills::catalog_request(
                    &sandbox.workspace.display().to_string(),
                    Some(sandbox.dir.path()),
                    Some(&sandbox.state),
                )
                .expect("a catalog request"),
            ),
            (
                Slot::SkillOverrides,
                metacodes_tui::app::skills::states_request(
                    &sandbox.workspace.display().to_string(),
                    &[],
                    &[],
                ),
            ),
            (
                Slot::TeamworkSnapshot,
                json!({ "run_id": "no-such-run" }).to_string(),
            ),
        ] {
            if let Err(err) = kernel.call(&Call::Json(slot, request)) {
                assert!(!err.starts_with("Busy"), "{slot:?}: {err}");
            }
        }
        assert!(matches!(
            kernel.call(&Call::ListSessions),
            Ok(Reply::Json(_))
        ));
        assert!(matches!(
            kernel.call(&Call::Conversation),
            Ok(Reply::Messages(_))
        ));
        for call in [
            Call::Json(Slot::Describe, "{}".into()),
            Call::Json(Slot::ReloadHooks, "{}".into()),
            Call::Json(
                Slot::SkillOverrides,
                metacodes_tui::app::skills::states_request(
                    &sandbox.workspace.display().to_string(),
                    &[(
                        "tidy".to_string(),
                        metacodes_tui::app::skills::SkillState::Off,
                    )],
                    &[],
                ),
            ),
            Call::Json(
                Slot::SetReasoningEffort,
                r#"{"reasoning_effort":"high"}"#.into(),
            ),
            Call::Json(
                Slot::SetAdditionalDirectories,
                r#"{"directories":[]}"#.into(),
            ),
            Call::Compact,
            Call::Retry,
        ] {
            let reply = kernel.call(&call);
            assert!(
                matches!(&reply, Err(err) if err.starts_with("Busy")),
                "{call:?}: {reply:?}"
            );
        }
        assert!(kernel.is_running());
        kernel.answer(UiResponse::Permission {
            choice: PermissionChoice::AllowOnce,
            request_id: request.request_id.clone(),
            policy_generation: request.policy_generation,
            rule_id: None,
        });
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        assert!(matches!(
            kernel.call(&Call::Json(Slot::Describe, "{}".into())),
            Ok(Reply::Json(_))
        ));
    });
}
