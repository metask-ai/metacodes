#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::shell_output_text;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::real::RealKernel;

#[test]
fn bang_command_runs_in_the_workspace_and_lands_in_the_next_request() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        std::fs::write(sandbox.workspace.join("marker.txt"), "").unwrap();
        let provider = MockProvider::start(vec![Step::Text("seen".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        let result = kernel.run_shell("ls").expect("run_shell");
        assert_eq!(shell_output_text(&result), "marker.txt", "{result}");
        assert!(kernel.run_shell("   ").is_err());
        kernel.run_input("what did ls say").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let texts = kernel_support::user_texts(&provider.bodies()[0]);
        assert!(
            texts.iter().any(|t| t.contains("[shell] $ ls")),
            "{texts:#?}"
        );
    });
}
