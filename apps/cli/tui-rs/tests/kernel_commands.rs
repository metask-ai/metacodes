#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::goal;
use metacodes_tui::app::sessions;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CompactOutcome;
use metacodes_tui::kernel::GoalAction;
use metacodes_tui::kernel::GoalCall;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::real::RealKernel;

fn ended(inbox: &mut kernel_support::Inbox) {
    let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_))) else {
        unreachable!()
    };
    assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
}

fn messages(kernel: &mut RealKernel) -> Vec<metacodes_tui::kernel::event::SavedMessage> {
    match kernel.call(&Call::Conversation).expect("conversation") {
        Reply::Messages(m) => m,
        other => panic!("{other:?}"),
    }
}

#[test]
fn retry_and_rewind_rewrite_the_history_the_provider_sees() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("answer one".into()),
            Step::Text("answer two".into()),
            Step::Text("answer three".into()),
            Step::Text("answer four".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let cfg = kernel_support::config(&sandbox, &provider);
        let mut kernel = RealKernel::start(cfg, sink).expect("start");

        let err = kernel.call(&Call::Retry).unwrap_err();
        assert!(err.contains("no user message"), "{err}");

        kernel.run_input("first question").expect("run");
        ended(&mut inbox);
        kernel.run_input("second question").expect("run");
        ended(&mut inbox);

        let history = messages(&mut kernel);
        let prompts: Vec<(usize, String)> = history
            .iter()
            .filter(|m| m.role == "user" && m.origin == "participant")
            .map(|m| {
                let text = m
                    .blocks
                    .iter()
                    .map(|b| metacodes_tui::app::strip_host_context(&b.text));
                (m.index + 1, text.collect::<Vec<_>>().concat())
            })
            .collect();
        assert_eq!(prompts.len(), 2, "{history:#?}");
        assert!(prompts[1].1.contains("second question"), "{prompts:#?}");

        kernel.call(&Call::Retry).expect("retry");
        ended(&mut inbox);
        assert_eq!(
            kernel_support::last_constraints(&kernel),
            kernel_support::macro_constraints()
        );
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 3);
        assert_eq!(bodies[2]["messages"], bodies[1]["messages"]);

        let err = kernel.call(&Call::Rewind(2)).unwrap_err();
        assert!(err.starts_with("NotUserMessage"), "{err}");
        let err = kernel.call(&Call::Rewind(99)).unwrap_err();
        assert!(err.starts_with("PositionOutOfRange"), "{err}");

        kernel
            .call(&Call::Rewind(prompts[1].0 as u64))
            .expect("rewind");
        kernel.run_input("edited question").expect("run");
        ended(&mut inbox);
        let texts = kernel_support::user_texts(&provider.bodies()[3]);
        assert!(
            texts.iter().any(|t| t.contains("edited question")),
            "{texts:#?}"
        );
        assert!(
            !texts.iter().any(|t| t.contains("second question")),
            "{texts:#?}"
        );
        assert!(
            texts.iter().any(|t| t.contains("first question")),
            "{texts:#?}"
        );
    });
}

#[test]
fn compact_reports_an_outcome() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("answer".into()),
            Step::Text("summary".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("question").expect("run");
        ended(&mut inbox);
        assert_eq!(kernel.call(&Call::Compact), Ok(Reply::Done));
        match inbox.wait_for(|m| matches!(m, KernelMsg::Compacted(_))) {
            KernelMsg::Compacted(Ok(report)) => {
                assert!(report.before_tokens > 0, "{report:?}");
                assert_eq!(report.outcome, CompactOutcome::NoChange, "{report:?}");
                assert_eq!(report.messages, 2, "{report:?}");
                assert!(report.window_tokens > 0, "{report:?}");
                assert_eq!(report.threshold, report.window_tokens / 2, "{report:?}");
                assert!(
                    metacodes_tui::app::calls::compact_report(&report)
                        .starts_with("Nothing to compact: 2 messages use about "),
                    "{report:?}"
                );
            }
            other => panic!("{other:?}"),
        }
    });
}

#[test]
fn resume_switches_to_a_listed_session() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("old answer".into()),
            Step::Text("new answer".into()),
            Step::Text("after resume".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("old question").expect("run");
        ended(&mut inbox);
        let old_id = kernel.session_id().expect("id");
        kernel.new_session().expect("new");
        kernel.run_input("new question").expect("run");
        ended(&mut inbox);

        let Reply::Json(json) = kernel.call(&Call::ListSessions).expect("list") else {
            panic!()
        };
        let list = sessions::parse(&json).expect("parse");
        assert_eq!(list.len(), 2, "{json}");
        assert!(list.iter().any(|e| e.session_id == old_id));
        assert!(
            kernel
                .call(&Call::ResolveSession {
                    query: old_id[..old_id.len() - 1].to_string(),
                    latest: false,
                    include_archived: false,
                })
                .is_err()
        );
        let Reply::Json(resolved_json) = kernel
            .call(&Call::ResolveSession {
                query: "old question".into(),
                latest: false,
                include_archived: false,
            })
            .expect("resolve by title")
        else {
            panic!()
        };
        let resolved: sessions::SessionEntry =
            serde_json::from_str(&resolved_json).expect("resolved entry");
        assert_eq!(resolved.session_id, old_id);
        let Reply::Json(by_id_json) = kernel
            .call(&Call::ResolveSession {
                query: old_id.clone(),
                latest: false,
                include_archived: false,
            })
            .expect("resolve by full id")
        else {
            panic!()
        };
        let by_id: sessions::SessionEntry = serde_json::from_str(&by_id_json).expect("by id");
        assert_eq!(by_id.session_id, old_id);

        let Reply::Messages(messages) = kernel.call(&Call::Resume(old_id.clone())).expect("resume")
        else {
            panic!()
        };
        assert_eq!(messages.len(), 2, "{messages:#?}");
        assert_eq!(kernel.session_id().as_deref(), Some(old_id.as_str()));
        assert_eq!(kernel.resume_id().as_deref(), Some(old_id.as_str()));
        kernel.run_input("follow up").expect("run");
        ended(&mut inbox);
        let texts = kernel_support::user_texts(&provider.bodies()[2]);
        assert!(
            texts.iter().any(|t| t.contains("old question")),
            "{texts:#?}"
        );
        assert!(
            !texts.iter().any(|t| t.contains("new question")),
            "{texts:#?}"
        );
    });
}

