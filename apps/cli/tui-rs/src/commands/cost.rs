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

pub fn session_cost(state: &UiState) -> Option<f64> {
    let u = state.usage;
    let rates = pricing::effective_rates_with_offer(
        &state.model_prices,
        state.current_offer.as_ref(),
        &state.info.model,
    )?;
    Some(pricing::compute_cost(
        rates,
        u.input_tokens,
        u.output_tokens,
        u.cache_read_input_tokens,
        u.cache_creation_input_tokens,
    ))
}

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    let u = state.usage;
    let total = match session_cost(state) {
        Some(cost) => format!("${cost:.4}"),
        None => "unknown (no rate configured; set model_prices in config.json)".to_string(),
    };
    let text = format!(
        "Total cost:  {total}\nUsage:       {} input, {} output, {} cache read, {} cache write\nModel:       {}",
        u.input_tokens,
        u.output_tokens,
        u.cache_read_input_tokens,
        u.cache_creation_input_tokens,
        if state.info.model.is_empty() {
            "not set"
        } else {
            &state.info.model
        },
    );
    state.push_result(&text);
    vec![Effect::Redraw]
}
