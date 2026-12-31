use crate::kernel::share::BusyReason;
use crate::kernel::share::ForkFailure;
use crate::kernel::share::ForkProgress;
use crate::kernel::share::Holder;
use crate::kernel::share::HolderPhase;
use crate::kernel::share::Occupant;
use crate::kernel::share::Probed;
use crate::kernel::share::Refusal;

pub const DELETED_TITLE: &str = "Session deleted";
pub const DELETED: &str = "This session was deleted in another app.";
pub const UNAVAILABLE_TITLE: &str = "Session unavailable";
pub const UNAVAILABLE: &str = "The session was not found, or it cannot be read; check permissions.";
pub const CHECK_AGAIN: &str = "Press r to check again, or esc to start a new session.";
pub const CHECKING_TITLE: &str = "Checking…";
pub const CHECKING: &str = "Read-only here until the session state is confirmed.";
pub const WAKEUP_LEFT_BEHIND: &str =
    "Scheduled wake-up cancelled: you left the session it belonged to.";
pub const HANDING_TITLE: &str = "Being handed over";
pub const OPENING: &str = "Opening session…";
pub const SYNCING_TITLE: &str = "Loading the latest content…";
pub const SYNCING: &str = "Sending is paused until it is shown.";
pub const LOAD_FAILED_TITLE: &str = "Could not load the latest content";
pub const READ_FAILED: &str = "Cannot load the latest messages. Retrying…";
pub const ELSEWHERE_TITLE: &str = "In use elsewhere";
pub const COMMAND_PLACEHOLDER: &str = "command…";
pub const NO_RESULT: &str = "no result";
pub const RELEASED: &str = "Released. This session can now be continued in another app.";
pub const SEND_TO_CONTINUE: &str = "Send a message to continue here.";
pub const GOAL_PAUSED: &str =
    "Goal paused: this session may have been continued elsewhere. /goal resume to continue it.";
pub const UNSAVED_WARNING: &str =
    "Warning: the last turn could not be saved to the shared session folder.";
pub const OTHER_SESSION_OPEN: &str =
    "Not sent: this session is not the one that is open. Open it again with /resume.";
pub const GOAL_KEEPS_SESSION: &str = "Not released: the goal could not be saved.";
pub const SAVING: &str = "Saving before exit… · ctrl+c exit now";
pub const COPYING: &str = "Copying session…";
pub const COPY_KEPT: &str = "The copy was not deleted and is still in the session list.";
pub const TURN_AT_RISK: &str = "Warning: this turn may not have been saved in the session.";
pub const HANDOFF_IN_PROGRESS: &str =
    "session is being handed over to another app; try again in a few seconds";
pub const TITLE_PREFIX: &str = "[read-only] ";
pub const PENDING_MODEL_PREFIX: &str = "Model queued: ";
pub const OPENING_WAIT_NOTICE: &str = "Session is still opening. Try again once it opens.";
pub const TAKEOVER_WAIT_NOTICE: &str = "Continue this session first, then try again.";
pub const DRAFT_MAX: usize = 60;
pub const NAME_MAX: usize = 32;

pub fn model_after_takeover(name: &str) -> String {
    format!("{PENDING_MODEL_PREFIX}{name} will apply after you continue this session.")
}

pub fn model_after_open(name: &str) -> String {
    format!("{PENDING_MODEL_PREFIX}{name} will apply once the session opens.")
}

