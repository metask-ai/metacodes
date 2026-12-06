use serde_json::Map;
use serde_json::Value;
use std::fs;
use std::io::ErrorKind;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::time::Duration;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

pub const STALE_MS: u128 = 10_000;
pub const ALIAS_NAME_MAX: usize = 48;
pub const SELECTOR_MAX: usize = 128;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Alias {
    pub name: String,
    pub policy: String,
    pub offer_id: Option<String>,
    pub offer_revision: Option<u64>,
    pub selector: Option<String>,
}

pub fn path(state_root: &Path) -> PathBuf {
    state_root.join("config.json")
}

fn now_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

struct Lock(PathBuf);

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

fn acquire(target: &Path) -> Result<Lock, String> {
    let mut lock = target.as_os_str().to_owned();
    lock.push(".lock");
    let lock = PathBuf::from(lock);
    let mut backoff = 5u64;
    for _ in 0..=100 {
        match create_record(&lock) {
            Ok(()) => return Ok(Lock(lock)),
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                if let Some(seen) = observe(&lock)
                    && now_ms().saturating_sub(seen.held_ms) > STALE_MS
                    && steal_observed(&lock, &seen.record)
                {
                    return Ok(Lock(lock));
                }
                std::thread::sleep(Duration::from_millis(backoff));
                backoff = (backoff * 2).min(100);
            }
            Err(e) => return Err(format!("{:?}", e.kind())),
        }
    }
    Err("LockBusy".into())
}

fn write_private(target: &Path, text: &str) -> std::io::Result<()> {
    let mut tmp = target.as_os_str().to_owned();
    tmp.push(".tmp");
    let tmp = PathBuf::from(tmp);
    let _ = fs::remove_file(&tmp);
    let written = new_file(&tmp, 0o600)
        .and_then(|mut file| {
            file.write_all(text.as_bytes())?;
            file.sync_all()
        })
        .and_then(|()| fs::rename(&tmp, target));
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
    Ok(next)
}

pub fn remove_provider_settings(state_root: &Path, id: &str) -> Result<u64, String> {
    commit(state_root, |doc| {
        if let Some(Value::Object(providers)) = doc.get_mut("providers") {
            providers.remove(id);
        }
        Ok(())
    })
}

pub fn aliases(state_root: &Path) -> Result<Vec<Alias>, String> {
    let doc = load(state_root)?;
    let Some(section) = doc.get("aliases") else {
        return Ok(Vec::new());
    };
    let Some(section) = section.as_object() else {
        return Err("InvalidDocument".into());
    };
    let mut out = Vec::new();
    for (name, v) in section {
        let text = |key: &str| v.get(key).and_then(Value::as_str).map(str::to_string);
        let policy = text("policy").ok_or("InvalidDocument")?;
        if policy != "pinned" && policy != "floating" {
            return Err("InvalidDocument".into());
        }
        out.push(Alias {
            name: name.clone(),
            policy,
            offer_id: text("offer_id"),
            offer_revision: v.get("offer_revision").and_then(Value::as_u64),
            selector: text("selector"),
        });
    }
    Ok(out)
}

pub fn set_alias(state_root: &Path, alias: &Alias) -> Result<u64, String> {
    let mut entry = Map::new();
    entry.insert("policy".into(), Value::from(alias.policy.clone()));
    if let Some(id) = &alias.offer_id {
        entry.insert("offer_id".into(), Value::from(id.clone()));
    }
    if let Some(revision) = alias.offer_revision {
        entry.insert("offer_revision".into(), Value::from(revision));
    }
    if let Some(selector) = &alias.selector {
        entry.insert("selector".into(), Value::from(selector.clone()));
    }
    commit(state_root, |doc| {
        let section = doc
            .entry("aliases")
            .or_insert_with(|| Value::Object(Map::new()));
        let Some(section) = section.as_object_mut() else {
            return Err("InvalidDocument".into());
        };
        section.insert(alias.name.clone(), Value::Object(entry));
        Ok(())
    })
}

pub fn remove_alias(state_root: &Path, name: &str) -> Result<u64, String> {
    commit(state_root, |doc| {
        if let Some(Value::Object(section)) = doc.get_mut("aliases") {
            section.remove(name);
        }
        Ok(())
    })
}
