use std::path::Path;
use std::path::PathBuf;
use std::process::Command;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::MouseButton;
use crossterm::event::MouseEvent;
use crossterm::event::MouseEventKind;
use ratatui::buffer::Buffer;

use super::Effect;
use super::UiState;
use crate::term::clipboard::CopyNotice;
use crate::transcript::CellKind;

pub const WHEEL_LINES: usize = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Selection {
    pub anchor: (u16, u16),
    pub focus: (u16, u16),
}

impl Selection {
    pub fn ordered(&self) -> ((u16, u16), (u16, u16)) {
        let a = (self.anchor.1, self.anchor.0);
        let f = (self.focus.1, self.focus.0);
        let (start, end) = if a <= f { (a, f) } else { (f, a) };
        ((start.1, start.0), (end.1, end.0))
    }

    pub fn contains(&self, col: u16, row: u16) -> bool {
        let ((sc, sr), (ec, er)) = self.ordered();
        if row < sr || row > er {
            return false;
        }
        let from = if row == sr { sc } else { 0 };
        let to = if row == er { ec } else { u16::MAX };
        col >= from && col <= to
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SelectionState {
    Dragging(Selection),
    Kept(Selection),
}

impl SelectionState {
    pub fn selection(&self) -> &Selection {
        match self {
            Self::Dragging(sel) | Self::Kept(sel) => sel,
        }
    }

    pub fn is_dragging(&self) -> bool {
        matches!(self, Self::Dragging(_))
    }

    pub fn is_kept(&self) -> bool {
        matches!(self, Self::Kept(_))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EditTarget {
    Draft,
    Note,
    Memory(PathBuf),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EditOutcome {
    Text(String),
    NoEditor,
    Failed,
    Status(i32),
}

fn wheel_hits_model_picker(state: &UiState, row: u16) -> bool {
    if state.dialog.is_some()
        || state.help_dialog.is_some()
        || state.login_dialog.is_some()
        || state.metask_kept.is_some()
    {
        return false;
    }
    let picker_open = if let Some(dialog) = &state.metask_dialog {
        dialog.stage == super::metask::Stage::ChooseModel
    } else if state.skills_dialog.is_some()
        || state.resume_picker.is_some()
        || state.teamwork.as_ref().is_some_and(|p| p.shows_dialog())
    {
        false
    } else {
        state.picker.is_some()
    };
    if !picker_open {
        return false;
    }
    let dialog = crate::view::layout(state).dialog;
    row >= dialog.y && row < dialog.y.saturating_add(dialog.height)
}

fn wheel_hits_resume_picker(state: &UiState, row: u16) -> bool {
    if state.resume_picker.is_none()
        || state.dialog.is_some()
        || state.help_dialog.is_some()
        || state.login_dialog.is_some()
        || state.metask_kept.is_some()
        || state.metask_dialog.is_some()
        || state.skills_dialog.is_some()
    {
        return false;
    }
    let dialog = crate::view::layout(state).dialog;
    row >= dialog.y && row < dialog.y.saturating_add(dialog.height)
}

pub fn mouse(state: &mut UiState, ev: MouseEvent) -> Vec<Effect> {
    if !state.mouse {
        return Vec::new();
    }
    let width = state.width;
    let body = state.transcript_height();
    let at = (ev.column, ev.row);
    if matches!(
        ev.kind,
        MouseEventKind::ScrollUp | MouseEventKind::ScrollDown
    ) && state.viewer.is_some()
    {
        let lines = match ev.kind {
            MouseEventKind::ScrollUp => -(WHEEL_LINES as isize),
            _ => WHEEL_LINES as isize,
        };
        let cleared = state.clear_kept_selection();
        let step = match &mut state.viewer {
            Some(viewer) => viewer.scroll_by(lines, width, state.height),
            None => super::viewer::Step::None,
        };
        return match step {
            super::viewer::Step::Redraw => vec![Effect::Redraw],
            _ if cleared => vec![Effect::Redraw],
            _ => Vec::new(),
        };
    }
    if matches!(
        ev.kind,
        MouseEventKind::ScrollUp | MouseEventKind::ScrollDown
    ) && wheel_hits_model_picker(state, ev.row)
    {
        let down = ev.kind == MouseEventKind::ScrollDown;
        state.clear_kept_selection();
        let picker = match &mut state.metask_dialog {
            Some(dialog) => Some(&mut dialog.picker),
            None => state.picker.as_mut(),
        };
        if let Some(picker) = picker {
            picker.wheel(down);
        }
        return vec![Effect::Redraw];
    }
    if matches!(
        ev.kind,
        MouseEventKind::ScrollUp | MouseEventKind::ScrollDown
    ) && wheel_hits_resume_picker(state, ev.row)
    {
        let code = if ev.kind == MouseEventKind::ScrollDown {
            KeyCode::Down
        } else {
            KeyCode::Up
        };
        let cleared = state.clear_kept_selection();
        let fx = super::sessions::key(state, KeyEvent::from(code));
        if fx.is_empty() && cleared {
            return vec![Effect::Redraw];
        }
        return fx;
    }
    if matches!(
        ev.kind,
        MouseEventKind::ScrollUp | MouseEventKind::ScrollDown
    ) && (state.dialog.is_some()
        || state.help_dialog.is_some()
        || state.login_dialog.is_some()
        || state.metask_kept.is_some()
        || state
            .metask_dialog
            .as_ref()
            .is_some_and(|d| d.stage != super::metask::Stage::ChooseModel)
        || state.skills_dialog.is_some()
        || state.resume_picker.is_some()
        || state.switcher.view != super::agents::AgentView::Closed)
    {
        return Vec::new();
    }
    match ev.kind {
        MouseEventKind::ScrollUp => {
            state.clear_kept_selection();
            state.transcript.scroll_up_by(width, body, WHEEL_LINES);
            vec![Effect::Redraw]
        }
        MouseEventKind::ScrollDown => {
            state.clear_kept_selection();
            state.transcript.scroll_down_by(width, body, WHEEL_LINES);
            vec![Effect::Redraw]
        }
        MouseEventKind::Down(MouseButton::Left) => {
            state.selection = Some(SelectionState::Dragging(Selection {
                anchor: at,
                focus: at,
            }));
            vec![Effect::Redraw]
        }
        MouseEventKind::Drag(MouseButton::Left) => match &mut state.selection {
            Some(SelectionState::Dragging(sel)) => {
                sel.focus = at;
                vec![Effect::Redraw]
            }
            _ => Vec::new(),
        },
        MouseEventKind::Down(MouseButton::Right)
            if state.right_click_pastes && !state.is_dragging_selection() =>
        {
            vec![Effect::PasteClipboard]
        }
        MouseEventKind::Up(MouseButton::Left) => {
            let Some(SelectionState::Dragging(mut sel)) = state.selection else {
                return Vec::new();
            };
            sel.focus = at;
            if sel.anchor == sel.focus {
                state.selection = None;
                return vec![Effect::Redraw];
            }
            state.selection = Some(SelectionState::Kept(sel));
            vec![Effect::CopySelection(sel), Effect::Redraw]
        }
        _ => Vec::new(),
    }
}

pub fn copied(state: &mut UiState, notice: Option<CopyNotice>) -> Vec<Effect> {
    state.copied = notice;
    vec![Effect::Redraw]
}

pub fn edited(state: &mut UiState, target: EditTarget, outcome: EditOutcome) -> Vec<Effect> {
    state.clear_kept_selection();
    let ran = !matches!(outcome, EditOutcome::NoEditor);
    let kept = if matches!(target, EditTarget::Note) {
        "note"
    } else {
        "draft"
    };
    match (target, outcome) {
        (EditTarget::Draft, EditOutcome::Text(text)) => {
            state.history_browsing = false;
            state.composer.set_text(&text);
        }
        (EditTarget::Note, EditOutcome::Text(text)) => {
            if let Some(dialog) = &mut state.dialog {
                dialog.set_note(&text);
            }
        }
        (EditTarget::Memory(path), EditOutcome::Text(_) | EditOutcome::Status(0)) => {
            state.transcript.push(
                CellKind::ResultDim,
                &format!(
                    "edited {} (restart or /clear to reload into context)",
                    path.display()
                ),
            );
            state.transcript.scroll_to_bottom();
        }
        (EditTarget::Memory(path), EditOutcome::Status(rc)) => {
            state.push_result(&format!(
                "editor exited non-zero (rc={rc}); file is at:\n  {}",
                path.display()
            ));
        }
        (EditTarget::Memory(path), EditOutcome::NoEditor) => {
            state.push_result(&format!(
                "$VISUAL/$EDITOR not set. File is at:\n  {}",
                path.display()
            ));
        }
        (EditTarget::Draft | EditTarget::Note, EditOutcome::NoEditor) => {
            state.push_result("$VISUAL/$EDITOR not set; set one to edit with Ctrl+G");
        }
        (EditTarget::Draft | EditTarget::Note, EditOutcome::Status(rc)) => {
            state.push_result(&format!("editor exited non-zero (rc={rc}); {kept} kept"));
        }
        (EditTarget::Draft | EditTarget::Note, EditOutcome::Failed) => {
            state.push_result(&format!("could not run the editor; {kept} kept"));
        }
        (_, _) => {}
    }
    if ran {
        vec![Effect::ClearAndRedraw]
    } else {
        vec![Effect::Redraw]
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Joint {
    Wrap { row: u16, skip: u16, gap: String },
    Tab { row: u16, col: u16, width: u16 },
}

impl Joint {
    pub fn row(&self) -> u16 {
        match self {
            Joint::Wrap { row, .. } | Joint::Tab { row, .. } => *row,
        }
    }
}

pub fn selected_text(buffer: &Buffer, sel: &Selection, joints: &[Joint]) -> String {
    use ratatui::buffer::CellWidth;
    let area = buffer.area;
    let ((sc, sr), (ec, er)) = sel.ordered();
    let mut out = String::new();
    for row in sr..=er.min(area.bottom().saturating_sub(1)) {
        let wrap = joints
            .iter()
            .find_map(|j| match j {
                Joint::Wrap { row: r, skip, gap } if *r == row => Some((*skip, gap.as_str())),
                _ => None,
            })
            .filter(|_| row > sr);
        let tabs: Vec<(u16, u16)> = joints
            .iter()
            .filter_map(|j| match j {
                Joint::Tab { row: r, col, width } if *r == row => Some((*col, *width)),
                _ => None,
            })
            .collect();
        let from = match (row == sr, wrap) {
            (true, _) => sc,
            (false, Some((skip, _))) => skip,
            (false, None) => 0,
        };
        let to = if row == er {
            ec.min(area.right().saturating_sub(1))
        } else {
            area.right().saturating_sub(1)
        };
        let mut line = String::new();
        let mut col = 0u16;
        while col < area.right() {
            if let Some(&(start, width)) = tabs
                .iter()
                .find(|(start, width)| col >= *start && col < start.saturating_add(*width))
            {
                let end = start.saturating_add(width);
                if start <= to && end > from {
                    line.push('\t');
                }
                col = end;
                continue;
            }
            let cell = &buffer[(col, row)];
            if col >= from && col <= to {
                line.push_str(crate::term::backend::visible_symbol(cell.symbol()));
            }
            col += cell.cell_width().max(1);
        }
        if row > sr {
            match wrap {
                Some((_, gap)) => out.push_str(gap),
                None => out.push('\n'),
            }
        }
        out.push_str(line.trim_end_matches(|c: char| c.is_whitespace() && c != '\t'));
    }
    out
}

pub fn editor_command() -> Option<String> {
    editor_from(std::env::var("VISUAL").ok(), std::env::var("EDITOR").ok())
}

pub fn editor_from(visual: Option<String>, editor: Option<String>) -> Option<String> {
    visual
        .filter(|e| !e.is_empty())
        .or_else(|| editor.filter(|e| !e.is_empty()))
}

pub fn shell_quote_single(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

const BUFFER_DIR_PREFIX: &str = "metacodes-edit-buffer-";
const BUFFER_FILE: &str = "buffer.txt";
const BUFFER_DIR_ATTEMPTS: u32 = 64;

fn private_buffer_dir() -> std::io::Result<PathBuf> {
    let base = std::env::temp_dir();
    let pid = std::process::id();
    let mut taken = std::io::Error::from(std::io::ErrorKind::AlreadyExists);
    for attempt in 0..BUFFER_DIR_ATTEMPTS {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos())
            .unwrap_or(0);
        let dir = base.join(format!("{BUFFER_DIR_PREFIX}{pid}-{nanos:08x}-{attempt}"));
        match make_private_dir(&dir) {
            Ok(()) => return Ok(dir),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => taken = e,
            Err(e) => return Err(e),
        }
    }
    Err(taken)
}

#[cfg(unix)]
fn make_private_dir(dir: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;
    std::fs::DirBuilder::new().mode(0o700).create(dir)
}

#[cfg(not(unix))]
fn make_private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::DirBuilder::new().create(dir)
}

#[cfg(unix)]
fn status_code(status: std::process::ExitStatus) -> i32 {
    use std::os::unix::process::ExitStatusExt;
    status
        .code()
        .or_else(|| status.signal().map(|signal| 128 + signal))
        .unwrap_or(-1)
}

#[cfg(not(unix))]
fn status_code(status: std::process::ExitStatus) -> i32 {
    status.code().unwrap_or(-1)
}

pub fn url_opener(browser: Option<std::ffi::OsString>) -> std::ffi::OsString {
    match browser.filter(|b| !b.is_empty()) {
        Some(browser) => browser,
        None if cfg!(target_os = "macos") => "open".into(),
        None => "xdg-open".into(),
    }
}

#[cfg(not(windows))]
fn url_command(browser: Option<std::ffi::OsString>, url: &str) -> Option<Command> {
    let mut command = Command::new("/usr/bin/env");
    command.arg(url_opener(browser)).arg(url);
    Some(command)
}

pub fn web_url(url: &str) -> bool {
    let lower = url.to_ascii_lowercase();
    (lower.starts_with("https://") || lower.starts_with("http://"))
        && !url.chars().any(|c| c.is_control() || c == ' ' || c == '"')
}

#[cfg(windows)]
fn url_command(browser: Option<std::ffi::OsString>, url: &str) -> Option<Command> {
    if !web_url(url) {
        return None;
    }
    match browser.filter(|b| !b.is_empty()) {
        Some(browser) => {
            let mut command = Command::new(browser);
            command.arg(url);
            Some(command)
        }
        None => {
            let mut command = Command::new("rundll32.exe");
            command.arg("url.dll,FileProtocolHandler").arg(url);
            Some(command)
        }
    }
}

pub fn open_url(url: &str) {
    let Some(mut command) = url_command(std::env::var_os("BROWSER"), url) else {
        return;
    };
    let spawned = command
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn();
    if let Ok(mut child) = spawned {
        std::thread::spawn(move || child.wait());
    }
}

#[cfg(not(windows))]
const SHELLS: [&str; 2] = ["/bin/sh", "sh"];

#[cfg(not(windows))]
fn shell(command: &str) -> Option<std::process::ExitStatus> {
    shell_from(&SHELLS, command)
}

#[cfg(not(windows))]
fn shell_from(shells: &[&str], command: &str) -> Option<std::process::ExitStatus> {
    for sh in shells {
        match Command::new(sh).arg("-c").arg(command).status() {
            Ok(status) => return Some(status),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(_) => return None,
        }
    }
    None
}

#[cfg(windows)]
fn run_editor_process(editor: &str, path: &Path) -> Option<std::process::ExitStatus> {
    use std::os::windows::process::CommandExt;
    match windows_editor_command(editor, Path::new(editor).is_file()) {
        WindowsEditorCommand::Program => Command::new(editor).arg(path).status().ok(),
        WindowsEditorCommand::CmdLine(line) => Command::new("cmd.exe")
            .env(EDIT_PATH_ENV, path)
            .raw_arg(cmd_arguments(&line))
            .status()
            .ok(),
    }
}

#[cfg(not(windows))]
fn run_editor_process(editor: &str, path: &Path) -> Option<std::process::ExitStatus> {
    shell(&format!(
        "{editor} {}",
        shell_quote_single(&path.display().to_string())
    ))
}

#[cfg(any(windows, test))]
#[derive(Debug, PartialEq, Eq)]
enum WindowsEditorCommand {
    Program,
    CmdLine(String),
}

#[cfg(any(windows, test))]
const EDIT_PATH_ENV: &str = "METACODES_EDIT_PATH";

#[cfg(any(windows, test))]
fn windows_editor_command(editor: &str, editor_is_file: bool) -> WindowsEditorCommand {
    if editor_is_file {
        WindowsEditorCommand::Program
    } else {
        WindowsEditorCommand::CmdLine(format!("{editor} \"%{EDIT_PATH_ENV}%\""))
    }
}

#[cfg(any(windows, test))]
fn cmd_arguments(line: &str) -> String {
    format!("/D /V:OFF /S /C \"{line}\"")
}

fn finish_edited_text(raw: &str) -> String {
    let mut text = raw.replace("\r\n", "\n").replace('\r', "\n");
    if text.ends_with('\n') {
        text.pop();
    }
    text
}

pub fn run_editor(target: &EditTarget, text: &str) -> EditOutcome {
    let Some(editor) = editor_command() else {
        return EditOutcome::NoEditor;
    };
    match target {
        EditTarget::Memory(path) => edit_file(&editor, path),
        EditTarget::Draft | EditTarget::Note => edit_buffer(&editor, text),
    }
}

fn edit_file(editor: &str, path: &Path) -> EditOutcome {
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let _ = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path);
    match run_editor_process(editor, path) {
        Some(status) => EditOutcome::Status(status_code(status)),
        None => EditOutcome::Failed,
    }
}

fn edit_buffer(editor: &str, text: &str) -> EditOutcome {
    let Ok(dir) = private_buffer_dir() else {
        return EditOutcome::Failed;
    };
    let outcome = edit_in(editor, &dir.join(BUFFER_FILE), text);
    let _ = std::fs::remove_dir_all(&dir);
    outcome
}

fn edit_in(editor: &str, path: &Path, text: &str) -> EditOutcome {
    if write_private(path, text).is_err() {
        return EditOutcome::Failed;
    }
    let status = run_editor_process(editor, path);
    let read = std::fs::read(path);
    let Some(status) = status else {
        return EditOutcome::Failed;
    };
    if !status.success() {
        return EditOutcome::Status(status_code(status));
    }
    match read {
        Ok(bytes) => EditOutcome::Text(finish_edited_text(&String::from_utf8_lossy(&bytes))),
        Err(_) => EditOutcome::Failed,
    }
}

#[cfg(unix)]
fn write_private(path: &Path, text: &str) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    file.write_all(text.as_bytes())
}

#[cfg(not(unix))]
fn write_private(path: &Path, text: &str) -> std::io::Result<()> {
    use std::io::Write;
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)?;
    file.write_all(text.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::WindowsEditorCommand;
    use super::cmd_arguments;
    use super::finish_edited_text;
    use super::windows_editor_command;

    #[cfg(not(windows))]
    #[test]
    fn a_missing_bin_sh_falls_back_to_sh_on_the_path() {
        let status = super::shell_from(&["/no/such/dir/sh", "sh"], "exit 7").unwrap();
        assert_eq!(status.code(), Some(7));
    }

    #[cfg(not(windows))]
    #[test]
    fn no_shell_at_all_is_a_failure_not_a_panic() {
        assert!(super::shell_from(&["/no/such/dir/sh"], "exit 0").is_none());
        assert!(super::shell_from(&[], "exit 0").is_none());
    }

    #[test]
    fn the_cmd_line_runs_with_delayed_expansion_off() {
        assert_eq!(
            cmd_arguments(r#"code "%METACODES_EDIT_PATH%""#),
            r#"/D /V:OFF /S /C "code "%METACODES_EDIT_PATH%"""#
        );
    }

    #[test]
    fn a_crlf_save_reads_back_with_unix_line_breaks() {
        assert_eq!(finish_edited_text("a\r\nb\r\n"), "a\nb");
    }

    #[test]
    fn a_bare_carriage_return_is_a_line_break_too() {
        assert_eq!(finish_edited_text("a\rb\r"), "a\nb");
    }

    #[test]
    fn a_cr_before_an_lf_is_one_break_not_two() {
        assert_eq!(finish_edited_text("a\r\nb"), "a\nb");
        assert_eq!(finish_edited_text("a\r\r\nb"), "a\n\nb");
    }

    #[test]
    fn only_one_trailing_break_is_dropped() {
        assert_eq!(finish_edited_text("a\n\n"), "a\n");
        assert_eq!(finish_edited_text("a\r\n\r\n"), "a\n");
    }

    #[test]
    fn text_without_a_trailing_break_is_kept() {
        assert_eq!(finish_edited_text("a"), "a");
        assert_eq!(finish_edited_text(""), "");
    }

    #[test]
    fn an_editor_that_is_a_file_is_started_without_cmd() {
        assert_eq!(
            windows_editor_command(r"C:\Program Files\Ed\ed.exe", true),
            WindowsEditorCommand::Program
        );
    }

    #[test]
    fn a_command_line_editor_gets_the_path_from_the_environment() {
        assert_eq!(
            windows_editor_command("code --wait", false),
            WindowsEditorCommand::CmdLine(r#"code --wait "%METACODES_EDIT_PATH%""#.into())
        );
        assert_eq!(
            windows_editor_command(r#""C:\Program Files\Ed\ed.exe" --wait"#, false),
            WindowsEditorCommand::CmdLine(
                r#""C:\Program Files\Ed\ed.exe" --wait "%METACODES_EDIT_PATH%""#.into()
            )
        );
    }
}
