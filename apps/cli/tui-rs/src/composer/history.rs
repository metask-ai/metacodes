use std::fs;
use std::io;
use std::io::Write;
use std::path::Path;

use crate::app::HISTORY_MAX;

pub const FILE_NAME: &str = "history";

pub fn load(path: &Path) -> Vec<String> {
    let Ok(text) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let mut entries: Vec<String> = Vec::new();
    for line in text.split('\n') {
        let line = line.trim_matches('\r');
        if line.is_empty() {
            continue;
        }
        let entry = if line.starts_with('"') {
            serde_json::from_str::<String>(line).unwrap_or_else(|_| line.to_string())
        } else {
            line.to_string()
        };
        append(&mut entries, &entry);
    }
    entries
}

pub fn append(entries: &mut Vec<String>, line: &str) -> bool {
    let trimmed = line.trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'));
    if trimmed.is_empty() {
        return false;
    }
    if entries.last().map(String::as_str) == Some(trimmed) {
        return false;
    }
    entries.push(trimmed.to_string());
    while entries.len() > HISTORY_MAX {
        entries.remove(0);
    }
    true
}

pub fn save(path: &Path, entries: &[String]) -> io::Result<()> {
    if let Some(parent) = path.parent()
        && !parent.as_os_str().is_empty()
    {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(parent)?;
    }
    let mut options = fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut file = options.open(path)?;
    let mut out = String::new();
    for entry in entries {
        out.push_str(&serde_json::to_string(entry).map_err(io::Error::other)?);
        out.push('\n');
    }
    file.write_all(out.as_bytes())?;
    file.sync_all()
}
