#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use metacodes_tui::app::Effect;
use metacodes_tui::app::UiState;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::transcript::CellKind;

fn run(state: &mut UiState, kernel: &mut RealKernel, line: &str) -> (CellKind, String) {
    let mut effects = metacodes_tui::commands::dispatch(state, line).expect("a command");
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
        let extra = sandbox.dir.path().canonicalize().unwrap().join("extra");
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

        let (_, text) = run(&mut state, &mut kernel, "/mode acceptEdits");
        assert_eq!(text, "permission mode → acceptEdits");
        let (_, text) = run(&mut state, &mut kernel, "/mode");
        assert_eq!(text, "permission mode: acceptEdits");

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

        let (_, text) = run(&mut state, &mut kernel, "/kg");
        assert!(text.starts_with("KG unavailable: "), "{text}");
    });
}
