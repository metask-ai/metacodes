use std::path::Path;

use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Span;
use serde_json::Value;

use super::Effect;
use super::UiState;
use crate::kernel::Reply;
use crate::kernel::Slot;
use crate::text::markdown::Spans;
use crate::transcript::CellKind;
use crate::view::theme;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Purpose {
    Status,
    RefreshContext,
    Agents,
    Hooks,
    Mcp,
    McpLive(String),
    McpReconnect(Option<String>),
    McpProgress,
    Effort(Option<String>),
    ReconcileEffort {
        offer_id: String,
        previous: Option<String>,
    },
    AddDir(String),
    Kg,
    KgPlanRoot,
    KgPlan,
    KgSync,
    SkillCatalog,
    SkillStates(super::skills::Catalog),
    SkillSaved(usize),
    LogoutResolve(String),
    Logout,
    Providers,
    ProviderRemoveRevision(String),
    ProviderRemoved(String),
    LoginProviders(super::login::LoginArgs),
    LoginBegun(Option<crate::route::credentials::Secret>),
    KeyGranted(super::login::Granted),
    LoginSubmitted,
    LoginPolled,
    LoginCancelled,
    MenuRows,
    MetaskStatus(super::metask::MetaskArgs),
    MetaskBegun,
    MetaskSubmitted,
    MetaskPolled,
    MetaskCancelled,
    MetaskStored,
    MetaskBound,
    MetaskRolledBack(String),
    MetaskCompleted,
    MetaskStoredChat,
    MetaskChatBound(String),
    MetaskChatDefault(String),
    Rebound(String),
    LoggedOut(String),
    MetaskSignedOut,
    LogoutVariables(String),
    KeyShadow(String),
    AliasList,
    McpReconnectWhy(String),
    AliasUse(String),
    TeamworkStatus(String),
    TeamworkPrepared,
    TeamworkStarted,
    TeamworkBoard,
}

pub const EFFORT_LEVELS: &[&str] = &["none", "minimal", "low", "medium", "high", "xhigh", "max"];
pub const HOOK_EVENTS: &[&str] = &[
    "PreToolUse",
    "PostToolUse",
    "Stop",
    "PreCompact",
    "PostCompact",
];
pub const HOOK_SOURCES: &str = "<project>/.claude/settings.json and ~/.claude/settings.json";
pub const NO_KEYBOARD_ENHANCEMENT_ENV: &str = "METACODES_NO_KEYBOARD_ENHANCEMENT";

pub fn parse_effort(text: &str) -> Option<&'static str> {
    let lower = text.to_ascii_lowercase();
    match lower.as_str() {
        "none" | "off" => Some("none"),
        "minimal" => Some("minimal"),
        "low" => Some("low"),
        "medium" | "med" => Some("medium"),
        "high" => Some("high"),
        "xhigh" => Some("xhigh"),
        "max" => Some("max"),
        _ => None,
    }
}

pub fn is_known_effort_token(text: &str) -> bool {
    let lower = text.trim().to_ascii_lowercase();
    lower == "default" || lower == "on" || parse_effort(&lower).is_some()
}

pub fn parse_effort_for(state: &UiState, text: &str) -> Option<super::EffortSetting> {
    let lower = text.trim().to_ascii_lowercase();
    if lower == "default" {
        return Some(super::EffortSetting::Default);
    }
    if lower == "on" {
        return state
            .current_effort_control()
            .filter(|spec| super::model_picker::is_thinking_switch(spec))
            .map(|_| super::EffortSetting::Level("medium".to_string()));
    }
    let parsed = parse_effort(&lower)?;
    if let Some(allowed) = &state.effort_levels {
        let matched = allowed.iter().find(|v| v.eq_ignore_ascii_case(parsed))?;
        return Some(super::EffortSetting::Level(matched.clone()));
    }
    Some(super::EffortSetting::Level(parsed.to_string()))
}

pub fn effort_label<'a>(state: &UiState, value: &'a str) -> &'a str {
    if let Some(spec) = state.current_effort_control() {
        return super::model_picker::control_value_label(spec, value);
    }
    if value.eq_ignore_ascii_case("none") {
        "off"
    } else {
        value
    }
}

pub fn effort_choices(levels: &[String]) -> String {
    if levels.is_empty() {
        return "The current model takes no reasoning level to choose.".to_string();
    }
    let labels: Vec<&str> = levels
        .iter()
        .map(|v| {
            if v.eq_ignore_ascii_case("none") {
                "off"
            } else {
                v.as_str()
            }
        })
        .collect();
    format!("Usage: /effort <{}>", labels.join("|"))
}

pub fn effort_choices_for(state: &UiState) -> String {
    if let Some(spec) = state.current_effort_control() {
        if super::model_picker::is_thinking_switch(spec) {
            return "Usage: /effort <default|off|on>".to_string();
        }
        if super::model_picker::is_disable_only(spec) {
            return "Usage: /effort <default|off>".to_string();
        }
        let labels: Vec<String> = spec
            .values
            .iter()
            .map(|v| super::model_picker::control_value_label(spec, v).to_string())
            .collect();
        return effort_choices(&labels);
    }
    effort_choices(&effort_levels(state))
}

pub fn effort_levels(state: &UiState) -> Vec<String> {
    state
        .effort_levels
        .clone()
        .unwrap_or_else(|| EFFORT_LEVELS.iter().map(|s| s.to_string()).collect())
}

pub fn find_matching_offer(
    offers: &[super::model_picker::Offer],
    offer_in_use: Option<&str>,
    route_model: Option<&super::model_picker::ModelKey>,
    wants_chat: bool,
) -> Option<(super::model_picker::Offer, bool)> {
    if let Some(found) = offers
        .iter()
        .find(|o| offer_in_use.is_some_and(|id| o.offer_id == id))
    {
        return Some((found.clone(), false));
    }
    let key = route_model?;
    offers
        .iter()
        .find(|o| {
            super::model_picker::ModelKey::of(o) == *key
                && (o.protocol == "openai_chat") == wants_chat
        })
        .or_else(|| {
            offers
                .iter()
                .find(|o| super::model_picker::ModelKey::of(o) == *key)
        })
        .map(|found| (found.clone(), true))
}

pub fn adopt_offers(state: &mut UiState, json: &str) {
    let offers = super::model_picker::parse_offers(json);
    let wants_chat = state
        .route_endpoint
        .as_deref()
        .is_some_and(|ep| ep.ends_with("/chat/completions"));
    let (current, matched_by_route) = match find_matching_offer(
        &offers,
        state.offer_in_use.as_deref(),
        state.route_model.as_ref(),
        wants_chat,
    ) {
        Some((offer, by_route)) => (Some(offer), by_route),
        None => (
            offers
                .iter()
                .find(|o| o.is_default)
                .filter(|_| state.route_provider.is_none() && state.info.unbound.is_none())
                .cloned(),
            false,
        ),
    };
    if matched_by_route && let Some(offer) = &current {
        state.offer_in_use = Some(offer.offer_id.clone());
    }
    state.effort_levels = current.as_ref().map(|o| {
        o.controls
            .iter()
            .find(|c| c.id == "reasoning_effort")
            .map(|c| c.values.clone())
            .unwrap_or_default()
    });
    if state.route_model.is_none()
        && let Some(offer) = &current
    {
        state.route_model = Some(super::model_picker::ModelKey::of(offer));
    }
    let offer_changed = state
        .current_offer
        .as_ref()
        .map(|o| (o.offer_id.as_str(), o.context_window))
        != current
            .as_ref()
            .map(|o| (o.offer_id.as_str(), o.context_window));
    state.current_offer = current;
    if offer_changed {
        state.context_window = None;
    }
}

