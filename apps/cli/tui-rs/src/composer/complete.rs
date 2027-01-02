use std::path::Path;

use crate::path_style::PathStyle;

pub use super::catalog::TABLE;

pub const SLASH_MENU_MAX_ROWS: usize = 10;
pub const AT_MENU_MAX_ROWS: usize = 10;
pub const PATH_CANDIDATES_MAX: usize = 50;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Args {
    None,
    Optional,
    Required,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Desc {
    Key(&'static str),
    Raw(&'static str),
}

impl Desc {
    pub fn shown(self) -> &'static str {
        match self {
            Self::Key(english) => crate::l10n::here(english),
            Self::Raw(text) => text,
        }
    }

    pub const fn english(self) -> &'static str {
        match self {
            Self::Key(s) | Self::Raw(s) => s,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SlashCmd {
    pub name: &'static str,
    pub desc: Desc,
    pub hint: &'static str,
    pub args: Args,
    pub hidden: bool,
    pub arg_of: &'static str,
    pub needs_preview: u64,
}

impl SlashCmd {
    pub const fn takes_args(&self) -> bool {
        !matches!(self.args, Args::None)
    }

    pub const fn requires_args(&self) -> bool {
        matches!(self.args, Args::Required)
    }

    pub fn enabled(&self, preview: u64) -> bool {
        preview & self.needs_preview == self.needs_preview
    }

    pub fn listed(&self, preview: u64) -> bool {
        !self.hidden && self.enabled(preview)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Completion {
    pub candidates: Vec<String>,
    pub replace_start: usize,
    pub path: bool,
    pub prefix: String,
    pub quoted: bool,
}

fn is_ws(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r')
}

pub fn slash_query(line: &str) -> Option<&str> {
    let trimmed = line.trim_start_matches(is_ws);
    if !trimmed.starts_with('/') || trimmed.contains(['\n', '\r']) {
        return None;
    }
    Some(trimmed)
}

pub fn fold(text: &str) -> String {
    text.chars()
        .filter(|&c| !is_ws(c) && c != '-' && c != '_')
        .flat_map(char::to_lowercase)
        .collect()
}

fn match_tier(cmd: &SlashCmd, query: &str) -> u8 {
    if !cmd.arg_of.is_empty() {
        let Some(rest) = query.strip_prefix(cmd.arg_of) else {
            return 0;
        };
        if rest.is_empty() {
            return 1;
        }
        if !rest.starts_with(is_ws) {
            return 0;
        }
        let arg_query = fold(rest);
        let cmd_arg = fold(cmd.name.strip_prefix(cmd.arg_of).unwrap_or(""));
        if cmd_arg.starts_with(&arg_query) {
            return 1;
        }
        if arg_query.len() >= 2 && cmd_arg.contains(&arg_query) {
            return 2;
        }
        return 0;
    }
    if query.contains(is_ws) {
        return 0;
    }
    if cmd.hidden {
        return u8::from(cmd.name == query);
    }
    if cmd.name.starts_with(query) {
        return 1;
    }
    let needle = &query[1..];
    if needle.len() >= 2
        && cmd.name[1..]
            .to_ascii_lowercase()
            .contains(&needle.to_ascii_lowercase())
    {
        return 2;
    }
    0
}

pub fn slash_matches(line: &str) -> Vec<&'static SlashCmd> {
    let Some(query) = slash_query(line) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for tier in [1, 2] {
        out.extend(TABLE.iter().filter(|c| match_tier(c, query) == tier));
    }
    out
}

pub fn slash_matches_with(line: &str, extra: &[SlashCmd]) -> Vec<SlashCmd> {
    let Some(query) = slash_query(line) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for tier in [1, 2] {
        out.extend(
            TABLE
                .iter()
                .chain(extra.iter())
                .filter(|c| match_tier(c, query) == tier)
                .copied(),
        );
    }
    out
}

pub fn mode_argument_matches(line: &str) -> Vec<SlashCmd> {
    let Some(query) = slash_query(line) else {
        return Vec::new();
    };
    if !query.starts_with("/mode ") {
        return Vec::new();
    }
    let mut out = Vec::new();
    for tier in [1, 2] {
        out.extend(
            crate::permission_mode::MODE_ARGS
                .iter()
                .filter(|c| match_tier(c, query) == tier)
                .copied(),
        );
    }
    out
}

pub fn slash_menu_open(line: &str) -> bool {
    !slash_matches(line).is_empty()
}

pub fn slash_line(cmd: &SlashCmd) -> String {
    if cmd.takes_args() {
        format!("{} ", cmd.name)
    } else {
        cmd.name.to_string()
    }
}

pub fn token_start(upto: &str) -> usize {
    token_start_in(upto, false)
}

fn shell_token_start(upto: &str) -> usize {
    token_start_in(upto, true)
}

fn token_start_in(upto: &str, word_quote: bool) -> usize {
    let mut start = 0;
    let mut in_quote = false;
    for (i, c) in upto.char_indices() {
        if c == '\n' || c == '\r' {
            start = i + 1;
            in_quote = false;
        } else if in_quote {
            in_quote = c != '"';
        } else if c == ' ' || c == '\t' {
            start = i + c.len_utf8();
        } else if c == '"'
            && ((word_quote && i == start) || (i == start + 1 && upto[start..].starts_with('@')))
        {
            in_quote = true;
        }
    }
    start
}

pub fn path_text(prefix: &str, name: &str, quoted: bool, close: bool) -> String {
    let full = format!("{prefix}{name}");
    if !quoted && !full.contains(char::is_whitespace) {
        return full;
    }
    let mut out = format!("\"{full}");
    if close {
        out.push('"');
    }
    out
}

pub fn at_menu_active(line: &str, cursor: usize) -> bool {
    let upto = &line[..cursor.min(line.len())];
    upto[token_start(upto)..].starts_with('@')
}

pub fn compute(line: &str, cursor: usize, cwd: &Path, preview: u64) -> Completion {
    let cursor = cursor.min(line.len());
    let upto = &line[..cursor];
    let trimmed = upto.trim_start_matches(is_ws);
    if trimmed.starts_with('/') && !trimmed.contains(' ') {
        let start = upto.len() - trimmed.len();
        let candidates = TABLE
            .iter()
            .filter(|c| {
                c.enabled(preview)
                    && !(c.hidden && c.name != trimmed)
                    && c.name.starts_with(trimmed)
            })
            .map(|c| c.name.to_string())
            .collect();
        return Completion {
            candidates,
            replace_start: start,
            path: false,
            prefix: String::new(),
            quoted: false,
        };
    }
    let tok_start = token_start(upto);
    let token = &upto[tok_start..];
    if token.is_empty() {
        return Completion {
            candidates: Vec::new(),
            replace_start: cursor,
            path: false,
            prefix: String::new(),
            quoted: false,
        };
    }
    if let Some(path) = token.strip_prefix('@') {
        return path_candidates(cwd, path, tok_start + 1);
    }
    path_candidates(cwd, token, tok_start)
}

pub fn at_candidates(line: &str, cursor: usize, cwd: &Path, preview: u64) -> Completion {
    let cursor = cursor.min(line.len());
    compute(&line[..cursor], cursor, cwd, preview)
}

fn path_candidates(cwd: &Path, raw: &str, path_start: usize) -> Completion {
    let (quoted, inner) = match raw.strip_prefix('"') {
        Some(rest) => (true, rest),
        None => (false, raw),
    };
    let inner = if quoted {
        inner.strip_suffix('"').unwrap_or(inner)
    } else {
        inner
    };
    let (dir, base) = match PathStyle::HOST.last_separator(inner) {
        Some(s) => (&inner[..=s], &inner[s + 1..]),
        None => ("", inner),
    };
    let dir_path = if Path::new(dir).is_absolute() {
        Path::new(dir).to_path_buf()
    } else {
        cwd.join(dir)
    };
    let mut candidates = Vec::new();
    if let Ok(entries) = std::fs::read_dir(&dir_path) {
        let mut names: Vec<(String, bool)> = entries
            .filter_map(Result::ok)
            .filter_map(|e| {
                let name = e.file_name().into_string().ok()?;
                let is_dir = e.file_type().ok()?.is_dir();
                Some((name, is_dir))
            })
            .filter(|(name, _)| name.starts_with(base) && !name.contains(['"', '\\']))
            .collect();
        names.sort();
        for (name, is_dir) in names.into_iter().take(PATH_CANDIDATES_MAX) {
            candidates.push(if is_dir { format!("{name}/") } else { name });
        }
    }
    Completion {
        candidates,
        replace_start: path_start,
        path: true,
        prefix: dir.to_string(),
        quoted,
    }
}

pub fn shell_path_candidates(line: &str, cursor: usize, cwd: &Path) -> Completion {
    let cursor = cursor.min(line.len());
    let upto = &line[..cursor];
    let tok_start = shell_token_start(upto);
    let token = &upto[tok_start..];
    if token.is_empty() {
        return Completion {
            candidates: Vec::new(),
            replace_start: cursor,
            path: true,
            prefix: String::new(),
            quoted: false,
        };
    }
    path_candidates(cwd, token, tok_start)
}

pub fn common_prefix(candidates: &[String]) -> &str {
    let Some(first) = candidates.first() else {
        return "";
    };
    let mut len = first.len();
    for c in &candidates[1..] {
        len = first
            .bytes()
            .zip(c.bytes())
            .take(len)
            .take_while(|(a, b)| a == b)
            .count();
    }
    while !first.is_char_boundary(len) {
        len -= 1;
    }
    &first[..len]
}

pub fn scroll_top(top: usize, len: usize, selected: usize, rows: usize) -> usize {
    if len == 0 {
        return 0;
    }
    let page = rows.max(1);
    let current = selected.min(len - 1);
    let top = if current < top {
        current
    } else if current >= top + page {
        current + 1 - page
    } else {
        top
    };
    top.min(len.saturating_sub(page))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MenuKind {
    Slash,
    At,
}

impl MenuKind {
    pub const fn max_rows(self) -> usize {
        match self {
            Self::Slash => SLASH_MENU_MAX_ROWS,
            Self::At => AT_MENU_MAX_ROWS,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MenuWindow {
    pub top: usize,
    pub end: usize,
    pub rows: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum MenuFrame {
    #[default]
    Closed,
    Open {
        kind: MenuKind,
        rows: usize,
        top: usize,
    },
}

impl MenuFrame {
    pub fn follow(self, kind: MenuKind, len: usize, selected: usize) -> Self {
        if len == 0 {
            return Self::Closed;
        }
        let window = self.window(kind, len, selected);
        Self::Open {
            kind,
            rows: window.rows,
            top: window.top,
        }
    }

    pub fn window(self, kind: MenuKind, len: usize, selected: usize) -> MenuWindow {
        let page = kind.max_rows();
        let (held, top) = match self {
            Self::Open {
                kind: open,
                rows,
                top,
            } if open == kind => (rows, top),
            _ => (0, 0),
        };
        let top = scroll_top(top, len, selected, page);
        let end = (top + page).min(len);
        MenuWindow {
            top,
            end,
            rows: held.max(end - top),
        }
    }
}
