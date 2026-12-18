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
pub const GUIDE_URL: &str = "https://github.com/metask-ai/metacodes/blob/main/doc/LOCAL_CONFIG.md";
pub const SUGGESTION_WAIT: Duration = Duration::from_millis(250);
pub const SUGGESTION_GIT_LIMIT: Duration = Duration::from_secs(10);
pub const RECOVERED_ENV: &str = "METACODES_RECOVERED_STATE";

pub fn take_recovered_from_process() -> Option<String> {
    let handed = std::env::var(RECOVERED_ENV).ok();
    unsafe { std::env::remove_var(RECOVERED_ENV) };
    handed.filter(|text| !text.trim().is_empty())
}

pub fn push_recovered_notice(state: &mut UiState, text: &str) {
    state.transcript.push(CellKind::Notice, text);
}

pub fn ignored_config_notice(state_root: &Path) -> Option<String> {
    let path = state_root.join("config.json");
    let text = std::fs::read_to_string(&path).ok()?;
    let root: serde_json::Value = serde_json::from_str(&text).ok()?;
    root.as_object()?.contains_key("permission_mode").then(|| {
        format!(
            "{}: permission_mode is ignored; set the start mode with --permission or permissions.defaultMode in .claude/settings.json",
            path.display()
        )
    })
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
    rx: Option<mpsc::Receiver<Option<String>>>,
    started: std::time::Instant,
}

impl SuggestionGit {
    pub fn start(cwd: &Path) -> Self {
        let (tx, rx) = mpsc::channel();
        let cwd = cwd.to_path_buf();
        std::thread::spawn(move || {
            let _ = tx.send(git_last_files(&cwd));
        });
        Self {
            rx: Some(rx),
            started: std::time::Instant::now(),
        }
    }

    pub fn off() -> Self {
        Self {
            rx: None,
            started: std::time::Instant::now(),
        }
    }

    pub fn take(&mut self, wait: Duration) -> Option<String> {
        let rx = self.rx.take()?;
        let left = wait.saturating_sub(self.started.elapsed());
        rx.recv_timeout(left).ok().flatten()
    }
}

fn git_last_files(cwd: &Path) -> Option<String> {
    let mut child = Command::new("git")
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
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let deadline = std::time::Instant::now() + SUGGESTION_GIT_LIMIT;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                if !status.success() {
                    return None;
                }
                break;
            }
            Ok(None) if std::time::Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(10));
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
    let mut out = String::new();
    std::io::Read::read_to_string(&mut child.stdout.take()?, &mut out).ok()?;
    Some(out)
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
