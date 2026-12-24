use super::Effect;
use super::UiState;
use super::calls::ContextReading;
use crate::composer::paste;
use crate::kernel::Call;
use crate::kernel::Kernel;
use crate::kernel::Reply;
use crate::kernel::event::SavedMessage;
use crate::transcript::CellKind;

pub const MESSAGE_TOO_LARGE: &str = "message_exceeds_context_window";
pub const PENDING_TOO_LARGE: &str = "pending_message_exceeds_context_window";

pub const MESSAGE_NEXT: &str = "Your text is back in the input box. Shorten it, or switch to a model with a larger context window: /model";
pub const PENDING_NEXT: &str = "Your text is back in the input box. Remove the earlier message with /rewind, or start a new conversation with /clear.";
pub const INPUT_NEXT: &str = "Your text is back in the input box.";
pub const NOTHING_TO_REWIND: &str = "Nothing to rewind: every message has an answer.";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LeftOut {
    Message,
    Pending,
}

impl LeftOut {
    pub fn of(code: Option<&str>) -> Option<LeftOut> {
        match code? {
            MESSAGE_TOO_LARGE => Some(LeftOut::Message),
            PENDING_TOO_LARGE => Some(LeftOut::Pending),
            _ => None,
        }
    }

    pub fn notice(self, message: &str) -> String {
        let next = match self {
            LeftOut::Message => MESSAGE_NEXT,
            LeftOut::Pending => PENDING_NEXT,
        };
        format!("Not sent: {message}\n{next}")
    }
}

pub fn left_out(state: &UiState) -> Option<LeftOut> {
    LeftOut::of(state.model_error.as_ref()?.code.as_deref())
}

pub fn put_back(state: &mut UiState, text: &str) {
    if text.is_empty() {
        return;
    }
    let restored = match &state.state_root {
        Some(root) if paste::is_large(text) => match paste::store(root, text) {
            Some(placeholder) => {
                state
                    .session_pastes
                    .extend(paste::placeholder_id(&placeholder));
                placeholder
            }
            None => text.to_string(),
        },
        _ => text.to_string(),
    };
    let draft = state.draft_text();
    let combined = if draft.is_empty() {
        restored
    } else {
        format!("{restored}\n{draft}")
    };
    state.history_browsing = false;
    state.set_draft(&combined);
}

pub fn refused_input(error: &str) -> Option<String> {
    error
        .strip_prefix("ResourceLimit")
        .map(|rest| rest.trim_start_matches(':').trim().to_string())
}

pub fn submitted(local: u64, result: Result<u64, String>) -> super::Event {
    let refused = result.as_ref().err().and_then(|err| refused_input(err));
    super::Event::InputSubmitted {
        local,
        input_id: result.ok(),
        refused,
    }
}

pub fn input_refused(state: &mut UiState, local: u64, detail: &str) -> Vec<Effect> {
    let Some(at) = state.queued.iter().position(|q| q.local == local) else {
        return Vec::new();
    };
    let queued = state.queued.remove(at);
    put_back(state, &queued.text);
    let text = if detail.is_empty() {
        format!("Not sent.\n{INPUT_NEXT}")
    } else {
        format!("Not sent: {detail}\n{INPUT_NEXT}")
    };
    state.transcript.push(CellKind::Error, &text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rewound {
    pub removed: usize,
    pub text: String,
    pub context: Option<ContextReading>,
}

pub fn unanswered_start(messages: &[SavedMessage]) -> Option<usize> {
    let after = messages
        .iter()
        .rposition(|m| m.role == "assistant")
        .map_or(0, |i| i + 1);
    messages[after..]
        .iter()
        .position(super::is_prompt)
        .map(|i| after + i)
}

fn prompt_text(m: &SavedMessage) -> String {
    let mut text = String::new();
    for b in m
        .blocks
        .iter()
        .filter(|b| b.kind == "text" && !b.host_injected)
    {
        let body = super::strip_host_context(&b.text);
        if body.is_empty() {
            continue;
        }
        if !text.is_empty() {
            text.push('\n');
        }
        text.push_str(body);
    }
    text
}

pub fn rewind<K: Kernel + ?Sized>(kernel: &mut K) -> Result<Rewound, String> {
    let messages = match kernel.call(&Call::Conversation)? {
        Reply::Messages(messages) => messages,
        _ => return Err("the conversation could not be read".to_string()),
    };
    let Some(start) = unanswered_start(&messages) else {
        return Ok(Rewound {
            removed: 0,
            text: String::new(),
            context: None,
        });
    };
    let prompts: Vec<&SavedMessage> = messages[start..]
        .iter()
        .filter(|m| super::is_prompt(m))
        .collect();
    let text = prompts
        .iter()
        .map(|m| prompt_text(m))
        .filter(|t| !t.is_empty())
        .collect::<Vec<_>>()
        .join("\n\n");
    kernel.call(&Call::Rewind(messages[start].index as u64 + 1))?;
    Ok(Rewound {
        removed: prompts.len(),
        text,
        context: super::calls::describe_context(kernel),
    })
}

pub fn rewound(state: &mut UiState, result: Result<Rewound, String>) -> Vec<Effect> {
    let (kind, text) = match result {
        Ok(r) if r.removed == 0 => (CellKind::CommandResult, NOTHING_TO_REWIND.to_string()),
        Ok(r) => {
            if let Some(reading) = r.context {
                state.adopt_context(reading);
            }
            put_back(state, &r.text);
            let what = if r.removed == 1 {
                "your last message, which got no answer".to_string()
            } else {
                format!("your last {} messages, which got no answer", r.removed)
            };
            (
                CellKind::CommandResult,
                format!("Removed {what}; the text is back in the input box."),
            )
        }
        Err(err) => (CellKind::ResultDanger, format!("/rewind failed: {err}")),
    };
    state.transcript.push(kind, &text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}
