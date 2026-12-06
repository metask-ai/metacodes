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
