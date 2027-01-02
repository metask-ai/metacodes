use std::time::SystemTime;
use std::time::UNIX_EPOCH;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use serde::Deserialize;

use super::Effect;
use super::UiState;
use super::calls::Ask;
use super::load_failure;
use super::load_failure::FailedStart;
use super::load_failure::Failure;
use super::load_failure::Problem;
use super::load_failure::Start;
use super::model_picker::Key;
use super::model_picker::key_from_event;
use crate::kernel::OpenTarget;
use crate::kernel::SessionListQuery;
use crate::kernel::event::SavedMessage;
use crate::transcript::CellKind;

fn default_in_current_folder() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct SessionEntry {
    pub session_id: String,
    #[serde(default)]
    pub display_label: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub title_guess: String,
    #[serde(default)]
    pub custom_title: String,
    #[serde(default)]
    pub auto_title: String,
    #[serde(default)]
    pub title_source: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub message_count: u64,
    #[serde(default)]
    pub byte_size: u64,
    #[serde(default)]
    pub created_at_ms: i64,
    #[serde(default)]
    pub last_modified_ns: i128,
    #[serde(default)]
    pub archived: bool,
    #[serde(default)]
    pub format_version: u32,
    #[serde(default)]
    pub writer_product: String,
    #[serde(default)]
    pub creator_product: String,
    #[serde(default)]
    pub folder: Option<String>,
    #[serde(default)]
    pub folder_source: String,
    #[serde(default = "default_in_current_folder")]
    pub in_current_folder: bool,
    #[serde(default)]
    pub diverged: bool,
}

impl Default for SessionEntry {
    fn default() -> Self {
        Self {
            session_id: String::new(),
            display_label: String::new(),
            title: String::new(),
            title_guess: String::new(),
            custom_title: String::new(),
            auto_title: String::new(),
            title_source: String::new(),
            model: String::new(),
            message_count: 0,
            byte_size: 0,
            created_at_ms: 0,
            last_modified_ns: 0,
            archived: false,
            format_version: 0,
            writer_product: String::new(),
            creator_product: String::new(),
            folder: None,
            folder_source: String::new(),
            in_current_folder: true,
            diverged: false,
        }
    }
}

fn is_metawork_workspace_path(path: &str) -> bool {
    let normalized = path.replace('\\', "/");
    let parts: Vec<&str> = normalized
        .trim_end_matches('/')
        .split('/')
        .filter(|s| !s.is_empty())
        .collect();
    if parts.len() < 4 {
        return false;
    }
    let n = parts.len();
    parts[n - 4].eq_ignore_ascii_case("metawork")
        && parts[n - 3].eq_ignore_ascii_case("data")
        && parts[n - 2].eq_ignore_ascii_case("workspaces")
        && !parts[n - 1].is_empty()
}

pub fn is_metawork_automatic(entry: &SessionEntry) -> bool {
    entry.folder_source == "metawork_automatic"
        || entry
            .folder
            .as_deref()
            .is_some_and(is_metawork_workspace_path)
}

pub fn compact_folder_path(path: &str) -> String {
    let clean = crate::term::title::sanitize(path);
    if let Some(home) = crate::kernel::home_dir() {
        let home_str = home.display().to_string();
        let home_trim = home_str.trim_end_matches(['/', '\\']);
        if !home_trim.is_empty() {
            if clean == home_trim {
                return "~".to_string();
            }
            if let Some(rest) = clean.strip_prefix(home_trim)
                && (rest.starts_with('/') || rest.starts_with('\\'))
            {
                return format!("~{rest}");
            }
        }
    }
    clean
}

pub fn folder_display_label(entry: &SessionEntry) -> String {
    if is_metawork_automatic(entry) {
        return crate::l10n::resume_folder_metawork_auto().to_string();
    }
    match entry.folder.as_deref().filter(|p| !p.is_empty()) {
        Some(path) => compact_folder_path(path),
        None => crate::l10n::resume_folder_unknown().to_string(),
    }
}

impl SessionEntry {
    pub fn effective_source(&self) -> String {
        let raw = if !self.creator_product.is_empty() {
            self.creator_product.as_str()
        } else {
            self.writer_product.as_str()
        };
        if raw == "metawork" {
            "metawork".to_string()
        } else if raw.is_empty() || raw == "metacodes" || raw == "metacodes-agentcore" {
            "metacodes".to_string()
        } else {
            crate::term::title::sanitize(raw)
        }
    }

    pub fn shown_source(&self) -> String {
        super::share_text::app_name(&self.effective_source()).unwrap_or_default()
    }

    pub fn untitled(&self) -> bool {
        self.custom_title.trim().is_empty() && self.auto_title.trim().is_empty()
    }

    pub fn is_read_only_future(&self) -> bool {
        self.format_version > 1
    }
}

#[derive(Debug, Clone, Deserialize)]
struct SessionList {
    #[serde(default)]
    sessions: Vec<SessionEntry>,
}

#[derive(Debug, Clone, Deserialize)]
struct RenameResponse {
    #[serde(default)]
    session_id: String,
    #[serde(default)]
    title: String,
}

