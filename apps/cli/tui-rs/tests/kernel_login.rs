#![cfg(feature = "kernel")]

mod kernel_support;

use std::time::Duration;
use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::app::login::Stage;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::real::RealKernel;

fn pump(state: &mut UiState, kernel: &mut RealKernel, mut effects: Vec<Effect>) {
    while let Some(effect) = effects.pop() {
        if let Effect::Kernel(ask) = effect {
            let event = metacodes_tui::app::calls::perform(kernel, ask);
            let now = state.clock;
            effects.extend(metacodes_tui::app::dispatch(state, event, now));
        }
    }
}

fn event(state: &mut UiState, kernel: &mut RealKernel, event: Event) {
    let now = state.clock;
    let effects = metacodes_tui::app::dispatch(state, event, now);
    pump(state, kernel, effects);
}

fn key(state: &mut UiState, kernel: &mut RealKernel, code: KeyCode) {
    event(
        state,
        kernel,
        Event::Key(KeyEvent::new(code, KeyModifiers::NONE)),
    );
}

fn stage(state: &UiState) -> Option<Stage> {
    state.login_dialog.as_ref().map(|l| l.stage)
}

fn screen(state: &UiState) -> String {
    use ratatui::Terminal;
    use ratatui::backend::TestBackend;
    let mut term = Terminal::new(TestBackend::new(state.width, state.height)).unwrap();
    term.draw(|f| metacodes_tui::view::render(state, f))
        .unwrap();
    let buf = term.backend().buffer().clone();
    (0..state.height)
        .map(|y| {
            (0..state.width)
                .map(|x| buf[(x, y)].symbol().to_string())
                .collect::<String>()
                .trim_end()
                .to_string()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn wait_closed(state: &mut UiState, kernel: &mut RealKernel) {
    let deadline = Instant::now() + kernel_support::TIMEOUT;
    while state
        .login_dialog
        .as_ref()
        .is_some_and(|d| d.stage == Stage::SigningIn)
    {
        assert!(Instant::now() < deadline, "{}", screen(state));
        std::thread::sleep(Duration::from_millis(20));
        state.clock += Duration::from_millis(200);
        event(state, kernel, Event::Tick);
    }
}

fn login_and_paste(state: &mut UiState, kernel: &mut RealKernel, key_text: &str) {
    let effects = metacodes_tui::commands::dispatch(state, "/login relay").expect("a command");
    pump(state, kernel, effects);
    assert_eq!(stage(state), Some(Stage::KeyEntry), "{}", screen(state));
    let rows = screen(state);
    assert!(!rows.contains("Which plan"), "{rows}");
    assert!(
        rows.contains("  Key: (paste it; it is not shown)"),
        "{rows}"
    );
    event(state, kernel, Event::Paste(key_text.into()));
    key(state, kernel, KeyCode::Enter);
    wait_closed(state, kernel);
}

fn stored(sandbox: &kernel_support::Sandbox) -> serde_json::Value {
    let path = sandbox.state.join("keys").join("relay.json");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "{}", path.display());
    }
    serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap()
}

#[test]
fn custom_provider_login_skips_method_choice_and_stores_the_pasted_key_or_none() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let models = r#"{"data":[{"id":"relay-pro","type":"model"}],"has_more":false}"#;
        let provider =
            MockProvider::start(vec![Step::Json(models.into()), Step::Json(models.into())]);
        let config = serde_json::json!({"custom_providers": {"relay": {
            "display_name": "House relay",
            "env_aliases": [{"name": "RELAY_API_KEY", "kind": "api_key", "canonical": true}],
            "channels": [{"id": "primary", "base_url": provider.origin(), "protocol": {"wire": "anthropic_messages"}}],
            "models": [{"request_model_id": "relay-pro"}]
        }}});
        std::fs::write(sandbox.state.join("config.json"), config.to_string()).unwrap();
        let (sink, _inbox) = kernel_support::channel_sink();
        let cfg = kernel_support::config(&sandbox, &provider);
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        let mut state = UiState::new(kernel.session_info(), 100, 30);
        state.state_root = kernel.state_root();

        login_and_paste(&mut state, &mut kernel, "sk-relay-7731");
        let rows = screen(&state);
        assert!(state.login_dialog.is_none(), "{rows}");
        assert!(
            rows.contains("  ⎿  Stored the key for House relay · /model to choose a model"),
            "{rows}"
        );
        assert!(!rows.contains("sk-relay-7731"), "{rows}");
        let document = stored(&sandbox);
        assert_eq!(document["kind"], "api_key", "{document}");
        assert_eq!(document["key"], "sk-relay-7731", "{document}");
        assert!(document.get("page").is_none(), "{document}");
        let config_text = std::fs::read_to_string(sandbox.state.join("config.json")).unwrap();
        assert!(!config_text.contains("sk-relay-7731"), "{config_text}");

        login_and_paste(&mut state, &mut kernel, "none");
        assert!(state.login_dialog.is_none(), "{}", screen(&state));
        let document = stored(&sandbox);
        assert_eq!(document["key"], "none", "{document}");
        assert!(document.get("page").is_none(), "{document}");

        let checks: Vec<(String, Option<String>)> = provider
            .seen()
            .iter()
            .map(|h| {
                (
                    h.path.clone(),
                    h.header("authorization").map(str::to_string),
                )
            })
            .collect();
        assert_eq!(
            checks,
            vec![
                (
                    "/v1/models?limit=1000".to_string(),
                    Some("Bearer sk-relay-7731".to_string())
                ),
                (
                    "/v1/models?limit=1000".to_string(),
                    Some("Bearer none".to_string())
                ),
            ]
        );
    });
}
