use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::pricing;

pub const COMMAND: Command = Command {
    name: "cost",
    description: "Show token usage and cost",
    takes_args: false,
    run,
    during_reply: super::now,
};

pub fn session_cost(state: &UiState) -> f64 {
    let u = state.usage;
    let rates = pricing::effective_rates(&state.model_prices, &state.info.model);
    pricing::compute_cost(
        rates,
        u.input_tokens,
        u.output_tokens,
        u.cache_read_input_tokens,
        u.cache_creation_input_tokens,
    )
}

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    let u = state.usage;
    let text = format!(
        "Total cost:  ${:.4}\nUsage:       {} input, {} output, {} cache read, {} cache write\nModel:       {}",
        session_cost(state),
        u.input_tokens,
        u.output_tokens,
        u.cache_read_input_tokens,
        u.cache_creation_input_tokens,
        state.info.model,
    );
    state.push_result(&text);
    vec![Effect::Redraw]
}
