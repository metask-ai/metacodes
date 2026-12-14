use super::Command;
use super::DuringReply;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::model_picker;
use crate::app::model_picker::Offer;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::app::reports::Styled;
use crate::kernel::Slot;
use crate::route::config_store;
use crate::route::config_store::Alias;
use crate::transcript::CellKind;
use crate::view::theme;

pub const COMMAND: Command = Command {
    name: "alias",
    description: "Name a route: pin, float, use, or remove",
    takes_args: true,
    run,
    during_reply,
};

pub const HELP: &str = "usage:
  /alias                      list local aliases
  /alias pin <name>           pin <name> to the route this session is on
  /alias float <name> <model> re-resolve <name> on every catalog refresh
  /alias remove <name>
  /alias use <name>

A pinned alias keeps meaning the same route across catalog refreshes and
reports an error when that route is gone, rather than resolving to a
neighbour. A floating alias re-resolves, and records what it landed on. A
floating selector that matches several routes is an error, not a guess.";

pub const NO_OFFER: &str =
    "This session has no selected offer yet. Choose one with Ctrl+O, then pin it.";

const SAMPLES: usize = 4;

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn danger(state: &mut UiState, text: &str) -> Vec<Effect> {
    say(state, CellKind::ResultDanger, text)
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args == "help" || args == "--help" {
        return say(state, CellKind::CommandResult, HELP);
    }
    let Some(root) = state.state_root.clone() else {
        return danger(state, "alias store unavailable: NoStateRoot");
    };
    if args.is_empty() {
        return vec![reports::ask(Purpose::AliasList, Slot::Offers, "{}".into())];
    }
    let mut parts = args.split(' ').filter(|p| !p.is_empty());
    let verb = parts.next().unwrap_or("");
    let name = parts.next();
    match verb {
        "pin" => {
            let Some(name) = name else {
                return say(state, CellKind::CommandResult, "usage: /alias pin <name>");
            };
            let Some(offer) = state.current_offer.clone() else {
                return say(state, CellKind::CommandResult, NO_OFFER);
            };
            if name.len() > config_store::ALIAS_NAME_MAX {
                return danger(state, "alias name too long");
            }
            let alias = Alias {
                name: name.to_string(),
                policy: "pinned".into(),
                offer_id: Some(offer.offer_id.clone()),
                offer_revision: Some(offer.revision),
                selector: None,
            };
            match config_store::set_alias(&root, &alias) {
                Ok(_) => say(
                    state,
                    CellKind::CommandResult,
                    &format!(
                        "Pinned '{name}' to {}/{} {}",
                        offer.provider, offer.channel, offer.model
                    ),
                ),
                Err(e) => danger(state, &format!("could not save the alias: {e}")),
            }
        }
        "float" => {
            let (Some(name), Some(selector)) = (name, parts.next()) else {
                return say(
                    state,
                    CellKind::CommandResult,
                    "usage: /alias float <name> <model>",
                );
            };
            if name.len() > config_store::ALIAS_NAME_MAX {
                return danger(state, "alias name too long");
            }
            if selector.len() > config_store::SELECTOR_MAX {
                return danger(state, "selector too long");
            }
            let alias = Alias {
                name: name.to_string(),
                policy: "floating".into(),
                offer_id: None,
                offer_revision: None,
                selector: Some(selector.to_string()),
            };
            match config_store::set_alias(&root, &alias) {
                Ok(_) => say(
                    state,
                    CellKind::CommandResult,
                    &format!("'{name}' now floats to '{selector}'."),
                ),
                Err(e) => danger(state, &format!("could not save the alias: {e}")),
            }
        }
        "remove" => {
            let Some(name) = name else {
                return say(
                    state,
                    CellKind::CommandResult,
                    "usage: /alias remove <name>",
                );
            };
            match config_store::remove_alias(&root, name) {
                Ok(_) => say(
                    state,
                    CellKind::CommandResult,
                    &format!("Removed '{name}'."),
                ),
                Err(e) => danger(state, &format!("could not remove '{name}': {e}")),
            }
        }
        "use" => {
            let Some(name) = name else {
                return say(state, CellKind::CommandResult, "usage: /alias use <name>");
            };
            vec![reports::ask(
                Purpose::AliasUse(name.to_string()),
                Slot::Offers,
                "{}".into(),
            )]
        }
        _ => say(state, CellKind::CommandResult, HELP),
    }
}

pub enum Resolved<'a> {
    Offer(&'a Offer),
    Failed(&'static str, Vec<&'a Offer>),
}

fn matches(offer: &Offer, selector: &str) -> bool {
    offer.model == selector || offer.canonical.as_deref() == Some(selector)
}

