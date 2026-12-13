use super::Effect;
use super::Event;
use super::UiState;
use crate::kernel::Call;
use crate::kernel::CompactOutcome;
use crate::kernel::CompactReport;
use crate::kernel::GoalCall;
use crate::kernel::Kernel;
use crate::kernel::Reply;
use crate::kernel::event::SavedMessage;
use crate::route::credentials::Origin;
use crate::transcript::CellKind;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Ask {
    Viewer,
    EditList,
    Edit {
        position: u64,
        text: String,
        label: String,
    },
    Retry,
    Compact,
    Sessions(String),
    Resume {
        id: String,
        line: String,
    },
    Goal(GoalCall),
    GoalRun(u32),
    GoalContinue,
    GoalRefresh {
        epoch: u64,
    },
    Skill {
        name: String,
        run: crate::kernel::SkillRun,
    },
    LoopStatus,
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
            Ask::Viewer | Ask::EditList => Call::Conversation,
            Ask::Edit { position, .. } => Call::Rewind(*position),
            Ask::Retry => Call::Retry,
            Ask::Compact => Call::Compact,
            Ask::Sessions(_) => Call::ListSessions,
            Ask::Resume { id, .. } => Call::Resume(id.clone()),
            Ask::Goal(goal) => Call::Goal(goal.clone()),
            Ask::GoalRun(_) => Call::Goal(GoalCall::Get),
            Ask::GoalContinue => Call::GoalContinue,
            Ask::GoalRefresh { .. } => Call::Goal(GoalCall::Get),
            Ask::Skill { run, .. } => Call::RunSkill(run.clone()),
            Ask::LoopStatus => Call::Goal(GoalCall::Get),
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

pub fn perform<K: Kernel + ?Sized>(kernel: &mut K, ask: Ask) -> Event {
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

pub fn prepare_turn<K: Kernel + ?Sized>(state: &mut UiState, kernel: &mut K) {
    let route = kernel.route_summary();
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
    let context = describe_context(kernel);
    Some(Event::RunReverted { reverted, context })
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

pub const EDIT_USAGE: &str =
    "usage: /edit <message number> <new text> (`/edit` alone lists the messages you can edit)";
pub const NO_RETRY: &str = "No user message to retry";

pub fn edit_refusal(name: &str) -> &'static str {
    match name {
        "MissingEditText" => EDIT_USAGE,
        "InvalidPosition" => {
            "edit refused: the message number must be a positive whole number (InvalidPosition)"
        }
        "PositionOutOfRange" => {
            "edit refused: there is no message at that position (PositionOutOfRange)"
        }
        "NotUserMessage" => {
            "edit refused: that message is not one you wrote; only your own messages can be edited (NotUserMessage)"
        }
        "PositionCompacted" => {
            "edit refused: that message was compacted into a summary, so the context before it cannot be reconstructed (PositionCompacted)"
        }
        _ => "",
    }
}

pub fn parse_edit(args: &str) -> Result<(u64, String, String), &'static str> {
    let trimmed = args.trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'));
    let Some(split) = trimmed.find([' ', '\t', '\r', '\n']) else {
        return Err("MissingEditText");
    };
    let text = trimmed[split..].trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'));
    if text.is_empty() {
        return Err("MissingEditText");
    }
    let number = &trimmed[..split];
    match number.parse::<u64>() {
        Ok(n) if n > 0 && number.bytes().all(|b| b.is_ascii_digit()) => {
            Ok((n, text.to_string(), number.to_string()))
        }
        _ => Err("InvalidPosition"),
    }
}

pub fn is_user_prompt(m: &SavedMessage) -> bool {
    m.role == "user"
        && m.origin == "participant"
        && !m.blocks.is_empty()
        && m.blocks
            .iter()
            .all(|b| b.kind == "text" || b.kind == "image")
}

fn prefix_end(text: &str, max: usize) -> usize {
    if text.len() <= max {
        return text.len();
    }
    let mut end = max;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    end
}

pub fn editable_messages(messages: &[SavedMessage]) -> String {
    const PREVIEW_BYTES: usize = 72;
    let mut out = String::new();
    let mut listed = 0;
    for m in messages {
        if !is_user_prompt(m) {
            continue;
        }
        listed += 1;
        let text = m
            .blocks
            .iter()
            .filter(|b| b.kind == "text" && !b.host_injected)
            .map(|b| super::strip_host_context(&b.text))
            .find(|t| !t.trim().is_empty())
            .unwrap_or("");
        let images = m.blocks.iter().filter(|b| b.kind == "image").count();
        let body = text.trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'));
        let first_line =
            body[..body.find('\n').unwrap_or(body.len())].trim_end_matches([' ', '\t', '\r']);
        let end = prefix_end(first_line, PREVIEW_BYTES);
        let more = end < first_line.len() || first_line.len() < body.len();
        out.push_str(&format!(
            "  {:>4}  {}{}",
            m.index + 1,
            &first_line[..end],
            if more { " …" } else { "" }
        ));
        if images > 0 {
            out.push_str(&format!(
                " [{images} image{}]",
                if images == 1 { "" } else { "s" }
            ));
        }
        out.push('\n');
    }
    if listed == 0 {
        out.push_str("No messages of yours to edit yet.");
    } else {
        out.push_str(EDIT_USAGE);
    }
    out
}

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
        CompactOutcome::Compacted => format!(
            "Compacted the conversation: {} → {} context tokens.",
            r.before_tokens, r.after_tokens
        ),
        CompactOutcome::NoChange if r.messages == 0 => "Nothing to compact: 0 messages.".into(),
        CompactOutcome::NoChange if r.before_tokens > r.threshold => format!(
            "Nothing to compact: {} messages, too few to compact.",
            r.messages
        ),
        CompactOutcome::NoChange => format!(
            "Nothing to compact: {} messages use about {} of {} tokens, and /compact acts past {}. Nearer the limit, metacodes compacts on its own and keeps a summary.",
            r.messages,
            approx_tokens(r.before_tokens),
            approx_tokens(r.window_tokens),
            approx_tokens(r.threshold)
        ),
        CompactOutcome::Degraded => {
            "Compaction fell back to dropping older messages; the summary could not be made.".into()
        }
        CompactOutcome::Aborted => "Compaction was interrupted; nothing changed.".into(),
    }
}

