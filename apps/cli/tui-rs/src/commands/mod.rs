mod clear;
mod cost;
mod exit;

use crate::app::Effect;
use crate::app::UiState;
use crate::transcript::CellKind;

pub struct Command {
    pub name: &'static str,
    pub description: &'static str,
    pub takes_args: bool,
    pub run: fn(&mut UiState, &str) -> Vec<Effect>,
}

pub const REGISTRY: &[Command] = &[clear::COMMAND, cost::COMMAND, exit::COMMAND];

pub fn find(name: &str) -> Option<&'static Command> {
    REGISTRY.iter().find(|c| c.name == name)
}

pub fn dispatch(state: &mut UiState, line: &str) -> Option<Vec<Effect>> {
    let trimmed = line.trim();
    if trimmed == "exit" {
        return Some(run(state, trimmed, exit::COMMAND.run, ""));
    }
    let rest = trimmed.strip_prefix('/')?;
    if rest.is_empty() {
        return None;
    }
    let (verb, args) = match rest.split_once(char::is_whitespace) {
        Some((v, a)) => (v, a.trim()),
        None => (rest, ""),
    };
    let Some(command) = find(verb) else {
        state
            .transcript
            .push(CellKind::Assistant, &format!("Unknown command: /{verb}"));
        state.transcript.scroll_to_bottom();
        return Some(vec![Effect::Redraw]);
    };
    if !command.takes_args && !args.is_empty() {
        state.echo_user(trimmed);
        state.push_result(&format!("/{verb} takes no arguments"));
        return Some(vec![Effect::Redraw]);
    }
    Some(run(state, trimmed, command.run, args))
}

fn run(
    state: &mut UiState,
    line: &str,
    handler: fn(&mut UiState, &str) -> Vec<Effect>,
    args: &str,
) -> Vec<Effect> {
    state.echo_user(line);
    handler(state, args)
}
