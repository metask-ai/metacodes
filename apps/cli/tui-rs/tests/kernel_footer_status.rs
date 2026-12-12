#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::app::calls;
use metacodes_tui::app::dispatch;
use metacodes_tui::app::run::seed_resumed_context;
use metacodes_tui::app::submit;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::view;

fn apply_effects(state: &mut UiState, kernel: &mut RealKernel, effects: Vec<Effect>) {
    let mut queue = effects;
    while !queue.is_empty() {
        let mut next = Vec::new();
        for effect in queue {
            let now = state.clock;
            match effect {
                Effect::Kernel(ask) => {
                    let ev = calls::perform(kernel, ask);
                    next.extend(dispatch(state, ev, now));
                }
                Effect::RunFinished => {
                    if let Some(ev) = calls::finish_run(kernel) {
                        next.extend(dispatch(state, ev, now));
                    }
                }
                Effect::NewSession => {
                    let res = kernel.new_session();
                    next.extend(dispatch(state, Event::SessionCleared(res), now));
                }
                Effect::RunInput(text) => {
                    kernel.run_input(&text).expect("run_input");
                }
                Effect::Redraw | Effect::RedrawNow | Effect::ClearAndRedraw => {}
                _ => {}
            }
        }
        queue = next;
    }
}

#[test]
fn real_kernel_finish_run_resume_edit_and_clear_refresh_footer_cache() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("first reply with several words to create tokens".into()),
            Step::Text("second reply with even more words for context growth".into()),
            Step::Text("edited reply".into()),
        ]);

        let session_id = "0123456789abcdef01234568";
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(session_id.into());
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        let mut state = UiState::new(kernel.session_info(), 100, 24);
        assert_eq!(state.context_tokens, 0);

        kernel.run_input("first prompt").expect("run 1");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed);
        let now = state.clock;
        let fx = dispatch(&mut state, Event::Kernel(KernelMsg::RunEnded(end)), now);
        apply_effects(&mut state, &mut kernel, fx);
        let after_first = state.context_tokens;
        assert!(
            after_first > 0,
            "finish_run describe must seed context_tokens"
        );
        let footer = view::footer_line(&state).to_string();
        assert!(footer.contains(&state.info.model), "{footer:?}");

        kernel
            .run_input("second prompt with extra words")
            .expect("run 2");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed);
        let now = state.clock;
        let fx = dispatch(&mut state, Event::Kernel(KernelMsg::RunEnded(end)), now);
        apply_effects(&mut state, &mut kernel, fx);
        let after_second = state.context_tokens;
        assert!(after_second > after_first, "{after_second} > {after_first}");
        drop(kernel);

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(session_id.into());
        let mut resumed = RealKernel::start(cfg, sink).expect("resume start");
        let mut resumed_state = UiState::new(resumed.session_info(), 100, 24);
        assert!(!resumed.saved_messages().is_empty());
        assert_eq!(resumed_state.context_tokens, 0);
        seed_resumed_context(&mut resumed_state, &mut resumed);
        let resumed_tokens = resumed_state.context_tokens;
        assert!(
            resumed_tokens > 0,
            "resumed startup must seed context_tokens"
        );
        assert_eq!(
            Some(resumed_tokens),
            calls::describe_context(&mut resumed).map(|r| r.estimated_tokens)
        );

        let fx = submit(&mut resumed_state, "/edit 3 shorter".into());
        apply_effects(&mut resumed_state, &mut resumed, fx);
        let after_edit_rewind = resumed_state.context_tokens;
        assert!(
            after_edit_rewind < resumed_tokens,
            "{after_edit_rewind} < {resumed_tokens}"
        );
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed);
        let now = resumed_state.clock;
        let fx = dispatch(
            &mut resumed_state,
            Event::Kernel(KernelMsg::RunEnded(end)),
            now,
        );
        apply_effects(&mut resumed_state, &mut resumed, fx);

        let fx = submit(&mut resumed_state, "/clear".into());
        apply_effects(&mut resumed_state, &mut resumed, fx);
        assert_eq!(resumed_state.context_tokens, 0);
    });
}
