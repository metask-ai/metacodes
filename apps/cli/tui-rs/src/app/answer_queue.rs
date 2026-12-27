use std::collections::VecDeque;
use std::ffi::OsString;
use std::io;
use std::path::Path;

use super::dialog::Dialog;
use crate::kernel::UiResponse;
use crate::kernel::event::AskQuestion;
use crate::kernel::event::PermissionChoice;

pub const ENV: &str = "METACODES_ANSWERS";
const MAX_ANSWERS: usize = 256;
const MAX_ANSWER_LEN: usize = 512;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AnswerQueue {
    answers: VecDeque<String>,
}

pub struct Answered {
    pub response: UiResponse,
    pub note: Option<String>,
}

impl AnswerQueue {
    pub fn parse(source: &str) -> Self {
        let answers = source
            .split('\n')
            .map(|raw| raw.trim_matches([' ', '\t', '\r']))
            .filter(|line| !line.is_empty())
            .take(MAX_ANSWERS)
            .map(|line| line[..line.floor_char_boundary(MAX_ANSWER_LEN)].to_string())
            .collect();
        Self { answers }
    }

    pub fn load(path: &Path) -> io::Result<Self> {
        let bytes = std::fs::read(path)?;
        Ok(Self::parse(&String::from_utf8_lossy(&bytes)))
    }

    pub fn from_env(value: Option<OsString>) -> Option<Result<Self, String>> {
        let path = value?;
        Some(
            Self::load(Path::new(&path))
                .map_err(|e| format!("cannot read {ENV} {}: {e}", Path::new(&path).display())),
        )
    }

    pub fn pop(&mut self) -> Option<String> {
        self.answers.pop_front()
    }

    pub fn answer(&mut self, dialog: &Dialog) -> Answered {
        match dialog {
            Dialog::Permission(d) => {
                let tool = &super::dialog::permission_tool_label(&d.request.tool);
                let (choice, note) = match self.pop() {
                    Some(answer) => {
                        let allowed =
                            matches!(answer.as_bytes().first(), Some(b'y' | b'Y' | b'a' | b'A'));
                        let verdict = if allowed { "allowed" } else { "denied" };
                        (
                            if allowed {
                                PermissionChoice::AllowOnce
                            } else {
                                PermissionChoice::DenyOnce
                            },
                            format!("[Permission] {tool}: queued answer '{answer}' -> {verdict}"),
                        )
                    }
                    None => (
                        PermissionChoice::DenyOnce,
                        format!("[Permission] {tool}: answer queue used up -> denied"),
                    ),
                };
                let note = match d.reason_text() {
                    Some(reason) => format!("{note} ({reason})"),
                    None => note,
                };
                Answered {
                    response: d.respond(choice),
                    note: Some(note),
                }
            }
            Dialog::Ask(d) => Answered {
                response: UiResponse::Answers(
                    d.questions
                        .iter()
                        .map(|q| match self.pop() {
                            Some(picked) => resolve(&picked, q),
                            None => q.options.iter().take(1).map(|o| o.label.clone()).collect(),
                        })
                        .collect(),
                ),
                note: None,
            },
        }
    }
}

fn option_number(text: &str, q: &AskQuestion) -> Option<usize> {
    text.parse::<usize>()
        .ok()
        .filter(|n| (1..=q.options.len()).contains(n))
}

fn resolve(picked: &str, q: &AskQuestion) -> Vec<String> {
    if q.multi {
        let chosen: Option<Vec<String>> = picked
            .split(',')
            .map(|token| token.trim_matches([' ', '\t']))
            .filter(|token| !token.is_empty())
            .map(|token| option_number(token, q).map(|n| q.options[n - 1].label.clone()))
            .collect();
        return match chosen {
            Some(labels) if !labels.is_empty() => labels,
            _ => vec![picked.to_string()],
        };
    }
    if let Some(n) = option_number(picked, q) {
        return vec![q.options[n - 1].label.clone()];
    }
    vec![picked.to_string()]
}
