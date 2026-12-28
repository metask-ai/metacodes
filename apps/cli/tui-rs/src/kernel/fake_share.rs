use std::collections::HashMap;
use std::collections::VecDeque;
use std::hash::Hash;
use std::hash::Hasher;
use std::time::Duration;

use super::event::SavedMessage;
use super::share::BusyReason;
use super::share::CONTENT_CHANGED;
use super::share::Confirmed;
use super::share::ContentId;
use super::share::CopiedSession;
use super::share::Exit;
use super::share::ForkFailure;
use super::share::ForkProgress;
use super::share::Forked;
use super::share::Found;
use super::share::HandoffAnswer;
use super::share::HandoffSupport;
use super::share::Hint;
use super::share::Holder;
use super::share::HolderPhase;
use super::share::HostReason;
use super::share::Job;
use super::share::JobDone;
use super::share::JobId;
use super::share::JobResult;
use super::share::NO_CONTENT;
use super::share::Occupant;
use super::share::OpenRefusal;
use super::share::Prepared;
use super::share::Probe;
use super::share::Probed;
use super::share::Removal;
use super::share::RequestId;
use super::share::SESSION_OPEN;
use super::share::SHARING_REVISION;
use super::share::SeenReply;
use super::share::SeenRequest;
use super::share::SessionText;
use super::share::Wrote;
use super::share::delete_copy_request;
use super::share_steps::ExitClock;
use super::share_steps::Leaving;
use super::share_steps::SessionSteps;
use super::share_steps::confirm_and_offer;
use super::share_steps::give_way;
use super::share_steps::settle_exit;
use super::share_steps::wait_for_exit;

