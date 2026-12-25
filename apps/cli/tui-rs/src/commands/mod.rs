pub mod add_dir;
mod agents_cmd;
pub mod clear;
mod compact;
pub mod effort;
mod exit;
mod feedback_cmd;
mod goal;
mod help;
mod hooks;
mod login;
pub mod logout;
pub mod macros;
mod mcp;
pub mod memory;
mod mode;
pub mod model;
mod permissions;
mod release;
mod resume;
mod retry;
mod rewind;
mod skills_cmd;
mod status;
pub mod teamwork;
pub mod terminal_setup;
mod transcript;

use crate::app::Effect;
use crate::app::UiState;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DuringReply {
    Now,
    NextTurn,
    AfterReply,
}

pub struct Command {
    pub name: &'static str,
    pub description: &'static str,
    pub takes_args: bool,
    pub run: fn(&mut UiState, &str) -> Vec<Effect>,
    pub during_reply: fn(&str) -> DuringReply,
}

pub fn now(_args: &str) -> DuringReply {
    DuringReply::Now
}

pub fn next_turn(_args: &str) -> DuringReply {
    DuringReply::NextTurn
}

pub fn after_reply(_args: &str) -> DuringReply {
    DuringReply::AfterReply
}

pub fn now_without_args(args: &str) -> DuringReply {
    if args.is_empty() {
        DuringReply::Now
    } else {
        DuringReply::AfterReply
    }
}

pub fn asks_to_exit(line: &str) -> bool {
    trim_line(line) == "exit" || slash(line).is_some_and(|s| s.name == "exit" && s.args.is_empty())
}

pub fn during_reply(line: &str, is_skill: impl FnOnce(&str) -> bool) -> Option<DuringReply> {
    let trimmed = trim_line(line);
    if trimmed == "exit" {
        return Some(DuringReply::AfterReply);
    }
    if trimmed == "?" {
        return Some(DuringReply::Now);
    }
    let Slash { name, args, .. } = slash(trimmed)?;
    match find(name) {
        Some(command) if !command.takes_args && !args.is_empty() => Some(DuringReply::Now),
        Some(command) => Some((command.during_reply)(args)),
        None if is_skill(name) => Some(DuringReply::AfterReply),
        None => None,
    }
}

pub const REGISTRY: &[Command] = &[
    add_dir::COMMAND,
    agents_cmd::COMMAND,
    feedback_cmd::BUG,
    clear::COMMAND,
    macros::COMMIT,
    compact::COMMAND,
    effort::COMMAND,
    exit::COMMAND,
    feedback_cmd::FEEDBACK,
    goal::COMMAND,
    help::COMMAND,
    hooks::COMMAND,
    macros::INIT,
    login::COMMAND,
    logout::COMMAND,
    mcp::COMMAND,
    memory::COMMAND,
    mode::COMMAND,
    model::COMMAND,
    permissions::COMMAND,
    release::COMMAND,
    resume::COMMAND,
    retry::COMMAND,
    macros::REVIEW,
    rewind::COMMAND,
    skills_cmd::COMMAND,
    status::COMMAND,
    teamwork::COMMAND,
    terminal_setup::COMMAND,
    transcript::COMMAND,
];

const fn same(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut i = 0;
    while i < a.len() {
        if a[i] != b[i] {
            return false;
        }
        i += 1;
    }
    true
}

const fn registered(slash_name: &str) -> Option<&'static Command> {
    let Some((b'/', name)) = slash_name.as_bytes().split_first() else {
        return None;
    };
    let mut i = 0;
    while i < REGISTRY.len() {
        if same(REGISTRY[i].name.as_bytes(), name) {
            return Some(&REGISTRY[i]);
        }
        i += 1;
    }
    None
}

const fn advertised_commands_run() -> bool {
    let table = crate::composer::complete::TABLE;
    let mut i = 0;
    while i < table.len() {
        let Some(cmd) = registered(table[i].name) else {
            return false;
        };
        if table[i].takes_args() != cmd.takes_args {
            return false;
        }
        i += 1;
    }
    true
}

const _: () = assert!(advertised_commands_run());

pub fn find(name: &str) -> Option<&'static Command> {
    REGISTRY.iter().find(|c| c.name == name)
}

pub fn invocation_name(name: &str) -> bool {
    if name.is_empty() || name.len() > 128 {
        return false;
    }
    name.chars().enumerate().all(|(i, c)| {
        if c.is_ascii() {
            c.is_ascii_alphanumeric() || c == '_' || (i > 0 && (c == ':' || c == '-'))
        } else {
            u32::from(c) > 0x9f && !unicode_space_or_format(c)
        }
    })
}

fn unicode_space_or_format(c: char) -> bool {
    matches!(
        u32::from(c),
        0xa0 | 0xad
            | 0x1680
            | 0x180e
            | 0x2000..=0x200f
            | 0x2028..=0x202f
            | 0x205f..=0x206f
            | 0x3000
            | 0xfeff
    )
}

