#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::real::RealKernel;

const SESSION_ID: &str = "0123456789abcdef01234567";

#[test]
fn a_saved_session_resumes_with_its_history() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("first answer".into()),
            Step::Text("second answer".into()),
        ]);

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first.run_input("first question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        assert_eq!(first.session_id().as_deref(), Some(SESSION_ID));
        drop(first);

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut second = RealKernel::start(cfg, sink).expect("resume");
        second.run_input("second question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);

        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 2);
        let texts = kernel_support::user_texts(&bodies[1]);
        let pos = |needle: &str| texts.iter().position(|t| t.contains(needle));
        let (q1, a1, q2) = (
            pos("first question"),
            pos("first answer"),
            pos("second question"),
        );
        assert!(q1.is_some() && a1.is_some() && q2.is_some(), "{texts:#?}");
        assert!(q1 < a1 && a1 < q2, "{texts:#?}");

        second.new_session().expect("new session");
        second.run_input("fresh start").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let texts = kernel_support::user_texts(&provider.bodies()[2]);
        assert!(
            !texts.iter().any(|t| t.contains("first question")),
            "{texts:#?}"
        );
        assert_ne!(second.session_id().as_deref(), Some(SESSION_ID));
    });
}

#[test]
fn a_resume_that_cannot_be_set_up_keeps_the_current_session() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let extra = sandbox.dir.path().canonicalize().unwrap().join("extra");
        std::fs::create_dir_all(&extra).unwrap();
        let provider = MockProvider::start(vec![
            Step::Text("old answer".into()),
            Step::Text("记住了".into()),
            Step::Text("还记得".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.additional_dirs = vec![extra.display().to_string()];
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        let mut run = |kernel: &mut RealKernel, text: &str| {
            kernel.run_input(text).expect("run");
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        };
        run(&mut kernel, "old question");
        let saved = kernel.session_id().expect("the saved session's id");
        kernel.new_session().expect("new session");
        run(&mut kernel, "pineapple");
        let current = kernel.session_id();
        assert_ne!(current.as_deref(), Some(saved.as_str()));

        std::fs::remove_dir(&extra).unwrap();
        let err = kernel
            .call(&Call::Resume(saved))
            .expect_err("the directory is gone");
        assert!(err.contains("invalid_directory"), "{err}");

        run(&mut kernel, "mango");
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 3);
        let texts = kernel_support::user_texts(&bodies[2]);
        assert!(texts.iter().any(|t| t.contains("pineapple")), "{texts:#?}");
        assert!(texts.iter().any(|t| t.contains("mango")), "{texts:#?}");
        assert!(
            !texts.iter().any(|t| t.contains("old question")),
            "{texts:#?}"
        );
        assert_eq!(kernel.session_id(), current);
    });
}

#[test]
fn a_session_id_prefix_resumes_the_stored_session_and_an_unknown_one_stops_the_start() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("first answer".into()),
            Step::Text("second answer".into()),
        ]);

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first.run_input("first question").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        drop(first);

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID[..8].into());
        let mut second = RealKernel::start(cfg, sink).expect("resume by prefix");
        assert_eq!(second.session_id().as_deref(), Some(SESSION_ID));
        second.run_input("second question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        let texts = kernel_support::user_texts(&provider.bodies()[1]);
        assert!(
            texts.iter().any(|t| t.contains("first question")),
            "{texts:#?}"
        );
        drop(second);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some("ffff".into());
        let workspace = cfg.workspace_root.display().to_string();
        let err = match RealKernel::start(cfg, sink) {
            Ok(_) => panic!("an unknown prefix started a session"),
            Err(err) => err,
        };
        assert_eq!(
            err.detail,
            format!("no session matching 'ffff' in {workspace} (/resume lists them)")
        );
    });
}

#[test]
fn resumed_session_restores_goal_status_on_startup_and_slash_resume() {
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::apply_all;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::kernel::GoalCall;
    use metacodes_tui::transcript::CellKind;

    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("saved answer".into())]);
        let options = RunOptions {
            auto_interval: None,
            probe_kitty: false,
            debug_keys: false,
            verbose: false,
            state_dir: None,
            sessions_dir: None,
            state_root: Some(sandbox.state.clone()),
            preview: 0,
            no_theme: true,
            cli_permissions: CliPermissions::default(),
            add_dirs: Vec::new(),
            newline: None,
        };

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first.run_input("first question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        first
            .call(&Call::Goal(GoalCall::Set("Ship #1299".into())))
            .expect("set goal");

        let mut state = prepare_state(&mut first, &options, 100, 30, &mut SuggestionGit::off());
        assert_eq!(state.goal_status.as_deref(), Some("active"));
        assert!(
            !state
                .transcript
                .cells()
                .iter()
                .any(|c| matches!(c.kind, CellKind::CommandResult | CellKind::ResultDanger))
        );

        let mut pending = Pending::default();
        let fx = metacodes_tui::app::submit(&mut state, format!("/resume {SESSION_ID}"));
        apply_all(&mut state, fx, &mut first, &mut pending);
        assert_eq!(state.goal_status.as_deref(), Some("active"));
        let last = state.transcript.cells().last().expect("resumed cell");
        assert_eq!(last.kind, CellKind::CommandResult);
        assert_eq!(
            last.text,
            "Resumed session (2 messages). Continue by sending a message."
        );
        drop(first);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut second = RealKernel::start(cfg, sink).expect("resume startup");
        second
            .call(&Call::Goal(GoalCall::Set("Ship #1299".into())))
            .expect("set resumed goal");
        let state = prepare_state(&mut second, &options, 100, 30, &mut SuggestionGit::off());
        assert_eq!(state.goal_status.as_deref(), Some("active"));
        assert!(
            !state
                .transcript
                .cells()
                .iter()
                .any(|c| matches!(c.kind, CellKind::CommandResult | CellKind::ResultDanger))
        );
    });
}
