use std::fs;
use std::io;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::Instant;

use crate::app::HISTORY_MAX;

pub const FILE_NAME: &str = "history";
const MAX_SYMLINK_DEPTH: usize = 40;
const LOCK_RETRY_BUDGET: Duration = Duration::from_millis(100);
const LOCK_RETRY_INTERVAL: Duration = Duration::from_millis(5);
static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

pub fn load(path: &Path) -> Vec<String> {
    let Ok(bytes) = fs::read(path) else {
        return Vec::new();
    };
    parse_bytes(&bytes)
}

fn parse_bytes(bytes: &[u8]) -> Vec<String> {
    let mut entries: Vec<String> = Vec::new();
    for raw_line in bytes.split(|&b| b == b'\n') {
        let raw_line = trim_cr(raw_line);
        if raw_line.is_empty() {
            continue;
        }
        let Ok(line) = std::str::from_utf8(raw_line) else {
            continue;
        };
        let entry = if line.starts_with('"') {
            serde_json::from_str::<String>(line).unwrap_or_else(|_| line.to_string())
        } else {
            line.to_string()
        };
        append(&mut entries, &entry);
    }
    entries
}

fn trim_cr(mut bytes: &[u8]) -> &[u8] {
    while let Some((&b'\r', rest)) = bytes.split_first() {
        bytes = rest;
    }
    while let Some((&b'\r', rest)) = bytes.split_last() {
        bytes = rest;
    }
    bytes
}

fn read_entries_checked(path: &Path) -> io::Result<Vec<String>> {
    match fs::read(path) {
        Ok(bytes) => Ok(parse_bytes(&bytes)),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(err) => Err(err),
    }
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

pub fn added_since<'a>(previous: &[String], current: &'a [String]) -> &'a [String] {
    let max_overlap = previous.len().min(current.len());
    for overlap in (0..=max_overlap).rev() {
        if previous[previous.len() - overlap..] == current[..overlap] {
            return &current[overlap..];
        }
    }
    current
}

pub fn should_stop_retrying(err: &io::Error) -> bool {
    matches!(
        err.kind(),
        io::ErrorKind::PermissionDenied
            | io::ErrorKind::ReadOnlyFilesystem
            | io::ErrorKind::InvalidData
    )
}

pub fn save(path: &Path, entries: &[String]) -> io::Result<()> {
    let target = resolve_target(path)?;
    ensure_parent_dir(&target)?;
    let mode = target_mode(&target)?;
    write_atomic(&target, entries, mode)
}

pub fn merge_and_save(path: &Path, pending: &[String]) -> io::Result<()> {
    let mut lock_file: Option<fs::File> = None;
    merge_and_save_inner(path, pending, |target| {
        let file = match lock_file.as_ref() {
            Some(file) => file,
            None => {
                let opened = open_lock_file(target).map_err(fs::TryLockError::Error)?;
                lock_file.insert(opened)
            }
        };
        file.try_lock()
    })
}

pub fn merge_and_save_with_lock_fn<F>(
    path: &Path,
    pending: &[String],
    mut try_lock: F,
) -> io::Result<()>
where
    F: FnMut() -> Result<(), fs::TryLockError>,
{
    merge_and_save_inner(path, pending, |_| try_lock())
}

fn merge_and_save_inner<F>(path: &Path, pending: &[String], mut try_lock: F) -> io::Result<()>
where
    F: FnMut(&Path) -> Result<(), fs::TryLockError>,
{
    let target = resolve_target(path)?;
    let mode = target_mode(&target)?;
    ensure_parent_dir(&target)?;
    let _locked = acquire_lock_with(|| try_lock(&target), LOCK_RETRY_BUDGET, LOCK_RETRY_INTERVAL)?;
    let mut merged = read_entries_checked(&target)?;
    for entry in pending {
        append(&mut merged, entry);
    }
    write_atomic(&target, &merged, mode)
}