pub fn app_name(raw: &str) -> Option<String> {
    let clean = crate::term::title::sanitize(raw);
    let mut chars = clean.trim().chars();
    let head: String = chars.by_ref().take(NAME_MAX).collect();
    if head.is_empty() {
        return None;
    }
    let tail = if chars.next().is_some() { "…" } else { "" };
    Some(format!("{head}{tail}"))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum App {
    MetaWork,
    MetaCodes,
    Other(String),
    Unknown,
}

impl App {
    pub fn of(product: Option<&str>) -> Self {
        match product.map(str::trim) {
            None | Some("") => Self::Unknown,
            Some("metawork") => Self::MetaWork,
            Some("metacodes" | "metacodes-agentcore") => Self::MetaCodes,
            Some(other) => app_name(other).map_or(Self::Unknown, Self::Other),
        }
    }

    pub fn name(&self) -> &str {
        match self {
            Self::MetaWork => "MetaWork",
            Self::MetaCodes => "another MetaCodes window",
            Self::Other(name) => name,
            Self::Unknown => "another app",
        }
    }

    pub fn opening(&self) -> String {
        let name = self.name();
        match self {
            Self::MetaCodes | Self::Unknown => {
                format!("{}{}", name[..1].to_uppercase(), &name[1..])
            }
            Self::MetaWork | Self::Other(_) => name.to_string(),
        }
    }

    fn becomes(&self) -> &str {
        match self {
            Self::MetaCodes => "the other window",
            other => other.name(),
        }
    }
}

fn pid(holder: &Holder) -> String {
    holder
        .pid
        .map(|pid| format!(" (pid {pid})"))
        .unwrap_or_default()
}

pub fn in_use(app: &App) -> String {
    match app {
        App::Unknown => ELSEWHERE_TITLE.to_string(),
        app => format!("In use in {}", app.name()),
    }
}

pub fn running(app: &App, seconds: u64) -> String {
    format!("Running in {} · {}", app.name(), duration(seconds))
}

pub fn duration(seconds: u64) -> String {
    match seconds {
        0..60 => format!("{seconds}s"),
        60..3600 => format!("{}m {}s", seconds / 60, seconds % 60),
        _ => format!("{}h {}m", seconds / 3600, seconds % 3600 / 60),
    }
}

pub fn continued(app: &App) -> String {
    format!("Continued in {}", app.name())
}

pub fn continued_note(draft: bool) -> String {
    let kept = if draft { "Your draft is kept. " } else { "" };
    format!("Read-only here. {kept}Press c to continue here.")
}

pub fn takeover_note(app: &App) -> String {
    format!(
        "Read-only here. Press c to continue here; {} becomes read-only.",
        app.becomes()
    )
}

pub const RUNNING_NOTE: &str = "Read-only here. You can continue here when the run finishes.";

pub fn started_run(app: &App) -> String {
    format!(
        "{} started a run. You can continue here when it finishes.",
        app.opening()
    )
}

pub fn busy(app: &App, reason: BusyReason) -> String {
    let who = app.opening();
    match reason {
        BusyReason::Run => RUNNING_NOTE.to_string(),
        BusyReason::Compact => {
            format!("{who} is compacting this session. You can continue here when it finishes.")
        }
        BusyReason::AwaitingUser => {
            format!("{who} is waiting for your answer in this session. Answer it there first.")
        }
        BusyReason::BackgroundJob => {
            format!("{who} still has background tasks in this session. Stop them there first.")
        }
        BusyReason::Migrating => {
            "This session is being reorganized. It will be available in a moment.".to_string()
        }
    }
}

pub fn refused(app: &App, refusal: Refusal) -> String {
    let who = app.opening();
    match refusal {
        Refusal::Busy(reason) => busy(app, reason),
        Refusal::ShareCopyUnsaved => {
            format!("{who} is saving this session. Try again in a moment.")
        }
        Refusal::HostQueue => format!("{who} still has queued messages in this session."),
        Refusal::HostBusy => {
            format!("{who} is busy with this session. Try again in a moment.")
        }
    }
}

pub fn no_response(app: &App, holder: &Holder) -> String {
    format!(
        "{} did not respond{}. Close the session there, or press f to fork.",
        app.opening(),
        pid(holder)
    )
}

pub fn cannot_hand_over(app: &App, holder: &Holder) -> String {
    match app {
        App::Unknown => format!(
            "Another app{} has this session open and cannot hand it over. Close it there, or press f to fork.",
            pid(holder)
        ),
        _ => format!(
            "It cannot hand over from there{}. Close the session there, or press f to fork.",
            pid(holder)
        ),
    }
}

pub fn asking(app: &App) -> String {
    format!("Asking {} to release this session…", app.name())
}

pub fn being_handed(app: &App) -> String {
    format!("This session is being handed to {}.", app.name())
}

pub fn handing_over(app: &App) -> String {
    format!("Handing over to {}…", app.name())
}

pub fn load_failed(why: &str) -> String {
    let why = super::load_failure::in_words(why);
    format!("Could not load the session. Press r to try again. ({why})")
}

pub fn denied(told: &str) -> String {
    let mut chars = told.chars();
    let first = chars.next().into_iter().flat_map(char::to_uppercase);
    format!("{}{}.", first.collect::<String>(), chars.as_str())
}

pub fn read_only(app: &App) -> String {
    format!("Read-only: in use in {}. Continue here first.", app.name())
}

pub fn rename_refused(app: &App) -> String {
    format!("In use in {}. Continue here first.", app.name())
}

pub fn loaded(count: usize) -> String {
    match count {
        1 => "Loaded 1 new message.".to_string(),
        n => format!("Loaded {n} new messages."),
    }
}

pub fn unseen(count: usize) -> String {
    match count {
        1 => "↓ 1 new message".to_string(),
        n => format!("↓ {n} new messages"),
    }
}

pub fn history_changed(app: &App) -> String {
    format!("History changed in {}.", app.name())
}

pub fn continued_here(app: &App, loaded_messages: usize) -> String {
    let who = match app {
        App::MetaCodes => "The other window".to_string(),
        app => app.opening(),
    };
    let mut text = format!("Continued here. {who} is now read-only.");
    if loaded_messages > 0 {
        text.push(' ');
        text.push_str(&loaded(loaded_messages));
    }
    text
}

pub fn released_there(app: &App) -> String {
    format!(
        "{} released this session. You can continue here.",
        app.opening()
    )
}

pub fn did_not_take_over(app: &App) -> String {
    format!(
        "{} did not take over. You can continue here.",
        app.opening()
    )
}

pub fn had_already_released(app: &App) -> String {
    format!(
        "{} had already released this session. You can continue here.",
        app.opening()
    )
}

pub fn message_not_sent(app: &App) -> String {
    format!(
        "{} just wrote new content; it is loaded above. Your message was not sent.",
        app.opening()
    )
}

pub fn confirm_loop(app: &App) -> [String; 2] {
    [
        format!(
            "{} has a loop or scheduled wake-up running in this session.",
            app.opening()
        ),
        "Continuing here stops it. It will not restart by itself.".to_string(),
    ]
}

pub fn loop_stopped(app: Option<&App>, host_loop: bool) -> String {
    let what = if host_loop {
        "Loop stopped"
    } else {
        "Scheduled wake-up cancelled"
    };
    match app {
        Some(app) => format!("{what}: this session was continued in {}.", app.name()),
        None => format!("{what}: this session was released."),
    }
}

pub fn fork_failed(failure: &ForkFailure) -> String {
    match failure {
        ForkFailure::NoSpace => "Fork failed: not enough disk space.".to_string(),
        ForkFailure::Failed(why) => {
            let why = super::load_failure::in_words(why);
            format!("Fork failed: {}.", why.trim_end_matches('.'))
        }
    }
}

fn counted(count: usize, one: &str) -> String {
    match count {
        1 => format!("1 {one}"),
        n => format!("{n} {one}s"),
    }
}

fn saved_files(count: usize) -> String {
    match count {
        1 => "1 saved file (image or tool output)".to_string(),
        n => format!("{n} saved files (images or tool outputs)"),
    }
}

pub fn copying(progress: Option<&ForkProgress>) -> String {
    let Some(progress) = progress else {
        return COPYING.to_string();
    };
    let files = match progress.files_total {
        Some(0) => return COPYING.to_string(),
        Some(total) => format!(
            "{} of {}",
            progress.files_done,
            counted(total as usize, "file")
        ),
        None if progress.files_done == 0 => return COPYING.to_string(),
        None => counted(progress.files_done as usize, "file"),
    };
    let percent = match (progress.files_total, progress.bytes_total) {
        (Some(_), Some(total)) if total > 0 => {
            let done = u128::from(progress.bytes_done.min(total));
            format!(" ({}%)", done * 100 / u128::from(total))
        }
        _ => String::new(),
    };
    format!("{COPYING} {files}{percent}")
}

pub fn copy_missing(count: usize) -> String {
    format!(
        "The copy is missing {} that the original no longer has.",
        saved_files(count)
    )
}

pub fn copy_incomplete(count: usize) -> String {
    format!("{} could not be copied.", saved_files(count))
}

pub fn still_open_here(why: &str) -> String {
    let why = super::sessions::shown(why);
    format!(
        "Warning: the previous session is still open here, so other apps can only read it for now ({}). Trying again.",
        why.trim_end_matches('.')
    )
}

pub fn goal_unsaved(why: &str) -> String {
    let why = super::sessions::shown(why);
    format!(
        "Warning: the goal could not be saved: {}.",
        why.trim_end_matches('.')
    )
}

pub fn goal_only_here(why: &str) -> String {
    let why = super::sessions::shown(why);
    format!(
        "Warning: the goal change is in effect here but could not be saved: {}.",
        why.trim_end_matches('.')
    )
}

pub fn unsaved_detail(category: &str) -> String {
    format!(
        "Other apps will not see it. ({})",
        super::sessions::shown(category)
    )
}

const ENGINE_PREFIXES: [&str; 9] = [
    "CoreError: ",
    "InvalidState: ",
    "InvalidArgument: ",
    "InternalError: ",
    "LogicalSessionConflict: ",
    "core error: ",
    "invalid state: ",
    "invalid argument: ",
    "internal error: ",
];

pub(super) fn strip_engine_prefixes(mut text: &str) -> &str {
    loop {
        let trimmed = text.trim();
        let next = ENGINE_PREFIXES
            .iter()
            .find_map(|prefix| trimmed.strip_prefix(prefix));
        match next {
            Some(rest) => text = rest,
            None => return trimmed,
        }
    }
}

pub(super) fn is_internal_token(text: &str) -> bool {
    text.is_empty()
        || (!text.contains(' ')
            && text.bytes().any(|b| b.is_ascii_uppercase())
            && text
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b':')))
}