fn error_name(err: &str) -> &str {
    let head = err.split(':').next().unwrap_or(err).trim();
    for name in ["PositionOutOfRange", "NotUserMessage", "PositionCompacted"] {
        if head == name || err.contains(name) {
            return name;
        }
    }
    head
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
        Ask::EditList => match outcome {
            Ok(Reply::Messages(messages)) => {
                let text = editable_messages(&messages);
                result(state, CellKind::CommandResult, &text)
            }
            Ok(_) => Vec::new(),
            Err(err) => result(state, CellKind::ResultDanger, &err),
        },
        Ask::Edit { text, label, .. } => match outcome {
            Ok(_) => {
                state.transcript.push(
                    CellKind::ResultDim,
                    &format!("Rewound to your message {label}; rerunning with the edited text."),
                );
                state.transcript.scroll_to_bottom();
                state.start_generating();
                vec![
                    super::reports::ask(
                        super::reports::Purpose::RefreshContext,
                        crate::kernel::Slot::Describe,
                        "{}".into(),
                    ),
                    Effect::RunInput(text),
                    Effect::RedrawNow,
                ]
            }
            Err(err) => {
                let refusal = edit_refusal(error_name(&err));
                let text = if refusal.is_empty() {
                    format!("error: {}", error_name(&err))
                } else {
                    refusal.to_string()
                };
                result(state, CellKind::ResultWarn, &text)
            }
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
                let kind = if report.outcome == CompactOutcome::Degraded {
                    CellKind::ResultWarn
                } else {
                    CellKind::CommandResult
                };
                result(state, kind, &text)
            }
            Ok(_) => Vec::new(),
            Err(err) => result(
                state,
                CellKind::ResultDanger,
                &format!("/compact failed: {err}"),
            ),
        },
        Ask::Sessions(arg) => match outcome {
            Ok(Reply::Json(json)) => super::sessions::listed(state, &arg, &json),
            Ok(_) => Vec::new(),
            Err(err) => result(
                state,
                CellKind::CommandResult,
                &format!("listSessions failed: {err}"),
            ),
        },
        Ask::Resume { line, .. } => match outcome {
            Ok(Reply::Messages(messages)) => super::sessions::resumed(state, &line, &messages),
            Ok(_) => Vec::new(),
            Err(err) => result(
                state,
                CellKind::CommandResult,
                &format!(
                    "load failed: {} (session state unchanged)",
                    error_name(&err)
                ),
            ),
        },
        Ask::Goal(call) => super::goal::reply(state, &call, outcome),
        Ask::GoalRun(n) => super::goal::run_reply(state, n, outcome),
        Ask::LoopStatus => match outcome {
            Ok(Reply::Json(json)) => {
                let goal = super::goal::decode(&json);
                state.goal_status = goal.as_ref().map(|g| g.status.clone());
                let text = super::goal::loop_status(state, goal.as_ref());
                result(state, CellKind::CommandResult, &text)
            }
            Ok(_) => Vec::new(),
            Err(err) => result(state, CellKind::ResultDanger, &err),
        },
        Ask::Mode(None) => {
            let mode = match &outcome {
                Ok(Reply::Json(json)) => serde_json::from_str::<serde_json::Value>(json)
                    .ok()
                    .and_then(|v| v["permission_mode"].as_str().map(str::to_string))
                    .unwrap_or_else(|| state.info.permission_mode.clone()),
                _ => state.info.permission_mode.clone(),
            };
            let text = format!("permission mode: {}", super::reports::canonical_mode(&mode));
            result(state, CellKind::CommandResult, &text)
        }
        Ask::Mode(Some(mode)) => match outcome {
            Ok(_) => {
                state.info.permission_mode = super::reports::internal_mode(&mode).to_string();
                state.pending_mode = None;
                let text = format!(
                    "permission mode → {}",
                    super::reports::canonical_mode(&mode)
                );
                result(state, CellKind::CommandResult, &text)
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
                state.start_generating();
                vec![Effect::RedrawNow]
            }
            Err(_) => {
                state.loop_remaining = None;
                Vec::new()
            }
        },
        Ask::GoalRefresh { epoch } => {
            if epoch == state.session_epoch
                && let Ok(Reply::Json(json)) = outcome
            {
                state.goal_status = super::goal::decode(&json).map(|g| g.status);
            }
            Vec::new()
        }
    }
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
