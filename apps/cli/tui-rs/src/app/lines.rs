use std::io;
use std::io::BufRead;
use std::io::Write;
use std::sync::mpsc;
use std::time::Duration;
use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

use super::Event;
use super::UiState;
use super::answer_queue::AnswerQueue;
use super::dispatch;
use super::run::Pending;
use crate::kernel::Kernel;
use crate::kernel::KernelMsg;
use crate::transcript::CellKind;
use crate::transcript::Transcript;

pub const PROMPT: &str = "> ";
pub const GOODBYE: &str = "Goodbye!\n";
pub const PLAIN_BANNER: &str = "metacodes\nType your message or /help for commands\n\n";
pub const HELP_INTRO: &str = "metacodes understands your codebase, makes edits with your permission, and runs commands from your terminal.\n\n";
const WAIT: Duration = Duration::from_millis(100);

pub enum Recv {
    Msg(KernelMsg),
    Timeout,
    Interrupted,
    Closed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Line {
    Text(String),
    End,
    Interrupted,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ended {
    Goodbye,
    Interrupted,
}

pub trait LineInput {
    fn next_line(&mut self) -> io::Result<Line>;
}

impl<R: BufRead + ?Sized> LineInput for R {
    fn next_line(&mut self) -> io::Result<Line> {
        Ok(match read_line(self)? {
            Some(text) => Line::Text(text),
            None => Line::End,
        })
    }
}

type Answer = io::Result<Option<String>>;

pub struct Interruptible {
    ask: mpsc::Sender<()>,
    answers: mpsc::Receiver<Answer>,
    asked: bool,
    interrupted: Box<dyn FnMut() -> bool>,
}

impl Interruptible {
    pub fn spawn<R: BufRead>(
        open: impl FnOnce() -> R + Send + 'static,
        interrupted: impl FnMut() -> bool + 'static,
    ) -> io::Result<Self> {
        let (ask, asks) = mpsc::channel::<()>();
        let (tell, answers) = mpsc::channel::<Answer>();
        std::thread::Builder::new()
            .name("line-input".into())
            .spawn(move || {
                let mut input = open();
                while asks.recv().is_ok() {
                    let answer = read_line(&mut input);
                    let more = matches!(answer, Ok(Some(_)));
                    if tell.send(answer).is_err() || !more {
                        break;
                    }
                }
            })?;
        Ok(Self {
            ask,
            answers,
            asked: false,
            interrupted: Box::new(interrupted),
        })
    }

    fn settle(&mut self, answer: Answer) -> io::Result<Line> {
        let deadline = Instant::now() + WAIT;
        loop {
            if (self.interrupted)() {
                return Ok(Line::Interrupted);
            }
            if Instant::now() >= deadline {
                return answer.map(|_| Line::End);
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

impl LineInput for Interruptible {
    fn next_line(&mut self) -> io::Result<Line> {
        if !self.asked {
            (self.interrupted)();
            self.asked = self.ask.send(()).is_ok();
        }
        loop {
            if (self.interrupted)() {
                return Ok(Line::Interrupted);
            }
            match self.answers.recv_timeout(WAIT) {
                Ok(Ok(Some(text))) => {
                    self.asked = false;
                    return Ok(Line::Text(text));
                }
                Ok(answer) => {
                    self.asked = false;
                    return self.settle(answer);
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => return self.settle(Ok(None)),
            }
        }
    }
}

pub fn draws_tui(stdin_tty: bool, term: Option<&str>) -> bool {
    stdin_tty && term != Some("dumb")
}

#[derive(Debug, Default)]
pub struct Accumulator {
    buffer: String,
    in_block: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Done,
    More,
}

impl Accumulator {
    pub fn feed_line(&mut self, line: &str) -> Status {
        let trimmed = line.trim_end_matches([' ', '\t', '\r']);
        if trimmed == "\"\"\"" {
            if self.in_block {
                self.in_block = false;
                return Status::Done;
            }
            self.in_block = true;
            return Status::More;
        }
        if self.in_block {
            self.buffer.push_str(line);
            self.buffer.push('\n');
            return Status::More;
        }
        if let Some(head) = trimmed.strip_suffix('\\') {
            self.buffer.push_str(head);
            self.buffer.push('\n');
            return Status::More;
        }
        self.buffer.push_str(line);
        Status::Done
    }

    pub fn finish(&mut self) -> String {
        self.in_block = false;
        std::mem::take(&mut self.buffer)
    }
}

pub fn help_report(state: &UiState, cols: u16) -> String {
    let mut out = String::from(HELP_INTRO);
    command_list(
        &mut out,
        crate::composer::complete::TABLE.iter(),
        "Commands",
        state.preview,
    );
    command_list(&mut out, state.skill_rows.iter(), "Skills", state.preview);
    out.push_str("Shortcuts\n");
    for line in crate::view::shortcut_lines(state.newline.current(), cols) {
        out.push_str(&crate::view::theme::fold_ascii(&line));
        out.push('\n');
    }
    out
}

fn command_list<'a>(
    out: &mut String,
    rows: impl Iterator<Item = &'a crate::composer::complete::SlashCmd> + Clone,
    title: &str,
    preview: u64,
) {
    use unicode_width::UnicodeWidthStr;
    let shown: Vec<_> = rows.filter(|c| c.listed(preview)).collect();
    if shown.is_empty() {
        return;
    }
    let head = |c: &crate::composer::complete::SlashCmd| {
        if c.hint.is_empty() {
            c.name.to_string()
        } else {
            format!("{} {}", c.name, c.hint)
        }
    };
    let width = shown.iter().map(|c| head(c).width()).max().unwrap_or(0);
    out.push_str(title);
    out.push('\n');
    for c in shown {
        let h = head(c);
        out.push_str(&format!(
            "  {h}{}{}\n",
            " ".repeat(width + 2 - h.width()),
            c.desc
        ));
    }
    out.push('\n');
}

pub fn skills_report(
    dialog: &crate::app::skills::SkillsDialog,
    state_root: Option<&str>,
) -> String {
    let unbound = dialog
        .unbound
        .as_deref()
        .map(|why| format!("{}\n", crate::app::skills::unbound_notice(why)))
        .unwrap_or_default();
    unbound + &skills_list(dialog, state_root)
}

fn skills_list(dialog: &crate::app::skills::SkillsDialog, state_root: Option<&str>) -> String {
    let Some(catalog) = &dialog.catalog else {
        return "Skills unavailable (catalog not loaded; run with METACODES_LOG=warn for the reason)\n"
            .to_string();
    };
    if catalog.skills.is_empty() && catalog.issue_count == 0 {
        return format!(
            "No skills installed. Put <name>/SKILL.md under any of:\n  {}  ~/.agents/skills  ~/.claude/skills  ~/.codex/skills\n  <project>/.metacodes/skills  .agents/skills  .claude/skills  .codex/skills\n",
            state_root.map_or_else(
                || "~/.metacodes/skills".to_string(),
                |root| std::path::Path::new(root)
                    .join("skills")
                    .display()
                    .to_string()
            )
        );
    }
    let mut out = format!("Skills ({}):\n", catalog.skills.len());
    for (i, skill) in catalog.skills.iter().enumerate() {
        let scope = match skill.scope.as_str() {
            "personal" => "user",
            other => other,
        };
        let flags = if skill.user_invocable {
            ""
        } else {
            " [model only]"
        };
        let state = dialog
            .initial
            .get(i)
            .copied()
            .unwrap_or(crate::app::skills::SkillState::On);
        let over = match state {
            crate::app::skills::SkillState::On => String::new(),
            other => format!(" · {}", other.wire()),
        };
        out.push_str(&format!(
            "  /{} ({scope}{flags}{over}) {}\n",
            skill.name,
            one_line(&skill.description, 96)
        ));
    }
    if catalog.issue_count != 0 {
        out.push_str(&format!("Not loaded ({}):\n", catalog.issue_count));
        for issue in &catalog.issues {
            out.push_str(&format!("  {issue}\n"));
        }
    }
    out
}

fn one_line(text: &str, max: usize) -> String {
    let mut out = String::new();
    for word in text.split_whitespace() {
        let need = word.len() + usize::from(!out.is_empty());
        if out.len() + need > max {
            if !out.is_empty() && out.len() < max {
                out.push(' ');
            }
            for c in word.chars() {
                if out.len() + c.len_utf8() > max {
                    break;
                }
                out.push(c);
            }
            break;
        }
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(word);
    }
    out
}

const MODEL_INSTEAD: &str =
    "Switch with /model use <model-id>, or start metacodes with --model <model-id>.";
const LOGIN_INSTEAD: &str = "Sign in from a shell with metacodes login, or metacodes login --provider <name> for a provider.";
const TRANSCRIPT_INSTEAD: &str = "The conversation is printed above as it happens.";
const TEAMWORK_REQUEST_INSTEAD: &str = "Run it from a full-screen terminal, or run metacodes --preview teamwork run --request-file <file> --approve.";
const TEAMWORK_INSTEAD: &str =
    "Its proposal was rejected; start it again where the full screen can show the proposal.";

fn needs_full_screen(what: &str, instead: &str) -> String {
    format!(
        "{what} needs the full-screen interface, which is off when input is piped or TERM=dumb. {instead}"
    )
}

fn full_screen_only(state: &UiState, line: &str) -> Option<String> {
    use crate::commands::model;
    let slash = crate::commands::slash(line)?;
    match slash.name {
        "model" => match model::parse(slash.args) {
            model::Query::Pick(_) => Some(needs_full_screen("/model", MODEL_INSTEAD)),
            _ => None,
        },
        "login" => match super::login::parse_args(slash.args) {
            super::login::LoginParse::Ok(_) => Some(needs_full_screen("/login", LOGIN_INSTEAD)),
            _ => None,
        },
        "teamwork"
            if state.preview & super::preview::TEAMWORK != 0
                && !slash.args.is_empty()
                && matches!(
                    crate::commands::teamwork::parse(slash.args),
                    crate::commands::teamwork::Invocation::Request(_)
                ) =>
        {
            Some(needs_full_screen("/teamwork", TEAMWORK_REQUEST_INSTEAD))
        }
        "transcript" if slash.args.is_empty() => {
            Some(needs_full_screen("/transcript", TRANSCRIPT_INSTEAD))
        }
        "memory" => {
            let slot = slash.args.strip_prefix("edit")?;
            if !slot.is_empty() && !slot.starts_with(crate::commands::NAME_END) {
                return None;
            }
            let home = crate::kernel::home_dir();
            let path = crate::commands::memory::edit_target(
                home.as_deref(),
                state.state_root.as_deref(),
                &state.info.cwd,
                crate::commands::trim_line(slot),
            )
            .ok()?;
            Some(needs_full_screen(
                "/memory edit",
                &format!("Edit the file directly: {}", path.display()),
            ))
        }
        _ => None,
    }
}

pub struct LineMode<'a, K: Kernel> {
    pub state: &'a mut UiState,
    pub kernel: &'a mut K,
    pub width: u16,
    printed: usize,
    answers: Option<(&'a mut AnswerQueue, &'a mut dyn Write)>,
}

impl<'a, K: Kernel> LineMode<'a, K> {
    pub fn new(state: &'a mut UiState, kernel: &'a mut K, width: u16) -> Self {
        let printed = state.transcript.cells().len();
        Self {
            state,
            kernel,
            width,
            printed,
            answers: None,
        }
    }

    pub fn answering(mut self, queue: &'a mut AnswerQueue, notes: &'a mut dyn Write) -> Self {
        self.answers = Some((queue, notes));
        self
    }

    pub fn banner(&self, stdout_tty: bool, out: &mut dyn Write) -> io::Result<()> {
        if !stdout_tty {
            return out.write_all(PLAIN_BANNER.as_bytes());
        }
        let mut t = Transcript::new();
        for cell in self.state.transcript.cells() {
            t.push_cell(cell.clone());
        }
        let mut rows: Vec<String> = t
            .plain_lines(self.width)
            .into_iter()
            .map(|l| l.trim_end().to_string())
            .collect();
        while rows.last().is_some_and(String::is_empty) {
            rows.pop();
        }
        for line in rows {
            writeln!(out, "{}", inert(&line))?;
        }
        writeln!(out)
    }

    pub fn run(
        &mut self,
        input: &mut dyn LineInput,
        out: &mut dyn Write,
        recv: &mut dyn FnMut(Duration) -> Recv,
    ) -> io::Result<Ended> {
        let ended = self.converse(input, out, recv)?;
        if ended == Ended::Interrupted {
            out.write_all(b"\n")?;
        }
        out.flush()?;
        Ok(ended)
    }

    fn converse(
        &mut self,
        input: &mut dyn LineInput,
        out: &mut dyn Write,
        recv: &mut dyn FnMut(Duration) -> Recv,
    ) -> io::Result<Ended> {
        loop {
            out.write_all(PROMPT.as_bytes())?;
            out.flush()?;
            let line = match input.next_line()? {
                Line::Text(line) => line,
                Line::End => {
                    out.write_all(GOODBYE.as_bytes())?;
                    return Ok(Ended::Goodbye);
                }
                Line::Interrupted => return Ok(Ended::Interrupted),
            };
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if trimmed == "/help" {
                out.write_all(inert(&help_report(self.state, self.width)).as_bytes())?;
                continue;
            }
            if let Some(guidance) = full_screen_only(self.state, trimmed) {
                self.state.echo_user(trimmed);
                self.state.transcript.push(CellKind::ResultWarn, &guidance);
                self.flush_cells(out, false)?;
                continue;
            }
            let text = if crate::commands::is_command_line(trimmed) {
                trimmed.to_string()
            } else {
                let mut acc = Accumulator::default();
                let mut status = acc.feed_line(&line);
                while status == Status::More {
                    match input.next_line()? {
                        Line::Text(next) => status = acc.feed_line(&next),
                        Line::End => break,
                        Line::Interrupted => return Ok(Ended::Interrupted),
                    }
                }
                acc.finish()
            };
            let quit = self.submit(text, recv);
            self.close_full_screen();
            self.flush_cells(out, quit)?;
            if let Some(dialog) = self.state.skills_dialog.take() {
                let root = self
                    .state
                    .state_root
                    .as_ref()
                    .map(|p| p.to_string_lossy().into_owned());
                out.write_all(inert(&skills_report(&dialog, root.as_deref())).as_bytes())?;
            }
            if let Some(picker) = self.state.resume_picker.take() {
                out.write_all(inert(&super::sessions::report(&picker)).as_bytes())?;
            }
            if quit {
                out.write_all(GOODBYE.as_bytes())?;
                return Ok(Ended::Goodbye);
            }
        }
    }

    fn submit(&mut self, text: String, recv: &mut dyn FnMut(Duration) -> Recv) -> bool {
        let mut pending = Pending::default();
        let fx = super::submit(self.state, text);
        self.apply(fx, &mut pending);
        loop {
            self.answer_dialog(&mut pending);
            if pending.quit || !self.state.is_generating() {
                return pending.quit;
            }
            let fx = match recv(WAIT) {
                Recv::Msg(KernelMsg::LeanWait(true)) => {
                    self.state
                        .transcript
                        .push(CellKind::Notice, super::LEAN_WAIT_VERB);
                    dispatch(
                        self.state,
                        Event::Kernel(KernelMsg::LeanWait(true)),
                        Instant::now(),
                    )
                }
                Recv::Msg(msg) => dispatch(self.state, Event::Kernel(msg), Instant::now()),
                Recv::Timeout => dispatch(self.state, Event::Tick, Instant::now()),
                Recv::Interrupted => vec![super::Effect::Abort],
                Recv::Closed => return true,
            };
            self.apply(fx, &mut pending);
        }
    }

    fn close_full_screen(&mut self) {
        let mut said = Vec::new();
        if self.state.picker.take().is_some() {
            said.push(needs_full_screen("/model", MODEL_INSTEAD));
        }
        self.state.metask_kept = None;
        let login = self.state.login_dialog.take().is_some();
        if self.state.metask_dialog.take().is_some() || login {
            said.push(needs_full_screen("/login", LOGIN_INSTEAD));
        }
        if self.state.viewer.take().is_some() {
            said.push(needs_full_screen("/transcript", TRANSCRIPT_INSTEAD));
        }
        if self
            .state
            .teamwork
            .as_ref()
            .is_some_and(super::teamwork::Pending::shows_dialog)
        {
            let reject = KeyEvent::new(KeyCode::Char('c'), KeyModifiers::CONTROL);
            if let Some(fx) = super::teamwork::key(self.state, reject) {
                self.apply(fx, &mut Pending::default());
            }
            said.push(needs_full_screen("/teamwork", TEAMWORK_INSTEAD));
        }
        for text in said {
            self.state.transcript.push(CellKind::ResultWarn, &text);
        }
    }

    fn apply(&mut self, fx: Vec<super::Effect>, pending: &mut Pending) {
        super::run::apply_all(self.state, fx, self.kernel, pending);
        while !pending.quit && !pending.after_frame.is_empty() {
            let held = std::mem::take(&mut pending.after_frame);
            super::run::apply_all(self.state, held, self.kernel, pending);
        }
    }

    fn answer_dialog(&mut self, pending: &mut Pending) {
        let Some(dialog) = self.state.dialog.take() else {
            return;
        };
        let response = match &mut self.answers {
            Some((queue, notes)) => {
                let answered = queue.answer(&dialog);
                if let Some(note) = answered.note {
                    let _ = writeln!(notes, "{}", inert(&note)).and_then(|()| notes.flush());
                }
                answered.response
            }
            None => dialog.cancel_response(),
        };
        super::run::apply_all(
            self.state,
            vec![super::Effect::Answer(response)],
            self.kernel,
            pending,
        );
    }

    fn flush_cells(&mut self, out: &mut dyn Write, quitting: bool) -> io::Result<()> {
        let cells = self.state.transcript.cells();
        let mut t = Transcript::new();
        for cell in &cells[self.printed.min(cells.len())..] {
            let goodbye =
                quitting && cell.kind == CellKind::CommandResult && cell.text == GOODBYE.trim_end();
            if cell.kind == CellKind::User || goodbye {
                continue;
            }
            t.push_cell(cell.clone());
        }
        self.printed = cells.len();
        for line in t.plain_lines(self.width) {
            writeln!(out, "{}", inert(line.trim_end()))?;
        }
        out.flush()
    }
}

pub(crate) fn inert(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    crate::transcript::tool_card::append_printable(&mut out, line);
    out
}

fn read_line<R: BufRead + ?Sized>(input: &mut R) -> io::Result<Option<String>> {
    let mut line = String::new();
    if input.read_line(&mut line)? == 0 {
        return Ok(None);
    }
    if line.ends_with('\n') {
        line.pop();
        if line.ends_with('\r') {
            line.pop();
        }
    }
    Ok(Some(line))
}
