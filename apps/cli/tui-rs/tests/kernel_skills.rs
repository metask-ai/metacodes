#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::Effect;
use metacodes_tui::app::UiState;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::real::RealKernel;

#[test]
fn a_bound_skill_runs_from_its_slash_row() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let skill = sandbox.workspace.join(".claude/skills/greet");
        std::fs::create_dir_all(&skill).unwrap();
        std::fs::write(
            skill.join("SKILL.md"),
            "---\nname: greet\ndescription: Greets\n  someone by name\nargument-hint: <who>\n---\nSay hello to $ARGUMENTS politely.\n",
        )
        .unwrap();
        let home = std::env::var_os("HOME")
            .map(std::path::PathBuf::from)
            .unwrap();
        let personal = home.join(".agents/skills/wave");
        std::fs::create_dir_all(&personal).unwrap();
        std::fs::write(
            personal.join("SKILL.md"),
            "---\nname: wave\ndescription: Waves\n---\nWave.\n",
        )
        .unwrap();
        let provider = MockProvider::start(vec![Step::Text("hello".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        let mut info = kernel.session_info();
        info.cwd = sandbox.workspace.display().to_string();
        let mut state = UiState::new(info, 100, 30);
        state.state_root = kernel.state_root();

        let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
        let request = metacodes_tui::app::skills::catalog_request(
            &state.info.cwd,
            home.as_deref(),
            state.state_root.as_deref(),
        )
        .expect("catalog request");
        let json = match kernel.call(&Call::Json(Slot::SkillBind, request)) {
            Ok(Reply::Json(json)) => json,
            other => panic!("skill bind: {other:?}"),
        };
        metacodes_tui::app::skills::adopt_bound(&mut state, &json);
        let catalog = state.skill_catalog.clone().expect("catalog");
        assert_eq!(catalog.revision.len(), 64, "{json}");
        let greet = catalog.find("greet").expect("greet");
        assert_eq!(greet.description, "Greets someone by name");
        assert_eq!(greet.hint, "<who>");
        assert!(greet.takes_args);
        assert!(state.skill_rows.iter().any(|r| r.name == "/greet"));
        assert!(catalog.find("wave").is_some(), "{json}");
        assert_eq!(state.skill_count, Some(2));

        let now = state.clock;
        let effects = metacodes_tui::app::submit(&mut state, "/greet Ada".into());
        let ask = effects
            .into_iter()
            .find_map(|e| match e {
                Effect::Kernel(ask) => Some(ask),
                _ => None,
            })
            .expect("a skill run");
        let event = metacodes_tui::app::calls::perform(&mut kernel, ask);
        metacodes_tui::app::dispatch(&mut state, event, now);
        assert!(state.is_generating());
        let end = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let KernelMsg::RunEnded(end) = end else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 1);
        let sent = bodies[0].to_string();
        assert!(sent.contains("Say hello to"), "{sent}");
        assert!(sent.contains("Ada"), "{sent}");

        let off = metacodes_tui::app::skills::states_request(
            &state.info.cwd,
            &[("greet".into(), metacodes_tui::app::skills::SkillState::Off)],
            &metacodes_tui::app::skills::bound_names(&state),
        );
        let Ok(Reply::Json(states)) = kernel.call(&Call::Json(Slot::SkillOverrides, off)) else {
            panic!("skill overrides");
        };
        metacodes_tui::app::skills::adopt_states(&mut state, &states);
        assert!(
            !state.skill_rows.iter().any(|r| r.name == "/greet"),
            "{states}"
        );

        kernel.new_session().expect("new session");
        let provider_two = provider.bodies().len();
        assert_eq!(provider_two, 1);
        assert!(
            kernel
                .call(&Call::RunSkill(metacodes_tui::kernel::SkillRun {
                    skill_id: greet.skill_id.clone(),
                    catalog_revision: catalog.revision.clone(),
                    values: vec!["Bo".into()],
                }))
                .is_ok()
        );
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        assert_eq!(
            kernel_support::last_constraints(&kernel),
            kernel_support::skill_constraints()
        );
    });
}
