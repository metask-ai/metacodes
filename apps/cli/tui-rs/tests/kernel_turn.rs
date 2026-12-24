#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::kernel::real::spawn_locked;

#[test]
fn one_turn_streams_text_and_ends_completed() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("你好，世界".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        assert_eq!(kernel.session_info().model, "mock-model");
        kernel.run_input("hi there").expect("run");
        let end = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let KernelMsg::RunEnded(end) = end else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        assert_eq!(end.stop, Some(StopReason::EndTurn));
        assert_eq!(end.turns, 1);
        assert!(
            inbox
                .seen
                .iter()
                .any(|m| matches!(m, KernelMsg::Event(CoreEvent::StreamBegin))),
            "{:#?}",
            inbox.seen
        );
        let text: String = inbox
            .seen
            .iter()
            .filter_map(|m| match m {
                KernelMsg::Event(CoreEvent::TextChunk(t)) => Some(t.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(text, "你好，世界");
        assert!(
            inbox
                .seen
                .iter()
                .any(|m| matches!(m, KernelMsg::Event(CoreEvent::Usage(_))))
        );
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 1);
        assert!(
            kernel_support::user_texts(&bodies[0])
                .iter()
                .any(|t| t.contains("hi there"))
        );
        assert!(kernel.session_id().is_some_and(|id| id.len() == 24));
        let tasks = kernel.list_tasks().expect("list_tasks");
        assert_eq!(
            metacodes_tui::kernel::event::parse_task_list(&tasks).expect("task json"),
            Vec::new()
        );
        assert!(!kernel.is_running());

        kernel.run_input("second").expect("second run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        assert_eq!(provider.bodies().len(), 2);

        let mut succeed = if cfg!(windows) {
            let mut command = std::process::Command::new("cmd");
            command.args(["/C", "exit", "0"]);
            command
        } else {
            std::process::Command::new("true")
        };
        let status = spawn_locked(succeed.stdout(std::process::Stdio::null()))
            .expect("spawn")
            .wait()
            .expect("wait");
        assert!(status.success());
    });
}
