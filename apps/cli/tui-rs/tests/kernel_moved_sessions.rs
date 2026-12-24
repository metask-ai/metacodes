#![cfg(feature = "kernel")]

mod kernel_support;

use std::path::Path;
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::PoisonError;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Duration;

use kernel_support::Inbox;
use kernel_support::MockProvider;
use kernel_support::Sandbox;
use kernel_support::Step;
use metacodes_tui::app::goal;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::GoalCall;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::lean_wait::HashStyle;
use metacodes_tui::kernel::lean_wait::session_cwd_hashes;
use metacodes_tui::kernel::real::RealConfig;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::kernel::share::Confirmed;
use metacodes_tui::kernel::share::Exit;
use metacodes_tui::kernel::share::Job;
use metacodes_tui::kernel::share::JobId;
use metacodes_tui::kernel::share::JobResult;
use metacodes_tui::kernel::share_steps::ExitClock;

const GOAL: &str = "carry the goal along";
const NEW_GOAL: &str = "a goal set after the move";

#[derive(Debug, Clone, Copy)]
enum Old {
    Name,
    StateDirectory,
    StateDirectoryAndName,
}

const EVERYWHERE: [Old; 3] = [Old::Name, Old::StateDirectory, Old::StateDirectoryAndName];

fn where_the_kernel_can_open_it() -> &'static [Old] {
    if cfg!(windows) {
        &EVERYWHERE
    } else {
        &[Old::StateDirectory]
    }
}

fn home() -> PathBuf {
    PathBuf::from(std::env::var_os("HOME").expect("the sandbox sets HOME"))
}

fn shared_sessions() -> PathBuf {
    home().join(".metask").join("sessions")
}

fn one_at_a_time(body: impl FnOnce() + Send + 'static) {
    static MOVING: Mutex<()> = Mutex::new(());
    let _alone = MOVING.lock().unwrap_or_else(PoisonError::into_inner);
    kernel_support::run_on_big_stack(body);
}

fn new_id() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    format!("{:024x}", NEXT.fetch_add(1, Ordering::Relaxed))
}

struct Saved {
    id: String,
    provider: MockProvider,
    sandbox: Sandbox,
    before: PathBuf,
    now: PathBuf,
}

impl Saved {
    fn new(place: Old) -> Self {
        let mut sandbox = kernel_support::sandbox();
        sandbox.state = home().join(".metacodes");
        for dir in [&sandbox.state, &shared_sessions()] {
            std::fs::create_dir_all(dir).expect("mkdir");
        }
        #[cfg(unix)]
        {
            let link = sandbox.workspace.with_file_name("link");
            std::os::unix::fs::symlink(&sandbox.workspace, &link).expect("symlink");
            sandbox.workspace = link;
        }
        let provider =
            MockProvider::start((0..4).map(|n| Step::Text(format!("answer {n}"))).collect());
        let mut saved = Self {
            id: new_id(),
            provider,
            sandbox,
            before: PathBuf::new(),
            now: PathBuf::new(),
        };
        let mut cfg = saved.config();
        cfg.new_session_id = Some(saved.id.clone());
        let (mut kernel, mut inbox) = started(cfg);
        kernel
            .call(&Call::Goal(GoalCall::Set(GOAL.into())))
            .expect("set the goal");
        kernel.run_input("first question").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let project = project_dir(&mut kernel);
        drop(kernel);

        let hashes = session_cwd_hashes(
            &saved.sandbox.workspace.display().to_string(),
            HashStyle::Host,
        );
        assert_eq!(
            project.file_name().unwrap().to_string_lossy(),
            hashes.canonical
        );
        let old_name = hashes.legacy.first().expect("an old name").clone();
        let shared = shared_sessions().join("projects");
        let state = saved.sandbox.state.join("projects");
        saved.now = project.join(&saved.id);
        saved.before = match place {
            Old::Name => shared.join(old_name),
            Old::StateDirectory => state.join(&hashes.canonical),
            Old::StateDirectoryAndName => state.join(old_name),
        }
        .join(&saved.id);
        assert!(saved.now.join("goal.json").is_file());
        saved
    }

    fn put_back(&self) {
        std::fs::create_dir_all(self.before.parent().unwrap()).expect("mkdir");
        std::fs::rename(&self.now, &self.before).expect("put it back");
        let _ = std::fs::remove_file(self.before.join("session.lock"));
    }

    fn new_places(&self) -> Vec<PathBuf> {
        let old_name = self.before.parent().unwrap().file_name().unwrap();
        let same_name = shared_sessions()
            .join("projects")
            .join(old_name)
            .join(&self.id);
        let mut places = vec![self.now.clone(), same_name];
        places.dedup();
        places.retain(|place| *place != self.before);
        places
    }

