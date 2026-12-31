use serde_json::Map;
use serde_json::Value;
use std::fs;
use std::io::ErrorKind;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

pub const STALE_MS: u128 = 10_000;

pub fn path(state_root: &Path) -> PathBuf {
    state_root.join("config.json")
}

fn now_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

pub(crate) struct Lock(PathBuf);

impl Drop for Lock {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

const MAX_CLAIM_GENERATIONS: u8 = 8;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Record {
    mtime_ns: i128,
    size: u64,
    content: Vec<u8>,
}

struct Observation {
    record: Record,
    held_ms: u128,
}

pub fn fingerprint(mtime_ns: i128, size: u64, content: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    let head = format!("{mtime_ns}|{size}|");
    for &byte in head.as_bytes().iter().chain(content) {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

pub fn claim_path(
    lock: &Path,
    mtime_ns: i128,
    size: u64,
    content: &[u8],
    generation: u8,
) -> PathBuf {
    let mut name = lock.as_os_str().to_owned();
    name.push(format!(
        ".claim.{:016x}.{generation}",
        fingerprint(mtime_ns, size, content)
    ));
    PathBuf::from(name)
}

fn parse_wall_ms(content: &[u8]) -> Option<u128> {
    let text = std::str::from_utf8(content).ok()?;
    text.split_once(' ')?.1.trim().parse().ok()
}

#[cfg(unix)]
fn mtime_ns(meta: &fs::Metadata) -> i128 {
    use std::os::unix::fs::MetadataExt;
    i128::from(meta.mtime()) * 1_000_000_000 + i128::from(meta.mtime_nsec())
}

#[cfg(not(unix))]
fn mtime_ns(meta: &fs::Metadata) -> i128 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_nanos() as i128)
}

fn new_file(path: &Path, mode: u32) -> std::io::Result<fs::File> {
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, mode);
    #[cfg(not(unix))]
    let _ = mode;
    options.open(path)
}

fn observe(path: &Path) -> Option<Observation> {
    use std::io::Read;
    let mut file = fs::File::open(path).ok()?;
    let meta = file.metadata().ok()?;
    let mtime_ns = mtime_ns(&meta);
    let mut buf = [0u8; 64];
    let n = file.read(&mut buf).unwrap_or(0);
    let content = buf[..n].to_vec();
    let held_ms = parse_wall_ms(&content)
        .unwrap_or_else(|| u128::try_from(mtime_ns / 1_000_000).unwrap_or(0));
    Some(Observation {
        record: Record {
            mtime_ns,
            size: meta.len(),
            content,
        },
        held_ms,
    })
}

fn create_record(path: &Path) -> std::io::Result<()> {
    let mut file = new_file(path, 0o644)?;
    let _ = write!(file, "{} {}", std::process::id(), now_ms());
    Ok(())
}

struct Claim(PathBuf);

impl Drop for Claim {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

impl Record {
    pub fn claim(&self, lock: &Path, generation: u8) -> PathBuf {
        claim_path(lock, self.mtime_ns, self.size, &self.content, generation)
    }
}

pub fn record_of(lock: &Path) -> Option<Record> {
    observe(lock).map(|seen| seen.record)
}

pub fn steal_observed(lock: &Path, observed: &Record) -> bool {
    let mut claim = None;
    for generation in 0..MAX_CLAIM_GENERATIONS {
        let path = observed.claim(lock, generation);
        match create_record(&path) {
            Ok(()) => {
                claim = Some(Claim(path));
                break;
            }
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                let Some(claimant) = observe(&path) else {
                    return false;
                };
                if now_ms().saturating_sub(claimant.held_ms) <= STALE_MS {
                    return false;
                }
            }
            Err(_) => return false,
        }
    }
    let Some(_claim) = claim else {
        return false;
    };
    let Some(current) = observe(lock) else {
        return create_record(lock).is_ok();
    };
    if current.record != *observed {
        return false;
    }
    match fs::remove_file(lock) {
        Ok(()) => {}
        Err(e) if e.kind() == ErrorKind::NotFound => {}
        Err(_) => return false,
    }
    create_record(lock).is_ok()
}

fn is_transient_lock_error(kind: ErrorKind, raw_os_error: Option<i32>, on_windows: bool) -> bool {
    on_windows && (kind == ErrorKind::PermissionDenied || matches!(raw_os_error, Some(5 | 32 | 33)))
}

const ATTEMPTS: usize = 10;

pub fn rename_patiently(from: &Path, to: &Path) -> std::io::Result<()> {
    patiently(|| fs::rename(from, to))
}

pub fn patiently<T>(attempt: impl FnMut() -> std::io::Result<T>) -> std::io::Result<T> {
    patiently_on(cfg!(windows), attempt, std::thread::sleep)
}

