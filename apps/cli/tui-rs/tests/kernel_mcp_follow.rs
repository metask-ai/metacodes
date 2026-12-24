#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::real::RealKernel;

const SERVER: &str = r#"#!/bin/sh
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
  case "$line" in
    *'"initialize"'*) sleep 1; printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"late","version":"1"}}}\n' "$id" ;;
    *'"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"ping_late_7q","description":"answers pong","inputSchema":{"type":"object","properties":{}}}]}}\n' "$id" ;;
    *) if [ -n "$id" ]; then printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"; fi ;;
  esac
done
"#;

#[test]
fn a_server_added_to_the_configuration_between_replies_reaches_the_next_reply() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("first".into()),
            Step::Text("second".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        cfg.permission_mode = "bypassPermissions".into();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        kernel.run_input("hello").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        assert!(!provider.bodies()[0].to_string().contains("ping_late_7q"));
        let script = sandbox.dir.path().join("late-server.sh");
        std::fs::write(&script, SERVER).unwrap();
        let (command, args) = kernel_support::sh_command(&[script.display().to_string()]);
        let config = serde_json::json!({"mcpServers": {"late": {
            "command": command,
            "args": args,
        }}});
        std::fs::write(sandbox.state.join("config.json"), config.to_string()).unwrap();
        kernel.run_input("again").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let waits: Vec<bool> = inbox
            .seen
            .iter()
            .filter_map(|m| match m {
                KernelMsg::McpWait(on) => Some(*on),
                _ => None,
            })
            .collect();
        assert_eq!(
            waits,
            vec![true, false],
            "the spinner said what it waited for"
        );
        let second = provider.bodies()[1].to_string();
        assert!(second.contains("ping_late_7q"), "{second}");
    });
}