pub const LINE_LIST_MAX: usize = 50;
pub const MAX_CUSTOM_TITLE_BYTES: usize = 256;
pub const EMPTY: &str = "No previous sessions in this project.";
pub const NO_MATCH: &str = "no session matches the filter";
pub const NO_TITLE: &str = "(untitled session)";
pub const DISMISSED: &str = "Resume picker dismissed";
pub const NEW_SESSION: &str = "Started a new session.";
pub const NO_LIST: &str = "no session list";
const UNLISTED: &str = "Could not list saved sessions: ";
pub const LINE_MODE_HINT: &str =
    "Run `metacodes --resume \"<title>\"` to resume, or open an interactive terminal to search.";

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum SourceTab {
    #[default]
    All,
    Metacodes,
    Metawork,
}

impl SourceTab {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::Metacodes => "metacodes",
            Self::Metawork => "metawork",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::All => crate::l10n::resume_tab_all(),
            Self::Metacodes => "metacodes",
            Self::Metawork => "metawork",
        }
    }

    pub fn next(self) -> Self {
        match self {
            Self::All => Self::Metacodes,
            Self::Metacodes => Self::Metawork,
            Self::Metawork => Self::All,
        }
    }

    pub fn prev(self) -> Self {
        match self {
            Self::All => Self::Metawork,
            Self::Metacodes => Self::All,
            Self::Metawork => Self::Metacodes,
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum SortOrder {
    #[default]
    Updated,
    Created,
}

impl SortOrder {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Updated => "updated_desc",
            Self::Created => "created_desc",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Updated => crate::l10n::resume_sort_updated(),
            Self::Created => crate::l10n::resume_sort_created(),
        }
    }

    pub fn toggle(self) -> Self {
        match self {
            Self::Updated => Self::Created,
            Self::Created => Self::Updated,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenameDraft {
    pub session_id: String,
    pub input: String,
    pub hint: Option<String>,
    pub folder: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FolderSwitchConfirm {
    pub index: usize,
    pub folder_path: String,
    pub folder_label: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    None,
    Redraw,
    Query,
    Close,
    Cancel,
    Resume(usize),
    ConfirmFolderSwitch {
        index: usize,
        folder_path: String,
        folder_label: String,
    },
    RenameSubmit {
        session_id: String,
        custom_title: String,
        folder: Option<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Picker {
    pub sessions: Vec<SessionEntry>,
    pub query: String,
    pub source: SourceTab,
    pub sort: SortOrder,
    pub show_archived: bool,
    pub now_ns: i128,
    pub sel: usize,
    pub top: usize,
    pub renaming: Option<RenameDraft>,
    pub confirm_folder: Option<FolderSwitchConfirm>,
    pub notice: Option<String>,
    pub unlisted: Option<String>,
    pub list_seq: u64,
}

pub fn list_rows(term_rows: usize) -> usize {
    super::help::list_rows(term_rows, 11)
}

impl Picker {
    pub fn new(sessions: Vec<SessionEntry>, now_ns: i128) -> Self {
        Self::with_query(sessions, String::new(), now_ns)
    }

    pub fn with_query(sessions: Vec<SessionEntry>, query: String, now_ns: i128) -> Self {
        Self {
            sessions,
            query,
            source: SourceTab::All,
            sort: SortOrder::Updated,
            show_archived: false,
            now_ns,
            sel: 0,
            top: 0,
            renaming: None,
            confirm_folder: None,
            notice: None,
            unlisted: None,
            list_seq: 1,
        }
    }

    pub fn select(&mut self, session_id: Option<&str>) {
        if let Some(at) = self
            .sessions
            .iter()
            .position(|entry| Some(entry.session_id.as_str()) == session_id)
        {
            self.sel = at;
        }
    }

    pub fn request(&self) -> SessionListQuery {
        SessionListQuery {
            query: self.query.clone(),
            source: self.source.as_str().to_string(),
            sort: self.sort.as_str().to_string(),
            include_archived: self.show_archived,
        }
    }

    pub fn apply_sessions(&mut self, sessions: Vec<SessionEntry>, now_ns: i128) {
        self.sessions = sessions;
        self.unlisted = None;
        self.confirm_folder = None;
        self.now_ns = now_ns;
        if self.sessions.is_empty() {
            self.sel = 0;
            self.top = 0;
        } else if self.sel >= self.sessions.len() {
            self.sel = self.sessions.len() - 1;
        }
    }

    pub fn apply_all_sessions(&mut self, sessions: Vec<SessionEntry>, now_ns: i128) {
        let selected_id = self.sessions.get(self.sel).map(|e| e.session_id.clone());
        let old_offset = self.sel.saturating_sub(self.top);
        let (mut current, other): (Vec<SessionEntry>, Vec<SessionEntry>) =
            sessions.into_iter().partition(|e| e.in_current_folder);
        current.extend(other);
        self.sessions = current;
        self.unlisted = None;
        self.now_ns = now_ns;
        if self.sessions.is_empty() {
            self.sel = 0;
            self.top = 0;
            self.confirm_folder = None;
            return;
        }
        if let Some(id) = selected_id
            && let Some(pos) = self.sessions.iter().position(|e| e.session_id == id)
        {
            self.sel = pos;
            self.top = pos.saturating_sub(old_offset);
            if let Some(confirm) = &mut self.confirm_folder {
                confirm.index = pos;
            }
        } else {
            if self.sel >= self.sessions.len() {
                self.sel = self.sessions.len() - 1;
            }
            self.confirm_folder = None;
        }
    }

    pub fn key(&mut self, key: KeyEvent) -> Step {
        if self.renaming.is_some() {
            return self.rename_key(key);
        }
        if self.confirm_folder.is_some() {
            return self.confirm_folder_key(key);
        }
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        let foreign = key
            .modifiers
            .intersects(KeyModifiers::ALT | KeyModifiers::SUPER | KeyModifiers::META);
        if ctrl && !foreign && key.code == KeyCode::Char('s') {
            self.sort = self.sort.toggle();
            self.sel = 0;
            self.top = 0;
            self.notice = None;
            return Step::Query;
        }
        let Some(mapped) = key_from_event(key, true, true) else {
            return Step::None;
        };
        match mapped {
            Key::Cancel => Step::Cancel,
            Key::Escape => {
                if !self.query.is_empty() {
                    self.query.clear();
                    self.sel = 0;
                    self.top = 0;
                    self.notice = None;
                    Step::Query
                } else {
                    Step::Close
                }
            }
            Key::Up => {
                if self.sel > 0 {
                    self.sel -= 1;
                    self.notice = None;
                    Step::Redraw
                } else {
                    Step::None
                }
            }
            Key::Down => {
                if self.sel + 1 < self.sessions.len() {
                    self.sel += 1;
                    self.notice = None;
                    Step::Redraw
                } else {
                    Step::None
                }
            }
            Key::PageUp => {
                let prev = self.sel;
                self.sel = self.sel.saturating_sub(10);
                if self.sel != prev {
                    self.notice = None;
                    Step::Redraw
                } else {
                    Step::None
                }
            }
            Key::PageDown => {
                let prev = self.sel;
                if !self.sessions.is_empty() {
                    self.sel = (self.sel + 10).min(self.sessions.len() - 1);
                }
                if self.sel != prev {
                    self.notice = None;
                    Step::Redraw
                } else {
                    Step::None
                }
            }
            Key::Home => {
                if self.sel != 0 {
                    self.sel = 0;
                    self.notice = None;
                    Step::Redraw
                } else {
                    Step::None
                }
            }
            Key::End => {
                let last = self.sessions.len().saturating_sub(1);
                if self.sel != last {
                    self.sel = last;
                    self.notice = None;
                    Step::Redraw
                } else {
                    Step::None
                }
            }
            Key::CycleScope => {
                self.source = self.source.next();
                self.sel = 0;
                self.top = 0;
                self.notice = None;
                Step::Query
            }
            Key::CycleScopeBack => {
                self.source = self.source.prev();
                self.sel = 0;
                self.top = 0;
                self.notice = None;
                Step::Query
            }
            Key::Retry => {
                let Some(entry) = self.sessions.get(self.sel) else {
                    return Step::None;
                };
                if entry.is_read_only_future() {
                    self.notice = Some(format!(
                        "Session uses format v{} (read-only); upgrade metacodes before renaming.",
                        entry.format_version
                    ));
                    return Step::Redraw;
                }
                if !entry.in_current_folder {
                    let valid = entry
                        .folder
                        .as_deref()
                        .filter(|p| !p.is_empty())
                        .is_some_and(|p| std::path::Path::new(p).is_dir());
                    if !valid {
                        self.notice =
                            Some(crate::l10n::resume_rename_folder_unavailable().to_string());
                        return Step::Redraw;
                    }
                }
                let initial = crate::term::title::sanitize(if !entry.custom_title.is_empty() {
                    &entry.custom_title
                } else {
                    &entry.title
                });
                let hint = validate_rename_input(&initial);
                let folder = (!entry.in_current_folder)
                    .then(|| entry.folder.clone())
                    .flatten();
                self.renaming = Some(RenameDraft {
                    session_id: entry.session_id.clone(),
                    input: initial,
                    hint,
                    folder,
                });
                self.notice = None;
                Step::Redraw
            }
            Key::Char(c) => {
                if c.is_control() {
                    return Step::None;
                }
                self.query.push(c);
                self.sel = 0;
                self.top = 0;
                self.notice = None;
                Step::Query
            }
            Key::Backspace => {
                if self.query.pop().is_some() {
                    self.sel = 0;
                    self.top = 0;
                    self.notice = None;
                    Step::Query
                } else {
                    Step::None
                }
            }
            Key::DeleteWord => {
                if delete_word(&mut self.query) {
                    self.sel = 0;
                    self.top = 0;
                    self.notice = None;
                    Step::Query
                } else {
                    Step::None
                }
            }
            Key::ClearFilter => {
                if !self.query.is_empty() {
                    self.query.clear();
                    self.sel = 0;
                    self.top = 0;
                    self.notice = None;
                    Step::Query
                } else {
                    Step::None
                }
            }
            Key::Enter if self.unlisted.is_some() => Step::Query,
            Key::Enter => {
                let Some(entry) = self.sessions.get(self.sel) else {
                    return Step::None;
                };
                if entry.is_read_only_future() {
                    self.notice = Some(format!(
                        "Session uses format v{} (read-only); upgrade metacodes to resume.",
                        entry.format_version
                    ));
                    return Step::Redraw;
                }
                if !entry.in_current_folder {
                    let Some(path) = entry.folder.as_deref().filter(|p| !p.is_empty()) else {
                        self.notice =
                            Some(crate::l10n::resume_folder_unknown_refused().to_string());
                        return Step::Redraw;
                    };
                    let label = folder_display_label(entry);
                    if !std::path::Path::new(path).is_dir() {
                        self.notice = Some(crate::l10n::resume_folder_missing_refused(&label));
                        return Step::Redraw;
                    }
                    self.confirm_folder = Some(FolderSwitchConfirm {
                        index: self.sel,
                        folder_path: path.to_string(),
                        folder_label: label,
                    });
                    self.notice = None;
                    return Step::Redraw;
                }
                Step::Resume(self.sel)
            }
            Key::Left | Key::Right => Step::None,
        }
    }

    fn confirm_folder_key(&mut self, key: KeyEvent) -> Step {
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        let foreign = key
            .modifiers
            .intersects(KeyModifiers::ALT | KeyModifiers::SUPER | KeyModifiers::META);
        if ctrl && !foreign && key.code == KeyCode::Char('c') {
            self.confirm_folder = None;
            return Step::Cancel;
        }
        if !ctrl && !foreign {
            match key.code {
                KeyCode::Enter | KeyCode::Char('y') | KeyCode::Char('Y') => {
                    if let Some(confirm) = self.confirm_folder.take() {
                        return Step::ConfirmFolderSwitch {
                            index: confirm.index,
                            folder_path: confirm.folder_path,
                            folder_label: confirm.folder_label,
                        };
                    }
                }
                KeyCode::Esc | KeyCode::Char('n') | KeyCode::Char('N') => {
                    self.confirm_folder = None;
                    return Step::Redraw;
                }
                _ => {}
            }
        }
        Step::None
    }

    fn rename_key(&mut self, key: KeyEvent) -> Step {
        let Some(mapped) = key_from_event(key, false, false) else {
            return Step::None;
        };
        let Some(draft) = self.renaming.as_mut() else {
            return Step::None;
        };
        match mapped {
            Key::Cancel => Step::Cancel,
            Key::Escape => {
                self.renaming = None;
                self.notice = None;
                Step::Redraw
            }
            Key::Enter => {
                if let Some(err) = validate_rename_submit(&draft.input) {
                    draft.hint = Some(err);
                    return Step::Redraw;
                }
                Step::RenameSubmit {
                    session_id: draft.session_id.clone(),
                    custom_title: draft.input.clone(),
                    folder: draft.folder.clone(),
                }
            }
            Key::Char(c) => {
                draft.input.push(c);
                draft.hint = validate_rename_input(&draft.input);
                Step::Redraw
            }
            Key::Backspace => {
                if draft.input.pop().is_some() {
                    draft.hint = validate_rename_input(&draft.input);
                    Step::Redraw
                } else {
                    Step::None
                }
            }
            Key::DeleteWord => {
                if delete_word(&mut draft.input) {
                    draft.hint = validate_rename_input(&draft.input);
                    Step::Redraw
                } else {
                    Step::None
                }
            }
            Key::ClearFilter => {
                if !draft.input.is_empty() {
                    draft.input.clear();
                    draft.hint = None;
                    Step::Redraw
                } else {
                    Step::None
                }
            }
            _ => Step::None,
        }
    }

    pub fn paste(&mut self, text: &str) -> Step {
        if self.confirm_folder.is_some() {
            return Step::None;
        }
        let single_line = text.lines().next().unwrap_or("");
        if let Some(draft) = self.renaming.as_mut() {
            let mut changed = false;
            for c in single_line.chars() {
                draft.input.push(c);
                changed = true;
            }
            if changed {
                draft.hint = validate_rename_input(&draft.input);
                return Step::Redraw;
            }
            return Step::None;
        }
        let mut changed = false;
        for c in single_line.chars().filter(|c| !c.is_control()) {
            self.query.push(c);
            changed = true;
        }
        if changed {
            self.sel = 0;
            self.top = 0;
            self.notice = None;
            Step::Query
        } else {
            Step::None
        }
    }

    pub fn scroll_into_view(&mut self, visible: usize) {
        let total = self.sessions.len();
        if total == 0 || visible == 0 {
            return;
        }
        self.sel = self.sel.min(total - 1);
        if self.sel < self.top {
            self.top = self.sel;
        }
        if self.sel >= self.top + visible {
            self.top = self.sel + 1 - visible;
        }
    }

    pub fn age(&self, entry: &SessionEntry) -> String {
        ago(self.now_ns, entry.last_modified_ns)
    }
}

pub fn validate_rename_input(input: &str) -> Option<String> {
    if input.len() > MAX_CUSTOM_TITLE_BYTES {
        return Some(format!(
            "Title must be {MAX_CUSTOM_TITLE_BYTES} bytes or fewer ({} bytes).",
            input.len()
        ));
    }
    if input
        .chars()
        .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
    {
        return Some("Title cannot contain control characters.".to_string());
    }
    if input.chars().any(|c| {
        matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}' | '\u{200E}' | '\u{200F}' | '\u{061C}')
    }) {
        return Some("Title cannot contain text-direction characters.".to_string());
    }
    None
}

pub fn validate_rename_submit(input: &str) -> Option<String> {
    if let Some(err) = validate_rename_input(input) {
        return Some(err);
    }
    let title_space = |c: char| {
        matches!(
            c,
            ' ' | '\u{00A0}' | '\u{1680}' | '\u{2000}'
                ..='\u{200A}' | '\u{202F}' | '\u{205F}' | '\u{3000}' | '\u{FEFF}'
        )
    };
    if !input.is_empty() && input.chars().all(title_space) {
        return Some("Title cannot be only spaces.".to_string());
    }
    None
}

fn delete_word(text: &mut String) -> bool {
    let before = text.len();
    while text.chars().next_back().is_some_and(char::is_whitespace) {
        text.pop();
    }
    while text.chars().next_back().is_some_and(|c| !c.is_whitespace()) {
        text.pop();
    }
    text.len() != before
}

pub fn now_ns() -> i128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos() as i128)
}

pub fn ago(now_ns: i128, then_ns: i128) -> String {
    if then_ns <= 0 {
        return crate::l10n::resume_age_unknown().to_string();
    }
    let secs = (now_ns - then_ns).max(0) / 1_000_000_000;
    match secs {
        0..60 => crate::l10n::resume_age_just_now().to_string(),
        60..3600 => crate::l10n::resume_age_minutes(&(secs / 60)),
        3600..86_400 => crate::l10n::resume_age_hours(&(secs / 3600)),
        _ => crate::l10n::resume_age_days(&(secs / 86_400)),
    }
}

pub fn format_size(bytes: u64) -> String {
    if bytes == 0 {
        String::new()
    } else if bytes >= 1024 * 1024 {
        format!("{:.1}MB", bytes as f64 / (1024.0 * 1024.0))
    } else if bytes >= 1024 {
        format!("{}KB", bytes / 1024)
    } else {
        format!("{bytes}B")
    }
}

pub fn shown(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    crate::transcript::tool_card::append_printable(&mut out, text);
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

pub fn session_title(entry: &SessionEntry) -> Option<String> {
    tab_title(&entry.title)
}

pub fn tab_title(title: &str) -> Option<String> {
    let clean = crate::term::title::sanitize(title.trim());
    (!clean.is_empty()).then_some(clean)
}

pub fn title(entry: &SessionEntry) -> String {
    let label = crate::term::title::sanitize(entry.display_label.trim());
    if label.is_empty() {
        session_title(entry).unwrap_or_else(|| crate::l10n::resume_untitled().to_string())
    } else {
        label
    }
}

pub fn current_entry<K: crate::kernel::Kernel + ?Sized>(kernel: &mut K) -> Option<SessionEntry> {
    let owned = kernel.resume_id()?;
    let crate::kernel::Reply::Json(json) = kernel.call(&crate::kernel::Call::ListSessions).ok()?
    else {
        return None;
    };
    parse(&json)
        .ok()?
        .into_iter()
        .find(|entry| entry.session_id == owned)
}

pub fn session_title_in(list: &[SessionEntry], session_id: &str) -> Option<String> {
    list.iter()
        .find(|entry| entry.session_id == session_id)
        .and_then(session_title)
}

pub fn current_title<K: crate::kernel::Kernel + ?Sized>(
    kernel: &mut K,
    session_id: Option<&str>,
) -> Option<Option<String>> {
    let owned = match session_id {
        Some(id) => id.to_string(),
        None => kernel.resume_id()?,
    };
    let crate::kernel::Reply::Json(json) = kernel.call(&crate::kernel::Call::ListSessions).ok()?
    else {
        return None;
    };
    let list = parse(&json).ok()?;
    Some(session_title_in(&list, &owned))
}

pub fn resume_failure(label: &str, detail: &str, status_line: &str) -> String {
    format!(
        "error: cannot resume session '{}': {}",
        load_failure::named(label),
        load_failure::reason(detail, status_line)
    )
}

pub fn line_label(line: &str) -> &str {
    line.strip_prefix("/resume ").unwrap_or_default()
}

pub fn not_opened(state: &mut UiState, id: &str, line: &str, why: &str) -> Vec<Effect> {
    let label = line_label(line);
    if state.start == Start::Settled {
        state.transcript.push(
            CellKind::CommandResult,
            &load_failure::during_a_session(label, why),
        );
        super::give_back_queued(state);
        state.transcript.scroll_to_bottom();
        return vec![Effect::Redraw];
    }
    state.start = Start::Choosing(Some(Failure::opening(id, label, why)));
    choose_again()
}

pub fn choose_again() -> Vec<Effect> {
    vec![
        Effect::Kernel(Ask::SessionsQuery(SessionListQuery::default())),
        Effect::Redraw,
    ]
}

pub fn unlisted_line(why: &str) -> String {
    if let Some(problem) = Problem::of(why) {
        return format!("{UNLISTED}{}.", problem.says().trim_end_matches('.'));
    }
    let cleaned = load_failure::in_words(why);
    let stripped = cleaned
        .strip_prefix("listSessions failed: ")
        .or_else(|| cleaned.strip_prefix("list_sessions failed: "))
        .unwrap_or(&cleaned);
    let stripped = super::share_text::strip_engine_prefixes(stripped)
        .trim()
        .trim_end_matches('.');
    if stripped == "Unsupported" {
        return format!("{UNLISTED}Unsupported.");
    }
    match super::share_text::readable_part(stripped) {
        Some(readable)
            if !readable.contains("listSessions") && !readable.contains("list_sessions") =>
        {
            format!("{UNLISTED}{readable}.")
        }
        _ => format!("{UNLISTED}please try again."),
    }
}

pub fn unlisted(state: &mut UiState, why: &str) -> Vec<Effect> {
    let mut picker = state
        .resume_picker
        .take()
        .unwrap_or_else(|| Picker::new(Vec::new(), now_ns()));
    picker.apply_sessions(Vec::new(), now_ns());
    picker.unlisted = Some(unlisted_line(why));
    state.resume_picker = Some(picker);
    vec![Effect::Redraw]
}

fn list<K: crate::kernel::Kernel + ?Sized>(
    kernel: &mut K,
    query: &str,
) -> Result<Vec<SessionEntry>, String> {
    let query = SessionListQuery {
        query: query.to_string(),
        ..Default::default()
    };
    match kernel.call(&crate::kernel::Call::ListSessionsQuery(query))? {
        crate::kernel::Reply::Json(json) => parse(&json),
        _ => Err(NO_LIST.to_string()),
    }
}

pub fn choose_after_failed_start<K: crate::kernel::Kernel + ?Sized>(
    state: &mut UiState,
    kernel: &mut K,
    failed: &FailedStart,
) {
    let failure = Failure::from(failed);
    let query = failed.query().unwrap_or_default();
    let listed = match list(kernel, query) {
        Ok(found) if found.is_empty() && !query.is_empty() => {
            list(kernel, "").map(|all| (all, String::new()))
        }
        Ok(found) => Ok((found, query.to_string())),
        Err(why) => Err(why),
    };
    let failed_id = failure.session_id.clone();
    state.start = Start::Choosing(Some(failure));
    match listed {
        Ok((sessions, query)) => {
            let mut picker = Picker::with_query(sessions, query, now_ns());
            picker.select(failed_id.as_deref());
            state.resume_picker = Some(picker);
        }
        Err(why) => {
            unlisted(state, &why);
        }
    }
}

pub fn visible_rows(state: &UiState) -> usize {
    let failure = crate::view::sessions::failure_rows(&state.start, state.width);
    list_rows((state.height as usize).saturating_sub(failure))
}

pub fn hint_target(
    session_id: &str,
    listing: Option<&str>,
    mut resolve: impl FnMut(&str) -> Option<String>,
) -> String {
    let Some(entry) = listing
        .and_then(|json| parse(json).ok())
        .and_then(|list| list.into_iter().find(|e| e.session_id == session_id))
    else {
        return String::new();
    };
    let label = if !entry.display_label.is_empty() {
        entry.display_label.clone()
    } else {
        entry.title.clone()
    };
    if label.is_empty() {
        return String::new();
    }
    if resolve(&label).as_deref() == Some(session_id) {
        return label;
    }
    let scoped = format!("{label} [{}]", entry.effective_source());
    if resolve(&scoped).as_deref() == Some(session_id) {
        return scoped;
    }
    String::new()
}

pub fn open_initial_picker<K: crate::kernel::Kernel + ?Sized>(state: &mut UiState, kernel: &mut K) {
    state.start = Start::Choosing(None);
    match list(kernel, "") {
        Ok(list) => state.resume_picker = Some(Picker::new(list, now_ns())),
        Err(err) => {
            unlisted(state, &err);
        }
    }
}

pub fn report(picker: &Picker) -> String {
    if picker.sessions.is_empty() {
        if !picker.query.is_empty() || picker.source != SourceTab::All {
            return format!("{NO_MATCH}\n");
        }
        return format!("{EMPTY}\n");
    }
    let mut out = "Recent sessions (most recent first):\n".to_string();
    for e in picker.sessions.iter().take(LINE_LIST_MAX) {
        let mut details = vec![format!("{} msgs", e.message_count), e.shown_source()];
        let size = format_size(e.byte_size);
        if !size.is_empty() {
            details.push(size);
        }
        let model = shown(&e.model);
        if !model.is_empty() {
            details.push(format!("model={model}"));
        }
        details.push(picker.age(e));
        if e.diverged {
            details.push("older copy differs".to_string());
        }
        out.push_str(&format!("  {}  ({})\n", title(e), details.join(", ")));
    }
    if picker.sessions.len() > LINE_LIST_MAX {
        out.push_str(&format!(
            "  ... and {} more ({} total)\n",
            picker.sessions.len() - LINE_LIST_MAX,
            picker.sessions.len()
        ));
    }
    out.push_str(&format!("\n{LINE_MODE_HINT}\n"));
    out
}

pub fn resume(state: &mut UiState, target: OpenTarget) -> Vec<Effect> {
    if state.share.on {
        return super::attach::open(state, target);
    }
    vec![
        Effect::Kernel(Ask::Resume {
            id: target.id,
            line: target.line,
            title: target.title,
            untitled: target.untitled,
        }),
        Effect::Redraw,
    ]
}

fn renames(key: &KeyEvent) -> bool {
    key_from_event(*key, true, true) == Some(Key::Retry)
}

fn leave_for_new_session(state: &mut UiState) -> Vec<Effect> {
    if state.share.viewer().is_some() {
        return vec![Effect::NewSession, Effect::Redraw];
    }
    state.start = Start::Settled;
    state.warning_after_resume = None;
    state.transcript.push(CellKind::ResultDim, NEW_SESSION);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn apply_step(state: &mut UiState, step: Step) -> Vec<Effect> {
    match step {
        Step::None => Vec::new(),
        Step::Redraw => vec![Effect::Redraw],
        Step::Query => {
            let Some(picker) = &mut state.resume_picker else {
                return Vec::new();
            };
            picker.list_seq = picker.list_seq.wrapping_add(1);
            let seq = picker.list_seq;
            let req = picker.request();
            vec![
                Effect::Kernel(Ask::SessionsQuery(req.clone())),
                Effect::ListAllSessions { seq, query: req },
                Effect::Redraw,
            ]
        }
        Step::Cancel => {
            state.resume_picker = None;
            if state.start.choosing() {
                return vec![Effect::Quit];
            }
            state.close_segment();
            state.transcript.push(CellKind::ResultDim, DISMISSED);
            state.transcript.scroll_to_bottom();
            vec![Effect::Redraw]
        }
        Step::Close => {
            state.resume_picker = None;
            if state.start.choosing() {
                return leave_for_new_session(state);
            }
            state.close_segment();
            state.transcript.push(CellKind::ResultDim, DISMISSED);
            state.transcript.scroll_to_bottom();
            vec![Effect::Redraw]
        }
        Step::Resume(index) => {
            let Some(picker) = state.resume_picker.take() else {
                return Vec::new();
            };
            let entry = &picker.sessions[index];
            let id = entry.session_id.clone();
            let line = format!("/resume {}", title(entry));
            let session_title = session_title(entry);
            let untitled = entry.untitled();
            state.close_segment();
            if state.start.choosing() {
                state.start = Start::Choosing(None);
            }
            if state.is_generating() {
                return super::hold_confirmed_resume(
                    state,
                    OpenTarget {
                        id,
                        line,
                        title: session_title,
                        untitled,
                    },
                );
            }
            resume(
                state,
                OpenTarget {
                    id,
                    line,
                    title: session_title,
                    untitled,
                },
            )
        }
        Step::ConfirmFolderSwitch {
            index,
            folder_path,
            folder_label,
        } => {
            let Some(picker) = state.resume_picker.take() else {
                return Vec::new();
            };
            let Some(entry) = picker.sessions.get(index) else {
                return vec![Effect::Redraw];
            };
            let target = OpenTarget {
                id: entry.session_id.clone(),
                line: format!("/resume {}", title(entry)),
                title: session_title(entry),
                untitled: entry.untitled(),
            };
            state.close_segment();
            if state.start.choosing() {
                state.start = Start::Choosing(None);
            }
            if state.is_generating() {
                return super::hold_confirmed_folder_switch(
                    state,
                    folder_path,
                    folder_label,
                    target,
                );
            }
            vec![
                Effect::SwitchFolder {
                    folder: folder_path,
                    folder_label,
                    target,
                },
                Effect::Redraw,
            ]
        }
        Step::RenameSubmit {
            session_id,
            custom_title,
            folder,
        } => {
            if folder.is_none() && state.share.on {
                return super::attach::rename(state, session_id, custom_title);
            }
            vec![
                Effect::Kernel(Ask::RenameSession {
                    session_id,
                    custom_title,
                    folder,
                }),
                Effect::Redraw,
            ]
        }
    }
}

pub fn key(state: &mut UiState, key: KeyEvent) -> Vec<Effect> {
    let holder = state
        .resume_picker
        .as_ref()
        .filter(|picker| picker.renaming.is_none() && picker.confirm_folder.is_none())
        .and_then(|picker| picker.sessions.get(picker.sel))
        .filter(|entry| entry.in_current_folder)
        .and_then(|entry| super::attach::row_holder(state, &entry.session_id));
    let rows = visible_rows(state);
    let Some(picker) = &mut state.resume_picker else {
        return Vec::new();
    };
    if let Some(app) = holder.filter(|_| renames(&key)) {
        picker.notice = Some(super::share_text::rename_refused(&app));
        return vec![Effect::Redraw];
    }
    let step = picker.key(key);
    picker.scroll_into_view(rows);
    apply_step(state, step)
}

pub fn paste(state: &mut UiState, text: &str) -> Vec<Effect> {
    let rows = visible_rows(state);
    let Some(picker) = &mut state.resume_picker else {
        return Vec::new();
    };
    let step = picker.paste(text);
    picker.scroll_into_view(rows);
    apply_step(state, step)
}

pub fn parse(json: &str) -> Result<Vec<SessionEntry>, String> {
    serde_json::from_str::<SessionList>(json)
        .map(|l| l.sessions)
        .map_err(|e| e.to_string())
}

fn say(state: &mut UiState, text: &str) -> Vec<Effect> {
    state.transcript.push(CellKind::ResultDanger, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

pub fn listed(state: &mut UiState, arg: &str, json: &str) -> Vec<Effect> {
    let list = match parse(json) {
        Ok(list) => list,
        Err(err) if state.start.choosing() => return unlisted(state, &err),
        Err(err) => return say(state, &unlisted_line(&err)),
    };
    let now = now_ns();
    let mut start_all: Option<(u64, SessionListQuery)> = None;
    if let Some(picker) = &mut state.resume_picker {
        picker.apply_sessions(list, now);
    } else {
        let failed = state.start.failure().and_then(|f| f.session_id.clone());
        let mut picker = Picker::with_query(list, arg.trim().to_string(), now);
        picker.select(failed.as_deref());
        picker.scroll_into_view(visible_rows(state));
        start_all = Some((picker.list_seq, picker.request()));
        state.resume_picker = Some(picker);
    }
    if let Some(notice) = state.share.list_notice.take()
        && let Some(picker) = &mut state.resume_picker
    {
        picker.notice = Some(notice);
    }
    let mut fx = vec![Effect::Redraw];
    if let Some((seq, query)) = start_all {
        fx.push(Effect::ListAllSessions { seq, query });
    }
    fx.extend(super::attach::probe_list(state));
    fx
}

pub fn all_listed(state: &mut UiState, seq: u64, outcome: Result<String, String>) -> Vec<Effect> {
    let Ok(json) = outcome else {
        return Vec::new();
    };
    let Ok(list) = parse(&json) else {
        return Vec::new();
    };
    let rows = visible_rows(state);
    let Some(picker) = &mut state.resume_picker else {
        return Vec::new();
    };
    if picker.list_seq != seq {
        return Vec::new();
    }
    picker.apply_all_sessions(list, now_ns());
    picker.scroll_into_view(rows);
    let mut fx = vec![Effect::Redraw];
    fx.extend(super::attach::probe_list(state));
    fx
}

pub fn renamed(
    state: &mut UiState,
    active_match: bool,
    outcome: Result<String, String>,
) -> Vec<Effect> {
    match outcome {
        Ok(json) => {
            if let Ok(parsed) = serde_json::from_str::<RenameResponse>(&json) {
                let new_title = tab_title(&parsed.title);
                if active_match {
                    state.session_title = new_title;
                    state.auto_title_pending = false;
                    state.auto_title_armed_at = None;
                    state.auto_title_polled_at = None;
                    state.auto_title_ever_armed = true;
                }
                let _ = parsed.session_id;
            }
            if let Some(picker) = &mut state.resume_picker {
                picker.renaming = None;
                picker.notice = None;
                picker.list_seq = picker.list_seq.wrapping_add(1);
                let seq = picker.list_seq;
                let req = picker.request();
                return vec![
                    Effect::Kernel(Ask::SessionsQuery(req.clone())),
                    Effect::ListAllSessions { seq, query: req },
                    Effect::Redraw,
                ];
            }
            vec![Effect::Redraw]
        }
        Err(err) => {
            let hint = if err.starts_with("Busy") {
                "Cannot rename active session while a run or compact is in progress.".to_string()
            } else if err.starts_with("LogicalSessionConflict") {
                "Cannot rename: session is open in another process.".to_string()
            } else if err.starts_with("UnsupportedTranscriptFormat") {
                "Cannot rename: session uses a newer format version (read-only).".to_string()
            } else if Problem::of(&err) == Some(Problem::Missing) {
                format!("Cannot rename: {}.", Problem::Missing.says())
            } else {
                format!("Rename failed: {}", load_failure::in_words(&err))
            };
            if let Some(picker) = &mut state.resume_picker {
                if let Some(draft) = &mut picker.renaming {
                    draft.hint = Some(hint.clone());
                }
                picker.notice = Some(hint);
            }
            vec![Effect::Redraw]
        }
    }
}

pub fn note_dropped(state: &mut UiState, dropped: Vec<super::Queued>) {
    for q in dropped {
        state
            .transcript
            .push(CellKind::Notice, &super::cancelled_note(&q.text));
    }
}

pub fn reset(state: &mut UiState, untitled: bool) -> Vec<super::Queued> {
    let dropped = std::mem::take(&mut state.queued);
    state.start = Start::Settled;
    state.pending_resume = None;
    state.pending_folder_switch = None;
    state.pending_skill_changes.clear();
    state.transcript.clear();
    state.tool_cells.clear();
    state.segment_cell = None;
    state.continue_cell = None;
    state.discarded_segment = false;
    state.wait_status = None;
    state.last_wait_seq = 0;
    state.model_error = None;
    state.goal_status = None;
    state.session_title = None;
    state.auto_title_pending = false;
    state.auto_title_armed_at = None;
    state.auto_title_polled_at = None;
    state.auto_title_ever_armed = !untitled;
    state.loop_remaining = None;
    super::attach::leave_wakeups(state);
    state.share.on_screen = None;
    state.session_epoch = state.session_epoch.wrapping_add(1);
    state.context_tokens = 0;
    state.usage = crate::kernel::event::Usage::default();
    state.tasks.clear();
    state.agents.clear();
    state.switcher = super::agents::AgentSwitcher::default();
    state.push_banner();
    dropped
}

pub fn resumed(
    state: &mut UiState,
    line: &str,
    messages: &[SavedMessage],
    untitled: bool,
) -> Vec<Effect> {
    let dropped = reset(state, untitled);
    super::replay(state, messages);
    state.echo_user(line);
    state.transcript.push(
        CellKind::CommandResult,
        &super::resumed_summary(messages.len()),
    );
    note_dropped(state, dropped);
    super::attach::repeat_kept_notices(state);
    let mut fx = super::feedback::new_session(state);
    if let Some(text) = state.warning_after_resume.take() {
        state.transcript.push(CellKind::ResultWarn, &text);
    }
    fx.push(Effect::Kernel(Ask::GoalRefresh {
        epoch: state.session_epoch,
    }));
    fx.push(Effect::Kernel(Ask::RouteRefresh {
        epoch: state.session_epoch,
    }));
    fx.push(super::reports::ask(
        super::reports::Purpose::RefreshContext,
        crate::kernel::Slot::Describe,
        "{}".into(),
    ));
    fx.push(Effect::ClearAndRedraw);
    fx
}
