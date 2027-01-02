use std::collections::HashMap;
use std::time::Duration;
use std::time::Instant;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

use super::Effect;
use super::Event;
use super::UiState;
use super::gate;
use super::goal;
use super::load_failure;
use super::load_failure::Start;
use super::sessions;
use super::share_text as text;
use super::share_text::App;
use crate::kernel::Kernel;
use crate::kernel::KernelMsg;
use crate::kernel::OpenTarget;
use crate::kernel::event::SavedMessage;
use crate::kernel::event::show_skill_calls;
use crate::kernel::share::BusyReason;
use crate::kernel::share::Confirmed;
use crate::kernel::share::ContentId;
use crate::kernel::share::CopiedSession;
use crate::kernel::share::Exit;
use crate::kernel::share::ForkFailure;
use crate::kernel::share::ForkProgress;
use crate::kernel::share::Forked;
use crate::kernel::share::Found;
use crate::kernel::share::HandoffAnswer;
use crate::kernel::share::HandoffSupport;
use crate::kernel::share::Hint;
use crate::kernel::share::Holder;
use crate::kernel::share::HolderPhase;
use crate::kernel::share::HostReason;
use crate::kernel::share::Job;
use crate::kernel::share::JobDone;
use crate::kernel::share::JobId;
use crate::kernel::share::JobResult;
use crate::kernel::share::Occupant;
use crate::kernel::share::OpenRefusal;
use crate::kernel::share::Prepared;
use crate::kernel::share::Probe;
use crate::kernel::share::Probed;
use crate::kernel::share::Refusal;
use crate::kernel::share::Removal;
use crate::kernel::share::RequestId;
use crate::kernel::share::SeenRequest;
use crate::kernel::share::SessionText;
use crate::kernel::share::mark_denied;
use crate::kernel::share_steps::ExitClock;
use crate::transcript::Cell;
use crate::transcript::CellKind;

pub const HANDOFF_POLL: Duration = Duration::from_secs(1);
pub const WAKEUP_REST: Duration = Duration::from_secs(15);
pub const WAKEUP_REST_TURNED_AWAY: Duration = Duration::from_secs(60);
pub const TAKEOVER_WAIT: Duration = Duration::from_secs(10);
pub const TAKEOVER_PROBE: Duration = Duration::from_millis(500);
pub const VIEW_PROBE: Duration = Duration::from_secs(2);
pub const UNFOCUSED_PROBE: Duration = Duration::from_secs(10);
pub const LIST_PROBE: Duration = Duration::from_secs(5);
pub const STALE: Duration = Duration::from_secs(5);
pub const FLASH: Duration = Duration::from_secs(2);
pub const COPY_PROBE: Duration = Duration::from_millis(500);
pub const NOTE: Duration = Duration::from_secs(8);
pub const EXIT_WAIT: Duration = Duration::from_secs(5);
pub const EXIT_CEILING: Duration = Duration::from_secs(30);
pub const CLOSED_WINDOW_WAIT: Duration = Duration::from_secs(3);
pub const SAVING_AFTER: Duration = Duration::from_millis(500);
const MAX_CONFIRMS: u8 = 3;

