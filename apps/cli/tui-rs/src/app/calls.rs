use super::Effect;
use super::Event;
use super::UiState;
use crate::kernel::Call;
use crate::kernel::CompactOutcome;
use crate::kernel::CompactReport;
use crate::kernel::GoalCall;
use crate::kernel::Kernel;
use crate::kernel::Reply;
use crate::route::credentials::Origin;
use crate::transcript::CellKind;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Ask {
    Viewer,
    Retry,
    Rewind,
    Compact,
    SessionsQuery(crate::kernel::SessionListQuery),
    RenameSession {
        session_id: String,
        custom_title: String,
        folder: Option<String>,
    },
    Resume {
        id: String,
        line: String,
        title: Option<String>,
        untitled: bool,
    },
    Goal(GoalCall),
    GoalRun(u32),
    GoalContinue,
    GoalRefresh {
        epoch: u64,
    },
    RouteRefresh {
        epoch: u64,
    },
    SessionTitle {
        epoch: u64,
        id: Option<String>,
    },
    Skill {
        name: String,
        run: crate::kernel::SkillRun,
    },
    TeamworkInterview(String),
    Mode(Option<String>),
    UseModel {
        selector: crate::commands::model::Selector,
        route: Option<crate::commands::model::RouteChannel>,
    },
    Slot {
        purpose: super::reports::Purpose,
        slot: crate::kernel::Slot,
        request: String,
    },
    Rebind {
        purpose: super::reports::Purpose,
        provider: String,
        model: Option<String>,
        effort: Option<String>,
    },
}

impl Ask {
    pub fn call(&self) -> Call {
        match self {
            Ask::Viewer | Ask::Rewind => Call::Conversation,
            Ask::Retry => Call::Retry,
            Ask::Compact => Call::Compact,
            Ask::SessionsQuery(query) => Call::ListSessionsQuery(query.clone()),
            Ask::RenameSession {
                session_id,
                custom_title,
                folder: _,
            } => Call::RenameSession {
                session_id: session_id.clone(),
                custom_title: custom_title.clone(),
            },
            Ask::Resume { id, .. } => Call::Resume(id.clone()),
            Ask::SessionTitle { .. } => Call::ListSessions,
            Ask::Goal(goal) => Call::Goal(goal.clone()),
            Ask::GoalRun(_) => Call::Goal(GoalCall::Get),
            Ask::GoalContinue => Call::GoalContinue,
            Ask::GoalRefresh { .. } => Call::Goal(GoalCall::Get),
            Ask::RouteRefresh { .. } => Call::Json(crate::kernel::Slot::Describe, "{}".into()),
            Ask::Skill { run, .. } => Call::RunSkill(run.clone()),
            Ask::TeamworkInterview(request) => Call::TeamworkInterview(request.clone()),
            Ask::Mode(_) | Ask::Rebind { .. } => {
                Call::Json(crate::kernel::Slot::Describe, "{}".into())
            }
            Ask::UseModel { selector, route } => Call::Json(
                crate::kernel::Slot::ResolveSelection,
                selector.request(route.as_ref()),
            ),
            Ask::Slot { slot, request, .. } => Call::Json(*slot, request.clone()),
        }
    }
}

pub fn for_current_session<K: Kernel + ?Sized>(kernel: &K, msg: &crate::kernel::KernelMsg) -> bool {
    match msg {
        crate::kernel::KernelMsg::Event(crate::kernel::CoreEvent::SessionTitleUpdated(updated)) => {
            kernel
                .resume_id()
                .is_none_or(|current| current == updated.session_id)
        }
        _ => true,
    }
}

