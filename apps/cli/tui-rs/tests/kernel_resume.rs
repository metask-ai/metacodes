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
fn an_exact_title_resumes_the_stored_session_and_a_short_id_prefix_or_an_unknown_query_stops_the_start()
 {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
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

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID[..8].into());
        let prefix_err = match RealKernel::start(cfg, sink) {
            Ok(_) => panic!("a short session id prefix must not resume"),
            Err(err) => err,
        };
        assert!(
            prefix_err.detail.contains("no session matching"),
            "{}",
            prefix_err.detail
        );
        assert!(
            !prefix_err.detail.contains(SESSION_ID),
            "{}",
            prefix_err.detail
        );

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut second = RealKernel::start(cfg, sink).expect("resume by full id");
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
        cfg.resume_session_id = Some("first question".into());
        let third = RealKernel::start(cfg, sink).expect("resume by exact title");
        assert_eq!(third.session_id().as_deref(), Some(SESSION_ID));
        drop(third);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some("ffff".into());
        let err = match RealKernel::start(cfg, sink) {
            Ok(_) => panic!("an unknown query started a session"),
            Err(err) => err,
        };
        assert_eq!(
            err.detail,
            "error: --resume: no session matching 'ffff' (1 sessions in this directory). Run --resume in a terminal to pick one."
        );
    });
}

#[test]
fn slash_resume_after_clear_restores_persisted_goal_and_respects_clear() {
    use metacodes_tui::app::goal;
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::apply_all;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::kernel::GoalCall;
    use metacodes_tui::kernel::Reply;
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
            first_choice_allowed: false,
            recovered: None,
        };

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        kernel
            .call(&Call::Goal(GoalCall::Set("Ship #1299".into())))
            .expect("set goal");
        kernel.run_input("first question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);

        let mut state = prepare_state(&mut kernel, &options, 100, 30, &mut SuggestionGit::off());
        assert_eq!(state.goal_status.as_deref(), Some("active"));

        let mut pending = Pending::default();
        let fx = metacodes_tui::app::submit(&mut state, "/clear".into());
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        assert_eq!(state.goal_status, None);
        let Reply::Json(cleared_json) = kernel.call(&Call::Goal(GoalCall::Get)).expect("get")
        else {
            panic!("expected goal json")
        };
        assert!(goal::decode(&cleared_json).is_none());

        let fx = metacodes_tui::app::submit(&mut state, format!("/resume {SESSION_ID}"));
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        assert!(state.resume_picker.is_some());
        let fx = metacodes_tui::app::dispatch(
            &mut state,
            metacodes_tui::app::Event::Key(crossterm::event::KeyEvent::new(
                crossterm::event::KeyCode::Enter,
                crossterm::event::KeyModifiers::NONE,
            )),
            std::time::Instant::now(),
        );
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        assert_eq!(state.goal_status.as_deref(), Some("active"));
        let Reply::Json(resumed_json) = kernel.call(&Call::Goal(GoalCall::Get)).expect("get")
        else {
            panic!("expected goal json")
        };
        let resumed_goal = goal::decode(&resumed_json).expect("restored goal in kernel");
        assert_eq!(resumed_goal.status, "active");
        assert_eq!(resumed_goal.objective, "Ship #1299");
        let last = state.transcript.cells().last().expect("resumed cell");
        assert_eq!(last.kind, CellKind::CommandResult);
        assert_eq!(
            last.text,
            "Resumed session (2 messages). Continue by sending a message."
        );

        let fx = metacodes_tui::app::submit(&mut state, "/goal clear".into());
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        assert_eq!(state.goal_status, None);

        let fx = metacodes_tui::app::submit(&mut state, "/clear".into());
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        let fx = metacodes_tui::app::submit(&mut state, format!("/resume {SESSION_ID}"));
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        assert!(state.resume_picker.is_some());
        let fx = metacodes_tui::app::dispatch(
            &mut state,
            metacodes_tui::app::Event::Key(crossterm::event::KeyEvent::new(
                crossterm::event::KeyCode::Enter,
                crossterm::event::KeyModifiers::NONE,
            )),
            std::time::Instant::now(),
        );
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        assert_eq!(state.goal_status, None);
        let Reply::Json(after_clear_json) = kernel.call(&Call::Goal(GoalCall::Get)).expect("get")
        else {
            panic!("expected goal json")
        };
        assert!(goal::decode(&after_clear_json).is_none());
    });
}

