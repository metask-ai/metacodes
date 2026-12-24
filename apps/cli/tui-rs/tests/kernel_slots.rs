#![cfg(feature = "kernel")]

mod kernel_support;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use kernel_support::MockProvider;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::transcript::CellKind;

fn run(state: &mut UiState, kernel: &mut RealKernel, line: &str) -> (CellKind, String) {
    let effects = metacodes_tui::commands::dispatch(state, line).expect("a command");
    pump(state, kernel, effects)
}

fn press(state: &mut UiState, kernel: &mut RealKernel, code: KeyCode) -> (CellKind, String) {
    let now = state.clock;
    let effects = metacodes_tui::app::dispatch(
        state,
        Event::Key(KeyEvent::new(code, KeyModifiers::NONE)),
        now,
    );
    pump(state, kernel, effects)
}

fn pump(
    state: &mut UiState,
    kernel: &mut RealKernel,
    mut effects: Vec<Effect>,
) -> (CellKind, String) {
    while let Some(effect) = effects.pop() {
        if let Effect::Kernel(ask) = effect {
            let event = metacodes_tui::app::calls::perform(kernel, ask);
            let now = state.clock;
            effects.extend(metacodes_tui::app::dispatch(state, event, now));
        }
    }
    let cell = state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

#[test]
fn slot_commands_against_the_real_kernel() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        std::fs::create_dir_all(sandbox.workspace.join(".claude/agents")).unwrap();
        std::fs::create_dir_all(sandbox.workspace.join(".claude/skills/tidy-skill")).unwrap();
        std::fs::write(
            sandbox.workspace.join(".claude/skills/tidy-skill/SKILL.md"),
            "---\nname: tidy-skill\ndescription: Tidies the tree\n---\nTidy.\n",
        )
        .unwrap();
        std::fs::write(
            sandbox.workspace.join(".claude/settings.json"),
            r#"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"echo checked"}]}]}}"#,
        )
        .unwrap();
        std::fs::write(
            sandbox.workspace.join(".claude/agents/tidy.md"),
            "---\nname: tidy\ndescription: Tidies files\ntools: Read, Edit\n---\nTidy up.\n",
        )
        .unwrap();
        let extra = metacodes_tui::kernel::real_path(sandbox.dir.path())
            .unwrap()
            .join("extra");
        std::fs::create_dir_all(&extra).unwrap();
        let provider = MockProvider::start(vec![]);
        let (sink, _inbox) = kernel_support::channel_sink();
        let cfg = kernel_support::config(&sandbox, &provider);
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        let mut info = kernel.session_info();
        info.cwd = sandbox.workspace.display().to_string();
        let mut state = UiState::new(info, 100, 30);
        state.state_root = kernel.state_root();

        let (_, text) = run(&mut state, &mut kernel, "/status");
        assert!(
            text.starts_with("Status\n  Model:       mock-model\n"),
            "{text}"
        );
        assert!(text.contains("\n  Permissions: default\n"), "{text}");

        let (_, text) = run(&mut state, &mut kernel, "/mode Accept-Edits");
        assert_eq!(text, "permission mode → accept edits");
        assert_eq!(kernel.session_info().permission_mode, "accept_edits");
        let (_, text) = run(&mut state, &mut kernel, "/mode");
        assert_eq!(text, "permission mode: accept edits");
        let (_, text) = run(&mut state, &mut kernel, "/mode allow rules only");
        assert_eq!(text, "permission mode → allow rules only");
        assert_eq!(kernel.session_info().permission_mode, "dont_ask");
        let (_, text) = run(&mut state, &mut kernel, "/mode full access");
        assert_eq!(text, "permission mode → full access");
        assert_eq!(kernel.session_info().permission_mode, "full_access");
        let (_, text) = run(&mut state, &mut kernel, "/status");
        assert!(text.contains("\n  Permissions: full access\n"), "{text}");
        let (_, text) = run(&mut state, &mut kernel, "/mode acceptEdits");
        assert_eq!(text, "permission mode → accept edits");

        let (_, text) = run(&mut state, &mut kernel, "/effort high");
        assert_eq!(text, "reasoning effort set to high");

        let (kind, text) = run(
            &mut state,
            &mut kernel,
            &format!("/add-dir {}", extra.display()),
        );
        assert_eq!(kind, CellKind::CommandResult, "{text}");
        assert_eq!(text, format!("Added working directory {}", extra.display()));
        assert_eq!(state.additional_dirs, vec![extra.display().to_string()]);
        let (kind, text) = run(&mut state, &mut kernel, "/add-dir /no/such/dir");
        assert_eq!(kind, CellKind::ResultDanger, "{text}");
        assert!(text.starts_with("Could not add /no/such/dir: "), "{text}");

        let (_, text) = run(&mut state, &mut kernel, "/hooks");
        assert!(
            text.starts_with("Hooks (from <project>/.claude/settings.json and ~/.claude/settings.json):\n  PreToolUse\n    [Bash] echo checked"),
            "{text}"
        );

        let (_, text) = run(&mut state, &mut kernel, "/agents");
        assert!(
            text.contains("\nProject:\n  tidy — Tidies files\n    tools: Read, Edit\n"),
            "{text}"
        );

        let (_, text) = run(&mut state, &mut kernel, "/mcp");
        assert!(text.starts_with("MCP servers: (none configured)"), "{text}");

        assert!(metacodes_tui::commands::dispatch(&mut state, "/kg").is_none());
        let Ok(metacodes_tui::kernel::Reply::Json(kg)) =
            kernel.call(&metacodes_tui::kernel::Call::Json(
                metacodes_tui::kernel::Slot::KgStatus,
                serde_json::json!({ "cwd": state.info.cwd }).to_string(),
            ))
        else {
            panic!("the kernel's KG status slot answers");
        };
        let kg: serde_json::Value = serde_json::from_str(&kg).unwrap();
        assert_ne!(kg["ready"], true, "{kg}");
        assert!(kg["degraded"].is_object(), "{kg}");

        let (_, text) = run(&mut state, &mut kernel, "/skills");
        let dialog = state.skills_dialog.clone().expect("skills dialog");
        assert!(dialog.catalog.is_some(), "{text}");
        let names: Vec<&str> = dialog.records().iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names, vec!["tidy-skill"]);
        assert_eq!(dialog.records()[0].scope, "project");
        assert_eq!(dialog.records()[0].description, "Tidies the tree");
        press(&mut state, &mut kernel, KeyCode::Enter);
        let (kind, text) = press(&mut state, &mut kernel, KeyCode::Esc);
        assert_eq!(
            (kind, text.as_str()),
            (CellKind::ResultDim, "Updated 1 skill override")
        );
        let settings =
            std::fs::read_to_string(sandbox.workspace.join(".claude/settings.local.json")).unwrap();
        assert!(
            settings.contains("tidy-skill") && settings.contains("name-only"),
            "{settings}"
        );
        run(&mut state, &mut kernel, "/skills");
        assert_eq!(
            state.skills_dialog.as_ref().unwrap().current,
            vec![metacodes_tui::app::skills::SkillState::NameOnly]
        );
        let (_, text) = press(&mut state, &mut kernel, KeyCode::Esc);
        assert_eq!(text, "No changes");
        let (_, text) = run(&mut state, &mut kernel, "/status");
        assert!(text.contains("\n  Skills:      1"), "{text}");

        use metacodes_tui::kernel::Call;
        use metacodes_tui::kernel::Reply;
        use metacodes_tui::kernel::Slot;
        let begin = serde_json::json!({"provider":"kimi","method":"api_key","open_browser":false,"key_page":"cn","check":true,"progress":true,"list_models":false}).to_string();
        assert!(kernel.call(&Call::Json(Slot::LoginBegin, begin)).is_ok());
        let Ok(Reply::Json(polled)) = kernel.call(&Call::Json(Slot::LoginPoll, String::new()))
        else {
            panic!("poll_login");
        };
        let polled: serde_json::Value = serde_json::from_str(&polled).unwrap();
        assert_eq!(polled["state"], "awaiting_input", "{polled}");
        assert!(
            kernel
                .call(&Call::Json(Slot::LoginCancel, String::new()))
                .is_ok()
        );
        assert!(
            kernel
                .call(&Call::Json(Slot::LoginPoll, String::new()))
                .is_err()
        );

        let (_, text) = run(&mut state, &mut kernel, "/logout");
        assert_eq!(text, "No Metask sign-in was stored.");
        let (kind, text) = run(&mut state, &mut kernel, "/teamwork status Bad");
        assert_eq!(
            (kind, text.as_str()),
            (CellKind::ResultDanger, "Invalid run id: Bad")
        );
        let (kind, text) = run(&mut state, &mut kernel, "/teamwork status run-nope");
        assert_eq!(kind, CellKind::ResultDanger, "{text}");
        assert!(
            text.starts_with("/teamwork status run-nope: ")
                && text.contains("no teamwork run with this id"),
            "{text}"
        );
        let (kind, text) = run(&mut state, &mut kernel, "/logout no-such-provider");
        assert_eq!(
            (kind, text.as_str()),
            (
                CellKind::ResultDanger,
                "Unknown provider 'no-such-provider'"
            )
        );
    });
}