fn patiently_on<T>(
    on_windows: bool,
    mut attempt: impl FnMut() -> std::io::Result<T>,
    mut sleep: impl FnMut(Duration),
) -> std::io::Result<T> {
    let mut pause = Duration::from_millis(5);
    for _ in 1..ATTEMPTS {
        match attempt() {
            Err(e) if is_transient_lock_error(e.kind(), e.raw_os_error(), on_windows) => {
                sleep(pause);
                pause = (pause * 2).min(Duration::from_millis(40));
            }
            settled => return settled,
        }
    }
    attempt()
}

pub(crate) fn acquire(target: &Path) -> Result<Lock, String> {
    let mut lock = target.as_os_str().to_owned();
    lock.push(".lock");
    let lock = PathBuf::from(lock);
    acquire_at(
        &lock,
        cfg!(windows),
        Duration::from_millis(5),
        create_record,
        std::thread::sleep,
    )
}

fn acquire_at(
    lock: &Path,
    on_windows: bool,
    initial_backoff: Duration,
    mut create: impl FnMut(&Path) -> std::io::Result<()>,
    mut sleep: impl FnMut(Duration),
) -> Result<Lock, String> {
    let mut backoff = initial_backoff;
    let max_backoff = Duration::from_millis(100);
    let mut last_transient = None;
    for attempt in 0..=100 {
        match create(lock) {
            Ok(()) => return Ok(Lock(lock.to_path_buf())),
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                last_transient = None;
                if let Some(seen) = observe(lock)
                    && now_ms().saturating_sub(seen.held_ms) > STALE_MS
                    && steal_observed(lock, &seen.record)
                {
                    return Ok(Lock(lock.to_path_buf()));
                }
            }
            Err(e) if is_transient_lock_error(e.kind(), e.raw_os_error(), on_windows) => {
                last_transient = Some(e.kind());
            }
            Err(e) => return Err(format!("{:?}", e.kind())),
        }
        if attempt == 100 {
            break;
        }
        sleep(backoff);
        backoff = (backoff * 2).min(max_backoff);
    }
    if on_windows
        && let Some(kind) = last_transient
        && observe(lock).is_none()
    {
        return Err(format!("{kind:?}"));
    }
    Err("LockBusy".into())
}

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

pub(crate) fn write_private(target: &Path, text: &str) -> std::io::Result<()> {
    let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let mut tmp = target.as_os_str().to_owned();
    tmp.push(format!(".tmp.{}.{seq}", std::process::id()));
    let tmp = PathBuf::from(tmp);
    let _ = fs::remove_file(&tmp);
    let written = new_file(&tmp, 0o600)
        .and_then(|mut file| {
            file.write_all(text.as_bytes())?;
            file.sync_all()
        })
        .and_then(|()| rename_patiently(&tmp, target));
    if let Err(e) = written {
        let _ = fs::remove_file(&tmp);
        return Err(e);
    }
    #[cfg(unix)]
    if let Some(parent) = target.parent() {
        let _ = fs::File::open(parent).and_then(|dir| dir.sync_all());
    }
    Ok(())
}

pub fn load(state_root: &Path) -> Result<Map<String, Value>, String> {
    let text = match fs::read_to_string(path(state_root)) {
        Ok(text) => text,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Map::new()),
        Err(e) => return Err(format!("{:?}", e.kind())),
    };
    if text.trim().is_empty() {
        return Ok(Map::new());
    }
    match serde_json::from_str::<Value>(&text) {
        Ok(Value::Object(map)) => Ok(map),
        _ => Err("InvalidDocument".into()),
    }
}