#[test]
fn startup_resume_after_drop_restores_persisted_goal_and_updates() {
    use metacodes_tui::app::goal;
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::kernel::GoalAction;
    use metacodes_tui::kernel::GoalCall;
    use metacodes_tui::kernel::Reply;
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
            first_choice_allowed: false,
            recovered: None,
        };

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first
            .call(&Call::Goal(GoalCall::Set("Ship #1299".into())))
            .expect("set goal");
        first.run_input("first question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        drop(first);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut second = RealKernel::start(cfg, sink).expect("resume startup");
        let state = prepare_state(&mut second, &options, 100, 30, &mut SuggestionGit::off());
        assert_eq!(state.goal_status.as_deref(), Some("active"));
        assert!(
            !state
                .transcript
                .cells()
                .iter()
                .any(|c| matches!(c.kind, CellKind::CommandResult | CellKind::ResultDanger))
        );
        let Reply::Json(json) = second.call(&Call::Goal(GoalCall::Get)).expect("get") else {
            panic!("expected goal json")
        };
        let restored = goal::decode(&json).expect("restored goal in second kernel");
        assert_eq!(restored.status, "active");
        assert_eq!(restored.objective, "Ship #1299");
        second
            .call(&Call::Goal(GoalCall::Action(GoalAction::Pause)))
            .expect("pause goal");
        drop(second);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut third = RealKernel::start(cfg, sink).expect("resume paused");
        let state = prepare_state(&mut third, &options, 100, 30, &mut SuggestionGit::off());
        assert_eq!(state.goal_status.as_deref(), Some("paused"));
        let Reply::Json(json) = third.call(&Call::Goal(GoalCall::Get)).expect("get") else {
            panic!("expected goal json")
        };
        assert_eq!(
            goal::decode(&json).map(|g| g.status).as_deref(),
            Some("paused")
        );
        third
            .call(&Call::Goal(GoalCall::Clear))
            .expect("clear goal");
        drop(third);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut fourth = RealKernel::start(cfg, sink).expect("resume cleared");
        let state = prepare_state(&mut fourth, &options, 100, 30, &mut SuggestionGit::off());
        assert_eq!(state.goal_status, None);
        let Reply::Json(json) = fourth.call(&Call::Goal(GoalCall::Get)).expect("get") else {
            panic!("expected goal json")
        };
        assert!(goal::decode(&json).is_none());
    });
}

