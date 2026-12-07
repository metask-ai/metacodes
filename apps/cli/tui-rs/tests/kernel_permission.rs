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
fn permission_request_waits_for_the_answer_and_the_tool_runs() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let target = sandbox.workspace.join("note.txt");
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Write".into(),
                json!({"file_path": target.display().to_string(), "content": "hello from the mock\n"}),
            ),
            Step::Text("written".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("write a note").expect("run");
        let request =
            inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)));
        let KernelMsg::UiRequest(UiRequest::Permission(request)) = request else {
            panic!("expected a permission request, saw {:#?}", inbox.seen);
        };
        assert_eq!(request.tool.name, "Write");
        assert!(request.arguments_json.contains("note.txt"));
        assert!(!target.exists());
        std::thread::sleep(std::time::Duration::from_millis(200));
        assert!(kernel.is_running());
        assert!(!target.exists());
        kernel.answer(UiResponse::Permission {
            choice: PermissionChoice::AllowOnce,
            request_id: request.request_id.clone(),
            policy_generation: request.policy_generation,
            rule_id: None,
        });
        let end = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let KernelMsg::RunEnded(end) = end else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        assert_eq!(
            std::fs::read_to_string(&target).expect("file written"),
            "hello from the mock\n"
        );
        assert!(inbox.seen.iter().any(|m| matches!(
            m,
            KernelMsg::Event(CoreEvent::ToolResult(r)) if r.name == "Write" && !r.is_error
        )));
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 2);
        assert!(bodies[1].to_string().contains("tool_result"));
    });
}

#[test]
fn denied_permission_keeps_the_file_away() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let target = sandbox.workspace.join("denied.txt");
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Write".into(),
                json!({"file_path": target.display().to_string(), "content": "nope"}),
            ),
            Step::Text("ok, not written".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("try to write").expect("run");
        let KernelMsg::UiRequest(UiRequest::Permission(request)) =
            inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)))
        else {
            panic!("expected a permission request, saw {:#?}", inbox.seen);
        };
        kernel.answer(UiResponse::Permission {
            choice: PermissionChoice::DenyOnce,
            request_id: request.request_id.clone(),
            policy_generation: request.policy_generation,
            rule_id: None,
        });
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        assert!(!target.exists());
        assert!(inbox.seen.iter().any(|m| matches!(
            m,
            KernelMsg::Event(CoreEvent::ToolResult(r)) if r.is_error
        )));
    });
}

#[test]
fn abort_while_a_permission_request_waits_ends_the_run() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let target = sandbox.workspace.join("aborted.txt");
        let provider = MockProvider::start(vec![Step::Tool(
            "Write".into(),
            json!({"file_path": target.display().to_string(), "content": "never"}),
        )]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("write then stop").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_)));
        kernel.abort();
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Aborted, "{:#?}", inbox.seen);
        assert!(!target.exists());
        assert!(!kernel.is_running());
    });
}