pub fn global_selection_offer_id(state_root: &Path) -> Option<String> {
    let doc = load(state_root).ok()?;
    let target = doc.get("global_selection")?.get("target")?;
    if target.get("kind").and_then(Value::as_str) != Some("pinned_offer") {
        return None;
    }
    target
        .get("offer_id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

pub fn global_selection_effort(state_root: &Path) -> Option<String> {
    let doc = load(state_root).ok()?;
    doc.get("global_selection")?
        .get("controls")?
        .get("reasoning_effort")?
        .get("text")?
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

pub fn global_selection_revision_if_offer(
    state_root: &Path,
    expected_offer_id: &str,
) -> Option<u64> {
    let doc = load(state_root).ok()?;
    let target = doc.get("global_selection")?.get("target")?;
    if target.get("kind").and_then(Value::as_str) != Some("pinned_offer") {
        return None;
    }
    let offer_id = target.get("offer_id").and_then(Value::as_str)?;
    if offer_id != expected_offer_id {
        return None;
    }
    Some(revision(&doc))
}

pub fn revision(doc: &Map<String, Value>) -> u64 {
    doc.get("config_revision")
        .and_then(Value::as_u64)
        .unwrap_or(1)
}

pub fn commit(
    state_root: &Path,
    edit: impl FnOnce(&mut Map<String, Value>) -> Result<(), String>,
) -> Result<u64, String> {
    let target = path(state_root);
    fs::create_dir_all(state_root).map_err(|e| format!("{:?}", e.kind()))?;
    let _lock = acquire(&target)?;
    let mut doc = load(state_root)?;
    edit(&mut doc)?;
    let next = revision(&doc) + 1;
    doc.insert("config_revision".into(), Value::from(next));
    let text = serde_json::to_string_pretty(&Value::Object(doc)).map_err(|e| e.to_string())?;
    write_private(&target, &format!("{text}\n")).map_err(|e| format!("{:?}", e.kind()))?;
    let mut legacy_tmp = target.as_os_str().to_owned();
    legacy_tmp.push(".tmp");
    let _ = fs::remove_file(PathBuf::from(legacy_tmp));
    Ok(next)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_file_somebody_holds_for_a_moment_on_windows_is_tried_again_a_little_later() {
        let busy = || Err(std::io::Error::from_raw_os_error(32));
        let run = |on_windows: bool, failures: usize| {
            let (mut tried, mut waited) = (0, Duration::ZERO);
            let done = patiently_on(
                on_windows,
                || {
                    tried += 1;
                    if tried > failures { Ok(tried) } else { busy() }
                },
                |pause| waited += pause,
            );
            (done.is_ok_and(|got| got == tried), tried, waited)
        };
        assert_eq!(run(true, 0), (true, 1, Duration::ZERO));
        let (done, tried, _) = run(true, 3);
        assert_eq!((done, tried), (true, 4));
        let (done, tried, waited) = run(true, usize::MAX);
        assert_eq!((done, tried), (false, ATTEMPTS));
        assert!(waited < Duration::from_millis(500), "{waited:?}");
        assert_eq!(run(false, 1), (false, 1, Duration::ZERO));
    }

    #[test]
    fn windows_retries_transient_permission_denied_when_acquiring_lock() {
        let dir = tempfile::tempdir().unwrap();
        let lock = dir.path().join("config.json.lock");
        let mut calls = 0usize;
        let mut sleeps = 0usize;
        let acquired = acquire_at(
            &lock,
            true,
            Duration::ZERO,
            |_| {
                calls += 1;
                if calls == 1 {
                    Err(std::io::Error::from(ErrorKind::PermissionDenied))
                } else {
                    Ok(())
                }
            },
            |_| sleeps += 1,
        );
        assert_eq!(acquired.err(), None);
        assert_eq!(calls, 2);
        assert_eq!(sleeps, 1);
    }

    #[test]
    fn windows_retries_sharing_and_lock_violations_when_acquiring_lock() {
        let dir = tempfile::tempdir().unwrap();
        let lock = dir.path().join("config.json.lock");
        let mut calls = 0usize;
        let mut sleeps = 0usize;
        let acquired = acquire_at(
            &lock,
            true,
            Duration::ZERO,
            |_| {
                calls += 1;
                match calls {
                    1 => Err(std::io::Error::from_raw_os_error(32)),
                    2 => Err(std::io::Error::from_raw_os_error(33)),
                    _ => Ok(()),
                }
            },
            |_| sleeps += 1,
        );
        assert_eq!(acquired.err(), None);
        assert_eq!(calls, 3);
        assert_eq!(sleeps, 2);
    }

    #[test]
    fn windows_reports_permission_denied_when_every_attempt_is_denied() {
        let dir = tempfile::tempdir().unwrap();
        let lock = dir.path().join("config.json.lock");
        let mut calls = 0usize;
        let mut sleeps = 0usize;
        let err = acquire_at(
            &lock,
            true,
            Duration::ZERO,
            |_| {
                calls += 1;
                Err(std::io::Error::from(ErrorKind::PermissionDenied))
            },
            |_| sleeps += 1,
        );
        assert_eq!(err.err().as_deref(), Some("PermissionDenied"));
        assert_eq!(calls, 101);
        assert_eq!(sleeps, 100);
    }

    #[test]
    fn windows_reports_lock_busy_when_last_error_was_already_exists() {
        let dir = tempfile::tempdir().unwrap();
        let lock = dir.path().join("config.json.lock");
        let mut calls = 0usize;
        let mut sleeps = 0usize;
        let err = acquire_at(
            &lock,
            true,
            Duration::ZERO,
            |_| {
                calls += 1;
                if calls == 1 {
                    Err(std::io::Error::from(ErrorKind::PermissionDenied))
                } else {
                    Err(std::io::Error::from(ErrorKind::AlreadyExists))
                }
            },
            |_| sleeps += 1,
        );
        assert_eq!(err.err().as_deref(), Some("LockBusy"));
        assert_eq!(calls, 101);
        assert_eq!(sleeps, 100);
    }

    #[test]
    fn posix_returns_permission_denied_without_retrying() {
        let dir = tempfile::tempdir().unwrap();
        let lock = dir.path().join("config.json.lock");
        let mut calls = 0usize;
        let mut sleeps = 0usize;
        let err = acquire_at(
            &lock,
            false,
            Duration::ZERO,
            |_| {
                calls += 1;
                Err(std::io::Error::from(ErrorKind::PermissionDenied))
            },
            |_| sleeps += 1,
        );
        assert_eq!(err.err().as_deref(), Some("PermissionDenied"));
        assert_eq!(calls, 1);
        assert_eq!(sleeps, 0);
    }
}