#[test]
fn goal_json_is_persisted_before_drop_after_turn_and_shell() {
    use metacodes_tui::app::Event;
    use metacodes_tui::app::UiState;
    use metacodes_tui::app::goal;
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::apply_all;
    use metacodes_tui::kernel::GoalCall;
    use metacodes_tui::kernel::Reply;
    use std::time::Instant;

    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("saved answer".into())]);

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first
            .call(&Call::Goal(GoalCall::Set("Survive SIGKILL".into())))
            .expect("set goal");
        first.run_input("first question").expect("run");
        let msg = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let KernelMsg::RunEnded(ref end) = msg else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        let mut state = UiState::new(first.session_info(), 100, 30);
        let mut pending = Pending::default();
        let fx = metacodes_tui::app::dispatch(&mut state, Event::Kernel(msg), Instant::now());
        apply_all(&mut state, fx, &mut first, &mut pending);

        let Reply::Json(list_json) = first.call(&Call::ListSessions).expect("list") else {
            panic!("expected list json")
        };
        let list: serde_json::Value = serde_json::from_str(&list_json).expect("parse list");
        let project_dir = std::path::PathBuf::from(list["project_dir"].as_str().expect("dir"));
        let goal_path = project_dir.join(SESSION_ID).join("goal.json");
        assert!(
            goal_path.is_file(),
            "goal.json must exist right after main-thread RunEnded before Drop: {}",
            goal_path.display()
        );
        let on_disk: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&goal_path).expect("read goal.json"))
                .expect("valid json");
        assert_eq!(on_disk["objective"].as_str(), Some("Survive SIGKILL"));
        assert_eq!(on_disk["status"].as_str(), Some("active"));

        std::fs::remove_file(&goal_path).expect("remove goal.json before interview check");
        state.offer_in_use = Some("once-offer".into());
        state.pending_effort = Some(metacodes_tui::app::PendingEffort::Queued("high".into()));
        let fx = metacodes_tui::app::dispatch(
            &mut state,
            Event::Kernel(KernelMsg::TeamworkInterviewed(Ok("{}".into()))),
            Instant::now(),
        );
        assert!(
            !fx.iter()
                .any(|e| matches!(e, metacodes_tui::app::Effect::RunFinished)),
            "{fx:?}"
        );
        assert!(
            fx.iter()
                .any(|e| matches!(e, metacodes_tui::app::Effect::InterviewFinished)),
            "{fx:?}"
        );
        apply_all(&mut state, fx, &mut first, &mut pending);
        assert!(
            goal_path.is_file(),
            "goal.json must be persisted after main-thread TeamworkInterviewed before Drop: {}",
            goal_path.display()
        );
        assert_eq!(state.offer_in_use.as_deref(), Some("once-offer"));
        assert_eq!(
            state.pending_effort,
            Some(metacodes_tui::app::PendingEffort::Queued("high".into()))
        );
        drop(first);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.full_tools = true;
        cfg.shell = metacodes_tui::kernel::real::ShellPolicy::Unrestricted;
        let mut shell_first = RealKernel::start(cfg, sink).expect("start shell session");
        shell_first
            .call(&Call::Goal(GoalCall::Set("Persisted by shell".into())))
            .expect("set shell goal");
        shell_first.run_shell("echo hi").expect("run shell");
        let shell_id = shell_first
            .resume_id()
            .expect("shell session should have resume_id");
        let shell_goal_path = project_dir.join(&shell_id).join("goal.json");
        assert!(
            shell_goal_path.is_file(),
            "goal.json must exist right after run_shell before Drop: {}",
            shell_goal_path.display()
        );
        drop(shell_first);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(shell_id);
        let mut shell_second = RealKernel::start(cfg, sink).expect("resume shell session");
        let Reply::Json(json) = shell_second.call(&Call::Goal(GoalCall::Get)).expect("get") else {
            panic!("expected goal json")
        };
        let restored = goal::decode(&json).expect("restored shell goal");
        assert_eq!(restored.objective, "Persisted by shell");
        assert_eq!(restored.status, "active");
    });
}

#[test]
fn empty_or_corrupt_goal_json_does_not_fail_resume() {
    use metacodes_tui::app::goal;
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::apply_all;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::kernel::GoalCall;
    use metacodes_tui::kernel::Reply;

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
            first_choice_allowed: false,
            recovered: None,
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
        let Reply::Json(list_json) = first.call(&Call::ListSessions).expect("list") else {
            panic!("expected list json")
        };
        let list: serde_json::Value = serde_json::from_str(&list_json).expect("parse list");
        let project_dir = std::path::PathBuf::from(list["project_dir"].as_str().expect("dir"));
        let goal_path = project_dir.join(SESSION_ID).join("goal.json");
        drop(first);

        for bad in ["", "{not valid json", "[]", "{\"bad\":1}"] {
            std::fs::write(&goal_path, bad).expect("write bad goal.json");

            let (sink, _inbox) = kernel_support::channel_sink();
            let mut cfg = kernel_support::config(&sandbox, &provider);
            cfg.resume_session_id = Some(SESSION_ID.into());
            let mut resumed = RealKernel::start(cfg, sink)
                .unwrap_or_else(|e| panic!("resume startup failed for {bad:?}: {e}"));
            let mut state =
                prepare_state(&mut resumed, &options, 100, 30, &mut SuggestionGit::off());
            assert_eq!(state.goal_status, None, "bad={bad:?}");
            let Reply::Json(json) = resumed.call(&Call::Goal(GoalCall::Get)).expect("get") else {
                panic!("expected goal json")
            };
            assert!(goal::decode(&json).is_none(), "bad={bad:?}");

            let mut pending = Pending::default();
            let fx = metacodes_tui::app::submit(&mut state, "/clear".into());
            apply_all(&mut state, fx, &mut resumed, &mut pending);
            std::fs::write(&goal_path, bad).expect("rewrite bad goal.json");
            let fx = metacodes_tui::app::submit(&mut state, format!("/resume {SESSION_ID}"));
            apply_all(&mut state, fx, &mut resumed, &mut pending);
            assert!(state.resume_picker.is_some());
            let fx = metacodes_tui::app::dispatch(
                &mut state,
                metacodes_tui::app::Event::Key(crossterm::event::KeyEvent::new(
                    crossterm::event::KeyCode::Enter,
                    crossterm::event::KeyModifiers::NONE,
                )),
                std::time::Instant::now(),
            );
            apply_all(&mut state, fx, &mut resumed, &mut pending);
            assert_eq!(state.goal_status, None, "slash resume bad={bad:?}");
            let last = state.transcript.cells().last().expect("resumed cell");
            assert_eq!(
                last.text, "Resumed session (2 messages). Continue by sending a message.",
                "slash resume bad={bad:?}"
            );
        }
    });
}