pub struct Slash<'a> {
    pub line: &'a str,
    pub name: &'a str,
    pub args: &'a str,
}

pub const NAME_END: [char; 4] = [' ', '\t', '\r', '\n'];

pub fn trim_line(line: &str) -> &str {
    line.trim_matches(NAME_END)
}

pub fn slash(line: &str) -> Option<Slash<'_>> {
    let line = trim_line(line);
    let rest = line.strip_prefix('/')?;
    let end = name_end(rest);
    let name = &rest[..end];
    if !invocation_name(name) {
        return None;
    }
    Some(Slash {
        line,
        name,
        args: trim_line(&rest[end..]),
    })
}

fn name_end(rest: &str) -> usize {
    rest.find(NAME_END).unwrap_or(rest.len())
}

pub fn is_command_line(line: &str) -> bool {
    slash(line).is_some()
}

pub fn dispatch(state: &mut UiState, line: &str) -> Option<Vec<Effect>> {
    let trimmed = trim_line(line);
    if trimmed == "exit" {
        return Some(run(state, trimmed, exit::COMMAND.run, ""));
    }
    if trimmed == "?" {
        let report = crate::view::shortcut_lines(state.newline.current(), state.width).join("\n");
        state.echo_user(trimmed);
        state.push_result(&report);
        return Some(vec![Effect::Redraw]);
    }
    let Slash {
        name: verb, args, ..
    } = slash(trimmed)?;
    let command = find(verb)?;
    if !command.takes_args && !args.is_empty() {
        state.echo_user(trimmed);
        state.push_result(&format!("/{verb} takes no arguments"));
        return Some(vec![Effect::Redraw]);
    }
    if reaches_model(verb, args)
        && let Some(fx) = crate::app::refuse_unbound(state, trimmed)
    {
        return Some(fx);
    }
    Some(run(state, trimmed, command.run, args))
}

pub fn unregistered_hint(
    line: &str,
    preview: u64,
    is_skill: impl FnOnce(&str) -> bool,
) -> Option<String> {
    let rest = trim_line(line).strip_prefix('/')?;
    let name = &rest[..name_end(rest)];
    if !invocation_name(name) || find(name).is_some() || is_skill(name) {
        return None;
    }
    let head = format!("/{name}");
    let sent = format!("{head} is not a registered command or skill, so it was sent as a message.");
    Some(match closest_command(&head, preview) {
        Some(suggestion) => format!("{sent} Did you mean {suggestion}?"),
        None => sent,
    })
}

fn reaches_model(verb: &str, args: &str) -> bool {
    match verb {
        "retry" | "init" | "commit" | "review" | "compact" => true,
        "goal" => args.split_whitespace().next() == Some("run"),
        _ => false,
    }
}

pub fn closest_command(query: &str, preview: u64) -> Option<String> {
    let needle = query.strip_prefix('/')?;
    if needle.is_empty() {
        return None;
    }
    let mut best = None;
    let mut best_rank = (3, 0);
    for command in crate::composer::complete::TABLE {
        if !command.listed(preview) {
            continue;
        }
        let Some(distance) = edit_distance(needle, &command.name[1..]) else {
            continue;
        };
        let rank = (distance, needle.len().abs_diff(command.name.len() - 1));
        if distance == 0 || rank >= best_rank || distance >= needle.len() {
            continue;
        }
        best = Some(command.name.to_string());
        best_rank = rank;
    }
    best
}

pub fn edit_distance(a: &str, b: &str) -> Option<usize> {
    const MAX: usize = 48;
    let a: Vec<u8> = a.bytes().map(|c| c.to_ascii_lowercase()).collect();
    let b: Vec<u8> = b.bytes().map(|c| c.to_ascii_lowercase()).collect();
    if a.len() > MAX || b.len() > MAX {
        return None;
    }
    let mut d = vec![vec![0usize; b.len() + 1]; a.len() + 1];
    for (j, cell) in d[0].iter_mut().enumerate() {
        *cell = j;
    }
    for i in 1..=a.len() {
        d[i][0] = i;
        for j in 1..=b.len() {
            let cost = usize::from(a[i - 1] != b[j - 1]);
            let mut v = (d[i - 1][j] + 1)
                .min(d[i][j - 1] + 1)
                .min(d[i - 1][j - 1] + cost);
            if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                v = v.min(d[i - 2][j - 2] + 1);
            }
            d[i][j] = v;
        }
    }
    Some(d[a.len()][b.len()])
}

fn run(
    state: &mut UiState,
    line: &str,
    handler: fn(&mut UiState, &str) -> Vec<Effect>,
    args: &str,
) -> Vec<Effect> {
    state.echo_user(line);
    handler(state, args)
}
