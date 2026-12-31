use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::calls::Ask;
use crate::app::model_picker;
use crate::app::model_picker::Offer;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "model",
    description: "Choose the model",
    takes_args: true,
    run,
    during_reply: super::next_turn,
};

pub const HELP: &str = "usage:
  /model                 choose in the picker (Ctrl+O)
  /model <filter>        open the picker on the models matching <filter>
  /model use <model>     switch to a model id, provider/model, offer id, or
                         tier (low, mid, high)
  /model <model-id>      switch when the id names one model, else filter";

pub const USAGE: &str = "usage: /model use <model-id>";

const SAMPLES: usize = 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Form {
    Verb,
    Bare,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Within {
    RouteProvider,
    Catalog,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Selector {
    pub text: String,
    pub form: Form,
    pub within: Within,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RouteChannel {
    pub provider: String,
    pub channel: String,
}

impl Selector {
    pub fn request(&self, route: Option<&RouteChannel>) -> String {
        let provider = match self.within {
            Within::RouteProvider => route.map(|on| on.provider.as_str()),
            Within::Catalog => None,
        };
        serde_json::json!({ "input": self.text, "provider": provider }).to_string()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Query<'a> {
    Pick(&'a str),
    Help,
    Use { selector: &'a str, form: Form },
}

fn after_word<'a>(args: &'a str, word: &str) -> Option<&'a str> {
    let rest = args.strip_prefix(word)?;
    if rest.is_empty() {
        return Some("");
    }
    rest.starts_with(super::NAME_END)
        .then(|| super::trim_line(rest))
}

fn starts_with_ignore_case(text: &str, prefix: &str) -> bool {
    text.len() >= prefix.len()
        && text.as_bytes()[..prefix.len()].eq_ignore_ascii_case(prefix.as_bytes())
}

pub fn reads_as_model_id(word: &str) -> bool {
    if word.is_empty() || word.contains(super::NAME_END) {
        return false;
    }
    ["claude-", "gpt", "o1", "o3", "gemini"]
        .iter()
        .any(|prefix| starts_with_ignore_case(word, prefix))
        || word.contains('-')
}

pub fn parse(args: &str) -> Query<'_> {
    let args = super::trim_line(args);
    if matches!(args, "help" | "--help" | "-h") {
        return Query::Help;
    }
    if let Some(selector) = after_word(args, "use").or_else(|| after_word(args, "select")) {
        return Query::Use {
            selector,
            form: Form::Verb,
        };
    }
    if reads_as_model_id(args) {
        return Query::Use {
            selector: args,
            form: Form::Bare,
        };
    }
    Query::Pick(args)
}

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn pick(state: &mut UiState, filter: &str) -> Vec<Effect> {
    let fx = crate::app::open_picker(state, filter);
    if let Some(picker) = &mut state.picker {
        picker.receipt_on_cancel = true;
    }
    fx
}

fn ask(text: &str, form: Form, within: Within) -> Vec<Effect> {
    vec![Effect::Kernel(Ask::UseModel {
        selector: Selector {
            text: text.to_string(),
            form,
            within,
        },
        route: None,
    })]
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    match parse(args) {
        Query::Pick(filter) => pick(state, filter),
        Query::Help => say(state, CellKind::CommandResult, HELP),
        Query::Use { selector: "", .. } => say(state, CellKind::CommandResult, USAGE),
        Query::Use { selector, form } => ask(selector, form, Within::RouteProvider),
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Resolution {
    pub tier: Option<String>,
    pub model: Option<String>,
    pub matches: Vec<Offer>,
}

impl Resolution {
    pub fn parse(json: &str) -> Self {
        let v: serde_json::Value = serde_json::from_str(json).unwrap_or_default();
        let text = |key: &str| {
            v[key]
                .as_str()
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        };
        Resolution {
            tier: text("tier"),
            model: text("model"),
            matches: model_picker::parse_offers(&v["matches"].to_string()),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    Switch(Box<Offer>),
    Ambiguous(Vec<Offer>),
    TierUnset(String),
    TierUnlisted { tier: String, model: String },
    Wider,
    Unknown,
}

pub fn outcome(resolution: Resolution, within: Within, on: Option<&RouteChannel>) -> Outcome {
    let Resolution {
        tier,
        model,
        mut matches,
    } = resolution;
    match matches.len() {
        1 => return Outcome::Switch(Box::new(matches.remove(0))),
        0 => {}
        _ => {
            let mut beside = matches.iter().filter(|offer| {
                on.is_some_and(|on| offer.provider == on.provider && offer.channel == on.channel)
            });
            let only = match (beside.next(), beside.next()) {
                (Some(only), None) => Some(only.clone()),
                _ => None,
            };
            return match only {
                Some(offer) => Outcome::Switch(Box::new(offer)),
                None => Outcome::Ambiguous(matches),
            };
        }
    }
    match (tier, model, within) {
        (Some(tier), Some(model), _) => Outcome::TierUnlisted { tier, model },
        (Some(tier), None, _) => Outcome::TierUnset(tier),
        (None, _, Within::RouteProvider) => Outcome::Wider,
        (None, _, Within::Catalog) => Outcome::Unknown,
    }
}

fn commit(state: &UiState, offer: &Offer) -> Vec<Effect> {
    let controls = state
        .remembered_effort_for_offer(offer)
        .map(|effort| vec![("reasoning_effort".to_string(), effort)])
        .unwrap_or_default();
    let effort_label = model_picker::effort_label_for_controls(offer, &controls);
    vec![Effect::SelectOffer(model_picker::Commit {
        offer_id: offer.offer_id.clone(),
        revision: offer.revision,
        display_name: offer.display_name.clone(),
        controls,
        effort_label,
        scope: model_picker::Scope::Session,
    })]
}

fn ambiguous(text: &str, found: &[Offer]) -> String {
    let mut lines = vec![format!(
        "'{text}' matches {} routes; name one with /model use <offer-id> or pick it in /model:",
        found.len()
    )];
    for offer in found.iter().take(SAMPLES) {
        lines.push(format!(
            "  {}/{} [{}] {}",
            offer.provider, offer.channel, offer.protocol, offer.offer_id
        ));
    }
    if found.len() > SAMPLES {
        lines.push(format!("  … and {} more", found.len() - SAMPLES));
    }
    lines.join("\n")
}

pub fn resolved(
    state: &mut UiState,
    selector: Selector,
    on: Option<&RouteChannel>,
    reply: Result<String, String>,
) -> Vec<Effect> {
    let Selector { text, form, within } = selector;
    let found = match (reply, within) {
        (Ok(json), _) => outcome(Resolution::parse(&json), within, on),
        (Err(_), Within::RouteProvider) => Outcome::Wider,
        (Err(err), Within::Catalog) => {
            return match form {
                Form::Bare => pick(state, &text),
                Form::Verb => say(
                    state,
                    CellKind::ResultDanger,
                    &format!("'{text}' did not resolve: {err}; the route is unchanged."),
                ),
            };
        }
    };
    match (found, form) {
        (Outcome::Switch(offer), _) => {
            crate::app::retired_model::cancel_pending(state);
            commit(state, &offer)
        }
        (Outcome::Wider, _) => ask(&text, form, Within::Catalog),
        (_, Form::Bare) => pick(state, &text),
        (Outcome::Ambiguous(found), Form::Verb) => {
            say(state, CellKind::CommandResult, &ambiguous(&text, &found))
        }
        (Outcome::TierUnset(tier), Form::Verb) => say(
            state,
            CellKind::ResultDanger,
            &format!(
                "No model is set for the {tier} tier of this provider (model_tiers in config.json); the route is unchanged."
            ),
        ),
        (Outcome::TierUnlisted { tier, model }, Form::Verb) => say(
            state,
            CellKind::ResultDanger,
            &format!(
                "The {tier} tier names {model}, which this provider does not list; the route is unchanged."
            ),
        ),
        (Outcome::Unknown, Form::Verb) => say(
            state,
            CellKind::ResultDanger,
            &format!(
                "No model matches '{text}'; the route is unchanged. /model lists the models to choose from."
            ),
        ),
    }
}
