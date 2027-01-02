use serde::Deserialize;

use super::event::SavedMessage;
use super::event::SavedPage;

pub const UNSUPPORTED: &str = "Unsupported";
pub const NO_CONTENT: &str = "none";
pub const STATUS_SESSION_IN_USE: u32 = 23;
pub const STATUS_HANDOFF_IN_PROGRESS: u32 = 37;
pub const STATUS_BUSY: u32 = 3;
pub const MAX_PROBED: usize = 200;
pub const SHARING_REVISION: u32 = 38;
pub const CONTENT_CHANGED: &str = "content_changed";
pub const SESSION_OPEN: &str = "session_open";
pub const INVALID_CONTENT_ID: &str = "invalid_content_id";
const DIGEST_CHARS: usize = 64;
const MAX_READ_RESTARTS: usize = 5;

#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(transparent)]
pub struct ContentId(String);

impl ContentId {
    pub fn new(text: impl Into<String>) -> Self {
        Self(text.into())
    }

    pub fn well_formed(&self) -> bool {
        if self.0 == NO_CONTENT {
            return true;
        }
        let parts: Vec<&str> = self.0.split(':').collect();
        let [bytes, transcript, compaction] = parts[..] else {
            return false;
        };
        let digest = |text: &str| {
            text.len() == DIGEST_CHARS
                && text.bytes().all(|c| matches!(c, b'0'..=b'9' | b'a'..=b'f'))
        };
        bytes.bytes().all(|c| c.is_ascii_digit())
            && (bytes == "0" || !bytes.starts_with('0'))
            && bytes.parse::<u64>().is_ok()
            && digest(transcript)
            && digest(compaction)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(transparent)]
pub struct RequestId(String);

impl RequestId {
    pub fn new(text: impl Into<String>) -> Self {
        Self(text.into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct JobId(pub u64);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Hint {
    pub message_count: u64,
    pub last_modified_ns: i128,
    pub transcript_bytes: u64,
    pub compact_boundary: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BusyReason {
    Run,
    Compact,
    AwaitingUser,
    BackgroundJob,
    Migrating,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HolderPhase {
    Syncing,
    Idle,
    Busy(BusyReason),
    Yielding,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HandoffSupport {
    Supported,
    Unsupported,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Holder {
    pub product: Option<String>,
    pub pid: Option<u32>,
    pub phase: HolderPhase,
    pub phase_since_ms: i64,
    pub wakeups: u32,
    pub handoff: HandoffSupport,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Occupant {
    Free,
    Own,
    Held(Holder),
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct SeenRequest {
    pub request_id: RequestId,
    #[serde(default)]
    pub requester_product: String,
    #[serde(default)]
    pub mine: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    Busy(BusyReason),
    ShareCopyUnsaved,
    HostQueue,
    HostBusy,
}

impl Refusal {
    pub fn parse(code: &str) -> Self {
        match code {
            "run" => Self::Busy(BusyReason::Run),
            "compact" => Self::Busy(BusyReason::Compact),
            "awaiting_user" => Self::Busy(BusyReason::AwaitingUser),
            "background_job" => Self::Busy(BusyReason::BackgroundJob),
            "migrating" => Self::Busy(BusyReason::Migrating),
            "share_copy_unsaved" => Self::ShareCopyUnsaved,
            "host_queue" => Self::HostQueue,
            _ => Self::HostBusy,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SeenReply {
    pub request_id: RequestId,
    pub reason: Refusal,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Probed {
    pub occupant: Occupant,
    pub request: Option<SeenRequest>,
    pub reply: Option<SeenReply>,
    pub hint: Hint,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Found {
    There(Box<Probed>),
    Deleted,
    Denied,
    Missing,
}

impl Found {
    pub fn there(self) -> Option<Probed> {
        match self {
            Self::There(probed) => Some(*probed),
            Self::Deleted | Self::Denied | Self::Missing => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Probe {
    pub session_id: String,
    pub found: Found,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HandoffAnswer {
    Free,
    Requested(RequestId),
    HolderBusy(BusyReason),
    Unsupported,
    Pending,
    NotFound,
    Failed(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostReason {
    Queue,
    Busy,
}

impl HostReason {
    pub fn code(self) -> &'static str {
        match self {
            Self::Queue => "host_queue",
            Self::Busy => "host_busy",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenRefusal {
    InUse,
    HandingOver,
    Busy(String),
    Failed(String),
}

pub const ACCESS_DENIED: &str = "session_access_denied";

pub fn mark_denied(detail: &str, dir: &str) -> String {
    format!("{detail} [{ACCESS_DENIED}: {dir}]")
}

pub fn split_denied(text: &str) -> (&str, Option<&str>) {
    let marker = format!(" [{ACCESS_DENIED}: ");
    let parts = text
        .split_once(&marker)
        .and_then(|(detail, dir)| Some((detail, dir.strip_suffix(']')?)));
    match parts {
        Some((detail, dir)) => (detail, Some(dir)),
        None => (text, None),
    }
}

pub fn refusal_detail(json: &str, detail: String) -> String {
    #[derive(Default, Deserialize)]
    struct Raw {
        #[serde(default)]
        error: String,
        #[serde(default)]
        path: String,
        #[serde(default)]
        cause: String,
    }
    let raw: Raw = serde_json::from_str(json).unwrap_or_default();
    if raw.error == ACCESS_DENIED
        || (raw.error == "transcript_unreadable" && raw.cause == "AccessDenied")
    {
        mark_denied(&detail, &raw.path)
    } else {
        detail
    }
}

pub fn open_refusal(status: u32, detail: String) -> OpenRefusal {
    match status {
        STATUS_SESSION_IN_USE => OpenRefusal::InUse,
        STATUS_HANDOFF_IN_PROGRESS => OpenRefusal::HandingOver,
        STATUS_BUSY => OpenRefusal::Busy(detail),
        known if known < STATUS_HANDOFF_IN_PROGRESS => OpenRefusal::Failed(detail),
        _ => OpenRefusal::InUse,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionText {
    pub content_id: ContentId,
    pub messages: Vec<SavedMessage>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Wrote {
    Nothing,
    Repaired,
    AppendedOwn,
    Initial,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Confirmed {
    Synced { wrote: Wrote, content_id: ContentId },
    ChangedElsewhere { content_id: ContentId },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Prepared {
    Ready { wakeups: u32, content_id: ContentId },
    NotReady(Refusal),
    NotReadyUnsaved(Refusal),
    RetryLater,
    RequestCancelled,
    GoalUnsaved(String),
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Settlement {
    pub turn_unsaved: bool,
    pub goal_unsaved: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Exit {
    Settled(Settlement),
    Unfinished,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CopiedSession {
    pub session_id: String,
    pub content_id: ContentId,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Forked {
    pub copy: CopiedSession,
    pub missing: usize,
    pub failed: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ForkFailure {
    NoSpace,
    Failed(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ForkProgress {
    pub files_done: u64,
    pub files_total: Option<u64>,
    pub bytes_done: u64,
    pub bytes_total: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Removal {
    Deleted,
    Kept(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Job {
    Open {
        session_id: String,
    },
    Read {
        session_id: String,
        offset: usize,
        image_data: bool,
    },
    ConfirmSynced {
        content_id: ContentId,
    },
    PrepareYield {
        request: Option<RequestId>,
    },
    Fork {
        session_id: String,
        title: String,
    },
    DeleteCopy(CopiedSession),
    Rename {
        session_id: String,
        custom_title: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JobResult {
    Opened(Result<(), OpenRefusal>),
    Read(Result<SessionText, String>),
    Confirmed(Result<Confirmed, String>),
    Prepared(Result<Prepared, String>),
    Forked(Result<Forked, ForkFailure>),
    CopyDeleted(Removal),
    Renamed(Result<String, String>),
}

impl Job {
    pub fn failed(&self, why: String) -> JobResult {
        match self {
            Job::Open { .. } => JobResult::Opened(Err(OpenRefusal::Failed(why))),
            Job::Read { .. } => JobResult::Read(Err(why)),
            Job::ConfirmSynced { .. } => JobResult::Confirmed(Err(why)),
            Job::PrepareYield { .. } => JobResult::Prepared(Err(why)),
            Job::Fork { .. } => JobResult::Forked(Err(ForkFailure::Failed(why))),
            Job::DeleteCopy(_) => JobResult::CopyDeleted(Removal::Kept(why)),
            Job::Rename { .. } => JobResult::Renamed(Err(why)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JobDone {
    pub job: JobId,
    pub result: JobResult,
}

pub fn probe_request(cwd: &str, ids: &[String]) -> String {
    serde_json::json!({
        "cwd": cwd,
        "session_ids": &ids[..ids.len().min(MAX_PROBED)],
    })
    .to_string()
}

pub fn ask_handoff_request(cwd: &str, session_id: &str) -> String {
    serde_json::json!({ "cwd": cwd, "session_id": session_id, "action": "request" }).to_string()
}

pub fn cancel_handoff_request(cwd: &str, session_id: &str, request: &RequestId) -> String {
    serde_json::json!({
        "cwd": cwd,
        "session_id": session_id,
        "action": "cancel",
        "request_id": request.as_str(),
    })
    .to_string()
}

pub fn decode_handoff_answer(status: u32, json: &str, detail: &str) -> HandoffAnswer {
    #[derive(Default, Deserialize)]
    struct Raw {
        #[serde(default)]
        outcome: String,
        #[serde(default)]
        request_id: Option<RequestId>,
        #[serde(default)]
        error: String,
        #[serde(default)]
        busy_reason: Option<String>,
    }
    let raw: Raw = serde_json::from_str(json).unwrap_or_default();
    if status == 0 {
        return match (raw.outcome.as_str(), raw.request_id) {
            ("free", _) => HandoffAnswer::Free,
            ("requested", Some(request)) => HandoffAnswer::Requested(request),
            _ => HandoffAnswer::Failed("request_handoff gave no outcome".to_string()),
        };
    }
    match raw.error.as_str() {
        "holder_busy" => {
            HandoffAnswer::HolderBusy(match raw.busy_reason.as_deref().map(Refusal::parse) {
                Some(Refusal::Busy(reason)) => reason,
                _ => BusyReason::Run,
            })
        }
        "handoff_unsupported" => HandoffAnswer::Unsupported,
        "request_pending" => HandoffAnswer::Pending,
        "session_not_found" => HandoffAnswer::NotFound,
        SESSION_OPEN => HandoffAnswer::Free,
        _ => HandoffAnswer::Failed(detail.to_string()),
    }
}

pub fn decode_polled(json: &str) -> Result<Option<SeenRequest>, String> {
    #[derive(Deserialize)]
    struct Raw {
        request: Option<SeenRequest>,
    }
    serde_json::from_str::<Raw>(json)
        .map(|raw| raw.request)
        .map_err(|e| e.to_string())
}

pub fn decode_progress(json: &str) -> Option<ForkProgress> {
    #[derive(Deserialize)]
    struct Raw {
        state: String,
        #[serde(default)]
        files_done: u64,
        #[serde(default)]
        files_total: Option<u64>,
        #[serde(default)]
        bytes_done: u64,
        #[serde(default)]
        bytes_total: Option<u64>,
    }
    let raw: Raw = serde_json::from_str(json).ok()?;
    (raw.state == "running").then_some(ForkProgress {
        files_done: raw.files_done,
        files_total: raw.files_total,
        bytes_done: raw.bytes_done,
        bytes_total: raw.bytes_total,
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Imported {
    pub session_id: String,
    pub missing: usize,
    pub failed: usize,
}

pub fn decode_imported(status: u32, json: &str, detail: &str) -> Result<Imported, ForkFailure> {
    #[derive(Default, Deserialize)]
    struct Counts {
        #[serde(default)]
        missing: usize,
        #[serde(default)]
        failed: usize,
    }
    #[derive(Default, Deserialize)]
    struct Raw {
        #[serde(default)]
        session_id: String,
        #[serde(default)]
        tool_results: Option<Counts>,
        #[serde(default)]
        error: String,
    }
    let raw: Raw = serde_json::from_str(json).unwrap_or_default();
    if status != 0 {
        return Err(if raw.error == "insufficient_space" {
            ForkFailure::NoSpace
        } else {
            ForkFailure::Failed(detail.to_string())
        });
    }
    if raw.session_id.is_empty() {
        return Err(ForkFailure::Failed(
            "import_session named no session".to_string(),
        ));
    }
    let counts = raw.tool_results.unwrap_or_default();
    Ok(Imported {
        session_id: raw.session_id,
        missing: counts.missing,
        failed: counts.failed,
    })
}

pub fn delete_copy_request(
    abi_revision: u32,
    cwd: &str,
    copy: &CopiedSession,
) -> Result<String, String> {
    if abi_revision < SHARING_REVISION {
        return Err(UNSUPPORTED.to_string());
    }
    if !copy.content_id.well_formed() {
        return Err(INVALID_CONTENT_ID.to_string());
    }
    Ok(serde_json::json!({
        "cwd": cwd,
        "session_id": copy.session_id,
        "expected_content_id": copy.content_id.as_str(),
    })
    .to_string())
}

pub fn decode_removal(status: u32, json: &str) -> Removal {
    #[derive(Default, Deserialize)]
    struct Raw {
        #[serde(default)]
        deleted: bool,
        #[serde(default)]
        error: Option<String>,
    }
    let raw: Raw = serde_json::from_str(json).unwrap_or_default();
    if status == 0 && raw.deleted {
        return Removal::Deleted;
    }
    Removal::Kept(raw.error.unwrap_or_else(|| format!("status {status}")))
}

pub fn read_request(
    cwd: &str,
    session_id: &str,
    offset: usize,
    limit: usize,
    image_data: bool,
) -> String {
    serde_json::json!({
        "cwd": cwd,
        "session_id": session_id,
        "offset": offset,
        "limit": limit,
        "include_image_data": image_data,
    })
    .to_string()
}

#[derive(Deserialize)]
struct RawOccupancy {
    state: String,
    #[serde(default, rename = "self")]
    own: bool,
    #[serde(default)]
    product: Option<String>,
    #[serde(default)]
    pid: Option<u32>,
    #[serde(default)]
    phase: Option<String>,
    #[serde(default)]
    busy_reason: Option<String>,
    #[serde(default)]
    phase_since_ms: i64,
    #[serde(default)]
    wakeups: u32,
    #[serde(default)]
    handoff: Option<HandoffSupport>,
}

impl RawOccupancy {
    fn occupant(self) -> Occupant {
        if self.state == "free" {
            return Occupant::Free;
        }
        if self.own {
            return Occupant::Own;
        }
        let phase = match (self.phase.as_deref(), self.busy_reason.as_deref()) {
            (Some("syncing"), _) => HolderPhase::Syncing,
            (Some("idle"), _) => HolderPhase::Idle,
            (Some("yielding"), _) => HolderPhase::Yielding,
            (Some("busy"), Some(code)) => match Refusal::parse(code) {
                Refusal::Busy(reason) => HolderPhase::Busy(reason),
                _ => HolderPhase::Busy(BusyReason::Run),
            },
            (Some("busy"), None) => HolderPhase::Busy(BusyReason::Run),
            _ => HolderPhase::Unknown,
        };
        Occupant::Held(Holder {
            product: self.product.filter(|p| !p.is_empty()),
            pid: self.pid,
            phase,
            phase_since_ms: self.phase_since_ms,
            wakeups: self.wakeups,
            handoff: self.handoff.unwrap_or(HandoffSupport::Unsupported),
        })
    }
}

#[derive(Deserialize)]
struct RawReply {
    request_id: RequestId,
    #[serde(default)]
    reason: String,
}

#[derive(Deserialize)]
struct RawProbe {
    session_id: String,
    exists: bool,
    #[serde(default)]
    deleted: bool,
    #[serde(default)]
    access_denied: bool,
    #[serde(default)]
    occupancy: Option<RawOccupancy>,
    #[serde(default)]
    handoff_request: Option<SeenRequest>,
    #[serde(default)]
    handoff_reply: Option<RawReply>,
    #[serde(default)]
    message_count: u64,
    #[serde(default)]
    last_modified_ns: i128,
    #[serde(default)]
    transcript_bytes: u64,
    #[serde(default)]
    compact_boundary: u64,
    #[serde(default)]
    title: String,
}

#[derive(Deserialize)]
struct RawProbes {
    sessions: Vec<RawProbe>,
}

pub fn decode_probes(json: &str) -> Result<Vec<Probe>, String> {
    let raw: RawProbes = serde_json::from_str(json).map_err(|e| e.to_string())?;
    raw.sessions
        .into_iter()
        .map(|p| {
            if !p.exists {
                return Ok(Probe {
                    session_id: p.session_id,
                    found: if p.deleted {
                        Found::Deleted
                    } else if p.access_denied {
                        Found::Denied
                    } else {
                        Found::Missing
                    },
                });
            }
            let occupancy = p
                .occupancy
                .ok_or_else(|| format!("session {} has no occupancy", p.session_id))?;
            Ok(Probe {
                session_id: p.session_id,
                found: Found::There(Box::new(Probed {
                    occupant: occupancy.occupant(),
                    request: p.handoff_request,
                    reply: p.handoff_reply.map(|r| SeenReply {
                        request_id: r.request_id,
                        reason: Refusal::parse(&r.reason),
                    }),
                    hint: Hint {
                        message_count: p.message_count,
                        last_modified_ns: p.last_modified_ns,
                        transcript_bytes: p.transcript_bytes,
                        compact_boundary: p.compact_boundary,
                    },
                    title: p.title,
                })),
            })
        })
        .collect()
}

pub fn decode_confirmed(json: &str) -> Result<Confirmed, String> {
    #[derive(Deserialize)]
    struct Raw {
        synced: bool,
        #[serde(default)]
        wrote: String,
        content_id: ContentId,
    }
    let raw: Raw = serde_json::from_str(json).map_err(|e| e.to_string())?;
    if !raw.synced {
        return Ok(Confirmed::ChangedElsewhere {
            content_id: raw.content_id,
        });
    }
    Ok(Confirmed::Synced {
        wrote: match raw.wrote.as_str() {
            "repaired" => Wrote::Repaired,
            "appended_own" => Wrote::AppendedOwn,
            "initial" => Wrote::Initial,
            _ => Wrote::Nothing,
        },
        content_id: raw.content_id,
    })
}

pub fn decode_prepared(json: &str) -> Result<Prepared, String> {
    #[derive(Deserialize)]
    struct Raw {
        ready: bool,
        #[serde(default)]
        reason: String,
        #[serde(default)]
        wakeups: u32,
        #[serde(default)]
        content_id: Option<ContentId>,
        #[serde(default)]
        turn_unsaved: bool,
    }
    let raw: Raw = serde_json::from_str(json).map_err(|e| e.to_string())?;
    if raw.ready {
        return Ok(Prepared::Ready {
            wakeups: raw.wakeups,
            content_id: raw
                .content_id
                .ok_or_else(|| "prepare_yield gave no content_id".to_string())?,
        });
    }
    Ok(match raw.reason.as_str() {
        "retry_later" => Prepared::RetryLater,
        "request_cancelled" => Prepared::RequestCancelled,
        other => {
            let refusal = Refusal::parse(other);
            if raw.turn_unsaved && refusal != Refusal::ShareCopyUnsaved {
                Prepared::NotReadyUnsaved(refusal)
            } else {
                Prepared::NotReady(refusal)
            }
        }
    })
}

pub fn read_consistently(
    offset: usize,
    mut fetch: impl FnMut(usize) -> Result<SavedPage, String>,
) -> Result<SessionText, String> {
    'restart: for _ in 0..MAX_READ_RESTARTS {
        let mut messages = Vec::new();
        let mut seen: Option<ContentId> = None;
        let mut at = offset;
        loop {
            let page = fetch(at)?;
            let id = page
                .content_id
                .ok_or_else(|| "read_messages gave no content_id".to_string())?;
            if seen.as_ref().is_some_and(|first| *first != id) {
                continue 'restart;
            }
            messages.extend(page.messages);
            match page.next_offset {
                Some(next) if next > at => {
                    seen = Some(id);
                    at = next;
                }
                _ => {
                    return Ok(SessionText {
                        content_id: id,
                        messages,
                    });
                }
            }
        }
    }
    Err("the session kept changing while it was read".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "0123456789abcdef01234567";

    fn probe(occupancy: &str, rest: &str) -> Probed {
        let json = format!(
            r#"{{"sessions":[{{"session_id":"{ID}","exists":true,"occupancy":{occupancy},
               "handoff_request":null,"handoff_reply":null,"message_count":4,
               "last_modified_ns":1766400000000000001,"transcript_bytes":900,"compact_boundary":2,
               "title":"t","title_source":"auto","archived":false,"format_version":1{rest}}}]}}"#
        );
        decode_probes(&json)
            .unwrap()
            .remove(0)
            .found
            .there()
            .unwrap()
    }

    #[test]
    fn a_copy_is_deleted_with_its_content_id_and_never_through_an_older_engine() {
        let id = format!("900:{}:{}", "0a".repeat(32), "f9".repeat(32));
        let copy = CopiedSession {
            session_id: ID.into(),
            content_id: ContentId::new(id.clone()),
        };
        for older in [0, 34, SHARING_REVISION - 1] {
            assert_eq!(
                delete_copy_request(older, "/work", &copy),
                Err(UNSUPPORTED.to_string())
            );
        }
        for able in [SHARING_REVISION, SHARING_REVISION + 1] {
            let request = delete_copy_request(able, "/work", &copy).unwrap();
            assert_eq!(
                serde_json::from_str::<serde_json::Value>(&request).unwrap(),
                serde_json::json!({
                    "cwd": "/work",
                    "session_id": ID,
                    "expected_content_id": id,
                })
            );
        }
    }

    #[test]
    fn only_a_content_id_the_engine_could_have_given_is_sent_with_a_deletion() {
        let digest = "0a".repeat(32);
        let asked = |id: &str| {
            let copy = CopiedSession {
                session_id: ID.into(),
                content_id: ContentId::new(id),
            };
            delete_copy_request(SHARING_REVISION, "/work", &copy)
        };
        for good in [
            NO_CONTENT.to_string(),
            format!("0:{digest}:{digest}"),
            format!("18446744073709551615:{digest}:{digest}"),
        ] {
            assert!(asked(&good).is_ok(), "{good}");
        }
        for bad in [
            String::new(),
            "None".into(),
            "4:900:2".into(),
            format!(":{digest}:{digest}"),
            format!("+1:{digest}:{digest}"),
            format!("01:{digest}:{digest}"),
            format!("18446744073709551616:{digest}:{digest}"),
            format!("1:{digest}"),
            format!("1:{digest}:{digest}:"),
            format!("1:{digest}:{}", digest.to_uppercase()),
            format!("1:{digest}:{}", &digest[1..]),
        ] {
            assert_eq!(asked(&bad), Err(INVALID_CONTENT_ID.to_string()), "{bad}");
        }
    }

    #[test]
    fn every_refused_deletion_keeps_the_copy_and_the_reason_comes_from_the_answer() {
        assert_eq!(
            decode_removal(0, r#"{"session_id":"a","deleted":true}"#),
            Removal::Deleted
        );
        assert_eq!(
            decode_removal(
                0,
                r#"{"session_id":"a","deleted":true,"legacy_retained":true}"#
            ),
            Removal::Deleted
        );
        let kept = |why: &str| Removal::Kept(why.to_string());
        for (status, error) in [
            (STATUS_SESSION_IN_USE, CONTENT_CHANGED),
            (STATUS_SESSION_IN_USE, SESSION_OPEN),
            (13, "transcript_delete_failed"),
            (1, INVALID_CONTENT_ID),
        ] {
            let json = format!(r#"{{"error":"{error}","session_id":"a"}}"#);
            assert_eq!(decode_removal(status, &json), kept(error));
        }
        for unclear in ["", "{}", "not json"] {
            assert_eq!(decode_removal(23, unclear), kept("status 23"));
            assert_eq!(decode_removal(0, unclear), kept("status 0"));
        }
    }

    #[test]
    fn every_answer_to_a_handoff_request_has_its_meaning() {
        let ok = |json: &str| decode_handoff_answer(0, json, "");
        assert_eq!(ok(r#"{"outcome":"free"}"#), HandoffAnswer::Free);
        assert_eq!(
            ok(r#"{"outcome":"requested","request_id":"00aa","holder":{"state":"held"}}"#),
            HandoffAnswer::Requested(RequestId::new("00aa"))
        );
        assert!(matches!(ok("{}"), HandoffAnswer::Failed(_)));
        let refused = |json: &str| decode_handoff_answer(9, json, "detail");
        for (json, expected) in [
            (
                r#"{"error":"holder_busy","phase":"busy","busy_reason":"awaiting_user"}"#,
                HandoffAnswer::HolderBusy(BusyReason::AwaitingUser),
            ),
            (
                r#"{"error":"holder_busy","phase":"syncing","busy_reason":null}"#,
                HandoffAnswer::HolderBusy(BusyReason::Run),
            ),
            (
                r#"{"error":"handoff_unsupported"}"#,
                HandoffAnswer::Unsupported,
            ),
            (r#"{"error":"request_pending"}"#, HandoffAnswer::Pending),
            (r#"{"error":"session_not_found"}"#, HandoffAnswer::NotFound),
            (r#"{"error":"session_open"}"#, HandoffAnswer::Free),
            (
                r#"{"error":"handoff_unwritable"}"#,
                HandoffAnswer::Failed("detail".into()),
            ),
            ("", HandoffAnswer::Failed("detail".into())),
        ] {
            assert_eq!(refused(json), expected, "{json}");
        }
    }

    #[test]
    fn a_poll_answers_with_the_waiting_request_or_none() {
        assert_eq!(decode_polled(r#"{"request":null}"#), Ok(None));
        let request = decode_polled(
            r#"{"request":{"request_id":"00aa","requester_product":"metawork","requested_at_ms":5}}"#,
        )
        .unwrap()
        .unwrap();
        assert_eq!(request.request_id, RequestId::new("00aa"));
        assert_eq!(request.requester_product, "metawork");
        assert!(decode_polled("").is_err());
    }

    #[test]
    fn a_copy_reports_its_losses_its_progress_and_a_full_disk() {
        assert_eq!(
            decode_imported(
                0,
                r#"{"session_id":"a","tool_results":{"referenced":5,"copied":2,"missing":1,"failed":2,"bytes":9}}"#,
                ""
            ),
            Ok(Imported {
                session_id: "a".into(),
                missing: 1,
                failed: 2,
            })
        );
        assert_eq!(
            decode_imported(13, r#"{"error":"insufficient_space"}"#, "full"),
            Err(ForkFailure::NoSpace)
        );
        assert_eq!(
            decode_imported(13, r#"{"error":"not_a_session"}"#, "bad"),
            Err(ForkFailure::Failed("bad".into()))
        );
        assert!(decode_imported(0, "{}", "").is_err());

        assert_eq!(decode_progress(r#"{"state":"none"}"#), None);
        assert_eq!(
            decode_progress(
                r#"{"state":"running","files_done":3,"files_total":null,"bytes_done":7,"bytes_total":null}"#
            ),
            Some(ForkProgress {
                files_done: 3,
                files_total: None,
                bytes_done: 7,
                bytes_total: None,
            })
        );
    }

    #[test]
    fn an_occupancy_answer_names_the_holder_its_phase_and_the_hint() {
        let seen = probe(
            r#"{"state":"held","self":false,"product":"metawork","pid":4821,"phase":"busy",
                "busy_reason":"compact","phase_since_ms":1766400000000,"wakeups":2,"handoff":"supported"}"#,
            "",
        );
        assert_eq!(
            seen.occupant,
            Occupant::Held(Holder {
                product: Some("metawork".into()),
                pid: Some(4821),
                phase: HolderPhase::Busy(BusyReason::Compact),
                phase_since_ms: 1_766_400_000_000,
                wakeups: 2,
                handoff: HandoffSupport::Supported,
            })
        );
        assert_eq!(
            seen.hint,
            Hint {
                message_count: 4,
                last_modified_ns: 1_766_400_000_000_000_001,
                transcript_bytes: 900,
                compact_boundary: 2,
            }
        );
        assert_eq!(probe(r#"{"state":"free"}"#, "").occupant, Occupant::Free);
        assert_eq!(
            probe(r#"{"state":"held","self":true,"pid":1}"#, "").occupant,
            Occupant::Own
        );
    }

    #[test]
    fn a_holder_without_an_extended_record_is_unknown_and_cannot_hand_over() {
        let Occupant::Held(holder) = probe(r#"{"state":"held","self":false,"pid":7}"#, "").occupant
        else {
            panic!("held");
        };
        assert_eq!(holder.product, None);
        assert_eq!(holder.phase, HolderPhase::Unknown);
        assert_eq!(holder.handoff, HandoffSupport::Unsupported);
    }

    #[test]
    fn a_refused_read_keeps_the_directory_the_engine_names() {
        let detail = "the saved sessions are there, but this process may not read them";
        let dir = r"C:\Users\me\[old] sessions\0001";
        let json = serde_json::json!({ "error": ACCESS_DENIED, "path": dir }).to_string();
        let marked = refusal_detail(&json, detail.to_string());
        assert_eq!(split_denied(&marked), (detail, Some(dir)));
        assert_eq!(
            split_denied(&refusal_detail(
                r#"{"error":"session_access_denied"}"#,
                detail.to_string()
            )),
            (detail, Some(""))
        );
        for other in [
            r#"{"error":"session_not_found","path":"/x"}"#,
            "",
            "not json",
        ] {
            assert_eq!(refusal_detail(other, detail.to_string()), detail);
        }
        assert_eq!(split_denied(detail), (detail, None));
        assert_eq!(
            decode_handoff_answer(8, &json, &marked),
            HandoffAnswer::Failed(marked.clone())
        );
    }

    #[test]
    fn a_missing_session_is_only_deleted_when_the_engine_says_so() {
        for (tail, found) in [
            ("", Found::Missing),
            (r#","deleted":false"#, Found::Missing),
            (r#","deleted":true"#, Found::Deleted),
            (r#","deleted":false,"access_denied":true"#, Found::Denied),
        ] {
            let json = format!(r#"{{"sessions":[{{"session_id":"{ID}","exists":false{tail}}}]}}"#);
            assert_eq!(
                decode_probes(&json).unwrap(),
                vec![Probe {
                    session_id: ID.into(),
                    found,
                }]
            );
        }
    }

    #[test]
    fn an_unknown_status_counts_as_in_use() {
        assert_eq!(open_refusal(23, "x".into()), OpenRefusal::InUse);
        assert_eq!(open_refusal(37, "x".into()), OpenRefusal::HandingOver);
        assert_eq!(open_refusal(99, "x".into()), OpenRefusal::InUse);
        assert_eq!(
            open_refusal(1, "bad".into()),
            OpenRefusal::Failed("bad".into())
        );
        assert_eq!(
            open_refusal(3, "later".into()),
            OpenRefusal::Busy("later".into())
        );
    }

    #[test]
    fn confirm_and_prepare_answers_decode() {
        assert_eq!(
            decode_confirmed(r#"{"synced":true,"wrote":"repaired","content_id":"b"}"#),
            Ok(Confirmed::Synced {
                wrote: Wrote::Repaired,
                content_id: ContentId::new("b"),
            })
        );
        assert_eq!(
            decode_confirmed(r#"{"synced":false,"reason":"changed_elsewhere","content_id":"c"}"#),
            Ok(Confirmed::ChangedElsewhere {
                content_id: ContentId::new("c"),
            })
        );
        assert_eq!(
            decode_prepared(r#"{"ready":true,"wakeups":3,"content_id":"d"}"#),
            Ok(Prepared::Ready {
                wakeups: 3,
                content_id: ContentId::new("d"),
            })
        );
        assert_eq!(
            decode_prepared(r#"{"ready":false,"reason":"background_job"}"#),
            Ok(Prepared::NotReady(Refusal::Busy(BusyReason::BackgroundJob)))
        );
        assert_eq!(
            decode_prepared(r#"{"ready":false,"reason":"background_job","turn_unsaved":true}"#),
            Ok(Prepared::NotReadyUnsaved(Refusal::Busy(
                BusyReason::BackgroundJob
            )))
        );
        assert_eq!(
            decode_prepared(r#"{"ready":false,"reason":"retry_later"}"#),
            Ok(Prepared::RetryLater)
        );
        assert!(decode_prepared(r#"{"ready":true}"#).is_err());
    }

    fn page(id: &str, index: usize, next: Option<usize>) -> SavedPage {
        SavedPage {
            next_offset: next,
            content_id: Some(ContentId::new(id)),
            messages: vec![SavedMessage {
                index,
                ..Default::default()
            }],
        }
    }

    #[test]
    fn pages_of_two_versions_are_read_again_from_the_start() {
        let mut asked = Vec::new();
        let mut answers = vec![
            page("old", 0, Some(1)),
            page("new", 1, None),
            page("new", 0, Some(1)),
            page("new", 1, None),
        ]
        .into_iter();
        let text = read_consistently(0, |offset| {
            asked.push(offset);
            Ok(answers.next().unwrap())
        })
        .unwrap();
        assert_eq!(asked, vec![0, 1, 0, 1]);
        assert_eq!(text.content_id, ContentId::new("new"));
        assert_eq!(
            text.messages.iter().map(|m| m.index).collect::<Vec<_>>(),
            vec![0, 1]
        );
    }

    #[test]
    fn a_session_that_never_settles_is_an_error_and_so_is_a_page_without_an_id() {
        let mut n = 0;
        assert!(
            read_consistently(0, |offset| {
                n += 1;
                Ok(page(&n.to_string(), offset, Some(offset + 1)))
            })
            .is_err()
        );
        let bare = || SavedPage {
            next_offset: None,
            content_id: None,
            messages: Vec::new(),
        };
        assert!(read_consistently(0, |_| Ok(bare())).is_err());
    }

    #[test]
    fn a_read_asks_for_no_image_data() {
        let request: serde_json::Value =
            serde_json::from_str(&read_request("/p", ID, 3, 10, false)).unwrap();
        assert_eq!(request["include_image_data"], false);
        assert_eq!(request["offset"], 3);
    }
}