fn resolve_target(path: &Path) -> io::Result<PathBuf> {
    let mut current = path.to_path_buf();
    for _ in 0..MAX_SYMLINK_DEPTH {
        let meta = match fs::symlink_metadata(&current) {
            Ok(meta) => meta,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(current),
            Err(err) => return Err(err),
        };
        if !meta.file_type().is_symlink() {
            return Ok(current);
        }
        let link_target = fs::read_link(&current)?;
        current = if link_target.is_absolute() {
            link_target
        } else {
            match current.parent().filter(|p| !p.as_os_str().is_empty()) {
                Some(parent) => parent.join(link_target),
                None => link_target,
            }
        };
    }
    Err(io::Error::new(
        io::ErrorKind::InvalidData,
        "too many levels of symbolic links",
    ))
}

fn ensure_parent_dir(target: &Path) -> io::Result<()> {
    let parent = target.parent().filter(|p| !p.as_os_str().is_empty());
    if let Some(parent) = parent {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(parent)?;
    }
    Ok(())
}

fn lock_path(target: &Path) -> PathBuf {
    let name = target
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(FILE_NAME);
    let lock_name = format!(".{name}.lock");
    match target.parent().filter(|p| !p.as_os_str().is_empty()) {
        Some(dir) => dir.join(lock_name),
        None => PathBuf::from(lock_name),
    }
}

fn open_lock_file(target: &Path) -> io::Result<fs::File> {
    let path = lock_path(target);
    let mut options = fs::OpenOptions::new();
    options.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}

fn acquire_lock_with<F>(mut try_lock: F, budget: Duration, interval: Duration) -> io::Result<bool>
where
    F: FnMut() -> Result<(), fs::TryLockError>,
{
    let deadline = Instant::now() + budget;
    loop {
        match try_lock() {
            Ok(()) => return Ok(true),
            Err(fs::TryLockError::Error(err)) if err.kind() == io::ErrorKind::Unsupported => {
                return Ok(false);
            }
            Err(fs::TryLockError::Error(err)) => return Err(err),
            Err(fs::TryLockError::WouldBlock) => {
                let now = Instant::now();
                if now >= deadline {
                    return Err(io::Error::from(io::ErrorKind::WouldBlock));
                }
                std::thread::sleep(interval.min(deadline.saturating_duration_since(now)));
            }
        }
    }
}

#[cfg(unix)]
fn target_mode(target: &Path) -> io::Result<u32> {
    use std::os::unix::fs::PermissionsExt;
    match fs::metadata(target) {
        Ok(meta) => {
            if meta.permissions().readonly() {
                return Err(io::Error::from(io::ErrorKind::PermissionDenied));
            }
            Ok(meta.permissions().mode() & 0o600)
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(0o600),
        Err(err) => Err(err),
    }
}

#[cfg(not(unix))]
fn target_mode(target: &Path) -> io::Result<u32> {
    match fs::metadata(target) {
        Ok(meta) => {
            if meta.permissions().readonly() {
                return Err(io::Error::from(io::ErrorKind::PermissionDenied));
            }
            Ok(0)
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(0),
        Err(err) => Err(err),
    }
}

fn write_atomic(target: &Path, entries: &[String], mode: u32) -> io::Result<()> {
    let parent = target.parent().filter(|p| !p.as_os_str().is_empty());
    let mut out = String::new();
    for entry in entries {
        out.push_str(&serde_json::to_string(entry).map_err(io::Error::other)?);
        out.push('\n');
    }
    let name = target
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(FILE_NAME);
    let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(".{name}.tmp.{}.{seq}", std::process::id());
    let tmp = match parent {
        Some(dir) => dir.join(tmp_name),
        None => PathBuf::from(tmp_name),
    };
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, mode);
    #[cfg(not(unix))]
    let _ = mode;
    let written = (|| -> io::Result<()> {
        let mut file = options.open(&tmp)?;
        file.write_all(out.as_bytes())?;
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp, target)
    })();
    if written.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    written
}
