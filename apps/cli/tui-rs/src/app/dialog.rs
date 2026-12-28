use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use unicode_width::UnicodeWidthChar;

use crate::kernel::UiRequest;
use crate::kernel::UiResponse;
use crate::kernel::event::ASK_CHAT_SENTINEL;
use crate::kernel::event::AskQuestion;
use crate::kernel::event::PermissionChoice;
use crate::kernel::event::PermissionRequest;
use crate::text::rows::wrap_rows;

pub const MAX_FOLDED_ARG_LINES: usize = 10;
const WIDEST_CONTENT: usize = 64;
const NARROWEST_CONTENT: usize = 20;
const BOX_EDGES: usize = 4;
const ANSWER_INDENT: usize = 6;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DialogOutcome {
    Pending,
    Refused,
    Done(UiResponse),
    EditNote(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionOption {
    pub key: char,
    pub choice: PermissionChoice,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionDialog {
    pub request: PermissionRequest,
    pub options: Vec<PermissionOption>,
    pub selected: usize,
    pub expanded: bool,
    pub first_line: usize,
    pub location: Option<WriteLocation>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PermPage {
    pub first: usize,
    pub count: usize,
    pub total: usize,
    pub arguments_only: bool,
    pub too_small: bool,
}

impl PermPage {
    pub fn has_hidden_lines(&self) -> bool {
        self.count < self.total
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct QuestionState {
    pub selected: usize,
    pub checked: Vec<bool>,
    pub other: String,
    pub answered: bool,
    pub answer: Option<Vec<String>>,
    pub notes: Vec<String>,
    pub editing_note: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AskDialog {
    pub questions: Vec<AskQuestion>,
    pub states: Vec<QuestionState>,
    pub view: usize,
    pub submit_sel: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Dialog {
    Permission(Box<PermissionDialog>),
    Ask(AskDialog),
}

impl Dialog {
    pub fn new(request: UiRequest, always_comes_back: bool) -> Self {
        match request {
            UiRequest::Permission(request) => {
                Dialog::Permission(Box::new(PermissionDialog::new(*request, always_comes_back)))
            }
            UiRequest::AskQuestion(questions) => Dialog::Ask(AskDialog::new(questions)),
        }
    }

    pub fn with_workspace(mut self, workspace: &str) -> Self {
        if let Dialog::Permission(d) = &mut self {
            d.location = write_location(&d.request, workspace);
        }
        self
    }

    pub fn handle_key(&mut self, key: KeyEvent, cols: u16, rows: u16) -> DialogOutcome {
        match self {
            Dialog::Permission(d) => d.handle_key(key, cols, rows),
            Dialog::Ask(d) => {
                let outcome = d.handle_key(key);
                d.refresh_answered();
                outcome
            }
        }
    }

    pub fn bypasses_gate(&self, key: &KeyEvent) -> bool {
        key.code == KeyCode::Esc
            || (key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('c'))
    }

    pub fn takes_text(&self) -> bool {
        match self {
            Dialog::Ask(d) => d.takes_text(),
            Dialog::Permission(_) => false,
        }
    }

    pub fn paste(&mut self, text: &str) -> bool {
        match self {
            Dialog::Ask(d) => d.paste(text),
            Dialog::Permission(_) => false,
        }
    }

    pub fn set_note(&mut self, edited: &str) -> bool {
        match self {
            Dialog::Ask(d) => d.set_note(edited),
            Dialog::Permission(_) => false,
        }
    }

    pub fn cancel_response(&self) -> UiResponse {
        match self {
            Dialog::Permission(d) => d.respond(PermissionChoice::DenyOnce),
            Dialog::Ask(_) => UiResponse::Unavailable,
        }
    }
}

pub fn wrap_hard(text: &str, width: usize) -> Vec<String> {
    let width = width.max(1);
    let mut out = Vec::new();
    for logical in text.split('\n') {
        let mut current = String::new();
        let mut used = 0;
        for ch in logical.chars() {
            let w = ch.width().unwrap_or(0);
            if used + w > width && used > 0 {
                out.push(std::mem::take(&mut current));
                used = 0;
            }
            current.push(ch);
            used += w;
        }
        out.push(current);
    }
    out
}

pub fn content_width(cols: u16) -> usize {
    (cols as usize)
        .saturating_sub(BOX_EDGES)
        .clamp(NARROWEST_CONTENT, WIDEST_CONTENT)
}

pub fn answer_rows(label: &str, width: usize) -> Vec<String> {
    let room = width.saturating_sub(ANSWER_INDENT).max(1);
    let words: Vec<&str> = label.split(' ').filter(|w| !w.is_empty()).collect();
    wrap_rows(&words.join(" "), room)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WriteLocation {
    pub text: String,
    pub outside: bool,
}

fn write_location(request: &PermissionRequest, workspace: &str) -> Option<WriteLocation> {
    let target = request.candidate.as_ref()?.target.as_deref()?;
    let arguments: serde_json::Value = serde_json::from_str(&request.arguments_json).ok()?;
    let named = arguments
        .get("file_path")
        .or_else(|| arguments.get("path"))?
        .as_str()?;
    let root = std::path::Path::new(workspace);
    let named = std::path::Path::new(named);
    let named = if named.is_relative() && !workspace.is_empty() {
        root.join(named)
    } else {
        named.to_path_buf()
    };
    let target_key = path_key(std::path::Path::new(target));
    if path_key(&named) == target_key {
        return None;
    }
    let outside = !workspace.is_empty() && !target_key.starts_with(&path_key(root));
    let mut shown = String::new();
    for c in crate::transcript::tool_card::printable_text(target).chars() {
        if c.is_control() {
            shown.extend(c.escape_default());
        } else {
            shown.push(c);
        }
    }
    Some(WriteLocation {
        text: if outside {
            crate::l10n::permission_actual_file_outside(&shown)
        } else {
            crate::l10n::permission_actual_file(&shown)
        },
        outside,
    })
}

fn path_key(path: &std::path::Path) -> Vec<String> {
    path.components()
        .filter(|c| !matches!(c, std::path::Component::CurDir))
        .map(|c| {
            if let std::path::Component::Prefix(prefix) = c
                && let std::path::Prefix::Disk(drive) | std::path::Prefix::VerbatimDisk(drive) =
                    prefix.kind()
            {
                return format!("{}:", char::from(drive).to_ascii_lowercase());
            }
            let part = c.as_os_str().to_string_lossy();
            if cfg!(windows) {
                part.to_lowercase()
            } else {
                part.into_owned()
            }
        })
        .collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WriteLocation {
    pub text: String,
    pub outside: bool,
}

fn write_location(request: &PermissionRequest, workspace: &str) -> Option<WriteLocation> {
    let target = request.candidate.as_ref()?.target.as_deref()?;
    let arguments: serde_json::Value = serde_json::from_str(&request.arguments_json).ok()?;
    let named = arguments
        .get("file_path")
        .or_else(|| arguments.get("path"))?
        .as_str()?;
    let root = std::path::Path::new(workspace);
    let named = std::path::Path::new(named);
    let named = if named.is_relative() && !workspace.is_empty() {
        root.join(named)
    } else {
        named.to_path_buf()
    };
    let target_key = path_key(std::path::Path::new(target));
    if path_key(&named) == target_key {
        return None;
    }
    let outside = !workspace.is_empty() && !target_key.starts_with(&path_key(root));
    let mut shown = String::new();
    for c in crate::transcript::tool_card::printable_text(target).chars() {
        if c.is_control() {
            shown.extend(c.escape_default());
        } else {
            shown.push(c);
        }
    }
    Some(WriteLocation {
        text: if outside {
            crate::l10n::permission_actual_file_outside(&shown)
        } else {
            crate::l10n::permission_actual_file(&shown)
        },
        outside,
    })
}

fn path_key(path: &std::path::Path) -> Vec<String> {
    path.components()
        .filter(|c| !matches!(c, std::path::Component::CurDir))
        .map(|c| {
            if let std::path::Component::Prefix(prefix) = c
                && let std::path::Prefix::Disk(drive) | std::path::Prefix::VerbatimDisk(drive) =
                    prefix.kind()
            {
                return format!("{}:", char::from(drive).to_ascii_lowercase());
            }
            let part = c.as_os_str().to_string_lossy();
            if cfg!(windows) {
                part.to_lowercase()
            } else {
                part.into_owned()
            }
        })
        .collect()
}

pub fn permission_tool_label(tool: &crate::kernel::event::PermissionTool) -> String {
    let name = crate::transcript::tool_card::printable_text(&tool.name);
    match tool.server.as_deref() {
        Some(server) if tool.namespace == "mcp" => {
            format!(
                "mcp__{}__{name}",
                crate::transcript::tool_card::printable_text(server)
            )
        }
        _ => name,
    }
}

impl PermissionDialog {
    pub fn new(request: PermissionRequest, always_comes_back: bool) -> Self {
        let offered =
            |c: PermissionChoice| request.responses.is_empty() || request.responses.contains(&c);
        let always = always_comes_back && !request.hard_to_undo;
        let mut options = Vec::new();
        for (key, choice) in [
            ('y', PermissionChoice::AllowOnce),
            ('a', PermissionChoice::AllowSession),
            ('n', PermissionChoice::DenyOnce),
            ('d', PermissionChoice::DenySession),
        ] {
            if choice == PermissionChoice::AllowSession && !always {
                continue;
            }
            if offered(choice) {
                options.push(PermissionOption { key, choice });
            }
        }
        let selected = if request.hard_to_undo {
            options
                .iter()
                .position(|o| o.choice == PermissionChoice::DenyOnce)
                .unwrap_or(0)
        } else {
            0
        };
        Self {
            request,
            options,
            selected,
            expanded: false,
            first_line: 0,
            location: None,
        }
    }

    pub fn label(&self, choice: PermissionChoice) -> String {
        let tool = &permission_tool_label(&self.request.tool);
        match choice {
            PermissionChoice::AllowOnce => crate::l10n::permission_allow_once().to_string(),
            PermissionChoice::AllowSession | PermissionChoice::AllowTool => {
                crate::l10n::permission_allow_in_project(tool)
            }
            PermissionChoice::DenyOnce => crate::l10n::permission_deny_once().to_string(),
            PermissionChoice::DenySession | PermissionChoice::DenyTool => {
                crate::l10n::permission_deny_in_session(tool)
            }
        }
    }

    pub fn reason_text(&self) -> Option<&'static str> {
        match self.request.reason.as_deref() {
            Some("credential_to_file") => Some(crate::l10n::permission_writes_password()),
            _ => None,
        }
    }

    pub fn location_rows(&self, width: usize) -> Vec<String> {
        match &self.location {
            Some(location) => answer_rows(&location.text, width),
            None => Vec::new(),
        }
    }

    pub fn reason_rows(&self, width: usize) -> Vec<String> {
        match self.reason_text() {
            Some(text) => answer_rows(text, width),
            None => Vec::new(),
        }
    }

    pub fn arg_lines(&self, cols: u16) -> Vec<String> {
        if self.request.arguments_json.is_empty() {
            return Vec::new();
        }
        let width = content_width(cols).min((cols as usize).max(1));
        wrap_hard(&self.request.arguments_json, width)
    }

    fn option_rows(&self, width: usize) -> usize {
        self.options
            .iter()
            .map(|o| answer_rows(&self.label(o.choice), width).len())
            .sum()
    }

    fn frame_height(
        &self,
        shown: usize,
        total: usize,
        arguments_only: bool,
        width: usize,
    ) -> usize {
        let hint = usize::from(total > shown || self.expanded);
        if arguments_only {
            return shown + hint;
        }
        let reason = self.reason_rows(width).len() + self.location_rows(width).len();
        2 + 1 + reason + shown + hint + 1 + self.option_rows(width)
    }

    pub fn page(&self, cols: u16, rows: u16) -> PermPage {
        let width = content_width(cols);
        let total = self.arg_lines(cols).len();
        let limit = (rows as usize).saturating_sub(1).max(1);
        let unfolded = if self.expanded {
            total
        } else {
            total.min(MAX_FOLDED_ARG_LINES)
        };
        let mut shown = unfolded.min(limit);
        let mut arguments_only = false;
        loop {
            let first = if self.expanded {
                self.first_line.min(total - shown)
            } else {
                0
            };
            let height = self.frame_height(shown, total, arguments_only, width);
            if self.expanded && !arguments_only && shown == 0 && total > 0 {
                arguments_only = true;
                shown = unfolded.min(limit);
                continue;
            }
            if shown == 0 && (height > limit || arguments_only) {
                return PermPage {
                    first: 0,
                    count: 0,
                    total,
                    arguments_only: true,
                    too_small: true,
                };
            }
            if height <= limit {
                return PermPage {
                    first,
                    count: shown,
                    total,
                    arguments_only,
                    too_small: false,
                };
            }
            shown = shown.saturating_sub((height - limit).max(1));
        }
    }

    pub fn respond(&self, choice: PermissionChoice) -> UiResponse {
        let rule_id = match choice {
            PermissionChoice::AllowSession | PermissionChoice::DenySession => {
                self.request.candidate.as_ref().map(|c| c.rule_id.clone())
            }
            PermissionChoice::AllowOnce
            | PermissionChoice::DenyOnce
            | PermissionChoice::AllowTool
            | PermissionChoice::DenyTool => None,
        };
        UiResponse::Permission {
            choice,
            request_id: self.request.request_id.clone(),
            policy_generation: self.request.policy_generation,
            rule_id,
        }
    }

    fn choose(&self, choice: PermissionChoice) -> DialogOutcome {
        if self.options.iter().any(|o| o.choice == choice) {
            DialogOutcome::Done(self.respond(choice))
        } else {
            DialogOutcome::Refused
        }
    }

    fn handle_key(&mut self, key: KeyEvent, cols: u16, rows: u16) -> DialogOutcome {
        let page = self.page(cols, rows);
        match key.code {
            KeyCode::Left | KeyCode::PageUp if self.expanded => {
                self.first_line = page.first.saturating_sub(page.count);
                return DialogOutcome::Pending;
            }
            KeyCode::Right | KeyCode::PageDown if self.expanded => {
                self.first_line = page.first + page.count;
                return DialogOutcome::Pending;
            }
            KeyCode::Tab => {
                self.expanded = !self.expanded && page.has_hidden_lines();
                self.first_line = 0;
                return DialogOutcome::Pending;
            }
            KeyCode::Esc => return DialogOutcome::Done(self.respond(PermissionChoice::DenyOnce)),
            _ => {}
        }
        if page.arguments_only {
            return DialogOutcome::Refused;
        }
        let n = self.options.len().max(1);
        match key.code {
            KeyCode::Char(ch) if !key.modifiers.contains(KeyModifiers::CONTROL) => {
                match ch.to_ascii_lowercase() {
                    'y' => self.choose(PermissionChoice::AllowOnce),
                    'a' => self.choose(PermissionChoice::AllowSession),
                    'n' => self.choose(PermissionChoice::DenyOnce),
                    'd' => self.choose(PermissionChoice::DenySession),
                    _ => DialogOutcome::Refused,
                }
            }
            KeyCode::Backspace => DialogOutcome::Refused,
            KeyCode::Enter => match self.options.get(self.selected) {
                Some(opt) => DialogOutcome::Done(self.respond(opt.choice)),
                None => DialogOutcome::Pending,
            },
            KeyCode::Up => {
                self.selected = (self.selected + n - 1) % n;
                DialogOutcome::Pending
            }
            KeyCode::Down => {
                self.selected = (self.selected + 1) % n;
                DialogOutcome::Pending
            }
            _ => DialogOutcome::Pending,
        }
    }
}

impl QuestionState {
    fn new(q: &AskQuestion) -> Self {
        Self {
            checked: vec![false; q.options.len()],
            notes: vec![String::new(); q.options.len()],
            ..Self::default()
        }
    }
}

fn noted(label: &str, index: usize, st: &QuestionState) -> String {
    match st.notes.get(index) {
        Some(note) if !note.is_empty() => format!("{label}\nNotes: {note}"),
        _ => label.to_string(),
    }
}

fn multi_values(q: &AskQuestion, st: &QuestionState) -> Vec<String> {
    let mut values: Vec<String> = q
        .options
        .iter()
        .enumerate()
        .filter(|(i, _)| st.checked.get(*i).copied().unwrap_or(false))
        .map(|(i, o)| noted(&o.label, i, st))
        .collect();
    if !st.other.is_empty() {
        values.push(st.other.clone());
    }
    values
}

fn answer_of(q: &AskQuestion, s: &QuestionState) -> Option<Vec<String>> {
    if q.multi {
        if s.answer.is_some() && s.selected == q.options.len() + 1 {
            return s.answer.clone();
        }
        let values = multi_values(q, s);
        return (!values.is_empty()).then_some(values);
    }
    if s.selected == q.options.len() && !s.other.is_empty() {
        return Some(vec![s.other.clone()]);
    }
    s.answer.clone()
}

impl AskDialog {
    pub fn new(questions: Vec<AskQuestion>) -> Self {
        let states = questions.iter().map(QuestionState::new).collect();
        Self {
            questions,
            states,
            view: 0,
            submit_sel: 0,
        }
    }

    pub fn multi_question(&self) -> bool {
        self.questions.len() > 1
    }

    pub fn on_submit(&self) -> bool {
        self.multi_question() && self.view == self.questions.len()
    }

    pub fn question(&self) -> &AskQuestion {
        &self.questions[self.view.min(self.questions.len() - 1)]
    }

    pub fn state(&self) -> &QuestionState {
        &self.states[self.view.min(self.states.len() - 1)]
    }

    pub fn on_other(&self) -> bool {
        !self.on_submit() && self.state().selected == self.question().options.len()
    }

    pub fn has_preview(&self) -> bool {
        if self.on_submit() {
            return false;
        }
        let q = self.question();
        let sel = self.state().selected;
        !q.multi && sel < q.options.len() && !q.options[sel].preview.is_empty()
    }

    pub fn all_answered(&self) -> bool {
        self.states.iter().all(|s| s.answered)
    }

    fn finalize(&self) -> DialogOutcome {
        DialogOutcome::Done(UiResponse::Answers(
            self.questions
                .iter()
                .zip(&self.states)
                .map(|(q, s)| {
                    answer_of(q, s).unwrap_or_else(|| {
                        q.options
                            .first()
                            .map(|o| vec![o.label.clone()])
                            .unwrap_or_default()
                    })
                })
                .collect(),
        ))
    }

    fn commit(&mut self) {
        let q = &self.questions[self.view];
        let st = &mut self.states[self.view];
        let real = q.options.len();
        st.answer = None;
        if st.selected == real + 1 {
            st.answer = Some(vec![ASK_CHAT_SENTINEL.to_string()]);
            st.answered = true;
            return;
        }
        if q.multi {
            st.answered = !multi_values(q, st).is_empty();
            return;
        }
        if st.selected == real {
            if st.other.is_empty() {
                return;
            }
            st.answer = Some(vec![st.other.clone()]);
            st.answered = true;
            return;
        }
        st.answer = Some(vec![noted(&q.options[st.selected].label, st.selected, st)]);
        st.answered = true;
    }

    fn advance(&mut self) -> DialogOutcome {
        if !self.multi_question() {
            return self.finalize();
        }
        if self.view < self.questions.len() {
            self.view += 1;
        }
        DialogOutcome::Pending
    }

    fn types_outside_a_field(&self, key: &KeyEvent) -> bool {
        let typed = match key.code {
            KeyCode::Char(c) if !key.modifiers.contains(KeyModifiers::CONTROL) => Some(c),
            KeyCode::Backspace => None,
            _ => return false,
        };
        if self.on_submit() {
            return typed.is_none_or(|c| c != '1' && c != '2');
        }
        let st = self.state();
        if st.editing_note || self.on_other() {
            return false;
        }
        let Some(c) = typed else {
            return true;
        };
        if c == ' ' || c.is_ascii_digit() && c != '0' {
            return false;
        }
        !(c == 'n' && self.has_preview())
    }

    pub fn takes_text(&self) -> bool {
        if self.on_submit() {
            return false;
        }
        let real = self.question().options.len();
        let st = &self.states[self.view];
        (st.editing_note && st.selected < real) || st.selected == real
    }

    fn type_char(&mut self, c: char) -> bool {
        if self.on_submit() {
            return false;
        }
        let real = self.question().options.len();
        let st = &mut self.states[self.view];
        if st.editing_note {
            if st.selected < real {
                st.notes[st.selected].push(c);
            }
            return true;
        }
        if st.selected == real {
            st.other.push(c);
            return true;
        }
        false
    }

    pub fn set_note(&mut self, edited: &str) -> bool {
        if self.on_submit() {
            return false;
        }
        let st = &mut self.states[self.view];
        if !st.editing_note {
            return false;
        }
        let line = edited.split('\n').next().unwrap_or("");
        match st.notes.get_mut(st.selected) {
            Some(note) => {
                *note = line.to_string();
                true
            }
            None => false,
        }
    }

    pub fn paste(&mut self, text: &str) -> bool {
        let mut typed = false;
        for c in text.chars() {
            let c = match c {
                '\r' | '\n' | '\t' => ' ',
                c if c.is_control() => continue,
                c => c,
            };
            if self.type_char(c) {
                typed = true;
            }
        }
        self.refresh_answered();
        typed
    }

    fn refresh_answered(&mut self) {
        for (q, s) in self.questions.iter().zip(self.states.iter_mut()) {
            s.answered = answer_of(q, s).is_some();
        }
    }

    fn submit_key(&mut self, key: KeyEvent) -> DialogOutcome {
        let last = self.questions.len() - 1;
        match key.code {
            KeyCode::Up => self.submit_sel = if self.submit_sel == 0 { 1 } else { 0 },
            KeyCode::Down => self.submit_sel = (self.submit_sel + 1) % 2,
            KeyCode::Left => self.view = last,
            KeyCode::Enter => {
                if self.submit_sel == 1 {
                    self.view = last;
                    return DialogOutcome::Pending;
                }
                return self.finalize();
            }
            KeyCode::Char('1') => self.submit_sel = 0,
            KeyCode::Char('2') => self.submit_sel = 1,
            _ => {}
        }
        DialogOutcome::Pending
    }

    fn handle_key(&mut self, key: KeyEvent) -> DialogOutcome {
        if key.code == KeyCode::Esc {
            if !self.on_submit() && self.states[self.view].editing_note {
                self.states[self.view].editing_note = false;
                return DialogOutcome::Pending;
            }
            return DialogOutcome::Done(UiResponse::Unavailable);
        }
        if self.types_outside_a_field(&key) {
            return DialogOutcome::Refused;
        }
        if self.on_submit() {
            return self.submit_key(key);
        }
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        let real = self.question().options.len();
        let total = real + 2;
        let multi = self.question().multi;
        let has_preview = self.has_preview();
        let multi_q = self.multi_question();
        let nq = self.questions.len();
        let st = &mut self.states[self.view];
        if st.editing_note {
            if ctrl && key.code == KeyCode::Char('g') {
                return DialogOutcome::EditNote(
                    st.notes.get(st.selected).cloned().unwrap_or_default(),
                );
            }
            match key.code {
                KeyCode::Enter | KeyCode::Up | KeyCode::Down | KeyCode::Left | KeyCode::Right => {
                    st.editing_note = false;
                }
                KeyCode::Backspace => {
                    if let Some(note) = st.notes.get_mut(st.selected) {
                        note.pop();
                    }
                }
                KeyCode::Char(c) if !ctrl => {
                    if let Some(note) = st.notes.get_mut(st.selected) {
                        note.push(c);
                    }
                }
                _ => {}
            }
            return DialogOutcome::Pending;
        }
        if let KeyCode::Char(c) = key.code
            && !ctrl
        {
            if c == 'n' && has_preview {
                st.editing_note = true;
                return DialogOutcome::Pending;
            }
            if st.selected == real && c != ' ' {
                st.other.push(c);
                return DialogOutcome::Pending;
            }
        }
        match key.code {
            KeyCode::Backspace => {
                if st.selected == real {
                    st.other.pop();
                }
            }
            KeyCode::Up => st.selected = (st.selected + total - 1) % total,
            KeyCode::Down => st.selected = (st.selected + 1) % total,
            KeyCode::Right if multi_q => self.view = (self.view + 1).min(nq),
            KeyCode::Left if multi_q && self.view > 0 => self.view -= 1,
            KeyCode::Enter => {
                self.commit();
                if self.states[self.view].answered {
                    return self.advance();
                }
            }
            KeyCode::Char(' ') if !ctrl => {
                if st.selected == real {
                    st.other.push(' ');
                } else if multi && st.selected != real + 1 {
                    st.checked[st.selected] = !st.checked[st.selected];
                    st.answered = st.checked.iter().any(|c| *c) || !st.other.is_empty();
                }
            }
            KeyCode::Char(c @ '1'..='9') if !ctrl => {
                let idx = c as usize - '1' as usize;
                if idx < total {
                    st.selected = idx;
                    if multi && idx < real {
                        st.checked[idx] = !st.checked[idx];
                        st.answered = st.checked.iter().any(|c| *c) || !st.other.is_empty();
                    } else if !multi && idx < real {
                        self.commit();
                        return self.advance();
                    }
                }
            }
            _ => {}
        }
        DialogOutcome::Pending
    }
}
