use serde::Deserialize;
use serde::Serialize;
use serde_json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Disposition {
    Commentary,
    Final,
    Continued,
    Partial,
    Discarded,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
pub struct Segment {
    pub index: u32,
    pub turn: u32,
    pub group: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize, Serialize)]
pub struct Usage {
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default)]
    pub cache_read_input_tokens: u64,
    #[serde(default)]
    pub cache_creation_input_tokens: u64,
}

impl Usage {
    pub fn add(&mut self, other: &Usage) {
        self.input_tokens += other.input_tokens;
        self.output_tokens += other.output_tokens;
        self.cache_read_input_tokens += other.cache_read_input_tokens;
        self.cache_creation_input_tokens += other.cache_creation_input_tokens;
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct ToolStart {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub input: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct ToolProgress {
    pub id: String,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct ToolResult {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub input: String,
    #[serde(default)]
    pub content: String,
    #[serde(default)]
    pub is_error: bool,
    #[serde(default)]
    pub elapsed_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct SegmentEnd {
    pub index: u32,
    pub turn: u32,
    pub group: u32,
    pub disposition: Disposition,
    #[serde(default)]
    pub bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct ThinkingDiscarded {
    pub index: u32,
    pub turn: u32,
    pub group: u32,
    pub bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Deserialize, Serialize)]
pub struct GoalUpdated {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub objective: String,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub token_budget: Option<u64>,
    #[serde(default)]
    pub tokens_used: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct InputAdopted {
    pub input_id: u64,
    #[serde(default)]
    pub sequence: u64,
    #[serde(default)]
    pub turn: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct Notification {
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct RetryNotice {
    pub attempt: u32,
    pub max: u32,
    pub delay_ms: u64,
    #[serde(default)]
    pub next_attempt: u32,
    #[serde(default)]
    pub outage_elapsed_ms: u64,
    #[serde(default)]
    pub retracted_visible_output: bool,
    #[serde(default)]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum WaitNoticeKind {
    WaitingHead,
    RetryingHeadTimeout,
    WaitingBody,
    Unreachable,
    ConnectionDropped,
    ServiceBusy,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct WaitNotice {
    #[serde(default)]
    pub seq: u64,
    pub active: bool,
    pub kind: WaitNoticeKind,
    #[serde(default)]
    pub elapsed_ms: u64,
    #[serde(default)]
    pub remaining_delay_ms: u64,
    #[serde(default)]
    pub attempt: u32,
    #[serde(default)]
    pub max: u32,
    #[serde(default)]
    pub reason: Option<String>,
    #[serde(default)]
    pub leave_recovery_note: bool,
    #[serde(default)]
    pub outage_elapsed_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct RetryAttempt {
    pub attempt: u32,
    pub max: u32,
    #[serde(default)]
    pub outage_elapsed_ms: u64,
    #[serde(default)]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct RunState {
    pub run_id: u64,
    pub transition_seq: u64,
    pub phase: String,
    pub turn: u32,
    pub tool_calls: u32,
    #[serde(default)]
    pub waiting_for: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct ModelError {
    #[serde(default)]
    pub category: String,
    #[serde(default)]
    pub message: String,
    #[serde(default)]
    pub code: Option<String>,
    #[serde(default)]
    pub retry_after_ms: Option<u64>,
    #[serde(default)]
    pub retry: Option<String>,
    #[serde(default)]
    pub http_status: Option<u16>,
    #[serde(default)]
    pub request_id: Option<String>,
    #[serde(default)]
    pub attempts: Option<u32>,
    #[serde(default)]
    pub synthetic_message: bool,
    #[serde(default)]
    pub elapsed_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct ToolName {
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct AutoCompact {
    #[serde(default)]
    pub dropped: u64,
    #[serde(default)]
    pub kept: u64,
    #[serde(default)]
    pub cause: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct ContextWarning {
    #[serde(default)]
    pub current_tokens: u64,
    #[serde(default)]
    pub warning_threshold: u64,
    #[serde(default)]
    pub auto_compact_threshold: u64,
    #[serde(default)]
    pub blocking_limit: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct EnvironmentFault {
    #[serde(default)]
    pub tool: String,
    #[serde(default)]
    pub code: String,
    #[serde(default)]
    pub detail: String,
    #[serde(default)]
    pub count: u32,
    #[serde(default)]
    pub limit: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentLifecycle {
    Spawned {
        id: String,
        #[serde(default)]
        agent_type: String,
        #[serde(default)]
        desc: String,
        #[serde(default)]
        foreground: bool,
    },
    Status {
        id: String,
        #[serde(default)]
        state: String,
        #[serde(default)]
        turns: u32,
        #[serde(default)]
        tool_calls: u32,
    },
    Done {
        id: String,
        #[serde(default)]
        state: String,
        #[serde(default)]
        turns: u32,
        #[serde(default)]
        tool_calls: u32,
        #[serde(default)]
        tokens: u64,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TasksChanged {
    Invalidated,
    Task { id: String, state: String },
}

impl TasksChanged {
    fn from_value(data: Value) -> Result<Self, String> {
        match data {
            Value::String(tag) if tag == "invalidated" => Ok(Self::Invalidated),
            Value::Object(map) => {
                if map.contains_key("invalidated") {
                    return Ok(Self::Invalidated);
                }
                let task = map.get("task").ok_or("unknown tasks_changed")?;
                let field = |k: &str| {
                    task.get(k)
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string()
                };
                Ok(Self::Task {
                    id: field("id"),
                    state: field("state"),
                })
            }
            _ => Err("unknown tasks_changed".into()),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct TaskEntry {
    pub id: String,
    #[serde(default)]
    pub subject: String,
    #[serde(default)]
    pub active_form: Option<String>,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub claim_seq: u64,
}

pub fn parse_task_list(json: &str) -> Result<Vec<TaskEntry>, String> {
    #[derive(Deserialize)]
    struct List {
        tasks: Vec<TaskEntry>,
    }
    serde_json::from_str::<List>(json)
        .map(|l| l.tasks)
        .map_err(|e| e.to_string())
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Deserialize, Serialize)]
pub struct SavedBlock {
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub host_injected: bool,
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub input: String,
    #[serde(default)]
    pub tool_use_id: String,
    #[serde(default)]
    pub content: String,
    #[serde(default)]
    pub is_error: bool,
    #[serde(default)]
    pub thinking: String,
    #[serde(default)]
    pub media_type: String,
    #[serde(default)]
    pub data: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Deserialize, Serialize)]
pub struct SavedMessage {
    #[serde(default)]
    pub index: usize,
    pub role: String,
    #[serde(default)]
    pub origin: String,
    #[serde(default)]
    pub blocks: Vec<SavedBlock>,
}

const SKILL_INVOCATION: &str = "metask.skill-invocation/v1";

pub fn skill_invocation_line(text: &str) -> Option<String> {
    #[derive(Deserialize)]
    struct Arguments {
        #[serde(default)]
        values: Vec<String>,
    }
    #[derive(Deserialize)]
    struct Record {
        #[serde(rename = "type")]
        kind: String,
        invocation_name: String,
        #[serde(default)]
        arguments: Option<Arguments>,
    }
    if !text.contains(SKILL_INVOCATION) {
        return None;
    }
    let record: Record = serde_json::from_str(text).ok()?;
    if record.kind != SKILL_INVOCATION {
        return None;
    }
    let mut line = format!("/{}", record.invocation_name);
    for value in record.arguments.map(|a| a.values).unwrap_or_default() {
        line.push(' ');
        let plain = !value.is_empty() && !value.contains([' ', '\t', '\n', '"', '\'', '\\']);
        if plain {
            line.push_str(&value);
        } else {
            line.push_str(&serde_json::Value::String(value).to_string());
        }
    }
    Some(crate::transcript::tool_card::printable_text(&line))
}

pub fn show_skill_calls(messages: &mut [SavedMessage]) {
    let mut after_invocation = false;
    for m in messages.iter_mut() {
        let user = m.role == "user";
        let mut invocation = false;
        for b in m.blocks.iter_mut().filter(|b| user && b.kind == "text") {
            if after_invocation {
                b.host_injected = true;
            }
            if let Some(line) = skill_invocation_line(&b.text) {
                b.text = line;
                invocation = true;
            }
        }
        after_invocation = invocation;
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct SavedPage {
    #[serde(default)]
    pub next_offset: Option<usize>,
    #[serde(default)]
    pub content_id: Option<super::share::ContentId>,
    #[serde(default)]
    pub messages: Vec<SavedMessage>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Deserialize, Serialize)]
pub struct SessionTitleUpdated {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub display_label: String,
    #[serde(default)]
    pub title_source: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Deserialize, Serialize)]
pub struct RequestOverridesUnsent {
    #[serde(default)]
    pub fields: Vec<String>,
    #[serde(default)]
    pub protocol: String,
    #[serde(default)]
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CoreEvent {
    TextChunk(String),
    ThinkingChunk(String),
    OutputSegmentBegin(Segment),
    OutputSegmentEnd(SegmentEnd),
    ThinkingDiscarded(ThinkingDiscarded),
    ToolStart(ToolStart),
    ToolProgress(ToolProgress),
    ToolResult(ToolResult),
    Usage(Usage),
    RetryNotice(RetryNotice),
    WaitNotice(WaitNotice),
    RetryAttempt(RetryAttempt),
    Notification(Notification),
    RunState(RunState),
    ModelError(ModelError),
    StreamDone,
    StreamBegin,
    SetCurrentTool(ToolName),
    ClearCurrentTool,
    AutoCompact(AutoCompact),
    ContextWarning(ContextWarning),
    EnvironmentFault(EnvironmentFault),
    AgentLifecycle(AgentLifecycle),
    TasksChanged(TasksChanged),
    InputAdopted(InputAdopted),
    GoalUpdated(GoalUpdated),
    SessionTitleUpdated(SessionTitleUpdated),
    RequestOverridesUnsent(RequestOverridesUnsent),
    Other(String),
}

impl CoreEvent {
    pub fn decode(json: &str) -> Result<Self, String> {
        let value: Value = serde_json::from_str(json).map_err(|e| e.to_string())?;
        let Value::Object(map) = value else {
            return Err("event is not an object".into());
        };
        if map.len() != 1 {
            return Err(format!("event has {} tags", map.len()));
        }
        let Some((tag, data)) = map.into_iter().next() else {
            return Err("empty event".into());
        };
        fn de<T: serde::de::DeserializeOwned>(data: Value) -> Result<T, String> {
            serde_json::from_value(data).map_err(|e| e.to_string())
        }
        Ok(match tag.as_str() {
            "text_chunk" => CoreEvent::TextChunk(de(data)?),
            "thinking_chunk" => CoreEvent::ThinkingChunk(de(data)?),
            "output_segment_begin" => CoreEvent::OutputSegmentBegin(de(data)?),
            "output_segment_end" => CoreEvent::OutputSegmentEnd(de(data)?),
            "thinking_discarded" => CoreEvent::ThinkingDiscarded(de(data)?),
            "tool_start" => CoreEvent::ToolStart(de(data)?),
            "tool_progress" => CoreEvent::ToolProgress(de(data)?),
            "tool_result" => CoreEvent::ToolResult(de(data)?),
            "usage" => CoreEvent::Usage(de(data)?),
            "retry_notice" => CoreEvent::RetryNotice(de(data)?),
            "wait_notice" => CoreEvent::WaitNotice(de(data)?),
            "retry_attempt" => CoreEvent::RetryAttempt(de(data)?),
            "notification" => CoreEvent::Notification(de(data)?),
            "run_state" => CoreEvent::RunState(de(data)?),
            "model_error" => CoreEvent::ModelError(de(data)?),
            "stream_done" => CoreEvent::StreamDone,
            "stream_begin" => CoreEvent::StreamBegin,
            "set_current_tool" => CoreEvent::SetCurrentTool(de(data)?),
            "clear_current_tool" => CoreEvent::ClearCurrentTool,
            "auto_compact" => CoreEvent::AutoCompact(de(data)?),
            "context_warning" => CoreEvent::ContextWarning(de(data)?),
            "environment_fault" => CoreEvent::EnvironmentFault(de(data)?),
            "agent_lifecycle" => CoreEvent::AgentLifecycle(de(data)?),
            "tasks_changed" => CoreEvent::TasksChanged(TasksChanged::from_value(data)?),
            "input_adopted" => CoreEvent::InputAdopted(de(data)?),
            "goal_updated" => CoreEvent::GoalUpdated(de(data)?),
            "session_title_updated" => CoreEvent::SessionTitleUpdated(de(data)?),
            "request_overrides_unsent" => CoreEvent::RequestOverridesUnsent(de(data)?),
            _ => CoreEvent::Other(tag),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct AskOption {
    pub label: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub preview: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct AskQuestion {
    pub question: String,
    #[serde(default)]
    pub header: String,
    #[serde(default)]
    pub multi: bool,
    pub options: Vec<AskOption>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PermissionChoice {
    AllowOnce,
    AllowSession,
    DenyOnce,
    DenySession,
    AllowTool,
    DenyTool,
}

fn known_choices<'de, D>(deserializer: D) -> Result<Vec<PermissionChoice>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let tokens: Vec<Value> = Deserialize::deserialize(deserializer)?;
    Ok(tokens
        .into_iter()
        .filter_map(|token| serde_json::from_value(token).ok())
        .collect())
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct PermissionTool {
    #[serde(default)]
    pub namespace: String,
    pub name: String,
    #[serde(default)]
    pub binding: String,
    #[serde(default)]
    pub server: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct PermissionCandidate {
    pub rule_id: String,
    #[serde(default)]
    pub scope: String,
    #[serde(default)]
    pub target: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct PermissionRequest {
    #[serde(default)]
    pub request_id: String,
    #[serde(default)]
    pub tool_call_id: String,
    #[serde(default)]
    pub hard_to_undo: bool,
    pub tool: PermissionTool,
    #[serde(default)]
    pub policy_generation: u64,
    #[serde(default)]
    pub arguments_json: String,
    #[serde(default, deserialize_with = "known_choices")]
    pub responses: Vec<PermissionChoice>,
    #[serde(default)]
    pub candidate: Option<PermissionCandidate>,
    #[serde(default)]
    pub reason: Option<String>,
}

impl PermissionRequest {
    pub fn widen(&self, response: UiResponse) -> UiResponse {
        let UiResponse::Permission {
            choice,
            request_id,
            policy_generation,
            rule_id,
        } = response
        else {
            return response;
        };
        let wider = match choice {
            PermissionChoice::AllowSession => PermissionChoice::AllowTool,
            PermissionChoice::DenySession => PermissionChoice::DenyTool,
            other => other,
        };
        if wider != choice && self.responses.contains(&wider) {
            return UiResponse::Permission {
                choice: wider,
                request_id,
                policy_generation,
                rule_id: None,
            };
        }
        UiResponse::Permission {
            choice,
            request_id,
            policy_generation,
            rule_id,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UiRequest {
    AskQuestion(Vec<AskQuestion>),
    Permission(Box<PermissionRequest>),
}

impl UiRequest {
    pub fn decode(json: &str) -> Result<Self, String> {
        let value: Value = serde_json::from_str(json).map_err(|e| e.to_string())?;
        if value.get("type").and_then(Value::as_str) == Some("permission") {
            return serde_json::from_value(value)
                .map(|r| UiRequest::Permission(Box::new(r)))
                .map_err(|e| e.to_string());
        }
        if let Some(questions) = value.get("ask_question") {
            return serde_json::from_value(questions.clone())
                .map(UiRequest::AskQuestion)
                .map_err(|e| e.to_string());
        }
        Err("unknown ui request".into())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UiResponse {
    Answers(Vec<Vec<String>>),
    Permission {
        choice: PermissionChoice,
        request_id: String,
        policy_generation: u64,
        rule_id: Option<String>,
    },
    Unavailable,
}

pub const ASK_CHAT_SENTINEL: &str = "\u{0}__cc_chat_about_this__";

impl UiResponse {
    pub fn encode(&self) -> Option<String> {
        let value = match self {
            UiResponse::Answers(answers) => serde_json::json!({
                "answers": answers
                    .iter()
                    .map(|values| serde_json::json!({ "values": values }))
                    .collect::<Vec<_>>()
            }),
            UiResponse::Permission {
                choice,
                request_id,
                policy_generation,
                rule_id,
            } => {
                let mut v = serde_json::json!({
                    "permission": choice,
                    "request_id": request_id,
                    "policy_generation": policy_generation,
                });
                if let Some(rule) = rule_id {
                    v["rule_id"] = Value::String(rule.clone());
                }
                v
            }
            UiResponse::Unavailable => return None,
        };
        Some(value.to_string())
    }
}