    fn config(&self) -> RealConfig {
        let mut cfg = kernel_support::config(&self.sandbox, &self.provider);
        cfg.sessions_dir = Some(shared_sessions());
        cfg
    }

    fn old_goal_files(&self) -> Vec<(PathBuf, Vec<u8>)> {
        ["goal.json", "goal.anchor"]
            .into_iter()
            .filter_map(|name| {
                let path = self.before.join(name);
                let bytes = std::fs::read(&path).ok()?;
                Some((path, bytes))
            })
            .collect()
    }

    fn a_new_goal_is_written_only_where_the_session_is_now(&self, kernel: &mut RealKernel) {
        assert!(self.now.join("transcript.jsonl").is_file());
        assert_eq!(objective(&self.now).as_deref(), Some(GOAL));
        let old = self.old_goal_files();
        let anchor = std::fs::read(self.now.join("goal.anchor")).ok();
        kernel
            .call(&Call::Goal(GoalCall::Set(NEW_GOAL.into())))
            .expect("change the goal");
        assert_eq!(objective(&self.now).as_deref(), Some(NEW_GOAL));
        assert_eq!(self.old_goal_files(), old);
        assert!(anchor.is_none() || self.now.join("goal.anchor").is_file());
    }
}

fn started(cfg: RealConfig) -> (RealKernel, Inbox) {
    let (sink, inbox) = kernel_support::channel_sink();
    (RealKernel::start(cfg, sink).expect("start"), inbox)
}

fn project_dir(kernel: &mut RealKernel) -> PathBuf {
    let Reply::Json(listed) = kernel.call(&Call::ListSessions).expect("list") else {
        panic!("expected a list")
    };
    let listed: serde_json::Value = serde_json::from_str(&listed).expect("json");
    PathBuf::from(listed["project_dir"].as_str().expect("project_dir"))
}

fn objective(dir: &Path) -> Option<String> {
    let text = std::fs::read_to_string(dir.join("goal.json")).ok()?;
    let goal: serde_json::Value = serde_json::from_str(&text).expect("goal.json");
    goal["objective"].as_str().map(str::to_string)
}

fn current_goal(kernel: &mut RealKernel) -> Option<String> {
    let Reply::Json(json) = kernel.call(&Call::Goal(GoalCall::Get)).expect("get") else {
        panic!("expected a goal")
    };
    goal::decode(&json).map(|goal| goal.objective)
}

fn job(kernel: &mut RealKernel, inbox: &mut Inbox, id: u64, job: Job) -> JobResult {
    kernel.start_job(JobId(id), &job).expect("start the job");
    let KernelMsg::Share(done) =
        inbox.wait_for(|m| matches!(m, KernelMsg::Share(done) if done.job == JobId(id)))
    else {
        unreachable!()
    };
    done.result
}

#[test]
fn a_session_resumed_from_where_an_older_version_kept_it_still_has_its_goal() {
    if kernel_support::skip_below_abi_revision(38) {
        return;
    }
    one_at_a_time(|| {
        for &place in where_the_kernel_can_open_it() {
            let saved = Saved::new(place);
            let (mut kernel, _inbox) = started(saved.config());
            saved.put_back();
            kernel
                .call(&Call::Resume(saved.id.clone()))
                .expect("resume");
            assert_eq!(
                current_goal(&mut kernel).as_deref(),
                Some(GOAL),
                "{place:?}"
            );
            saved.a_new_goal_is_written_only_where_the_session_is_now(&mut kernel);
            drop(kernel);

            let mut cfg = saved.config();
            cfg.resume_session_id = Some(saved.id.clone());
            let (mut again, _inbox) = started(cfg);
            assert_eq!(
                current_goal(&mut again).as_deref(),
                Some(NEW_GOAL),
                "{place:?}"
            );
            again
                .call(&Call::Goal(GoalCall::Clear))
                .expect("clear the goal");
            drop(again);

            let mut cfg = saved.config();
            cfg.resume_session_id = Some(saved.id.clone());
            let (mut cleared, _inbox) = started(cfg);
            assert_eq!(current_goal(&mut cleared), None, "{place:?}");
        }
    });
}

