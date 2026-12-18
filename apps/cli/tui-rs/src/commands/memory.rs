use std::path::Path;
use std::path::PathBuf;

use ratatui::style::Style;

use super::Command;
use super::DuringReply;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports::Styled;
use crate::view::theme;

pub const COMMAND: Command = Command {
    name: "memory",
    description: "List or edit memory files",
    takes_args: true,
    run,
    during_reply,
};

pub fn slots(home: Option<&Path>, cwd: &str) -> Vec<(&'static str, PathBuf, &'static str)> {
    let mut out = Vec::new();
    if let Some(home) = home {
        out.push((
            "user",
            home.join(".claude").join("CLAUDE.md"),
            "your global instructions for all projects",
        ));
    }
    if !cwd.is_empty() {
        out.push((
            "project",
            Path::new(cwd).join("CLAUDE.md"),
            "project instructions, checked into the repo",
        ));
        out.push((
            "local",
            Path::new(cwd).join("CLAUDE.local.md"),
            "private project instructions, gitignored",
        ));
    }
    out
}

pub fn listing(home: Option<&Path>, cwd: &str) -> Styled {
    let mut out = Styled::default();
    out.plain("Memory files (edit with: /memory edit <slot>):");
    for (slot, path, desc) in slots(home, cwd) {
        let tag = if path.exists() {
            "        "
        } else {
            " (new)  "
        };
        out.line(vec![
            ("  ".into(), Style::default()),
            (format!("{slot:<8}"), theme::accent()),
            (format!("{tag}{}", path.display()), Style::default()),
        ]);
        out.line(vec![
            ("    ".into(), Style::default()),
            (desc.to_string(), theme::dim()),
        ]);
    }
    out
}

pub fn edit_target(home: Option<&Path>, cwd: &str, slot: &str) -> Result<PathBuf, &'static str> {
    match slot {
        "user" => home
            .map(|h| h.join(".claude").join("CLAUDE.md"))
            .ok_or("HOME not set"),
        "project" | "local" if cwd.is_empty() => Err("no cwd"),
        "project" => Ok(Path::new(cwd).join("CLAUDE.md")),
        "local" => Ok(Path::new(cwd).join("CLAUDE.local.md")),
        _ => Err("usage: /memory edit <user|project|local>"),
    }
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    let home = crate::kernel::home_dir();
    let cwd = state.info.cwd.clone();
    if args.is_empty() {
        return listing(home.as_deref(), &cwd).push(state);
    }
    if let Some(rest) = args.strip_prefix("edit")
        && (rest.is_empty() || rest.starts_with(super::NAME_END))
    {
        let slot = rest.trim_matches(super::NAME_END);
        let path = match edit_target(home.as_deref(), &cwd, slot) {
            Ok(path) => path,
            Err(text) => {
                state.push_result(text);
                return vec![Effect::Redraw];
            }
        };
        let editor = std::env::var("VISUAL")
            .ok()
            .or_else(|| std::env::var("EDITOR").ok())
            .filter(|e| !e.is_empty());
        if editor.is_none() {
            state.push_result(&format!(
                "$VISUAL/$EDITOR not set. File is at:\n  {}",
                path.display()
            ));
            return vec![Effect::Redraw];
        }
        return vec![Effect::ExternalEdit {
            target: crate::app::terminal::EditTarget::Memory(path),
            text: String::new(),
        }];
    }
    state.push_result("Usage: /memory [edit <user|project|local>]");
    vec![Effect::Redraw]
}

fn during_reply(args: &str) -> DuringReply {
    if let Some(rest) = args.strip_prefix("edit")
        && (rest.is_empty() || rest.starts_with(super::NAME_END))
    {
        DuringReply::AfterReply
    } else {
        DuringReply::Now
    }
}