pub fn perform<K: Kernel + ?Sized>(kernel: &mut K, ask: Ask) -> Event {
    if matches!(ask, Ask::GoalContinue)
        && let Ok(crate::kernel::Wakeup::Pending(_)) = kernel.pending_wakeup()
    {
        return Event::KernelReply {
            ask,
            result: Err(super::goal::WAKEUP_HOLDS_LOOP.to_string()),
        };
    }
    if let Ask::SessionTitle { epoch, id } = ask {
        let title = super::sessions::current_title(kernel, id.as_deref());
        return Event::SessionTitle { epoch, title };
    }
    if let Ask::RouteRefresh { epoch } = ask {
        let route = bound_route(&*kernel);
        return Event::KernelReply {
            ask: Ask::RouteRefresh { epoch },
            result: Ok(Reply::Json(route)),
        };
    }
    if matches!(ask, Ask::Rewind) {
        return Event::Rewound(super::oversize::rewind(kernel));
    }
    if let Ask::RenameSession {
        session_id,
        custom_title,
        folder,
    } = ask
    {
        let active_match =
            folder.is_none() && kernel.resume_id().as_deref() == Some(session_id.as_str());
        let result = kernel.rename_session_in(folder.as_deref(), &session_id, &custom_title);
        return Event::SessionRenamed {
            active_match,
            result,
        };
    }
    if let Ask::Mode(Some(mode)) = &ask {
        let result = kernel
            .set_permission_mode(mode)
            .map(|()| Reply::Json(String::new()));
        return Event::KernelReply { ask, result };
    }
    if let Ask::Rebind {
        provider,
        model,
        effort,
        ..
    } = &ask
    {
        let result = match model {
            None if provider == "metask" => Ok(match kernel.adopt_metask_sign_out() {
                crate::kernel::MetaskSignOut::Kept => Reply::Done,
                crate::kernel::MetaskSignOut::Switched(label) => Reply::Json(
                    serde_json::json!({ "switched": label, "route": bound_route(&*kernel) })
                        .to_string(),
                ),
                crate::kernel::MetaskSignOut::Unbound(text) => {
                    Reply::Json(serde_json::json!({ "unbound": text }).to_string())
                }
            }),
            None => kernel.adopt_login(provider).map(|moved| {
                if moved {
                    Reply::Json(bound_route(&*kernel))
                } else {
                    Reply::Done
                }
            }),
            _ => kernel
                .rebind(provider, model.as_deref(), effort.as_deref())
                .map(|()| Reply::Json(bound_route(&*kernel))),
        };
        return Event::KernelReply { ask, result };
    }
    let mut ask = ask;
    if let Ask::UseModel { route, .. } = &mut ask {
        *route = kernel
            .route_summary()
            .map(|on| crate::commands::model::RouteChannel {
                provider: on.provider,
                channel: on.channel,
            });
    }
    let mut call = ask.call();
    let result = kernel.call(&call);
    if let (
        Ask::Slot {
            slot: crate::kernel::Slot::LoginSubmit,
            request,
            ..
        },
        Call::Json(_, sent),
    ) = (&mut ask, &mut call)
    {
        scrub(request);
        scrub(sent);
    }
    Event::KernelReply { ask, result }
}

pub fn starts_turn(ask: &Ask) -> bool {
    matches!(
        ask,
        Ask::GoalContinue
            | Ask::Retry
            | Ask::Compact
            | Ask::Skill { .. }
            | Ask::TeamworkInterview(_)
            | Ask::Slot {
                slot: crate::kernel::Slot::TeamworkPrepare
                    | crate::kernel::Slot::TeamworkInterview
                    | crate::kernel::Slot::TeamworkStart,
                ..
            }
    )
}

pub fn prepare_offers_refresh<K: Kernel + ?Sized>(state: &mut UiState, kernel: &K) {
    let endpoint = kernel.metask_refresh_endpoint().or_else(|| {
        state
            .is_metask_route()
            .then(|| state.route_endpoint.clone())
            .flatten()
    });
    if let Some(url) = endpoint {
        super::proxy_notice::note_outbound_url(state, &url);
    }
}

