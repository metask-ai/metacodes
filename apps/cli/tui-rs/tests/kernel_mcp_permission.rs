#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::kernel::event::PermissionRequest;
use metacodes_tui::kernel::real::RealKernel;
use serde_json::json;

const SERVER: &str = r#"#!/bin/sh
log="$1"
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
  case "$line" in
    *'"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"srv","version":"1"}}}\n' "$id" ;;
    *'"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"ping_7q","description":"answers pong","inputSchema":{"type":"object","properties":{"text":{"type":"string"}}}}]}}\n' "$id" ;;
    *'"tools/call"'*) printf '%s\n' "$line" >> "$log"; printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"pong-7q"}]}}\n' "$id" ;;
    *) if [ -n "$id" ]; then printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"; fi ;;
  esac
done
"#;

const TOOL: &str = "mcp__srv__ping_7q";

fn render(state: &UiState) -> String {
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

fn show(state: &mut UiState, msgs: &[KernelMsg]) {
    for msg in msgs {
        let now = state.clock;
        metacodes_tui::app::dispatch(state, Event::Kernel(msg.clone()), now);
    }
}

fn asked(
    kernel: &mut RealKernel,
    inbox: &mut kernel_support::Inbox,
    state: &mut UiState,
    prompt: &str,
) -> PermissionRequest {
    let from = inbox.seen.len();
    let fx = metacodes_tui::app::submit(state, prompt.to_string());
    assert!(
        fx.iter()
            .any(|e| matches!(e, Effect::RunInput(t) if t == prompt)),
        "{fx:?}"
    );
    metacodes_tui::app::calls::prepare_turn(state, kernel);
    kernel.run_input(prompt).expect("run");
    let msg = inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)));
    let KernelMsg::UiRequest(UiRequest::Permission(request)) = msg else {
        panic!("expected a permission request, saw {:#?}", inbox.seen);
    };
    assert_eq!(request.tool.namespace, "mcp");
    assert_eq!(request.tool.name, "ping_7q");
    show(state, &inbox.seen[from..]);
    let rows = render(state);
    assert!(rows.contains("╭─ Permission required"), "{rows}");
    assert!(rows.contains("│ {\"text\":\"hi\"}"), "{rows}");
    *request
}

fn answer(kernel: &mut RealKernel, request: &PermissionRequest, choice: PermissionChoice) {
    kernel.answer(UiResponse::Permission {
        choice,
        request_id: request.request_id.clone(),
        policy_generation: request.policy_generation,
        rule_id: None,
    });
}

fn ended(inbox: &mut kernel_support::Inbox) -> RunOutcome {
    let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_))) else {
        unreachable!()
    };
    end.outcome
}

#[test]
fn mcp_namespaced_tool_call_prompts_denies_allows_and_renders_card() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let script = sandbox.dir.path().join("srv.sh");
        let log = sandbox.dir.path().join("calls.log");
        std::fs::write(&script, SERVER).unwrap();
        let (command, args) =
            kernel_support::sh_command(&[script.display().to_string(), log.display().to_string()]);
        let config = json!({"mcpServers": {"srv": {
            "command": command,
            "args": args,
        }}});
        std::fs::write(sandbox.state.join("config.json"), config.to_string()).unwrap();
        let provider = MockProvider::start(vec![
            Step::Tool(TOOL.into(), json!({"text": "hi"})),
            Step::Text("not pinged".into()),
            Step::Tool(TOOL.into(), json!({"text": "hi"})),
            Step::Text("pinged".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        let mut state = UiState::new(kernel.session_info(), 100, 40);

        let request = asked(&mut kernel, &mut inbox, &mut state, "ping it");
        let from = inbox.seen.len();
        answer(&mut kernel, &request, PermissionChoice::DenyOnce);
        assert_eq!(
            ended(&mut inbox),
            RunOutcome::Completed,
            "{:#?}",
            inbox.seen
        );
        show(&mut state, &inbox.seen[from..]);
        assert!(!log.exists(), "a denied call reached the server");
        assert!(inbox.seen.iter().any(|m| matches!(
            m,
            KernelMsg::Event(CoreEvent::ToolResult(r)) if r.name == TOOL && r.is_error
        )));

        let request = asked(&mut kernel, &mut inbox, &mut state, "ping again");
        let from = inbox.seen.len();
        answer(&mut kernel, &request, PermissionChoice::AllowOnce);
        assert_eq!(
            ended(&mut inbox),
            RunOutcome::Completed,
            "{:#?}",
            inbox.seen
        );
        let calls = std::fs::read_to_string(&log).expect("the allowed call reached the server");
        assert_eq!(calls.lines().count(), 1, "{calls}");
        assert!(calls.contains("\"ping_7q\""), "{calls}");
        assert!(inbox.seen[from..].iter().any(|m| matches!(
            m,
            KernelMsg::Event(CoreEvent::ToolResult(r)) if r.name == TOOL && !r.is_error
        )));
        show(&mut state, &inbox.seen[from..]);
        let rows = render(&state);
        let lines: Vec<&str> = rows.lines().collect();
        let at = |want: &str| {
            lines
                .iter()
                .position(|l| *l == want)
                .unwrap_or_else(|| panic!("{want}\n{rows}"))
        };
        let header = format!("⏺ {TOOL}(text: \"hi\")");
        let refused = at(&format!("  ⎿  user declined '{TOOL}' via prompt"));
        let ran = lines
            .iter()
            .rposition(|l| *l == header)
            .unwrap_or_else(|| panic!("{rows}"));
        assert_eq!(at(&header) + 1, refused, "{rows}");
        assert_eq!(lines[ran + 1], "  ⎿  pong-7q", "{rows}");
        assert!(at("❯ ping again") < ran, "{rows}");
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 4);
        assert!(bodies[3].to_string().contains("pong-7q"), "{}", bodies[3]);
    });
}
