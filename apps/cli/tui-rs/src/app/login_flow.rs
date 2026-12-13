use serde_json::Value;

use super::Effect;
use super::UiState;
use super::login::Action;
use super::login::Choice;
use super::login::LoginArgs;
use super::login::LoginDialog;
use super::login::Outcome;
use super::login::method_for;
use super::login::parse_providers;
use super::login::ssh_session;
use super::reports::Purpose;
use super::reports::ask;
use crate::kernel::Slot;
use crate::transcript::CellKind;

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

pub fn open(state: &mut UiState, args: &LoginArgs, json: &str) -> Vec<Effect> {
    let status: Value = serde_json::from_str(json).unwrap_or(Value::Null);
    let name = args.provider.clone().unwrap_or_default();
    let mut choices = Vec::new();
    let mut start = None;
    for provider in parse_providers(&status) {
        if provider.is_metask() {
            continue;
        }
        let is_named = !name.is_empty() && provider.named(&name);
        let client_id = is_named && args.client_id.is_some();
        let Some(method) = method_for(&provider, args.device_code, client_id) else {
            if is_named {
                return say(
                    state,
                    CellKind::ResultDanger,
                    &format!(
                        "Cannot sign in to {}: that provider offers no sign-in here",
                        provider.label
                    ),
                );
            }
            continue;
        };
        if is_named {
            start = Some(choices.len());
        }
        choices.push(Choice { provider, method });
    }
    if !name.is_empty() && start.is_none() {
        return say(
            state,
            CellKind::ResultDanger,
            &format!("Unknown provider '{name}'"),
        );
    }
    let mut dialog = LoginDialog::new(choices, args.open_browser, args.client_id.clone());
    dialog.how_ssh = ssh_session();
    dialog.start_on_other_device = args.device_code;
    let action = match start {
        Some(index) => dialog.start_at(index),
        None => Action::Redraw,
    };
    state.login_dialog = Some(dialog);
    let mut fx = apply(state, action);
    fx.push(Effect::Redraw);
    fx
}

pub fn apply(state: &mut UiState, action: Action) -> Vec<Effect> {
    match action {
        Action::None => Vec::new(),
        Action::Redraw => vec![Effect::Redraw],
        Action::Close => finish(state),
        Action::Begin {
            method,
            key_page,
            then_submit,
        } => {
            let Some(dialog) = &state.login_dialog else {
                return Vec::new();
            };
            let request = dialog.begin_request(method, key_page.as_deref());
            vec![
                ask(Purpose::LoginBegun(then_submit), Slot::LoginBegin, request),
                Effect::Redraw,
            ]
        }
        Action::Submit(text) => vec![
            ask(Purpose::LoginSubmitted, Slot::LoginSubmit, text),
            Effect::Redraw,
        ],
        Action::OpenPage(url) => vec![Effect::OpenUrl(url), Effect::Redraw],
        Action::Cancel => vec![
            ask(Purpose::LoginCancelled, Slot::LoginCancel, String::new()),
            Effect::Redraw,
        ],
        Action::CancelAndClose => {
            let mut fx = vec![ask(
                Purpose::LoginCancelled,
                Slot::LoginCancel,
                String::new(),
            )];
            fx.extend(finish(state));
            fx
        }
    }
}

fn finish(state: &mut UiState) -> Vec<Effect> {
    let Some(dialog) = state.login_dialog.take() else {
        return Vec::new();
    };
    let chosen = (!dialog.choices.is_empty()).then(|| dialog.current().provider.clone());
    let provider = chosen.as_ref().map(|p| p.id.clone()).unwrap_or_default();
    let shadow_id = provider.clone();
    let adopt = Effect::Kernel(super::calls::Ask::Rebind {
        purpose: Purpose::Rebound(provider.clone()),
        provider,
        model: None,
        effort: None,
    });
    if let (Outcome::SignedIn(_) | Outcome::KeyStored(_), Some(chosen)) = (&dialog.outcome, &chosen)
        && chosen.key_grant
    {
        let granted = super::login::Granted {
            id: chosen.id.clone(),
            label: chosen.label.clone(),
            origin: chosen.grant_origin.clone().unwrap_or_default(),
            previous: chosen.manage_url.clone(),
        };
        return vec![
            ask(
                Purpose::KeyGranted(granted),
                Slot::AuthStatus,
                String::new(),
            ),
            adopt,
            Effect::LoadOffers,
            super::reports::menu_rows_request(),
            Effect::Redraw,
        ];
    }
    match dialog.outcome {
        Outcome::Interrupted => say(state, CellKind::CommandResult, "Login interrupted"),
        Outcome::SignedIn(label) => {
            let mut fx = say(
                state,
                CellKind::CommandResult,
                &format!("Signed in to {label} · /model to choose a model"),
            );
            fx.push(adopt);
            fx.push(Effect::LoadOffers);
            fx.push(super::reports::menu_rows_request());
            fx
        }
        Outcome::KeyStored(label) => {
            let mut fx = say(
                state,
                CellKind::CommandResult,
                &format!("Stored the key for {label} · /model to choose a model"),
            );
            fx.push(ask(
                Purpose::KeyShadow(shadow_id),
                Slot::Providers,
                String::new(),
            ));
            fx.push(adopt);
            fx.push(Effect::LoadOffers);
            fx.push(super::reports::menu_rows_request());
            fx
        }
    }
}

