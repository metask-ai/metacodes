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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunSource {
    Prompt,
    Skill,
    Macro,
}

impl RunSource {
    pub fn primary(self) -> bool {
        self == RunSource::Prompt
    }

    pub fn project_rules(self) -> bool {
        self != RunSource::Macro
    }
}

pub fn run_constraints(source: RunSource, journal: RunJournal, stall_gate: StallGate) -> String {
    let durable = source.project_rules() && journal == RunJournal::DurableWorkspace;
    let stall_gate = if source.primary() {
        stall_gate.interactive_mode()
    } else {
        None
    };
    serde_json::json!({
        "journal": durable,
        "project_rules": durable,
        "policy": {
            "stall_gate": stall_gate.map(|mode| serde_json::json!({ "mode": mode })),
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
    session: String,
    last: String,
}

impl AbandonedNotice {
    pub fn take_new(&mut self, describe: &str) -> Option<String> {
        let value = serde_json::from_str::<serde_json::Value>(describe).ok()?;
        let session = value
            .get("session_id")
            .and_then(serde_json::Value::as_str)
            .unwrap_or_default();
        if session != self.session {
            self.session = session.to_string();
            self.last.clear();
        }
        let notice = abandoned_notice(describe).unwrap_or_default();
        if notice == self.last {
            return None;
        }
        self.last = notice.clone();
        (!notice.is_empty()).then_some(notice)
    }
}

pub trait ReopenSteps {
    fn open_durable(&mut self) -> Result<(), String>;
    fn prepare(&mut self) -> Result<(), String>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reopen {
    Settled,
    Open,
    Prepare,
}

impl Reopen {
    pub fn for_journal(journal: RunJournal) -> Self {
        match journal {
            RunJournal::DurableWorkspace => Reopen::Settled,
            RunJournal::Ephemeral => Reopen::Open,
        }
    }

    pub fn run(&mut self, steps: &mut impl ReopenSteps) -> Result<(), String> {
        if *self == Reopen::Open {
            steps.open_durable()?;
            *self = Reopen::Prepare;
        }
        if *self == Reopen::Prepare {
            steps.prepare()?;
            *self = Reopen::Settled;
        }
        Ok(())
    }
}