pub(super) fn readable_part(mut text: &str) -> Option<&str> {
    loop {
        text = text.trim().trim_end_matches('.');
        if is_internal_token(text) {
            return None;
        }
        match text.rsplit_once(": ") {
            Some((head, tail)) if is_internal_token(tail.trim()) => text = head,
            _ => return Some(text),
        }
    }
}

pub fn release_failed(why: &str) -> String {
    if let Some(problem) = super::load_failure::Problem::of(why) {
        return format!("Not released: {}.", problem.says().trim_end_matches('.'));
    }
    let cleaned = super::load_failure::in_words(why);
    match readable_part(strip_engine_prefixes(&cleaned)) {
        Some(readable) => format!("Not released: {readable}."),
        None => {
            "Not released: could not hand over this session; try again in a moment.".to_string()
        }
    }
}

pub fn release_refused(refusal: Option<Refusal>) -> String {
    let why = match refusal {
        Some(Refusal::Busy(BusyReason::Run)) => "a reply is still running",
        Some(Refusal::Busy(BusyReason::Compact)) => "the conversation is being compacted",
        Some(Refusal::Busy(BusyReason::AwaitingUser)) => "it is waiting for your answer",
        Some(Refusal::Busy(BusyReason::BackgroundJob)) => {
            "background tasks are still running (ctrl+x ctrl+k stops them)"
        }
        Some(Refusal::Busy(BusyReason::Migrating)) => "it is being reorganized",
        Some(Refusal::ShareCopyUnsaved) => {
            "the last turn could not be saved to the shared session folder"
        }
        Some(Refusal::HostQueue) => "queued messages are waiting",
        Some(Refusal::HostBusy) | None => "it is busy; try again in a moment",
    };
    format!("Not released: {why}.")
}

