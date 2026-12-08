#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum StallGate {
    #[default]
    HostDefault,
    Enforce,
    Observe,
    Off,
}

impl StallGate {
    pub fn from_flag(arg: &str) -> Option<Self> {
        match arg {
            "--stall-gate" => Some(StallGate::Enforce),
            "--stall-gate-observe" => Some(StallGate::Observe),
            "--no-stall-gate" => Some(StallGate::Off),
            _ => None,
        }
    }

    pub fn interactive_mode(self) -> Option<&'static str> {
        match self {
            StallGate::HostDefault | StallGate::Enforce => Some("enforce"),
            StallGate::Observe => Some("observe"),
            StallGate::Off => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunJournal {
    DurableWorkspace,
    Ephemeral,
}

impl RunJournal {
    pub fn for_session(unbound: bool, saved_session: bool) -> Self {
        if unbound && !saved_session {
            RunJournal::Ephemeral
        } else {
            RunJournal::DurableWorkspace
        }
    }

    pub fn run_control(self) -> bool {
        self == RunJournal::DurableWorkspace
    }
}

pub fn run_constraints(journal: RunJournal, stall_gate: StallGate) -> String {
    let durable = journal == RunJournal::DurableWorkspace;
    serde_json::json!({
        "journal": durable,
        "project_rules": durable,
        "policy": {
            "stall_gate": stall_gate.interactive_mode().map(|mode| serde_json::json!({ "mode": mode })),
        },
    })
    .to_string()
}

pub fn abandoned_notice(describe: &str) -> Option<String> {
    serde_json::from_str::<serde_json::Value>(describe)
        .ok()?
        .get("run_control")?
        .get("abandoned_notice")?
        .as_str()
        .filter(|notice| !notice.is_empty())
        .map(str::to_owned)
}

#[derive(Debug, Default)]
pub struct AbandonedNotice {
    last: String,
}

impl AbandonedNotice {
    pub fn take_new(&mut self, describe: &str) -> Option<String> {
        let notice = abandoned_notice(describe).unwrap_or_default();
        if notice == self.last {
            return None;
        }
        self.last = notice.clone();
        (!notice.is_empty()).then_some(notice)
    }
}