pub fn reconcile_current_offer(state: &mut UiState) -> Vec<Effect> {
    let Some(offer) = state.current_offer.as_ref() else {
        return Vec::new();
    };
    if !offer.is_authoritative_metask() {
        return Vec::new();
    }
    let Some(active) = state.effort.as_deref() else {
        return Vec::new();
    };
    if offer.allows_effort(active) {
        return Vec::new();
    }
    let offer_id = offer.offer_id.clone();
    let previous = active.to_string();
    state.effort = None;
    state.stale_kernel_offer = Some(offer_id.clone());
    if let Some(key) = state.current_model_key() {
        state.remembered_efforts.remove(&key);
    }
    if state.is_generating() {
        return Vec::new();
    }
    vec![reconcile_effort_clear_request(offer_id, Some(previous))]
}

#[must_use]
pub fn adopt_route(state: &mut UiState, json: &str) -> Effect {
    let v: Value = serde_json::from_str(json).unwrap_or(Value::Null);
    let prev_model = state.info.model.clone();
    let prev_offer = state.current_offer.as_ref().map(|o| o.offer_id.clone());
    let prev_route_model = state.route_model.clone();
    if let Some(model) = v["model"].as_str() {
        state.info.model = model.to_string();
    }
    if let Some(line) = v["model_line"].as_str() {
        state.info.model_line = line.to_string();
    }
    state.offer_in_use = v["offer"].as_str().map(str::to_string);
    if state.current_offer.as_ref().map(|o| o.offer_id.as_str()) != state.offer_in_use.as_deref() {
        state.current_offer = None;
        state.effort_levels = None;
    }
    state.route_provider = v["provider"].as_str().map(str::to_string);
    state.route_model = match (
        v["provider_id"].as_str().filter(|s| !s.is_empty()),
        v["model_id"].as_str().filter(|s| !s.is_empty()),
    ) {
        (Some(provider), Some(model)) => Some(super::model_picker::ModelKey::new(provider, model)),
        _ => None,
    };
    if state.info.model != prev_model
        || state.current_offer.as_ref().map(|o| o.offer_id.as_str()) != prev_offer.as_deref()
        || state.route_model != prev_route_model
    {
        state.context_window = None;
    }
    state.route_endpoint = v["endpoint"].as_str().map(str::to_string);
    state.credential_label = v["credential"].as_str().map(str::to_string);
    state.metask_sign_in = v["metask_sign_in"].as_bool().unwrap_or(false);
    state.effort = v["effort"]
        .as_str()
        .filter(|e| !e.is_empty())
        .map(str::to_string);
    state.info.preset = v["preset"].as_str().map(str::to_string);
    state.failure_route = serde_json::from_value(v["failure_route"].clone()).ok();
    state.set_unbound(None);
    state.info.first_start = false;
    Effect::LoadOffers
}

pub fn sync_remembered_effort(state: &mut UiState) {
    let Some(key) = state.route_model.clone() else {
        return;
    };
    match &state.effort {
        Some(effort) => {
            state.remembered_efforts.insert(key, effort.clone());
        }
        None => {
            state.remembered_efforts.remove(&key);
        }
    }
}

pub fn adopt_fallback_remembered_effort(state: &mut UiState) {
    let Some(key) = state.route_model.clone() else {
        return;
    };
    if let Some(effort) = state.effort.clone() {
        state.remembered_efforts.insert(key, effort);
    }
}

pub fn purge_remembered_efforts_for_provider(state: &mut UiState, provider: &str) {
    if provider.is_empty() {
        return;
    }
    state
        .remembered_efforts
        .retain(|key, _| !key.provider.eq_ignore_ascii_case(provider));
}

pub fn effort_request(effort: Option<&str>) -> Effect {
    ask(
        Purpose::Effort(effort.map(str::to_string)),
        Slot::SetReasoningEffort,
        serde_json::json!({ "reasoning_effort": effort }).to_string(),
    )
}

pub fn reconcile_effort_clear_request(offer_id: String, previous: Option<String>) -> Effect {
    ask(
        Purpose::ReconcileEffort { offer_id, previous },
        Slot::SetReasoningEffort,
        serde_json::json!({ "reasoning_effort": null }).to_string(),
    )
}

pub fn ask(purpose: Purpose, slot: Slot, request: String) -> Effect {
    Effect::Kernel(super::calls::Ask::Slot {
        purpose,
        slot,
        request,
    })
}

fn open_skills(
    state: &mut UiState,
    catalog: Option<super::skills::Catalog>,
    states: Vec<super::skills::SkillState>,
) -> Vec<Effect> {
    state.skills_dialog = Some(super::skills::SkillsDialog::new(catalog, states));
    vec![Effect::Redraw]
}

pub fn close_skills(state: &mut UiState) -> Vec<Effect> {
    let Some(dialog) = state.skills_dialog.take() else {
        return Vec::new();
    };
    let changes = dialog.changes();
    state.close_segment();
    if changes.is_empty() {
        return say(state, CellKind::ResultDim, "No changes");
    }
    if state.is_generating() {
        for (name, skill_state) in changes {
            state.pending_skill_changes.retain(|(n, _)| n != &name);
            state.pending_skill_changes.push((name, skill_state));
        }
        let n = state.pending_skill_changes.len();
        return say(
            state,
            CellKind::Notice,
            &format!(
                "→ {n} skill override{} once this reply finishes",
                if n == 1 { "" } else { "s" }
            ),
        );
    }
    vec![save_skill_changes(state, &changes), Effect::Redraw]
}

pub fn save_skill_changes(
    state: &UiState,
    changes: &[(String, super::skills::SkillState)],
) -> Effect {
    let names = super::skills::bound_names(state);
    ask(
        Purpose::SkillSaved(changes.len()),
        Slot::SkillOverrides,
        super::skills::states_request(&state.info.cwd, changes, &names),
    )
}

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn rows(state: &mut UiState, rows: Vec<Spans>, text: String) -> Vec<Effect> {
    super::calls::push_spans(state, rows);
    if let Some(cell) = state.transcript.cells_mut().last_mut() {
        cell.text = text;
    }
    vec![Effect::Redraw]
}

#[derive(Default)]
pub struct Styled {
    rows: Vec<Spans>,
    text: String,
}

impl Styled {
    pub fn line(&mut self, parts: Vec<(String, Style)>) {
        let mut plain = String::new();
        let mut spans = Spans::new();
        for (t, s) in parts {
            plain.push_str(&t);
            spans.push(Span::styled(t, s));
        }
        if !self.text.is_empty() || !self.rows.is_empty() {
            self.text.push('\n');
        }
        self.text.push_str(&plain);
        self.rows.push(spans);
    }

