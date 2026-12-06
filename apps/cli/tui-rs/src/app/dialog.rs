use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

use crate::kernel::UiRequest;
use crate::kernel::UiResponse;
use crate::kernel::event::ASK_CHAT_SENTINEL;
use crate::kernel::event::AskQuestion;
use crate::kernel::event::PermissionChoice;
use crate::kernel::event::PermissionRequest;

pub const MAX_FOLDED_ARG_LINES: usize = 10;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DialogOutcome {
    Pending,
    Done(UiResponse),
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
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AskDialog {
    pub questions: Vec<AskQuestion>,
    pub current: usize,
    pub selected: usize,
    pub checked: Vec<Vec<bool>>,
    pub other_text: Vec<String>,
    pub answers: Vec<Option<Vec<String>>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Dialog {
    Permission(PermissionDialog),
    Ask(AskDialog),
}

impl Dialog {
    pub fn new(request: UiRequest) -> Self {
        match request {
            UiRequest::Permission(request) => Dialog::Permission(PermissionDialog::new(*request)),
            UiRequest::AskQuestion(questions) => Dialog::Ask(AskDialog::new(questions)),
        }
    }

    pub fn handle_key(&mut self, key: KeyEvent) -> DialogOutcome {
        match self {
            Dialog::Permission(d) => d.handle_key(key),
            Dialog::Ask(d) => d.handle_key(key),
        }
    }

    pub fn paste(&mut self, text: &str) {
        if let Dialog::Ask(d) = self
            && d.on_other()
        {
            d.other_text[d.current].push_str(&text.replace(['\r', '\n'], " "));
        }
    }

    pub fn cancel_response(&self) -> UiResponse {
        match self {
            Dialog::Permission(d) => d.respond(PermissionChoice::DenyOnce),
            Dialog::Ask(_) => UiResponse::Unavailable,
        }
    }
}

impl PermissionDialog {
    pub fn new(request: PermissionRequest) -> Self {
        let offered =
            |c: PermissionChoice| request.responses.is_empty() || request.responses.contains(&c);
        let mut options = Vec::new();
        for (key, choice) in [
            ('y', PermissionChoice::AllowOnce),
            ('n', PermissionChoice::DenyOnce),
            ('d', PermissionChoice::DenySession),
        ] {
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
        }
    }

    pub fn label(&self, choice: PermissionChoice) -> String {
        let tool = &self.request.tool.name;
        match choice {
            PermissionChoice::AllowOnce => "Yes, once".to_string(),
            PermissionChoice::AllowSession => {
                format!("Yes, and allow {tool} in this project from now on")
            }
            PermissionChoice::DenyOnce => "No".to_string(),
            PermissionChoice::DenySession => {
                format!("No, and deny {tool} for the rest of this session")
            }
        }
    }

    fn respond(&self, choice: PermissionChoice) -> UiResponse {
        let rule_id = match choice {
            PermissionChoice::AllowSession | PermissionChoice::DenySession => {
                self.request.candidate.as_ref().map(|c| c.rule_id.clone())
            }
            PermissionChoice::AllowOnce | PermissionChoice::DenyOnce => None,
        };
        UiResponse::Permission {
            choice,
            request_id: self.request.request_id.clone(),
            policy_generation: self.request.policy_generation,
            rule_id,
        }
    }

    fn handle_key(&mut self, key: KeyEvent) -> DialogOutcome {
        let n = self.options.len().max(1);
        match key.code {
            KeyCode::Char(ch) if !key.modifiers.contains(KeyModifiers::CONTROL) => {
                if let Some(opt) = self.options.iter().find(|o| o.key == ch) {
                    return DialogOutcome::Done(self.respond(opt.choice));
                }
            }
            KeyCode::Up => self.selected = (self.selected + n - 1) % n,
            KeyCode::Down => self.selected = (self.selected + 1) % n,
            KeyCode::Tab => self.expanded = !self.expanded,
            KeyCode::Enter => {
                if let Some(opt) = self.options.get(self.selected) {
                    return DialogOutcome::Done(self.respond(opt.choice));
                }
            }
            KeyCode::Esc => return DialogOutcome::Done(self.respond(PermissionChoice::DenyOnce)),
            _ => {}
        }
        DialogOutcome::Pending
    }
}

impl AskDialog {
    pub fn new(questions: Vec<AskQuestion>) -> Self {
        let n = questions.len();
        let checked = questions
            .iter()
            .map(|q| vec![false; q.options.len()])
            .collect();
        Self {
            questions,
            current: 0,
            selected: 0,
            checked,
            other_text: vec![String::new(); n],
            answers: vec![None; n],
        }
    }

    pub fn question(&self) -> &AskQuestion {
        &self.questions[self.current]
    }

    pub fn item_count(&self) -> usize {
        self.question().options.len() + 2
    }

    pub fn on_other(&self) -> bool {
        self.selected == self.question().options.len()
    }

    fn on_chat(&self) -> bool {
        self.selected == self.question().options.len() + 1
    }

    fn record(&mut self, values: Vec<String>) -> DialogOutcome {
        self.answers[self.current] = Some(values);
        if let Some(next) = self.answers.iter().position(Option::is_none) {
            self.current = next;
            self.selected = 0;
            return DialogOutcome::Pending;
        }
        DialogOutcome::Done(UiResponse::Answers(
            self.answers
                .iter()
                .map(|a| a.clone().unwrap_or_default())
                .collect(),
        ))
    }

    fn choose(&mut self) -> DialogOutcome {
        if self.on_chat() {
            return self.record(vec![ASK_CHAT_SENTINEL.to_string()]);
        }
        if self.on_other() {
            let text = self.other_text[self.current].trim().to_string();
            if text.is_empty() {
                return DialogOutcome::Pending;
            }
            return self.record(vec![text]);
        }
        let q = self.question();
        if q.multi {
            let mut values: Vec<String> = q
                .options
                .iter()
                .zip(&self.checked[self.current])
                .filter(|(_, on)| **on)
                .map(|(o, _)| o.label.clone())
                .collect();
            if values.is_empty() {
                values.push(q.options[self.selected].label.clone());
            }
            return self.record(values);
        }
        let label = q.options[self.selected].label.clone();
        self.record(vec![label])
    }

    fn handle_key(&mut self, key: KeyEvent) -> DialogOutcome {
        let n = self.item_count();
        if self.on_other() {
            match key.code {
                KeyCode::Char(ch) if !key.modifiers.contains(KeyModifiers::CONTROL) => {
                    self.other_text[self.current].push(ch);
                    return DialogOutcome::Pending;
                }
                KeyCode::Backspace => {
                    self.other_text[self.current].pop();
                    return DialogOutcome::Pending;
                }
                _ => {}
            }
        }
        match key.code {
            KeyCode::Up => self.selected = (self.selected + n - 1) % n,
            KeyCode::Down => self.selected = (self.selected + 1) % n,
            KeyCode::Left if self.questions.len() > 1 => {
                self.current = (self.current + self.questions.len() - 1) % self.questions.len();
                self.selected = 0;
            }
            KeyCode::Right if self.questions.len() > 1 => {
                self.current = (self.current + 1) % self.questions.len();
                self.selected = 0;
            }
            KeyCode::Char(' ') if self.question().multi && self.selected < n - 2 => {
                let slot = &mut self.checked[self.current][self.selected];
                *slot = !*slot;
            }
            KeyCode::Char(ch @ '1'..='9') => {
                let idx = ch as usize - '1' as usize;
                if idx < n {
                    self.selected = idx;
                    if !self.question().multi && !self.on_other() {
                        return self.choose();
                    }
                }
            }
            KeyCode::Enter => return self.choose(),
            KeyCode::Esc => return DialogOutcome::Done(UiResponse::Unavailable),
            _ => {}
        }
        DialogOutcome::Pending
    }
}
