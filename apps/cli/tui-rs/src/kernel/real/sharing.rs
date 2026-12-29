use std::collections::HashMap;
use std::sync::OnceLock;
use std::time::Duration;
use std::time::Instant;

use super::super::saved_place::Attempt;
use super::super::saved_place::LOOK_AGAIN;
use super::super::saved_place::LeftBehind;
use super::super::saved_place::Places;
use super::super::share;
use super::super::share::Confirmed;
use super::super::share::ContentId;
use super::super::share::CopiedSession;
use super::super::share::Exit;
use super::super::share::ForkFailure;
use super::super::share::ForkProgress;
use super::super::share::Forked;
use super::super::share::HandoffAnswer;
use super::super::share::HostReason;
use super::super::share::Job;
use super::super::share::JobDone;
use super::super::share::JobId;
use super::super::share::JobResult;
use super::super::share::OpenRefusal;
use super::super::share::Prepared;
use super::super::share::Probe;
use super::super::share::Removal;
use super::super::share::RequestId;
use super::super::share::SeenRequest;
use super::super::share::SessionText;
use super::super::share::Settlement;
use super::super::share_steps::ExitClock;
use super::super::share_steps::Leaving;
use super::super::share_steps::SessionSteps;
use super::super::share_steps::confirm_and_offer;
use super::super::share_steps::give_way;
use super::super::share_steps::settle_exit;
use super::super::share_steps::wait_for_exit;
use super::*;
use crate::app::share_text;

const JOB_STACK_BYTES: usize = 16 * 1024 * 1024;
const LEFTOVER_JOBS: Duration = Duration::from_millis(500);
const STOP_BACKGROUND: Duration = Duration::from_secs(2);
#[cfg(unix)]
const _: () = assert!(
    crate::term::rescue::ENDING_LIMIT_S as u64
        >= crate::app::attach::EXIT_CEILING.as_secs() + STOP_BACKGROUND.as_secs() + 5
);
const _: () = assert!(STOP_BACKGROUND.as_secs() < crate::app::attach::EXIT_WAIT.as_secs());
const LEFTOVER_CHECK: Duration = Duration::from_millis(5);
const WIND_DOWN_CHECK: Duration = Duration::from_millis(20);
const MAX_ANCHOR_BYTES: u64 = 1024;
const POLL_ONCE: &str = r#"{"action":"poll","host_wakeups":0}"#;

type Session = *mut raw::metask_agentcore_session;
type JsonCall<T> = unsafe extern "C" fn(
    *mut T,
    raw::metask_agentcore_bytes_view_v1,
    *mut raw::metask_agentcore_owned_bytes_v1,
    *mut raw::metask_agentcore_owned_bytes_v1,
) -> u32;

struct Answer {
    status: u32,
    json: String,
    detail: String,
}

impl Answer {
    fn result(self) -> Result<String, String> {
        if self.status == raw::METASK_AGENTCORE_STATUS_OK {
            Ok(self.json)
        } else {
            Err(KernelError {
                status: self.status,
                detail: self.detail,
            }
            .to_string())
        }
    }
}

fn ask<T>(api: sys::Api, call: JsonCall<T>, handle: *mut T, request: &str) -> Answer {
    let mut out = api.owned_buffer();
    let mut error = api.owned_buffer();
    let status = unsafe { call(handle, view(request), out.as_mut_ptr(), error.as_mut_ptr()) };
    let json = buffer_text(&out);
    let detail = share::refusal_detail(&json, buffer_text(&error));
    Answer {
        status,
        json,
        detail,
    }
}