pub fn granted(
    state: &mut UiState,
    granted: super::login::Granted,
    outcome: Result<String, String>,
) -> Vec<Effect> {
    let status: Value = outcome
        .ok()
        .and_then(|json| serde_json::from_str(&json).ok())
        .unwrap_or(Value::Null);
    let key = status["providers"]
        .as_array()
        .and_then(|list| list.iter().find(|p| p["id"].as_str() == Some(&granted.id)))
        .map(|p| p["key"].clone())
        .unwrap_or(Value::Null);
    let pasted = key["obtained"].as_str() == Some("pasted");
    let head = format!(
        "{} {}{}",
        if pasted {
            "Stored the key for"
        } else {
            "Signed in to"
        },
        granted.label,
        super::login::key_description(&key)
    );
    let mut fx = say(state, CellKind::CommandResult, &head);
    let current = if key.is_null() {
        None
    } else {
        key["manage_url"].as_str()
    };
    for line in super::login::after_sign_in(
        &granted.label,
        &granted.origin,
        &key,
        granted.previous.as_deref(),
        current,
    ) {
        state.transcript.push(CellKind::ResultWarn, &line);
    }
    let openrouter = granted.id == crate::route::openrouter_listing::PROVIDER;
    fx.push(ask(
        Purpose::KeyShadow(granted.id),
        Slot::Providers,
        String::new(),
    ));
    if openrouter {
        fx.push(Effect::RefreshOpenRouter(
            super::openrouter::Trigger::SignIn,
        ));
    }
    let free = key["free_tier"].as_bool() == Some(true);
    fx.extend(super::open_picker(state, if free { ":free" } else { "" }));
    if let Some(picker) = &mut state.picker {
        picker.scope = super::model_picker::Scope::Global;
    }
    fx
}

pub fn rebound(
    state: &mut UiState,
    provider: &str,
    outcome: Result<String, String>,
) -> Vec<Effect> {
    if let Ok(json) = outcome
        && !json.is_empty()
    {
        let reload = super::reports::adopt_route(state, &json);
        if !provider.is_empty() {
            super::reports::adopt_fallback_remembered_effort(state);
        }
        return vec![reload, Effect::Redraw];
    }
    Vec::new()
}

fn fail(state: &mut UiState, why: &str) -> Vec<Effect> {
    if let Some(dialog) = &mut state.login_dialog {
        dialog.failed(why);
    }
    vec![
        ask(Purpose::LoginCancelled, Slot::LoginCancel, String::new()),
        Effect::Redraw,
    ]
}

pub fn begun(
    state: &mut UiState,
    then_submit: Option<crate::route::credentials::Secret>,
    outcome: Result<String, String>,
) -> Vec<Effect> {
    if state.login_dialog.is_none() {
        return vec![ask(
            Purpose::LoginCancelled,
            Slot::LoginCancel,
            String::new(),
        )];
    }
    match outcome {
        Ok(_) => match then_submit {
            Some(key) => vec![ask(
                Purpose::LoginSubmitted,
                Slot::LoginSubmit,
                key.expose().to_string(),
            )],
            None => vec![Effect::Redraw],
        },
        Err(err) => fail(state, &err),
    }
}

pub fn submitted(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    match outcome {
        Ok(_) => vec![Effect::Redraw],
        Err(_) if state.login_dialog.is_none() => Vec::new(),
        Err(err) => fail(state, &err),
    }
}

pub fn polled(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(dialog) = &mut state.login_dialog else {
        return Vec::new();
    };
    match outcome {
        Ok(json) => {
            let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
            let action = dialog.polled(&v);
            apply(state, action)
        }
        Err(_) => {
            dialog.polling = false;
            Vec::new()
        }
    }
}

pub fn tick(state: &mut UiState) -> Vec<Effect> {
    let Some(dialog) = &mut state.login_dialog else {
        return Vec::new();
    };
    if !dialog.wants_poll() {
        return Vec::new();
    }
    dialog.polling = true;
    vec![ask(Purpose::LoginPolled, Slot::LoginPoll, String::new())]
}
