use std::path::Path;
use std::process::Command;
use std::process::Stdio;
use std::sync::mpsc;
use std::time::Duration;

use ratatui::text::Span;

use super::UiState;
use crate::transcript::Cell;
use crate::transcript::CellKind;
use crate::transcript::Logical;
use crate::transcript::Wrap;
use crate::view::theme;

pub const NOT_SET_LINE: &str = "not set — /login, or configure .env";
pub const MODEL_UNCHOSEN_LINE: &str = "not set — /model chooses one";

pub fn shown_not_set_line() -> &'static str {
    crate::l10n::startup_not_set()
}

pub fn shown_model_unchosen_line() -> &'static str {
    crate::l10n::startup_model_unchosen()
}
pub const GUIDE_URL: &str = "https://github.com/metask-ai/metacodes/blob/main/doc/LOCAL_CONFIG.md";
pub const SUGGESTION_WAIT: Duration = Duration::from_millis(250);
pub const RECOVERED_ENV: &str = "METACODES_RECOVERED_STATE";
pub const SESSIONS_ROOT_ENV: &str = "METACODES_TUI_SESSIONS_ROOT";
pub const SANDBOX_UNUSED_ENV: &str = "METACODES_TUI_SANDBOX_UNUSED";
pub const SANDBOX_UNUSED: &str = "Sandbox is on in your settings, but this interface does not use it: commands run without a sandbox. Only metacodes -p uses it, on macOS and Linux.";

pub fn normalize_recovered(text: &str) -> Option<String> {
    (!text.trim().is_empty()).then(|| text.to_string())
}

pub fn take_recovered_from_process() -> Option<String> {
    let handed = std::env::var(RECOVERED_ENV).ok();
    unsafe { std::env::remove_var(RECOVERED_ENV) };
    handed.as_deref().and_then(normalize_recovered)
}

pub fn take_sessions_root_from_process() -> Option<String> {
    let handed = std::env::var(SESSIONS_ROOT_ENV).ok();
    unsafe { std::env::remove_var(SESSIONS_ROOT_ENV) };
    handed.filter(|root| !root.is_empty())
}

pub fn take_sandbox_unused_from_process() -> bool {
    let handed = std::env::var(SANDBOX_UNUSED_ENV).ok();
    unsafe { std::env::remove_var(SANDBOX_UNUSED_ENV) };
    handed.as_deref() == Some("1")
}

pub fn push_recovered_notice(state: &mut UiState, text: &str) {
    state.transcript.push(CellKind::Notice, text);
}

pub fn ignored_config_notices(state_root: &Path) -> Vec<String> {
    let path = state_root.join("config.json");
    let Some(root) = std::fs::read_to_string(&path)
        .ok()
        .and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok())
    else {
        return Vec::new();
    };
    let Some(keys) = root.as_object() else {
        return Vec::new();
    };
    let mut notices = Vec::new();
    if keys.contains_key("permission_mode") {
        notices.push(format!(
            "{}: permission_mode is ignored; set the start mode with --permission or permissions.defaultMode in .claude/settings.json",
            path.display()
        ));
    }
    if let Some(theme) = keys.get("theme") {
        let why = match theme.as_str() {
            Some("mono" | "monochrome") => {
                "to turn the colors off, start with --no-theme or set NO_COLOR=1"
            }
            _ => "the colors follow the terminal background",
        };
        notices.push(format!("{}: theme is ignored; {why}", path.display()));
    }
    notices
}

pub fn model_line(model: &str, origin: Option<&str>, bound: bool) -> String {
    if !bound {
        return NOT_SET_LINE.to_string();
    }
    match origin {
        Some(label) => format!("{model} · {label}"),
        None => model.to_string(),
    }
}

pub fn first_start_notice(state_root: Option<&Path>) -> String {
    let mut out = String::from("To start: /login signs in to Metask");
    if let Some(root) = state_root {
        out.push_str(&format!(
            ", or put your own provider key in {} and restart",
            root.join(".env").display()
        ));
    }
    out.push_str(&format!(".\nHow to: {GUIDE_URL}"));
    out
}

pub fn suggested_file(git_out: &str) -> Option<&str> {
    let file = git_out.lines().map(str::trim).find(|l| !l.is_empty())?;
    (!file.chars().any(char::is_control)).then_some(file)
}

pub struct SuggestionGit {
    rx: Option<mpsc::Receiver<String>>,
    started: std::time::Instant,
    git: Option<RunningGit>,
}

impl SuggestionGit {
    pub fn start(cwd: &Path) -> Self {
        let mut command = Command::new("git");
        command
            .args([
                "-c",
                "core.quotePath=false",
                "log",
                "-1",
                "--name-only",
                "--pretty=format:",
            ])
            .current_dir(cwd)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        #[cfg(unix)]
        std::os::unix::process::CommandExt::process_group(&mut command, 0);
        let Ok(mut process) = command.spawn() else {
            return Self::off();
        };
        let stdout = process.stdout.take();
        let git = RunningGit::own(process);
        let (tx, rx) = mpsc::channel();
        if let Some(mut stdout) = stdout {
            std::thread::spawn(move || {
                let mut out = String::new();
                if std::io::Read::read_to_string(&mut stdout, &mut out).is_ok() {
                    let _ = tx.send(out);
                }
            });
        }
        Self {
            rx: Some(rx),
            started: std::time::Instant::now(),
            git: Some(git),
        }
    }

