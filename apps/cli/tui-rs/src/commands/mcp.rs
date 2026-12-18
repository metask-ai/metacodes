use super::Command;
use super::DuringReply;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;

pub const COMMAND: Command = Command {
    name: "mcp",
    description: "List MCP servers, or connect new and failed ones: /mcp reconnect [server]",
    takes_args: true,
    run,
    during_reply,
};

pub fn parse_reconnect(rest: &str) -> Option<Option<String>> {
    let mut words = rest.split(super::NAME_END).filter(|w| !w.is_empty());
    if words.next()? != "reconnect" {
        return None;
    }
    let name = words.next().map(str::to_string);
    if words.next().is_some() {
        return None;
    }
    Some(name)
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    let root = state.info.cwd.clone();
    if args.is_empty() {
        state.mcp.acknowledge();
        let request = serde_json::json!({ "workspace_root": root }).to_string();
        return vec![reports::ask(Purpose::Mcp, Slot::McpConfiguration, request)];
    }
    match parse_reconnect(args) {
        Some(server) => {
            let mut request = serde_json::json!({ "workspace_root": root, "cwd": root });
            if let Some(name) = &server {
                request["server"] = serde_json::Value::String(name.clone());
            }
            vec![reports::ask(
                Purpose::McpReconnect(server),
                Slot::McpConnect,
                request.to_string(),
            )]
        }
        None => {
            state.push_result("usage: /mcp [reconnect [<server>]]");
            vec![Effect::Redraw]
        }
    }
}

fn during_reply(args: &str) -> DuringReply {
    if parse_reconnect(args).is_some() {
        DuringReply::NextTurn
    } else {
        DuringReply::Now
    }
}
