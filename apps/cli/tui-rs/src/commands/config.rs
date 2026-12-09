use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "config",
    description: "Same as /status; /config path prints the config file's path",
    takes_args: true,
    run,
    during_reply: super::now,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    let text = match args {
        "path" => match &state.state_root {
            Some(root) => root.join("config.json").display().to_string(),
            None => "No state root: HOME is not set.".to_string(),
        },
        "" | "show" => return vec![super::status::request()],
        _ => "Usage: /config [show|path]".to_string(),
    };
    state.push_result(&text);
    vec![Effect::Redraw]
}