const WITHOUT_SESSION: [&str; 8] = [
    "resume",
    "clear",
    "exit",
    "help",
    "status",
    "transcript",
    "terminal-setup",
    "release",
];
const WHILE_READING: [&str; 8] = [
    "resume",
    "clear",
    "exit",
    "help",
    "status",
    "transcript",
    "model",
    "terminal-setup",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Tail {
    Unread,
    Read {
        len: usize,
        last: Option<Box<SavedMessage>>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Shown {
    pub id: ContentId,
    pub tail: Tail,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Plan {
    All,
    Baseline { from: usize },
    Tail { from: usize },
}

impl Plan {
    fn offset(self) -> usize {
        match self {
            Plan::All => 0,
            Plan::Baseline { from } | Plan::Tail { from } => from,
        }
    }

    fn after(shown: Option<&Shown>, disk: Option<&Hint>) -> Self {
        match shown.map(|s| &s.tail) {
            None => Plan::All,
            Some(Tail::Unread) => match disk {
                Some(hint) => Plan::Baseline {
                    from: (hint.message_count as usize).saturating_sub(1),
                },
                None => Plan::All,
            },
            Some(Tail::Read { len, .. })
                if disk.is_some_and(|hint| (hint.message_count as usize) < *len) =>
            {
                Plan::All
            }
            Some(Tail::Read { len, .. }) => Plan::Tail {
                from: len.saturating_sub(1),
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Remote {
    Free,
    HandingOver(App),
    Held(Holder),
    Gone,
    Unavailable(String),
}

impl Remote {
    fn missing(&self) -> bool {
        matches!(self, Remote::Gone | Remote::Unavailable(_))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Fail {
    Refused(Refusal),
    NoResponse,
    Other(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Takeover {
    None,
    Confirming,
    Requesting {
        request: RequestId,
        deadline: Instant,
    },
    Failed(Fail),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Came {
    Opened,
    HandedOver,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Release {
    There,
    Here,
    Withdrawn,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Reading {
    job: JobId,
    plan: Plan,
    hint: Option<Hint>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ForkedCopy {
    forked: Forked,
    title: String,
}

impl ForkedCopy {
    pub fn missing(&self) -> usize {
        self.forked.missing
    }

    pub fn failed(&self) -> usize {
        self.forked.failed
    }

    fn complete(&self) -> bool {
        self.missing() == 0 && self.failed() == 0
    }

    fn open(&self) -> (OpenTarget, How) {
        let title = (!self.title.is_empty()).then(|| self.title.clone());
        let shown = title.as_deref().unwrap_or(sessions::NO_TITLE);
        let target = OpenTarget {
            id: self.forked.copy.session_id.clone(),
            line: format!("/resume {shown}"),
            title,
            untitled: false,
        };
        (target, How::Fork(self.forked.copy.clone()))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Viewer {
    target: OpenTarget,
    shown: Option<Shown>,
    shown_hint: Option<Hint>,
    disk_hint: Option<Hint>,
    remote: Remote,
    app: App,
    probed_at: Option<Instant>,
    asked_at: Option<Instant>,
    takeover: Takeover,
    came: Came,
    release: Release,
    reading: Option<Reading>,
    read_failed: bool,
    load_failed: Option<String>,
    note: Option<(String, Instant)>,
    unseen: usize,
    flash_until: Option<Instant>,
    entering_command: bool,
    running_since: Option<Instant>,
    copy: Option<ForkedCopy>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Held {
    Line(String),
    PickModel,
    Mode(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum How {
    Switch,
    Fork(CopiedSession),
    Send(Held),
    Takeover { request: Option<RequestId> },
    Retry,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Stage {
    Reading { job: JobId, plan: Plan },
    Confirming { job: JobId, offered: ContentId },
    Settling,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Syncing {
    target: OpenTarget,
    shown: Option<Shown>,
    how: How,
    app: App,
    stage: Stage,
    confirms: u8,
    changed: bool,
    loaded: usize,
    dropped: Vec<super::Queued>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Ready {
    polled_at: Option<Instant>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Yielding {
    job: JobId,
    request: Option<(RequestId, App)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Writer {
    Syncing(Box<Syncing>),
    Ready(Ready),
    Yielding(Yielding),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Attachment {
    Viewer(Box<Viewer>),
    Writer(Writer),
}

impl Default for Attachment {
    fn default() -> Self {
        Self::Writer(Writer::Ready(Ready::default()))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Wakeups {
    Open { turned_away: bool },
    Running { turned_away: bool },
    Resting { until: Instant },
}

impl Default for Wakeups {
    fn default() -> Self {
        Self::Open { turned_away: false }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Opening {
    Viewing {
        job: JobId,
        target: OpenTarget,
        seen: Probed,
        handing: bool,
    },
    Rereading {
        job: JobId,
        target: OpenTarget,
    },
    Locking {
        job: JobId,
        target: OpenTarget,
        how: How,
    },
    Adopting {
        target: OpenTarget,
        how: How,
    },
    Forking {
        job: JobId,
        title: String,
        previous: Option<ForkedCopy>,
        progress: Option<ForkProgress>,
        asked_at: Instant,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Cancelled {
    job: JobId,
    session_id: String,
    unwanted: Option<CopiedSession>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct Draft {
    text: String,
    cursor: usize,
}

impl Draft {
    fn before(self, later: Draft) -> Self {
        if self.text.is_empty() {
            return later;
        }
        if later.text.is_empty() {
            return self;
        }
        Self {
            cursor: self.text.len() + 1 + later.cursor,
            text: format!("{}\n{}", self.text, later.text),
        }
    }

    fn insert(&mut self, typed: &str) {
        self.text.insert_str(self.cursor, typed);
        self.cursor += typed.len();
    }
}

#[derive(Debug, Default)]
pub struct ListWatch {
    pub seen: HashMap<String, Option<Probed>>,
    asked: Vec<String>,
    checked_at: Option<Instant>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingModel {
    pub session_id: Option<String>,
    pub effect: Effect,
}

#[derive(Debug)]
pub struct Share {
    pub on: bool,
    pub focused: bool,
    pub attachment: Attachment,
    pub list: ListWatch,
    pub gate: gate::Gate,
    pub notice: Option<String>,
    pub pending_model: Option<PendingModel>,
    wait_notice_cell: Option<usize>,
    pub saving: bool,
    pub turn_at_risk: bool,
    kept_notices: Vec<Cell>,
    pub(super) list_notice: Option<String>,
    unreleased: Option<String>,
    opening: Option<Opening>,
    cancelled: Vec<Cancelled>,
    cancelled_forks: Vec<JobId>,
    next_job: u64,
    draft: Option<Draft>,
    card_up: bool,
    card_fresh: bool,
    wakeups: Wakeups,
    transcript: Option<JobId>,
    renaming: Option<(JobId, String)>,
    pub(crate) on_screen: Option<String>,
    born: Instant,
}

impl Default for Share {
    fn default() -> Self {
        Self {
            on: false,
            focused: true,
            attachment: Attachment::default(),
            list: ListWatch::default(),
            gate: gate::Gate::new(gate::Timing::INTERACTIVE),
            notice: None,
            pending_model: None,
            wait_notice_cell: None,
            saving: false,
            turn_at_risk: false,
            kept_notices: Vec::new(),
            list_notice: None,
            unreleased: None,
            opening: None,
            cancelled: Vec::new(),
            cancelled_forks: Vec::new(),
            next_job: 0,
            draft: None,
            card_up: false,
            card_fresh: false,
            wakeups: Wakeups::default(),
            transcript: None,
            renaming: None,
            on_screen: None,
            born: Instant::now(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Act {
    Look(OpenTarget),
    LookToView {
        target: OpenTarget,
        handing: bool,
    },
    Probe(String),
    ProbeList(Vec<String>),
    Request(String),
    Cancel {
        session_id: String,
        request: RequestId,
    },
    Poll {
        host_wakeups: u32,
    },
    Decline {
        request: RequestId,
        reason: HostReason,
    },
    AbortYield,
    Start {
        job: JobId,
        work: Job,
    },
    ReadTranscript {
        job: JobId,
        session_id: Option<String>,
    },
    Adopt {
        job: JobId,
    },
    Discard {
        job: JobId,
    },
    ForkProgress {
        job: JobId,
    },
    SettleGoal {
        opened: ContentId,
        current: ContentId,
    },
    HandOver {
        request: Option<RequestId>,
        content_id: ContentId,
        wakeups: u32,
    },
    Drop {
        view: String,
    },
    AnchorGoal,
    Renamed {
        session_id: String,
        result: Result<String, String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HandedOver {
    Released {
        session_id: String,
        wakeups: u32,
        content_id: ContentId,
        seen: Option<Box<Probed>>,
    },
    Withdrawn,
    Nothing,
    Failed(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Answer {
    Looked {
        target: OpenTarget,
        open_here: bool,
        seen: Result<Option<Probed>, String>,
    },
    LookedToView {
        target: OpenTarget,
        handing: bool,
        seen: Result<Option<Probed>, String>,
    },
    Probed {
        session_id: String,
        seen: Result<Option<Probed>, String>,
    },
    ProbedList(Result<Vec<Probe>, String>),
    Requested(HandoffAnswer),
    Polled(Option<SeenRequest>),
    Adopted(Result<(), String>),
    Dropped(Result<(), String>),
    ForkProgress {
        job: JobId,
        progress: Option<ForkProgress>,
    },
    GoalSettled(goal::Settled),
    HandedOver(HandedOver),
}

impl Viewer {
    fn of(target: OpenTarget, came: Came, now: Instant) -> Self {
        Self {
            target,
            shown: None,
            shown_hint: None,
            disk_hint: None,
            remote: Remote::Free,
            app: App::Unknown,
            probed_at: Some(now),
            asked_at: Some(now),
            takeover: Takeover::None,
            came,
            release: Release::There,
            reading: None,
            read_failed: false,
            load_failed: None,
            note: None,
            unseen: 0,
            flash_until: None,
            entering_command: false,
            running_since: None,
            copy: None,
        }
    }

    pub fn session_id(&self) -> &str {
        &self.target.id
    }

    pub fn remote(&self) -> &Remote {
        &self.remote
    }

    pub fn takeover(&self) -> &Takeover {
        &self.takeover
    }

    pub fn app(&self) -> &App {
        &self.app
    }

    pub fn came(&self) -> Came {
        self.came
    }

    pub fn load_failure(&self) -> Option<&str> {
        self.load_failed.as_deref()
    }

    pub fn note(&self) -> Option<&str> {
        self.note.as_ref().map(|(text, _)| text.as_str())
    }

    pub fn read_failed(&self) -> bool {
        self.read_failed
    }

    pub fn unseen(&self) -> usize {
        self.unseen
    }

    pub fn flashing(&self, now: Instant) -> bool {
        self.flash_until.is_some_and(|until| now < until)
    }

    pub fn running_for(&self, now: Instant) -> Option<Duration> {
        self.running_since
            .map(|since| now.saturating_duration_since(since))
    }

    pub fn entering_command(&self) -> bool {
        self.entering_command
    }

    pub fn copy(&self) -> Option<&ForkedCopy> {
        self.copy.as_ref()
    }

    pub fn locked(&self) -> bool {
        self.remote != Remote::Free
            || self.copy.is_some()
            || self.load_failed.is_some()
            || matches!(self.takeover, Takeover::Requesting { .. })
    }

    pub fn stale(&self, now: Instant, focused: bool) -> bool {
        let limit = if focused {
            STALE
        } else {
            UNFOCUSED_PROBE + STALE
        };
        matches!(self.remote, Remote::Held(_))
            && self
                .probed_at
                .is_none_or(|at| now.saturating_duration_since(at) > limit)
    }

    pub fn can_continue(&self, now: Instant, focused: bool) -> bool {
        matches!(
            &self.remote,
            Remote::Held(Holder {
                phase: HolderPhase::Idle,
                handoff: HandoffSupport::Supported,
                ..
            })
        ) && matches!(self.takeover, Takeover::None | Takeover::Failed(_))
            && !self.stale(now, focused)
    }

    pub fn can_fork(&self) -> bool {
        !self.remote.missing()
            && !matches!(self.remote, Remote::HandingOver(_))
            && !matches!(
                self.takeover,
                Takeover::Requesting { .. } | Takeover::Confirming
            )
    }

    fn say(&mut self, text: String, now: Instant) {
        self.note = Some((text, now + NOTE));
    }

    fn sendable(&self) -> bool {
        self.shown.is_some()
            && self.reading.is_none()
            && self.disk_hint.is_some()
            && self.shown_hint == self.disk_hint
    }

    fn probe_every(&self, focused: bool) -> Duration {
        match self.takeover {
            Takeover::Requesting { .. } => TAKEOVER_PROBE,
            _ if focused => VIEW_PROBE,
            _ => UNFOCUSED_PROBE,
        }
    }

    fn locked_by(self, how: How, stage: Stage) -> Syncing {
        Syncing {
            target: self.target,
            shown: self.shown,
            how,
            app: self.app,
            stage,
            confirms: 0,
            changed: false,
            loaded: 0,
            dropped: Vec::new(),
        }
    }
}

impl Viewer {
    fn switched(self, target: OpenTarget, how: How, stage: Stage) -> Syncing {
        let mut syncing = Ready::default().switched(target, how, stage);
        syncing.app = self.app;
        syncing
    }

    fn left(self) -> Ready {
        Ready::default()
    }
}

impl Syncing {
    fn confirmed(self) -> Ready {
        Ready::default()
    }

    fn abandoned(self, why: String, now: Instant) -> Viewer {
        let mut viewer = Viewer::of(self.target, Came::Opened, now);
        viewer.shown = self.shown;
        viewer.app = self.app;
        viewer.load_failed = Some(why);
        viewer
    }
}

impl Ready {
    fn yielding(self, job: JobId, request: Option<(RequestId, App)>) -> Yielding {
        Yielding { job, request }
    }

    fn switched(self, target: OpenTarget, how: How, stage: Stage) -> Syncing {
        Syncing {
            target,
            shown: None,
            how,
            app: App::Unknown,
            stage,
            confirms: 0,
            changed: false,
            loaded: 0,
            dropped: Vec::new(),
        }
    }
}

impl Yielding {
    pub fn app(&self) -> Option<&App> {
        self.request.as_ref().map(|(_, app)| app)
    }

    fn kept(self) -> Ready {
        Ready::default()
    }

    fn released(self, target: OpenTarget, content_id: ContentId, now: Instant) -> Viewer {
        let mut viewer = Viewer::of(target, Came::HandedOver, now);
        viewer.shown = Some(Shown {
            id: content_id,
            tail: Tail::Unread,
        });
        if let Some((_, app)) = self.request {
            viewer.remote = Remote::HandingOver(app.clone());
            viewer.app = app;
            viewer.release = Release::Here;
        }
        viewer
    }
}

impl Share {
    pub fn wakeups_rest(&self, now: Instant) -> bool {
        matches!(self.wakeups, Wakeups::Resting { until } if now < until)
    }

    pub fn wakeup_fired(&mut self) {
        if self.on {
            let turned_away = self.wakeups == Wakeups::Open { turned_away: true };
            self.wakeups = Wakeups::Running { turned_away };
        }
    }

    fn wakeup_put_back(&mut self) {
        if let Wakeups::Running { turned_away } = self.wakeups {
            self.wakeups = Wakeups::Open { turned_away };
        }
    }

    pub fn wakeup_ended(&mut self, now: Instant) {
        if let Wakeups::Running { turned_away } = self.wakeups {
            let rest = if turned_away {
                WAKEUP_REST_TURNED_AWAY
            } else {
                WAKEUP_REST
            };
            self.wakeups = Wakeups::Resting { until: now + rest };
        }
    }

    fn job(&mut self) -> JobId {
        self.next_job += 1;
        JobId(self.next_job)
    }

    pub fn ready(&self) -> bool {
        matches!(self.attachment, Attachment::Writer(Writer::Ready(_)))
    }

    pub fn opening(&self) -> bool {
        self.opening.is_some()
    }

    pub fn copying(&self) -> Option<Option<&ForkProgress>> {
        match &self.opening {
            Some(Opening::Forking { progress, .. }) => Some(progress.as_ref()),
            _ => None,
        }
    }

    pub fn working(&self) -> bool {
        self.opening()
            || self.syncing().is_some()
            || self
                .viewer()
                .is_some_and(|v| matches!(v.takeover, Takeover::Requesting { .. }))
    }

    pub fn spinner(&self, now: Instant) -> usize {
        (now.saturating_duration_since(self.born).as_millis() / 100) as usize
    }

    pub fn accepts_work(&self) -> bool {
        self.ready() && !self.opening()
    }

    pub fn viewer(&self) -> Option<&Viewer> {
        match &self.attachment {
            Attachment::Viewer(viewer) => Some(viewer),
            Attachment::Writer(_) => None,
        }
    }

    fn viewer_mut(&mut self) -> Option<&mut Viewer> {
        match &mut self.attachment {
            Attachment::Viewer(viewer) => Some(viewer),
            Attachment::Writer(_) => None,
        }
    }

    pub fn syncing(&self) -> Option<&Syncing> {
        match &self.attachment {
            Attachment::Writer(Writer::Syncing(syncing)) => Some(syncing),
            _ => None,
        }
    }

    pub fn yielding(&self) -> Option<&Yielding> {
        match &self.attachment {
            Attachment::Writer(Writer::Yielding(yielding)) => Some(yielding),
            _ => None,
        }
    }

    pub fn draft(&self) -> Option<&str> {
        self.draft.as_ref().map(|draft| draft.text.as_str())
    }

    pub fn shows_card(&self) -> bool {
        match &self.attachment {
            Attachment::Viewer(viewer) => viewer.locked() && !viewer.entering_command,
            Attachment::Writer(Writer::Syncing(_)) => true,
            Attachment::Writer(_) => false,
        }
    }

    pub fn unreleased(&self) -> Option<&str> {
        self.unreleased.as_deref()
    }

    pub fn read_only(&self) -> bool {
        self.viewer().is_some_and(Viewer::locked)
    }

    pub fn entering_command(&self) -> bool {
        self.viewer()
            .is_some_and(|v| v.locked() && v.entering_command)
    }

    fn become_viewer(&mut self, viewer: Viewer) {
        self.attachment = Attachment::Viewer(Box::new(viewer));
    }

    fn become_syncing(&mut self, syncing: Syncing) {
        self.attachment = Attachment::Writer(Writer::Syncing(Box::new(syncing)));
    }

    fn become_ready(&mut self, ready: Ready) {
        self.attachment = Attachment::Writer(Writer::Ready(ready));
    }

    fn take_viewer(&mut self) -> Option<Viewer> {
        match std::mem::take(&mut self.attachment) {
            Attachment::Viewer(viewer) => Some(*viewer),
            other => {
                self.attachment = other;
                None
            }
        }
    }

    fn take_syncing(&mut self) -> Option<Syncing> {
        match std::mem::take(&mut self.attachment) {
            Attachment::Writer(Writer::Syncing(syncing)) => Some(*syncing),
            other => {
                self.attachment = other;
                None
            }
        }
    }

    fn take_yielding(&mut self) -> Option<Yielding> {
        match std::mem::take(&mut self.attachment) {
            Attachment::Writer(Writer::Yielding(yielding)) => Some(yielding),
            other => {
                self.attachment = other;
                None
            }
        }
    }

    fn take_ready(&mut self) -> Option<Ready> {
        match std::mem::take(&mut self.attachment) {
            Attachment::Writer(Writer::Ready(ready)) => Some(ready),
            other => {
                self.attachment = other;
                None
            }
        }
    }
}

fn act(act: Act) -> Effect {
    Effect::Share(act)
}

fn start(job: JobId, work: Job) -> Effect {
    act(Act::Start { job, work })
}

fn read(job: JobId, session_id: &str, plan: Plan) -> Effect {
    start(
        job,
        Job::Read {
            session_id: session_id.to_string(),
            offset: plan.offset(),
            image_data: false,
        },
    )
}

fn say(state: &mut UiState, kind: CellKind, line: &str) {
    state.transcript.push(kind, line);
}

fn boxed_draft(state: &UiState) -> Draft {
    let shown = Draft {
        cursor: state.composer.cursor() + usize::from(state.shell_mode),
        text: state.draft_text(),
    };
    let Some(pos) = state.history_pos else {
        return shown;
    };
    let typed = Draft {
        cursor: state.history_stash.len(),
        text: state.history_stash.clone(),
    };
    if state.history.get(pos) == Some(&shown.text) {
        typed
    } else {
        typed.before(shown)
    }
}

fn settle_typing(state: &mut UiState) {
    if state.composer.burst_pending() {
        let clock = state.clock;
        super::composer_step(state, |c| c.flush_burst(clock));
    }
}

pub fn settle_box(state: &mut UiState) {
    let typing_command = !state.draft_is_empty() || state.share.entering_command();
    if let Some(viewer) = state.share.viewer_mut().filter(|v| v.entering_command) {
        if typing_command {
            return;
        }
        viewer.entering_command = false;
    }
    let card = state.share.shows_card();
    if card {
        settle_typing(state);
        let typed = boxed_draft(state);
        if !typed.text.is_empty() {
            let kept = state.share.draft.take().unwrap_or_default();
            state.share.draft = Some(kept.before(typed));
        }
        if !state.draft_is_empty() {
            clear_box(state);
        }
        state.search = None;
        state.help_open = false;
    } else {
        restore_draft(state);
    }
    if card && !state.share.card_up {
        state.share.gate = gate::Gate::new(state.answer_timing);
        state.share.gate.shown(state.clock);
        state.share.card_fresh = true;
    }
    state.share.card_up = card;
}

fn restore_draft(state: &mut UiState) {
    let Some(kept) = state.share.draft.take() else {
        return;
    };
    settle_typing(state);
    let restored = kept.before(boxed_draft(state));
    clear_box(state);
    state.set_draft_restored(&restored.text);
    let cursor = restored
        .cursor
        .saturating_sub(usize::from(state.shell_mode));
    state.composer.set_cursor(cursor);
    state.menu_dismissed = Some(state.composer.text().to_string());
}

fn keep_before_draft(state: &mut UiState, text: String) {
    let kept = state.share.draft.take().unwrap_or_default();
    let returned = Draft {
        cursor: text.len(),
        text,
    };
    state.share.draft = Some(returned.before(kept));
}

pub fn put_before_draft(state: &mut UiState, text: String) {
    keep_before_draft(state, text);
    if !state.share.shows_card() {
        restore_draft(state);
    }
}

fn clear_box(state: &mut UiState) {
    settle_typing(state);
    state.set_draft("");
    state.history_pos = None;
    state.history_browsing = false;
    state.history_stash.clear();
    state.history_stash_menu_dismissed = None;
    state.menu_dismissed = None;
}

fn give_back(state: &mut UiState, held: Held) {
    if let Held::Line(line) = held {
        keep_before_draft(state, line);
    }
}

fn wall_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

pub fn open(state: &mut UiState, target: OpenTarget) -> Vec<Effect> {
    if state.share.opening() || state.share.syncing().is_some() || state.share.yielding().is_some()
    {
        return Vec::new();
    }
    discard_pending_model_unless(&mut state.share, &target.id);
    let mut fx = withdraw(state, None);
    fx.push(act(Act::Look(target)));
    fx.push(Effect::Redraw);
    fx
}

pub fn start_up(state: &mut UiState, target: OpenTarget) -> Vec<Effect> {
    let viewer = Viewer::of(target.clone(), Came::Opened, state.clock);
    state.share.become_viewer(viewer);
    state.start = Start::Opening;
    state.share.kept_notices = state
        .transcript
        .cells()
        .iter()
        .filter(|cell| {
            matches!(
                cell.kind,
                CellKind::ResultWarn | CellKind::ResultDanger | CellKind::Notice
            )
        })
        .cloned()
        .collect();
    open(state, target)
}

pub fn repeat_after_loading(state: &mut UiState, notice: &Cell) {
    if state
        .share
        .syncing()
        .is_some_and(|syncing| syncing.shown.is_none())
    {
        state.share.kept_notices.push(notice.clone());
    }
}

fn repeat_notices_after_opening(state: &mut UiState) {
    if let Some(text) = state.warning_after_resume.take() {
        state
            .share
            .kept_notices
            .push(Cell::new(CellKind::ResultWarn, &text));
    }
    repeat_kept_notices(state);
}

pub fn repeat_kept_notices(state: &mut UiState) {
    for notice in std::mem::take(&mut state.share.kept_notices) {
        state.transcript.push_cell(notice);
    }
    state.transcript.scroll_to_bottom();
}

fn lock(state: &mut UiState, target: OpenTarget, how: How) -> Vec<Effect> {
    let cancelled = &mut state.share.cancelled;
    if let Some(at) = cancelled.iter().position(|c| c.session_id == target.id) {
        let job = cancelled.remove(at).job;
        state.share.opening = Some(Opening::Locking { job, target, how });
        return vec![Effect::RedrawNow];
    }
    let job = state.share.job();
    let work = Job::Open {
        session_id: target.id.clone(),
    };
    let mut fx = Vec::new();
    if state.share.unreleased.is_some() {
        fx.push(act(Act::Drop {
            view: target.id.clone(),
        }));
    }
    state.share.opening = Some(Opening::Locking { job, target, how });
    fx.push(start(job, work));
    fx.push(Effect::RedrawNow);
    fx
}

fn dropped(state: &mut UiState, result: Result<(), String>) -> Vec<Effect> {
    if let Err(why) = &result {
        crate::term::console_log::record(|| format!("session release failed: {why}"));
    }
    let shown = result.err().map(|why| text::still_open_here(&why));
    if shown == state.share.unreleased {
        return Vec::new();
    }
    state.share.unreleased = shown;
    vec![Effect::Redraw]
}

fn view(state: &mut UiState, target: OpenTarget, seen: Probed, handing: bool) -> Vec<Effect> {
    let job = state.share.job();
    let effect = read(job, &target.id, Plan::All);
    state.share.opening = Some(Opening::Viewing {
        job,
        target,
        seen,
        handing,
    });
    vec![effect, Effect::RedrawNow]
}

fn not_opened(state: &mut UiState, target: &OpenTarget, why: &str) -> Vec<Effect> {
    if let Some(viewer) = state
        .share
        .viewer_mut()
        .filter(|v| v.target.id == target.id)
    {
        viewer.load_failed = Some(why.to_string());
        if state.start == Start::Settled {
            return vec![Effect::Redraw];
        }
    }
    discard_pending_model(&mut state.share);
    clear_wait_notice(&mut state.share);
    sessions::not_opened(state, &target.id, &target.line, why)
}

fn back_to_the_list(state: &mut UiState, target: &OpenTarget, why: &str) -> Vec<Effect> {
    let viewed = state
        .share
        .viewer()
        .is_some_and(|v| v.target.id == target.id);
    if viewed || state.start != Start::Settled {
        return not_opened(state, target, why);
    }
    discard_pending_model(&mut state.share);
    clear_wait_notice(&mut state.share);
    super::give_back_queued(state);
    state.share.list_notice = Some(sessions::shown(why));
    vec![
        Effect::Kernel(super::calls::Ask::SessionsQuery(
            crate::kernel::SessionListQuery::default(),
        )),
        Effect::Redraw,
    ]
}

const NOT_FOUND: &str = "session_not_found";
const DELETED: &str = "this session was deleted in another app";

fn looked(
    state: &mut UiState,
    target: OpenTarget,
    open_here: bool,
    seen: Result<Option<Probed>, String>,
) -> Vec<Effect> {
    let seen = match seen {
        Ok(Some(seen)) => seen,
        Ok(None) => return not_opened(state, &target, DELETED),
        Err(why) => return not_opened(state, &target, &why),
    };
    let handing = seen.request.as_ref().is_some_and(|r| !r.mine);
    if state
        .share
        .cancelled
        .iter()
        .any(|c| c.session_id == target.id)
    {
        return lock(state, target, How::Switch);
    }
    match seen.occupant {
        Occupant::Own if open_here && state.share.ready() => {
            let job = state.share.job();
            let effect = read(job, &target.id, Plan::All);
            state.share.opening = Some(Opening::Rereading { job, target });
            vec![effect, Effect::RedrawNow]
        }
        Occupant::Held(_) => view(state, target, seen, false),
        Occupant::Free if handing => view(state, target, seen, false),
        Occupant::Free | Occupant::Own => lock(state, target, How::Switch),
    }
}

pub fn answered(state: &mut UiState, answer: Answer) -> Vec<Effect> {
    let fx = match answer {
        Answer::Looked {
            target,
            open_here,
            seen,
        } => looked(state, target, open_here, seen),
        Answer::LookedToView {
            target,
            handing,
            seen,
        } => match seen {
            Ok(Some(seen)) => view(state, target, seen, handing),
            Ok(None) => not_opened(state, &target, DELETED),
            Err(why) => not_opened(state, &target, &why),
        },
        Answer::Probed { session_id, seen } => {
            if state
                .share
                .viewer()
                .is_some_and(|v| v.target.id == session_id)
            {
                probed(state, seen)
            } else {
                Vec::new()
            }
        }
        Answer::ProbedList(seen) => {
            if let Ok(probes) = seen {
                state.share.list.seen = probes
                    .into_iter()
                    .map(|p| (p.session_id, p.found.there()))
                    .collect();
                return vec![Effect::Redraw];
            }
            Vec::new()
        }
        Answer::Requested(answer) => requested(state, answer),
        Answer::Polled(request) => polled(state, request),
        Answer::Adopted(result) => adopted(state, result),
        Answer::Dropped(result) => dropped(state, result),
        Answer::ForkProgress { job, progress } => match &mut state.share.opening {
            Some(Opening::Forking {
                job: waited,
                progress: shown,
                ..
            }) if *waited == job && progress.is_some() => {
                *shown = progress;
                vec![Effect::Redraw]
            }
            _ => Vec::new(),
        },
        Answer::GoalSettled(settled) => synced(state, settled),
        Answer::HandedOver(outcome) => handed_over(state, outcome),
    };
    settle_box(state);
    fx
}

fn probe(viewer: &mut Viewer, now: Instant) -> Effect {
    viewer.asked_at = Some(now);
    act(Act::Probe(viewer.target.id.clone()))
}

fn withdraw(state: &mut UiState, fail: Option<Fail>) -> Vec<Effect> {
    let now = state.clock;
    let Some(viewer) = state.share.viewer_mut() else {
        return Vec::new();
    };
    let next = fail.map_or(Takeover::None, Takeover::Failed);
    let Takeover::Requesting { request, .. } = std::mem::replace(&mut viewer.takeover, next) else {
        return Vec::new();
    };
    viewer.release = Release::Withdrawn;
    viewer.asked_at = Some(now);
    let session_id = viewer.target.id.clone();
    vec![
        act(Act::Cancel {
            session_id: session_id.clone(),
            request,
        }),
        act(Act::Probe(session_id)),
        Effect::Redraw,
    ]
}

fn remote_of(seen: &Probed) -> Remote {
    match &seen.occupant {
        Occupant::Held(holder) => Remote::Held(holder.clone()),
        Occupant::Free | Occupant::Own => match &seen.request {
            Some(request) if !request.mine => {
                Remote::HandingOver(App::of(Some(&request.requester_product)))
            }
            _ => Remote::Free,
        },
    }
}

fn running_since(remote: &Remote, now: Instant) -> Option<Instant> {
    let Remote::Held(Holder {
        phase: HolderPhase::Busy(BusyReason::Run),
        phase_since_ms,
        ..
    }) = remote
    else {
        return None;
    };
    let ran = (wall_ms() - phase_since_ms).max(0) as u64;
    now.checked_sub(Duration::from_millis(ran)).or(Some(now))
}

fn probed(state: &mut UiState, seen: Result<Option<Probed>, String>) -> Vec<Effect> {
    let now = state.clock;
    let Some(viewer) = state.share.viewer_mut() else {
        return Vec::new();
    };
    let waiting = match &viewer.takeover {
        Takeover::Requesting { request, deadline } => Some((request.clone(), now >= *deadline)),
        _ => None,
    };
    let seen = match seen {
        Ok(Some(seen)) => seen,
        Ok(None) => {
            let fx = withdraw(state, None);
            if let Some(viewer) = state.share.viewer_mut() {
                viewer.remote = Remote::Gone;
                viewer.takeover = Takeover::None;
                viewer.load_failed = None;
                viewer.running_since = None;
            }
            return with(fx, Effect::Redraw);
        }
        Err(why) => {
            if waiting.is_none() {
                if !matches!(viewer.remote, Remote::Unavailable(_))
                    && let Some(told) = load_failure::denied(&why)
                {
                    viewer.remote = Remote::Unavailable(text::denied(&told));
                }
                if matches!(viewer.remote, Remote::Unavailable(_)) {
                    viewer.takeover = Takeover::None;
                }
            }
            return match waiting {
                Some((_, true)) => withdraw(state, Some(Fail::NoResponse)),
                _ => vec![Effect::Redraw],
            };
        }
    };
    viewer.probed_at = Some(now);
    viewer.disk_hint = Some(seen.hint);
    let remote = remote_of(&seen);
    if let Remote::Held(holder) = &remote {
        viewer.app = App::of(holder.product.as_deref());
    }
    viewer.running_since = running_since(&remote, now);
    let title = sessions::tab_title(&seen.title);
    let changed = remote != viewer.remote;
    if let Some((request, late)) = waiting {
        let refusal = seen
            .reply
            .as_ref()
            .filter(|reply| reply.request_id == request)
            .map(|reply| Fail::Refused(reply.reason));
        viewer.remote = remote.clone();
        state.session_title = title;
        return match (&remote, refusal) {
            (Remote::Free, _) => {
                let target = viewer_target(state);
                lock(
                    state,
                    target,
                    How::Takeover {
                        request: Some(request),
                    },
                )
            }
            (_, Some(fail)) => withdraw(state, Some(fail)),
            (
                Remote::Held(Holder {
                    phase: HolderPhase::Busy(reason),
                    ..
                }),
                None,
            ) => withdraw(state, Some(Fail::Refused(Refusal::Busy(*reason)))),
            (Remote::HandingOver(_), None) => withdraw(state, None),
            (_, None) if late => withdraw(state, Some(Fail::NoResponse)),
            _ => vec![Effect::Redraw],
        };
    }
    let was = std::mem::replace(&mut viewer.remote, remote);
    let phase = |remote: &Remote| match remote {
        Remote::Held(holder) => Some(holder.phase),
        _ => None,
    };
    if phase(&was) != phase(&viewer.remote) {
        let started_a_run = matches!(
            (&viewer.takeover, phase(&viewer.remote)),
            (
                Takeover::Failed(Fail::Refused(Refusal::Busy(a))),
                Some(HolderPhase::Busy(b)),
            ) if *a == b
        );
        let settled_refusal = matches!(
            &viewer.takeover,
            Takeover::Failed(Fail::Refused(
                Refusal::ShareCopyUnsaved | Refusal::HostQueue | Refusal::HostBusy
            )) | Takeover::Failed(Fail::NoResponse | Fail::Other(_))
        ) && phase(&viewer.remote) == Some(HolderPhase::Idle);
        if !started_a_run && !settled_refusal {
            viewer.takeover = Takeover::None;
        }
    }
    let mut released = None;
    match &viewer.remote {
        Remote::Free if was != Remote::Free => {
            let app = viewer.app.clone();
            released = Some(match viewer.release {
                Release::There => text::released_there(&app),
                Release::Here => text::did_not_take_over(&app),
                Release::Withdrawn => text::had_already_released(&app),
            });
            viewer.release = Release::There;
            viewer.load_failed = None;
            viewer.flash_until = None;
        }
        Remote::Held(holder) => {
            viewer.load_failed = None;
            if !(viewer.release == Release::Withdrawn && holder.phase == HolderPhase::Yielding) {
                viewer.release = Release::There;
            }
        }
        _ => {}
    }
    let mut fx = Vec::new();
    let retitled = state.session_title != title;
    state.session_title = title;
    if released.is_some() {
        state.share.notice = released;
        fx.push(Effect::Redraw);
    } else if state.share.read_only() && state.share.pending_model.is_none() {
        state.share.notice = None;
    }
    if changed || retitled || state.share.shows_card() {
        fx.push(Effect::Redraw);
    }
    fx.extend(catch_up(state));
    fx
}

fn viewer_target(state: &UiState) -> OpenTarget {
    state
        .share
        .viewer()
        .map(|v| v.target.clone())
        .unwrap_or_else(|| OpenTarget {
            id: String::new(),
            line: String::new(),
            title: None,
            untitled: true,
        })
}

fn with(mut fx: Vec<Effect>, last: Effect) -> Vec<Effect> {
    fx.push(last);
    fx
}

fn catch_up(state: &mut UiState) -> Vec<Effect> {
    if state.share.opening() {
        return Vec::new();
    }
    let job = JobId(state.share.next_job + 1);
    let Some(viewer) = state.share.viewer_mut() else {
        return Vec::new();
    };
    let current = viewer.shown.is_some() && viewer.shown_hint == viewer.disk_hint;
    if viewer.reading.is_some()
        || viewer.disk_hint.is_none()
        || viewer.load_failed.is_some()
        || viewer.remote.missing()
        || (current && !viewer.read_failed)
    {
        return Vec::new();
    }
    let plan = Plan::after(viewer.shown.as_ref(), viewer.disk_hint.as_ref());
    viewer.reading = Some(Reading {
        job,
        plan,
        hint: viewer.disk_hint,
    });
    let effect = read(job, &viewer.target.id, plan);
    state.share.next_job += 1;
    vec![effect]
}

fn spoken(message: &SavedMessage) -> bool {
    if message.origin == "host" {
        return false;
    }
    super::is_prompt(message) || (message.role == "assistant" && super::has_block(message, "text"))
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Absorbed {
    Same,
    Added(usize),
    Replaced,
    ReadAll,
}

fn tail_of(len: usize, messages: &[SavedMessage]) -> Tail {
    Tail::Read {
        len,
        last: messages.last().cloned().map(Box::new),
    }
}

fn rebuild(state: &mut UiState, mut messages: Vec<SavedMessage>) {
    show_skill_calls(&mut messages);
    state.transcript.clear();
    state.tool_cells.clear();
    state.segment_cell = None;
    state.wait_status = None;
    state.last_wait_seq = 0;
    state.share.wait_notice_cell = None;
    state.push_banner();
    super::replay(state, &messages);
}

fn absorb(
    state: &mut UiState,
    shown: Option<Shown>,
    plan: Plan,
    read: SessionText,
) -> (Absorbed, Option<Shown>) {
    let SessionText {
        content_id,
        mut messages,
    } = read;
    match plan {
        Plan::All => {
            let rewritten = match shown.map(|s| s.tail) {
                Some(Tail::Read { len, last }) => len
                    .checked_sub(1)
                    .is_some_and(|at| messages.get(at) != last.as_deref()),
                Some(Tail::Unread) | None => false,
            };
            let next = Shown {
                id: content_id,
                tail: tail_of(messages.len(), &messages),
            };
            rebuild(state, messages);
            let how = if rewritten {
                Absorbed::Replaced
            } else {
                Absorbed::Same
            };
            (how, Some(next))
        }
        Plan::Baseline { from } => match shown {
            Some(known) if known.id == content_id => (
                Absorbed::Same,
                Some(Shown {
                    id: content_id,
                    tail: tail_of(from + messages.len(), &messages),
                }),
            ),
            known => (Absorbed::ReadAll, known),
        },
        Plan::Tail { from } => {
            let known_last = match shown.as_ref().map(|s| &s.tail) {
                Some(Tail::Read { len: 0, .. }) => None,
                Some(Tail::Read { last, .. }) => Some(last.as_deref()),
                _ => return (Absorbed::ReadAll, shown),
            };
            let fresh = match known_last {
                None => 0,
                Some(last) if last.is_some() && messages.first() == last => 1,
                Some(_) => return (Absorbed::ReadAll, shown),
            };
            let next = Shown {
                id: content_id,
                tail: tail_of(from + messages.len(), &messages),
            };
            if messages.len() <= fresh {
                return (Absorbed::Same, Some(next));
            }
            show_skill_calls(&mut messages);
            super::replay_after(state, &messages, fresh);
            let spoken = messages[fresh..].iter().filter(|m| spoken(m)).count();
            (Absorbed::Added(spoken), Some(next))
        }
    }
}

fn read_done(state: &mut UiState, read: Result<SessionText, String>) -> Vec<Effect> {
    let now = state.clock;
    let job = JobId(state.share.next_job + 1);
    let Some(viewer) = state.share.viewer_mut() else {
        return Vec::new();
    };
    let Some(reading) = viewer.reading.take() else {
        return Vec::new();
    };
    let content = match read {
        Ok(content) => content,
        Err(_) => {
            viewer.read_failed = true;
            return vec![Effect::Redraw];
        }
    };
    viewer.read_failed = false;
    let shown = viewer.shown.take();
    state
        .share
        .notice
        .take_if(|notice| notice == text::SYNCING_TITLE);
    let following = state.transcript.is_following();
    let (absorbed, next) = absorb(state, shown, reading.plan, content);
    let Some(viewer) = state.share.viewer_mut() else {
        return Vec::new();
    };
    viewer.shown = next;
    if absorbed == Absorbed::ReadAll {
        viewer.reading = Some(Reading {
            job,
            plan: Plan::All,
            hint: reading.hint,
        });
        let effect = self::read(job, &viewer.target.id, Plan::All);
        state.share.next_job += 1;
        return vec![effect];
    }
    viewer.shown_hint = reading.hint;
    match absorbed {
        Absorbed::Added(0) | Absorbed::Same | Absorbed::ReadAll => {}
        Absorbed::Added(count) if following => {
            viewer.say(text::loaded(count), now);
            viewer.unseen = 0;
        }
        Absorbed::Added(count) => {
            viewer.note = None;
            viewer.unseen += count;
        }
        Absorbed::Replaced => {
            viewer.say(text::history_changed(&viewer.app), now);
            viewer.unseen = 0;
        }
    }
    let mut fx = vec![Effect::Redraw];
    fx.extend(catch_up(state));
    fx
}

fn request(state: &mut UiState) -> Vec<Effect> {
    let Some(viewer) = state.share.viewer_mut() else {
        return Vec::new();
    };
    viewer.takeover = Takeover::None;
    vec![
        act(Act::Request(viewer.target.id.clone())),
        Effect::RedrawNow,
    ]
}

fn requested(state: &mut UiState, answer: HandoffAnswer) -> Vec<Effect> {
    let now = state.clock;
    let Some(viewer) = state.share.viewer_mut() else {
        return Vec::new();
    };
    viewer.note = None;
    match answer {
        HandoffAnswer::Free => {
            let target = viewer.target.clone();
            return lock(state, target, How::Takeover { request: None });
        }
        HandoffAnswer::Requested(request) => {
            viewer.takeover = Takeover::Requesting {
                request,
                deadline: now + TAKEOVER_WAIT,
            };
            viewer.asked_at = Some(now);
        }
        HandoffAnswer::HolderBusy(reason) => {
            if let Remote::Held(holder) = &mut viewer.remote {
                holder.phase = HolderPhase::Busy(reason);
                holder.phase_since_ms = wall_ms();
            }
            viewer.running_since = running_since(&viewer.remote, now);
            viewer.takeover = Takeover::Failed(Fail::Refused(Refusal::Busy(reason)));
        }
        HandoffAnswer::Unsupported => {
            if let Remote::Held(holder) = &mut viewer.remote {
                holder.handoff = HandoffSupport::Unsupported;
            }
        }
        HandoffAnswer::Pending => viewer.remote = Remote::HandingOver(App::Unknown),
        HandoffAnswer::NotFound => {
            viewer.remote = Remote::Unavailable(text::UNAVAILABLE.to_string());
            viewer.takeover = Takeover::Failed(Fail::Other(NOT_FOUND.to_string()));
            viewer.probed_at = None;
            return vec![probe(viewer, now), Effect::Redraw];
        }
        HandoffAnswer::Failed(why) => viewer.takeover = Takeover::Failed(Fail::Other(why)),
    }
    vec![Effect::Redraw]
}

pub fn job_done(state: &mut UiState, done: JobDone) -> Vec<Effect> {
    let fx = finished(state, done);
    settle_box(state);
    fx
}

fn finished(state: &mut UiState, done: JobDone) -> Vec<Effect> {
    let JobDone { job, result } = done;
    match result {
        JobResult::Opened(result) => match state.share.opening.take() {
            Some(Opening::Locking {
                job: waited,
                target,
                how,
            }) if waited == job => match result {
                Ok(()) => {
                    state.share.opening = Some(Opening::Adopting { target, how });
                    vec![act(Act::Adopt { job })]
                }
                Err(refusal) => refused(state, target, how, refusal),
            },
            other => {
                state.share.opening = other;
                let mut fx = Vec::new();
                if result.is_ok() {
                    fx.push(act(Act::Discard { job }));
                }
                let cancelled = &mut state.share.cancelled;
                if let Some(at) = cancelled.iter().position(|c| c.job == job)
                    && let Some(copy) = cancelled.remove(at).unwanted
                {
                    fx.extend(delete_copy(state, copy));
                }
                fx
            }
        },
        JobResult::Read(result) => read_finished(state, job, result),
        JobResult::Confirmed(result) => confirm_finished(state, job, result),
        JobResult::Prepared(result) => prepared(state, job, result),
        JobResult::Forked(result) => forked(state, job, result),
        JobResult::CopyDeleted(removal) => copy_deleted(state, &removal),
        JobResult::Renamed(result) => match state.share.renaming.take() {
            Some((waited, session_id)) if waited == job => {
                vec![act(Act::Renamed { session_id, result })]
            }
            other => {
                state.share.renaming = other;
                Vec::new()
            }
        },
    }
}

fn read_finished(
    state: &mut UiState,
    job: JobId,
    result: Result<SessionText, String>,
) -> Vec<Effect> {
    if state.share.transcript == Some(job) {
        state.share.transcript = None;
        return match result {
            Ok(mut content) => {
                show_skill_calls(&mut content.messages);
                state.viewer = Some(super::viewer::Viewer::build(&content.messages, state.width));
                vec![Effect::RedrawNow]
            }
            Err(why) => {
                say(
                    state,
                    CellKind::ResultDanger,
                    &super::load_failure::in_words(&why),
                );
                state.transcript.scroll_to_bottom();
                vec![Effect::Redraw]
            }
        };
    }
    match state.share.opening.take() {
        Some(Opening::Viewing {
            job: waited,
            target,
            seen,
            handing,
        }) if waited == job => {
            return match result {
                Ok(content) => viewing(state, target, seen, handing, content),
                Err(why) => {
                    discard_pending_model(&mut state.share);
                    not_opened(state, &target, &why)
                }
            };
        }
        Some(Opening::Rereading {
            job: waited,
            target,
        }) if waited == job => {
            return match result {
                Ok(mut content) => {
                    show_skill_calls(&mut content.messages);
                    let waiting = std::mem::take(&mut state.pending_cron);
                    let stop_owed = state.wakeup_stop_owed;
                    let wakeups = state.share.wakeups;
                    let mut fx =
                        sessions::resumed(state, &target.line, &content.messages, target.untitled);
                    clear_wait_notice(&mut state.share);
                    state.share.on_screen = Some(target.id.clone());
                    state.pending_cron = waiting;
                    state.wakeup_stop_owed = stop_owed;
                    state.share.wakeups = wakeups;
                    fx.extend(take_pending_model(state, &target.id));
                    fx.extend(title_after(state, &target));
                    fx
                }
                Err(why) => {
                    discard_pending_model(&mut state.share);
                    not_opened(state, &target, &why)
                }
            };
        }
        other => state.share.opening = other,
    }
    if state
        .share
        .viewer()
        .and_then(|v| v.reading.as_ref())
        .is_some_and(|r| r.job == job)
    {
        return read_done(state, result);
    }
    sync_read(state, job, result)
}

fn title_after(state: &mut UiState, target: &OpenTarget) -> Option<Effect> {
    if target.title.is_some() {
        state.session_title.clone_from(&target.title);
        return None;
    }
    Some(Effect::Kernel(super::calls::Ask::SessionTitle {
        epoch: state.session_epoch,
        id: Some(target.id.clone()),
    }))
}

fn viewing(
    state: &mut UiState,
    target: OpenTarget,
    seen: Probed,
    handing: bool,
    content: SessionText,
) -> Vec<Effect> {
    let now = state.clock;
    let mut fx = vec![act(Act::Drop {
        view: target.id.clone(),
    })];
    let dropped = sessions::reset(state, target.untitled);
    state.share.on_screen = Some(target.id.clone());
    state.session_title.clone_from(&target.title);
    let mut viewer = Viewer::of(target, Came::Opened, now);
    viewer.disk_hint = Some(seen.hint);
    viewer.shown_hint = Some(seen.hint);
    viewer.remote = match remote_of(&seen) {
        Remote::Free if handing => Remote::HandingOver(App::Unknown),
        remote => remote,
    };
    if let Remote::Held(holder) = &viewer.remote {
        viewer.app = App::of(holder.product.as_deref());
    }
    viewer.running_since = running_since(&viewer.remote, now);
    let (_, shown) = absorb(state, None, Plan::All, content);
    viewer.shown = shown;
    super::give_back(state, dropped);
    repeat_notices_after_opening(state);
    let shown_id = viewer.target.id.clone();
    state.share.become_viewer(viewer);
    discard_pending_model_unless(&mut state.share, &shown_id);
    clear_wait_notice(&mut state.share);
    if state.share.pending_model.is_none() {
        state.share.notice = None;
    }
    fx.extend(super::feedback::new_session(state));
    fx.push(Effect::ClearAndRedraw);
    fx
}

fn delete_copy(state: &mut UiState, copy: CopiedSession) -> Option<Effect> {
    let closing = state
        .share
        .cancelled
        .iter_mut()
        .find(|c| c.session_id == copy.session_id);
    if let Some(closing) = closing {
        closing.unwanted = Some(copy);
        return None;
    }
    Some(start(state.share.job(), Job::DeleteCopy(copy)))
}

fn forked(state: &mut UiState, job: JobId, result: Result<Forked, ForkFailure>) -> Vec<Effect> {
    let now = state.clock;
    let (title, previous) = match state.share.opening.take() {
        Some(Opening::Forking {
            job: waited,
            title,
            previous,
            ..
        }) if waited == job => (title, previous),
        other => {
            state.share.opening = other;
            let cancelled = state.share.cancelled_forks.iter().position(|c| *c == job);
            return match (cancelled, result) {
                (Some(at), Ok(forked)) => {
                    state.share.cancelled_forks.remove(at);
                    delete_copy(state, forked.copy).into_iter().collect()
                }
                (Some(at), Err(_)) => {
                    state.share.cancelled_forks.remove(at);
                    Vec::new()
                }
                (None, _) => Vec::new(),
            };
        }
    };
    let mut fx = Vec::new();
    match result {
        Ok(forked) => {
            if let Some(old) = previous {
                fx.extend(delete_copy(state, old.forked.copy));
            }
            let copy = ForkedCopy { forked, title };
            if copy.complete() {
                let (target, how) = copy.open();
                fx.extend(lock(state, target, how));
            } else if let Some(viewer) = state.share.viewer_mut() {
                viewer.note = None;
                viewer.copy = Some(copy);
            }
        }
        Err(why) => {
            if let Some(viewer) = state.share.viewer_mut() {
                viewer.copy = previous;
                viewer.say(text::fork_failed(&why), now);
            }
        }
    }
    fx.push(Effect::Redraw);
    fx
}

fn copy_deleted(state: &mut UiState, removal: &Removal) -> Vec<Effect> {
    let Removal::Kept(why) = removal else {
        return Vec::new();
    };
    crate::term::console_log::record(|| format!("the copied session was not deleted: {why}"));
    let now = state.clock;
    let card = state.share.shows_card();
    match state.share.viewer_mut().filter(|_| card) {
        Some(viewer) => viewer.say(text::COPY_KEPT.to_string(), now),
        None => {
            say(state, CellKind::Notice, text::COPY_KEPT);
            state.transcript.scroll_to_bottom();
        }
    }
    vec![Effect::Redraw]
}

fn cancel_opening(state: &mut UiState) -> Vec<Effect> {
    let now = state.clock;
    let mut fx = Vec::new();
    match state.share.opening.take() {
        None => return Vec::new(),
        Some(adopting @ Opening::Adopting { .. }) => {
            state.share.opening = Some(adopting);
            return Vec::new();
        }
        Some(Opening::Viewing { .. } | Opening::Rereading { .. }) => {
            discard_pending_model(&mut state.share);
            clear_wait_notice(&mut state.share);
        }
        Some(Opening::Locking { job, target, how }) => {
            discard_pending_model(&mut state.share);
            clear_wait_notice(&mut state.share);
            let reported = state
                .share
                .viewer()
                .and_then(|v| v.copy.as_ref())
                .is_some_and(|copy| copy.forked.copy.session_id == target.id);
            let unwanted = match &how {
                How::Fork(copy) if !reported => Some(copy.clone()),
                _ => None,
            };
            state.share.cancelled.push(Cancelled {
                job,
                session_id: target.id.clone(),
                unwanted,
            });
            fx = take_back(state, &target, how);
        }
        Some(Opening::Forking { job, previous, .. }) => {
            state.share.cancelled_forks.push(job);
            if let Some(viewer) = state.share.viewer_mut() {
                viewer.copy = previous;
            }
        }
    }
    super::give_back_queued(state);
    if state.start != Start::Settled {
        state.start = Start::Choosing(None);
        fx.extend(sessions::choose_again());
        return fx;
    }
    if fx.is_empty()
        && let Some(viewer) = state.share.viewer_mut()
    {
        fx.push(probe(viewer, now));
    }
    fx.push(Effect::Redraw);
    fx
}

fn take_back(state: &mut UiState, target: &OpenTarget, how: How) -> Vec<Effect> {
    let mut fx = Vec::new();
    match how {
        How::Send(held) => give_back(state, held),
        How::Takeover { request } => {
            fx = withdraw(state, None);
            if fx.is_empty()
                && let Some(request) = request
            {
                fx.push(act(Act::Cancel {
                    session_id: target.id.clone(),
                    request,
                }));
            }
        }
        How::Switch | How::Fork(_) | How::Retry => {}
    }
    fx
}

fn refused(state: &mut UiState, target: OpenTarget, how: How, refusal: OpenRefusal) -> Vec<Effect> {
    let now = state.clock;
    let handing = refusal == OpenRefusal::HandingOver;
    if matches!(how, How::Switch | How::Fork(_)) {
        return match refusal {
            OpenRefusal::InUse | OpenRefusal::HandingOver => {
                vec![act(Act::LookToView { target, handing })]
            }
            OpenRefusal::Busy(why) => {
                discard_pending_model(&mut state.share);
                back_to_the_list(state, &target, &why)
            }
            OpenRefusal::Failed(why) => {
                discard_pending_model(&mut state.share);
                not_opened(state, &target, &why)
            }
        };
    }
    let mut fx = take_back(state, &target, how);
    let Some(viewer) = state.share.viewer_mut() else {
        return fx;
    };
    match refusal {
        OpenRefusal::Busy(why) | OpenRefusal::Failed(why) => viewer.load_failed = Some(why),
        OpenRefusal::HandingOver => {
            viewer.load_failed = None;
            viewer.remote = Remote::HandingOver(App::Unknown);
        }
        OpenRefusal::InUse => {
            viewer.load_failed = None;
            viewer.release = Release::There;
        }
    }
    if !handing && fx.is_empty() {
        fx.push(probe(viewer, now));
    }
    fx.push(Effect::Redraw);
    fx
}

fn adopted(state: &mut UiState, result: Result<(), String>) -> Vec<Effect> {
    let Some(Opening::Adopting { target, how }) = state.share.opening.take() else {
        return Vec::new();
    };
    if let Err(why) = result {
        return refused(state, target, how, OpenRefusal::Failed(why));
    }
    let same_pending = state
        .share
        .pending_model
        .as_ref()
        .is_some_and(|pending| pending.session_id.as_deref() == Some(target.id.as_str()));
    clear_wait_notice(&mut state.share);
    if !same_pending {
        state.share.notice = None;
    }
    state.share.unreleased = None;
    let on_screen = Some(target.id.clone());
    let same = state
        .share
        .viewer()
        .is_some_and(|v| v.target.id == target.id && v.shown.is_some());
    if same && let Some(viewer) = state.share.take_viewer() {
        let shown = viewer.shown.clone();
        let mut syncing = viewer.locked_by(how, Stage::Settling);
        let fx = match shown {
            Some(shown) => confirm(state, &mut syncing, shown.id),
            None => sync_from(state, &mut syncing, None),
        };
        state.share.on_screen = on_screen;
        state.share.become_syncing(syncing);
        return fx;
    }
    discard_pending_model_unless(&mut state.share, &target.id);
    let mut syncing = match std::mem::take(&mut state.share.attachment) {
        Attachment::Viewer(viewer) => viewer.switched(target, how, Stage::Settling),
        Attachment::Writer(Writer::Ready(ready)) => ready.switched(target, how, Stage::Settling),
        other => {
            state.share.attachment = other;
            return Vec::new();
        }
    };
    syncing.dropped = sessions::reset(state, syncing.target.untitled);
    state.share.on_screen = on_screen;
    state.session_title.clone_from(&syncing.target.title);
    let mut fx = super::feedback::new_session(state);
    fx.extend(sync_from(state, &mut syncing, None));
    fx.push(Effect::ClearAndRedraw);
    state.share.become_syncing(syncing);
    fx
}

fn confirm(state: &mut UiState, syncing: &mut Syncing, offered: ContentId) -> Vec<Effect> {
    let job = state.share.job();
    syncing.confirms += 1;
    syncing.stage = Stage::Confirming {
        job,
        offered: offered.clone(),
    };
    vec![
        start(
            job,
            Job::ConfirmSynced {
                content_id: offered,
            },
        ),
        Effect::RedrawNow,
    ]
}

fn sync_from(state: &mut UiState, syncing: &mut Syncing, plan: Option<Plan>) -> Vec<Effect> {
    let job = state.share.job();
    let plan = plan.unwrap_or_else(|| match syncing.shown.as_ref().map(|s| &s.tail) {
        Some(Tail::Read { .. }) => Plan::after(syncing.shown.as_ref(), None),
        _ => Plan::All,
    });
    syncing.stage = Stage::Reading { job, plan };
    vec![read(job, &syncing.target.id, plan), Effect::RedrawNow]
}

fn sync_read(state: &mut UiState, job: JobId, result: Result<SessionText, String>) -> Vec<Effect> {
    let Some(mut syncing) = state.share.take_syncing() else {
        return Vec::new();
    };
    let plan = match &syncing.stage {
        Stage::Reading { job: waited, plan } if *waited == job => *plan,
        _ => {
            state.share.become_syncing(syncing);
            return Vec::new();
        }
    };
    let content = match result {
        Ok(content) => content,
        Err(why) => return sync_failed(state, syncing, why),
    };
    let id = content.content_id.clone();
    let count = content.messages.len();
    let first = syncing.shown.is_none();
    let (absorbed, shown) = absorb(state, syncing.shown.take(), plan, content);
    syncing.shown = shown;
    let fx = match absorbed {
        Absorbed::ReadAll => sync_from(state, &mut syncing, Some(Plan::All)),
        absorbed => {
            if let Absorbed::Added(spoken) = absorbed {
                syncing.loaded += spoken;
            }
            if absorbed == Absorbed::Replaced {
                let line = text::history_changed(&syncing.app);
                say(state, CellKind::Notice, &line);
            }
            if first && matches!(syncing.how, How::Switch | How::Fork(_)) {
                state.echo_user(&syncing.target.line);
                say(
                    state,
                    CellKind::CommandResult,
                    &super::resumed_summary(count),
                );
                sessions::note_dropped(state, std::mem::take(&mut syncing.dropped));
            }
            if first {
                repeat_notices_after_opening(state);
            }
            confirm(state, &mut syncing, id)
        }
    };
    state.share.become_syncing(syncing);
    fx
}

const KEEPS_CHANGING: &str = "the session changed again while it was loaded";

fn confirm_finished(
    state: &mut UiState,
    job: JobId,
    result: Result<Confirmed, String>,
) -> Vec<Effect> {
    let Some(mut syncing) = state.share.take_syncing() else {
        return Vec::new();
    };
    let offered = match &syncing.stage {
        Stage::Confirming {
            job: waited,
            offered,
        } if *waited == job => offered.clone(),
        _ => {
            state.share.become_syncing(syncing);
            return Vec::new();
        }
    };
    let fx = match result {
        Err(why) => return sync_failed(state, syncing, why),
        Ok(Confirmed::Synced { content_id, .. }) => {
            if let Some(shown) = &mut syncing.shown {
                shown.id = content_id.clone();
            }
            syncing.stage = Stage::Settling;
            vec![act(Act::SettleGoal {
                opened: offered,
                current: content_id,
            })]
        }
        Ok(Confirmed::ChangedElsewhere { .. }) if syncing.confirms >= MAX_CONFIRMS => {
            return sync_failed(state, syncing, KEEPS_CHANGING.to_string());
        }
        Ok(Confirmed::ChangedElsewhere { .. }) => {
            syncing.changed = true;
            sync_from(state, &mut syncing, None)
        }
    };
    state.share.become_syncing(syncing);
    fx
}

fn sync_failed(state: &mut UiState, mut syncing: Syncing, why: String) -> Vec<Effect> {
    let now = state.clock;
    if matches!(syncing.how, How::Switch | How::Fork(_)) {
        discard_pending_model(&mut state.share);
    }
    if let How::Send(held) = &syncing.how {
        give_back(state, held.clone());
    }
    super::give_back(state, std::mem::take(&mut syncing.dropped));
    let mut viewer = syncing.abandoned(why, now);
    let fx = vec![
        act(Act::Drop {
            view: viewer.target.id.clone(),
        }),
        probe(&mut viewer, now),
        Effect::ClearAndRedraw,
    ];
    state.share.become_viewer(viewer);
    fx
}

fn synced(state: &mut UiState, settled: goal::Settled) -> Vec<Effect> {
    let Some(syncing) = state.share.take_syncing() else {
        return Vec::new();
    };
    if syncing.stage != Stage::Settling {
        state.share.become_syncing(syncing);
        return Vec::new();
    }
    let Syncing {
        ref how,
        ref app,
        ref target,
        changed,
        loaded,
        ..
    } = syncing;
    let (how, app, target) = (how.clone(), app.clone(), target.clone());
    let ready = syncing.confirmed();
    state.share.become_ready(ready);
    clear_wait_notice(&mut state.share);
    state.goal_status = settled.status;
    let mut fx = vec![super::reports::ask(
        super::reports::Purpose::RefreshContext,
        crate::kernel::Slot::Describe,
        "{}".into(),
    )];
    if matches!(how, How::Switch | How::Fork(_)) || state.session_title.is_none() {
        fx.extend(title_after(state, &target));
    }
    if matches!(how, How::Takeover { .. }) {
        say(state, CellKind::Notice, &text::continued_here(&app, loaded));
    }
    if settled.paused {
        say(state, CellKind::Notice, text::GOAL_PAUSED);
    }
    if let Some(why) = settled.unsaved {
        say(state, CellKind::Warning, &text::goal_only_here(&why));
    }
    if let Some(why) = settled.failed {
        say(
            state,
            CellKind::ResultDanger,
            &format!("/goal failed: {}", goal::error_text(&why)),
        );
    }
    state.transcript.scroll_to_bottom();
    settle_box(state);
    match how {
        How::Send(held) if changed => {
            give_back(state, held);
            say(state, CellKind::Warning, &text::message_not_sent(&app));
            state.transcript.scroll_to_bottom();
        }
        How::Send(Held::Line(line)) => fx.extend(super::submit(state, line)),
        How::Send(Held::PickModel) => fx.extend(super::open_picker(state, "")),
        How::Send(Held::Mode(mode)) => fx.push(Effect::SetPermissionMode(mode)),
        How::Switch | How::Fork(_) | How::Takeover { .. } | How::Retry => {}
    }
    fx.extend(take_pending_model(state, &target.id));
    fx.push(Effect::RedrawNow);
    fx
}

pub fn surface_clear(state: &UiState) -> bool {
    !state.is_generating()
        && state.share.accepts_work()
        && !state.awaiting_post_switch_effort()
        && state.dialog.is_none()
        && !choosing(state)
        && state.help_dialog.is_none()
        && state.viewer.is_none()
}

fn choosing(state: &UiState) -> bool {
    box_opened(state) || super::feedback::asks_by_itself(state)
}

pub fn box_opened(state: &UiState) -> bool {
    state.picker.is_some()
        || state.skills_dialog.is_some()
        || state.resume_picker.is_some()
        || state.login_dialog.is_some()
        || state.metask_dialog.is_some()
        || state.metask_kept.is_some()
        || state.teamwork.is_some()
        || (super::feedback::active(state) && !super::feedback::asks_by_itself(state))
}

fn wakeup_waits(state: &UiState) -> bool {
    !state.pending_cron.is_empty() && !state.share.wakeups_rest(state.clock)
}

pub fn host_idle(state: &UiState) -> Result<(), HostReason> {
    if !state.queued.is_empty() || wakeup_waits(state) {
        return Err(HostReason::Queue);
    }
    if surface_clear(state) {
        Ok(())
    } else {
        Err(HostReason::Busy)
    }
}

fn host_wakeups(state: &UiState) -> u32 {
    u32::from(state.loop_remaining.is_some())
}

fn polled(state: &mut UiState, request: Option<SeenRequest>) -> Vec<Effect> {
    let Some(request) = request else {
        return super::fire_next_wakeup(state);
    };
    if !state.share.ready() {
        return Vec::new();
    }
    if let Err(reason) = host_idle(state) {
        if wakeup_waits(state) {
            state.share.wakeups = Wakeups::Open { turned_away: true };
        }
        let mut fx = vec![act(Act::Decline {
            request: request.request_id,
            reason,
        })];
        fx.extend(super::fire_next_wakeup(state));
        return fx;
    }
    let app = App::of(Some(&request.requester_product));
    begin_yield(state, Some((request.request_id, app)))
}

fn begin_yield(state: &mut UiState, request: Option<(RequestId, App)>) -> Vec<Effect> {
    let Some(ready) = state.share.take_ready() else {
        return Vec::new();
    };
    let job = state.share.job();
    let id = request.as_ref().map(|(id, _)| id.clone());
    let yielding = ready.yielding(job, request);
    state.share.attachment = Attachment::Writer(Writer::Yielding(yielding));
    vec![
        start(job, Job::PrepareYield { request: id }),
        Effect::RedrawNow,
    ]
}

pub fn release(state: &mut UiState) -> Vec<Effect> {
    if !state.share.on {
        state.push_result("/release needs a newer engine.");
        return vec![Effect::Redraw];
    }
    if state.share.viewer().is_some() {
        state.push_result("This session is already released.");
        return vec![Effect::Redraw];
    }
    let refusal = if state.is_compacting() {
        Some(Refusal::Busy(BusyReason::Compact))
    } else if state.is_generating() {
        Some(Refusal::Busy(BusyReason::Run))
    } else {
        host_idle(state).err().map(|reason| match reason {
            HostReason::Queue => Refusal::HostQueue,
            HostReason::Busy => Refusal::HostBusy,
        })
    };
    if let Some(refusal) = refusal {
        return release_refused(state, Some(refusal));
    }
    begin_yield(state, None)
}

fn release_refused(state: &mut UiState, refusal: Option<Refusal>) -> Vec<Effect> {
    say(state, CellKind::ResultWarn, &text::release_refused(refusal));
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

enum Unprepared {
    Refused(Option<Refusal>),
    GoalUnsaved,
    Failed,
}

fn prepared(state: &mut UiState, job: JobId, result: Result<Prepared, String>) -> Vec<Effect> {
    let Some(request) = state
        .share
        .yielding()
        .filter(|y| y.job == job)
        .map(|y| y.request.as_ref().map(|(id, _)| id.clone()))
    else {
        return Vec::new();
    };
    let refusal = match result {
        Ok(Prepared::Ready {
            content_id,
            wakeups,
        }) => {
            return vec![act(Act::HandOver {
                request,
                content_id,
                wakeups,
            })];
        }
        Ok(Prepared::NotReady(refusal) | Prepared::NotReadyUnsaved(refusal)) => {
            Unprepared::Refused(Some(refusal))
        }
        Ok(Prepared::RetryLater | Prepared::RequestCancelled) => Unprepared::Refused(None),
        Ok(Prepared::GoalUnsaved(why)) => {
            crate::term::console_log::record(|| format!("the goal could not be saved: {why}"));
            Unprepared::GoalUnsaved
        }
        Err(why) => {
            crate::term::console_log::record(|| format!("the handover failed: {why}"));
            Unprepared::Failed
        }
    };
    keep(state);
    let mut fx = match refusal {
        Unprepared::Failed => vec![act(Act::AbortYield)],
        Unprepared::Refused(_) | Unprepared::GoalUnsaved => Vec::new(),
    };
    fx.extend(match (request, refusal) {
        (None, Unprepared::Refused(refusal)) => release_refused(state, refusal),
        (None, Unprepared::Failed) => release_refused(state, None),
        (None, Unprepared::GoalUnsaved) => {
            say(state, CellKind::ResultWarn, text::GOAL_KEEPS_SESSION);
            state.transcript.scroll_to_bottom();
            vec![Effect::Redraw]
        }
        (Some(_), Unprepared::Refused(_)) => vec![Effect::Redraw],
        (Some(request), Unprepared::Failed | Unprepared::GoalUnsaved) => vec![
            act(Act::Decline {
                request,
                reason: HostReason::Busy,
            }),
            Effect::Redraw,
        ],
    });
    fx
}

fn keep(state: &mut UiState) {
    if let Some(yielding) = state.share.take_yielding() {
        let mut ready = yielding.kept();
        ready.polled_at = Some(state.clock);
        state.share.become_ready(ready);
    }
}

fn handed_over(state: &mut UiState, outcome: HandedOver) -> Vec<Effect> {
    let now = state.clock;
    let (session_id, wakeups, content_id, seen) = match outcome {
        HandedOver::Released {
            session_id,
            wakeups,
            content_id,
            seen,
        } => (session_id, wakeups, content_id, seen),
        other => {
            let asked_here = state.share.yielding().is_some_and(|y| y.request.is_none());
            keep(state);
            match other {
                HandedOver::Nothing if asked_here => {
                    state.push_result("Nothing to release: this session has no messages yet.");
                }
                HandedOver::Failed(why) if asked_here => say(
                    state,
                    CellKind::ResultDanger,
                    &super::share_text::release_failed(&why),
                ),
                _ => {}
            }
            state.transcript.scroll_to_bottom();
            return vec![Effect::Redraw];
        }
    };
    let Some(yielding) = state.share.take_yielding() else {
        return Vec::new();
    };
    let app = yielding.app().cloned();
    let title = state.session_title.clone();
    let shown = title.clone().unwrap_or_else(|| sessions::NO_TITLE.into());
    let target = OpenTarget {
        id: session_id,
        line: format!("/resume {shown}"),
        title,
        untitled: false,
    };
    let viewer = yielding.released(target, content_id, now);
    state.share.become_viewer(viewer);
    state.tasks.clear();
    state.agents.clear();
    state.switcher = super::agents::AgentSwitcher::default();
    if std::mem::take(&mut state.auto_title_pending) {
        state.auto_title_ever_armed = false;
        state.auto_title_armed_at = None;
        state.auto_title_polled_at = None;
    }
    let host_loop = state.loop_remaining.take().is_some();
    let taken = drop_wakeups(state);
    if app.is_none() {
        state.push_result(&format!("{}\n{}", text::RELEASED, text::SEND_TO_CONTINUE));
    }
    if host_loop || taken || wakeups > 0 {
        say(
            state,
            CellKind::Notice,
            &text::loop_stopped(app.as_ref(), host_loop),
        );
    }
    state.transcript.scroll_to_bottom();
    let mut fx = match seen {
        Some(seen) => probed(state, Ok(Some(*seen))),
        None => Vec::new(),
    };
    fx.push(Effect::RedrawNow);
    fx
}

pub fn content_changed(state: &UiState) -> Option<Effect> {
    state.share.on.then(|| act(Act::AnchorGoal))
}

pub fn left_for_new_session(state: &mut UiState) {
    if let Some(viewer) = state.share.take_viewer() {
        let ready = viewer.left();
        state.share.become_ready(ready);
    }
    state.share.opening = None;
    discard_pending_model(&mut state.share);
    clear_wait_notice(&mut state.share);
    state.share.notice = None;
    state.share.unreleased = None;
    repeat_kept_notices(state);
    settle_box(state);
}

pub fn reset_for_folder_switch(state: &mut UiState, on_screen: Option<String>) {
    state.share.attachment = Attachment::default();
    state.share.list = ListWatch::default();
    state.share.opening = None;
    state.share.kept_notices.clear();
    state.share.notice = None;
    state.share.list_notice = None;
    state.share.unreleased = None;
    state.share.pending_model = None;
    state.share.wait_notice_cell = None;
    state.wait_status = None;
    state.last_wait_seq = 0;
    state.share.draft = None;
    state.share.card_up = false;
    state.share.card_fresh = false;
    state.share.transcript = None;
    state.share.renaming = None;
    state.share.cancelled.clear();
    state.share.cancelled_forks.clear();
    state.share.saving = false;
    state.share.turn_at_risk = false;
    state.share.on_screen = on_screen;
}

fn list_ids(state: &UiState) -> Vec<String> {
    let Some(picker) = &state.resume_picker else {
        return Vec::new();
    };
    let visible = sessions::visible_rows(state);
    picker
        .sessions
        .iter()
        .skip(picker.top)
        .take(visible)
        .filter(|entry| entry.in_current_folder)
        .map(|entry| entry.session_id.clone())
        .collect()
}

pub fn probe_list(state: &mut UiState) -> Option<Effect> {
    if !state.share.on {
        return None;
    }
    let ids = list_ids(state);
    if ids.is_empty() {
        return None;
    }
    let now = state.clock;
    let list = &mut state.share.list;
    let known = ids.iter().all(|id| list.seen.contains_key(id));
    let fresh = list
        .checked_at
        .is_some_and(|at| now.saturating_duration_since(at) < LIST_PROBE);
    if fresh && (known || list.asked == ids) {
        return None;
    }
    list.checked_at = Some(now);
    list.asked.clone_from(&ids);
    Some(act(Act::ProbeList(ids)))
}

pub fn row_holder(state: &UiState, session_id: &str) -> Option<App> {
    match &state.share.list.seen.get(session_id)?.as_ref()?.occupant {
        Occupant::Held(holder) => Some(App::of(holder.product.as_deref())),
        Occupant::Free | Occupant::Own => None,
    }
}

pub fn tick(state: &mut UiState) -> Vec<Effect> {
    if !state.share.on {
        return Vec::new();
    }
    let now = state.clock;
    let mut fx: Vec<Effect> = Vec::new();
    if let Some(key) = state.share.gate.release(now) {
        fx.extend(card_action(state, key));
    }
    fx.extend(probe_list(state));
    if state.share.working() {
        fx.push(Effect::Redraw);
    }
    if let Some(Opening::Forking { job, asked_at, .. }) = &mut state.share.opening
        && now.saturating_duration_since(*asked_at) >= COPY_PROBE
    {
        *asked_at = now;
        fx.push(act(Act::ForkProgress { job: *job }));
    }
    let focused = state.share.focused;
    let opening = state.share.opening();
    let settled = state.start == Start::Settled;
    match &mut state.share.attachment {
        Attachment::Viewer(viewer) => {
            if viewer.flash_until.is_some_and(|until| now >= until) {
                viewer.flash_until = None;
                fx.push(Effect::Redraw);
            }
            if viewer.note.take_if(|(_, until)| now >= *until).is_some() {
                fx.push(Effect::Redraw);
            }
            if viewer.running_since.is_some() || viewer.stale(now, focused) {
                fx.push(Effect::Redraw);
            }
            let due = viewer
                .asked_at
                .is_none_or(|at| now.saturating_duration_since(at) >= viewer.probe_every(focused));
            if due && !opening && state.share.unreleased.is_some() {
                viewer.asked_at = Some(now);
                fx.push(act(Act::Drop {
                    view: viewer.target.id.clone(),
                }));
            }
            if due && settled && !opening && viewer.remote != Remote::Gone {
                fx.push(probe(viewer, now));
            }
        }
        Attachment::Writer(_) => {}
    }
    settle_box(state);
    fx
}

pub fn ask_for_handoff(state: &mut UiState) -> Vec<Effect> {
    if !state.share.on || state.is_generating() {
        return Vec::new();
    }
    let now = state.clock;
    let wakeup_ready = !state.pending_cron.is_empty() && super::takes_wakeups(state);
    let host_wakeups = host_wakeups(state);
    let Attachment::Writer(Writer::Ready(ready)) = &mut state.share.attachment else {
        return Vec::new();
    };
    let due = ready
        .polled_at
        .is_none_or(|at| now.saturating_duration_since(at) >= HANDOFF_POLL);
    if !due && !wakeup_ready {
        return Vec::new();
    }
    ready.polled_at = Some(now);
    vec![act(Act::Poll { host_wakeups })]
}

pub fn wakeup_taken(state: &mut UiState) -> Vec<Effect> {
    if state.share.viewer().is_some() {
        return cancel_wakeups(state);
    }
    ask_for_handoff(state)
}

fn drop_wakeups(state: &mut UiState) -> bool {
    state.wakeup_stop_owed = false;
    state.share.wakeups = Wakeups::default();
    !std::mem::take(&mut state.pending_cron).is_empty()
}

pub fn leave_wakeups(state: &mut UiState) {
    if drop_wakeups(state) {
        state
            .share
            .kept_notices
            .push(Cell::new(CellKind::Notice, text::WAKEUP_LEFT_BEHIND));
    }
}

fn cancel_wakeups(state: &mut UiState) -> Vec<Effect> {
    if std::mem::take(&mut state.pending_cron).is_empty() {
        return Vec::new();
    }
    let app = state.share.viewer().map(|viewer| viewer.app.clone());
    say(
        state,
        CellKind::Notice,
        &text::loop_stopped(app.as_ref(), false),
    );
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

pub fn focus(state: &mut UiState, focused: bool) -> Vec<Effect> {
    let was = std::mem::replace(&mut state.share.focused, focused);
    if was == focused || !focused || !state.share.on {
        return Vec::new();
    }
    state.share.list.checked_at = None;
    let mut fx: Vec<Effect> = probe_list(state).into_iter().collect();
    let now = state.clock;
    let idle = state.start == Start::Settled && !state.share.opening();
    if let Some(viewer) = state.share.viewer_mut()
        && viewer.remote != Remote::Gone
        && idle
    {
        fx.push(probe(viewer, now));
    }
    fx
}

fn flash(state: &mut UiState) -> Vec<Effect> {
    let until = state.clock + FLASH;
    if let Some(viewer) = state.share.viewer_mut() {
        viewer.flash_until = Some(until);
    }
    vec![Effect::Redraw]
}

fn scrolls(key: &KeyEvent) -> bool {
    matches!(key.code, KeyCode::PageUp | KeyCode::PageDown)
        || (key.code == KeyCode::End && key.modifiers.contains(KeyModifiers::CONTROL))
}

fn quits(key: &KeyEvent) -> bool {
    key.modifiers.contains(KeyModifiers::CONTROL) && matches!(key.code, KeyCode::Char('c' | 'd'))
}

pub fn key(state: &mut UiState, key: KeyEvent) -> Option<Vec<Effect>> {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let changes_session = key.code == KeyCode::BackTab || (ctrl && key.code == KeyCode::Char('o'));
    if state.share.shows_card() || state.share.yielding().is_some() {
        if scrolls(&key) {
            let fx = super::scroll_key(state, &key);
            if let Some(viewer) = state.share.viewer_mut()
                && state.transcript.is_following()
            {
                viewer.unseen = 0;
            }
            return Some(fx);
        }
        if quits(&key) {
            return None;
        }
        state.press = None;
        let typed = match key.code {
            KeyCode::Char(c)
                if !key
                    .modifiers
                    .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT) =>
            {
                Some(c)
            }
            _ => None,
        };
        let now = state.clock;
        if !state.share.shows_card() {
            if typed.is_some() {
                super::composer_step(state, |c| c.handle_key(key, now));
            }
            return Some(vec![Effect::Redraw]);
        }
        let admitted = state.share.gate.key(key, now);
        if admitted == gate::Admit::Refused && state.share.card_fresh {
            if let Some(c) = typed {
                keep_typed(state, c.encode_utf8(&mut [0; 4]));
            }
            return Some(vec![Effect::Redraw]);
        }
        state.share.card_fresh = false;
        return Some(match admitted {
            gate::Admit::Key(key) => card_action(state, key),
            gate::Admit::Held => Vec::new(),
            gate::Admit::Burst | gate::Admit::Refused => flash(state),
        });
    }
    if key.code == KeyCode::Esc && state.share.opening() {
        let fx = cancel_opening(state);
        settle_box(state);
        return Some(fx);
    }
    if state.share.entering_command() {
        if key.code == KeyCode::Esc {
            return Some(leave_command(state));
        }
        let elsewhere = changes_session || (ctrl && matches!(key.code, KeyCode::Char('g' | 'r')));
        return elsewhere.then(|| flash(state));
    }
    if changes_session && !state.share.accepts_work() {
        let held = if key.code == KeyCode::BackTab {
            let from = state
                .pending_mode
                .as_deref()
                .unwrap_or(&state.info.permission_mode);
            let next = super::next_permission_mode(from, !state.info.bypass_disabled);
            Held::Mode(next.to_string())
        } else {
            Held::PickModel
        };
        return Some(hold(state, held));
    }
    None
}

fn leave_command(state: &mut UiState) -> Vec<Effect> {
    clear_box(state);
    if let Some(viewer) = state.share.viewer_mut() {
        viewer.entering_command = false;
    }
    settle_box(state);
    vec![Effect::Redraw]
}

fn card_action(state: &mut UiState, key: KeyEvent) -> Vec<Effect> {
    let fx = card_key(state, key);
    settle_box(state);
    fx
}

fn card_key(state: &mut UiState, key: KeyEvent) -> Vec<Effect> {
    let now = state.clock;
    let focused = state.share.focused;
    let plain = !key
        .modifiers
        .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT | KeyModifiers::SUPER);
    if state.share.opening() && key.code == KeyCode::Esc {
        return cancel_opening(state);
    }
    if state.share.opening() || !state.share.shows_card() {
        return Vec::new();
    }
    let Some(viewer) = state.share.viewer_mut() else {
        return Vec::new();
    };
    if let Some(copy) = &viewer.copy {
        let failed = copy.failed() > 0;
        return match key.code {
            KeyCode::Enter => {
                let (target, how) = copy.open();
                lock(state, target, how)
            }
            KeyCode::Char('r') if plain && failed => fork(state),
            KeyCode::Esc => {
                let copy = copy.forked.copy.clone();
                viewer.copy = None;
                let mut fx: Vec<_> = delete_copy(state, copy).into_iter().collect();
                fx.push(Effect::Redraw);
                fx
            }
            _ => Vec::new(),
        };
    }
    match (&viewer.takeover, key.code) {
        (Takeover::Requesting { .. }, KeyCode::Esc) => return withdraw(state, None),
        (Takeover::Requesting { .. }, KeyCode::Char(_) | KeyCode::Enter) if plain => {
            return flash(state);
        }
        (Takeover::Requesting { .. }, _) => return Vec::new(),
        (Takeover::Confirming, KeyCode::Esc) => {
            viewer.takeover = Takeover::None;
            return vec![Effect::Redraw];
        }
        (Takeover::Confirming, KeyCode::Enter) => return request(state),
        (Takeover::Confirming, _) => return Vec::new(),
        _ => {}
    }
    match key.code {
        KeyCode::Char('c') if plain && viewer.can_continue(now, focused) => {
            let looping = matches!(&viewer.remote, Remote::Held(holder) if holder.wakeups > 0);
            if looping {
                viewer.takeover = Takeover::Confirming;
                return vec![Effect::Redraw];
            }
            request(state)
        }
        KeyCode::Char('f') if plain && viewer.can_fork() => fork(state),
        KeyCode::Char('r') if plain => refresh(state),
        KeyCode::Char('/') if plain => {
            viewer.entering_command = true;
            state.set_draft("/");
            vec![Effect::Redraw]
        }
        KeyCode::Esc => vec![Effect::NewSession],
        KeyCode::Char(_) if plain => flash(state),
        _ => Vec::new(),
    }
}

fn fork(state: &mut UiState) -> Vec<Effect> {
    let target = viewer_target(state);
    let title = state
        .session_title
        .as_ref()
        .or(target.title.as_ref())
        .map(|title| format!("{title} (fork)"))
        .unwrap_or_default();
    let job = state.share.job();
    let previous = state.share.viewer_mut().and_then(|v| v.copy.take());
    state.share.opening = Some(Opening::Forking {
        job,
        title: title.clone(),
        previous,
        progress: None,
        asked_at: state.clock,
    });
    vec![
        start(
            job,
            Job::Fork {
                session_id: target.id,
                title,
            },
        ),
        Effect::RedrawNow,
    ]
}

fn refresh(state: &mut UiState) -> Vec<Effect> {
    let now = state.clock;
    let Some(viewer) = state.share.viewer_mut() else {
        return Vec::new();
    };
    if viewer.load_failed.is_some() {
        let target = viewer.target.clone();
        return lock(state, target, How::Retry);
    }
    if matches!(viewer.takeover, Takeover::Failed(_)) {
        viewer.takeover = Takeover::None;
    }
    viewer.shown_hint = None;
    vec![probe(viewer, now), Effect::Redraw]
}

pub fn takes_paste(state: &UiState) -> bool {
    state.share.shows_card()
}

fn keep_typed(state: &mut UiState, typed: &str) {
    state
        .share
        .draft
        .get_or_insert_with(Draft::default)
        .insert(typed);
}

pub fn pasted(state: &mut UiState, pasted: String) -> Vec<Effect> {
    let now = state.clock;
    if !state.share.card_fresh || state.share.gate.admits(now) {
        state.share.card_fresh = false;
        return flash(state);
    }
    let kept = super::store_large(state, &pasted).unwrap_or(pasted);
    keep_typed(state, &kept);
    vec![Effect::Redraw]
}

fn hold(state: &mut UiState, held: Held) -> Vec<Effect> {
    let ready = !state.share.opening()
        && state
            .share
            .viewer()
            .is_some_and(|v| !v.locked() && v.sendable());
    if !ready {
        give_back(state, held);
        if state.share.opening() {
            show_wait_notice(state, crate::l10n::share_opening_wait_notice());
        } else if state.share.viewer().is_some() {
            state.share.notice = Some(text::SYNCING_TITLE.to_string());
        }
        settle_box(state);
        return vec![Effect::Redraw];
    }
    if let Held::Line(line) = &held {
        state.push_history(line);
    }
    state.share.notice = None;
    let target = viewer_target(state);
    lock(state, target, How::Send(held))
}

fn command_of(line: &str) -> Option<&str> {
    let line = crate::commands::trim_line(line);
    if line == "exit" {
        return Some("exit");
    }
    if line == "?" {
        return Some("help");
    }
    crate::commands::slash(line).map(|slash| slash.name)
}

pub fn submit(state: &mut UiState, line: &str) -> Option<Vec<Effect>> {
    if !state.share.on || state.share.accepts_work() {
        return None;
    }
    let command = command_of(line);
    if state.share.opening() || state.share.viewer().is_none() {
        return Some(hold(state, Held::Line(line.to_string())));
    }
    if !state.share.entering_command() {
        if command.is_some_and(|name| WITHOUT_SESSION.contains(&name)) {
            state.share.notice = None;
            return local(state, line, command);
        }
        return Some(hold(state, Held::Line(line.to_string())));
    }
    let allowed = command.is_some_and(|name| WHILE_READING.contains(&name))
        && !(command == Some("model") && !crate::commands::trim_line(line).ends_with("/model"));
    if !allowed {
        state.set_draft(line);
        return Some(flash(state));
    }
    if let Some(viewer) = state.share.viewer_mut() {
        viewer.entering_command = false;
    }
    let fx = local(state, line, command);
    settle_box(state);
    fx
}

fn local(state: &mut UiState, line: &str, command: Option<&str>) -> Option<Vec<Effect>> {
    if command != Some("status") {
        return None;
    }
    state.push_history(line);
    state.echo_user(line);
    Some(super::reports::status_report(state, "{}").push(state))
}

pub fn offers_command(state: &UiState, name: &str) -> bool {
    !state.share.entering_command() || WHILE_READING.contains(&name.trim_start_matches('/'))
}

pub fn read_transcript(state: &mut UiState) -> Vec<Effect> {
    let job = state.share.job();
    state.share.transcript = Some(job);
    let session_id = state.share.viewer().map(|v| v.target.id.clone());
    vec![act(Act::ReadTranscript { job, session_id })]
}

pub fn rename(state: &mut UiState, session_id: String, custom_title: String) -> Vec<Effect> {
    let job = state.share.job();
    state.share.renaming = Some((job, session_id.clone()));
    vec![
        start(
            job,
            Job::Rename {
                session_id,
                custom_title,
            },
        ),
        Effect::Redraw,
    ]
}

pub fn needs_session(effect: &Effect) -> bool {
    use super::calls::Ask;
    use crate::kernel::Slot;
    match effect {
        Effect::RunInput(_)
        | Effect::RunMacro(_)
        | Effect::SubmitInput { .. }
        | Effect::RunShell(_)
        | Effect::SetPermissionMode(_)
        | Effect::FetchAgentOutput(_)
        | Effect::StopAgent { .. }
        | Effect::KillBackground
        | Effect::TakeDue
        | Effect::StopWakeup
        | Effect::RunFinished
        | Effect::CompactFinished
        | Effect::ShellFinished
        | Effect::UpdatePermissionRules { .. }
        | Effect::SelectOffer(_)
        | Effect::Abort
        | Effect::PollEvents
        | Effect::RefreshTasks => true,
        Effect::AfterFrame(inner) => needs_session(inner),
        Effect::Kernel(ask) => match ask {
            Ask::Retry
            | Ask::Rewind
            | Ask::Compact
            | Ask::Resume { .. }
            | Ask::Goal(_)
            | Ask::GoalRun(_)
            | Ask::GoalContinue
            | Ask::GoalRefresh { .. }
            | Ask::RouteRefresh { .. }
            | Ask::Skill { .. }
            | Ask::TeamworkInterview(_)
            | Ask::Mode(_)
            | Ask::Rebind { .. }
            | Ask::UseModel { .. } => true,
            Ask::Viewer
            | Ask::SessionsQuery(_)
            | Ask::RenameSession { .. }
            | Ask::SessionTitle { .. } => false,
            Ask::Slot { slot, .. } => matches!(
                slot,
                Slot::Describe
                    | Slot::SetReasoningEffort
                    | Slot::SetAdditionalDirectories
                    | Slot::ReloadHooks
                    | Slot::SkillBind
                    | Slot::TeamworkPrepare
                    | Slot::TeamworkInterview
                    | Slot::TeamworkStart
            ),
        },
        Effect::Redraw
        | Effect::RedrawNow
        | Effect::ClearAndRedraw
        | Effect::Quit
        | Effect::TerminalSetup(_)
        | Effect::AskNewlineState
        | Effect::Feedback(_)
        | Effect::PersistAllowRule { .. }
        | Effect::RefreshOffers
        | Effect::RefreshOpenRouter(_)
        | Effect::MarkUnbound(_)
        | Effect::OpenUrl(_)
        | Effect::InterviewFinished
        | Effect::LoadOffers
        | Effect::Answer(_)
        | Effect::NewSession
        | Effect::ListAllSessions { .. }
        | Effect::SwitchFolder { .. }
        | Effect::KernelAdvance
        | Effect::WriteStderr(_)
        | Effect::Panic
        | Effect::Suspend
        | Effect::ExternalEdit { .. }
        | Effect::CopySelection(_)
        | Effect::CopyText(_)
        | Effect::PasteClipboard
        | Effect::Share(_) => false,
    }
}

pub fn without_session(state: &mut UiState, fx: Vec<Effect>) -> Vec<Effect> {
    if state.share.accepts_work() {
        return fx;
    }
    let (dropped, mut kept): (Vec<Effect>, Vec<Effect>) = fx.into_iter().partition(needs_session);
    for effect in dropped {
        kept.extend(never_started(state, effect));
    }
    kept
}

pub fn begins_work(effect: &Effect) -> bool {
    match effect {
        Effect::RunInput(_)
        | Effect::RunMacro(_)
        | Effect::RunShell(_)
        | Effect::TakeDue
        | Effect::SelectOffer(_)
        | Effect::Kernel(_) => needs_session(effect),
        _ => false,
    }
}

pub fn admit<K: Kernel + ?Sized>(
    state: &mut UiState,
    kernel: &K,
    effect: Effect,
) -> Result<Effect, Vec<Effect>> {
    let turn = matches!(
        effect,
        Effect::RunInput(_) | Effect::RunMacro(_) | Effect::TakeDue
    );
    if !turn || !state.share.on {
        return Ok(effect);
    }
    if state.share.accepts_work() {
        let elsewhere = state
            .share
            .on_screen
            .as_ref()
            .is_some_and(|shown| kernel.open_session_id().as_ref() != Some(shown));
        if !elsewhere {
            return Ok(effect);
        }
        state.push_result(text::OTHER_SESSION_OPEN);
        state.transcript.scroll_to_bottom();
    }
    let fx = never_started(state, effect);
    settle_box(state);
    Err(fx)
}

fn current_target_id(share: &Share) -> Option<String> {
    if let Some(opening) = &share.opening {
        match opening {
            Opening::Viewing { target, .. }
            | Opening::Rereading { target, .. }
            | Opening::Locking { target, .. }
            | Opening::Adopting { target, .. } => return Some(target.id.clone()),
            Opening::Forking { .. } => return None,
        }
    }
    match &share.attachment {
        Attachment::Viewer(viewer) => Some(viewer.target.id.clone()),
        Attachment::Writer(Writer::Syncing(syncing)) => Some(syncing.target.id.clone()),
        Attachment::Writer(_) => share.on_screen.clone(),
    }
}

fn pending_model_label(effect: &Effect) -> Option<String> {
    match effect {
        Effect::SelectOffer(commit) => Some(commit.display_name.clone()),
        Effect::Kernel(super::calls::Ask::UseModel { selector, .. }) => Some(selector.text.clone()),
        Effect::Kernel(super::calls::Ask::Rebind {
            model: Some(model), ..
        }) => Some(model.clone()),
        _ => None,
    }
}

fn is_wait_notice(text: &str) -> bool {
    text == text::OPENING_WAIT_NOTICE
        || text == text::TAKEOVER_WAIT_NOTICE
        || text == crate::l10n::share_opening_wait_notice()
        || text == crate::l10n::share_takeover_wait_notice()
}

fn clear_wait_notice(share: &mut Share) {
    share.wait_notice_cell = None;
    share.notice.take_if(|n| is_wait_notice(n));
}

fn is_pending_model_notice(text: &str) -> bool {
    text.starts_with(text::PENDING_MODEL_PREFIX)
        || text.starts_with(crate::l10n::share_pending_model_prefix())
}

fn show_wait_notice(state: &mut UiState, msg: &str) {
    if !state
        .share
        .notice
        .as_deref()
        .is_some_and(is_pending_model_notice)
    {
        state.share.notice = Some(msg.to_string());
    }
    if let Some(idx) = state.share.wait_notice_cell
        && state
            .transcript
            .cells()
            .get(idx)
            .is_some_and(|c| c.kind == CellKind::Notice && is_wait_notice(&c.text))
    {
        state.transcript.update(idx, |c| {
            c.text.clear();
            c.text.push_str(msg);
        });
    } else {
        let idx = state.transcript.push(CellKind::Notice, msg);
        state.share.wait_notice_cell = Some(idx);
    }
    state.transcript.scroll_to_bottom();
}

pub fn refuse_action(state: &mut UiState) -> Vec<Effect> {
    let msg = if state.share.opening() {
        crate::l10n::share_opening_wait_notice()
    } else {
        crate::l10n::share_takeover_wait_notice()
    };
    show_wait_notice(state, msg);
    vec![Effect::Redraw]
}

fn clear_pending_model_notice(share: &mut Share) {
    share.notice.take_if(|n| is_pending_model_notice(n));
}

fn discard_pending_model(share: &mut Share) {
    share.pending_model = None;
    clear_pending_model_notice(share);
}

fn discard_pending_model_unless(share: &mut Share, session_id: &str) {
    if share
        .pending_model
        .as_ref()
        .is_some_and(|pending| pending.session_id.as_deref() != Some(session_id))
    {
        discard_pending_model(share);
    }
}

fn take_pending_model(state: &mut UiState, session_id: &str) -> Vec<Effect> {
    let Some(pending) = state.share.pending_model.take() else {
        return Vec::new();
    };
    clear_pending_model_notice(&mut state.share);
    if pending.session_id.as_deref() == Some(session_id) {
        vec![pending.effect]
    } else {
        Vec::new()
    }
}

fn queue_pending_model(state: &mut UiState, effect: Effect) -> Vec<Effect> {
    let label = pending_model_label(&effect)
        .unwrap_or_else(|| crate::l10n::share_selected_model().to_string());
    let session_id = current_target_id(&state.share);
    let waiting_takeover = state.share.viewer().is_some();
    let msg = if waiting_takeover {
        crate::l10n::share_model_after_takeover(&label)
    } else {
        crate::l10n::share_model_after_open(&label)
    };
    state.share.pending_model = Some(PendingModel { session_id, effect });
    state.share.notice = Some(msg.clone());
    say(state, CellKind::Notice, &msg);
    state.transcript.scroll_to_bottom();
    vec![Effect::RedrawNow]
}

fn never_started(state: &mut UiState, effect: Effect) -> Vec<Effect> {
    use super::calls::Ask;
    match effect {
        Effect::RunInput(line) => give_back(state, Held::Line(line)),
        Effect::RunShell(command) => give_back(state, Held::Line(format!("!{command}"))),
        Effect::RunMacro(prompt) => match crate::commands::macros::command_for(&prompt) {
            Some(command) => give_back(state, Held::Line(command.to_string())),
            None => {
                state.pending_cron.push_front(prompt);
                state.share.wakeup_put_back();
            }
        },
        Effect::SelectOffer(_) | Effect::Kernel(Ask::UseModel { .. } | Ask::Rebind { .. }) => {
            return queue_pending_model(state, effect);
        }
        _ => return Vec::new(),
    }
    state.phase = super::Phase::Input;
    state.run_draft = None;
    if state.share.viewer().is_some() {
        cancel_wakeups(state);
    }
    vec![Effect::RedrawNow]
}

fn look<K: Kernel + ?Sized>(kernel: &mut K, session_id: &str) -> Result<Option<Probed>, String> {
    let seen = kernel
        .probe_sessions(&[session_id.to_string()])?
        .into_iter()
        .find(|p| p.session_id == session_id)
        .ok_or("the engine left the session out of its answer")?;
    match seen.found {
        Found::There(probed) => Ok(Some(*probed)),
        Found::Deleted => Ok(None),
        Found::Denied => Err(mark_denied("the engine may not look for it", "")),
        Found::Missing => Err(NOT_FOUND.to_string()),
    }
}

fn hand_over<K: Kernel + ?Sized>(
    kernel: &mut K,
    request: Option<RequestId>,
    content_id: ContentId,
    wakeups: u32,
) -> HandedOver {
    let Some(session_id) = kernel.resume_id() else {
        let _ = kernel.abort_yield();
        return HandedOver::Nothing;
    };
    if let Some(request) = &request {
        let waiting = kernel.poll_handoff(0).ok().flatten();
        if waiting.is_none_or(|seen| seen.request_id != *request) {
            let _ = kernel.abort_yield();
            return HandedOver::Withdrawn;
        }
    }
    if let Err(why) = kernel.release_session(&session_id) {
        let _ = kernel.abort_yield();
        return HandedOver::Failed(why);
    }
    let seen = look(kernel, &session_id).ok().flatten().map(Box::new);
    HandedOver::Released {
        session_id,
        wakeups,
        content_id,
        seen,
    }
}

fn started<K: Kernel + ?Sized>(kernel: &mut K, job: JobId, work: &Job) -> Option<Event> {
    let why = if matches!(work, Job::DeleteCopy(_)) && !kernel.sharing() {
        crate::kernel::share::UNSUPPORTED.to_string()
    } else {
        kernel.start_job(job, work).err()?
    };
    Some(Event::Kernel(KernelMsg::Share(JobDone {
        job,
        result: work.failed(why),
    })))
}

pub fn perform<K: Kernel + ?Sized>(kernel: &mut K, act: Act) -> Option<Event> {
    let answer = match act {
        Act::Look(target) => {
            let seen = look(kernel, &target.id);
            let open_here = kernel.open_session_id().as_deref() == Some(target.id.as_str());
            Answer::Looked {
                target,
                open_here,
                seen,
            }
        }
        Act::LookToView { target, handing } => {
            let seen = look(kernel, &target.id);
            Answer::LookedToView {
                target,
                handing,
                seen,
            }
        }
        Act::Probe(session_id) => {
            let seen = look(kernel, &session_id);
            Answer::Probed { session_id, seen }
        }
        Act::ProbeList(ids) => Answer::ProbedList(kernel.probe_sessions(&ids)),
        Act::Request(session_id) => Answer::Requested(kernel.request_handoff(&session_id)),
        Act::Cancel {
            session_id,
            request,
        } => {
            let _ = kernel.cancel_handoff(&session_id, &request);
            return None;
        }
        Act::Poll { host_wakeups } => {
            Answer::Polled(kernel.poll_handoff(host_wakeups).ok().flatten())
        }
        Act::Decline { request, reason } => {
            let _ = kernel.decline_handoff(&request, reason);
            return None;
        }
        Act::AbortYield => {
            let _ = kernel.abort_yield();
            return None;
        }
        Act::Start { job, work } => return started(kernel, job, &work),
        Act::ReadTranscript { job, session_id } => {
            let Some(session_id) = session_id.or_else(|| kernel.resume_id()) else {
                return Some(Event::Kernel(KernelMsg::Share(JobDone {
                    job,
                    result: JobResult::Read(Ok(SessionText {
                        content_id: ContentId::new(crate::kernel::share::NO_CONTENT),
                        messages: Vec::new(),
                    })),
                })));
            };
            let work = Job::Read {
                session_id,
                offset: 0,
                image_data: true,
            };
            return started(kernel, job, &work);
        }
        Act::Adopt { job } => Answer::Adopted(kernel.adopt_opened(job)),
        Act::Discard { job } => {
            kernel.discard_opened(job);
            return None;
        }
        Act::ForkProgress { job } => Answer::ForkProgress {
            job,
            progress: kernel.fork_progress(job),
        },
        Act::SettleGoal { opened, current } => {
            Answer::GoalSettled(goal::settle(kernel, &opened, &current))
        }
        Act::HandOver {
            request,
            content_id,
            wakeups,
        } => Answer::HandedOver(hand_over(kernel, request, content_id, wakeups)),
        Act::Drop { view } => Answer::Dropped(kernel.release_session(&view)),
        Act::AnchorGoal => {
            kernel.store_goal_anchor(None);
            return None;
        }
        Act::Renamed { session_id, result } => {
            return Some(Event::SessionRenamed {
                active_match: kernel.resume_id().as_deref() == Some(session_id.as_str()),
                result,
            });
        }
    };
    Some(Event::Share(answer))
}

pub fn exit_clock(ended: bool, on_windows: bool) -> ExitClock {
    if ended && on_windows {
        ExitClock::fixed(CLOSED_WINDOW_WAIT)
    } else {
        ExitClock::new(EXIT_WAIT, EXIT_CEILING)
    }
}

pub fn leave<K: Kernel + ?Sized>(
    state: &mut UiState,
    kernel: &mut K,
    limit: Duration,
    stop: &mut dyn FnMut(&UiState, Duration) -> bool,
) -> Option<String> {
    leave_timed(state, kernel, &ExitClock::fixed(limit), stop)
}

pub fn leave_timed<K: Kernel + ?Sized>(
    state: &mut UiState,
    kernel: &mut K,
    clock: &ExitClock,
    stop: &mut dyn FnMut(&UiState, Duration) -> bool,
) -> Option<String> {
    if let Some(viewer) = state.share.viewer().filter(|_| state.share.on)
        && let Takeover::Requesting { request, .. } = &viewer.takeover
    {
        let _ = kernel.cancel_handoff(&viewer.target.id, request);
    }
    let asked = Instant::now();
    if !state.share.on || state.share.viewer().is_some() || state.share.syncing().is_some() {
        let ended = kernel.wind_down(clock, &mut |wait| {
            state.share.saving = asked.elapsed() >= SAVING_AFTER;
            stop(state, wait)
        });
        if !ended {
            let save_unsaved = kernel.save_unsaved();
            given_up(state, save_unsaved);
            if save_unsaved {
                return Some(unsaved_exit_warning());
            }
        }
        return None;
    }
    let exit = kernel.settle_for_exit(clock, &mut |wait| {
        state.share.saving = asked.elapsed() >= SAVING_AFTER;
        stop(state, wait)
    });
    let Exit::Settled(settlement) = exit else {
        let save_unsaved = kernel.save_unsaved();
        given_up(state, save_unsaved);
        return save_unsaved.then(unsaved_exit_warning);
    };
    let mut warnings = Vec::new();
    if settlement.turn_unsaved {
        warnings.push(unsaved_exit_warning());
    }
    if let Some(why) = settlement.goal_unsaved {
        warnings.push(text::goal_unsaved(&why));
    }
    (!warnings.is_empty()).then(|| warnings.join("\n"))
}

fn unsaved_exit_warning() -> String {
    let category = "share_copy_unsaved";
    crate::term::console_log::record(|| {
        format!("the last turn was not saved to the shared session folder: {category}")
    });
    format!(
        "{}\n{}",
        crate::l10n::share_unsaved_warning(),
        crate::l10n::share_unsaved_detail(&super::sessions::shown(category))
    )
}

fn given_up(state: &mut UiState, save_unsaved: bool) {
    crate::term::console_log::record(|| "left before the session was settled".to_string());
    state.share.turn_at_risk = state.is_generating() || save_unsaved;
    if state.share.turn_at_risk {
        crate::term::console_log::record(|| text::TURN_AT_RISK.to_string());
    }
}
