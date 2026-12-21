use crate::path_style::PathStyle;

pub const MAX_TITLE_CHARS: usize = 240;
pub const SUFFIX: &str = " · metacodes";
pub const SAVE: &str = "\x1b[22;0t";
pub const RESTORE: &str = "\x1b]0;\x07\x1b[23;0t";
pub const DISABLE_ENV: &str = "METACODES_NO_TERMINAL_TITLE";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Idle,
    Working,
    ActionRequired,
}

pub fn enabled(tty: bool, disabled_by_env: bool) -> bool {
    tty && !disabled_by_env
}

fn prefix(phase: Phase) -> &'static str {
    match phase {
        Phase::Idle => "",
        Phase::Working => "✳ ",
        Phase::ActionRequired => "● ",
    }
}

pub fn compose(dir: &str, phase: Phase) -> String {
    format!("{}metacodes {dir}", prefix(phase))
}

pub fn compose_for(dir: &str, session_title: Option<&str>, phase: Phase) -> String {
    let Some(raw) = session_title else {
        return compose(dir, phase);
    };
    let clean = sanitize(raw);
    if clean.is_empty() {
        return compose(dir, phase);
    }
    let lead = prefix(phase);
    let budget = MAX_TITLE_CHARS
        .saturating_sub(lead.chars().count())
        .saturating_sub(SUFFIX.chars().count());
    let body = truncate_chars(&clean, budget).trim_end();
    format!("{lead}{body}{SUFFIX}")
}

fn truncate_chars(text: &str, max_chars: usize) -> &str {
    match text.char_indices().nth(max_chars) {
        Some((idx, _)) => &text[..idx],
        None => text,
    }
}

pub fn dir_label(cwd: &str) -> &str {
    dir_label_with_home_in(cwd, None, PathStyle::HOST)
}

pub fn dir_label_for<'a>(cwd: &'a str, home: Option<&str>) -> &'a str {
    dir_label_with_home_in(cwd, home, PathStyle::HOST)
}

pub fn dir_label_in(cwd: &str, style: PathStyle) -> &str {
    dir_label_with_home_in(cwd, None, style)
}

pub fn dir_label_with_home_in<'a>(cwd: &'a str, home: Option<&str>, style: PathStyle) -> &'a str {
    if cwd.is_empty() {
        return "metacodes";
    }
    let trimmed = style.trim_trailing(cwd);
    if style.is_root(trimmed) {
        return trimmed;
    }
    if let Some(home) = home.filter(|h| !h.is_empty())
        && same_path(trimmed, style.trim_trailing(home), style)
    {
        return "~";
    }
    style.file_name(trimmed)
}

fn same_path(a: &str, b: &str, style: PathStyle) -> bool {
    if !style.is_windows() {
        return a == b;
    }
    let mut ai = a
        .chars()
        .map(|c| if c == '/' { '\\' } else { c })
        .flat_map(char::to_lowercase);
    let mut bi = b
        .chars()
        .map(|c| if c == '/' { '\\' } else { c })
        .flat_map(char::to_lowercase);
    loop {
        match (ai.next(), bi.next()) {
            (Some(x), Some(y)) if x == y => {}
            (None, None) => return true,
            _ => return false,
        }
    }
}

fn is_title_whitespace(c: char) -> bool {
    matches!(
        c as u32,
        0x20 | 0x09 | 0x0A | 0x0D | 0x0B | 0x0C | 0x85 | 0xA0 | 0x1680 | 0x2000
            ..=0x200A | 0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000
    )
}

fn is_disallowed(c: char) -> bool {
    let cp = c as u32;
    if cp < 0x20 || (0x7F..=0x9F).contains(&cp) {
        return true;
    }
    matches!(
        cp,
        0x00AD
            | 0x034F
            | 0x061C
            | 0x180E
            | 0x200B..=0x200F
            | 0x202A..=0x202E
            | 0x2060..=0x206F
            | 0xFE00..=0xFE0F
            | 0xFEFF
            | 0xFFF9..=0xFFFB
            | 0x1BCA0..=0x1BCA3
            | 0xE0100..=0xE01EF
    )
}

pub fn sanitize(title: &str) -> String {
    let mut out = String::new();
    let mut chars = 0usize;
    let mut pending_space = false;
    for c in title.chars() {
        if is_title_whitespace(c) {
            pending_space = !out.is_empty();
            continue;
        }
        if is_disallowed(c) {
            continue;
        }
        if pending_space {
            if MAX_TITLE_CHARS - chars > 1 {
                out.push(' ');
                chars += 1;
            }
            pending_space = false;
        }
        if chars >= MAX_TITLE_CHARS {
            break;
        }
        out.push(c);
        chars += 1;
    }
    out
}

pub fn sequence(title: &str) -> Option<String> {
    let clean = sanitize(title);
    if clean.is_empty() {
        return None;
    }
    Some(format!("\x1b]0;{clean}\x07"))
}