    pub fn plain(&mut self, text: &str) {
        for line in text.split('\n') {
            self.line(vec![(line.to_string(), Style::default())]);
        }
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn push(self, state: &mut UiState) -> Vec<Effect> {
        rows(state, self.rows, self.text)
    }
}

fn s(text: impl Into<String>) -> (String, Style) {
    (text.into(), Style::default())
}

fn bold(text: impl Into<String>) -> (String, Style) {
    (text.into(), Style::default().add_modifier(Modifier::BOLD))
}

fn dim(text: impl Into<String>) -> (String, Style) {
    (text.into(), theme::dim())
}

fn warn(text: impl Into<String>) -> (String, Style) {
    (text.into(), theme::warn())
}

fn accented(text: impl Into<String>) -> (String, Style) {
    (text.into(), theme::accent())
}

fn colored(text: impl Into<String>, color: ratatui::style::Color) -> (String, Style) {
    (text.into(), Style::default().fg(color))
}

fn str_of<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

fn strings(v: &Value, key: &str) -> Vec<String> {
    v.get(key)
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|x| x.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default()
}

pub fn agents_report(json: &str) -> Styled {
    use ratatui::style::Color;
    let mut out = Styled::default();
    let value: Value = serde_json::from_str(json).unwrap_or(Value::Null);
    let agents = value["agents"].as_array().cloned().unwrap_or_default();
    let failures = value["load_failures"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    if agents.is_empty() && failures.is_empty() {
        out.plain("(no subagents loaded)");
        return out;
    }
    out.line(vec![bold(format!(
        "Available subagents ({})",
        agents.len()
    ))]);
    let origins = [
        ("builtin", "Built-in", Color::Yellow),
        ("personal", "Personal", Color::Reset),
        ("project", "Project", Color::Green),
        ("plugin", "Plugin", Color::Magenta),
        ("cli", "CLI", Color::LightRed),
    ];
    for (tag, label, color) in origins {
        let mut first = true;
        for a in agents.iter().filter(|a| str_of(a, "origin") == tag) {
            if first {
                out.line(vec![]);
                out.line(vec![colored(label, color), s(":")]);
                first = false;
            }
            out.line(vec![
                s("  "),
                bold(str_of(a, "name")),
                s(format!(" — {}", str_of(a, "description"))),
            ]);
            let tools = strings(a, "tools");
            if tools.is_empty() {
                out.line(vec![s("    (inherits parent tools)")]);
            } else {
                out.line(vec![s(format!("    tools: {}", tools.join(", ")))]);
            }
            let disallowed = strings(a, "disallowed_tools");
            if !disallowed.is_empty() {
                out.line(vec![s(format!(
                    "    disallowed: {}",
                    disallowed.join(", ")
                ))]);
            }
            let model = str_of(a, "model");
            if !model.is_empty() && model != "inherit" {
                out.line(vec![s(format!("    model: {model}"))]);
            }
            let mode = str_of(a, "permission_mode");
            if !mode.is_empty() {
                out.line(vec![s(format!("    permissionMode: {mode}"))]);
            }
            let source = str_of(a, "source_path");
            if !source.is_empty() {
                out.line(vec![s("    "), dim(format!("source: {source}"))]);
            }
        }
    }
    let undescribed: Vec<&Value> = agents
        .iter()
        .filter(|a| a["missing_description"].as_bool() == Some(true))
        .collect();
    if !undescribed.is_empty() {
        out.line(vec![]);
        out.line(vec![warn(format!(
            "No description ({}):",
            undescribed.len()
        ))]);
        for a in undescribed {
            out.line(vec![s(format!(
                "  {}: no `description` in {}; the model cannot tell when to delegate to it",
                str_of(a, "name"),
                str_of(a, "source_path")
            ))]);
        }
    }
    if !failures.is_empty() {
        out.line(vec![]);
        out.line(vec![warn(format!("Not loaded ({}):", failures.len()))]);
        for f in &failures {
            out.line(vec![s(format!(
                "  {}: {}",
                str_of(f, "path"),
                str_of(f, "reason")
            ))]);
        }
    }
    out.line(vec![]);
    out.line(vec![s(
        "The model calls these agents through its `Task` tool.",
    )]);
    out
}

struct HookEntry {
    matcher: String,
    commands: Vec<(String, u64)>,
}

fn hook_entries(paths: &[std::path::PathBuf], event: &str) -> Vec<HookEntry> {
    let mut out = Vec::new();
    for path in paths {
        let Ok(text) = std::fs::read_to_string(path) else {
            continue;
        };
        let Ok(value) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        for entry in value["hooks"][event].as_array().into_iter().flatten() {
            let commands = entry["hooks"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|h| h["type"].as_str().unwrap_or("command") == "command")
                .filter_map(|h| {
                    let command = h["command"].as_str()?.to_string();
                    let timeout = h["timeout"].as_u64().unwrap_or(0);
                    Some((command, timeout))
                })
                .collect();
            out.push(HookEntry {
                matcher: entry["matcher"].as_str().unwrap_or("").to_string(),
                commands,
            });
        }
    }
    out
}

pub fn hook_sources(cwd: &Path, home: Option<&Path>) -> Vec<std::path::PathBuf> {
    let mut paths = vec![cwd.join(".claude").join("settings.json")];
    if let Some(home) = home {
        let user = home.join(".claude").join("settings.json");
        if user != paths[0] {
            paths.push(user);
        }
    }
    paths
}

pub fn hooks_report(json: &str, sources: &[std::path::PathBuf]) -> Styled {
    let mut out = Styled::default();
    let value: Value = serde_json::from_str(json).unwrap_or(Value::Null);
    let total: u64 = [
        "pre_tool_use",
        "post_tool_use",
        "stop",
        "pre_compact",
        "post_compact",
    ]
    .iter()
    .map(|k| value[*k].as_u64().unwrap_or(0))
    .sum();
    let problems = value["problems"].as_array().cloned().unwrap_or_default();
    if total == 0 && problems.is_empty() {
        out.plain(&format!(
            "No hooks configured. metacodes reads \"hooks\" from {HOOK_SOURCES}.\nEvents: {}",
            HOOK_EVENTS.join(", ")
        ));
        return out;
    }
    if total > 0 {
        out.line(vec![s(format!("Hooks (from {HOOK_SOURCES}):"))]);
        for event in HOOK_EVENTS {
            let entries = hook_entries(sources, event);
            if entries.is_empty() {
                continue;
            }
            out.line(vec![s("  "), accented(*event)]);
            let tool_event = *event == "PreToolUse" || *event == "PostToolUse";
            for entry in entries {
                let head = if tool_event {
                    format!("[{}] ", entry.matcher)
                } else {
                    String::new()
                };
                for (command, timeout) in &entry.commands {
                    let mut parts = vec![s(format!("    {head}{command}"))];
                    if *timeout > 0 {
                        parts.push(dim(format!(" (timeout {timeout} s)")));
                    }
                    out.line(parts);
                }
                if entry.commands.is_empty() {
                    out.line(vec![s(format!("    {head}")), dim("(no commands)")]);
                }
            }
        }
    } else {
        out.line(vec![s("No hooks loaded.")]);
    }
    if !problems.is_empty() {
        out.line(vec![warn(format!("Problems ({}):", problems.len()))]);
        for p in &problems {
            let location = str_of(p, "location");
            out.line(vec![
                s("  "),
                warn("!"),
                s(format!(
                    " {}{}{}: {}",
                    str_of(p, "source"),
                    if location.is_empty() { "" } else { " " },
                    location,
                    str_of(p, "message")
                )),
            ]);
        }
    }
    out
}

fn origin_label(origin: &str) -> &str {
    match origin {
        "metacodes" | "config" => "metacodes config",
        "claude_user" => "Claude Code user",
        "claude_local" => "Claude Code local",
        "project" | "mcp_json" => "project .mcp.json",
        "codex" => "Codex",
        other => other,
    }
}

pub fn mcp_report(configuration: &str, describe: Option<&str>, state_root: &str) -> Styled {
    use ratatui::style::Color;
    let mut out = Styled::default();
    let config: Value = serde_json::from_str(configuration).unwrap_or(Value::Null);
    let live: Value = describe
        .and_then(|d| serde_json::from_str::<Value>(d).ok())
        .map(|v| v["configured"].clone())
        .unwrap_or(Value::Null);
    let servers = config["servers"].as_array().cloned().unwrap_or_default();
    let pending = config["pending"].as_array().cloned().unwrap_or_default();
    let disabled = strings(&config, "disabled");
    let problems = config["problems"].as_array().cloned().unwrap_or_default();
    if servers.is_empty() && pending.is_empty() && problems.is_empty() {
        out.plain(&format!(
            "MCP servers: (none configured)\n\nmetacodes reads, highest precedence first:\n  {state_root}/config.json  {{\"mcpServers\": {{\"name\": {{\"command\": \"npx\", \"args\": [\"-y\", \"pkg\"]}}}}}}\n  ~/.claude.json (Claude Code user/local), <project>/.mcp.json (needs approval)\n  ~/.codex/config.toml [mcp_servers.<name>] (Codex)"
        ));
        return out;
    }
    out.line(vec![s(format!("MCP servers ({}):", servers.len()))]);
    for server in &servers {
        let name = str_of(server, "name");
        let label = {
            let l = str_of(server, "origin_label");
            if l.is_empty() {
                origin_label(str_of(server, "origin")).to_string()
            } else {
                l.to_string()
            }
        };
        let status = live["servers"]
            .as_array()
            .and_then(|a| a.iter().find(|x| str_of(x, "name") == name))
            .cloned()
            .unwrap_or(Value::Null);
        let detail = str_of(&status, "detail").to_string();
        let line = match str_of(&status, "state") {
            "connected" => vec![
                s("  "),
                colored("●", Color::Green),
                s(" "),
                accented(name),
                s(format!(
                    "  {} tools as mcp__{name}__*  ",
                    status["tool_count"].as_u64().unwrap_or(0)
                )),
                dim(format!("({label})")),
            ],
            "failed" => vec![
                s("  "),
                colored("✗", Color::Red),
                s(" "),
                accented(name),
                s(format!("  {detail}  ")),
                dim(format!("({label})")),
            ],
            "needs_auth" => vec![
                s("  "),
                warn("!"),
                s(" "),
                accented(name),
                s(format!("  needs authentication: {detail}  ")),
                dim(format!("({label})")),
            ],
            "connecting" => vec![
                s("  "),
                dim("◌"),
                s(" "),
                accented(name),
                s("  connecting…  "),
                dim(format!("({label})")),
            ],
            _ => vec![
                s("  "),
                warn("○"),
                s(" "),
                accented(name),
                s(format!(
                    "  {}  ",
                    if detail.is_empty() {
                        "not connected (/mcp reconnect)".to_string()
                    } else {
                        detail.clone()
                    }
                )),
                dim(format!("({label})")),
            ],
        };
        out.line(line);
        let log = std::path::Path::new(state_root)
            .join("logs/mcp")
            .join(format!("{name}.log"));
        let log = if !state_root.is_empty() && log.is_file() {
            format!("  log: {}", log.display())
        } else {
            String::new()
        };
        out.line(vec![
            s("      "),
            dim(format!("{}{log}", str_of(server, "origin_path"))),
        ]);
    }
    for p in &pending {
        let name = str_of(p, "name");
        if str_of(p, "reason") == "rejected" {
            out.line(vec![
                s("  "),
                dim(format!("○ {name}  rejected (disabledMcpjsonServers)")),
            ]);
        } else {
            out.line(vec![
                s("  "),
                warn("○"),
                s(" "),
                accented(name),
                s(format!(
                    "  awaiting approval (project {}); add \"{name}\" to \"enabledMcpjsonServers\" in {state_root}/config.json",
                    str_of(p, "origin_path")
                )),
            ]);
        }
    }
    for name in disabled {
        out.line(vec![s("  "), dim(format!("○ {name}  disabled"))]);
    }
    for p in &problems {
        let server = str_of(p, "server");
        out.line(vec![
            s("  "),
            warn("!"),
            s(format!(
                " {}{}{}: {}",
                str_of(p, "origin_path"),
                if server.is_empty() { "" } else { " / " },
                server,
                str_of(p, "message")
            )),
        ]);
    }
    out
}

pub fn mcp_not_configured(config: &Value, name: &str, state_root: &str) -> String {
    let pending = config["pending"]
        .as_array()
        .and_then(|a| a.iter().find(|p| str_of(p, "name") == name));
    if let Some(p) = pending {
        if str_of(p, "reason") == "rejected" {
            return format!("'{name}' is rejected by disabledMcpjsonServers.");
        }
        return format!(
            "'{name}' is a project server awaiting approval; add \"{name}\" to \"enabledMcpjsonServers\" in {state_root}/config.json, then reconnect."
        );
    }
    if strings(config, "disabled").iter().any(|d| d == name) {
        return format!("'{name}' is disabled in the MCP configuration.");
    }
    format!("No MCP server named '{name}' is configured (see /mcp; `metacodes mcp add` adds one).")
}

pub fn short_tokens(tokens: u64) -> String {
    super::calls::approx_tokens(tokens)
}

fn route_status(out: &mut Styled, state: &UiState, model: &str, describe: &Value) {
    out.plain(&format!("  Model:       {model}"));
    if let Some(preset) = &state.info.preset {
        out.plain(&format!("  Preset:      {preset}"));
    }
    if let Some(offer) = state.current_offer.as_ref() {
        out.plain(&format!(
            "  Provider:    {}",
            state.route_provider.as_deref().unwrap_or(&offer.provider)
        ));
        out.plain(&format!(
            "  Route:       {} · {}",
            offer.channel, offer.protocol
        ));
        if let Some(endpoint) = &state.route_endpoint {
            out.plain(&format!("  Endpoint:    {endpoint}"));
        }
    }
    out.plain(&format!(
        "  Credential:  {}",
        state.credential_label.as_deref().unwrap_or("unknown")
    ));
    if let Some(effort) = state
        .effort
        .as_deref()
        .filter(|e| super::metask::effort_active(e))
    {
        out.plain(&format!("  Reasoning:   {}", effort_label(state, effort)));
    }
    if let Some(offered) = state.current_offer.as_ref().and_then(|o| o.context_window) {
        let reading = &describe["context"];
        let (used, window) = match (
            reading["estimated_tokens"].as_u64(),
            reading["window_tokens"].as_u64().filter(|w| *w > 0),
        ) {
            (Some(used), Some(window)) => (used, window),
            _ => (state.context_tokens, offered),
        };
        out.plain(&format!(
            "  Context:     about {} of {} tokens ({}%)",
            short_tokens(used),
            short_tokens(window),
            (used * 100).checked_div(window).unwrap_or(0).min(100)
        ));
    }
}

pub const MCP_COUNT_WHILE_REPLYING: &str = "see /mcp";
pub const MCP_NEXT_TURN: &str =
    "→ this reply keeps the MCP tools it started with; the change applies from the next turn";

pub fn status_report(state: &UiState, describe: &str) -> Styled {
    let value: Value = serde_json::from_str(describe).unwrap_or(Value::Null);
    let mcp = value["mcp"]["tools"]
        .as_array()
        .map(|t| {
            let mut names: Vec<&str> = t.iter().filter_map(|x| x["server"].as_str()).collect();
            names.sort();
            names.dedup();
            names.len()
        })
        .unwrap_or(0);
    status_lines(state, &value, &mcp.to_string())
}

pub fn status_while_replying(state: &UiState) -> Styled {
    status_lines(state, &Value::Null, MCP_COUNT_WHILE_REPLYING)
}

fn status_lines(state: &UiState, value: &Value, mcp: &str) -> Styled {
    let mut out = Styled::default();
    let model = {
        let m = str_of(value, "model");
        if m.is_empty() {
            state.info.model.clone()
        } else {
            m.to_string()
        }
    };
    out.plain("Status");
    if state.info.unbound.is_some() {
        out.plain(&format!("  Model:       {}", super::startup::NOT_SET_LINE));
    } else {
        route_status(&mut out, state, &model, value);
    }
    let mode = {
        let m = str_of(value, "permission_mode");
        if m.is_empty() {
            state.info.permission_mode.clone()
        } else {
            m.to_string()
        }
    };
    out.plain(&format!("  Permissions: {}", canonical_mode(&mode)));
    out.plain(&format!(
        "  Skills:      {}",
        state.skill_count.unwrap_or(0)
    ));
    out.plain(&format!("  MCP servers: {mcp}"));
    match &state.state_root {
        Some(root) => {
            let path = root.join("config.json");
            out.plain(&format!(
                "  Config file: {}{}",
                path.display(),
                if path.exists() {
                    ""
                } else {
                    " (not created yet)"
                }
            ));
        }
        None => out.plain("  Config file: none, HOME is not set"),
    }
    out
}

pub fn canonical_mode(mode: &str) -> &str {
    match mode.replace('-', "_").as_str() {
        "default" | "prompt" | "" => "default",
        "accept_edits" | "acceptEdits" => "acceptEdits",
        "auto" => "auto",
        "dont_ask" | "dontAsk" => "dontAsk",
        "bypass_permissions" | "bypassPermissions" | "bypass" | "full_access" => {
            "bypassPermissions"
        }
        _ => {
            if mode.is_empty() {
                "default"
            } else {
                mode
            }
        }
    }
}

pub fn internal_mode(canonical: &str) -> &'static str {
    match canonical {
        "acceptEdits" => "accept_edits",
        "auto" => "auto",
        "dontAsk" => "dont_ask",
        "bypassPermissions" => "full_access",
        _ => "default",
    }
}

pub fn parse_mode(name: &str) -> Option<&'static str> {
    if name.len() > 32 {
        return None;
    }
    let normalized = name.replace('-', "_");
    for candidate in [name, normalized.as_str()] {
        let mode = match candidate {
            "default" | "prompt" => "default",
            "acceptEdits" | "accept_edits" => "acceptEdits",
            "auto" => "auto",
            "dontAsk" | "dont_ask" => "dontAsk",
            "bypassPermissions" | "bypass_permissions" | "bypass" => "bypassPermissions",
            _ => continue,
        };
        return Some(mode);
    }
    None
}

