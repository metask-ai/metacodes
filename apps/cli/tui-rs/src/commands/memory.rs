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

#[derive(Clone, Copy, PartialEq, Eq)]
enum Layer {
    User,
    Project,
    Local,
}

impl Layer {
    const fn slot(self) -> &'static str {
        match self {
            Self::User => "user",
            Self::Project => "project",
            Self::Local => "local",
        }
    }

    const fn description(self) -> &'static str {
        match self {
            Self::User => "your global instructions for all projects",
            Self::Project => "project instructions, checked into the repo",
            Self::Local => "private project instructions, gitignored",
        }
    }
}

struct Candidate {
    layer: Layer,
    path: PathBuf,
    editable: bool,
}

fn same_file(a: &Path, b: &Path) -> bool {
    match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
        (Ok(a), Ok(b)) => a == b,
        _ => false,
    }
}

fn chain(home: Option<&Path>, state_root: Option<&Path>, cwd: &str) -> Vec<Candidate> {
    let mut out = Vec::new();
    let mut push = |layer, path, editable| {
        out.push(Candidate {
            layer,
            path,
            editable,
        });
    };
    if let Some(home) = home {
        push(Layer::User, home.join(".claude").join("CLAUDE.md"), true);
    }
    if let Some(root) = state_root {
        push(Layer::User, root.join("AGENTS.md"), true);
    }
    if cwd.is_empty() {
        return out;
    }
    let cwd = Path::new(cwd);
    let mut dirs: Vec<&Path> = cwd.ancestors().collect();
    dirs.reverse();
    for dir in &dirs {
        let editable = *dir == cwd;
        let claude = dir.join("CLAUDE.md");
        let agents = dir.join("AGENTS.md");
        if !same_file(&claude, &agents) {
            push(Layer::Project, claude, editable);
        }
        push(
            Layer::Project,
            dir.join(".claude").join("CLAUDE.md"),
            editable,
        );
        push(Layer::Project, agents, editable);
        push(
            Layer::Project,
            dir.join(".metacodes").join("AGENTS.md"),
            editable,
        );
    }
    for dir in &dirs {
        push(Layer::Local, dir.join("CLAUDE.local.md"), *dir == cwd);
    }
    out
}

fn loaded(path: &Path) -> bool {
    const LIMIT: u64 = 4 * 1024 * 1024;
    if std::fs::metadata(path).map_or(true, |m| m.len() > LIMIT) {
        return false;
    }
    std::fs::read(path).is_ok_and(|bytes| {
        bytes
            .iter()
            .any(|b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
    })
}

fn target_index(chain: &[Candidate], loaded: &[bool], layer: Layer) -> Option<usize> {
    let slots = || {
        chain
            .iter()
            .enumerate()
            .filter(move |(_, c)| c.layer == layer && c.editable)
    };
    slots()
        .find(|(i, _)| loaded[*i])
        .or_else(|| slots().find(|(_, c)| c.path.is_file()))
        .or_else(|| slots().next())
        .map(|(i, _)| i)
}

#[derive(Debug)]
pub struct Row {
    pub slot: Option<&'static str>,
    pub description: &'static str,
    pub path: PathBuf,
    pub exists: bool,
}

pub fn rows(home: Option<&Path>, state_root: Option<&Path>, cwd: &str) -> Vec<Row> {
    let chain = chain(home, state_root, cwd);
    let loaded: Vec<bool> = chain.iter().map(|c| loaded(&c.path)).collect();
    let targets: Vec<usize> = [Layer::User, Layer::Project, Layer::Local]
        .into_iter()
        .filter_map(|layer| target_index(&chain, &loaded, layer))
        .collect();
    chain
        .into_iter()
        .enumerate()
        .filter(|(i, _)| loaded[*i] || targets.contains(i))
        .map(|(i, c)| Row {
            slot: targets.contains(&i).then(|| c.layer.slot()),
            description: c.layer.description(),
            exists: c.path.exists(),
            path: c.path,
        })
        .collect()
}

pub fn listing(home: Option<&Path>, state_root: Option<&Path>, cwd: &str) -> Styled {
    let mut out = Styled::default();
    out.plain("Memory files (edit with: /memory edit <slot>):");
    for row in rows(home, state_root, cwd) {
        let tag = if row.exists { "        " } else { " (new)  " };
        out.line(vec![
            ("  ".into(), Style::default()),
            (format!("{:<8}", row.slot.unwrap_or("")), theme::accent()),
            (format!("{tag}{}", row.path.display()), Style::default()),
        ]);
        out.line(vec![
            ("    ".into(), Style::default()),
            (row.description.to_string(), theme::dim()),
        ]);
    }
    out
}

pub fn edit_target(
    home: Option<&Path>,
    state_root: Option<&Path>,
    cwd: &str,
    slot: &str,
) -> Result<PathBuf, &'static str> {
    let layer = match slot {
        "user" if home.is_none() && state_root.is_none() => return Err("HOME not set"),
        "project" | "local" if cwd.is_empty() => return Err("no cwd"),
        "user" => Layer::User,
        "project" => Layer::Project,
        "local" => Layer::Local,
        _ => return Err("usage: /memory edit <user|project|local>"),
    };
    let chain = chain(home, state_root, cwd);
    let loaded: Vec<bool> = chain.iter().map(|c| loaded(&c.path)).collect();
    target_index(&chain, &loaded, layer)
        .map(|i| chain[i].path.clone())
        .ok_or("usage: /memory edit <user|project|local>")
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    let home = crate::kernel::home_dir();
    let cwd = state.info.cwd.clone();
    if args.is_empty() {
        return listing(home.as_deref(), state.state_root.as_deref(), &cwd).push(state);
    }
    if let Some(rest) = args.strip_prefix("edit")
        && (rest.is_empty() || rest.starts_with(super::NAME_END))
    {
        let slot = rest.trim_matches(super::NAME_END);
        let path = match edit_target(home.as_deref(), state.state_root.as_deref(), &cwd, slot) {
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
