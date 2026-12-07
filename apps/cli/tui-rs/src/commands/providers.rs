use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::KG_PENDING;
use crate::app::reports::Purpose;
use crate::kernel::Slot;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "providers",
    description: "List routes; refresh, enable, disable, or remove one",
    takes_args: true,
    run,
};

const SLUG_MAX: usize = 64;

pub const USAGE: &str = "usage: /providers [refresh | enable <id> | disable <id> | remove <id>]";

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args.is_empty() {
        return vec![reports::ask(Purpose::Providers, Slot::Offers, "{}".into())];
    }
    if args == "refresh" {
        state.providers_refresh = true;
        return vec![
            Effect::RefreshOpenRouter(crate::app::openrouter::Trigger::Providers),
            Effect::RefreshOffers,
        ];
    }
    let mut parts = args.split_whitespace();
    let verb = parts.next().unwrap_or("");
    let Some(target) = parts.next() else {
        return say(state, CellKind::CommandResult, USAGE);
    };
    if !matches!(verb, "enable" | "disable" | "remove") {
        return say(state, CellKind::CommandResult, USAGE);
    }
    let valid = target
        .bytes()
        .next()
        .is_some_and(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        && target.len() <= SLUG_MAX
        && target.bytes().all(|b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_' || b == b'.'
        });
    if !valid {
        return say(
            state,
            CellKind::ResultDanger,
            &format!("invalid provider id '{target}'"),
        );
    }
    if verb == "remove" {
        return vec![reports::ask(
            Purpose::ProviderRemoveRevision(target.to_string()),
            Slot::Providers,
            String::new(),
        )];
    }
    say(
        state,
        CellKind::CommandResult,
        &format!("/providers {verb} {KG_PENDING}"),
    )
}

pub const NOT_SIGNED_IN: &str =
    "No provider catalog to refresh: Metask is not signed in (/login metask).";

pub fn refreshed(state: &mut UiState, listed: Result<String, String>) -> Vec<Effect> {
    let json = match listed {
        Ok(json) => json,
        Err(err) => {
            return say(
                state,
                CellKind::ResultDanger,
                &format!("catalog refresh failed: {err}"),
            );
        }
    };
    let v: serde_json::Value = serde_json::from_str(&json).unwrap_or_default();
    let refresh = &v["refresh"];
    match refresh["outcome"].as_str() {
        Some("listed") => say(
            state,
            CellKind::CommandResult,
            "Refreshed 1 provider catalog(s).",
        ),
        Some("failed") => {
            let why = refresh["reason"].as_str().unwrap_or("failed");
            say(
                state,
                CellKind::ResultWarn,
                &format!(
                    "one or more catalogs did not refresh ({why}); the previous catalog is still in use"
                ),
            )
        }
        _ => say(state, CellKind::CommandResult, NOT_SIGNED_IN),
    }
}