pub fn prepare_turn<K: Kernel + ?Sized>(state: &mut UiState, kernel: &mut K) {
    let route = kernel.route_summary();
    if state.info.unbound.is_none() {
        let endpoint = route
            .as_ref()
            .map(|r| r.endpoint.clone())
            .or_else(|| state.route_endpoint.clone());
        if let Some(url) = endpoint {
            super::proxy_notice::note_outbound_url(state, &url);
        }
    }
    let active_offer_id = kernel
        .current_offer()
        .or_else(|| route.as_ref().and_then(|r| r.offer_id.clone()))
        .or_else(|| state.offer_in_use.clone());
    let active_key = route
        .as_ref()
        .map(|r| super::model_picker::ModelKey::new(&r.provider, &r.model))
        .or_else(|| state.current_model_key());
    let wants_chat = route
        .as_ref()
        .map(|r| r.endpoint.ends_with("/chat/completions"))
        .unwrap_or_else(|| {
            state
                .route_endpoint
                .as_deref()
                .is_some_and(|ep| ep.ends_with("/chat/completions"))
        });

    let live_offer = kernel.model_offers().ok().and_then(|json| {
        let offers = super::model_picker::parse_offers(&json);
        super::reports::find_matching_offer(
            &offers,
            active_offer_id.as_deref(),
            active_key.as_ref(),
            wants_chat,
        )
        .map(|(offer, _)| offer)
    });
    let offer = live_offer
        .filter(super::model_picker::Offer::is_authoritative_metask)
        .or_else(|| {
            state.current_offer.clone().filter(|o| {
                o.is_authoritative_metask()
                    && active_offer_id.as_deref().is_none_or(|id| o.offer_id == id)
                    && active_key
                        .as_ref()
                        .is_none_or(|k| super::model_picker::ModelKey::of(o) == *k)
            })
        });

    let Some(offer) = offer else {
        return;
    };

    let disallowed = match route.as_ref() {
        Some(r) => r
            .effort
            .as_deref()
            .is_some_and(|effort| !offer.allows_effort(effort)),
        None => {
            state
                .effort
                .as_deref()
                .is_some_and(|effort| !offer.allows_effort(effort))
                || (state.effort.is_none()
                    && state.stale_kernel_offer.as_deref() == Some(offer.offer_id.as_str()))
        }
    };

    if !disallowed {
        return;
    }

    if let Some(key) = active_key {
        state.remembered_efforts.remove(&key);
    }
    if kernel
        .call(&Call::Json(
            crate::kernel::Slot::SetReasoningEffort,
            r#"{"reasoning_effort":null}"#.to_string(),
        ))
        .is_ok()
    {
        state.effort = None;
        state.stale_kernel_offer = None;
    } else {
        state.stale_kernel_offer = Some(offer.offer_id);
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContextReading {
    pub model: Option<String>,
    pub estimated_tokens: u64,
    pub window_tokens: Option<u64>,
}

pub fn parse_context_reading(json: &str) -> Option<ContextReading> {
    let value: serde_json::Value = serde_json::from_str(json).ok()?;
    let reading = &value["context"];
    let estimated_tokens = reading["estimated_tokens"].as_u64()?;
    let window_tokens = reading["window_tokens"].as_u64().filter(|&w| w > 0);
    let model = value["model"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    Some(ContextReading {
        model,
        estimated_tokens,
        window_tokens,
    })
}

pub fn describe_context<K: Kernel + ?Sized>(kernel: &mut K) -> Option<ContextReading> {
    let Ok(Reply::Json(json)) =
        kernel.call(&Call::Json(crate::kernel::Slot::Describe, "{}".into()))
    else {
        return None;
    };
    parse_context_reading(&json)
}

pub fn finish_run<K: Kernel + ?Sized>(kernel: &mut K) -> Option<Event> {
    let reverted = kernel.run_finished().then(|| bound_route(&*kernel));
    let notices = kernel.take_notices();
    let context = describe_context(kernel);
    Some(Event::RunReverted {
        reverted,
        notices,
        context,
    })
}

pub fn scrub(text: &mut String) {
    crate::route::credentials::wipe_bytes(unsafe { text.as_bytes_mut() });
    text.clear();
}

pub fn bound_route<K: Kernel + ?Sized>(kernel: &K) -> String {
    let info = kernel.session_info();
    let route = kernel.route_summary();
    serde_json::json!({
        "model": info.model,
        "model_line": info.model_line,
        "offer": kernel.current_offer(),
        "provider": route.as_ref().map(|r| r.provider_name.clone()),
        "provider_id": route.as_ref().map(|r| r.provider.clone()),
        "model_id": route.as_ref().map(|r| r.model.clone()),
        "endpoint": route.as_ref().map(|r| r.endpoint.clone()),
        "credential": route.as_ref().map(|r| r.origin.label()),
        "metask_sign_in": route.as_ref().is_some_and(|r| r.origin == Origin::MetaskSignIn),
        "effort": route.as_ref().and_then(|r| r.effort.clone()),
        "preset": info.preset,
        "failure_route": kernel.failure_route(),
    })
    .to_string()
}

pub const NO_RETRY: &str = "No user message to retry";

pub fn approx_tokens(tokens: u64) -> String {
    if tokens >= 1_000_000 {
        format!("{:.1}M", tokens as f64 / 1_000_000.0)
    } else if tokens >= 1_000 {
        format!("{:.1}K", tokens as f64 / 1_000.0)
    } else {
        tokens.to_string()
    }
}

pub fn compact_report(r: &CompactReport) -> String {
    match r.outcome {
        CompactOutcome::Compacted => {
            crate::l10n::compact_compacted(&r.before_tokens, &r.after_tokens)
        }
        CompactOutcome::NoChange if r.messages == 0 => crate::l10n::compact_none_messages().into(),
        CompactOutcome::NoChange if r.before_tokens > r.threshold => {
            crate::l10n::compact_none_too_few(&r.messages)
        }
        CompactOutcome::NoChange => crate::l10n::compact_none_threshold(
            &r.messages,
            &approx_tokens(r.before_tokens),
            &approx_tokens(r.window_tokens),
            &approx_tokens(r.threshold),
        ),
        CompactOutcome::Degraded => crate::l10n::compact_degraded().into(),
        CompactOutcome::Aborted if r.reason.is_empty() => crate::l10n::compact_cancelled().into(),
        CompactOutcome::Aborted => compact_failure(&r.reason),
    }
}

fn compact_failure(reason: &str) -> String {
    let reason = reason.strip_prefix("compact: ").unwrap_or(reason);
    let reason = reason
        .strip_suffix("; the Conversation is unchanged")
        .unwrap_or(reason);
    let inert = super::lines::inert(reason);
    if reason.contains("checkpoint budget") {
        crate::l10n::compact_failed(&inert)
    } else {
        crate::l10n::compact_failed_retry(&inert)
    }
}

fn result(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

pub fn reply(state: &mut UiState, ask: Ask, outcome: Result<Reply, String>) -> Vec<Effect> {
    match ask {
        Ask::Viewer => match outcome {
            Ok(Reply::Messages(messages)) => {
                state.viewer = Some(super::viewer::Viewer::build(&messages, state.width));
                vec![Effect::RedrawNow]
            }
            Ok(_) => Vec::new(),
            Err(err) => result(state, CellKind::ResultDanger, &err),
        },
        Ask::Retry => match outcome {
            Ok(_) => {
                state.start_generating();
                vec![Effect::RedrawNow]
            }
            Err(err) if err.contains("no_user_message") || err.contains("no user message") => {
                result(state, CellKind::ResultWarn, NO_RETRY)
            }
            Err(err) => result(state, CellKind::ResultDanger, &err),
        },
        Ask::Compact => match outcome {
            Ok(Reply::Done) => {
                state.start_compacting();
                vec![Effect::RedrawNow]
            }
            Ok(Reply::Compact(report)) => {
                match report.outcome {
                    CompactOutcome::Compacted | CompactOutcome::Degraded => {
                        state.context_tokens = report.after_tokens;
                    }
                    CompactOutcome::NoChange => {
                        if report.after_tokens > 0 {
                            state.context_tokens = report.after_tokens;
                        } else if report.before_tokens > 0 || report.messages == 0 {
                            state.context_tokens = report.before_tokens;
                        }
                    }
                    CompactOutcome::Aborted => {}
                }
                if report.window_tokens > 0 {
                    state.context_window = Some(report.window_tokens);
                }
                let text = compact_report(&report);
                let kind = match report.outcome {
                    CompactOutcome::Degraded => CellKind::ResultWarn,
                    CompactOutcome::Aborted if !report.reason.is_empty() => CellKind::ResultDanger,
                    _ => CellKind::CommandResult,
                };
                result(state, kind, &text)
            }
            Ok(_) => Vec::new(),
            Err(err) => result(
                state,
                CellKind::ResultDanger,
                &crate::l10n::compact_rpc_failed(&err),
            ),
        },
        Ask::SessionsQuery(q) => match outcome {
            Ok(Reply::Json(json)) => super::sessions::listed(state, &q.query, &json),
            Ok(_) if state.start.choosing() => {
                super::sessions::unlisted(state, super::sessions::NO_LIST)
            }
            Ok(_) => Vec::new(),
            Err(err) => {
                state.share.list_notice = None;
                if state.start.choosing() {
                    return super::sessions::unlisted(state, &err);
                }
                result(
                    state,
                    CellKind::ResultDanger,
                    &super::sessions::unlisted_line(&err),
                )
            }
        },
        Ask::RenameSession { .. } | Ask::Rewind => Vec::new(),
        Ask::Resume {
            id,
            line,
            title,
            untitled,
        } => match outcome {
            Ok(Reply::Messages(messages)) => {
                let mut fx = super::sessions::resumed(state, &line, &messages, untitled);
                if title.is_some() {
                    state.session_title = title;
                } else {
                    fx.push(Effect::Kernel(Ask::SessionTitle {
                        epoch: state.session_epoch,
                        id: Some(id),
                    }));
                }
                fx
            }
            Ok(_) => Vec::new(),
            Err(err) => super::sessions::not_opened(state, &id, &line, &err),
        },
        Ask::Goal(call) => super::goal::reply(state, &call, outcome),
        Ask::GoalRun(n) => super::goal::run_reply(state, n, outcome),
        Ask::Mode(None) => {
            let mode = match &outcome {
                Ok(Reply::Json(json)) => serde_json::from_str::<serde_json::Value>(json)
                    .ok()
                    .and_then(|v| v["permission_mode"].as_str().map(str::to_string))
                    .unwrap_or_else(|| state.info.permission_mode.clone()),
                _ => state.info.permission_mode.clone(),
            };
            let text = crate::l10n::mode_current(&crate::permission_mode::shown_title(&mode));
            result(state, CellKind::CommandResult, &text)
        }
        Ask::Mode(Some(mode)) => match outcome {
            Ok(_) => {
                state.info.permission_mode = super::reports::internal_mode(&mode).to_string();
                state.pending_mode = None;
                let text = crate::l10n::mode_changed(&crate::permission_mode::shown_title(&mode));
                result(state, CellKind::CommandResult, &text)
            }
            Err(err) if err.starts_with(super::BUSY) => {
                let internal = super::reports::internal_mode(&mode);
                if internal == state.info.permission_mode {
                    state.pending_mode = None;
                    let text = format!(
                        "permission mode is already {}",
                        crate::permission_mode::title(internal)
                    );
                    result(state, CellKind::CommandResult, &text)
                } else {
                    state.pending_mode = Some(internal.to_string());
                    let text = format!(
                        "Will switch permission mode to {} after the current action finishes.",
                        crate::permission_mode::title(internal)
                    );
                    result(state, CellKind::Notice, &text)
                }
            }
            Err(err) => result(state, CellKind::ResultDanger, &err),
        },
        Ask::UseModel { selector, route } => crate::commands::model::resolved(
            state,
            selector,
            route.as_ref(),
            outcome.map(|reply| match reply {
                Reply::Json(json) => json,
                _ => String::new(),
            }),
        ),
        Ask::Slot { purpose, .. } | Ask::Rebind { purpose, .. } => {
            super::reports::reply(state, purpose, outcome)
        }
        Ask::Skill { name, .. } => match outcome {
            Ok(_) => {
                state.start_generating();
                vec![Effect::RedrawNow]
            }
            Err(err) => result(
                state,
                CellKind::ResultDanger,
                &format!("/{name}: skill activation failed: {err}"),
            ),
        },
        Ask::TeamworkInterview(_) => super::teamwork::interview_started(state, outcome.map(|_| ())),
        Ask::GoalContinue => match outcome {
            Ok(_) => {
                if let Some(left) = state.loop_remaining {
                    state.transcript.push(
                        CellKind::ResultDim,
                        &format!("[loop continuation: {left} remaining]"),
                    );
                    state.transcript.scroll_to_bottom();
                }
                state.start_generating();
                vec![Effect::RedrawNow]
            }
            Err(err) if err == super::goal::WAKEUP_HOLDS_LOOP => super::goal::held_by_wakeup(state),
            Err(err) => super::goal::stop_loop_after_failure(state, Some(&err)),
        },
        Ask::GoalRefresh { epoch } => {
            if epoch == state.session_epoch
                && let Ok(Reply::Json(json)) = outcome
            {
                state.goal_status = super::goal::decode(&json).map(|g| g.status);
            }
            Vec::new()
        }
        Ask::RouteRefresh { epoch } => {
            if epoch == state.session_epoch
                && let Ok(Reply::Json(json)) = outcome
                && route_changed(state, &json)
            {
                let reload = super::reports::adopt_route(state, &json);
                return vec![reload, Effect::Redraw];
            }
            Vec::new()
        }
        Ask::SessionTitle { .. } => Vec::new(),
    }
}

pub fn perform_switch_folder<K: Kernel + ?Sized>(
    state: &UiState,
    kernel: &mut K,
    folder: &str,
    folder_label: String,
    target: crate::kernel::OpenTarget,
) -> Event {
    let result = kernel
        .switch_folder(std::path::Path::new(folder), &target)
        .map(|outcome| {
            let info = kernel.session_info();
            let home = state.permission_places.home.clone();
            let permission_places = super::settings::PermissionPlaces::discover(
                std::path::Path::new(&info.cwd),
                home.clone(),
            )
            .with_cli(state.permission_places.cli.clone());
            let route = kernel.route_summary();
            let offer_in_use = kernel.current_offer();
            let failure_route = kernel.failure_route();
            let offers_json = kernel.model_offers().ok();
            let skills_bound = super::skills::catalog_request(
                &info.cwd,
                home.as_deref(),
                state.state_root.as_deref(),
            )
            .map(|request| {
                kernel
                    .call(&Call::Json(crate::kernel::Slot::SkillBind, request))
                    .and_then(|reply| match reply {
                        Reply::Json(json) => Ok(json),
                        _ => Err("InvalidResponse".to_string()),
                    })
            });
            let goal_json = if outcome.deferred_target.is_none() {
                kernel
                    .call(&Call::Goal(GoalCall::Get))
                    .ok()
                    .and_then(|reply| match reply {
                        Reply::Json(json) => Some(json),
                        _ => None,
                    })
            } else {
                None
            };
            Box::new(super::SwitchedFolder {
                start_model_source: kernel.start_model_source(),
                has_endpoint_override: kernel.has_endpoint_override(),
                info,
                messages: outcome.messages,
                deferred_target: outcome.deferred_target,
                permission_places,
                route,
                offer_in_use,
                failure_route,
                offers_json,
                skills_bound,
                goal_json,
            })
        });
    Event::FolderSwitched {
        folder_label,
        target,
        result,
    }
}

fn route_changed(state: &UiState, json: &str) -> bool {
    let Ok(v) = serde_json::from_str::<serde_json::Value>(json) else {
        return false;
    };
    let model = v["model"].as_str();
    let model_line = v["model_line"].as_str();
    let offer = v["offer"].as_str();
    let provider = v["provider"].as_str();
    let route_model = match (
        v["provider_id"].as_str().filter(|s| !s.is_empty()),
        v["model_id"].as_str().filter(|s| !s.is_empty()),
    ) {
        (Some(p), Some(m)) => Some(super::model_picker::ModelKey::new(p, m)),
        _ => None,
    };
    let endpoint = v["endpoint"].as_str();
    let credential = v["credential"].as_str();
    let effort = v["effort"].as_str().filter(|e| !e.is_empty());
    if route_model.is_none() {
        return false;
    }
    model.is_some_and(|m| m != state.info.model)
        || model_line.is_some_and(|l| l != state.info.model_line)
        || offer != state.offer_in_use.as_deref()
        || provider != state.route_provider.as_deref()
        || route_model != state.route_model
        || endpoint != state.route_endpoint.as_deref()
        || credential != state.credential_label.as_deref()
        || effort != state.effort.as_deref()
}

pub fn push_spans(state: &mut UiState, rows: Vec<crate::text::markdown::Spans>) {
    use crate::transcript::Logical;
    use crate::transcript::Wrap;
    let lines = rows
        .into_iter()
        .enumerate()
        .map(|(i, spans)| {
            let lead = if i == 0 { "  ⎿  " } else { "     " };
            Logical::spans(lead, "     ", crate::view::theme::dim(), spans, Wrap::Word)
        })
        .collect();
    state
        .transcript
        .push_cell(crate::transcript::Cell::lines(lines));
    state.transcript.scroll_to_bottom();
}
