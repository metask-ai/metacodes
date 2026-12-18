use metacodes_tui::app::dialog::PermissionDialog;
use metacodes_tui::kernel::event::PermissionRequest;
use metacodes_tui::view::dialog::permission_lines;

#[test]
fn the_permission_dialog_for_an_mcp_tool_names_the_server_and_the_tool() {
    let request: PermissionRequest = serde_json::from_value(serde_json::json!({
        "request_id": "r1",
        "tool_call_id": "t1",
        "tool": { "namespace": "mcp", "name": "ping_7q", "binding": "", "server": "srv" },
        "policy_generation": 1,
        "arguments_json": "{}",
        "responses": ["allow_once", "deny_once"]
    }))
    .expect("a permission request decodes");
    let dialog = PermissionDialog::new(request, false);
    let text: String = permission_lines(&dialog, 80, 24)
        .iter()
        .map(|line| line.spans.iter().map(|span| span.content.as_ref()).collect::<String>())
        .collect::<Vec<_>>()
        .join("\n");
    assert!(text.contains("mcp__srv__ping_7q"), "dialog text was:\n{text}");
}
