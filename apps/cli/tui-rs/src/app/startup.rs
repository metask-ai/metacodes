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
    if let Some("mono" | "monochrome") = keys.get("theme").and_then(serde_json::Value::as_str) {
        notices.push(format!(
            "{}: theme is ignored; to turn the colors off, start with --no-theme or set NO_COLOR=1",
            path.display()
        ));
    }
    notices
}

const KNOWN_BUNDLED_MODELS_REVISIONS: &[&[u8]] = &[
    include_bytes!("../../../../../packages/ai/src/api/model_context_revisions/2c7832efa8.toml"),
    include_bytes!("../../../../../packages/ai/src/api/model_context_revisions/0bbe106089.toml"),
    include_bytes!("../../../../../packages/ai/src/api/model_context_revisions/95f3a8dac3.toml"),
];

pub const MODELS_TOML_NOTICE_MARKER: &str = ".metacodes-models-toml-notice-seen";
pub const METASK_BASE_URL_NOTICE_MARKER: &str = ".metacodes-metask-base-url-notice-seen";

const MODELS_TOML_MAX_BYTES: usize = 4 * 1024 * 1024;

static MARKER_TEMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn is_known_bundled_models_bytes(bytes: &[u8]) -> bool {
    KNOWN_BUNDLED_MODELS_REVISIONS.contains(&bytes)
}

fn content_fingerprint(bytes: &[u8]) -> String {
    let mut fwd: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        fwd ^= u64::from(b);
        fwd = fwd.wrapping_mul(0x100000001b3);
    }
    let mut rev: u64 = 0xcbf29ce484222325;
    for &b in bytes.iter().rev() {
        rev ^= u64::from(b);
        rev = rev.wrapping_mul(0x100000001b3);
    }
    format!("{}:{fwd:016x}:{rev:016x}\n", bytes.len())
}

fn write_marker_atomic(state_root: &Path, name: &str, content: &[u8]) {
    use std::io::Write;
    let target = state_root.join(name);
    let seq = MARKER_TEMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let temp = state_root.join(format!("{name}.tmp.{}.{seq}", std::process::id()));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let Ok(mut file) = opts.open(&temp) else {
        return;
    };
    if file.write_all(content).is_err() {
        drop(file);
        let _ = std::fs::remove_file(&temp);
        return;
    }
    drop(file);
    if std::fs::rename(&temp, &target).is_err() {
        #[cfg(windows)]
        {
            if target.is_file() {
                let _ = std::fs::remove_file(&target);
                if std::fs::rename(&temp, &target).is_ok() {
                    return;
                }
            }
        }
        let _ = std::fs::remove_file(&temp);
    }
}

pub fn should_show_metask_api_base_url_notice(state_root: &Path) -> bool {
    if state_root.as_os_str().is_empty() {
        return true;
    }
    let marker = state_root.join(METASK_BASE_URL_NOTICE_MARKER);
    if std::fs::read(&marker).is_ok() {
        return false;
    }
    write_marker_atomic(state_root, METASK_BASE_URL_NOTICE_MARKER, b"1\n");
    true
}

fn models_toml_has_explicit_extends(bytes: &[u8]) -> bool {
    let text = String::from_utf8_lossy(bytes);
    let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
    for raw in text.split('\n') {
        let line = raw.trim_matches(|c| matches!(c, ' ' | '\t' | '\r'));
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') {
            break;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        if key.trim_matches(|c| matches!(c, ' ' | '\t')) != "extends" {
            continue;
        }
        let rest = value.trim_matches(|c| matches!(c, ' ' | '\t'));
        let Some(after_open) = rest.strip_prefix('"') else {
            return false;
        };
        let Some((inner, trailing)) = after_open.split_once('"') else {
            return false;
        };
        let trailing = trailing.trim_matches(|c| matches!(c, ' ' | '\t'));
        if !trailing.is_empty() && !trailing.starts_with('#') {
            return false;
        }
        return matches!(inner, "builtin" | "none");
    }
    false
}