pub fn draft_line(draft: &str) -> String {
    let line = super::sessions::shown(draft);
    let mut chars = line.chars();
    let head: String = chars.by_ref().take(DRAFT_MAX).collect();
    let tail = if chars.next().is_some() { "…" } else { "" };
    format!("\"{head}{tail}\"")
}

pub fn row_mark(probed: &Probed) -> Option<(bool, String)> {
    match &probed.occupant {
        Occupant::Own => None,
        Occupant::Free => probed
            .request
            .is_some()
            .then(|| (false, "○ handing over".to_string())),
        Occupant::Held(holder) => {
            let app = App::of(holder.product.as_deref());
            Some(match (&app, holder.phase) {
                (App::Unknown, _) | (_, HolderPhase::Unknown) => {
                    (false, "○ open elsewhere".to_string())
                }
                (app, HolderPhase::Busy(_) | HolderPhase::Syncing) => {
                    (true, format!("● running in {}", app.name()))
                }
                (app, HolderPhase::Idle | HolderPhase::Yielding) => {
                    (false, format!("○ open in {}", app.name()))
                }
            })
        }
    }
}

pub fn refusal_without_terminal(holder: &Holder) -> String {
    let app = App::of(holder.product.as_deref());
    format!(
        "session is in use in {}{}; close it there, or run interactively to continue here",
        app.name(),
        pid(holder)
    )
}
