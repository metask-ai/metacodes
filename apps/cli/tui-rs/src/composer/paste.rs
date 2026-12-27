use std::fs;
use std::io::Write;
use std::path::Path;

pub const LINE_THRESHOLD: usize = 3;
pub const BYTE_THRESHOLD: usize = 1600;
pub const MARKER: &str = "[Pasted text #";
const MAX_CLAIM_ATTEMPTS: usize = 64;

fn count_lines(text: &str) -> usize {
    if text.is_empty() {
        0
    } else {
        text.bytes().filter(|&c| c == b'\n').count() + 1
    }
}

pub fn with_line_feeds(text: String) -> String {
    if text.contains('\r') {
        text.replace("\r\n", "\n").replace('\r', "\n")
    } else {
        text
    }
}

pub fn without_escapes(text: String) -> String {
    if !text.contains('\x1b') {
        return text;
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text.as_str();
    while let Some(at) = rest.find('\x1b') {
        out.push_str(&rest[..at]);
        let after = &rest[at + 1..];
        rest = &after[closed_sequence_len(after)..];
    }
    out.push_str(rest);
    out
}

pub fn closed_sequence_len(after_escape: &str) -> usize {
    closed_csi_len(after_escape)
        .or_else(|| closed_osc_len(after_escape))
        .unwrap_or(0)
}

fn closed_csi_len(after_escape: &str) -> Option<usize> {
    let body = after_escape.strip_prefix('[')?;
    for (at, c) in body.char_indices() {
        match c {
            '\x20'..='\x3f' => {}
            '\x40'..='\x7e' => return Some(1 + at + 1),
            _ => return None,
        }
    }
    None
}

fn closed_osc_len(after_escape: &str) -> Option<usize> {
    let body = after_escape.strip_prefix(']')?;
    for (at, c) in body.char_indices() {
        match c {
            '\x07' => return Some(1 + at + 1),
            '\x1b' => return body[at + 1..].starts_with('\\').then_some(1 + at + 2),
            '\r' | '\n' => return None,
            _ => {}
        }
    }
    None
}

pub fn is_large(text: &str) -> bool {
    text.len() > BYTE_THRESHOLD || count_lines(text) > LINE_THRESHOLD
}

fn file_id(name: &str) -> Option<usize> {
    let digits = name.strip_suffix(".txt")?;
    if digits.is_empty() || !digits.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok()
}

fn highest_id(dir: &Path) -> usize {
    fs::read_dir(dir)
        .into_iter()
        .flatten()
        .filter_map(Result::ok)
        .filter_map(|e| e.file_name().to_str().and_then(file_id))
        .max()
        .unwrap_or(0)
}

fn create_dir(path: &Path) {
    #[cfg_attr(not(unix), allow(unused_mut))]
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    let _ = builder.create(path);
}

pub fn store(state_root: &Path, text: &str) -> Option<String> {
    let dir = state_root.join("pastes");
    create_dir(state_root);
    create_dir(&dir);
    let mut id = highest_id(&dir).saturating_add(1);
    for _ in 0..MAX_CLAIM_ATTEMPTS {
        let path = dir.join(format!("{id}.txt"));
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        match options.open(&path) {
            Ok(mut file) => {
                if file.write_all(text.as_bytes()).is_err() {
                    let _ = fs::remove_file(&path);
                    return None;
                }
                return Some(format!(
                    "[Pasted text #{id} +{} lines]",
                    count_lines(text).saturating_sub(1)
                ));
            }
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {
                id = id.saturating_add(1);
            }
            Err(_) => return None,
        }
    }
    None
}

pub fn load(state_root: &Path, id: usize) -> Option<String> {
    fs::read(state_root.join("pastes").join(format!("{id}.txt")))
        .ok()
        .map(|b| String::from_utf8_lossy(&b).into_owned())
}

pub fn expand(state_root: Option<&Path>, input: &str, session: &[usize]) -> String {
    let Some(root) = state_root else {
        return input.to_string();
    };
    if !input.contains(MARKER) {
        return input.to_string();
    }
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(at) = rest.find(MARKER) {
        out.push_str(&rest[..at]);
        let tail = &rest[at..];
        match block(root, tail, session) {
            Some((content, used)) => {
                out.push_str(&content);
                rest = &tail[used..];
            }
            None => {
                out.push_str(MARKER);
                rest = &tail[MARKER.len()..];
            }
        }
    }
    out.push_str(rest);
    out
}

pub fn lost(state_root: Option<&Path>, input: &str, session: &[usize]) -> usize {
    let Some(root) = state_root else {
        return 0;
    };
    input
        .match_indices(MARKER)
        .map(|(at, _)| &input[at..])
        .filter(|tail| placeholder_id(tail).is_some_and(|id| session.contains(&id)))
        .filter(|tail| block(root, tail, session).is_none())
        .count()
}

fn block(root: &Path, tail: &str, session: &[usize]) -> Option<(String, usize)> {
    let body = tail.strip_prefix(MARKER)?;
    let (id, after_id) = leading_number(body)?;
    let (lines, after_lines) = leading_number(after_id.strip_prefix(" +")?)?;
    let after_close = after_lines.strip_prefix(" lines]")?;
    if !session.contains(&id) {
        return None;
    }
    let content = load(root, id)?;
    (count_lines(&content).saturating_sub(1) == lines)
        .then(|| (content, tail.len() - after_close.len()))
}

pub fn placeholder_id(text: &str) -> Option<usize> {
    let body = text.strip_prefix(MARKER)?;
    leading_number(body).map(|(id, _)| id)
}

pub fn placeholder_ranges(text: &str, session: &[usize]) -> Vec<std::ops::Range<usize>> {
    let mut ranges = Vec::new();
    let mut offset = 0;
    while let Some(rel) = text[offset..].find(MARKER) {
        let start = offset + rel;
        let tail = &text[start..];
        let body = &tail[MARKER.len()..];
        let matched = leading_number(body)
            .filter(|(id, _)| session.contains(id))
            .and_then(|(_, rest)| leading_number(rest.strip_prefix(" +")?))
            .and_then(|(_, rest)| rest.strip_prefix(" lines]"))
            .map(|after| tail.len() - after.len());
        if let Some(len) = matched {
            let end = start + len;
            ranges.push(start..end);
            offset = end;
        } else {
            offset = start + MARKER.len();
        }
    }
    ranges
}

fn leading_number(s: &str) -> Option<(usize, &str)> {
    let end = s.bytes().take_while(u8::is_ascii_digit).count();
    if end == 0 {
        return None;
    }
    Some((s[..end].parse().ok()?, &s[end..]))
}