pub fn models_toml_legacy_notice(state_root: &Path) -> Option<String> {
    let path = state_root.join("models.toml");
    let bytes = std::fs::read(&path).ok()?;
    if bytes.len() > MODELS_TOML_MAX_BYTES {
        return None;
    }
    if is_known_bundled_models_bytes(&bytes) || models_toml_has_explicit_extends(&bytes) {
        return None;
    }
    let fp = content_fingerprint(&bytes);
    let marker = state_root.join(MODELS_TOML_NOTICE_MARKER);
    if std::fs::read(&marker).is_ok_and(|seen| seen == fp.as_bytes()) {
        return None;
    }
    write_marker_atomic(state_root, MODELS_TOML_NOTICE_MARKER, fp.as_bytes());
    Some(crate::l10n::startup_models_toml_legacy(
        &path.display().to_string(),
    ))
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn models_toml_legacy_notice_tracks_stock_extends_custom_l10n_and_cross_restart_once() {
        let dir = tempfile::tempdir().expect("tempdir");
        assert!(models_toml_legacy_notice(dir.path()).is_none());
        assert!(!dir.path().join(MODELS_TOML_NOTICE_MARKER).exists());

        let current_bundled =
            include_bytes!("../../../../../packages/ai/src/api/model_context_default.toml");
        assert_eq!(
            KNOWN_BUNDLED_MODELS_REVISIONS.last().copied(),
            Some(current_bundled.as_slice())
        );
        assert!(KNOWN_BUNDLED_MODELS_REVISIONS.len() >= 3);
        for (i, a) in KNOWN_BUNDLED_MODELS_REVISIONS.iter().enumerate() {
            for b in &KNOWN_BUNDLED_MODELS_REVISIONS[i + 1..] {
                assert_ne!(a, b);
            }
            std::fs::write(dir.path().join("models.toml"), a).expect("write bundled");
            assert!(models_toml_legacy_notice(dir.path()).is_none());
            assert!(!dir.path().join(MODELS_TOML_NOTICE_MARKER).exists());
        }

        std::fs::write(
            dir.path().join("models.toml"),
            "extends = \"builtin\"\n[models]\n\"custom\" = 64000\n",
        )
        .expect("write extends");
        assert!(models_toml_legacy_notice(dir.path()).is_none());
        assert!(!dir.path().join(MODELS_TOML_NOTICE_MARKER).exists());

        std::fs::write(
            dir.path().join("models.toml"),
            "extends = \"none\"\n[models]\n\"custom\" = 64000\n",
        )
        .expect("write none");
        assert!(models_toml_legacy_notice(dir.path()).is_none());
        assert!(!dir.path().join(MODELS_TOML_NOTICE_MARKER).exists());

        std::fs::write(
            dir.path().join("models.toml"),
            b"extends = \"builtin\"\n[models]\n# \xff\xfe\n\"custom\" = 64000\n",
        )
        .expect("write invalid utf-8");
        assert!(models_toml_legacy_notice(dir.path()).is_none());

        let mut oversized = b"[models]\n".to_vec();
        oversized.resize(MODELS_TOML_MAX_BYTES + 1, b'#');
        std::fs::write(dir.path().join("models.toml"), oversized).expect("write oversized");
        assert!(models_toml_legacy_notice(dir.path()).is_none());
        assert!(!dir.path().join(MODELS_TOML_NOTICE_MARKER).exists());

        for content in [
            "[models]\n\"custom\" = 64000\n",
            "",
            "# unknown\n[models]\n",
        ] {
            std::fs::write(dir.path().join("models.toml"), content).expect("write legacy");
            let notice = models_toml_legacy_notice(dir.path()).expect("expected legacy notice");
            assert!(notice.contains("extends = \"builtin\""), "{notice}");
            assert!(models_toml_legacy_notice(dir.path()).is_none());
        }

        let zh_dir = tempfile::tempdir().expect("zh tempdir");
        std::fs::write(zh_dir.path().join("models.toml"), "[models]\n\"zh\" = 10\n")
            .expect("write zh legacy");
        let zh_notice = crate::l10n::with(crate::l10n::Lang::ZhCn, || {
            models_toml_legacy_notice(zh_dir.path()).expect("zh notice")
        });
        assert!(zh_notice.contains("旧版整表格式"), "{zh_notice}");
        assert!(zh_notice.contains("extends = \"builtin\""), "{zh_notice}");

        let blocked = tempfile::tempdir().expect("blocked tempdir");
        std::fs::write(
            blocked.path().join("models.toml"),
            "[models]\n\"blocked\" = 10\n",
        )
        .expect("write blocked");
        std::fs::create_dir(blocked.path().join(MODELS_TOML_NOTICE_MARKER)).expect("mkdir");
        std::fs::create_dir(blocked.path().join(METASK_BASE_URL_NOTICE_MARKER)).expect("mkdir");
        assert!(models_toml_legacy_notice(blocked.path()).is_some());
        assert!(should_show_metask_api_base_url_notice(blocked.path()));

        let race = tempfile::tempdir().expect("race tempdir");
        std::fs::write(race.path().join("models.toml"), "[models]\n\"race\" = 10\n")
            .expect("write race");
        let root = std::sync::Arc::new(race.path().to_path_buf());
        let handles: Vec<_> = (0..4)
            .map(|_| {
                let root = std::sync::Arc::clone(&root);
                std::thread::spawn(move || {
                    for _ in 0..8 {
                        let _ = models_toml_legacy_notice(&root);
                        let _ = should_show_metask_api_base_url_notice(&root);
                    }
                })
            })
            .collect();
        for h in handles {
            h.join().expect("thread join");
        }
        assert!(models_toml_legacy_notice(race.path()).is_none());
        assert!(!should_show_metask_api_base_url_notice(race.path()));
    }
}