#[test]
fn oversized_or_unreadable_goal_json_is_not_unlinked_without_clear() {
    use metacodes_tui::app::Event;
    use metacodes_tui::app::goal;
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::apply_all;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::kernel::GoalCall;
    use metacodes_tui::kernel::Reply;
    use std::time::Instant;

    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("saved answer".into()),
            Step::Text("second answer".into()),
            Step::Text("third answer".into()),
        ]);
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
            first_choice_allowed: false,
            recovered: None,
        };

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first
            .call(&Call::Goal(GoalCall::Set("Keep my valid goal".into())))
            .expect("set goal");
        first.run_input("first question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        let Reply::Json(list_json) = first.call(&Call::ListSessions).expect("list") else {
            panic!("expected list json")
        };
        let list: serde_json::Value = serde_json::from_str(&list_json).expect("parse list");
        let project_dir = std::path::PathBuf::from(list["project_dir"].as_str().expect("dir"));
        let goal_path = project_dir.join(SESSION_ID).join("goal.json");
        drop(first);
        let valid_goal_bytes = std::fs::read(&goal_path).expect("saved valid goal.json");

        let oversized = format!(
            "{{\"id\":\"0123456789abcdef01234567\",\"objective\":\"{}\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1,\"updated_at_ms\":1}}",
            "a".repeat(70 * 1024)
        );
        assert!(oversized.len() > 65_536);
        std::fs::write(&goal_path, &oversized).expect("write oversized goal.json");

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut second = RealKernel::start(cfg, sink).expect("resume oversized goal.json");
        let mut state = prepare_state(&mut second, &options, 100, 30, &mut SuggestionGit::off());
        assert_eq!(state.goal_status, None);
        let Reply::Json(json) = second.call(&Call::Goal(GoalCall::Get)).expect("get") else {
            panic!("expected goal json")
        };
        assert!(goal::decode(&json).is_none());

        second.run_input("second question").expect("run second");
        let msg = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let mut pending = Pending::default();
        let fx = metacodes_tui::app::dispatch(&mut state, Event::Kernel(msg), Instant::now());
        apply_all(&mut state, fx, &mut second, &mut pending);
        drop(second);

        assert!(
            goal_path.is_file(),
            "oversized goal.json must not be unlinked without explicit GoalCall::Clear"
        );
        assert_eq!(
            std::fs::read_to_string(&goal_path).expect("oversized intact"),
            oversized
        );

        std::fs::write(&goal_path, &valid_goal_bytes).expect("restore valid goal.json");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&goal_path, std::fs::Permissions::from_mode(0o000))
                .expect("chmod 000");
        }
        #[cfg(not(unix))]
        {
            std::fs::write(&goal_path, "{corrupt").expect("write corrupt");
        }

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut third = RealKernel::start(cfg, sink).expect("resume unreadable goal.json");
        let mut state = prepare_state(&mut third, &options, 100, 30, &mut SuggestionGit::off());
        assert_eq!(state.goal_status, None);
        third.run_input("third question").expect("run third");
        let msg = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let mut pending = Pending::default();
        let fx = metacodes_tui::app::dispatch(&mut state, Event::Kernel(msg), Instant::now());
        apply_all(&mut state, fx, &mut third, &mut pending);
        let fx = metacodes_tui::app::submit(&mut state, "/clear".into());
        apply_all(&mut state, fx, &mut third, &mut pending);
        drop(third);

        assert!(
            goal_path.exists(),
            "unreadable goal.json must not be unlinked on turn/clear/drop without GoalCall::Clear"
        );

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&goal_path, std::fs::Permissions::from_mode(0o600))
                .expect("chmod 600");
            let (sink, _inbox) = kernel_support::channel_sink();
            let mut cfg = kernel_support::config(&sandbox, &provider);
            cfg.resume_session_id = Some(SESSION_ID.into());
            let mut fourth = RealKernel::start(cfg, sink).expect("resume after chmod 600");
            let state = prepare_state(&mut fourth, &options, 100, 30, &mut SuggestionGit::off());
            assert_eq!(state.goal_status.as_deref(), Some("active"));
            let Reply::Json(json) = fourth.call(&Call::Goal(GoalCall::Get)).expect("get") else {
                panic!("expected goal json")
            };
            let restored = goal::decode(&json).expect("valid goal preserved");
            assert_eq!(restored.objective, "Keep my valid goal");
            fourth
                .call(&Call::Goal(GoalCall::Clear))
                .expect("explicit clear");
            assert!(
                !goal_path.exists(),
                "explicit GoalCall::Clear must unlink goal.json"
            );
        }
    });
}

