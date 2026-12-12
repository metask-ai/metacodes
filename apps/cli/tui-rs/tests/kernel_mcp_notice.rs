#![cfg(feature = "kernel")]

mod kernel_support;

use std::time::Duration;
use std::time::Instant;

use kernel_support::MockProvider;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::app::calls;
use metacodes_tui::app::dispatch;
use metacodes_tui::app::mcp::MCP_POLL;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::view::footer_line;

fn tick(state: &mut UiState, kernel: &mut RealKernel) -> String {
    state.clock += MCP_POLL;
    let now = state.clock;
    for effect in dispatch(state, Event::Tick, now) {
        if let Effect::Kernel(ask) = effect {
            let reply = calls::perform(kernel, ask);
            dispatch(state, reply, now);
        }
    }
    let raw = footer_line(state).to_string();
    raw.split("  ").next().unwrap_or(&raw).to_string()
}

#[test]
fn a_server_that_fails_to_start_is_named_in_the_footer_without_a_turn() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(Vec::new());
        let config = serde_json::json!({"mcpServers": {
            "broken": {"command": "/bin/sh", "args": ["-c", "exit 3"]},
            "gone": {"command": "/bin/sh", "args": ["-c", "exit 4"]},
        }});
        std::fs::write(sandbox.state.join("config.json"), config.to_string()).unwrap();
        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        let mut state = UiState::new(kernel.session_info(), 100, 24);
        let deadline = Instant::now() + Duration::from_secs(60);
        let mut footer = tick(&mut state, &mut kernel);
        while !footer.contains("failed") {
            assert!(Instant::now() < deadline, "{footer}");
            assert!(
                footer.ends_with(" · connecting to MCP servers (0/2)")
                    || footer.ends_with(" · connecting to MCP servers (1/2)")
                    || footer == " ? for shortcuts",
                "{footer}"
            );
            std::thread::sleep(Duration::from_millis(50));
            footer = tick(&mut state, &mut kernel);
        }
        assert_eq!(footer, " ? for shortcuts · 2 MCP servers failed · /mcp");
        assert!(provider.bodies().is_empty());
    });
}