pub fn doctor_report(state: &UiState) -> Styled {
    let mut out = Styled::default();
    let rules = super::settings::merged(&state.permission_places, &state.session_rules);
    let count = rules.allow.len() + rules.ask.len() + rules.deny.len();
    out.plain(&format!(
        "Transcript:       {}",
        if state.transcript_on { "on" } else { "off" }
    ));
    out.plain("Background jobs:  on");
    out.plain(&format!("Permission rules: {count}"));
    match &state.info.config_problems {
        Some(problems) => out.line(vec![
            ("Config problems:  ".to_string(), Style::default()),
            warn(problems.as_str()),
        ]),
        None => out.plain("Config problems:  none"),
    }
    let keyboard = if std::env::var_os(NO_KEYBOARD_ENHANCEMENT_ENV).is_some() {
        format!("off · {NO_KEYBOARD_ENHANCEMENT_ENV} is set")
    } else if state.kitty {
        format!(
            "on (Kitty protocol, modifyOtherKeys) · {NO_KEYBOARD_ENHANCEMENT_ENV}=1 turns it off"
        )
    } else {
        "off".to_string()
    };
    out.plain(&format!("Keyboard:         {keyboard}"));
    out.plain(&format!(
        "Newline:          {}",
        crate::view::newline_report(&state.newline)
    ));
    out.plain(&format!(
        "Home:             {}",
        crate::kernel::home_dir().map_or_else(|| "unset".into(), |h| h.display().to_string())
    ));
    out.plain(&format!("Working dir:      {}", state.info.cwd));
    out.line(vec![dim(
        "Run `metacodes doctor` in a shell for the full installation check.",
    )]);
    out
}