#[test]
fn resumed_session_replays_shell_records_and_thinking_summaries_cleanly() {
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::apply_all;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::transcript::CellKind;

    fn replayed(cells: &[metacodes_tui::transcript::Cell]) -> Vec<(CellKind, String)> {
        let from = cells
            .iter()
            .position(|c| c.kind == CellKind::User)
            .expect("a replayed prompt");
        cells[from..]
            .iter()
            .map(|c| (c.kind, c.text.clone()))
            .collect()
    }

    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Thinking(
            "weighing the demo".into(),
            "Final **answer** here.".into(),
        )]);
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
            first_choice_allowed: false,
            recovered: None,
        };

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first.run_shell("echo SHELL_IN_SESSION").expect("run_shell");
        first.run_input("explain demo").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        drop(first);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut second = RealKernel::start(cfg, sink).expect("resume startup");
        let saved = second.saved_messages().len();
        let mut state = prepare_state(&mut second, &options, 100, 30, &mut SuggestionGit::off());
        let summary = format!("Resumed session ({saved} messages). Continue by sending a message.");
        let expected = vec![
            (CellKind::User, "!echo SHELL_IN_SESSION".to_string()),
            (CellKind::CommandResult, "SHELL_IN_SESSION".to_string()),
            (CellKind::User, "explain demo".to_string()),
            (CellKind::Thinking, "✻ Thought".to_string()),
            (CellKind::Assistant, "Final **answer** here.".to_string()),
            (CellKind::Notice, summary.clone()),
        ];
        assert_eq!(replayed(state.transcript.cells()), expected);
        let rows = state.transcript.plain_lines(100).join("\n");
        assert!(rows.contains("❯ !echo SHELL_IN_SESSION"), "{rows}");
        assert!(rows.contains("⎿  SHELL_IN_SESSION"), "{rows}");
        assert!(rows.contains("✻ Thought"), "{rows}");
        assert!(!rows.contains("bash-result"), "{rows}");
        assert!(!rows.contains("[shell]"), "{rows}");
        assert!(!rows.contains("weighing the demo"), "{rows}");

        let mut pending = Pending::default();
        let fx = metacodes_tui::app::submit(&mut state, "/clear".into());
        apply_all(&mut state, fx, &mut second, &mut pending);
        let fx = metacodes_tui::app::submit(&mut state, format!("/resume {SESSION_ID}"));
        apply_all(&mut state, fx, &mut second, &mut pending);
        let picker = state.resume_picker.as_ref().expect("resume picker open");
        let label = metacodes_tui::app::sessions::title(&picker.sessions[0]);
        assert!(!label.contains(SESSION_ID), "{label}");
        let fx = metacodes_tui::app::dispatch(
            &mut state,
            metacodes_tui::app::Event::Key(crossterm::event::KeyEvent::new(
                crossterm::event::KeyCode::Enter,
                crossterm::event::KeyModifiers::NONE,
            )),
            std::time::Instant::now(),
        );
        apply_all(&mut state, fx, &mut second, &mut pending);
        let mut expected = expected;
        expected.pop();
        expected.push((CellKind::User, format!("/resume {label}")));
        expected.push((CellKind::CommandResult, summary));
        assert_eq!(replayed(state.transcript.cells()), expected);
    });
}