pub const MINE: &str = "00000000000000aa";
pub const THEIRS: &str = "00000000000000bb";
pub const SESSION_NEEDED: &str = "NoSession";
pub const GOAL_WITHHELD: &str = "HandoffInProgress";
const SAVING_STEP: Duration = Duration::from_millis(500);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Bound {
    None { viewing: String },
    Session { syncing: bool, yielding: bool },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Logged {
    Probe(Vec<String>),
    Request(String),
    Cancel(RequestId),
    Poll(u32),
    Decline(RequestId, HostReason),
    AbortYield,
    Start(Job),
    Adopt,
    Discard,
    Release(String),
    ExitSettled,
    GoalSaved(Option<String>),
    Anchored(ContentId),
    Deleted(String),
}

#[derive(Debug, Clone)]
pub struct Disk {
    pub messages: Vec<SavedMessage>,
    pub holder: Option<Holder>,
    pub request: Option<SeenRequest>,
    pub reply: Option<SeenReply>,
    pub title: String,
    pub writes: i128,
    pub kept_by_a_job: bool,
}

impl Disk {
    pub fn new(messages: Vec<SavedMessage>) -> Self {
        Self {
            messages,
            holder: None,
            request: None,
            reply: None,
            title: String::new(),
            writes: 1,
            kept_by_a_job: false,
        }
    }

    pub fn write(&mut self, messages: Vec<SavedMessage>) {
        self.messages = messages;
        self.writes += 1;
    }

    pub fn content_id(&self) -> ContentId {
        if self.messages.is_empty() {
            return ContentId::new(NO_CONTENT);
        }
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        format!("{:?}", self.messages).hash(&mut hasher);
        ContentId::new(format!(
            "{}:{:064x}:{:064x}",
            self.messages.len(),
            hasher.finish(),
            0
        ))
    }

    fn hint(&self) -> Hint {
        Hint {
            message_count: self.messages.len() as u64,
            last_modified_ns: self.writes,
            transcript_bytes: self.messages.len() as u64 * 100,
            compact_boundary: 0,
        }
    }
}

pub fn holder(product: &str, phase: HolderPhase) -> Holder {
    Holder {
        product: Some(product.to_string()),
        pid: Some(4821),
        phase,
        phase_since_ms: 0,
        wakeups: 0,
        handoff: HandoffSupport::Supported,
    }
}

pub fn busy(product: &str, reason: BusyReason) -> Holder {
    holder(product, HolderPhase::Busy(reason))
}

#[derive(Debug)]
pub struct FakeShare {
    pub on: bool,
    pub bound: Bound,
    pub disk: HashMap<String, Disk>,
    pub log: Vec<Logged>,
    pub misuse: Vec<String>,
    pub hold_jobs: bool,
    pub held: VecDeque<(JobId, Job)>,
    pub startup_target: Option<super::OpenTarget>,
    pub incoming: Option<SeenRequest>,
    pub probe_error: Option<String>,
    pub unreachable: bool,
    pub denied: bool,
    pub handoff_answer: Option<HandoffAnswer>,
    pub open_refusals: VecDeque<OpenRefusal>,
    pub adopt_error: Option<String>,
    pub adopt_warning: Option<String>,
    pub read_errors: VecDeque<String>,
    pub confirm_errors: VecDeque<String>,
    pub written_before_confirm: VecDeque<Vec<SavedMessage>>,
    pub wrote: Wrote,
    pub prepared: VecDeque<Prepared>,
    pub release_error: Option<String>,
    pub withdrawn_while_preparing: bool,
    pub exit_hangs: bool,
    pub save_unsaved: bool,
    pub exit_takes: Option<Duration>,
    pub goal_save_error: Option<String>,
    pub repaired_on_confirm: VecDeque<Vec<SavedMessage>>,
    pub job_failures: VecDeque<String>,
    pub late_job_failures: VecDeque<String>,
    pub fork_losses: VecDeque<(usize, usize)>,
    pub fork_progress: Option<ForkProgress>,
    pub delete_error: Option<String>,
    pub anchor: Option<ContentId>,
    pub engine_wakeups: u32,
    pub fork_error: Option<ForkFailure>,
    pub title_is_slow: bool,
    titling: HashMap<JobId, Result<Forked, ForkFailure>>,
    kept: HashMap<JobId, String>,
    offered: bool,
    forks: usize,
    opened: HashMap<JobId, String>,
}

impl Default for FakeShare {
    fn default() -> Self {
        Self {
            on: false,
            bound: Bound::Session {
                syncing: false,
                yielding: false,
            },
            disk: HashMap::new(),
            log: Vec::new(),
            misuse: Vec::new(),
            hold_jobs: false,
            held: VecDeque::new(),
            startup_target: None,
            incoming: None,
            probe_error: None,
            unreachable: false,
            denied: false,
            handoff_answer: None,
            open_refusals: VecDeque::new(),
            adopt_error: None,
            adopt_warning: None,
            read_errors: VecDeque::new(),
            confirm_errors: VecDeque::new(),
            written_before_confirm: VecDeque::new(),
            wrote: Wrote::Nothing,
            prepared: VecDeque::new(),
            release_error: None,
            withdrawn_while_preparing: false,
            exit_hangs: false,
            save_unsaved: false,
            exit_takes: None,
            goal_save_error: None,
            repaired_on_confirm: VecDeque::new(),
            job_failures: VecDeque::new(),
            late_job_failures: VecDeque::new(),
            fork_losses: VecDeque::new(),
            fork_progress: None,
            delete_error: None,
            anchor: None,
            engine_wakeups: 0,
            fork_error: None,
            title_is_slow: false,
            titling: HashMap::new(),
            kept: HashMap::new(),
            offered: true,
            forks: 0,
            opened: HashMap::new(),
        }
    }
}

impl FakeShare {
    pub fn scripted(script: &super::fake::Script) -> Self {
        let saved = |text: &str| SavedMessage {
            role: "user".into(),
            origin: "participant".into(),
            blocks: vec![super::event::SavedBlock {
                kind: "text".into(),
                text: text.to_string(),
                ..Default::default()
            }],
            ..Default::default()
        };
        let mut share = Self {
            on: script.sharing,
            prepared: script
                .exit_unsaved
                .then_some(Prepared::NotReady(super::share::Refusal::ShareCopyUnsaved))
                .into_iter()
                .collect(),
            exit_hangs: script.exit_hangs,
            exit_takes: script.exit_takes,
            ..Self::default()
        };
        for (id, text) in &script.saved_sessions {
            share.disk.insert(id.clone(), Disk::new(vec![saved(text)]));
        }
        for (id, product, text) in &script.held_sessions {
            let mut disk = Disk::new(vec![saved(text)]);
            disk.holder = Some(holder(product, HolderPhase::Idle));
            share.disk.insert(id.clone(), disk);
        }
        share
    }

    pub fn incoming_from(product: &str) -> SeenRequest {
        SeenRequest {
            request_id: RequestId::new(THEIRS),
            requester_product: product.to_string(),
            mine: false,
        }
    }

    pub fn starts(&self, wanted: impl Fn(&Job) -> bool) -> usize {
        self.log
            .iter()
            .filter(|entry| matches!(entry, Logged::Start(job) if wanted(job)))
            .count()
    }
}

impl super::fake::FakeKernel {
    pub(super) fn own_id(&self) -> Option<String> {
        match self.share.bound {
            Bound::Session { .. } => self.resume_id.clone(),
            Bound::None { .. } => None,
        }
    }

    pub(super) fn writable(&mut self, what: &str) -> Result<(), String> {
        if !self.share.on
            || self.share.bound
                == (Bound::Session {
                    syncing: false,
                    yielding: false,
                })
        {
            return Ok(());
        }
        self.share.misuse.push(what.to_string());
        Err(SESSION_NEEDED.to_string())
    }

    pub(super) fn offered_before_run(&mut self) {
        if self.share.on && !self.share.offered {
            self.share.misuse.push("run before the first poll".into());
        }
    }

    pub(super) fn fake_new_session(&mut self) {
        self.resume_id = None;
        self.share.bound = Bound::Session {
            syncing: false,
            yielding: false,
        };
        self.share.offered = false;
        self.offer();
    }

    pub(super) fn save_to_disk(&mut self) {
        if !self.share.on {
            return;
        }
        let Some(id) = self.own_id() else {
            return;
        };
        let history = self.history.clone();
        let disk = self
            .share
            .disk
            .entry(id)
            .or_insert_with(|| Disk::new(Vec::new()));
        if disk.messages != history {
            disk.write(history);
        }
    }

    fn probe_one(&self, id: &str) -> Probe {
        let own = self.own_id();
        Probe {
            session_id: id.to_string(),
            found: match self.share.disk.get(id) {
                _ if self.share.denied => Found::Denied,
                _ if self.share.unreachable => Found::Missing,
                None => Found::Deleted,
                Some(disk) => Found::There(Box::new(Probed {
                    occupant: match &disk.holder {
                        Some(holder) => Occupant::Held(holder.clone()),
                        None if disk.kept_by_a_job || own.as_deref() == Some(id) => Occupant::Own,
                        None => Occupant::Free,
                    },
                    request: disk.request.clone(),
                    reply: disk.reply.clone(),
                    hint: disk.hint(),
                    title: disk.title.clone(),
                })),
            },
        }
    }

    pub(super) fn fake_probe(&mut self, ids: &[String]) -> Result<Vec<Probe>, String> {
        self.save_to_disk();
        self.share.log.push(Logged::Probe(ids.to_vec()));
        if let Some(why) = &self.share.probe_error {
            return Err(why.clone());
        }
        Ok(ids.iter().map(|id| self.probe_one(id)).collect())
    }

    pub(super) fn fake_request(&mut self, id: &str) -> HandoffAnswer {
        self.share.log.push(Logged::Request(id.to_string()));
        if let Some(answer) = self.share.handoff_answer.take() {
            return answer;
        }
        if self.share.unreachable {
            return HandoffAnswer::NotFound;
        }
        let Some(disk) = self.share.disk.get_mut(id) else {
            return HandoffAnswer::NotFound;
        };
        match &disk.holder {
            None => HandoffAnswer::Free,
            Some(holder) if holder.handoff == HandoffSupport::Unsupported => {
                HandoffAnswer::Unsupported
            }
            Some(holder) => match holder.phase {
                HolderPhase::Busy(reason) => HandoffAnswer::HolderBusy(reason),
                HolderPhase::Yielding => HandoffAnswer::Pending,
                _ => {
                    disk.reply = None;
                    disk.request = Some(SeenRequest {
                        request_id: RequestId::new(MINE),
                        requester_product: "metacodes-agentcore".into(),
                        mine: true,
                    });
                    HandoffAnswer::Requested(RequestId::new(MINE))
                }
            },
        }
    }

    pub(super) fn fake_cancel(&mut self, id: &str, request: &RequestId) {
        self.share.log.push(Logged::Cancel(request.clone()));
        if let Some(disk) = self.share.disk.get_mut(id) {
            disk.request = disk.request.take().filter(|r| r.request_id != *request);
        }
    }

    pub(super) fn fake_poll(&mut self, wakeups: u32) -> Option<SeenRequest> {
        self.share.log.push(Logged::Poll(wakeups));
        self.share.offered = true;
        self.share.incoming.clone()
    }

    pub(super) fn fake_decline(&mut self, request: &RequestId, reason: HostReason) {
        self.share
            .log
            .push(Logged::Decline(request.clone(), reason));
        if self.goal_withheld() {
            self.share
                .misuse
                .push("decline while handing over".to_string());
            return;
        }
        self.share.incoming = None;
    }

    pub(super) fn fake_abort_yield(&mut self) {
        self.share.log.push(Logged::AbortYield);
        self.share.bound = Bound::Session {
            syncing: false,
            yielding: false,
        };
    }

    pub(super) fn fake_start(&mut self, id: JobId, job: &Job) {
        self.share.log.push(Logged::Start(job.clone()));
        if self.share.hold_jobs {
            self.keep_what_it_writes(id, job);
            self.share.held.push_back((id, job.clone()));
            return;
        }
        self.finish_job(id, job);
    }

    pub fn finish_held_job(&mut self) -> bool {
        let Some((id, job)) = self.share.held.pop_front() else {
            return false;
        };
        self.let_go(id);
        self.finish_job(id, &job);
        true
    }

    fn keep_what_it_writes(&mut self, id: JobId, job: &Job) {
        let kept = match job {
            Job::Rename { session_id, .. } => session_id.clone(),
            Job::DeleteCopy(copy) => copy.session_id.clone(),
            Job::Fork { session_id, title } if self.share.title_is_slow => {
                let forked = self.fake_fork(session_id, title);
                let copied = forked.as_ref().ok().map(|f| f.copy.session_id.clone());
                self.share.titling.insert(id, forked);
                match copied {
                    Some(copied) => copied,
                    None => return,
                }
            }
            _ => return,
        };
        if let Some(disk) = self.share.disk.get_mut(&kept) {
            disk.kept_by_a_job = true;
            self.share.kept.insert(id, kept);
        }
    }

    fn let_go(&mut self, id: JobId) {
        if let Some(kept) = self.share.kept.remove(&id)
            && let Some(disk) = self.share.disk.get_mut(&kept)
        {
            disk.kept_by_a_job = false;
        }
    }

    fn finish_job(&mut self, id: JobId, job: &Job) {
        let result = match self.share.job_failures.pop_front() {
            Some(why) => job.failed(why),
            None => {
                let result = self.job_result(id, job);
                match self.share.late_job_failures.pop_front() {
                    Some(why) => job.failed(why),
                    None => result,
                }
            }
        };
        self.send(super::KernelMsg::Share(JobDone { job: id, result }));
    }

    fn job_result(&mut self, job_id: JobId, job: &Job) -> JobResult {
        match job {
            Job::Open { session_id } => JobResult::Opened(self.fake_open(job_id, session_id)),
            Job::Read {
                session_id, offset, ..
            } => JobResult::Read(self.fake_read(session_id, *offset)),
            Job::ConfirmSynced { content_id } => {
                JobResult::Confirmed(confirm_and_offer(self, content_id))
            }
            Job::PrepareYield { request } => JobResult::Prepared(give_way(self, request.as_ref())),
            Job::DeleteCopy(copy) => JobResult::CopyDeleted(self.fake_delete(copy)),
            Job::Fork { session_id, title } => JobResult::Forked(
                self.share
                    .titling
                    .remove(&job_id)
                    .unwrap_or_else(|| self.fake_fork(session_id, title)),
            ),
            Job::Rename {
                session_id,
                custom_title,
            } => {
                let call = super::Call::RenameSession {
                    session_id: session_id.clone(),
                    custom_title: custom_title.clone(),
                };
                JobResult::Renamed(super::Kernel::call(self, &call).map(|reply| match reply {
                    super::Reply::Json(json) => json,
                    _ => String::new(),
                }))
            }
        }
    }

    fn fake_open(&mut self, job: JobId, id: &str) -> Result<(), OpenRefusal> {
        self.save_to_disk();
        if let Some(refusal) = self.share.open_refusals.pop_front() {
            return Err(refusal);
        }
        let Some(disk) = self.share.disk.get_mut(id) else {
            return Err(OpenRefusal::Failed("session_not_found".into()));
        };
        if disk.holder.is_some() || disk.kept_by_a_job {
            return Err(OpenRefusal::InUse);
        }
        if disk.request.as_ref().is_some_and(|r| !r.mine) {
            return Err(OpenRefusal::HandingOver);
        }
        disk.request = None;
        disk.reply = None;
        self.share.opened.insert(job, id.to_string());
        Ok(())
    }

    fn fake_read(&mut self, id: &str, offset: usize) -> Result<SessionText, String> {
        self.save_to_disk();
        if let Some(why) = self.share.read_errors.pop_front() {
            return Err(why);
        }
        let disk = self
            .share
            .disk
            .get(id)
            .ok_or_else(|| "session_not_found".to_string())?;
        Ok(SessionText {
            content_id: disk.content_id(),
            messages: disk.messages.iter().skip(offset).cloned().collect(),
        })
    }

    fn fake_confirm(&mut self, offered: &ContentId) -> Result<Confirmed, String> {
        let id = self.own_id().ok_or(SESSION_NEEDED)?;
        if let Some(why) = self.share.confirm_errors.pop_front() {
            return Err(why);
        }
        if let Some(messages) = self.share.written_before_confirm.pop_front()
            && let Some(disk) = self.share.disk.get_mut(&id)
        {
            disk.write(messages);
        }
        let disk = self
            .share
            .disk
            .get(&id)
            .ok_or_else(|| "session_not_found".to_string())?;
        let content_id = disk.content_id();
        self.history = disk.messages.clone();
        if content_id != *offered {
            return Ok(Confirmed::ChangedElsewhere { content_id });
        }
        let (wrote, content_id) = match self.share.repaired_on_confirm.pop_front() {
            Some(messages) => {
                self.history = messages.clone();
                let disk = self.share.disk.get_mut(&id).ok_or(SESSION_NEEDED)?;
                disk.write(messages);
                (Wrote::Repaired, disk.content_id())
            }
            None => (self.share.wrote, content_id),
        };
        self.share.bound = Bound::Session {
            syncing: false,
            yielding: false,
        };
        Ok(Confirmed::Synced { wrote, content_id })
    }

    fn fake_prepare(&mut self, request: Option<&RequestId>) -> Prepared {
        self.save_to_disk();
        if let Some(answer) = self.share.prepared.pop_front() {
            return answer;
        }
        if request.is_some() && self.share.incoming.is_none() {
            return Prepared::RequestCancelled;
        }
        let Some(id) = self.own_id() else {
            return Prepared::Ready {
                wakeups: 0,
                content_id: ContentId::new(NO_CONTENT),
            };
        };
        self.share.bound = Bound::Session {
            syncing: false,
            yielding: true,
        };
        if self.share.withdrawn_while_preparing {
            self.share.incoming = None;
        }
        Prepared::Ready {
            wakeups: self.share.engine_wakeups,
            content_id: self
                .share
                .disk
                .get(&id)
                .map_or_else(|| ContentId::new(NO_CONTENT), Disk::content_id),
        }
    }

    fn fake_fork(&mut self, id: &str, title: &str) -> Result<Forked, ForkFailure> {
        self.save_to_disk();
        if let Some(why) = &self.share.fork_error {
            return Err(why.clone());
        }
        let source = self
            .share
            .disk
            .get(id)
            .ok_or_else(|| ForkFailure::Failed("session_not_found".into()))?;
        let mut copy = Disk::new(source.messages.clone());
        copy.title = title.to_string();
        let content_id = copy.content_id();
        self.share.forks += 1;
        let session_id = format!("{:024x}", self.share.forks + 0xf0);
        self.share.disk.insert(session_id.clone(), copy);
        let (missing, failed) = self.share.fork_losses.pop_front().unwrap_or_default();
        Ok(Forked {
            copy: CopiedSession {
                session_id,
                content_id,
            },
            missing,
            failed,
        })
    }

    fn fake_delete(&mut self, copy: &CopiedSession) -> Removal {
        let id = copy.session_id.as_str();
        if let Err(why) = delete_copy_request(SHARING_REVISION, "/work", copy) {
            self.share.misuse.push(format!("delete: {why}"));
            return Removal::Kept(why);
        }
        if let Some(why) = &self.share.delete_error {
            return Removal::Kept(why.clone());
        }
        let Some(disk) = self.share.disk.get(id) else {
            return Removal::Kept("session_not_found".into());
        };
        let open = disk.holder.is_some()
            || self.own_id().as_deref() == Some(id)
            || self.share.opened.values().any(|opened| opened == id);
        if open {
            return Removal::Kept(SESSION_OPEN.into());
        }
        if disk.content_id() != copy.content_id {
            return Removal::Kept(CONTENT_CHANGED.into());
        }
        self.share.log.push(Logged::Deleted(id.to_string()));
        self.share.disk.remove(id);
        Removal::Deleted
    }

    pub(super) fn fake_adopt(&mut self, job: JobId) -> Result<(), String> {
        self.share.log.push(Logged::Adopt);
        let id = self.share.opened.remove(&job).ok_or("nothing was opened")?;
        if let Some(why) = self.share.adopt_error.take() {
            return Err(why);
        }
        if let Some(text) = self.share.adopt_warning.take() {
            self.send(super::KernelMsg::Warning(text));
        }
        self.save_to_disk();
        self.share.bound = Bound::Session {
            syncing: true,
            yielding: false,
        };
        self.share.offered = false;
        self.history = self
            .share
            .disk
            .get(&id)
            .map(|disk| disk.messages.clone())
            .unwrap_or_default();
        self.goal = self.saved_goals.get(&id).cloned().flatten();
        self.resume_id = Some(id);
        self.share.save_unsaved = false;
        Ok(())
    }

    pub(super) fn fake_discard(&mut self, job: JobId) {
        self.share.log.push(Logged::Discard);
        if self.share.opened.remove(&job).is_none() {
            self.share.misuse.push("discard of nothing".into());
        }
    }

    pub fn still_open(&self) -> usize {
        self.share.opened.len()
    }

    pub(super) fn fake_release(&mut self, view: &str) -> Result<(), String> {
        self.share.log.push(Logged::Release(view.to_string()));
        if let Some(why) = &self.share.release_error {
            return Err(why.clone());
        }
        self.save_to_disk();
        if let (Some(id), Some(request)) = (self.own_id(), self.share.incoming.take())
            && let Some(disk) = self.share.disk.get_mut(&id)
        {
            disk.request = Some(request);
        }
        self.share.bound = Bound::None {
            viewing: view.to_string(),
        };
        self.resume_id = Some(view.to_string());
        self.share.save_unsaved = false;
        Ok(())
    }

    pub(super) fn fake_exit(
        &mut self,
        clock: &ExitClock,
        stop: &mut dyn FnMut(Duration) -> bool,
    ) -> Exit {
        self.share.log.push(Logged::ExitSettled);
        let leaving = Leaving::timed_by(clock);
        let (done, settled) = std::sync::mpsc::channel();
        if !self.share.exit_hangs && !self.is_stuck() {
            let settlement = settle_exit(self, &leaving);
            let done = done.clone();
            let takes = self.share.exit_takes.unwrap_or_default();
            if takes.is_zero() {
                let _ = done.send(settlement);
            } else {
                let saving = leaving.clone();
                std::thread::spawn(move || {
                    let until = std::time::Instant::now() + takes;
                    loop {
                        let left = until.saturating_duration_since(std::time::Instant::now());
                        if left.is_zero() {
                            break;
                        }
                        std::thread::sleep(left.min(SAVING_STEP));
                        saving.progressed();
                    }
                    let _ = done.send(settlement);
                });
            }
        }
        let exit = wait_for_exit(&settled, &leaving, clock, stop);
        drop(done);
        exit
    }

    pub(super) fn save_goal_change(&mut self) -> Result<(), String> {
        if !self.share.on {
            return Ok(());
        }
        self.save_goal()?;
        self.fake_store_anchor(None);
        Ok(())
    }

    pub(super) fn goal_withheld(&self) -> bool {
        self.share.on && matches!(self.share.bound, Bound::Session { yielding: true, .. })
    }

    pub(super) fn fake_store_anchor(&mut self, content_id: Option<&ContentId>) {
        if self.goal.is_none() || self.share.goal_save_error.is_some() {
            return;
        }
        let Some(content_id) = content_id.cloned().or_else(|| self.content_id().ok()) else {
            return;
        };
        self.write_anchor(&content_id);
    }
}

impl SessionSteps for super::fake::FakeKernel {
    fn quiesce(&mut self) {
        self.save_to_disk();
        if self.goal_withheld() {
            self.fake_abort_yield();
        }
    }

    fn save_goal(&mut self) -> Result<bool, String> {
        if self.goal_withheld() {
            return Err(GOAL_WITHHELD.to_string());
        }
        let Some(id) = self.own_id() else {
            return Ok(false);
        };
        if self.goal.is_some()
            && let Some(why) = &self.share.goal_save_error
        {
            return Err(why.clone());
        }
        let status = self
            .goal
            .as_ref()
            .and_then(|goal| goal["status"].as_str())
            .map(str::to_string);
        self.share.log.push(Logged::GoalSaved(status));
        self.saved_goals.insert(id, self.goal.clone());
        Ok(self.goal.is_some())
    }

    fn prepare(&mut self, request: Option<&RequestId>) -> Result<Prepared, String> {
        Ok(self.fake_prepare(request))
    }

    fn content_id(&mut self) -> Result<ContentId, String> {
        self.save_to_disk();
        self.own_id()
            .and_then(|id| self.share.disk.get(&id))
            .map(Disk::content_id)
            .ok_or_else(|| SESSION_NEEDED.to_string())
    }

    fn write_anchor(&mut self, content_id: &ContentId) {
        self.share.log.push(Logged::Anchored(content_id.clone()));
        self.share.anchor = Some(content_id.clone());
    }

    fn confirm(&mut self, offered: &ContentId) -> Result<Confirmed, String> {
        self.fake_confirm(offered)
    }

    fn offer(&mut self) {
        self.share.offered = true;
    }
}
