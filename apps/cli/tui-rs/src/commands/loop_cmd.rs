use super::Command;
use super::DuringReply;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::calls::Ask;

pub const COMMAND: Command = Command {
    name: "loop",
    description: "Same as /goal run and /goal stop: on [n], off, status",
    takes_args: true,
    run,
    during_reply,
};

pub const USAGE: &str = "usage: /loop [status|on [max-continuations]|off]";

fn continuations(raw: &str) -> Option<u32> {
    let text = raw.trim_matches([' ', '\t']);
    if text.is_empty() {
        return Some(10);
    }
    match text.parse::<u32>() {
        Ok(0) | Err(_) => None,
        Ok(n) => Some(n),
    }
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    let rest = args.trim_matches([' ', '\t']);
    if rest.is_empty() || rest == "status" {
        return vec![Effect::Kernel(Ask::LoopStatus)];
    }
    if rest == "off" || rest == "stop" {
        state.loop_remaining = None;
        state.push_result("Loop continuation stopped.");
        return vec![Effect::Redraw];
    }
    if (rest == "on" || rest.starts_with("on "))
        && let Some(n) = continuations(&rest[2..])
    {
        return vec![Effect::Kernel(Ask::GoalRun(n))];
    }
    state.push_result(USAGE);
    vec![Effect::Redraw]
}

fn during_reply(args: &str) -> DuringReply {
    let rest = args.trim_matches([' ', '\t']);
    if rest.is_empty() || rest == "status" || rest == "on" || rest.starts_with("on ") {
        DuringReply::AfterReply
    } else {
        DuringReply::Now
    }
}