pub const KG_USAGE: &str = "Usage: /kg [plan | sync]";

pub fn kg_unavailable(v: &Value) -> Option<String> {
    if v["ready"].as_bool() == Some(true) {
        return None;
    }
    let degraded = &v["degraded"];
    let kind = {
        let k = str_of(degraded, "kind");
        if k.is_empty() { "unconfigured" } else { k }
    };
    Some(format!(
        "KG unavailable: {kind}\nReason: {}\nFix: {}",
        str_of(degraded, "message"),
        str_of(degraded, "hint")
    ))
}

pub fn kg_report(json: &str) -> Styled {
    let mut out = Styled::default();
    let v: Value = serde_json::from_str(json).unwrap_or(Value::Null);
    if let Some(text) = kg_unavailable(&v) {
        out.plain(&text);
        return out;
    }
    out.plain(&format!(
        "KG store: {}\ndomain:   {}",
        str_of(&v, "transport"),
        str_of(&v, "domain")
    ));
    if v["plan_root_id"].is_null() {
        out.plain("No active plan or inbox for this project. One appears after a plan is approved or a task is created.");
    }
    out
}

fn cwd_request(state: &UiState) -> String {
    serde_json::json!({ "cwd": state.info.cwd }).to_string()
}

pub fn kg_command(state: &mut UiState, args: &str) -> Vec<Effect> {
    let arg = args.trim_matches([' ', '\t']);
    match arg {
        "" => vec![ask(Purpose::Kg, Slot::KgStatus, cwd_request(state))],
        "plan" => vec![ask(Purpose::KgPlanRoot, Slot::KgStatus, cwd_request(state))],
        "sync" => vec![ask(Purpose::KgSync, Slot::KgSync, cwd_request(state))],
        _ => say(state, CellKind::CommandResult, KG_USAGE),
    }
}

