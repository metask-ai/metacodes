use super::Command;
use super::DuringReply;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "providers",
    description: "List routes; refresh model lists; remove a provider",
    takes_args: true,
    run,
    during_reply,
};

const SLUG_MAX: usize = 64;

pub const USAGE: &str = "usage: /providers [refresh | remove <id>]";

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
    if verb != "remove" {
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
    vec![reports::ask(
        Purpose::ProviderRemoveRevision(target.to_string()),
        Slot::Providers,
        String::new(),
    )]
}

pub const REFRESHED: &str = "Refreshed Metask's model list; /model shows it.";

pub const NOT_SIGNED_IN: &str =
    "Metask's model list was not refreshed: Metask is not signed in (/login metask).";

pub const NOT_ASKED: &str =
    "Metask's model list was not refreshed: the kernel did not ask Metask for it.";

pub fn not_refreshed_text(reason: &str) -> String {
    format!("Metask's model list did not refresh ({reason}); /providers refresh retries")
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MetaskRefresh {
    Listed,
    Failed(String),
    NotSignedIn,
    NotAsked,
}

impl MetaskRefresh {
    pub fn read(json: &str) -> MetaskRefresh {
        let v: serde_json::Value = serde_json::from_str(json).unwrap_or_default();
        let refresh = &v["refresh"];
        match refresh["outcome"].as_str() {
            Some("listed") => MetaskRefresh::Listed,
            Some("failed") => {
                MetaskRefresh::Failed(refresh["reason"].as_str().unwrap_or("failed").to_string())
            }
            Some("not_signed_in") => MetaskRefresh::NotSignedIn,
            _ => MetaskRefresh::NotAsked,
        }
    }
}

pub fn refreshed(state: &mut UiState, listed: Result<String, String>) -> Vec<Effect> {
    let json = match listed {
        Ok(json) => json,
        Err(err) => {
            return say(state, CellKind::ResultDanger, &not_refreshed_text(&err));
        }
    };
    match MetaskRefresh::read(&json) {
        MetaskRefresh::Listed => say(state, CellKind::CommandResult, REFRESHED),
        MetaskRefresh::Failed(why) => say(state, CellKind::ResultWarn, &not_refreshed_text(&why)),
        MetaskRefresh::NotSignedIn => say(state, CellKind::CommandResult, NOT_SIGNED_IN),
        MetaskRefresh::NotAsked => say(state, CellKind::CommandResult, NOT_ASKED),
    }
}

fn during_reply(args: &str) -> DuringReply {
    if args.split_whitespace().next() == Some("remove") {
        DuringReply::AfterReply
    } else {
        DuringReply::Now
    }
}
