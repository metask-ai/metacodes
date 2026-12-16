#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::real::RealKernel;

#[test]
fn agent_describe_and_cancel_reach_the_jobs_table() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("hi".into())]);
        let (sink, _inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        let err = kernel
            .agent_output("no-such-agent")
            .expect_err("unknown agent output");
        assert!(err.contains("no such job"), "{err}");
        let err = kernel
            .cancel_agent("no-such-agent")
            .expect_err("unknown agent");
        assert!(!err.contains("slot missing"), "{err}");
    });
}

#[test]
fn killing_background_tasks_stops_the_running_shell_jobs_and_counts_them() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Bash".into(),
                serde_json::json!({"command": "sleep 30", "run_in_background": true}),
            ),
            Step::Text("started".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.permission_mode = "bypassPermissions".into();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        kernel.run_input("start it").expect("run");
        inbox.wait_for(|m| matches!(m, metacodes_tui::kernel::KernelMsg::RunEnded(_)));
        assert_eq!(kernel.kill_background_jobs(), Ok(1));
        assert_eq!(kernel.kill_background_jobs(), Ok(0));
    });
}

#[test]
fn killing_background_tasks_stops_the_shell_and_the_agent_and_counts_both() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let held = std::time::Duration::from_secs(6);
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Bash".into(),
                serde_json::json!({"command": "sleep 30", "run_in_background": true}),
            ),
            Step::Tool(
                "Agent".into(),
                serde_json::json!({"description": "wait", "prompt": "wait", "run_in_background": true}),
            ),
            Step::After(held, Box::new(Step::Text("main done".into()))),
            Step::After(held, Box::new(Step::Text("agent done".into()))),
        ]);
        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.permission_mode = "bypassPermissions".into();
        cfg.cli_session();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        kernel.run_input("start both").expect("run");
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while provider.bodies().len() < 3 {
            assert!(
                std::time::Instant::now() < deadline,
                "{:#?}",
                provider.bodies()
            );
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        std::thread::sleep(std::time::Duration::from_millis(500));
        assert_eq!(kernel.kill_background_jobs(), Ok(2));
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while kernel.kill_background_jobs() != Ok(0) {
            assert!(std::time::Instant::now() < deadline, "jobs still running");
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
    });
}

#[test]
fn take_due_answers_with_nothing_due() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![]);
        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        assert_eq!(kernel.take_due(), Ok(Vec::new()));
    });
}

#[test]
fn a_cron_job_the_model_creates_comes_due_for_the_host() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Tool(
                "CronCreate".into(),
                serde_json::json!({"prompt": "CRON-PROMPT", "delaySeconds": 0}),
            ),
            Step::Text("scheduled".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        cfg.permission_mode = "bypassPermissions".into();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        kernel.run_input("remind me").expect("run");
        inbox.wait_for(|m| matches!(m, metacodes_tui::kernel::KernelMsg::RunEnded(_)));
        assert_eq!(kernel.take_due(), Ok(vec!["CRON-PROMPT".to_string()]));
        assert_eq!(kernel.take_due(), Ok(Vec::new()));
    });
}

#[test]
fn a_due_cron_prompt_stays_due_while_a_run_is_going() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Tool(
                "CronCreate".into(),
                serde_json::json!({"prompt": "CRON-LATER", "delaySeconds": 0}),
            ),
            Step::Text("scheduled".into()),
            Step::Stall("still thinking".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        cfg.permission_mode = "bypassPermissions".into();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        kernel.run_input("remind me").expect("run");
        inbox.wait_for(|m| matches!(m, metacodes_tui::kernel::KernelMsg::RunEnded(_)));
        kernel.run_input("keep going").expect("second run");
        inbox.wait_for(|m| {
            matches!(
                m,
                metacodes_tui::kernel::KernelMsg::Event(
                    metacodes_tui::kernel::CoreEvent::TextChunk(_)
                )
            )
        });
        assert!(kernel.is_running());
        assert_eq!(kernel.take_due(), Ok(Vec::new()));
        kernel.abort();
        inbox.wait_for(|m| matches!(m, metacodes_tui::kernel::KernelMsg::RunEnded(_)));
        assert_eq!(kernel.take_due(), Ok(vec!["CRON-LATER".to_string()]));
    });
}