pub fn reply(state: &mut UiState, purpose: Purpose, outcome: Result<Reply, String>) -> Vec<Effect> {
    let json = match outcome {
        Ok(Reply::Json(json)) => Ok(json),
        Ok(_) => Ok(String::new()),
        Err(err) => Err(err),
    };
    match purpose {
        Purpose::Status => match json {
            Ok(json) => {
                state.adopt_describe_context(&json);
                status_report(state, &json).push(state)
            }
            Err(err) if err.starts_with("Busy") && state.is_generating() => {
                status_while_replying(state).push(state)
            }
            Err(_) => status_report(state, "{}").push(state),
        },
        Purpose::RefreshContext => match json {
            Ok(json) if state.adopt_describe_context(&json) => vec![Effect::Redraw],
            _ => Vec::new(),
        },
        Purpose::Agents => match json {
            Ok(json) => agents_report(&json).push(state),
            Err(err) => say(state, CellKind::ResultDanger, &err),
        },
        Purpose::Hooks => {
            let sources = hook_sources(
                Path::new(&state.info.cwd),
                crate::kernel::home_dir().as_deref(),
            );
            match json {
                Ok(json) => hooks_report(&json, &sources).push(state),
                Err(err) => say(state, CellKind::ResultDanger, &err),
            }
        }
        Purpose::Mcp => match json {
            Ok(json) => vec![ask(Purpose::McpLive(json), Slot::McpDescribe, "{}".into())],
            Err(err) => say(state, CellKind::ResultDanger, &err),
        },
        Purpose::McpLive(config) => {
            let root = state
                .state_root
                .as_ref()
                .map(|p| p.display().to_string())
                .unwrap_or_default();
            mcp_report(&config, json.ok().as_deref(), &root).push(state)
        }
        Purpose::McpProgress => super::mcp::polled(state, json),
        Purpose::McpReconnect(server) => match json {
            Ok(_) => {
                state.mcp.restart();
                let text = match server {
                    Some(name) => format!("Reconnecting {name}… (see /mcp)"),
                    None => "Connecting MCP servers… (see /mcp)".to_string(),
                };
                let fx = say(state, CellKind::CommandResult, &text);
                if state.is_generating() {
                    state.transcript.push(CellKind::Notice, MCP_NEXT_TURN);
                    state.transcript.scroll_to_bottom();
                }
                fx
            }
            Err(err) if err.starts_with("Busy") => say(
                state,
                CellKind::CommandResult,
                "MCP servers are still connecting (see /mcp).",
            ),
            Err(err) if err.starts_with("InvalidArgument") && server.is_some() => {
                let request = serde_json::json!({ "workspace_root": state.info.cwd }).to_string();
                vec![ask(
                    Purpose::McpReconnectWhy(server.unwrap_or_default()),
                    Slot::McpConfiguration,
                    request,
                )]
            }
            Err(err) => say(
                state,
                CellKind::ResultDanger,
                &format!("reconnect failed: {err}"),
            ),
        },
        Purpose::McpReconnectWhy(name) => {
            let config: Value = json
                .ok()
                .and_then(|j| serde_json::from_str(&j).ok())
                .unwrap_or(Value::Null);
            let root = state
                .state_root
                .as_ref()
                .map(|p| p.display().to_string())
                .unwrap_or_default();
            say(
                state,
                CellKind::CommandResult,
                &mcp_not_configured(&config, &name, &root),
            )
        }
        Purpose::Effort(level) => match json {
            Ok(_) => {
                state.effort = level.clone();
                state.stale_kernel_offer = None;
                if let Some(key) = state.current_model_key() {
                    match &level {
                        Some(value) => {
                            state.remembered_efforts.insert(key, value.clone());
                        }
                        None => {
                            state.remembered_efforts.remove(&key);
                        }
                    }
                }
                let text = match level.as_deref() {
                    Some(value) => {
                        format!("reasoning effort set to {}", effort_label(state, value))
                    }
                    None => "reasoning effort reset to model default".to_string(),
                };
                say(state, CellKind::CommandResult, &text)
            }
            Err(err) => {
                let why = if err.contains("effort_unsupported") {
                    "the current model takes no reasoning level to choose".to_string()
                } else {
                    err
                };
                let mut fx = say(
                    state,
                    CellKind::ResultDanger,
                    &format!("/effort failed: {why}"),
                );
                if state.effort_levels.as_ref().is_some_and(|l| !l.is_empty()) {
                    let choices = effort_choices_for(state);
                    fx = say(state, CellKind::CommandResult, &choices);
                }
                fx
            }
        },
        Purpose::ReconcileEffort { offer_id, previous } => {
            let same_offer = state.offer_in_use.as_deref() == Some(offer_id.as_str())
                || state
                    .current_offer
                    .as_ref()
                    .is_some_and(|o| o.offer_id == offer_id);
            if json.is_ok() {
                if state.stale_kernel_offer.as_deref() == Some(offer_id.as_str()) {
                    state.stale_kernel_offer = None;
                }
                if same_offer {
                    state.effort = None;
                }
                Vec::new()
            } else if same_offer {
                state.stale_kernel_offer = Some(offer_id);
                if state.effort.is_none()
                    && let Some(prev) = previous
                {
                    state.effort = Some(prev);
                }
                vec![Effect::Redraw]
            } else {
                Vec::new()
            }
        }
        Purpose::AddDir(dir) => match json {
            Ok(json) => {
                let value: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
                state.additional_dirs = strings(&value, "directories");
                say(
                    state,
                    CellKind::CommandResult,
                    &format!("Added working directory {dir}"),
                )
            }
            Err(err) => {
                let name = err.split(':').next().unwrap_or(&err).trim().to_string();
                let why = if err.contains("invalid_directory") {
                    "InvalidDirectory".to_string()
                } else {
                    name
                };
                say(
                    state,
                    CellKind::ResultDanger,
                    &format!("Could not add {dir}: {why}"),
                )
            }
        },
        Purpose::SkillCatalog => match json.and_then(|j| super::skills::parse_catalog(&j)) {
            Ok(catalog) => {
                state.skill_count = Some(catalog.skills.len());
                if catalog.skills.is_empty() {
                    return open_skills(state, Some(catalog), Vec::new());
                }
                let names: Vec<String> = catalog.skills.iter().map(|s| s.name.clone()).collect();
                let request = super::skills::states_request(&state.info.cwd, &[], &names);
                vec![ask(
                    Purpose::SkillStates(catalog),
                    Slot::SkillOverrides,
                    request,
                )]
            }
            Err(_) => open_skills(state, None, Vec::new()),
        },
        Purpose::SkillStates(catalog) => {
            let names: Vec<String> = catalog.skills.iter().map(|s| s.name.clone()).collect();
            match json.and_then(|j| super::skills::parse_states(&j, &names)) {
                Ok(states) => open_skills(state, Some(catalog), states),
                Err(_) => open_skills(state, None, Vec::new()),
            }
        }
        Purpose::SkillSaved(n) => match json {
            Ok(json) => {
                super::skills::adopt_states(state, &json);
                say(
                    state,
                    CellKind::ResultDim,
                    &format!(
                        "Updated {n} skill override{}",
                        if n == 1 { "" } else { "s" }
                    ),
                )
            }
            Err(err) => say(
                state,
                CellKind::ResultDanger,
                &format!("Skill overrides not saved: {err}"),
            ),
        },
        Purpose::LogoutResolve(name) => match json {
            Ok(json) => {
                let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
                match find_provider(&v, &name) {
                    Some(id) => {
                        let request = serde_json::json!({ "provider": id }).to_string();
                        vec![ask(Purpose::Logout, Slot::AuthLogout, request)]
                    }
                    None => say(
                        state,
                        CellKind::ResultDanger,
                        &format!("Unknown provider '{name}'"),
                    ),
                }
            }
            Err(err) => say(
                state,
                CellKind::ResultDanger,
                &format!("The provider registry is unavailable: {err}"),
            ),
        },
        Purpose::Logout => match json {
            Ok(json) => {
                let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
                let mut out = logout_report(&v);
                let provider = str_of(&v, "provider").to_string();
                let removed_any = v["removed"].is_null()
                    || ["session", "auth_file", "key", "sign_in"]
                        .iter()
                        .any(|k| v["removed"][*k].as_bool().unwrap_or(false));
                let on_provider = state
                    .current_model_key()
                    .is_some_and(|k| k.provider.eq_ignore_ascii_case(&provider));
                if !provider.is_empty()
                    && v["known"].as_bool() != Some(false)
                    && (removed_any || !on_provider)
                {
                    purge_remembered_efforts_for_provider(state, &provider);
                }
                if provider == "metask"
                    && let Some(path) = local_variable_path(state, &["METASK_API_KEY".to_string()])
                {
                    out.line(vec![warn(format!(
                        "METASK_API_KEY is still set in {path}; remove it there to stay signed out."
                    ))]);
                }
                let mut fx = if out.text().is_empty() {
                    vec![Effect::Redraw]
                } else {
                    out.push(state)
                };
                if provider == "metask" {
                    fx.push(Effect::Kernel(super::calls::Ask::Rebind {
                        purpose: Purpose::MetaskSignedOut,
                        provider: provider.clone(),
                        model: None,
                        effort: None,
                    }));
                }
                if provider != "metask" && v["known"].as_bool() != Some(false) {
                    fx.push(Effect::Kernel(super::calls::Ask::Rebind {
                        purpose: Purpose::LoggedOut(provider.clone()),
                        provider: provider.clone(),
                        model: None,
                        effort: None,
                    }));
                    fx.push(ask(
                        Purpose::LogoutVariables(provider),
                        Slot::Providers,
                        String::new(),
                    ));
                }
                fx.push(menu_rows_request());
                fx
            }
            Err(err) => say(
                state,
                CellKind::ResultDanger,
                &format!("Logout failed: {err}"),
            ),
        },
        Purpose::Providers => match json {
            Ok(json) => providers_report(&json, state.offer_in_use.as_deref()).push(state),
            Err(err) => say(
                state,
                CellKind::ResultDanger,
                &format!("model.list failed: {err}"),
            ),
        },
        Purpose::ProviderRemoveRevision(id) => match json {
            Ok(json) => {
                let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
                let request = serde_json::json!({
                    "provider": id,
                    "expected_revision": v["config_revision"],
                    "require_definition": true,
                })
                .to_string();
                vec![ask(
                    Purpose::ProviderRemoved(id),
                    Slot::ProviderRemove,
                    request,
                )]
            }
            Err(err) => say(
                state,
                CellKind::ResultDanger,
                &format!("could not remove '{id}': {err}"),
            ),
        },
        Purpose::ProviderRemoved(id) => match json {
            Ok(json) => {
                purge_remembered_efforts_for_provider(state, &id);
                let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
                let in_use = state
                    .current_offer
                    .as_ref()
                    .is_some_and(|o| o.provider.eq_ignore_ascii_case(&id));
                provider_removed_report(&v, &id, in_use).push(state)
            }
            Err(err) if err.contains("builtin_id") || err.contains("not_defined") => {
                let removed = match &state.state_root {
                    Some(root) => crate::route::config_store::remove_provider_settings(root, &id),
                    None => Err("ConfigUnavailable".into()),
                };
                match removed {
                    Ok(_) => {
                        purge_remembered_efforts_for_provider(state, &id);
                        let in_use = state
                            .current_offer
                            .as_ref()
                            .is_some_and(|o| o.provider.eq_ignore_ascii_case(&id));
                        provider_removed_report(&Value::Null, &id, in_use).push(state)
                    }
                    Err(why) => say(
                        state,
                        CellKind::ResultDanger,
                        &format!("could not remove '{id}': {why}"),
                    ),
                }
            }
            Err(err) => say(
                state,
                CellKind::ResultDanger,
                &format!("could not remove '{id}': {err}"),
            ),
        },
        Purpose::LoginProviders(args) => match json {
            Ok(json) => super::login_flow::open(state, &args, &json),
            Err(err) => say(
                state,
                CellKind::ResultDanger,
                &format!("The provider registry is unavailable: {err}"),
            ),
        },
        Purpose::LoginBegun(then_submit) => super::login_flow::begun(state, then_submit, json),
        Purpose::LoginSubmitted => super::login_flow::submitted(state, json),
        Purpose::KeyGranted(granted) => super::login_flow::granted(state, granted, json),
        Purpose::LoginPolled => super::login_flow::polled(state, json),
        Purpose::LoginCancelled => Vec::new(),
        Purpose::MetaskStatus(args) => super::metask::open(state, args, json),
        Purpose::MetaskBegun => super::metask::begun(state, json),
        Purpose::MetaskSubmitted => super::metask::submitted(state, json),
        Purpose::MetaskPolled => super::metask::polled(state, json),
        Purpose::MetaskCancelled => Vec::new(),
        Purpose::MetaskStored => super::metask::stored(state, json),
        Purpose::MetaskBound => super::metask::bound(state, json),
        Purpose::MetaskRolledBack(why) => super::metask::rolled_back(state, &why, json),
        Purpose::MetaskCompleted => super::metask::completed(state, json),
        Purpose::MetaskStoredChat => super::metask::stored_chat(state, json),
        Purpose::MetaskChatBound(answer) => super::metask::chat_bound(state, answer, json),
        Purpose::MetaskChatDefault(answer) => super::metask::chat_default(state, answer, json),
        Purpose::Rebound(provider) => super::login_flow::rebound(state, &provider, json),
        Purpose::LoggedOut(provider) => logged_out(state, &provider, json),
        Purpose::MetaskSignedOut => metask_signed_out(state, json),
        Purpose::AliasList => crate::commands::alias::listed(state, json),
        Purpose::AliasUse(name) => crate::commands::alias::used(state, &name, json),
        Purpose::LogoutVariables(provider) => {
            let Ok(json) = json else {
                return Vec::new();
            };
            let names = key_env_names(&json, &provider);
            let (local, shell) = logout_variables(state, &names);
            let mut out = Styled::default();
            if let Some((name, path)) = local {
                out.line(vec![dim(format!(
                    "{name} is set in {path}; remove it there to stop using that key."
                ))]);
            }
            if let Some(name) = shell {
                out.line(vec![dim(format!(
                    "{name} is set in your shell; unset it to stop using that key."
                ))]);
            }
            if out.text().is_empty() {
                return Vec::new();
            }
            out.push(state)
        }
        Purpose::KeyShadow(provider) => {
            let Ok(json) = json else {
                return Vec::new();
            };
            let names = key_env_names(&json, &provider);
            match key_shadow(state, &names) {
                Some(text) => {
                    let mut out = Styled::default();
                    out.line(vec![warn(text)]);
                    out.push(state)
                }
                None => Vec::new(),
            }
        }
        Purpose::TeamworkStatus(id) => crate::commands::teamwork::status_report(state, &id, json),
        Purpose::TeamworkPrepared => super::teamwork::prepared(state, json),
        Purpose::TeamworkStarted => super::teamwork::started(state, json),
        Purpose::TeamworkBoard => super::teamwork::board_polled(state, json),
        Purpose::MenuRows => {
            if let Ok(json) = json {
                let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
                state.slash_rows = super::login::menu_rows(&v);
            }
            Vec::new()
        }
        Purpose::Kg => match json {
            Ok(json) => kg_report(&json).push(state),
            Err(err) => say(state, CellKind::ResultDanger, &format!("kg: {err}")),
        },
        Purpose::KgPlanRoot => match json {
            Ok(json) => {
                let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
                if let Some(text) = kg_unavailable(&v) {
                    return say(state, CellKind::CommandResult, &text);
                }
                match v["plan_root_id"].as_u64() {
                    Some(root) => {
                        let request = serde_json::json!({ "cwd": state.info.cwd, "root_id": root })
                            .to_string();
                        vec![ask(Purpose::KgPlan, Slot::KgPlan, request)]
                    }
                    None => say(
                        state,
                        CellKind::CommandResult,
                        "This project has no kg_root, so there is no plan to show.",
                    ),
                }
            }
            Err(err) => say(state, CellKind::ResultDanger, &format!("kg: {err}")),
        },
        Purpose::KgPlan => match json {
            Ok(json) => {
                let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
                let md = str_of(&v, "markdown").trim_end_matches('\n').to_string();
                say(state, CellKind::CommandResult, &md)
            }
            Err(err) => say(
                state,
                CellKind::CommandResult,
                &format!("Could not render the plan: {err}"),
            ),
        },
        Purpose::KgSync => match json {
            Ok(json) => {
                let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
                let n = |k: &str| v[k].as_u64().unwrap_or(0);
                let text = format!(
                    "Memory sync done: {} imported, {} failed, {} skipped (index or invalid path).",
                    n("synced"),
                    n("failed"),
                    n("skipped")
                );
                say(state, CellKind::CommandResult, &text)
            }
            Err(err) => say(state, CellKind::ResultDanger, &format!("kg: {err}")),
        },
    }
}

