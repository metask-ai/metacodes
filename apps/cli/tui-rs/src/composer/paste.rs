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

pub fn expand(state_root: Option<&Path>, input: &str) -> String {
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
        let digits: String = tail[MARKER.len()..]
            .chars()
            .take_while(char::is_ascii_digit)
            .collect();
        let Some(close) = tail.find(']') else {
            out.push_str(tail);
            return out;
        };
        match digits.parse().ok().and_then(|id| load(root, id)) {
            Some(content) => out.push_str(&content),
            None => out.push_str(&tail[..=close]),
        }
        rest = &tail[close + 1..];
    }
    out.push_str(rest);
    out
}
