use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "edit",
    description: "Edit one of your messages and rerun from it",
    takes_args: true,
    run,
    during_reply: super::now_without_args,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    use crate::app::calls;
    if args.is_empty() {
        return vec![Effect::Kernel(calls::Ask::EditList)];
    }
    match calls::parse_edit(args) {
        Ok((position, text, label)) => vec![Effect::Kernel(calls::Ask::Edit {
            position,
            text,
            label,
        })],
        Err(name) => {
            state.transcript.push(
                crate::transcript::CellKind::ResultWarn,
                calls::edit_refusal(name),
            );
            vec![Effect::Redraw]
        }
    }
}