#[test]
fn resumed_shell_records_replay_as_they_ran_live_whatever_their_output() {
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::shell_output_text;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::transcript::CellKind;

    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("seen".into())]);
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
            first_choice_allowed: false,
            recovered: None,
        };
        let commands = [
            "true",
            "echo to-stderr 1>&2",
            "echo before-exit; exit 3",
            "printf 'ok\\033]52;c;aGk=\\007\\r\\nred\\033[31m\\n'",
        ];

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        let mut live = Vec::new();
        for command in commands {
            let result = first.run_shell(command).expect("run_shell");
            live.push(shell_output_text(&result));
        }
        first.run_input("what happened").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        drop(first);
        assert_eq!(
            live[..3].to_vec(),
            vec![
                "(No output)".to_string(),
                "to-stderr".to_string(),
                "before-exit".to_string(),
            ]
        );
        assert!(live[3].starts_with("ok"), "{:?}", live[3]);

        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut second = RealKernel::start(cfg, sink).expect("resume startup");
        let state = prepare_state(&mut second, &options, 100, 30, &mut SuggestionGit::off());
        let cells: Vec<(CellKind, String)> = state
            .transcript
            .cells()
            .iter()
            .map(|c| (c.kind, c.text.clone()))
            .collect();
        let first_prompt = cells
            .iter()
            .position(|(kind, _)| *kind == CellKind::User)
            .expect("a replayed prompt");
        let mut expected = Vec::new();
        for (command, output) in commands.iter().zip(&live) {
            let mut echo = String::from("!");
            metacodes_tui::transcript::tool_card::append_printable(&mut echo, command);
            expected.push((CellKind::User, echo));
            expected.push((CellKind::CommandResult, output.clone()));
        }
        expected.push((CellKind::User, "what happened".to_string()));
        expected.push((CellKind::Assistant, "seen".to_string()));
        assert_eq!(cells[first_prompt..cells.len() - 1].to_vec(), expected);
        for (_, text) in &cells {
            assert!(
                !text
                    .chars()
                    .any(|c| (c < ' ' && c != '\n' && c != '\t')
                        || ('\u{7f}'..'\u{a0}').contains(&c)),
                "{text:?}"
            );
        }
    });
}

#[test]
fn real_kernel_sets_writer_product_delegates_rename_and_resolves_id_free_hint() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    use metacodes_tui::app::sessions;
    use metacodes_tui::kernel::Reply;
    use metacodes_tui::kernel::SessionListQuery;

    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("first answer".into()),
            Step::Text("second answer".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("initial task").expect("run 1");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let first_id = kernel.session_id().expect("first id");

        kernel.new_session().expect("new session");
        kernel.run_input("second task").expect("run 2");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let second_id = kernel.session_id().expect("second id");

        let Reply::Json(list_json) = kernel
            .call(&Call::ListSessionsQuery(SessionListQuery::default()))
            .expect("list")
        else {
            panic!("expected list json");
        };
        let list = sessions::parse(&list_json).expect("parse");
        assert_eq!(list.len(), 2, "{list_json}");
        for entry in &list {
            assert_eq!(entry.writer_product, "metacodes", "{entry:?}");
            assert_eq!(entry.effective_source(), "metacodes", "{entry:?}");
        }

        let Reply::Json(active_renamed) = kernel
            .call(&Call::RenameSession {
                session_id: second_id.clone(),
                custom_title: "活跃重命名".into(),
            })
            .expect("active rename")
        else {
            panic!("expected rename json");
        };
        let active_val: serde_json::Value =
            serde_json::from_str(&active_renamed).expect("parse rename");
        assert_eq!(active_val["title"].as_str(), Some("活跃重命名"));
        assert_eq!(active_val["title_source"].as_str(), Some("user"));

        let Reply::Json(inactive_renamed) = kernel
            .call(&Call::RenameSession {
                session_id: first_id.clone(),
                custom_title: "历史重命名".into(),
            })
            .expect("inactive rename")
        else {
            panic!("expected rename json");
        };
        let inactive_val: serde_json::Value =
            serde_json::from_str(&inactive_renamed).expect("parse rename");
        assert_eq!(inactive_val["title"].as_str(), Some("历史重命名"));

        let hint = kernel.resume_hint_target().expect("hint target");
        assert_eq!(hint, "活跃重命名");
        assert!(!hint.contains(&second_id));

        kernel.poll_events().expect("poll_events");
    });
}