pub fn resolve<'a>(alias: &Alias, offers: &'a [Offer]) -> Resolved<'a> {
    if alias.policy == "pinned" {
        let Some(id) = &alias.offer_id else {
            return Resolved::Failed("MalformedAlias", Vec::new());
        };
        return match offers.iter().find(|o| &o.offer_id == id) {
            Some(offer) => Resolved::Offer(offer),
            None => Resolved::Failed("PinnedOfferUnavailable", Vec::new()),
        };
    }
    let Some(selector) = &alias.selector else {
        return Resolved::Failed("MalformedAlias", Vec::new());
    };
    let found: Vec<&Offer> = offers.iter().filter(|o| matches(o, selector)).collect();
    match found.len() {
        0 => Resolved::Failed("NoMatchingOffer", found),
        1 => Resolved::Offer(found[0]),
        _ => Resolved::Failed("AmbiguousSelector", found),
    }
}

fn store(state: &UiState) -> Result<Vec<Alias>, String> {
    match &state.state_root {
        Some(root) => config_store::aliases(root),
        None => Err("NoStateRoot".into()),
    }
}

pub fn listed(state: &mut UiState, offers: Result<String, String>) -> Vec<Effect> {
    let aliases = match store(state) {
        Ok(a) => a,
        Err(e) => return danger(state, &format!("could not read the alias store: {e}")),
    };
    if aliases.is_empty() {
        return say(
            state,
            CellKind::CommandResult,
            "No aliases. `/alias pin <name>` names the route you are on.",
        );
    }
    let offers = offers.ok().map(|json| model_picker::parse_offers(&json));
    let mut out = Styled::default();
    for alias in &aliases {
        let mut text = format!("  {} [{}]", alias.name, alias.policy);
        if let Some(selector) = &alias.selector {
            text.push_str(&format!(" -> {selector}"));
        }
        let mut parts = Vec::new();
        if let Some(offers) = &offers {
            match resolve(alias, offers) {
                Resolved::Offer(o) => {
                    text.push_str(&format!("  = {}/{} {}", o.provider, o.channel, o.model));
                }
                Resolved::Failed(why, _) => {
                    parts.push((format!("  ({why})"), theme::warn()));
                }
            }
        }
        parts.insert(0, (text, ratatui::style::Style::default()));
        out.line(parts);
    }
    out.push(state)
}

pub fn used(state: &mut UiState, name: &str, offers: Result<String, String>) -> Vec<Effect> {
    let aliases = match store(state) {
        Ok(a) => a,
        Err(e) => return danger(state, &format!("'{name}' did not resolve: {e}")),
    };
    let Some(alias) = aliases.iter().find(|a| a.name == name) else {
        return say(
            state,
            CellKind::CommandResult,
            &format!("No alias named '{name}'."),
        );
    };
    let offers = match offers {
        Ok(json) => model_picker::parse_offers(&json),
        Err(e) => return danger(state, &format!("'{name}' did not resolve: {e}")),
    };
    match resolve(alias, &offers) {
        Resolved::Offer(offer) => {
            let controls = state
                .remembered_effort_for_offer(offer)
                .map(|effort| vec![("reasoning_effort".to_string(), effort)])
                .unwrap_or_default();
            let effort_label = model_picker::effort_label_for_controls(offer, &controls);
            vec![Effect::SelectOffer(model_picker::Commit {
                offer_id: offer.offer_id.clone(),
                revision: offer.revision,
                display_name: offer.model.clone(),
                controls,
                effort_label,
                scope: model_picker::Scope::Session,
                via: Some(name.to_string()),
            })]
        }
        Resolved::Failed(why, found) => {
            let mut fx = danger(state, &format!("'{name}' did not resolve: {why}"));
            if why == "AmbiguousSelector" && found.len() > 1 {
                let mut lines = vec![format!(
                    "'{name}' matches {} routes; pin one instead:",
                    found.len()
                )];
                for o in found.iter().take(SAMPLES) {
                    lines.push(format!(
                        "  {}/{} [{}] {}",
                        o.provider, o.channel, o.protocol, o.offer_id
                    ));
                }
                if found.len() > SAMPLES {
                    lines.push(format!("  … and {} more", found.len() - SAMPLES));
                }
                fx = say(state, CellKind::CommandResult, &lines.join("\n"));
            }
            fx
        }
    }
}

fn during_reply(args: &str) -> DuringReply {
    if args.split(' ').find(|p| !p.is_empty()) == Some("use") {
        DuringReply::NextTurn
    } else {
        DuringReply::Now
    }
}
