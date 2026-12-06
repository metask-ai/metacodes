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

fn held_since(lock: &Path) -> Option<u128> {
    let text = fs::read_to_string(lock).ok()?;
    let wall = text.split_whitespace().nth(1)?.parse().ok();
    wall.or_else(|| {
        fs::metadata(lock)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis())
    })
}

fn acquire(target: &Path) -> Result<Lock, String> {
    let mut lock = target.as_os_str().to_owned();
    lock.push(".lock");
    let lock = PathBuf::from(lock);
    let mut backoff = 5u64;
    for _ in 0..=100 {
        match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&lock)
        {
            Ok(mut file) => {
                let _ = write!(file, "{} {}", std::process::id(), now_ms());
                return Ok(Lock(lock));
            }
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                if held_since(&lock).is_some_and(|t| now_ms().saturating_sub(t) > STALE_MS) {
                    let _ = fs::remove_file(&lock);
                    continue;
                }
                std::thread::sleep(Duration::from_millis(backoff));
                backoff = (backoff * 2).min(100);
            }
            Err(e) => return Err(format!("{:?}", e.kind())),
        }
    }
    Err("LockBusy".into())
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
    let mut tmp = target.as_os_str().to_owned();
    tmp.push(".tmp");
    let tmp = PathBuf::from(tmp);
    let written = fs::write(&tmp, format!("{text}\n")).and_then(|()| fs::rename(&tmp, &target));
    if let Err(e) = written {
        let _ = fs::remove_file(&tmp);
        return Err(format!("{:?}", e.kind()));
    }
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