fn no_slot(slot: &str) -> String {
    RealKernel::missing(slot).to_string()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SyncGate {
    Open,
    Shut,
}

struct Opened {
    session: Shared<Session>,
    journal: RunJournal,
    session_id: String,
    route: Option<crate::route::Route>,
}

#[derive(Default)]
pub(super) struct Host {
    on: bool,
    opened: Arc<Mutex<HashMap<JobId, Opened>>>,
    jobs: Vec<JoinHandle<()>>,
    session_job: Option<JoinHandle<()>>,
    anchor_held: bool,
    goal_unsaved: bool,
    startup: Option<super::super::OpenTarget>,
    abandoned: bool,
    project_dir: Arc<OnceLock<PathBuf>>,
    left_behind: Arc<LeftBehind>,
}

#[derive(Clone)]
pub(super) struct Library {
    pub(super) api: Shared<sys::Api>,
    pub(super) runtime: Shared<*mut raw::metask_agentcore_runtime>,
    cwd: String,
    state_dir: PathBuf,
    project_dir: Arc<OnceLock<PathBuf>>,
    left_behind: Arc<LeftBehind>,
}

impl Library {
    fn ask(
        &self,
        slot: &str,
        call: raw::metask_agentcore_json_request_fn_v1,
        request: &str,
    ) -> Result<Answer, String> {
        let call = call.ok_or_else(|| no_slot(slot))?;
        Ok(ask(self.api.0, call, self.runtime.0, request))
    }

    fn name_denied_dir(&self, session_id: &str, err: KernelError) -> KernelError {
        let denied = err.status == raw::METASK_AGENTCORE_STATUS_CORE_ERROR
            && err.detail.ends_with("AccessDenied");
        match denied.then(|| self.project_directory()).flatten() {
            Some(project) => KernelError {
                status: err.status,
                detail: share::mark_denied(
                    &err.detail,
                    &project.join(session_id).display().to_string(),
                ),
            },
            None => err,
        }
    }

    pub(super) fn project_directory(&self) -> Option<PathBuf> {
        if let Some(known) = self.project_dir.get() {
            return Some(known.clone());
        }
        let request = serde_json::json!({ "cwd": self.cwd }).to_string();
        let json = self
            .ask(
                "list_sessions",
                self.api.0.transcript().list_sessions(),
                &request,
            )
            .and_then(Answer::result)
            .ok()?;
        let value: serde_json::Value = serde_json::from_str(&json).ok()?;
        let dir = value["project_dir"]
            .as_str()
            .filter(|dir| !dir.is_empty())
            .map(PathBuf::from)?;
        Some(self.project_dir.get_or_init(|| dir).clone())
    }

    fn places(&self) -> Option<Places> {
        Some(Places::new(self.project_directory()?, &self.state_dir))
    }

    pub(super) fn dir_while_open(&self, session_id: &str) -> Option<PathBuf> {
        super::valid_session_id(session_id)
            .then(|| self.places())
            .flatten()
            .map(|places| self.left_behind.dir_while_open(&places, session_id))
    }

    pub(super) fn read_where_saved<T>(
        &self,
        session_id: &str,
        read: impl Fn(&Path) -> std::io::Result<T>,
    ) -> Option<(PathBuf, std::io::Result<T>)> {
        let places = self.places()?;
        let (dir, read) = places.try_where_saved(
            session_id,
            |dir| Attempt::of(read(dir)),
            || std::thread::sleep(LOOK_AGAIN),
        )?;
        self.left_behind.note(&places, session_id, &dir);
        Some((dir, read))
    }

    fn read(
        &self,
        session_id: &str,
        offset: usize,
        image_data: bool,
    ) -> Result<SessionText, String> {
        share::read_consistently(offset, |at| {
            let request = share::read_request(&self.cwd, session_id, at, SAVED_PAGE, image_data);
            let json = self
                .ask(
                    "read_messages",
                    self.api.0.transcript().read_messages(),
                    &request,
                )?
                .result()?;
            serde_json::from_str::<SavedPage>(&json).map_err(|e| e.to_string())
        })
    }

    fn content_id(&self, session_id: &str) -> Result<ContentId, String> {
        let request = share::read_request(&self.cwd, session_id, 0, 1, false);
        let json = self
            .ask(
                "read_messages",
                self.api.0.transcript().read_messages(),
                &request,
            )?
            .result()?;
        serde_json::from_str::<SavedPage>(&json)
            .map_err(|e| e.to_string())?
            .content_id
            .ok_or_else(|| "read_messages gave no content_id".to_string())
    }

    fn rename(&self, session_id: &str, custom_title: &str) -> Result<String, String> {
        let request = serde_json::json!({
            "cwd": self.cwd,
            "session_id": session_id,
            "custom_title": custom_title,
        });
        self.ask(
            "rename_session",
            sys::transcript_rename(self.api.0.transcript()),
            &request.to_string(),
        )?
        .result()
    }

    fn fork(&self, job: JobId, session_id: &str, title: &str) -> Result<Forked, ForkFailure> {
        let failed = ForkFailure::Failed;
        let places = self
            .places()
            .ok_or_else(|| failed("the session directory is unknown".into()))?;
        let copied = places.try_where_saved(
            session_id,
            |dir| match self.copy_of(job, dir) {
                Ok(answer) if answer.status != raw::METASK_AGENTCORE_STATUS_OK => {
                    Attempt::Missing(Ok(answer))
                }
                answer => Attempt::Done(answer),
            },
            || std::thread::sleep(LOOK_AGAIN),
        );
        let answer = match copied {
            Some((_, answer)) => answer,
            None => self.copy_of(job, &places.own(session_id)),
        }
        .map_err(failed)?;
        let copy = share::decode_imported(answer.status, &answer.json, &answer.detail)?;
        if !title.is_empty()
            && let Err(why) = self.rename(&copy.session_id, title)
        {
            crate::term::console_log::record(|| format!("the copy keeps its old title: {why}"));
        }
        let content_id = self.content_id(&copy.session_id).map_err(failed)?;
        Ok(Forked {
            copy: CopiedSession {
                session_id: copy.session_id,
                content_id,
            },
            missing: copy.missing,
            failed: copy.failed,
        })
    }

    fn copy_of(&self, job: JobId, session_dir: &Path) -> Result<Answer, String> {
        let request = serde_json::json!({
            "cwd": self.cwd,
            "source": "metacodes",
            "path": session_dir.join("transcript.jsonl").display().to_string(),
            "copy_id": copy_id(job),
        });
        self.ask(
            "import_session",
            self.api.0.transcript().import_session(),
            &request.to_string(),
        )
    }

    fn delete(&self, copy: &CopiedSession) -> Removal {
        let request = match share::delete_copy_request(sys::ABI_REVISION, &self.cwd, copy) {
            Ok(request) => request,
            Err(why) => return Removal::Kept(why),
        };
        match self.ask(
            "delete_session",
            self.api.0.transcript().delete_session(),
            &request,
        ) {
            Ok(answer) => share::decode_removal(answer.status, &answer.json),
            Err(why) => Removal::Kept(why),
        }
    }
}

fn copy_id(job: JobId) -> String {
    format!("tui-{}", job.0)
}

fn anchor_path(session_dir: &Path) -> PathBuf {
    session_dir.join("goal.anchor")
}

fn read_anchor(path: &Path) -> Option<ContentId> {
    use std::io::Read;
    let mut text = String::new();
    std::fs::File::open(path)
        .ok()?
        .take(MAX_ANCHOR_BYTES)
        .read_to_string(&mut text)
        .ok()?;
    let id = ContentId::new(text.trim());
    id.well_formed().then_some(id)
}

fn write_anchor_file(path: &Path, content_id: &ContentId) {
    let line = format!("{}\n", content_id.as_str());
    if let Err(why) = write_private_file(path, line.as_bytes()) {
        crate::term::console_log::record(|| format!("goal.anchor was not written: {why}"));
    }
}

fn described_content_id(api: sys::Api, session: Session) -> Result<ContentId, String> {
    let describe = api
        .session_control()
        .describe()
        .ok_or_else(|| no_slot("describe"))?;
    let mut out = api.owned_buffer();
    let mut error = api.owned_buffer();
    let status = unsafe { describe(session, out.as_mut_ptr(), error.as_mut_ptr()) };
    check(status, &error).map_err(|e| e.to_string())?;
    let value: serde_json::Value =
        serde_json::from_str(&buffer_text(&out)).map_err(|e| e.to_string())?;
    value["transcript"]["content_id"]
        .as_str()
        .map(ContentId::new)
        .ok_or_else(|| "describe gave no content_id".to_string())
}

#[derive(Default)]
struct Pending {
    run: Vec<JoinHandle<()>>,
    compaction: Option<JoinHandle<bool>>,
    shell: Option<JoinHandle<bool>>,
}

struct Port {
    library: Library,
    session: Shared<Session>,
    bridge: Arc<Bridge>,
    saves: bool,
    persisted: bool,
    goal_cleared: bool,
    anchor_held: bool,
    pending: Pending,
}

impl Port {
    fn handoff(&self, request: &str) -> Result<String, String> {
        let api = self.library.api.0;
        let call = sys::session_handoff(api.session_control()).ok_or_else(|| no_slot("handoff"))?;
        ask(api, call, self.session.0, request).result()
    }

    fn session_dir(&self) -> Option<PathBuf> {
        let id = resolve_session_id(self.library.api.0, self.session.0, &self.bridge)?;
        self.library.dir_while_open(&id)
    }
}

impl SessionSteps for Port {
    fn quiesce(&mut self) {
        for handle in self.pending.run.drain(..) {
            let _ = handle.join();
        }
        if let Some(compaction) = self.pending.compaction.take()
            && compaction.join().unwrap_or(false)
        {
            self.persisted = true;
        }
        if let Some(shell) = self.pending.shell.take()
            && shell.join().unwrap_or(false)
        {
            self.persisted = true;
        }
        let _ = self.handoff(&abort_yield_request());
    }

    fn save_goal(&mut self) -> Result<bool, String> {
        if !self.saves || !self.persisted {
            return Ok(false);
        }
        let api = self.library.api.0;
        let get = api.goal().get().ok_or_else(|| no_slot("goal get"))?;
        let mut out = api.owned_buffer();
        let mut error = api.owned_buffer();
        let status = unsafe { get(self.session.0, out.as_mut_ptr(), error.as_mut_ptr()) };
        check(status, &error).map_err(|e| e.to_string())?;
        let session_dir = self
            .session_dir()
            .ok_or_else(|| "the session directory is unknown".to_string())?;
        write_goal_document(&session_dir, &buffer_text(&out), self.goal_cleared)
            .map_err(|e| e.to_string())
    }

    fn prepare(&mut self, request: Option<&RequestId>) -> Result<Prepared, String> {
        let request = serde_json::json!({
            "action": "prepare_yield",
            "request_id": request.map(RequestId::as_str),
        });
        share::decode_prepared(&self.handoff(&request.to_string())?)
    }

    fn content_id(&mut self) -> Result<ContentId, String> {
        described_content_id(self.library.api.0, self.session.0)
    }

    fn write_anchor(&mut self, content_id: &ContentId) {
        if self.anchor_held {
            return;
        }
        if let Some(session_dir) = self.session_dir() {
            write_anchor_file(&anchor_path(&session_dir), content_id);
        }
    }

    fn confirm(&mut self, offered: &ContentId) -> Result<Confirmed, String> {
        let request = serde_json::json!({
            "action": "confirm_synced",
            "content_id": offered.as_str(),
        });
        share::decode_confirmed(&self.handoff(&request.to_string())?)
    }

    fn offer(&mut self) {
        if let Err(why) = self.handoff(POLL_ONCE) {
            crate::term::console_log::record(|| format!("the session was not offered: {why}"));
        }
    }
}

struct StopBackground {
    library: Library,
    session: Shared<Session>,
    started: Option<(Instant, mpsc::Receiver<()>)>,
}

impl StopBackground {
    fn new(library: Library, session: Shared<Session>) -> Self {
        Self {
            library,
            session,
            started: None,
        }
    }

    fn near(&mut self, clock: &ExitClock) {
        if clock.left() <= STOP_BACKGROUND {
            self.start();
        }
    }

    fn start(&mut self) {
        if cfg!(windows) || self.started.is_some() {
            return;
        }
        let (done, stopped) = mpsc::channel();
        let (library, session) = (self.library.clone(), Shared(self.session.0));
        let _ = std::thread::Builder::new()
            .name("agentcore-stop-jobs".into())
            .stack_size(JOB_STACK_BYTES)
            .spawn(move || {
                let (library, session) = (library, session);
                let _ = crate::term::catch_in_job(|| cancel_running_jobs(library.api.0, session.0));
                let _ = done.send(());
            });
        self.started = Some((Instant::now(), stopped));
    }

    fn finished(&mut self, given_up: bool) -> bool {
        if given_up {
            self.start();
        }
        match &self.started {
            None => true,
            Some((at, stopped)) => stopped
                .recv_timeout((*at + STOP_BACKGROUND).saturating_duration_since(Instant::now()))
                .is_ok(),
        }
    }
}

fn cancel_running_jobs(api: sys::Api, session: Session) {
    let (Some(list), Some(cancel)) = (api.jobs().list(), api.jobs().cancel()) else {
        return;
    };
    let Ok(listed) = ask(api, list, session, "{}").result() else {
        return;
    };
    let jobs: serde_json::Value = serde_json::from_str(&listed).unwrap_or_default();
    let (api, session) = (Shared(api), Shared(session));
    std::thread::scope(|scope| {
        for request in super::running_jobs(&jobs) {
            scope.spawn(move || {
                let (api, session) = (api, session);
                let _ = ask(api.0, cancel, session.0, &request.to_string());
            });
        }
    });
}

fn abort_yield_request() -> String {
    serde_json::json!({ "action": "abort_yield", "reason": HostReason::Busy.code() }).to_string()
}

impl RealKernel {
    pub(super) fn library(&self) -> Library {
        Library {
            api: Shared(self.api),
            runtime: Shared(self.runtime.raw),
            cwd: self.config.workspace_root.display().to_string(),
            state_dir: self.config.state_dir.clone(),
            project_dir: self.host.project_dir.clone(),
            left_behind: self.host.left_behind.clone(),
        }
    }

    fn port(&self) -> Port {
        Port {
            library: self.library(),
            session: Shared(self.session),
            bridge: self.bridge.clone(),
            saves: self.config.persist_transcript && self.journal.run_control(),
            persisted: self.persisted,
            goal_cleared: self.goal_cleared,
            anchor_held: self.host.anchor_held,
            pending: Pending::default(),
        }
    }

    pub(super) fn can_share(&self) -> bool {
        sys::SUPPORTS_SHARED_SESSIONS && self.config.persist_transcript
    }

    pub(super) fn shares(&self) -> bool {
        self.host.on
    }

    pub(super) fn begin(&mut self) -> bool {
        self.host.on = self.can_share();
        self.offer_session();
        self.host.on
    }

    pub(super) fn offer_session(&mut self) {
        if self.host.on && !self.session.is_null() && self.journal.run_control() {
            self.port().offer();
        }
    }

    pub(super) fn new_session_opened(&mut self) {
        self.host.anchor_held = false;
        self.host.goal_unsaved = false;
        self.offer_session();
    }

    pub(super) fn hold_anchor(&mut self) {
        self.host.anchor_held = true;
        self.host.goal_unsaved = false;
    }

    pub(super) fn goal_saved(&mut self, saved: bool) {
        self.host.goal_unsaved = !saved;
    }

    pub(super) fn session_changes(&mut self) {
        self.host.anchor_held = false;
    }

    pub(super) fn defer_opening(&mut self, target: super::super::OpenTarget) {
        self.host.startup = Some(target);
    }

    pub(super) fn deferred(&self) -> Option<super::super::OpenTarget> {
        self.host.startup.clone()
    }

    pub(super) fn open_deferred(&mut self) -> Result<(), String> {
        let Some(target) = self.host.startup.take() else {
            return Ok(());
        };
        let label = crate::app::sessions::line_label(&target.line);
        self.persisted = false;
        self.dispatch_call(&super::super::Call::Resume(target.id.clone()))
            .map(|_| ())
            .map_err(|err| {
                crate::app::sessions::resume_failure(label, &err.detail, &err.to_string())
            })
    }

    pub(super) fn explain_refusal(&mut self, session_id: &str, err: KernelError) -> KernelError {
        let err = self.library().name_denied_dir(session_id, err);
        if !sys::SUPPORTS_SHARED_SESSIONS {
            return err;
        }
        let detail = match share::open_refusal(err.status, err.detail.clone()) {
            OpenRefusal::HandingOver => Some(share_text::HANDOFF_IN_PROGRESS.to_string()),
            OpenRefusal::InUse => self
                .probe(&[session_id.to_string()])
                .ok()
                .and_then(|seen| seen.into_iter().next()?.found.there())
                .and_then(|seen| match seen.occupant {
                    share::Occupant::Held(holder) => {
                        Some(share_text::refusal_without_terminal(&holder))
                    }
                    share::Occupant::Free | share::Occupant::Own => None,
                }),
            OpenRefusal::Busy(_) | OpenRefusal::Failed(_) => None,
        };
        KernelError {
            status: err.status,
            detail: detail.unwrap_or(err.detail),
        }
    }

    pub(super) fn probe(&self, ids: &[String]) -> Result<Vec<Probe>, String> {
        let library = self.library();
        let request = share::probe_request(&library.cwd, ids);
        let json = library
            .ask(
                "session_occupancy",
                sys::session_occupancy(self.api.transcript()),
                &request,
            )?
            .result()?;
        share::decode_probes(&json)
    }

    pub(super) fn ask_for(&self, session_id: &str) -> HandoffAnswer {
        let library = self.library();
        let request = share::ask_handoff_request(&library.cwd, session_id);
        match library.ask(
            "request_handoff",
            sys::request_handoff(self.api.transcript()),
            &request,
        ) {
            Ok(answer) => {
                let detail = crate::app::sessions::shown(&answer.detail);
                share::decode_handoff_answer(answer.status, &answer.json, &detail)
            }
            Err(why) => HandoffAnswer::Failed(why),
        }
    }

    pub(super) fn withdraw(&self, session_id: &str, request: &RequestId) -> Result<(), String> {
        let library = self.library();
        let request = share::cancel_handoff_request(&library.cwd, session_id, request);
        library
            .ask(
                "request_handoff",
                sys::request_handoff(self.api.transcript()),
                &request,
            )?
            .result()
            .map(|_| ())
    }

    pub(super) fn poll_requests(&self, host_wakeups: u32) -> Result<Option<SeenRequest>, String> {
        if self.session.is_null() || !self.journal.run_control() {
            return Ok(None);
        }
        let request = serde_json::json!({ "action": "poll", "host_wakeups": host_wakeups });
        share::decode_polled(&self.port().handoff(&request.to_string())?)
    }

    pub(super) fn decline(&self, request: &RequestId, reason: HostReason) -> Result<(), String> {
        let request = serde_json::json!({
            "action": "decline",
            "request_id": request.as_str(),
            "reason": reason.code(),
        });
        self.port().handoff(&request.to_string()).map(|_| ())
    }

    pub(super) fn stay(&self) -> Result<(), String> {
        self.port().handoff(&abort_yield_request()).map(|_| ())
    }

    pub(super) fn copy_progress(&self, job: JobId) -> Option<ForkProgress> {
        let call = sys::import_progress(self.api.transcript())?;
        let request = serde_json::json!({ "copy_id": copy_id(job) }).to_string();
        let answer = ask(self.api, call, self.runtime.raw, &request);
        share::decode_progress(&answer.result().ok()?)
    }

    fn spawn_job(
        &mut self,
        id: JobId,
        job: &Job,
        work: impl FnOnce() -> JobResult + Send + 'static,
    ) -> Result<JoinHandle<()>, String> {
        let bridge = self.bridge.clone();
        let failed = job.clone();
        std::thread::Builder::new()
            .name(format!("agentcore-job-{}", id.0))
            .stack_size(JOB_STACK_BYTES)
            .spawn(move || {
                let result = crate::term::catch_in_job(work)
                    .unwrap_or_else(|_| failed.failed("the job panicked".to_string()));
                (bridge.sink)(KernelMsg::Share(JobDone { job: id, result }));
            })
            .map_err(|e| e.to_string())
    }

    pub(super) fn begin_job(&mut self, id: JobId, job: &Job) -> Result<(), String> {
        self.host.jobs.retain(|handle| !handle.is_finished());
        let library = self.library();
        match job.clone() {
            Job::Open { session_id } => {
                let opener = self.opener();
                let opened = self.host.opened.clone();
                let route = self.config.route.clone();
                let work = move || {
                    let created = opener.create(Some(&session_id), None, SyncGate::Shut);
                    JobResult::Opened(match created {
                        Ok((session, journal)) => {
                            let kept = Opened {
                                session: Shared(session),
                                journal,
                                session_id,
                                route,
                            };
                            opened
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .insert(id, kept);
                            Ok(())
                        }
                        Err(err) => {
                            let err = library.name_denied_dir(&session_id, err);
                            let shown = err.to_string();
                            Err(match share::open_refusal(err.status, shown) {
                                OpenRefusal::Busy(_) => OpenRefusal::Busy(err.detail),
                                refusal => refusal,
                            })
                        }
                    })
                };
                let handle = self.spawn_job(id, job, work)?;
                self.host.jobs.push(handle);
            }
            Job::Read {
                session_id,
                offset,
                image_data,
            } => {
                let handle = self.spawn_job(id, job, move || {
                    JobResult::Read(library.read(&session_id, offset, image_data))
                })?;
                self.host.jobs.push(handle);
            }
            Job::Fork { session_id, title } => {
                let handle = self.spawn_job(id, job, move || {
                    JobResult::Forked(library.fork(id, &session_id, &title))
                })?;
                self.host.jobs.push(handle);
            }
            Job::DeleteCopy(copy) => {
                let handle = self.spawn_job(id, job, move || {
                    JobResult::CopyDeleted(library.delete(&copy))
                })?;
                self.host.jobs.push(handle);
            }
            Job::ConfirmSynced { content_id } => {
                self.join_session_job();
                let mut port = self.port();
                self.host.session_job = Some(self.spawn_job(id, job, move || {
                    JobResult::Confirmed(confirm_and_offer(&mut port, &content_id))
                })?);
            }
            Job::PrepareYield { request } => {
                self.join_session_job();
                self.join_worker();
                self.finish_compaction();
                self.finish_shell();
                let mut port = self.port();
                self.host.session_job = Some(self.spawn_job(id, job, move || {
                    JobResult::Prepared(give_way(&mut port, request.as_ref()))
                })?);
            }
            Job::Rename {
                session_id,
                custom_title,
            } => self.begin_rename(id, job, session_id, custom_title)?,
        }
        Ok(())
    }

    fn begin_rename(
        &mut self,
        id: JobId,
        job: &Job,
        session_id: String,
        custom_title: String,
    ) -> Result<(), String> {
        if !self.owns(&session_id) {
            let library = self.library();
            let handle = self.spawn_job(id, job, move || {
                JobResult::Renamed(library.rename(&session_id, &custom_title))
            })?;
            self.host.jobs.push(handle);
            return Ok(());
        }
        self.join_session_job();
        let call = sys::session_control_rename(self.api.session_control())
            .ok_or_else(|| no_slot("rename_session"))?;
        let api = Shared(self.api);
        let session = Shared(self.session);
        self.host.session_job = Some(self.spawn_job(id, job, move || {
            let (api, session) = (api, session);
            let request = serde_json::json!({ "custom_title": custom_title }).to_string();
            JobResult::Renamed(ask(api.0, call, session.0, &request).result())
        })?);
        Ok(())
    }

    pub(super) fn owns(&self, session_id: &str) -> bool {
        !self.session.is_null()
            && self.persisted
            && self.session_id().as_deref() == Some(session_id)
    }

    pub(super) fn join_session_job(&mut self) {
        if let Some(handle) = self.host.session_job.take() {
            let _ = handle.join();
        }
    }

    fn take_opened(&self, job: JobId) -> Option<Opened> {
        self.host
            .opened
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&job)
    }

    pub(super) fn adopt(&mut self, job: JobId) -> Result<(), String> {
        let opened = self
            .take_opened(job)
            .ok_or_else(|| "nothing was opened".to_string())?;
        self.join_session_job();
        self.join_worker();
        self.join_interview();
        self.stop_compaction();
        self.stop_shell();
        self.save_goal_before_leaving();
        let route = opened.route;
        self.replace_with_prepared(opened.session.0, move |kernel| kernel.prepare_opened(route))
            .map_err(|e| e.to_string())?;
        self.entered(opened.journal, &opened.session_id);
        self.host.startup = None;
        Ok(())
    }

    pub(super) fn discard(&mut self, job: JobId) {
        if let Some(opened) = self.take_opened(job) {
            self.discard_session(opened.session.0);
        }
    }

    pub(super) fn release_to(&mut self, view: &str) -> Result<(), String> {
        self.join_session_job();
        self.join_worker();
        self.join_interview();
        self.finish_compaction();
        self.finish_shell();
        self.save_goal_before_leaving();
        self.destroy_session().map_err(|e| e.to_string())?;
        self.persisted = true;
        self.goal_cleared = false;
        self.reopen = Reopen::Settled;
        self.config.resume_session_id = None;
        self.host.anchor_held = false;
        self.host.goal_unsaved = false;
        self.bridge.unsaved_save.store(false, Ordering::SeqCst);
        self.host.startup = None;
        if let Ok(mut slot) = self.bridge.session_id.lock() {
            *slot = Some(view.to_string());
        }
        Ok(())
    }

    pub(super) fn settle(
        &mut self,
        clock: &ExitClock,
        stop: &mut dyn FnMut(Duration) -> bool,
    ) -> Exit {
        if self.session.is_null() {
            return Exit::Settled(Settlement::default());
        }
        let mut port = self.port();
        let library = port.library.clone();
        let session = port.session;
        let worker = self.worker.take().map(|worker| worker.handle);
        port.pending = Pending {
            run: [worker, self.interview.take(), self.host.session_job.take()]
                .into_iter()
                .flatten()
                .collect(),
            compaction: self.compaction.take().map(|job| job.handle),
            shell: self.shell.take().map(|job| job.handle),
        };
        let leaving = Leaving::timed_by(clock);
        let watched = leaving.clone();
        let (done, settled) = mpsc::channel();
        let settling = std::thread::Builder::new()
            .name("agentcore-exit".into())
            .stack_size(JOB_STACK_BYTES)
            .spawn(move || {
                if let Ok(settlement) =
                    crate::term::catch_in_job(|| settle_exit(&mut port, &watched))
                {
                    let _ = done.send(settlement);
                }
            });
        let mut background = StopBackground::new(library, session);
        let exit = wait_for_exit(&settled, &leaving, clock, &mut |wait| {
            background.near(clock);
            stop(wait)
        });
        match (&exit, settling) {
            (Exit::Settled(_), Ok(handle)) => {
                let _ = handle.join();
                if !background.finished(false) {
                    self.host.abandoned = true;
                }
            }
            _ => {
                self.host.abandoned = true;
                background.finished(true);
            }
        }
        exit
    }

    fn has_active_work(&self) -> bool {
        self.worker
            .as_ref()
            .is_some_and(|worker| !worker.handle.is_finished())
            || self.compaction_active()
            || self.shell_active()
    }

    pub(super) fn wind_down_run(
        &mut self,
        clock: &ExitClock,
        stop: &mut dyn FnMut(Duration) -> bool,
    ) -> bool {
        if !self.has_active_work() {
            return true;
        }
        let mut background = StopBackground::new(self.library(), Shared(self.session));
        while self.has_active_work() {
            let left = clock.left();
            if left.is_zero() || stop(left.min(WIND_DOWN_CHECK)) {
                self.host.abandoned = true;
                background.finished(true);
                return false;
            }
            background.near(clock);
        }
        if !background.finished(false) {
            self.host.abandoned = true;
        }
        true
    }

    pub(super) fn stored_anchor(&self) -> Option<ContentId> {
        let id = self.session_id()?;
        read_anchor(&anchor_path(&self.library().dir_while_open(&id)?))
    }

    pub(super) fn anchor_goal(&mut self, content_id: Option<&ContentId>) {
        if !sys::SUPPORTS_SHARED_SESSIONS || self.session.is_null() || !self.persisted {
            return;
        }
        self.host.anchor_held = false;
        if self.host.goal_unsaved {
            return;
        }
        let has_goal = self
            .session_id()
            .and_then(|id| self.library().dir_while_open(&id))
            .is_some_and(|dir| dir.join(super::GOAL_FILE).is_file());
        if !has_goal {
            return;
        }
        let current = match content_id {
            Some(id) => Ok(id.clone()),
            None => described_content_id(self.api, self.session),
        };
        match current {
            Ok(id) => self.port().write_anchor(&id),
            Err(why) => {
                crate::term::console_log::record(|| format!("goal.anchor was not updated: {why}"))
            }
        }
    }

    pub(super) fn holds_anchor(&self) -> bool {
        self.host.anchor_held
    }

    pub(super) fn abandoned(&self) -> bool {
        self.host.abandoned
    }

    pub(super) fn end_jobs(&mut self) -> bool {
        let until = Instant::now() + LEFTOVER_JOBS;
        while self.host.jobs.iter().any(|handle| !handle.is_finished()) {
            if Instant::now() >= until {
                return false;
            }
            std::thread::sleep(LEFTOVER_CHECK);
        }
        let opened: Vec<Opened> = self
            .host
            .opened
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .drain()
            .map(|(_, opened)| opened)
            .collect();
        for one in opened {
            self.discard_session(one.session.0);
        }
        true
    }
}
