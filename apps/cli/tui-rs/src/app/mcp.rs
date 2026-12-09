use std::time::Duration;
use std::time::Instant;

use super::Effect;
use super::UiState;
use super::reports;
use super::reports::Purpose;
use crate::kernel::Slot;

pub const MCP_POLL: Duration = Duration::from_millis(500);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Progress {
    pub total: u64,
    pub settled: u64,
    pub failed: u64,
    pub needs_auth: u64,
}

impl Progress {
    pub fn connecting(&self) -> bool {
        self.settled < self.total
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tone {
    Progress,
    Warning,
    Failure,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Notice {
    pub text: String,
    pub tone: Tone,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Watch {
    pub progress: Option<Progress>,
    pub acknowledged: bool,
    pub polling: bool,
    pub checked: Option<Instant>,
}

impl Default for Watch {
    fn default() -> Self {
        Self {
            progress: None,
            acknowledged: false,
            polling: true,
            checked: None,
        }
    }
}

impl Watch {
    pub fn acknowledge(&mut self) {
        if self.progress.is_some_and(|p| !p.connecting()) {
            self.acknowledged = true;
        }
    }

    pub fn restart(&mut self) {
        *self = Self::default();
    }

    pub fn notice(&self) -> Option<Notice> {
        notice(self.progress?, self.acknowledged)
    }
}

pub fn parse(describe: &str) -> Option<Progress> {
    let value: serde_json::Value = serde_json::from_str(describe).ok()?;
    let configured = value.get("configured")?;
    let count = |key: &str| configured[key].as_u64().unwrap_or(0);
    Some(Progress {
        total: count("total"),
        settled: count("settled"),
        failed: count("failed"),
        needs_auth: count("needs_auth"),
    })
}

pub fn notice(p: Progress, acknowledged: bool) -> Option<Notice> {
    if p.total == 0 {
        return None;
    }
    if p.connecting() {
        return Some(Notice {
            text: format!("connecting to MCP servers ({}/{})", p.settled, p.total),
            tone: Tone::Progress,
        });
    }
    if acknowledged || p.failed == 0 {
        return None;
    }
    let auth = p.needs_auth.min(p.failed);
    let other = p.failed - auth;
    let mut parts = Vec::new();
    if other != 0 {
        let noun = if other == 1 { "server" } else { "servers" };
        parts.push(format!("{other} MCP {noun} failed"));
    }
    if auth != 0 {
        let noun = if auth == 1 {
            "server needs"
        } else {
            "servers need"
        };
        parts.push(format!("{auth} MCP {noun} auth"));
    }
    Some(Notice {
        text: format!("{} · /mcp", parts.join(", ")),
        tone: if other != 0 {
            Tone::Failure
        } else {
            Tone::Warning
        },
    })
}

pub fn tick(state: &mut UiState, now: Instant) -> Option<Effect> {
    let watch = &mut state.mcp;
    if !watch.polling
        || watch
            .checked
            .is_some_and(|at| now.saturating_duration_since(at) < MCP_POLL)
    {
        return None;
    }
    watch.checked = Some(now);
    Some(reports::ask(
        Purpose::McpProgress,
        Slot::McpDescribe,
        "{}".into(),
    ))
}

pub fn polled(state: &mut UiState, json: Result<String, String>) -> Vec<Effect> {
    let progress = json.ok().as_deref().and_then(parse);
    let watch = &mut state.mcp;
    watch.polling = progress.is_some_and(|p| p.connecting());
    if watch.progress == progress {
        return Vec::new();
    }
    let before = watch.notice();
    watch.progress = progress;
    if watch.notice() == before {
        return Vec::new();
    }
    vec![Effect::Redraw]
}