pub fn key_env_names(providers_json: &str, id: &str) -> Vec<String> {
    let v: Value = serde_json::from_str(providers_json).unwrap_or(Value::Null);
    let list = v["providers"].as_array().or_else(|| v.as_array());
    list.into_iter()
        .flatten()
        .find(|p| p["id"].as_str() == Some(id))
        .and_then(|p| p["key"]["env"].as_array())
        .into_iter()
        .flatten()
        .filter_map(|e| e["name"].as_str().map(str::to_string))
        .collect()
}

fn in_shell(name: &str) -> bool {
    std::env::var_os(name).is_some_and(|v| !v.is_empty())
}

fn dotenv_names(state: &UiState) -> Option<(Vec<String>, String)> {
    let root = state.state_root.as_deref()?;
    let path = crate::route::credentials::dotenv::path_in(root);
    let text = std::fs::read_to_string(&path).ok()?;
    let names = crate::route::credentials::dotenv::parse(&text)
        .assignments
        .into_iter()
        .map(|a| a.name)
        .collect();
    Some((names, path.display().to_string()))
}

fn local_variable_path(state: &UiState, names: &[String]) -> Option<String> {
    let (set, path) = dotenv_names(state)?;
    names.iter().any(|n| set.contains(n)).then_some(path)
}

pub fn logout_variables(
    state: &UiState,
    names: &[String],
) -> (Option<(String, String)>, Option<String>) {
    let file = dotenv_names(state);
    let mut local = None;
    let mut shell = None;
    for name in names {
        if in_shell(name) {
            shell = Some(name.clone());
        } else if let Some((set, path)) = &file
            && set.contains(name)
        {
            local = Some((name.clone(), path.clone()));
        }
    }
    (local, shell)
}