    pub fn off() -> Self {
        Self {
            rx: None,
            started: std::time::Instant::now(),
            git: None,
        }
    }

    pub fn take(&mut self, wait: Duration) -> Option<String> {
        let rx = self.rx.take()?;
        let deadline = self.started + wait;
        let out = rx
            .recv_timeout(deadline.saturating_duration_since(std::time::Instant::now()))
            .ok()?;
        let status = self.git.as_mut()?.exited_by(deadline)?;
        self.git = None;
        status.success().then_some(out)
    }
}

#[cfg(unix)]
static RUNNING_GIT_GROUP: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(0);

pub fn stop_running_git() {
    #[cfg(unix)]
    {
        let group = RUNNING_GIT_GROUP.swap(0, std::sync::atomic::Ordering::SeqCst);
        if group > 0 {
            unsafe {
                libc::killpg(group, libc::SIGKILL);
            }
        }
    }
}

struct RunningGit {
    process: std::process::Child,
    reaped: bool,
    #[cfg(windows)]
    job: Option<windows_job::Job>,
}

impl RunningGit {
    fn own(process: std::process::Child) -> Self {
        #[cfg(unix)]
        if let Ok(group) = i32::try_from(process.id()) {
            RUNNING_GIT_GROUP.store(group, std::sync::atomic::Ordering::SeqCst);
        }
        Self {
            #[cfg(windows)]
            job: windows_job::Job::holding(&process),
            process,
            reaped: false,
        }
    }

    fn exited_by(&mut self, deadline: std::time::Instant) -> Option<std::process::ExitStatus> {
        loop {
            match self.leader_exited() {
                Some(true) => {
                    self.stop_group();
                    let status = self.process.wait().ok()?;
                    self.reaped = true;
                    return Some(status);
                }
                Some(false) if std::time::Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                _ => return None,
            }
        }
    }

    #[cfg(unix)]
    fn leader_exited(&self) -> Option<bool> {
        let pid = libc::id_t::try_from(self.process.id()).ok()?;
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let found = unsafe {
            libc::waitid(
                libc::P_PID,
                pid,
                &mut info,
                libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
            )
        };
        (found == 0).then(|| unsafe { info.si_pid() } != 0)
    }

    #[cfg(not(unix))]
    fn leader_exited(&mut self) -> Option<bool> {
        self.process.try_wait().ok().map(|status| status.is_some())
    }

    fn stop_group(&mut self) {
        #[cfg(unix)]
        if let Ok(group) = i32::try_from(self.process.id()) {
            let _ = RUNNING_GIT_GROUP.compare_exchange(
                group,
                0,
                std::sync::atomic::Ordering::SeqCst,
                std::sync::atomic::Ordering::SeqCst,
            );
            unsafe {
                libc::killpg(group, libc::SIGKILL);
            }
        }
        #[cfg(windows)]
        if let Some(job) = self.job.take() {
            job.terminate();
        }
    }
}

impl Drop for RunningGit {
    fn drop(&mut self) {
        if self.reaped {
            return;
        }
        self.stop_group();
        let _ = self.process.kill();
        let _ = self.process.wait();
    }
}

#[cfg(windows)]
mod windows_job {
    use std::os::windows::io::AsRawHandle;

    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::Foundation::HANDLE;
    use windows_sys::Win32::System::JobObjects::AssignProcessToJobObject;
    use windows_sys::Win32::System::JobObjects::CreateJobObjectW;
    use windows_sys::Win32::System::JobObjects::JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    use windows_sys::Win32::System::JobObjects::JOBOBJECT_EXTENDED_LIMIT_INFORMATION;
    use windows_sys::Win32::System::JobObjects::JobObjectExtendedLimitInformation;
    use windows_sys::Win32::System::JobObjects::SetInformationJobObject;
    use windows_sys::Win32::System::JobObjects::TerminateJobObject;

    pub struct Job(HANDLE);

    impl Job {
        pub fn holding(process: &std::process::Child) -> Option<Self> {
            let handle = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
            if handle.is_null() {
                return None;
            }
            let job = Job(handle);
            let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            let set = unsafe {
                SetInformationJobObject(
                    job.0,
                    JobObjectExtendedLimitInformation,
                    (&raw const limits).cast(),
                    std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
                )
            };
            let assigned = set != 0
                && unsafe { AssignProcessToJobObject(job.0, process.as_raw_handle()) } != 0;
            assigned.then_some(job)
        }

        pub fn terminate(self) {
            unsafe {
                TerminateJobObject(self.0, 1);
            }
        }
    }

    impl Drop for Job {
        fn drop(&mut self) {
            unsafe {
                CloseHandle(self.0);
            }
        }
    }
}

fn dim_line(text: &str) -> Logical {
    Logical::spans(
        "",
        "",
        theme::dim(),
        vec![Span::styled(text.to_string(), theme::dim())],
        Wrap::Word,
    )
}

pub fn push_first_start_notice(state: &mut UiState) {
    let text = first_start_notice(state.state_root.as_deref());
    let mut cell = Cell::lines(text.split('\n').map(dim_line).collect());
    cell.text = text;
    state.transcript.push_cell(cell);
}

pub fn push_suggestion(state: &mut UiState, git_out: &str) {
    if let Some(file) = suggested_file(git_out) {
        state.transcript.push(CellKind::Suggestion, file);
    }
}

pub fn starts_unconfigured(state: &UiState) -> bool {
    state.info.first_start
        || (state.info.unbound.is_none() && state.info.model_line == NOT_SET_LINE)
}
