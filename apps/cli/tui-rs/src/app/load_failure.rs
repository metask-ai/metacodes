use super::sessions;
use crate::kernel::share::split_denied;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Problem {
    Damaged,
    TooLarge,
    Denied(String),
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
const ACCESS_DENIED: &str = "AccessDenied";
const UNREADABLE: [&str; 2] = ["OpenFailed", "ReadFailed"];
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
        let (engine, dir) = split_denied(status_line);
        let opening = engine.ends_with(ACCESS_DENIED);
        if dir.is_some() || opening {
            let what = if opening { "read or write" } else { "read" };
            let place = dir.map(clean).filter(|dir| !dir.is_empty());
            let place = place.as_deref().unwrap_or("its saved files");
            return Some(Self::Denied(format!("no permission to {what} {place}")));
        }
        let names = |list: &[&str]| list.iter().any(|name| engine.contains(name));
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

    pub fn says(&self) -> &str {
        match self {
            Self::Damaged => "its saved file is damaged",
            Self::TooLarge => "it is larger than metacodes can load",
            Self::Denied(told) => told,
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

fn engine_words(text: &str) -> String {
    clean(split_denied(text).0)
}

pub fn reason(detail: &str, status_line: &str) -> String {
    let engine = engine_words(if detail.trim().is_empty() {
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
    let engine = engine_words(why);
    match Problem::of(why) {
        Some(Problem::Missing) => Problem::Missing.says().to_string(),
        Some(problem) => format!("{}: {engine}", problem.says()),
        None => engine,
    }
}

pub fn denied(why: &str) -> Option<String> {
    match Problem::of(why) {
        Some(Problem::Denied(told)) => Some(told),
        _ => None,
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
const OTHER_FOLDER_PREFIX: &str = "Found in another folder: ";
const OTHER_FOLDER_SUFFIX: &str = ". Run `metacodes --resume` to pick and switch folders.";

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
                if let Some(after) = told
                    .find(OTHER_FOLDER_PREFIX)
                    .map(|pos| &told[pos + OTHER_FOLDER_PREFIX.len()..])
                    && let Some(raw_folders) = after.strip_suffix(OTHER_FOLDER_SUFFIX)
                {
                    let localized = raw_folders
                        .replace(
                            "MetaWork (no folder)",
                            crate::l10n::resume_folder_metawork_auto(),
                        )
                        .replace("unknown folder", crate::l10n::resume_folder_unknown());
                    return Self {
                        session_id: None,
                        text: crate::l10n::resume_other_folder_hint(&clean(&localized)),
                    };
                }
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