#[test]
fn a_shared_session_opened_from_where_an_older_version_kept_it_still_has_its_goal() {
    if kernel_support::skip_below_abi_revision(38) {
        return;
    }
    one_at_a_time(|| {
        for &place in where_the_kernel_can_open_it() {
            let saved = Saved::new(place);
            let (mut kernel, mut inbox) = started(saved.config());
            saved.put_back();
            assert!(kernel.begin_sharing());
            let open = Job::Open {
                session_id: saved.id.clone(),
            };
            assert_eq!(
                job(&mut kernel, &mut inbox, 1, open),
                JobResult::Opened(Ok(())),
                "{place:?}"
            );
            kernel.adopt_opened(JobId(1)).expect("adopt");
            assert_eq!(
                current_goal(&mut kernel).as_deref(),
                Some(GOAL),
                "{place:?}"
            );
            let read = Job::Read {
                session_id: saved.id.clone(),
                offset: 0,
                image_data: false,
            };
            let JobResult::Read(Ok(text)) = job(&mut kernel, &mut inbox, 2, read) else {
                panic!("not read: {:#?}", inbox.seen)
            };
            let confirm = Job::ConfirmSynced {
                content_id: text.content_id,
            };
            let JobResult::Confirmed(Ok(Confirmed::Synced { .. })) =
                job(&mut kernel, &mut inbox, 3, confirm)
            else {
                panic!("not confirmed: {:#?}", inbox.seen)
            };
            saved.a_new_goal_is_written_only_where_the_session_is_now(&mut kernel);
            let old = saved.old_goal_files();
            let exit =
                kernel.settle_for_exit(&ExitClock::fixed(Duration::from_secs(20)), &mut |wait| {
                    std::thread::sleep(wait);
                    false
                });
            assert!(matches!(exit, Exit::Settled(_)), "{exit:?}");
            assert!(saved.now.join("goal.anchor").is_file(), "{place:?}");
            assert_eq!(objective(&saved.now).as_deref(), Some(NEW_GOAL));
            assert_eq!(saved.old_goal_files(), old, "{place:?}");
        }
    });
}

#[test]
fn a_session_is_copied_from_where_an_older_version_kept_it() {
    if kernel_support::skip_below_abi_revision(38) {
        return;
    }
    one_at_a_time(|| {
        for place in EVERYWHERE {
            let saved = Saved::new(place);
            let (mut kernel, mut inbox) = started(saved.config());
            saved.put_back();
            let transcript = std::fs::read(saved.before.join("transcript.jsonl")).expect("saved");
            assert!(kernel.begin_sharing());
            let fork = Job::Fork {
                session_id: saved.id.clone(),
                title: "the copy".into(),
            };
            let JobResult::Forked(copied) = job(&mut kernel, &mut inbox, 1, fork) else {
                unreachable!()
            };
            let copy = copied
                .unwrap_or_else(|why| panic!("{place:?}: {why:?}"))
                .copy
                .session_id;
            assert_ne!(copy, saved.id);
            let copied = project_dir(&mut kernel).join(&copy);
            let text = std::fs::read_to_string(copied.join("transcript.jsonl")).expect("the copy");
            assert!(text.contains("first question"), "{place:?}: {text}");
            assert_eq!(
                std::fs::read(saved.before.join("transcript.jsonl")).expect("the original"),
                transcript
            );
        }
    });
}

#[test]
fn a_session_that_cannot_be_moved_keeps_its_goal_where_it_stays() {
    if kernel_support::skip_below_abi_revision(38) {
        return;
    }
    one_at_a_time(|| {
        for &place in where_the_kernel_can_open_it() {
            let saved = Saved::new(place);
            saved.put_back();
            let blocked = saved.new_places();
            for place in &blocked {
                std::fs::create_dir_all(place.parent().unwrap()).expect("mkdir");
                std::fs::write(place, "in the way").expect("block the new place");
            }
            for expected in [GOAL, NEW_GOAL] {
                let mut cfg = saved.config();
                cfg.resume_session_id = Some(saved.id.clone());
                let (mut kernel, _inbox) = started(cfg);
                assert_eq!(
                    current_goal(&mut kernel).as_deref(),
                    Some(expected),
                    "{place:?}"
                );
                kernel
                    .call(&Call::Goal(GoalCall::Set(NEW_GOAL.into())))
                    .expect("change the goal");
                assert_eq!(objective(&saved.before).as_deref(), Some(NEW_GOAL));
                assert!(blocked.iter().all(|place| place.is_file()), "{place:?}");
            }
        }
    });
}

#[test]
#[cfg(windows)]
fn a_start_that_resumes_a_session_kept_under_the_old_name_still_has_its_goal() {
    if kernel_support::skip_below_abi_revision(38) {
        return;
    }
    one_at_a_time(|| {
        let saved = Saved::new(Old::Name);
        saved.put_back();
        let mut cfg = saved.config();
        cfg.resume_session_id = Some(saved.id.clone());
        let (mut kernel, _inbox) = started(cfg);
        assert_eq!(current_goal(&mut kernel).as_deref(), Some(GOAL));
        saved.a_new_goal_is_written_only_where_the_session_is_now(&mut kernel);
    });
}
