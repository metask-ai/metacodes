use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use serde_json::Value;
use serde_json::json;

use super::Effect;
use super::UiState;
use super::login::MAX_ADDRESS_LEN;
use super::login::parse_providers;
use super::model_picker::Control;
use super::model_picker::Offer;
use super::model_picker::Outcome;
use super::model_picker::Picker;
use super::model_picker::control_from_gateway_reasoning;
use super::model_picker::control_value_label;
use super::model_picker::key_from_event;
use super::next_step::Situation;
use super::next_step::situation;
use super::reports::Purpose;
use super::reports::ask;
use crate::kernel::Slot;
use crate::kernel::StopReason;
use crate::transcript::CellKind;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MetaskArgs {
    pub open_browser: bool,
    pub device_code: bool,
    pub over_ssh: bool,
    pub reauth: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Model {
    pub id: String,
    pub display_name: String,
    pub max_input_tokens: Option<u64>,
    pub control: Option<Control>,
    pub chat_only: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stage {
    ChooseWay,
    SigningIn,
    ChooseModel,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    None,
    Redraw,
    Begin,
    Submit(String),
    Cancel,
    Close,
    CancelAndClose,
    Complete,
}

pub const KEPT_LABELS: [&str; 3] = [
    "Keep this sign-in",
    "Sign in again (another account, or a fresh sign-in)",
    "Sign out",
];

pub const MODEL_UNCHOSEN_LABELS: [&str; 3] = [
    "Choose a model",
    "Sign in again (another account, or a fresh sign-in)",
    "Sign out",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Standing {
    Refused,
    ModelUnchosen,
    SignedIn,
    OnModel(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeptBox {
    pub standing: Standing,
    pub sel: usize,
    pub args: MetaskArgs,
    pub others: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kept {
    ChooseModel,
    Close,
    Keep,
    SignInAgain,
    SignOut,
}

impl KeptBox {
    pub fn labels(&self) -> &[&'static str] {
        if self.standing == Standing::ModelUnchosen {
            &MODEL_UNCHOSEN_LABELS
        } else {
            &KEPT_LABELS
        }
    }

    pub fn shown_labels(&self) -> [&'static str; 3] {
        let first = if self.standing == Standing::ModelUnchosen {
            crate::l10n::metask_kept_choose_model()
        } else {
            crate::l10n::metask_kept_keep()
        };
        [
            first,
            crate::l10n::metask_kept_sign_in_again(),
            crate::l10n::metask_kept_sign_out(),
        ]
    }

    pub fn key(&mut self, key: KeyEvent) -> Option<Option<Kept>> {
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        let unchosen = self.standing == Standing::ModelUnchosen;
        let len = self.labels().len();
        let close = if unchosen { Kept::Close } else { Kept::Keep };
        let pick = |i: usize| match i {
            0 if unchosen => Kept::ChooseModel,
            0 => Kept::Keep,
            1 => Kept::SignInAgain,
            _ => Kept::SignOut,
        };
        match key.code {
            KeyCode::Esc => Some(Some(close)),
            KeyCode::Char('c') if ctrl => Some(Some(close)),
            KeyCode::Up => {
                self.sel = if self.sel == 0 { len - 1 } else { self.sel - 1 };
                Some(None)
            }
            KeyCode::Down => {
                self.sel = (self.sel + 1) % len;
                Some(None)
            }
            KeyCode::Enter => Some(Some(pick(self.sel))),
            KeyCode::Char(c @ '1'..='3') if !ctrl => Some(Some(pick(c as usize - '1' as usize))),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MetaskDialog {
    pub stage: Stage,
    pub way_sel: usize,
    pub open_browser: bool,
    pub device_code: bool,
    pub reauth: bool,
    pub previous_model: Option<String>,
    pub previous_effort: Option<String>,
    pub active: bool,
    pub polling: bool,
    pub completing: bool,
    pub accepts_paste: bool,
    pub address: String,
    pub refusal: String,
    pub transcript: String,
    pub failure: String,
    pub others: String,
    pub models: Vec<Model>,
    pub account: Option<String>,
    pub model_index: usize,
    pub effort: Option<String>,
    pub chosen: bool,
    pub chooser: bool,
    pub picker: Picker,
}

pub fn effort_active(effort: &str) -> bool {
    !effort.is_empty() && !effort.eq_ignore_ascii_case("none")
}

fn control_from_legacy_model(efforts: Vec<String>, vocabulary: &str) -> Option<Control> {
    if efforts.is_empty() {
        return None;
    }
    if vocabulary == "neutral" && efforts.len() == 1 && efforts[0].eq_ignore_ascii_case("none") {
        return None;
    }
    let label = if vocabulary == "on_off" {
        "Thinking"
    } else {
        "Reasoning effort"
    };
    Some(Control {
        id: "reasoning_effort".to_string(),
        label: label.to_string(),
        values: efforts,
        default: None,
        warning: None,
    })
}

fn non_empty_str<'a>(entry: &'a Value, key: &str) -> Option<&'a str> {
    entry[key].as_str().filter(|s| !s.is_empty())
}

fn catalog_entry_for<'a>(data: Option<&'a Vec<Value>>, id: &str) -> Option<(usize, &'a Value)> {
    let entries = data?;
    entries
        .iter()
        .enumerate()
        .find(|(_, e)| e["id"].as_str() == Some(id))
        .or_else(|| {
            entries
                .iter()
                .enumerate()
                .find(|(_, e)| e["id"].as_str().is_some_and(|s| s.eq_ignore_ascii_case(id)))
        })
}

pub fn parse_models(state: &Value) -> Vec<Model> {
    let listed = state["models_json"]
        .as_str()
        .and_then(|text| serde_json::from_str::<Value>(text).ok())
        .unwrap_or(Value::Null);
    let data = listed["data"].as_array();
    let mut keyed = served_on_messages(state, data);
    let mut seq = keyed.len();
    for (pos, entry) in data.into_iter().flatten().enumerate() {
        let Some(id) = entry["id"].as_str() else {
            continue;
        };
        let endpoints = &entry["capabilities"]["endpoints"];
        let chat = endpoints["chat_completions"]["supported"].as_bool() == Some(true);
        let messages = endpoints["messages"]["supported"].as_bool() == Some(true);
        if !chat || messages || keyed.iter().any(|(_, _, m)| m.id == id) {
            continue;
        }
        let display_name = non_empty_str(entry, "display_name")
            .and_then(super::model_picker::sanitize_display_name)
            .unwrap_or_else(|| id.to_string());
        keyed.push((
            pos,
            seq,
            Model {
                id: id.to_string(),
                display_name,
                max_input_tokens: entry["max_input_tokens"].as_u64(),
                control: control_from_gateway_reasoning(&entry["capabilities"]["reasoning"]),
                chat_only: true,
            },
        ));
        seq += 1;
    }
    keyed.sort_by_key(|(pos, original, _)| (*pos, *original));
    let mut models: Vec<Model> = keyed.into_iter().map(|(_, _, m)| m).collect();
    super::model_picker::sort_metask_by_vendor(&mut models, |m| m.id.clone());
    disambiguate_display_names(&mut models);
    models
}

fn disambiguate_display_names(models: &mut [Model]) {
    let mut duplicate = vec![false; models.len()];
    for i in 0..models.len() {
        for j in (i + 1)..models.len() {
            if models[i].display_name == models[j].display_name && models[i].id != models[j].id {
                duplicate[i] = true;
                duplicate[j] = true;
            }
        }
    }
    for (model, is_dup) in models.iter_mut().zip(duplicate) {
        if is_dup {
            model.display_name = format!("{} ({})", model.display_name, model.id);
        }
    }
}

fn served_on_messages(state: &Value, data: Option<&Vec<Value>>) -> Vec<(usize, usize, Model)> {
    state["models"]
        .as_array()
        .map(|models| {
            models
                .iter()
                .enumerate()
                .filter_map(|(seq, m)| {
                    let id = m["id"].as_str()?.to_string();
                    let found = catalog_entry_for(data, &id);
                    let pos = found.map_or(usize::MAX, |(idx, _)| idx);
                    let catalog_entry = found.map(|(_, entry)| entry);
                    let display_name = catalog_entry
                        .and_then(|entry| non_empty_str(entry, "display_name"))
                        .and_then(super::model_picker::sanitize_display_name)
                        .or_else(|| {
                            non_empty_str(m, "display_name")
                                .and_then(super::model_picker::sanitize_display_name)
                        })
                        .unwrap_or_else(|| id.clone());
                    let control = match catalog_entry {
                        Some(entry) => {
                            control_from_gateway_reasoning(&entry["capabilities"]["reasoning"])
                        }
                        None => {
                            let efforts: Vec<String> = m["efforts"]
                                .as_array()
                                .map(|a| {
                                    a.iter()
                                        .filter_map(|e| e.as_str().map(str::to_string))
                                        .collect()
                                })
                                .unwrap_or_default();
                            let vocabulary = m["effort_vocabulary"].as_str().unwrap_or("neutral");
                            control_from_legacy_model(efforts, vocabulary)
                        }
                    };
                    Some((
                        pos,
                        seq,
                        Model {
                            id,
                            display_name,
                            max_input_tokens: m["max_input_tokens"].as_u64(),
                            control,
                            chat_only: false,
                        },
                    ))
                })
                .collect()
        })
        .unwrap_or_default()
}

fn offers_from_models(models: &[Model]) -> Vec<Offer> {
    models
        .iter()
        .enumerate()
        .map(|(index, model)| Offer {
            offer_id: index.to_string(),
            revision: 0,
            provider: String::new(),
            channel: String::new(),
            model: model.id.clone(),
            display_name: model.display_name.clone(),
            canonical: None,
            protocol: String::new(),
            region: None,
            plan: None,
            context_window: model.max_input_tokens,
            price: None,
            controls: model.control.iter().cloned().collect(),
            is_default: false,
            start_candidate: None,
        })
        .collect()
}

fn find_model_index(models: &[Model], wanted: &str) -> Option<usize> {
    models.iter().position(|m| m.id == wanted).or_else(|| {
        models
            .iter()
            .position(|m| m.id.eq_ignore_ascii_case(wanted))
    })
}

fn model_offers_effort(model: &Model, wanted: &str) -> Option<String> {
    model
        .control
        .as_ref()?
        .values
        .iter()
        .find(|value| value.eq_ignore_ascii_case(wanted))
        .cloned()
}

impl MetaskDialog {
    pub fn new(args: MetaskArgs, others: String) -> Self {
        Self {
            stage: Stage::SigningIn,
            way_sel: 1,
            open_browser: args.open_browser,
            device_code: args.device_code,
            reauth: args.reauth,
            previous_model: None,
            previous_effort: None,
            active: false,
            polling: false,
            completing: false,
            accepts_paste: false,
            address: String::new(),
            refusal: String::new(),
            transcript: String::new(),
            failure: String::new(),
            others,
            models: Vec::new(),
            account: None,
            model_index: 0,
            effort: None,
            chosen: false,
            chooser: false,
            picker: Picker::open(None, None),
        }
    }

    pub fn set_page_rows(&mut self, rows: usize) {
        self.picker.set_page_rows(rows);
    }

    pub fn offer_ways(&mut self) {
        self.way_sel = 1;
        self.stage = Stage::ChooseWay;
    }

    pub fn start(&mut self) -> Action {
        self.address.clear();
        self.refusal.clear();
        self.transcript.clear();
        self.models.clear();
        self.account = None;
        self.model_index = 0;
        self.effort = None;
        self.chosen = false;
        self.completing = false;
        let page_rows = self.picker.page_rows;
        self.picker = Picker::open(None, None);
        self.picker.set_page_rows(page_rows);
        self.active = true;
        self.polling = false;
        self.stage = Stage::SigningIn;
        Action::Begin
    }

    pub fn begin_request(&self) -> String {
        if self.chooser {
            return json!({
                "provider": "metask",
                "method": "stored_session",
                "open_browser": false,
            })
            .to_string();
        }
        json!({
            "provider": "metask",
            "method": if self.device_code { "device_code" } else { "browser" },
            "open_browser": self.open_browser,
        })
        .to_string()
    }

    pub fn complete_request(&self) -> String {
        if self.chooser {
            return json!({
                "action": "choose",
                "model": self.chosen_model().map(|m| m.id.clone()),
                "effort": self.effort,
            })
            .to_string();
        }
        if self.chosen_model().is_some_and(|m| m.chat_only) {
            return json!({ "action": "complete", "model": null, "effort": null }).to_string();
        }
        json!({
            "action": "store",
            "model": self.chosen_model().map(|m| m.id.clone()),
            "effort": self.effort,
        })
        .to_string()
    }

    pub fn chosen_model(&self) -> Option<&Model> {
        if self.chosen {
            return self.models.get(self.model_index);
        }
        if self.stage == Stage::ChooseModel {
            return self
                .picker
                .focused_offer()
                .and_then(|o| o.offer_id.parse::<usize>().ok())
                .and_then(|index| self.models.get(index));
        }
        self.models.get(self.model_index)
    }

    pub fn set_failure(&mut self, why: &str) {
        self.active = false;
        self.accepts_paste = false;
        self.failure = why.chars().take(96).collect();
        self.stage = Stage::Failed;
    }

    pub fn takes_paste(&self) -> bool {
        !self.device_code && self.accepts_paste
    }

    pub fn wants_poll(&self) -> bool {
        self.active && !self.polling && self.stage == Stage::SigningIn
    }

    fn choose_way(&mut self, index: usize) -> Action {
        self.device_code = index == 1;
        self.open_browser = self.open_browser && !self.device_code;
        self.start()
    }

    fn stop(&mut self) -> Action {
        if self.completing {
            return Action::None;
        }
        self.chosen = false;
        if self.active || self.stage == Stage::ChooseModel {
            self.active = false;
            Action::CancelAndClose
        } else {
            Action::Close
        }
    }

    pub fn key(&mut self, key: KeyEvent) -> Action {
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        let code = key.code;
        if ctrl && code == KeyCode::Char('c') {
            return self.stop();
        }
        if self.completing {
            return Action::None;
        }
        if self.stage == Stage::ChooseModel {
            let Some(mapped) = key_from_event(key, false, false) else {
                return Action::None;
            };
            return match self.picker.on_key(mapped) {
                Outcome::Ignored => Action::None,
                Outcome::Redraw => Action::Redraw,
                Outcome::Closed => self.stop(),
                Outcome::Commit(commit) => {
                    let Ok(index) = commit.offer_id.parse::<usize>() else {
                        return Action::None;
                    };
                    if index >= self.models.len() {
                        return Action::None;
                    }
                    self.model_index = index;
                    self.effort = commit
                        .controls
                        .into_iter()
                        .find(|(id, _)| id == "reasoning_effort")
                        .map(|(_, value)| value);
                    self.chosen = true;
                    self.completing = true;
                    Action::Complete
                }
                Outcome::Refresh | Outcome::RetryList => Action::None,
            };
        }
        if code == KeyCode::Esc {
            return self.stop();
        }
        match self.stage {
            Stage::ChooseModel => Action::None,
            Stage::Failed => match code {
                KeyCode::Enter => self.start(),
                _ => Action::None,
            },
            Stage::ChooseWay => match code {
                KeyCode::Up | KeyCode::Down => {
                    self.way_sel = 1 - self.way_sel;
                    Action::Redraw
                }
                KeyCode::Enter => self.choose_way(self.way_sel),
                KeyCode::Char(c @ '1'..='2') if !ctrl => self.choose_way(c as usize - '1' as usize),
                _ => Action::None,
            },
            Stage::SigningIn => {
                if !self.takes_paste() {
                    return Action::None;
                }
                match code {
                    KeyCode::Backspace => {
                        if self.address.pop().is_some() {
                            Action::Redraw
                        } else {
                            Action::None
                        }
                    }
                    KeyCode::Char('u') if ctrl => {
                        self.address.clear();
                        Action::Redraw
                    }
                    KeyCode::Enter => {
                        if self.address.trim_matches([' ', '\t']).is_empty() {
                            return Action::None;
                        }
                        self.refusal.clear();
                        Action::Submit(std::mem::take(&mut self.address))
                    }
                    KeyCode::Char(c) if !ctrl => {
                        if self.address.len() >= MAX_ADDRESS_LEN {
                            return Action::None;
                        }
                        self.address.push(c);
                        Action::Redraw
                    }
                    _ => Action::None,
                }
            }
        }
    }

    pub fn paste(&mut self, text: &str) -> Action {
        if self.completing {
            return Action::None;
        }
        if self.stage == Stage::ChooseModel {
            self.picker.on_paste(text);
            return Action::Redraw;
        }
        if self.stage != Stage::SigningIn || !self.takes_paste() {
            return Action::None;
        }
        for c in text.chars() {
            if c >= ' ' && c != '\u{7f}' && self.address.len() < MAX_ADDRESS_LEN {
                self.address.push(c);
            }
        }
        Action::Redraw
    }

    pub fn polled(&mut self, state: &Value) -> Action {
        self.polling = false;
        if !self.active || self.stage != Stage::SigningIn {
            return Action::None;
        }
        let transcript = state["transcript"].as_str().unwrap_or("").to_string();
        let changed = transcript != self.transcript;
        self.transcript = transcript;
        self.accepts_paste = state["accepts_pasted_address"].as_bool().unwrap_or(false);
        match state["state"].as_str().unwrap_or("") {
            "awaiting_completion" => {
                self.models = parse_models(state);
                self.account = state["account"].as_str().map(str::to_string);
                if self.models.is_empty() {
                    self.set_failure("no model this account can chat with");
                    return Action::Cancel;
                }
                self.active = false;
                self.model_index = 0;
                self.effort = None;
                self.chosen = false;
                let page_rows = self.picker.page_rows;
                let matched = if self.reauth {
                    self.previous_model
                        .as_deref()
                        .and_then(|wanted| find_model_index(&self.models, wanted))
                } else {
                    None
                };
                let (current, initial_effort) = match matched {
                    Some(index) => {
                        self.model_index = index;
                        let effort = self
                            .previous_effort
                            .as_deref()
                            .and_then(|e| model_offers_effort(&self.models[index], e));
                        (Some(index.to_string()), effort)
                    }
                    None => (None, None),
                };
                self.picker = Picker::open(current, initial_effort.as_deref());
                self.picker.set_page_rows(page_rows);
                self.picker.adopt(Ok(offers_from_models(&self.models)));
                if self.reauth {
                    self.picker.notice = Some(match (matched, self.previous_model.as_deref()) {
                        (Some(index), _) => format!(
                            "Current {} selected; Enter sets this session and future default.",
                            self.models[index].id
                        ),
                        (None, Some(prev)) => format!(
                            "{prev} unavailable on this account; pick for this session and future default."
                        ),
                        (None, None) => {
                            "Choose a model; Enter sets this session and future default."
                                .to_string()
                        }
                    });
                }
                self.stage = Stage::ChooseModel;
                return Action::Redraw;
            }
            "failed" => {
                let why = state["failure"].as_str().unwrap_or("failed").to_string();
                self.set_failure(&why);
                return Action::Cancel;
            }
            "cancelled" => {
                self.active = false;
                self.chosen = false;
                return Action::Close;
            }
            _ => {}
        }
        let refusal = state["paste_refusal"].as_str().unwrap_or("").to_string();
        let refused = self.takes_paste() && refusal != self.refusal;
        if refused {
            self.refusal = refusal;
        }
        if changed || refused {
            Action::Redraw
        } else {
            Action::None
        }
    }
}

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn metask_session_stored(status: &Value) -> bool {
    status["metask"]["session"].is_object()
}

fn others_of(status: &Value) -> String {
    parse_providers(status)
        .into_iter()
        .filter(|p| !p.is_metask() && (p.offers("browser") || p.offers("api_key")))
        .map(|p| p.id)
        .collect::<Vec<_>>()
        .join(", ")
}

pub fn open(state: &mut UiState, args: MetaskArgs, json: Result<String, String>) -> Vec<Effect> {
    let status: Value = json
        .ok()
        .and_then(|j| serde_json::from_str(&j).ok())
        .unwrap_or(Value::Null);
    let others = others_of(&status);
    if !args.reauth && metask_session_stored(&status) {
        let standing = standing(state);
        state.pending_retired_switch = None;
        state.metask_kept = Some(KeptBox {
            sel: if standing == Standing::Refused { 1 } else { 0 },
            standing,
            args,
            others,
        });
        return vec![Effect::Redraw];
    }
    open_dialog(state, args, others)
}

fn standing(state: &UiState) -> Standing {
    if state.metask_refused || state.info.started_without_metask_sign_in {
        return Standing::Refused;
    }
    if state.info.model_choice_pending && state.info.unbound.is_some() {
        return Standing::ModelUnchosen;
    }
    if !state.metask_sign_in || state.info.model.is_empty() {
        return Standing::SignedIn;
    }
    let model = &state.info.model;
    Standing::OnModel(match state.effort.as_deref().filter(|e| effort_active(e)) {
        Some(effort) => format!(
            "{model} · reasoning {}",
            super::reports::effort_label(state, effort)
        ),
        None => model.clone(),
    })
}

pub fn note_run_end(state: &mut UiState, stop: Option<StopReason>) {
    if !state.metask_sign_in {
        return;
    }
    match stop {
        Some(StopReason::EndTurn) => state.metask_refused = false,
        Some(StopReason::ApiError)
            if state.model_error.as_ref().is_some_and(|e| {
                situation(&e.category, e.code.as_deref()) == Some(Situation::CredentialRejected)
            }) =>
        {
            state.metask_refused = true;
        }
        _ => {}
    }
}

fn open_dialog(state: &mut UiState, args: MetaskArgs, others: String) -> Vec<Effect> {
    let mut dialog = MetaskDialog::new(args, others);
    if state.info.unbound.is_none() && !state.info.model.is_empty() {
        dialog.previous_model = Some(state.info.model.clone());
        dialog.previous_effort = state
            .effort
            .as_deref()
            .filter(|e| effort_active(e))
            .map(str::to_string);
    }
    let action = if args.over_ssh {
        dialog.offer_ways();
        Action::Redraw
    } else {
        dialog.start()
    };
    state.pending_retired_switch = None;
    state.metask_dialog = Some(dialog);
    super::fit_page_rows(state);
    let mut fx = apply(state, action);
    fx.push(Effect::Redraw);
    fx
}

pub fn kept_key(state: &mut UiState, key: KeyEvent) -> Vec<Effect> {
    let Some(kept) = &mut state.metask_kept else {
        return Vec::new();
    };
    match kept.key(key) {
        None => Vec::new(),
        Some(None) => vec![Effect::Redraw],
        Some(Some(choice)) => {
            let Some(kept) = state.metask_kept.take() else {
                return Vec::new();
            };
            match choice {
                Kept::ChooseModel => open_first_choice(state),
                Kept::Close => say(
                    state,
                    CellKind::CommandResult,
                    "No model chosen yet · /model chooses one",
                ),
                Kept::Keep => say(
                    state,
                    CellKind::CommandResult,
                    if kept.standing == Standing::Refused {
                        "Kept the stored Metask sign-in · /login --reauth signs in again"
                    } else {
                        "Still signed in to Metask · /model to change the model"
                    },
                ),
                Kept::SignOut => {
                    let mut fx = (crate::commands::logout::COMMAND.run)(state, "");
                    fx.push(Effect::Redraw);
                    fx
                }
                Kept::SignInAgain => {
                    let mut args = kept.args;
                    args.reauth = true;
                    open_dialog(state, args, kept.others)
                }
            }
        }
    }
}

pub fn apply(state: &mut UiState, action: Action) -> Vec<Effect> {
    let cancel = || ask(Purpose::MetaskCancelled, Slot::LoginCancel, String::new());
    match action {
        Action::None => Vec::new(),
        Action::Redraw => vec![Effect::Redraw],
        Action::Begin => {
            let Some(dialog) = &state.metask_dialog else {
                return Vec::new();
            };
            vec![
                ask(
                    Purpose::MetaskBegun,
                    Slot::LoginBegin,
                    dialog.begin_request(),
                ),
                Effect::Redraw,
            ]
        }
        Action::Submit(text) => vec![
            ask(Purpose::MetaskSubmitted, Slot::LoginSubmit, text),
            Effect::Redraw,
        ],
        Action::Cancel => vec![cancel(), Effect::Redraw],
        Action::Close => interrupted(state),
        Action::CancelAndClose => {
            let mut fx = vec![cancel()];
            fx.extend(interrupted(state));
            fx
        }
        Action::Complete => {
            let Some(dialog) = &state.metask_dialog else {
                return Vec::new();
            };
            let purpose = if dialog.chooser {
                Purpose::MetaskChosen
            } else if dialog.chosen_model().is_some_and(|m| m.chat_only) {
                Purpose::MetaskStoredChat
            } else {
                Purpose::MetaskStored
            };
            vec![
                ask(purpose, Slot::LoginComplete, dialog.complete_request()),
                Effect::Redraw,
            ]
        }
    }
}

fn interrupted(state: &mut UiState) -> Vec<Effect> {
    state.metask_dialog = None;
    say(
        state,
        CellKind::CommandResult,
        "Login interrupted · nothing was changed",
    )
}

fn fail(state: &mut UiState, why: &str) -> Vec<Effect> {
    if let Some(dialog) = &mut state.metask_dialog {
        dialog.set_failure(why);
    }
    vec![
        ask(Purpose::MetaskCancelled, Slot::LoginCancel, String::new()),
        Effect::Redraw,
    ]
}

pub fn begun(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    if state.metask_dialog.is_none() {
        return vec![ask(
            Purpose::MetaskCancelled,
            Slot::LoginCancel,
            String::new(),
        )];
    }
    match outcome {
        Ok(_) => vec![Effect::Redraw],
        Err(err) => fail(state, &err),
    }
}

pub fn submitted(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    match outcome {
        Ok(_) => vec![Effect::Redraw],
        Err(_) if state.metask_dialog.is_none() => Vec::new(),
        Err(err) => fail(state, &err),
    }
}

pub fn polled(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(dialog) = &mut state.metask_dialog else {
        return Vec::new();
    };
    match outcome {
        Ok(json) => {
            let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
            let action = dialog.polled(&v);
            let fx = apply(state, action);
            super::fit_page_rows(state);
            fx
        }
        Err(_) => {
            dialog.polling = false;
            Vec::new()
        }
    }
}

pub fn tick(state: &mut UiState) -> Vec<Effect> {
    let Some(dialog) = &mut state.metask_dialog else {
        return Vec::new();
    };
    if !dialog.wants_poll() {
        return Vec::new();
    }
    dialog.polling = true;
    vec![ask(Purpose::MetaskPolled, Slot::LoginPoll, String::new())]
}

fn replaced_note(replaced: &str) -> Option<(bool, &'static str)> {
    match replaced {
        "revoked" => Some((false, "Metask revoked the previous sign-in.")),
        "failed" => Some((
            true,
            "Metask could not revoke the previous sign-in; it stays valid there until it expires.",
        )),
        "timed_out" => Some((
            true,
            "Metask did not answer the revocation of the previous sign-in in time; it may stay valid there until it expires.",
        )),
        "other_site" => Some((
            true,
            "The previous sign-in is from another Metask site, so it was not revoked; it stays valid there until it expires.",
        )),
        _ => None,
    }
}

fn refusal(outcome: &Result<String, String>) -> Option<String> {
    match outcome {
        Err(err) => Some(err.clone()),
        Ok(json) => serde_json::from_str::<Value>(json)
            .ok()
            .and_then(|v| v["error"].as_str().map(str::to_string)),
    }
}

fn unchanged(state: &mut UiState, why: &str) -> Vec<Effect> {
    state.metask_dialog = None;
    let mut fx = vec![ask(
        Purpose::MetaskCancelled,
        Slot::LoginCancel,
        String::new(),
    )];
    fx.extend(say(
        state,
        CellKind::ResultDanger,
        &format!(
            "Login failed: {why}; the previous sign-in, model default, and this session are unchanged"
        ),
    ));
    fx
}

pub fn first_choice_due(pending: bool, status: &Value) -> bool {
    pending
        && status["metask"]["session"].is_object()
        && status["metask"]["auth_file"]["model"].is_null()
}

pub fn open_first_choice(state: &mut UiState) -> Vec<Effect> {
    let mut dialog = MetaskDialog::new(
        MetaskArgs {
            open_browser: false,
            device_code: false,
            over_ssh: false,
            reauth: false,
        },
        String::new(),
    );
    dialog.chooser = true;
    let action = dialog.start();
    state.pending_retired_switch = None;
    state.metask_dialog = Some(dialog);
    super::fit_page_rows(state);
    let mut fx = apply(state, action);
    fx.push(Effect::Redraw);
    fx
}

pub fn chosen(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(dialog) = state.metask_dialog.take() else {
        return Vec::new();
    };
    let cancel = ask(Purpose::MetaskCancelled, Slot::LoginCancel, String::new());
    if let Some(err) = refusal(&outcome) {
        let mut fx = vec![cancel];
        fx.extend(say(
            state,
            CellKind::ResultDanger,
            &format!("Model not chosen: {err}; metacodes asks again the next time it opens"),
        ));
        return fx;
    }
    let Some(model) = dialog.chosen_model().map(|m| m.id.clone()) else {
        return vec![cancel];
    };
    vec![
        cancel,
        Effect::Kernel(super::calls::Ask::Rebind {
            purpose: Purpose::MetaskChosenBound(model.clone()),
            provider: "metask".to_string(),
            model: Some(model),
            effort: dialog.effort.clone(),
        }),
    ]
}

pub fn chosen_bound(
    state: &mut UiState,
    model: String,
    outcome: Result<String, String>,
) -> Vec<Effect> {
    match outcome {
        Ok(json) => {
            let reload = super::reports::adopt_route(state, &json);
            super::reports::sync_remembered_effort(state);
            let mut fx = vec![reload];
            fx.extend(say(
                state,
                CellKind::CommandResult,
                &format!("Default model set to {model}; new sessions start on it"),
            ));
            fx
        }
        Err(why) => say(
            state,
            CellKind::ResultDanger,
            &format!("Could not start on {model}: {why}"),
        ),
    }
}

pub fn stored(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(dialog) = &state.metask_dialog else {
        return Vec::new();
    };
    if let Some(why) = refusal(&outcome) {
        return unchanged(state, &why);
    }
    vec![Effect::Kernel(super::calls::Ask::Rebind {
        purpose: Purpose::MetaskBound,
        provider: "metask".to_string(),
        model: dialog.chosen_model().map(|m| m.id.clone()),
        effort: dialog.effort.clone(),
    })]
}

pub fn stored_chat(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(dialog) = &state.metask_dialog else {
        return Vec::new();
    };
    if let Some(why) = refusal(&outcome) {
        return unchanged(state, &why);
    }
    let answer = outcome.unwrap_or_default();
    vec![Effect::Kernel(super::calls::Ask::Rebind {
        purpose: Purpose::MetaskChatBound(answer),
        provider: "metask".to_string(),
        model: dialog.chosen_model().map(|m| m.id.clone()),
        effort: dialog.effort.clone(),
    })]
}

pub fn chat_bound(
    state: &mut UiState,
    answer: String,
    outcome: Result<String, String>,
) -> Vec<Effect> {
    let Some(dialog) = &state.metask_dialog else {
        return Vec::new();
    };
    let model = dialog
        .chosen_model()
        .map(|m| m.id.clone())
        .unwrap_or_default();
    let effort = dialog.effort.clone();
    match outcome {
        Ok(json) => {
            let reload = super::reports::adopt_route(state, &json);
            super::reports::sync_remembered_effort(state);
            let request = json!({
                "provider": "metask",
                "model": model,
                "effort": effort,
            })
            .to_string();
            vec![
                reload,
                ask(
                    Purpose::MetaskChatDefault(answer),
                    Slot::ProviderSetDefault,
                    request,
                ),
            ]
        }
        Err(why) => {
            let mut fx = completed(state, Ok(answer));
            fx.extend(say(
                state,
                CellKind::ResultWarn,
                &format!("This session could not move to {model} ({why}); choose it with Ctrl+O."),
            ));
            fx
        }
    }
}

pub fn chat_default(
    state: &mut UiState,
    answer: String,
    outcome: Result<String, String>,
) -> Vec<Effect> {
    let model = state
        .metask_dialog
        .as_ref()
        .and_then(|d| d.chosen_model().map(|m| m.id.clone()))
        .unwrap_or_default();
    let mut fx = completed(state, Ok(answer));
    if let Err(why) = outcome {
        fx.extend(say(
            state,
            CellKind::ResultWarn,
            &format!("{model} could not be stored as the default ({why}); the next start may use another model"),
        ));
    }
    fx
}

pub fn bound(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    if state.metask_dialog.is_none() {
        return Vec::new();
    }
    match outcome {
        Ok(json) => {
            let reload = super::reports::adopt_route(state, &json);
            super::reports::sync_remembered_effort(state);
            vec![
                reload,
                ask(
                    Purpose::MetaskCompleted,
                    Slot::LoginComplete,
                    json!({"action": "finish"}).to_string(),
                ),
            ]
        }
        Err(why) => vec![ask(
            Purpose::MetaskRolledBack(why),
            Slot::LoginComplete,
            json!({"action": "rollback"}).to_string(),
        )],
    }
}

pub fn rolled_back(state: &mut UiState, why: &str, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(diagnostic) = refusal(&outcome) else {
        return unchanged(state, why);
    };
    state.metask_dialog = None;
    let mut fx = vec![ask(
        Purpose::MetaskCancelled,
        Slot::LoginCancel,
        String::new(),
    )];
    fx.extend(say(
        state,
        CellKind::ResultDanger,
        &format!("Login failed: {why}; the previous sign-in could not be restored ({diagnostic})"),
    ));
    fx
}

pub fn completed(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(dialog) = state.metask_dialog.take() else {
        return Vec::new();
    };
    let cancel = ask(Purpose::MetaskCancelled, Slot::LoginCancel, String::new());
    if let Some(err) = refusal(&outcome) {
        let mut fx = vec![cancel];
        fx.extend(say(
            state,
            CellKind::ResultDanger,
            &format!("Login completion failed: {err}"),
        ));
        return fx;
    }
    state.metask_refused = false;
    if dialog.chosen_model().is_some() {
        state.gateway_list.listed_by_sign_in();
    }
    let answer: Value = outcome
        .ok()
        .and_then(|json| serde_json::from_str(&json).ok())
        .unwrap_or(Value::Null);
    let model = dialog
        .chosen_model()
        .map(|m| m.id.clone())
        .unwrap_or_default();
    let mut line = String::from("Signed in to Metask");
    if let Some(name) = &dialog.account {
        line.push_str(&format!(" as {name}"));
    }
    line.push_str(&format!(" · {model}"));
    if let (Some(effort), Some(chosen)) = (&dialog.effort, dialog.chosen_model()) {
        let label = chosen
            .control
            .as_ref()
            .map(|spec| control_value_label(spec, effort))
            .unwrap_or(effort.as_str());
        line.push_str(&format!(" · reasoning {label}"));
    }
    let mut fx = say(state, CellKind::CommandResult, &line);
    if let Some((warn, note)) = replaced_note(answer["replaced"].as_str().unwrap_or("")) {
        fx.extend(say(
            state,
            if warn {
                CellKind::ResultWarn
            } else {
                CellKind::ResultDim
            },
            note,
        ));
    }
    if let Some(why) = answer["default_error"].as_str() {
        fx.extend(say(
            state,
            CellKind::ResultWarn,
            &format!(
                "The stored default model could not be cleared ({why}); the next start may use it"
            ),
        ));
    } else {
        let forgotten = if answer["default_forgotten"].as_bool() == Some(true) {
            " (the previous default model is forgotten)"
        } else {
            ""
        };
        fx.extend(say(
            state,
            CellKind::ResultDim,
            &format!("New sessions start on Metask too{forgotten}."),
        ));
    }
    fx.push(cancel);
    fx.push(Effect::LoadOffers);
    if dialog.chosen_model().is_none() && super::retired_model::rearm_for_metask_account(state) {
        fx.push(Effect::RefreshOffers);
    }
    fx.push(super::reports::menu_rows_request());
    fx
}
