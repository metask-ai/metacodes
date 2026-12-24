use super::sessions;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Problem {
    Damaged,
    TooLarge,
    Unreadable,
    Missing,
    Newer,
}

const TOO_LARGE: [&str; 2] = ["TranscriptTooLarge", "TranscriptLineTooLarge"];
const NEWER: [&str; 2] = [
    "UnsupportedTranscriptFormat",
    "unsupported transcript format",
];
const MISSING: [&str; 3] = [
    "session_not_found",
    "TranscriptNotFound",
    "no saved session with this id",
];
const UNREADABLE: [&str; 3] = ["AccessDenied", "OpenFailed", "ReadFailed"];
const DAMAGED: [&str; 13] = [
    "InvalidTranscript",
    "InvalidMeta",
    "UnparsableRecord",
    "SyntaxError",
    "UnexpectedToken",
    "UnexpectedEndOfInput",
    "MissingField",
    "UnknownField",
    "DuplicateField",
    "InvalidNumber",
    "InvalidEnumTag",
    "InvalidCharacter",
    "LengthMismatch",
];

impl Problem {
    pub fn of(status_line: &str) -> Option<Self> {
        let names = |list: &[&str]| list.iter().any(|name| status_line.contains(name));
        if names(&NEWER) {
            Some(Self::Newer)
        } else if names(&TOO_LARGE) {
            Some(Self::TooLarge)
        } else if names(&MISSING) {
            Some(Self::Missing)
        } else if names(&UNREADABLE) {
            Some(Self::Unreadable)
        } else if names(&DAMAGED) {
            Some(Self::Damaged)
        } else {
            None
        }
    }

    pub fn says(self) -> &'static str {
        match self {
            Self::Damaged => "its saved file is damaged",
            Self::TooLarge => {
                "it is larger than metacodes can load (16 MiB per message, 128 MiB in all)"
            }
            Self::Unreadable => {
                "its saved files could not be opened; check that you may read and write them"
            }
            Self::Missing => "session not found, or it cannot be read; check permissions",
            Self::Newer => "it was saved by a newer version; update metacodes to open it",
        }
    }
}

fn clean(text: &str) -> String {
    sessions::shown(text)
        .chars()
        .filter(|c| !crate::term::title::is_disallowed(*c))
        .collect()
}

pub fn reason(detail: &str, status_line: &str) -> String {
    let engine = clean(if detail.trim().is_empty() {
        status_line
    } else {
        detail
    });
    match Problem::of(status_line) {
        Some(Problem::Missing) => Problem::Missing.says().to_string(),
        Some(problem) => format!("{} ({engine})", problem.says()),
        None => engine,
    }
}

pub fn in_words(why: &str) -> String {
    match Problem::of(why) {
        Some(Problem::Missing) => Problem::Missing.says().to_string(),
        _ => clean(why),
    }
}

fn sentence(text: String) -> String {
    if text.ends_with(['.', '!', '?']) {
        text
    } else {
        format!("{text}.")
    }
}

pub fn named(label: &str) -> String {
    let label = crate::term::title::sanitize(label);
    if label.is_empty() {
        sessions::NO_TITLE.to_string()
    } else {
        label
    }
}

const LABEL_COLS: usize = 60;

fn not_opened(label: &str, reason: String) -> String {
    let label = crate::transcript::tool_card::truncate(&named(label), LABEL_COLS, "…");
    sentence(format!("Could not open '{label}': {reason}"))
}

pub const STILL_HERE: &str = "You are still in the session you had open.";
pub const NEXT_STEP: &str = "Press enter to open the selected session, or esc to start a new one.";

pub const BACK_IN_THE_PROMPT: &str =
    "What was waiting to be sent was not sent; it is back in the prompt.";

pub fn lost_pastes(count: usize) -> String {
    match count {
        1 => "1 pasted text in it can no longer be read; paste it again.".to_string(),
        n => format!("{n} pasted texts in it can no longer be read; paste them again."),
    }
}

pub fn during_a_session(label: &str, why: &str) -> String {
    format!("{} {STILL_HERE}", not_opened(label, reason(why, why)))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FailedStart {
    Unresolved {
        query: String,
        detail: String,
    },
    NotOpened {
        id: String,
        label: String,
        detail: String,
        status_line: String,
    },
}

const QUERY_REFUSED: &str = "error: --resume: ";
const PICK_IN_A_TERMINAL: &str = " Run --resume in a terminal to pick one.";

impl FailedStart {
    pub fn refusal(&self) -> String {
        match self {
            Self::Unresolved { detail, .. } => detail.clone(),
            Self::NotOpened {
                label,
                detail,
                status_line,
                ..
            } => sessions::resume_failure(label, detail, status_line),
        }
    }

    pub fn query(&self) -> Option<&str> {
        match self {
            Self::Unresolved { query, .. } => Some(query),
            Self::NotOpened { .. } => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    pub session_id: Option<String>,
    pub text: String,
}

impl Failure {
    pub fn opening(id: &str, label: &str, why: &str) -> Self {
        Self {
            session_id: Some(id.to_string()),
            text: not_opened(label, reason(why, why)),
        }
    }
}

impl From<&FailedStart> for Failure {
    fn from(failed: &FailedStart) -> Self {
        match failed {
            FailedStart::Unresolved { query, detail } => {
                let detail = detail.strip_prefix(QUERY_REFUSED).unwrap_or(detail);
                let told = detail.lines().next().unwrap_or_default();
                let told = told.strip_suffix(PICK_IN_A_TERMINAL).unwrap_or(told);
                Self {
                    session_id: None,
                    text: not_opened(query, clean(told.trim_end_matches(':'))),
                }
            }
            FailedStart::NotOpened {
                id,
                label,
                detail,
                status_line,
            } => Self {
                session_id: Some(id.clone()),
                text: not_opened(label, reason(detail, status_line)),
            },
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Start {
    #[default]
    Settled,
    Opening,
    Choosing(Option<Failure>),
}

impl Start {
    pub fn choosing(&self) -> bool {
        matches!(self, Self::Choosing(_))
    }

    pub fn failure(&self) -> Option<&Failure> {
        match self {
            Self::Choosing(failure) => failure.as_ref(),
            Self::Settled | Self::Opening => None,
        }
    }
}
