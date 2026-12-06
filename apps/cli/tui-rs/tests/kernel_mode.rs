#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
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
