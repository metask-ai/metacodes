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

const KNOWN_BUNDLED_MODELS_REVISIONS: &[(usize, &str)] = &[
    (
        1267,
        "afe0128fd3817840859a742782933faa16bb918825dbdc64e1d2abaa74711ef2",
    ),
    (
        1308,
        "7ae4e3826f81ca0f67323ac7e325b8ff214b79563752da06c7bdf2a6edb99d76",
    ),
    (
        1231,
        "9f6dff2143731a8c13a992f5b860f8d08962b3eb2668e2dc804c742fb348d382",
    ),
];

const MODELS_TOML_LEGACY_NOTICE: &str = "models.toml uses the legacy replace-all format, so built-in context window updates do not apply. To keep only your own overrides and receive built-in updates, add `extends = \"builtin\"` above `[models]` and remove unchanged entries (or add `extends = \"none\"` to silence this notice).";

fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bit_len = (data.len() as u64) * 8;
    let mut msg = Vec::with_capacity((data.len() + 9).div_ceil(64) * 64);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.as_chunks::<64>().0 {
        let mut w = [0u32; 64];
        for (i, word) in chunk.as_chunks::<4>().0.iter().enumerate() {
            w[i] = u32::from_be_bytes(*word);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (slot, delta) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *slot = slot.wrapping_add(delta);
        }
    }
    let mut hex = String::with_capacity(64);
    for word in h {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{word:08x}");
    }
    hex
}

fn is_known_bundled_models_bytes(bytes: &[u8]) -> bool {
    if !KNOWN_BUNDLED_MODELS_REVISIONS
        .iter()
        .any(|(len, _)| *len == bytes.len())
    {
        return false;
    }
    let hex = sha256_hex(bytes);
    KNOWN_BUNDLED_MODELS_REVISIONS
        .iter()
        .any(|(len, expected)| *len == bytes.len() && *expected == hex)
}

fn models_toml_has_explicit_extends(bytes: &[u8]) -> bool {
    let Ok(text) = std::str::from_utf8(bytes) else {
        return false;
    };
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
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
    if is_known_bundled_models_bytes(&bytes) || models_toml_has_explicit_extends(&bytes) {
        return None;
    }
    Some(format!("{}: {}", path.display(), MODELS_TOML_LEGACY_NOTICE))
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
    fn models_toml_legacy_notice_tracks_stock_extends_and_custom_files() {
        let dir = tempfile::tempdir().expect("tempdir");
        assert!(models_toml_legacy_notice(dir.path()).is_none());

        let current_bundled =
            include_bytes!("../../../../../packages/ai/src/api/model_context_default.toml");
        let latest = KNOWN_BUNDLED_MODELS_REVISIONS
            .last()
            .expect("non-empty revision table");
        assert_eq!(latest.0, current_bundled.len());
        assert_eq!(latest.1, sha256_hex(current_bundled));

        std::fs::write(dir.path().join("models.toml"), current_bundled).expect("write bundled");
        assert!(models_toml_legacy_notice(dir.path()).is_none());

        std::fs::write(
            dir.path().join("models.toml"),
            "extends = \"builtin\"\n[models]\n\"custom\" = 64000\n",
        )
        .expect("write extends");
        assert!(models_toml_legacy_notice(dir.path()).is_none());

        std::fs::write(
            dir.path().join("models.toml"),
            "extends = \"none\"\n[models]\n\"custom\" = 64000\n",
        )
        .expect("write none");
        assert!(models_toml_legacy_notice(dir.path()).is_none());

        for content in [
            "[models]\n\"custom\" = 64000\n",
            "",
            "# unknown\n[models]\n",
        ] {
            std::fs::write(dir.path().join("models.toml"), content).expect("write legacy");
            let notice = models_toml_legacy_notice(dir.path()).expect("expected legacy notice");
            assert!(notice.contains("extends = \"builtin\""), "{notice}");
        }
    }
}