pub fn key_shadow(state: &UiState, names: &[String]) -> Option<String> {
    if let Some(name) = names.iter().find(|n| in_shell(n)) {
        return Some(format!(
            "{name} is set in your shell and is used before the stored key: unset it to use the key you just stored."
        ));
    }
    let (set, path) = dotenv_names(state)?;
    let name = names.iter().find(|n| set.contains(n))?;
    Some(format!(
        "{name} in {path} is used before the stored key: remove it from that file to use the key you just stored."
    ))
}

fn metask_signed_out(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Ok(json) = outcome else {
        return Vec::new();
    };
    let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
    let mut out = Styled::default();
    let mut fx = Vec::new();
    if let Some(label) = v["switched"].as_str() {
        purge_remembered_efforts_for_provider(state, crate::route::start::METASK);
        fx.push(adopt_route(state, v["route"].as_str().unwrap_or_default()));
        adopt_fallback_remembered_effort(state);
        out.line(vec![s(format!("Switched to {label}"))]);
    } else if let Some(text) = v["unbound"].as_str() {
        purge_remembered_efforts_for_provider(state, crate::route::start::METASK);
        state.set_unbound(Some(text.to_string()));
        out.line(vec![warn(text.to_string())]);
    } else {
        return Vec::new();
    }
    fx.extend(out.push(state));
    fx
}

fn logged_out(state: &mut UiState, provider: &str, outcome: Result<String, String>) -> Vec<Effect> {
    match outcome {
        Ok(json) if !json.is_empty() => {
            let reload = adopt_route(state, &json);
            adopt_fallback_remembered_effort(state);
            vec![reload, Effect::Redraw]
        }
        Ok(_) => Vec::new(),
        Err(_) => {
            purge_remembered_efforts_for_provider(state, provider);
            let on_it = state
                .current_offer
                .as_ref()
                .is_some_and(|o| o.provider.eq_ignore_ascii_case(provider));
            if !on_it {
                return Vec::new();
            }
            let text = format!(
                "This session was using it: no model is set up now (/model, or /login {provider})."
            );
            state.set_unbound(Some(text.clone()));
            let mut out = Styled::default();
            out.line(vec![warn(text.clone())]);
            let mut fx = vec![Effect::MarkUnbound(text)];
            fx.extend(out.push(state));
            fx
        }
    }
}

pub fn find_provider(status: &Value, name: &str) -> Option<String> {
    status["providers"].as_array()?.iter().find_map(|p| {
        let id = p["id"].as_str()?;
        let alias = p["aliases"]
            .as_array()
            .is_some_and(|a| a.iter().any(|x| x.as_str() == Some(name)));
        (id == name || alias).then(|| id.to_string())
    })
}

fn revocation_lines(out: &mut Styled, who: &str, revocation: &str) {
    match revocation {
        "revoked" => out.line(vec![dim(format!("{who} revoked it too."))]),
        "failed" => out.line(vec![warn(format!(
            "{who} could not revoke it; it stays valid there until it expires."
        ))]),
        "timed_out" => out.line(vec![warn(format!(
            "{who} did not answer the revocation in time; it may stay valid there until it expires."
        ))]),
        _ => {}
    }
}

pub fn logout_report(v: &Value) -> Styled {
    let mut out = Styled::default();
    for key in ["config_warning", "shadowed_notice"] {
        if let Some(text) = v[key].as_str() {
            out.line(vec![warn(text)]);
        }
    }
    let removed = &v["removed"];
    let flag = |key: &str| removed[key].as_bool().unwrap_or(false);
    if v["provider"].as_str() == Some("metask") {
        if flag("session") {
            out.plain("Signed out of Metask: removed the sign-in.");
        } else if flag("auth_file") {
            out.plain("Signed out of Metask: removed the browser sign-in.");
        } else if !flag("key") {
            out.plain("No Metask sign-in was stored.");
        }
        revocation_lines(&mut out, "Metask", str_of(v, "revocation"));
        if flag("key") {
            out.plain("Removed the stored key for Metask.");
        }
        if v["default_cleared"].as_bool().unwrap_or(false) {
            out.plain("Forgot the default model, which was a Metask one.");
        }
        if v["api_key_env"].as_bool().unwrap_or(false) {
            out.line(vec![warn(
                "METASK_API_KEY is still set in your shell: the next start signs in with it.",
            )]);
        }
        return out;
    }
    if v["known"].as_bool() == Some(false) {
        out.line(vec![(
            format!("Unknown provider '{}'", str_of(v, "provider")),
            theme::danger(),
        )]);
        return out;
    }
    let label = str_of(v, "label");
    if flag("sign_in") {
        out.plain(&format!("Signed out of {label}: removed the sign-in."));
        revocation_lines(&mut out, label, str_of(v, "revocation"));
    }
    if flag("key") && v["key_grant"].as_bool().unwrap_or(false) {
        out.plain(&format!("Removed the {label} key stored on this machine."));
        if let Some(url) = v["key_manage_url"].as_str() {
            out.plain(&format!(
                "It still works on {label} until you delete it there: {url}"
            ));
        }
    } else if flag("key") {
        out.plain(&format!("Removed the stored key for {label}."));
    } else if !flag("sign_in") {
        let accepts = &v["accepts"];
        let key = accepts["key"].as_bool().unwrap_or(false);
        let sign_in = accepts["sign_in"].as_bool().unwrap_or(false);
        let what = if sign_in && !key {
            "No sign-in"
        } else if sign_in && key {
            "No key or sign-in"
        } else {
            "No key"
        };
        out.plain(&format!("{what} is stored for {label}."));
    }
    out
}

pub fn providers_report(json: &str, current: Option<&str>) -> Styled {
    let v: Value = serde_json::from_str(json).unwrap_or(Value::Null);
    let mut out = Styled::default();
    let offers = v["offers"].as_array().cloned().unwrap_or_default();
    for offer in &offers {
        let is_current = current.is_some_and(|c| offer["offer_id"].as_str() == Some(c));
        let mut line = format!(
            "{} {}/{} [{}] {}",
            if is_current { "*" } else { " " },
            str_of(offer, "provider"),
            str_of(offer, "channel"),
            str_of(offer, "protocol"),
            str_of(offer, "model"),
        );
        match offer["limits"]["context_window"].as_u64() {
            Some(window) => line.push_str(&format!(" ctx={window}")),
            None => line.push_str(" ctx=?"),
        }
        if offer["price"].is_null() {
            line.push_str(" price=?");
        }
        out.plain(&line);
    }
    let total = v["total"].as_u64().unwrap_or(offers.len() as u64);
    out.plain(&format!(
        "{total} route(s), catalog revision {}. Ctrl+O or /model to choose one.",
        v["catalog_revision"]
            .as_u64()
            .map(|r| r.to_string())
            .unwrap_or_else(|| str_of(&v, "catalog_revision").to_string())
    ));
    out
}

pub fn provider_removed_report(v: &Value, id: &str, in_use: bool) -> Styled {
    let mut out = Styled::default();
    let flag = |key: &str| v[key].as_bool().unwrap_or(false);
    let removed = |key: &str| v[key]["removed"].as_bool().unwrap_or(false);
    if flag("definition") {
        out.plain(&format!(
            "Removed '{id}': its definition in config.json{}{}{}. It is gone from the next start; this session still lists it.",
            if flag("settings") { ", its settings" } else { "" },
            if removed("key") { ", its stored key" } else { "" },
            if removed("login") { ", its stored login" } else { "" },
        ));
        if flag("default_forgotten") {
            out.plain("The default model was one of its; it is forgotten.");
        }
    } else {
        out.plain(&format!("Removed the configuration for '{id}'."));
    }
    if in_use {
        out.plain("This session is still routed through it until you pick another route.");
    }
    out
}

pub fn menu_rows_request() -> Effect {
    ask(Purpose::MenuRows, Slot::AuthStatus, String::new())
}
