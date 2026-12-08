#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::real::RealConfig;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::route::credentials::Env;
use metacodes_tui::route::start::Flags;
use metacodes_tui::route::start::StartInput;
use serde_json::Value;

const SAVED: &str = "0123456789abcdef01234567";

fn project_rules(kernel: &mut RealKernel) -> String {
    let Ok(Reply::Json(text)) = kernel.call(&Call::Json(Slot::Describe, String::new())) else {
        panic!("describe");
    };
    let describe: Value = serde_json::from_str(&text).unwrap();
    describe["run_control"]["project_rules"]
        .as_str()
        .unwrap()
        .to_string()
}

fn unbound(sandbox: &kernel_support::Sandbox, resume: Option<&str>) -> RealKernel {
    let input = StartInput {
        state_root: sandbox.state.clone(),
        cwd: sandbox.workspace.clone(),
        flags: Flags::default(),
        env: Env::from_pairs(Vec::<(String, String)>::new()),
        now: metacodes_tui::route::start::now_seconds(),
    };
    let mut cfg = RealConfig::startup(sandbox.state.clone(), sandbox.workspace.clone(), input);
    cfg.resume_session_id = resume.map(str::to_string);
    let (sink, _inbox) = kernel_support::channel_sink();
    let kernel = RealKernel::start(cfg, sink).expect("start");
    assert!(kernel.session_info().unbound.is_some());
    kernel
}

#[test]
fn a_bound_session_enforces_project_rules_and_its_runs_take_the_constraints() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("ok".into()), Step::Text("ok".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        assert_eq!(project_rules(&mut kernel), "enforced");
        kernel.run_input("hello").expect("run");
        let ended = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let KernelMsg::RunEnded(end) = ended else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{end:?}");
        assert_eq!(
            kernel_support::last_constraints(&kernel),
            kernel_support::prompt_constraints()
        );
        kernel.run_macro("/init prompt").expect("macro run");
        let ended = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let KernelMsg::RunEnded(end) = ended else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{end:?}");
        assert_eq!(
            kernel_support::last_constraints(&kernel),
            kernel_support::macro_constraints()
        );
        assert_eq!(provider.bodies().len(), 2);
    });
}

#[test]
fn a_new_unbound_session_has_no_run_control_and_a_resumed_one_does() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("first".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SAVED.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first.run_input("first question").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        drop(first);

        let mut fresh = unbound(&sandbox, None);
        assert_eq!(project_rules(&mut fresh), "ignored");
        drop(fresh);
        let mut resumed = unbound(&sandbox, Some(SAVED));
        assert_eq!(project_rules(&mut resumed), "enforced");
    });
}
