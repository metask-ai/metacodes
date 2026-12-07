#![cfg(feature = "kernel")]

mod kernel_support;

use std::time::Duration;
use std::time::Instant;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::Effect;
use metacodes_tui::app::UiState;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::real::RealConfig;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::route::credentials::Env;
use metacodes_tui::route::start::Flags;
use metacodes_tui::route::start::StartInput;
use metacodes_tui::transcript::CellKind;

const SAVED: &str = "fedcba9876543210fedcba98";

fn pump(state: &mut UiState, kernel: &mut RealKernel, mut effects: Vec<Effect>) {
    while let Some(effect) = effects.pop() {
        if let Effect::Kernel(ask) = effect {
            let event = metacodes_tui::app::calls::perform(kernel, ask);
            let now = state.clock;
            effects.extend(metacodes_tui::app::dispatch(state, event, now));
        }
    }
}

fn unbound_on(
    sandbox: &kernel_support::Sandbox,
    provider: &MockProvider,
    resume: Option<&str>,
) -> (RealKernel, kernel_support::Inbox, UiState) {
    let input = StartInput {
        state_root: sandbox.state.clone(),
        cwd: sandbox.workspace.clone(),
        flags: Flags::default(),
        env: Env::from_pairs(Vec::<(String, String)>::new()),
        now: metacodes_tui::route::start::now_seconds(),
    };
    let mut cfg = RealConfig::startup(sandbox.state.clone(), sandbox.workspace.clone(), input);
    cfg.base_url = provider.origin();
    cfg.resume_session_id = resume.map(str::to_string);
    let (sink, inbox) = kernel_support::channel_sink();
    let kernel = RealKernel::start(cfg, sink).expect("start");
    let info = kernel.session_info();
    assert!(info.unbound.is_some(), "the session should start unbound");
    let mut state = UiState::new(info, 100, 30);
    state.state_root = kernel.state_root();
    (kernel, inbox, state)
}

fn type_command(state: &mut UiState, kernel: &mut RealKernel, line: &str) {
    let fx = metacodes_tui::commands::dispatch(state, line).expect("a command");
    pump(state, kernel, fx);
}

fn nothing_reaches(provider: &MockProvider, what: &str) {
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        assert!(
            provider.seen().is_empty(),
            "{what}: {} request(s) reached the provider: {:?}",
            provider.seen().len(),
            provider
                .seen()
                .iter()
                .map(|h| h.path.clone())
                .collect::<Vec<_>>()
        );
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn refused(state: &UiState) -> bool {
    state
        .transcript
        .cells()
        .iter()
        .any(|c| c.kind == CellKind::ResultDanger && c.text.starts_with("No model is set up"))
}

#[test]
fn goal_run_on_an_unbound_session_sends_nothing() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("ok".into()); 4]);
        let (mut kernel, _inbox, mut state) = unbound_on(&sandbox, &provider, None);
        type_command(&mut state, &mut kernel, "/goal set tidy the tree");
        type_command(&mut state, &mut kernel, "/goal run 1");
        nothing_reaches(&provider, "/goal run 1");
        assert!(refused(&state));
    });
}

#[test]
fn loop_on_an_unbound_session_sends_nothing() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("ok".into()); 4]);
        let (mut kernel, _inbox, mut state) = unbound_on(&sandbox, &provider, None);
        type_command(&mut state, &mut kernel, "/goal set tidy the tree");
        type_command(&mut state, &mut kernel, "/loop on 1");
        nothing_reaches(&provider, "/loop on 1");
        assert!(refused(&state));
    });
}

#[test]
fn compact_on_an_unbound_session_sends_nothing() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let earlier = MockProvider::start(vec![Step::Text("first answer".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &earlier);
        cfg.new_session_id = Some(SAVED.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first.run_input("first question").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        drop(first);

        let provider = MockProvider::start(vec![Step::Text("summary".into()); 4]);
        let (mut kernel, _inbox, mut state) = unbound_on(&sandbox, &provider, Some(SAVED));
        type_command(&mut state, &mut kernel, "/compact");
        nothing_reaches(&provider, "/compact");
        assert!(refused(&state));
    });
}

#[test]
fn the_host_refuses_runs_and_compaction_while_unbound() {
    use metacodes_tui::kernel::Call;
    use metacodes_tui::kernel::real::UNBOUND_REFUSAL;
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("ok".into()); 4]);
        let (mut kernel, _inbox, _state) = unbound_on(&sandbox, &provider, None);
        assert_eq!(kernel.run_input("hello"), Err(UNBOUND_REFUSAL.to_string()));
        for call in [
            Call::GoalContinue,
            Call::Compact,
            Call::Retry,
            Call::TeamworkInterview(r#"{"request":"tidy the tree"}"#.into()),
            Call::Json(
                metacodes_tui::kernel::Slot::TeamworkStart,
                r#"{"run_id":"r1","approved_task":"tidy the tree"}"#.into(),
            ),
        ] {
            let err = kernel.call(&call).expect_err("refused");
            assert!(err.contains(UNBOUND_REFUSAL), "{call:?}: {err}");
        }
        nothing_reaches(&provider, "direct kernel calls");
    });
}

#[test]
fn a_session_without_a_route_or_an_address_points_at_an_unroutable_local_port() {
    use metacodes_tui::kernel::real::UNBOUND_BASE_URL;
    use metacodes_tui::kernel::real::session_base_url;
    assert_eq!(UNBOUND_BASE_URL, "http://127.0.0.1:9/");
    assert_eq!(session_base_url(None, ""), UNBOUND_BASE_URL);
    assert_eq!(
        session_base_url(None, "http://127.0.0.1:5/"),
        "http://127.0.0.1:5/"
    );
    assert_eq!(session_base_url(Some(""), "x"), "");
    assert_eq!(
        session_base_url(Some("https://gw.example/v1"), ""),
        "https://gw.example/v1"
    );
}
