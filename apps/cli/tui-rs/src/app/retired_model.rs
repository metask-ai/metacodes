use std::path::PathBuf;

use crate::kernel::Slot;
use crate::route::auth_store;
use crate::route::config_store;
use crate::route::model_family;
use crate::route::start::METASK;
use crate::route::start::StartModelSource;
use crate::transcript::CellKind;

use super::Effect;
use super::Phase;
use super::UiState;
use super::calls::Ask;
use super::model_picker;
use super::reports::Purpose;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WritebackTarget {
    Global { offer_id: Option<String> },
    Auth { auth_path: PathBuf },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingSwitch {
    pub old_model: String,
    pub new_model: String,
    pub effort: Option<String>,
    pub writeback_effort: Option<String>,
    pub target: WritebackTarget,
}

pub fn login_dialog_open(state: &UiState) -> bool {
    state.metask_dialog.is_some() || state.login_dialog.is_some() || state.metask_kept.is_some()
}

pub fn cancel_pending(state: &mut UiState) {
    state.user_switched_model = true;
    state.pending_retired_switch = None;
    state.start_model_source = None;
}

pub fn rearm_for_metask_account(state: &mut UiState) -> bool {
    if !state.metask_sign_in
        || state.info.unbound.is_some()
        || state.info.model.is_empty()
        || state.has_endpoint_override
    {
        return false;
    }
    let Some(root) = state.state_root.as_deref() else {
        return false;
    };
    let Some(route_ep) = state.route_endpoint.as_deref().filter(|s| !s.is_empty()) else {
        return false;
    };
    let route_gw = crate::route::start::gateway_origin(route_ep);
    if route_gw.is_empty() {
        return false;
    }
    let oauth_path = root.join("oauth").join("metask.json");
    let Ok(oauth_raw) = std::fs::read_to_string(&oauth_path) else {
        return false;
    };
    let Ok(oauth_val) = serde_json::from_str::<serde_json::Value>(&oauth_raw) else {
        return false;
    };
    let Some(session_gw) = oauth_val
        .get("gateway_url")
        .and_then(serde_json::Value::as_str)
        .filter(|s| !s.is_empty())
    else {
        return false;
    };
    if crate::route::start::gateway_origin(session_gw) != route_gw {
        return false;
    }
    let global_offer = config_store::global_selection_offer_id(root);
    let auth_path = std::env::var_os(crate::route::credentials::AUTH_FILE_ENV)
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| root.join("auth.json"));
    let auth_doc = std::fs::read_to_string(&auth_path)
        .ok()
        .and_then(|raw| serde_json::from_str::<serde_json::Value>(&raw).ok());
    let auth_model = auth_doc
        .as_ref()
        .and_then(|v| v.get("selected_model"))
        .and_then(serde_json::Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let auth_effort = auth_doc
        .as_ref()
        .and_then(|v| v.get("reasoning_effort"))
        .and_then(serde_json::Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    let source = if let Some(offer_id) = global_offer.as_ref()
        && state.offer_in_use.as_deref() == Some(offer_id.as_str())
    {
        StartModelSource::StoredGlobal {
            model: state.info.model.clone(),
            effort: config_store::global_selection_effort(root),
            offer_id: Some(offer_id.clone()),
        }
    } else if auth_model.as_deref() == Some(state.info.model.as_str()) {
        StartModelSource::StoredAuth {
            model: state.info.model.clone(),
            effort: auth_effort,
            auth_path,
        }
    } else {
        return false;
    };

    state.user_switched_model = false;
    state.pending_retired_switch = None;
    state.retired_notices_shown.clear();
    state.start_model_source = Some(source);
    true
}

pub fn session_uses(state: &UiState, model: &str) -> bool {
    let current = state.current_model_key();
    current
        .as_ref()
        .map_or(state.info.model.as_str(), |key| key.model.as_str())
        .eq_ignore_ascii_case(model)
}

fn source_model(source: &StartModelSource) -> &str {
    match source {
        StartModelSource::Explicit { model }
        | StartModelSource::StoredKept { model }
        | StartModelSource::StoredGlobal { model, .. }
        | StartModelSource::StoredAuth { model, .. } => model,
    }
}

fn offers_match_route_gateway(state: &UiState, json: &str) -> bool {
    let Some(route_ep) = state.route_endpoint.as_deref().filter(|s| !s.is_empty()) else {
        return false;
    };
    let route_gw = crate::route::start::gateway_origin(route_ep);
    if route_gw.is_empty() {
        return false;
    }
    let Ok(value) = serde_json::from_str::<serde_json::Value>(json) else {
        return false;
    };
    let Some(list) = value["offers"].as_array() else {
        return false;
    };
    let mut saw_metask = false;
    for offer in list {
        if !offer["provider"]
            .as_str()
            .is_some_and(|p| p.eq_ignore_ascii_case(METASK))
        {
            continue;
        }
        let Some(ep) = offer["endpoint"].as_str().filter(|s| !s.is_empty()) else {
            return false;
        };
        if crate::route::start::gateway_origin(ep) != route_gw {
            return false;
        }
        saw_metask = true;
    }
    saw_metask
}

pub fn dispatch_rebind(pending: PendingSwitch) -> Effect {
    Effect::Kernel(Ask::Rebind {
        purpose: Purpose::RetiredModelRebound(pending.clone()),
        provider: METASK.to_string(),
        model: Some(pending.new_model),
        effort: pending.effort,
    })
}

pub fn on_offers_refreshed(state: &mut UiState, json: &str) -> Vec<Effect> {
    if login_dialog_open(state) {
        state.pending_retired_switch = None;
        return Vec::new();
    }
    if !state.metask_sign_in || state.user_switched_model || state.has_endpoint_override {
        return Vec::new();
    }
    let Some(source) = state.start_model_source.clone() else {
        return Vec::new();
    };
    if !session_uses(state, source_model(&source)) {
        return Vec::new();
    }
    if !offers_match_route_gateway(state, json) {
        return Vec::new();
    }
    let offers = model_picker::parse_offers(json);
    let metask_offers: Vec<model_picker::Offer> = offers
        .into_iter()
        .filter(|o| o.provider.eq_ignore_ascii_case(METASK))
        .collect();
    if metask_offers.is_empty() {
        return Vec::new();
    }
    let candidates: Vec<model_family::Candidate<'_>> = metask_offers
        .iter()
        .map(|o| model_family::Candidate {
            id: o.model.as_str(),
            supports_chat: true,
        })
        .collect();

    match source {
        StartModelSource::Explicit { model } => {
            state.start_model_source = None;
            if model_family::is_listed(&model, &candidates) {
                return Vec::new();
            }
            if state.retired_notices_shown.insert(model.clone()) {
                state.transcript.push(
                    CellKind::ResultWarn,
                    &crate::l10n::route_explicit_model_unlisted(&model),
                );
                state.transcript.scroll_to_bottom();
                return vec![Effect::Redraw];
            }
            Vec::new()
        }
        StartModelSource::StoredKept { model } => {
            state.start_model_source = None;
            if model_family::is_listed(&model, &candidates) {
                return Vec::new();
            }
            warn_retired_once(state, model)
        }
        StartModelSource::StoredGlobal {
            model,
            effort,
            offer_id,
        } => handle_stored(
            state,
            &metask_offers,
            &candidates,
            model,
            effort,
            WritebackTarget::Global { offer_id },
        ),
        StartModelSource::StoredAuth {
            model,
            effort,
            auth_path,
        } => handle_stored(
            state,
            &metask_offers,
            &candidates,
            model,
            effort,
            WritebackTarget::Auth { auth_path },
        ),
    }
}

fn warn_retired_once(state: &mut UiState, model: String) -> Vec<Effect> {
    if !state.retired_notices_shown.insert(model.clone()) {
        return Vec::new();
    }
    state.transcript.push(
        CellKind::ResultWarn,
        &crate::l10n::route_retired_no_replacement(&model),
    );
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn handle_stored(
    state: &mut UiState,
    metask_offers: &[model_picker::Offer],
    candidates: &[model_family::Candidate<'_>],
    old_model: String,
    stored_effort: Option<String>,
    target: WritebackTarget,
) -> Vec<Effect> {
    state.start_model_source = None;
    if model_family::is_listed(&old_model, candidates) {
        return Vec::new();
    }
    let Some(matched) = model_family::match_same_family(&old_model, candidates) else {
        return warn_retired_once(state, old_model);
    };
    let wants_chat = state
        .route_endpoint
        .as_deref()
        .is_some_and(|ep| ep.ends_with("/chat/completions"));
    let target_offer = metask_offers
        .iter()
        .find(|o| o.model == matched && (o.protocol == "openai_chat") == wants_chat)
        .or_else(|| metask_offers.iter().find(|o| o.model == matched));
    let (allowed, default_effort) = target_offer
        .and_then(|o| o.controls.iter().find(|c| c.id == "reasoning_effort"))
        .map(|c| (c.values.as_slice(), c.default.as_deref()))
        .unwrap_or((&[], None));
    let prev_effort = state.effort.as_deref().or(stored_effort.as_deref());
    let resolved_effort =
        model_family::resolve_effort(prev_effort, allowed, default_effort).map(str::to_string);
    let writeback_effort =
        model_family::resolve_effort(stored_effort.as_deref(), allowed, default_effort)
            .map(str::to_string);
    let pending = PendingSwitch {
        old_model,
        new_model: matched.to_string(),
        effort: resolved_effort,
        writeback_effort,
        target,
    };
    if !matches!(state.phase, Phase::Input) {
        state.pending_retired_switch = Some(pending);
        return Vec::new();
    }
    vec![dispatch_rebind(pending)]
}

pub fn on_rebound(
    state: &mut UiState,
    pending: PendingSwitch,
    outcome: Result<String, String>,
) -> Vec<Effect> {
    if state.user_switched_model || login_dialog_open(state) {
        return Vec::new();
    }
    match outcome {
        Err(err) if err.starts_with(super::BUSY) => {
            state.pending_retired_switch = Some(pending);
            Vec::new()
        }
        Err(_) => Vec::new(),
        Ok(json) if !json.is_empty() => {
            let reload = super::reports::adopt_route(state, &json);
            if let Some(key) = state.current_model_key() {
                match &pending.effort {
                    Some(effort) => {
                        state.remembered_efforts.insert(key, effort.clone());
                    }
                    None => {
                        state.remembered_efforts.remove(&key);
                    }
                }
            }
            let mut fx = vec![reload];
            match &pending.target {
                WritebackTarget::Global { offer_id } => {
                    let expected_revision = match (offer_id.as_deref(), state.state_root.as_deref())
                    {
                        (Some(expected), Some(root)) => {
                            config_store::global_selection_revision_if_offer(root, expected)
                        }
                        _ => None,
                    };
                    if let Some(expected_revision) = expected_revision {
                        let request = serde_json::json!({
                            "provider": METASK,
                            "model": pending.new_model,
                            "effort": pending.writeback_effort,
                            "expected_revision": expected_revision,
                        })
                        .to_string();
                        fx.push(Effect::Kernel(Ask::Slot {
                            purpose: Purpose::RetiredDefaultSaved,
                            slot: Slot::ProviderSetDefault,
                            request,
                        }));
                    }
                }
                WritebackTarget::Auth { auth_path } => {
                    let _ = auth_store::update_selected_model_if_matches(
                        auth_path,
                        &pending.old_model,
                        &pending.new_model,
                        pending.writeback_effort.as_deref(),
                    );
                }
            }
            if state
                .retired_notices_shown
                .insert(pending.old_model.clone())
            {
                state.transcript.push(
                    CellKind::ResultWarn,
                    &crate::l10n::route_retired_replaced(&pending.old_model, &pending.new_model),
                );
                state.transcript.scroll_to_bottom();
            }
            fx.push(Effect::Redraw);
            fx
        }
        Ok(_) => Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::Event;
    use crate::app::dispatch;
    use crate::kernel::KernelMsg;
    use crate::kernel::OffersAsk;
    use crate::kernel::Reply;
    use crate::kernel::RunEnd;
    use crate::kernel::RunOutcome;
    use crate::kernel::SessionInfo;
    use crate::l10n::Lang;
    use serde_json::json;

    fn step(state: &mut UiState, event: Event) -> Vec<Effect> {
        let now = state.clock;
        dispatch(state, event, now)
    }

    fn make_state(model: &str, source: Option<StartModelSource>, effort: Option<&str>) -> UiState {
        let mut state = UiState::new(
            SessionInfo {
                model: model.to_string(),
                model_line: format!("{model} · Metask"),
                cwd: "/w".into(),
                ..SessionInfo::default()
            },
            100,
            30,
        );
        state.metask_sign_in = true;
        state.route_endpoint = Some("https://example.invalid/v1/messages".into());
        state.effort = effort.map(str::to_string);
        state.start_model_source = source;
        state
    }

    fn offers_json_at(endpoint: &str, models: &[(&str, &[&str], Option<&str>)]) -> String {
        let list: Vec<serde_json::Value> = models
            .iter()
            .enumerate()
            .map(|(idx, (id, efforts, default))| {
                let controls = if efforts.is_empty() {
                    Vec::new()
                } else {
                    vec![json!({
                        "id": "reasoning_effort",
                        "label": "Reasoning effort",
                        "kind": "enumeration",
                        "values": efforts,
                        "default": default,
                    })]
                };
                json!({
                    "offer_id": format!("offer-{idx}"),
                    "offer_revision": 1,
                    "provider": "metask",
                    "channel": "default",
                    "model": id,
                    "display_name": id,
                    "protocol": "anthropic_messages",
                    "endpoint": endpoint,
                    "start_candidate": true,
                    "controls": controls,
                })
            })
            .collect();
        json!({
            "refresh": { "provider": "metask", "outcome": "listed", "reason": null },
            "offers": list,
        })
        .to_string()
    }

    fn offers_json(models: &[(&str, &[&str], Option<&str>)]) -> String {
        offers_json_at("https://example.invalid/v1/messages", models)
    }

    fn bound_json_at(endpoint: &str, model: &str, effort: Option<&str>) -> String {
        json!({
            "model": model,
            "model_line": format!("{model} · Metask"),
            "provider": "Metask",
            "provider_id": "metask",
            "model_id": model,
            "endpoint": endpoint,
            "credential": "Metask sign-in",
            "metask_sign_in": true,
            "effort": effort,
        })
        .to_string()
    }

    fn bound_json(model: &str, effort: Option<&str>) -> String {
        bound_json_at("https://example.invalid/v1/messages", model, effort)
    }

    #[test]
    fn retired_auth_model_switches_updates_auth_file_falls_back_effort_and_dedupes() {
        let dir = tempfile::tempdir().expect("tempdir");
        let auth_path = dir.path().join("auth.json");
        std::fs::write(
            &auth_path,
            r#"{"selected_model":"DeepSeek-V4.1-Flash-1017","reasoning_effort":"xhigh","extra":7}"#,
        )
        .unwrap();

        let mut state = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: Some("xhigh".into()),
                auth_path: auth_path.clone(),
            }),
            Some("xhigh"),
        );

        let listed = offers_json(&[(
            "DeepSeek-V4.1-Flash-1214",
            &["low", "medium", "high"],
            Some("medium"),
        )]);
        let ask = OffersAsk(1);
        state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask);
        let fx = step(
            &mut state,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask,
                listed: Ok(listed.clone()),
            }),
        );
        let rebind_ask = fx
            .into_iter()
            .find_map(|e| match e {
                Effect::Kernel(ask @ Ask::Rebind { .. }) => Some(ask),
                _ => None,
            })
            .expect("rebind effect emitted");
        match &rebind_ask {
            Ask::Rebind {
                provider,
                model,
                effort,
                ..
            } => {
                assert_eq!(provider, "metask");
                assert_eq!(model.as_deref(), Some("DeepSeek-V4.1-Flash-1214"));
                assert_eq!(effort.as_deref(), Some("medium"));
            }
            _ => unreachable!(),
        }

        let _ = step(
            &mut state,
            Event::KernelReply {
                ask: rebind_ask,
                result: Ok(Reply::Json(bound_json(
                    "DeepSeek-V4.1-Flash-1214",
                    Some("medium"),
                ))),
            },
        );
        assert_eq!(state.info.model, "DeepSeek-V4.1-Flash-1214");
        assert_eq!(state.effort.as_deref(), Some("medium"));
        let saved: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&auth_path).unwrap()).unwrap();
        assert_eq!(saved["selected_model"], "DeepSeek-V4.1-Flash-1214");
        assert_eq!(saved["reasoning_effort"], "medium");
        assert_eq!(saved["extra"], 7);

        let warn_count = state
            .transcript
            .cells()
            .iter()
            .filter(|c| {
                c.text.contains("DeepSeek-V4.1-Flash-1017")
                    && c.text.contains("DeepSeek-V4.1-Flash-1214")
            })
            .count();
        assert_eq!(warn_count, 1);

        state.start_model_source = Some(StartModelSource::StoredAuth {
            model: "DeepSeek-V4.1-Flash-1017".into(),
            effort: None,
            auth_path,
        });
        let ask2 = OffersAsk(2);
        state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask2);
        let fx2 = step(
            &mut state,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask: ask2,
                listed: Ok(listed),
            }),
        );
        if let Some(Effect::Kernel(ask_again)) = fx2
            .into_iter()
            .find(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        {
            let _ = step(
                &mut state,
                Event::KernelReply {
                    ask: ask_again,
                    result: Ok(Reply::Json(bound_json("DeepSeek-V4.1-Flash-1214", None))),
                },
            );
        }
        let warn_count_after = state
            .transcript
            .cells()
            .iter()
            .filter(|c| {
                c.text.contains("DeepSeek-V4.1-Flash-1017")
                    && c.text.contains("DeepSeek-V4.1-Flash-1214")
            })
            .count();
        assert_eq!(warn_count_after, 1);
    }

    #[test]
    fn busy_turn_defers_retired_switch_until_run_ended_and_manual_model_switch_cancels_it() {
        let dir = tempfile::tempdir().expect("tempdir");
        let auth_path = dir.path().join("auth.json");
        std::fs::write(
            &auth_path,
            r#"{"selected_model":"claude-haiku-4-5-20251001"}"#,
        )
        .unwrap();

        let mut state = make_state(
            "claude-haiku-4-5-20251001",
            Some(StartModelSource::StoredAuth {
                model: "claude-haiku-4-5-20251001".into(),
                effort: None,
                auth_path: auth_path.clone(),
            }),
            None,
        );
        state.start_generating();
        let listed = offers_json(&[("claude-haiku-4-5", &[], None)]);
        let ask = OffersAsk(1);
        state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask);
        let fx = step(
            &mut state,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask,
                listed: Ok(listed.clone()),
            }),
        );
        assert!(
            !fx.iter()
                .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        );
        assert!(state.pending_retired_switch.is_some());

        let end_fx = step(
            &mut state,
            Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
                RunOutcome::Completed,
                None,
            ))),
        );
        assert!(end_fx
            .iter()
            .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { model: Some(m), .. }) if m == "claude-haiku-4-5")));

        let mut cancelled_state = make_state(
            "claude-haiku-4-5-20251001",
            Some(StartModelSource::StoredAuth {
                model: "claude-haiku-4-5-20251001".into(),
                effort: None,
                auth_path,
            }),
            None,
        );
        cancelled_state.start_generating();
        let ask_b = OffersAsk(2);
        cancelled_state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask_b);
        let _ = step(
            &mut cancelled_state,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask: ask_b,
                listed: Ok(listed),
            }),
        );
        assert!(cancelled_state.pending_retired_switch.is_some());
        cancel_pending(&mut cancelled_state);
        let end_fx_b = step(
            &mut cancelled_state,
            Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
                RunOutcome::Completed,
                None,
            ))),
        );
        assert!(
            !end_fx_b
                .iter()
                .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        );
    }

    #[test]
    fn no_same_family_and_explicit_model_warn_without_unbinding_in_en_and_zh() {
        let listed = offers_json(&[("glm-5.4", &[], None)]);

        crate::l10n::with(Lang::En, || {
            let mut state = make_state(
                "glm-5.3",
                Some(StartModelSource::StoredAuth {
                    model: "glm-5.3".into(),
                    effort: None,
                    auth_path: PathBuf::from("/nonexistent/auth.json"),
                }),
                None,
            );
            let ask = OffersAsk(1);
            state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask);
            let fx = step(
                &mut state,
                Event::Kernel(KernelMsg::OffersRefreshed {
                    ask,
                    listed: Ok(listed.clone()),
                }),
            );
            assert!(
                !fx.iter()
                    .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
            );
            assert!(state.info.unbound.is_none());
            assert_eq!(state.info.model, "glm-5.3");
            assert!(state.transcript.cells().iter().any(|c| {
                c.text
                    .contains("glm-5.3 is retired. Use /model to choose another.")
            }));
        });

        crate::l10n::with(Lang::ZhCn, || {
            let mut state = make_state(
                "glm-5.3",
                Some(StartModelSource::StoredAuth {
                    model: "glm-5.3".into(),
                    effort: None,
                    auth_path: PathBuf::from("/nonexistent/auth.json"),
                }),
                None,
            );
            let ask = OffersAsk(1);
            state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask);
            let _ = step(
                &mut state,
                Event::Kernel(KernelMsg::OffersRefreshed {
                    ask,
                    listed: Ok(listed.clone()),
                }),
            );
            assert!(
                state
                    .transcript
                    .cells()
                    .iter()
                    .any(|c| c.text.contains("glm-5.3 已下线，请用 /model 重新选。"))
            );

            let mut explicit = make_state(
                "glm-5.3",
                Some(StartModelSource::Explicit {
                    model: "glm-5.3".into(),
                }),
                None,
            );
            let ask2 = OffersAsk(2);
            explicit.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask2);
            let fx2 = step(
                &mut explicit,
                Event::Kernel(KernelMsg::OffersRefreshed {
                    ask: ask2,
                    listed: Ok(listed.clone()),
                }),
            );
            assert!(
                !fx2.iter()
                    .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
            );
            assert_eq!(explicit.info.model, "glm-5.3");
            assert!(
                explicit
                    .transcript
                    .cells()
                    .iter()
                    .any(|c| c.text.contains("glm-5.3 不在 Metask 当前的模型列表中"))
            );
        });
    }

    #[test]
    fn global_default_writeback_checks_cas_and_skips_when_offer_changed() {
        let dir = tempfile::tempdir().expect("tempdir");
        std::fs::write(
            dir.path().join("config.json"),
            r#"{"schema_version":1,"config_revision":7,"global_selection":{"target":{"kind":"pinned_offer","offer_id":"offer-old"}}}"#,
        )
        .unwrap();

        let mut state = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredGlobal {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: Some("high".into()),
                offer_id: Some("offer-old".into()),
            }),
            Some("high"),
        );
        state.state_root = Some(dir.path().to_path_buf());
        let pending = PendingSwitch {
            old_model: "DeepSeek-V4.1-Flash-1017".into(),
            new_model: "DeepSeek-V4.1-Flash-1214".into(),
            effort: Some("high".into()),
            writeback_effort: Some("high".into()),
            target: WritebackTarget::Global {
                offer_id: Some("offer-old".into()),
            },
        };
        let fx = on_rebound(
            &mut state,
            pending.clone(),
            Ok(bound_json("DeepSeek-V4.1-Flash-1214", Some("high"))),
        );
        let save_request = fx.iter().find_map(|e| match e {
            Effect::Kernel(Ask::Slot {
                slot: Slot::ProviderSetDefault,
                request,
                ..
            }) => Some(request.as_str()),
            _ => None,
        });
        let req_json: serde_json::Value =
            serde_json::from_str(save_request.expect("expected ProviderSetDefault")).unwrap();
        assert_eq!(req_json["expected_revision"], 7);

        let missing_offer = PendingSwitch {
            target: WritebackTarget::Global { offer_id: None },
            ..pending.clone()
        };
        let fx_no_offer = on_rebound(
            &mut state,
            missing_offer,
            Ok(bound_json("DeepSeek-V4.1-Flash-1214", Some("high"))),
        );
        assert!(!fx_no_offer.iter().any(|e| matches!(
            e,
            Effect::Kernel(Ask::Slot {
                slot: Slot::ProviderSetDefault,
                ..
            })
        )));

        let saved_root = state.state_root.take();
        let fx_no_root = on_rebound(
            &mut state,
            pending.clone(),
            Ok(bound_json("DeepSeek-V4.1-Flash-1214", Some("high"))),
        );
        assert!(!fx_no_root.iter().any(|e| matches!(
            e,
            Effect::Kernel(Ask::Slot {
                slot: Slot::ProviderSetDefault,
                ..
            })
        )));
        state.state_root = saved_root;

        std::fs::write(
            dir.path().join("config.json"),
            r#"{"schema_version":1,"config_revision":8,"global_selection":{"target":{"kind":"pinned_offer","offer_id":"offer-user-picked"}}}"#,
        )
        .unwrap();
        let fx_cas_miss = on_rebound(
            &mut state,
            pending,
            Ok(bound_json("DeepSeek-V4.1-Flash-1214", Some("high"))),
        );
        assert!(!fx_cas_miss.iter().any(|e| matches!(
            e,
            Effect::Kernel(Ask::Slot {
                slot: Slot::ProviderSetDefault,
                ..
            })
        )));
    }

    #[test]
    fn ignores_retired_check_after_manual_model_switch_or_incomplete_list_or_key_only() {
        let listed = offers_json(&[("DeepSeek-V4.1-Flash-1214", &[], None)]);
        let mut switched = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: None,
                auth_path: PathBuf::from("/nonexistent/auth.json"),
            }),
            None,
        );
        cancel_pending(&mut switched);
        let ask1 = OffersAsk(1);
        switched.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask1);
        let fx1 = step(
            &mut switched,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask: ask1,
                listed: Ok(listed.clone()),
            }),
        );
        assert!(
            !fx1.iter()
                .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        );

        let mut incomplete = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: None,
                auth_path: PathBuf::from("/nonexistent/auth.json"),
            }),
            None,
        );
        let failed_json = json!({
            "refresh": { "provider": "metask", "outcome": "failed", "reason": "the model list was incomplete" },
            "offers": [{
                "offer_id": "offer-0",
                "offer_revision": 1,
                "provider": "metask",
                "channel": "default",
                "model": "DeepSeek-V4.1-Flash-1214",
                "display_name": "DeepSeek-V4.1-Flash-1214",
                "protocol": "anthropic_messages",
                "start_candidate": true,
                "controls": []
            }]
        })
        .to_string();
        let ask2 = OffersAsk(2);
        incomplete.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask2);
        let fx2 = step(
            &mut incomplete,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask: ask2,
                listed: Ok(failed_json),
            }),
        );
        assert!(
            !fx2.iter()
                .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        );
        assert!(incomplete.start_model_source.is_some());

        let mut key_only = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: None,
                auth_path: PathBuf::from("/nonexistent/auth.json"),
            }),
            None,
        );
        key_only.metask_sign_in = false;
        let ask3 = OffersAsk(3);
        key_only.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask3);
        let fx3 = step(
            &mut key_only,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask: ask3,
                listed: Ok(listed),
            }),
        );
        assert!(
            !fx3.iter()
                .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        );
    }

    #[test]
    fn a_session_resumed_on_its_own_model_keeps_it_when_the_stored_default_is_retired() {
        let dir = tempfile::tempdir().expect("tempdir");
        let auth_path = dir.path().join("auth.json");
        let before = r#"{"selected_model":"DeepSeek-V4.1-Flash-1017"}"#;
        std::fs::write(&auth_path, before).unwrap();
        let mut state = make_state(
            "glm-5.4",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: None,
                auth_path: auth_path.clone(),
            }),
            None,
        );
        state.route_model = Some(model_picker::ModelKey::new(METASK, "glm-5.4"));
        let shown = state.transcript.cells().len();
        let ask = OffersAsk(1);
        state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask);
        let fx = step(
            &mut state,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask,
                listed: Ok(offers_json(&[
                    ("DeepSeek-V4.1-Flash-1214", &[], None),
                    ("glm-5.4", &[], None),
                ])),
            }),
        );
        assert!(
            !fx.iter()
                .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        );
        assert_eq!(state.info.model, "glm-5.4");
        assert_eq!(state.transcript.cells().len(), shown);
        assert_eq!(std::fs::read_to_string(&auth_path).unwrap(), before);
    }

    #[test]
    fn switching_folders_drops_the_old_folders_default_and_asks_for_the_list_again() {
        let source = |model: &str| StartModelSource::StoredAuth {
            model: model.into(),
            effort: None,
            auth_path: PathBuf::from("/nonexistent/auth.json"),
        };
        let mut state = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(source("DeepSeek-V4.1-Flash-1017")),
            None,
        );
        state.user_switched_model = true;
        state.pending_retired_switch = Some(PendingSwitch {
            old_model: "DeepSeek-V4.1-Flash-1017".into(),
            new_model: "DeepSeek-V4.1-Flash-1214".into(),
            effort: None,
            writeback_effort: None,
            target: WritebackTarget::Global { offer_id: None },
        });
        state.offers_awaited = crate::app::gateway_list::Awaited::Answer(OffersAsk(1));
        let route = crate::route::RouteSummary {
            provider: METASK.into(),
            provider_name: "Metask".into(),
            channel: "default".into(),
            offer_id: None,
            model: "glm-5.4".into(),
            endpoint: "https://example.invalid/v1/messages".into(),
            origin: crate::route::credentials::Origin::MetaskSignIn,
            effort: None,
        };
        let places = state.permission_places.clone();
        let fx = step(
            &mut state,
            Event::FolderSwitched {
                folder_label: "other".into(),
                target: crate::kernel::OpenTarget {
                    id: "cccc00000000000000000003".into(),
                    line: "/resume other".into(),
                    title: Some("other".into()),
                    untitled: false,
                },
                result: Ok(Box::new(crate::app::SwitchedFolder {
                    start_model_source: Some(source("glm-5.4")),
                    has_endpoint_override: false,
                    info: SessionInfo {
                        model: "glm-5.4".into(),
                        cwd: "/other".into(),
                        ..SessionInfo::default()
                    },
                    messages: Vec::new(),
                    deferred_target: None,
                    permission_places: places,
                    route: Some(route),
                    offer_in_use: None,
                    failure_route: None,
                    offers_json: None,
                    skills_bound: None,
                    goal_json: None,
                })),
            },
        );
        assert_eq!(state.start_model_source, Some(source("glm-5.4")));
        assert_eq!(state.pending_retired_switch, None);
        assert!(!state.user_switched_model);
        assert_eq!(
            fx.iter()
                .filter(|e| matches!(e, Effect::RefreshOffers))
                .count(),
            1
        );
    }

    #[test]
    fn custom_gateway_or_endpoint_mismatch_never_replaces_warns_or_writes_back() {
        let dir = tempfile::tempdir().expect("tempdir");
        let auth_path = dir.path().join("auth.json");
        let before = r#"{"selected_model":"DeepSeek-V4.1-Flash-1017"}"#;
        std::fs::write(&auth_path, before).unwrap();

        let mut mismatch = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: None,
                auth_path: auth_path.clone(),
            }),
            None,
        );
        let mismatch_shown = mismatch.transcript.cells().len();
        mismatch.route_endpoint = Some("https://gw-b.invalid/v1/messages".into());
        let listed_a = offers_json_at(
            "https://gw-a.invalid/v1/messages",
            &[("DeepSeek-V4.1-Flash-1214", &[], None)],
        );
        let ask1 = OffersAsk(1);
        mismatch.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask1);
        let fx1 = step(
            &mut mismatch,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask: ask1,
                listed: Ok(listed_a),
            }),
        );
        assert!(
            !fx1.iter()
                .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        );
        assert_eq!(mismatch.transcript.cells().len(), mismatch_shown);
        assert_eq!(std::fs::read_to_string(&auth_path).unwrap(), before);

        let mut overridden = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: None,
                auth_path: auth_path.clone(),
            }),
            None,
        );
        let overridden_shown = overridden.transcript.cells().len();
        overridden.has_endpoint_override = true;
        let listed_same = offers_json(&[("DeepSeek-V4.1-Flash-1214", &[], None)]);
        let ask2 = OffersAsk(2);
        overridden.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask2);
        let fx2 = step(
            &mut overridden,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask: ask2,
                listed: Ok(listed_same),
            }),
        );
        assert!(
            !fx2.iter()
                .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        );
        assert_eq!(overridden.transcript.cells().len(), overridden_shown);
        assert_eq!(std::fs::read_to_string(&auth_path).unwrap(), before);
    }

    #[test]
    fn one_off_cli_reasoning_effort_kept_for_session_but_not_written_back_to_disk() {
        let dir = tempfile::tempdir().expect("tempdir");
        let auth_path = dir.path().join("auth.json");
        std::fs::write(
            &auth_path,
            r#"{"selected_model":"DeepSeek-V4.1-Flash-1017"}"#,
        )
        .unwrap();

        let mut state = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: None,
                auth_path: auth_path.clone(),
            }),
            Some("high"),
        );
        let listed = offers_json(&[(
            "DeepSeek-V4.1-Flash-1214",
            &["low", "medium", "high"],
            Some("medium"),
        )]);
        let ask = OffersAsk(1);
        state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask);
        let fx = step(
            &mut state,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask,
                listed: Ok(listed),
            }),
        );
        let rebind_ask = fx
            .into_iter()
            .find_map(|e| match e {
                Effect::Kernel(ask @ Ask::Rebind { .. }) => Some(ask),
                _ => None,
            })
            .expect("rebind effect");
        match &rebind_ask {
            Ask::Rebind { effort, .. } => assert_eq!(effort.as_deref(), Some("high")),
            _ => unreachable!(),
        }
        let _ = step(
            &mut state,
            Event::KernelReply {
                ask: rebind_ask,
                result: Ok(Reply::Json(bound_json(
                    "DeepSeek-V4.1-Flash-1214",
                    Some("high"),
                ))),
            },
        );
        assert_eq!(state.effort.as_deref(), Some("high"));
        let saved: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&auth_path).unwrap()).unwrap();
        assert_eq!(saved["selected_model"], "DeepSeek-V4.1-Flash-1214");
        assert!(saved.get("reasoning_effort").is_none());
    }

    #[test]
    fn login_dialog_open_blocks_retired_switch_and_logout_cancels_pending() {
        let dir = tempfile::tempdir().expect("tempdir");
        let auth_path = dir.path().join("auth.json");
        let before = r#"{"selected_model":"DeepSeek-V4.1-Flash-1017"}"#;
        std::fs::write(&auth_path, before).unwrap();

        let mut state = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: None,
                auth_path: auth_path.clone(),
            }),
            None,
        );
        state.metask_dialog = Some(crate::app::metask::MetaskDialog::new(
            crate::app::metask::MetaskArgs {
                open_browser: false,
                device_code: false,
                over_ssh: false,
                reauth: false,
            },
            String::new(),
        ));
        let listed = offers_json(&[("DeepSeek-V4.1-Flash-1214", &[], None)]);
        let ask = OffersAsk(1);
        state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask);
        let fx = step(
            &mut state,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask,
                listed: Ok(listed),
            }),
        );
        assert!(
            !fx.iter()
                .any(|e| matches!(e, Effect::Kernel(Ask::Rebind { .. })))
        );
        assert_eq!(std::fs::read_to_string(&auth_path).unwrap(), before);

        let mut logout_state = make_state(
            "DeepSeek-V4.1-Flash-1017",
            Some(StartModelSource::StoredAuth {
                model: "DeepSeek-V4.1-Flash-1017".into(),
                effort: None,
                auth_path: auth_path.clone(),
            }),
            None,
        );
        logout_state
            .retired_notices_shown
            .insert("old-model".into());
        logout_state.pending_retired_switch = Some(PendingSwitch {
            old_model: "DeepSeek-V4.1-Flash-1017".into(),
            new_model: "DeepSeek-V4.1-Flash-1214".into(),
            effort: None,
            writeback_effort: None,
            target: WritebackTarget::Auth { auth_path },
        });
        let _ = step(
            &mut logout_state,
            Event::KernelReply {
                ask: Ask::Slot {
                    purpose: Purpose::Logout,
                    slot: Slot::AuthLogout,
                    request: json!({"provider": "metask"}).to_string(),
                },
                result: Ok(Reply::Json(
                    json!({"provider": "metask", "removed": {"session": true}}).to_string(),
                )),
            },
        );
        assert!(logout_state.pending_retired_switch.is_none());
        assert!(logout_state.start_model_source.is_none());
        assert!(logout_state.retired_notices_shown.is_empty());
    }

    #[test]
    fn account_switch_to_stored_default_rearms_and_evaluates_new_account_list() {
        let dir = tempfile::tempdir().expect("tempdir");
        std::fs::create_dir_all(dir.path().join("oauth")).unwrap();
        std::fs::write(
            dir.path().join("oauth").join("metask.json"),
            r#"{"access_token":"at-new","gateway_url":"https://new-gw.invalid"}"#,
        )
        .unwrap();
        let auth_path = dir.path().join("auth.json");
        std::fs::write(
            &auth_path,
            r#"{"selected_model":"DeepSeek-V4.1-Flash-1017"}"#,
        )
        .unwrap();

        let mut state = make_state("old-model", None, None);
        state.state_root = Some(dir.path().to_path_buf());
        state.user_switched_model = true;
        state
            .retired_notices_shown
            .insert("DeepSeek-V4.1-Flash-1017".into());

        let rebound_fx = step(
            &mut state,
            Event::KernelReply {
                ask: Ask::Rebind {
                    purpose: Purpose::Rebound(METASK.to_string()),
                    provider: METASK.to_string(),
                    model: None,
                    effort: None,
                },
                result: Ok(Reply::Json(bound_json_at(
                    "https://new-gw.invalid/v1/messages",
                    "DeepSeek-V4.1-Flash-1017",
                    None,
                ))),
            },
        );
        assert!(
            rebound_fx
                .iter()
                .any(|e| matches!(e, Effect::RefreshOffers))
        );
        assert!(!state.user_switched_model);
        assert!(state.retired_notices_shown.is_empty());
        assert!(matches!(
            state.start_model_source,
            Some(StartModelSource::StoredAuth { .. })
        ));

        let new_listed = offers_json_at(
            "https://new-gw.invalid/v1/messages",
            &[("DeepSeek-V4.1-Flash-1214", &[], None)],
        );
        let ask = OffersAsk(7);
        state.offers_awaited = crate::app::gateway_list::Awaited::Answer(ask);
        let fx = step(
            &mut state,
            Event::Kernel(KernelMsg::OffersRefreshed {
                ask,
                listed: Ok(new_listed),
            }),
        );
        assert!(fx.iter().any(|e| matches!(
            e,
            Effect::Kernel(Ask::Rebind {
                model: Some(m),
                ..
            }) if m == "DeepSeek-V4.1-Flash-1214"
        )));

        let mut completed_state = make_state("DeepSeek-V4.1-Flash-1017", None, None);
        completed_state.state_root = Some(dir.path().to_path_buf());
        completed_state.route_endpoint = Some("https://new-gw.invalid/v1/messages".into());
        completed_state.user_switched_model = true;
        completed_state
            .retired_notices_shown
            .insert("DeepSeek-V4.1-Flash-1017".into());
        completed_state.metask_dialog = Some(crate::app::metask::MetaskDialog::new(
            crate::app::metask::MetaskArgs {
                open_browser: false,
                device_code: false,
                over_ssh: false,
                reauth: false,
            },
            String::new(),
        ));
        let completed_fx = step(
            &mut completed_state,
            Event::KernelReply {
                ask: Ask::Slot {
                    purpose: Purpose::MetaskCompleted,
                    slot: Slot::LoginComplete,
                    request: r#"{"action":"finish"}"#.to_string(),
                },
                result: Ok(Reply::Json("{}".to_string())),
            },
        );
        assert!(
            completed_fx
                .iter()
                .any(|e| matches!(e, Effect::RefreshOffers))
        );
        assert!(completed_state.metask_dialog.is_none());
        assert!(!completed_state.user_switched_model);
        assert!(completed_state.retired_notices_shown.is_empty());
        assert!(matches!(
            completed_state.start_model_source,
            Some(StartModelSource::StoredAuth { .. })
        ));

        std::fs::write(
            dir.path().join("config.json"),
            r#"{"schema_version":1,"config_revision":3,"global_selection":{"target":{"kind":"pinned_offer","offer_id":"offer-other-provider"}}}"#,
        )
        .unwrap();
        let mut foreign_global = make_state("some-other-model", None, None);
        foreign_global.state_root = Some(dir.path().to_path_buf());
        foreign_global.route_endpoint = Some("https://new-gw.invalid/v1/messages".into());
        foreign_global.offer_in_use = Some("offer-metask-current".into());
        assert!(!rearm_for_metask_account(&mut foreign_global));
        assert!(foreign_global.start_model_source.is_none());
    }
}