#[test]
fn renaming_the_active_session_while_its_run_is_going_answers_busy() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let gate = kernel_support::Gate::default();
        let provider = MockProvider::start(vec![
            Step::Text("first answer".into()),
            Step::Gated(gate.clone(), Box::new(Step::Text("slow answer".into()))),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("initial task").expect("run 1");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let active = kernel.resume_id().expect("persisted session");

        kernel.run_input("slow task").expect("run 2");
        gate.wait_arrived();
        let refused = kernel
            .call(&Call::RenameSession {
                session_id: active.clone(),
                custom_title: "运行中改名".into(),
            })
            .expect_err("rename during a run");
        assert!(refused.starts_with("Busy"), "{refused}");
        gate.open();
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);

        kernel
            .call(&Call::RenameSession {
                session_id: active,
                custom_title: "运行后改名".into(),
            })
            .expect("rename after the run");
    });
}

#[test]
fn a_session_that_does_not_persist_its_transcript_asks_for_no_auto_title() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("first answer".into()),
            Step::Text("second answer".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.persist_transcript = false;
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        kernel
            .run_input("please investigate the build failure in CI")
            .expect("run 1");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        kernel.poll_events().expect("poll_events");
        kernel.run_input("and the second step").expect("run 2");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        kernel.poll_events().expect("poll_events");
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 2, "{bodies:#?}");
        let texts = kernel_support::user_texts(&bodies[1]);
        assert!(
            texts.iter().any(|t| t == "and the second step"),
            "{texts:#?}"
        );
        assert!(
            !inbox.seen.iter().any(|m| matches!(
                m,
                KernelMsg::Event(metacodes_tui::kernel::CoreEvent::SessionTitleUpdated(_))
            )),
            "{:#?}",
            inbox.seen
        );
    });
}

#[test]
fn this_tree_kernel_never_skips_the_revision_37_tests() {
    use metacodes_tui::kernel::real::ABI_REVISION;
    use metacodes_tui::kernel::real::SUPPORTS_AUTO_TITLE;
    use metacodes_tui::kernel::real::SUPPORTS_RENAME_SESSION;
    let tree_raw = include_str!("../../../../sdk/rust/src/raw.rs");
    let tree_revision: u32 = tree_raw
        .lines()
        .find_map(|line| line.strip_prefix("pub const METASK_AGENTCORE_ABI_REVISION: u32 = "))
        .and_then(|rest| rest.trim_end_matches(';').parse().ok())
        .expect("this tree's ABI revision");
    assert!(
        tree_revision >= 37,
        "this tree's kernel is revision {tree_revision}"
    );
    if ABI_REVISION < tree_revision {
        kernel_support::record_skip(
            kernel_support::SkipKind::Revision,
            &format!(
                "linked kernel revision {ABI_REVISION} is older than this tree's {tree_revision}; the revision 37 tests run in TUI kernel"
            ),
        );
        return;
    }
    assert_eq!(
        (SUPPORTS_AUTO_TITLE, SUPPORTS_RENAME_SESSION),
        (true, true),
        "auto_title_code and rename_session must be detected in this tree's bindings"
    );
    assert!(!kernel_support::skip_below_abi_revision(37));
}

#[test]
fn renaming_on_a_kernel_without_rename_session_says_it_is_unsupported() {
    use metacodes_tui::kernel::real::SUPPORTS_RENAME_SESSION;
    if SUPPORTS_RENAME_SESSION {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("first answer".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("initial task").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let active = kernel.resume_id().expect("persisted session");
        for session_id in [active, "0123456789abcdef01234699".to_string()] {
            let refused = kernel
                .call(&Call::RenameSession {
                    session_id,
                    custom_title: "new name".into(),
                })
                .expect_err("rename on an old kernel");
            assert!(
                refused.contains("Unsupported: renaming")
                    && refused.contains("needs AgentCore ABI revision 37 or newer"),
                "{refused}"
            );
        }
    });
}