const SESSION_TITLES: &str = "session titles that skip the kernel's context";

fn picker_rows(kernel: &mut RealKernel) -> Vec<String> {
    let Reply::Json(json) = kernel.call(&Call::ListSessions).expect("list") else {
        panic!()
    };
    let picker = sessions::Picker::new(sessions::parse(&json).expect("parse"), sessions::now_ns());
    metacodes_tui::view::sessions::lines(&picker, &Default::default(), 100, 30)
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

#[test]
fn the_resume_picker_titles_a_kernel_session_with_the_line_the_user_typed() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), SESSION_TITLES) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider =
            MockProvider::start(vec![Step::Text("on it".into()), Step::Text("done".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("fix the login bug").expect("run");
        ended(&mut inbox);
        kernel.run_input("and the logout one").expect("run");
        ended(&mut inbox);
        let sent = provider.bodies()[0].to_string();
        assert!(sent.contains("system-reminder"), "{sent}");

        let rows = picker_rows(&mut kernel);
        let row = rows
            .iter()
            .find(|r| r.contains("fix the login bug"))
            .unwrap_or_else(|| panic!("{rows:#?}"));
        assert!(row.contains('❯'), "{rows:#?}");
        assert!(
            !rows.iter().any(|r| r.contains("system-reminder")),
            "{rows:#?}"
        );
    });
}

#[test]
fn goal_calls_round_trip_through_the_kernel() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("working".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        let get = |k: &mut RealKernel, call: GoalCall| match k.call(&Call::Goal(call)) {
            Ok(Reply::Json(json)) => Ok(goal::decode(&json)),
            Ok(other) => panic!("{other:?}"),
            Err(e) => Err(e),
        };
        assert!(get(&mut kernel, GoalCall::Get).unwrap().is_none());
        let err = get(&mut kernel, GoalCall::Action(GoalAction::Pause)).unwrap_err();
        assert_eq!(goal::error_text(&err), "no goal set", "{err}");
        let g = get(&mut kernel, GoalCall::Set("Ship the importer".into()))
            .unwrap()
            .unwrap();
        assert_eq!(
            (g.status.as_str(), g.objective.as_str()),
            ("active", "Ship the importer")
        );
        assert_eq!(g.id.len(), 24);
        let g = get(&mut kernel, GoalCall::Budget(Some(5000)))
            .unwrap()
            .unwrap();
        assert_eq!(g.token_budget, Some(5000));
        let g = get(&mut kernel, GoalCall::Edit("Ship twice".into()))
            .unwrap()
            .unwrap();
        assert_eq!(g.objective, "Ship twice");
        let g = get(&mut kernel, GoalCall::Action(GoalAction::Complete))
            .unwrap()
            .unwrap();
        assert_eq!(g.status, "complete");
        let err = get(&mut kernel, GoalCall::Action(GoalAction::Block)).unwrap_err();
        assert_eq!(
            goal::error_text(&err),
            "the goal is complete; /goal resume reopens it",
            "{err}"
        );
        get(&mut kernel, GoalCall::Action(GoalAction::Activate)).unwrap();

        kernel.call(&Call::GoalContinue).expect("continue");
        ended(&mut inbox);
        assert_eq!(
            kernel_support::last_constraints(&kernel),
            kernel_support::macro_constraints()
        );
        let texts = kernel_support::user_texts(&provider.bodies()[0]);
        assert!(texts.iter().any(|t| t.contains("Ship twice")), "{texts:#?}");

        assert!(get(&mut kernel, GoalCall::Clear).unwrap().is_none());
    });
}

#[test]
fn a_spent_goal_budget_arrives_as_a_goal_updated_event() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("working".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel
            .call(&Call::Goal(GoalCall::Set("Ship it".into())))
            .expect("set");
        kernel
            .call(&Call::Goal(GoalCall::Budget(Some(5))))
            .expect("budget");
        kernel.call(&Call::GoalContinue).expect("continue");
        let msg = inbox.wait_for(|m| {
            matches!(
                m,
                KernelMsg::Event(metacodes_tui::kernel::event::CoreEvent::GoalUpdated(g))
                    if g.status == "budget_limited"
            )
        });
        let KernelMsg::Event(metacodes_tui::kernel::event::CoreEvent::GoalUpdated(g)) = msg else {
            unreachable!()
        };
        assert!(g.tokens_used >= 5, "{g:?}");
        ended(&mut inbox);
    });
}
