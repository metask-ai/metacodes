#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::event::CoreEvent;
use metacodes_tui::kernel::event::ToolResult;
use metacodes_tui::kernel::real::RealKernel;
use serde_json::json;

fn cli_kernel(
    sandbox: &kernel_support::Sandbox,
    provider: &MockProvider,
) -> (RealKernel, kernel_support::Inbox) {
    let (sink, inbox) = kernel_support::channel_sink();
    let mut cfg = kernel_support::config(sandbox, provider);
    cfg.cli_session();
    cfg.permission_mode = "bypassPermissions".into();
    let kernel = RealKernel::start(cfg, sink).expect("start");
    (kernel, inbox)
}

fn results(inbox: &kernel_support::Inbox) -> Vec<ToolResult> {
    inbox
        .seen
        .iter()
        .filter_map(|m| match m {
            KernelMsg::Event(CoreEvent::ToolResult(r)) => Some(r.clone()),
            _ => None,
        })
        .collect()
}

#[test]
fn interrupting_two_queued_commands_ends_both_with_a_lowercase_aborted_code() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let first = sandbox.workspace.join("FIRST");
        let second = sandbox.workspace.join("SECOND");
        let provider = MockProvider::start(vec![
            Step::Tools(vec![
                (
                    "Bash".into(),
                    json!({"command": format!("sleep 5; touch {}", first.display())}),
                ),
                (
                    "Bash".into(),
                    json!({"command": format!("touch {}", second.display())}),
                ),
            ]),
            Step::Text("done".into()),
        ]);
        let (mut kernel, mut inbox) = cli_kernel(&sandbox, &provider);
        kernel.run_input("go").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::Event(CoreEvent::ToolStart(_))));
        std::thread::sleep(std::time::Duration::from_millis(300));
        kernel.abort_run().expect("abort");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let results = results(&inbox);
        assert_eq!(results.len(), 2, "{results:#?}");
        for r in &results {
            assert!(r.is_error, "{r:?}");
            assert!(
                metacodes_tui::transcript::tool_card::is_aborted(&r.content),
                "{r:?}"
            );
            assert!(r.content.contains("\"code\":\"aborted\""), "{r:?}");
        }
        assert!(!first.exists());
        assert!(!second.exists());
    });
}

#[test]
fn parallel_edits_report_each_result_under_its_own_call() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let a = sandbox.workspace.join("a.txt");
        let b = sandbox.workspace.join("b.txt");
        std::fs::write(&a, "alpha\n").unwrap();
        std::fs::write(&b, "beta\n").unwrap();
        let provider = MockProvider::start(vec![
            Step::Tool("Read".into(), json!({"file_path": a.display().to_string()})),
            Step::Tool("Read".into(), json!({"file_path": b.display().to_string()})),
            Step::Tools(vec![
                (
                    "Edit".into(),
                    json!({"file_path": a.display().to_string(), "old_string": "alpha", "new_string": "ALPHA"}),
                ),
                (
                    "Edit".into(),
                    json!({"file_path": b.display().to_string(), "old_string": "beta", "new_string": "BETA"}),
                ),
            ]),
            Step::Text("done".into()),
        ]);
        let (mut kernel, mut inbox) = cli_kernel(&sandbox, &provider);
        kernel.run_input("go").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let results = results(&inbox);
        let edits: Vec<&ToolResult> = results.iter().filter(|r| r.name == "Edit").collect();
        assert_eq!(edits.len(), 2, "{results:#?}");
        for r in edits {
            let (mine, other) = if r.id.ends_with("_0") {
                ("a.txt", "b.txt")
            } else {
                ("b.txt", "a.txt")
            };
            assert!(r.input.contains(mine), "{r:?}");
            assert!(
                r.content.contains(mine) && !r.content.contains(other),
                "{r:?}"
            );
            assert!(r.content.contains("gitDiff"), "{r:?}");
        }
        assert_eq!(std::fs::read_to_string(&a).unwrap(), "ALPHA\n");
        assert_eq!(std::fs::read_to_string(&b).unwrap(), "BETA\n");
    });
}
