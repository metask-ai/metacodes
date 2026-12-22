use std::path::Path;
use std::time::Duration;

pub const LEAN_WAIT_POLL: Duration = Duration::from_millis(50);

const PRIME1: u64 = 0x9E37_79B1_85EB_CA87;
const PRIME2: u64 = 0xC2B2_AE3D_27D4_EB4F;
const PRIME3: u64 = 0x1656_67B1_9E37_79F9;
const PRIME4: u64 = 0x85EB_CA77_C2B2_AE63;
const PRIME5: u64 = 0x27D4_EB2F_1656_67C5;

fn xxhash64_round(acc: u64, input: u64) -> u64 {
    acc.wrapping_add(input.wrapping_mul(PRIME2))
        .rotate_left(31)
        .wrapping_mul(PRIME1)
}

fn xxhash64_merge_round(acc: u64, val: u64) -> u64 {
    let val = xxhash64_round(0, val);
    (acc ^ val).wrapping_mul(PRIME1).wrapping_add(PRIME4)
}

pub fn xxhash64(seed: u64, data: &[u8]) -> u64 {
    let len = data.len();
    let mut i = 0;
    let mut h: u64 = if len >= 32 {
        let mut v1 = seed.wrapping_add(PRIME1).wrapping_add(PRIME2);
        let mut v2 = seed.wrapping_add(PRIME2);
        let mut v3 = seed;
        let mut v4 = seed.wrapping_sub(PRIME1);
        while i + 32 <= len {
            let k1 = u64::from_le_bytes(data[i..i + 8].try_into().unwrap());
            let k2 = u64::from_le_bytes(data[i + 8..i + 16].try_into().unwrap());
            let k3 = u64::from_le_bytes(data[i + 16..i + 24].try_into().unwrap());
            let k4 = u64::from_le_bytes(data[i + 24..i + 32].try_into().unwrap());
            v1 = xxhash64_round(v1, k1);
            v2 = xxhash64_round(v2, k2);
            v3 = xxhash64_round(v3, k3);
            v4 = xxhash64_round(v4, k4);
            i += 32;
        }
        let mut acc = v1
            .rotate_left(1)
            .wrapping_add(v2.rotate_left(7))
            .wrapping_add(v3.rotate_left(12))
            .wrapping_add(v4.rotate_left(18));
        acc = xxhash64_merge_round(acc, v1);
        acc = xxhash64_merge_round(acc, v2);
        acc = xxhash64_merge_round(acc, v3);
        acc = xxhash64_merge_round(acc, v4);
        acc
    } else {
        seed.wrapping_add(PRIME5)
    };

    h = h.wrapping_add(len as u64);
    while i + 8 <= len {
        let k = u64::from_le_bytes(data[i..i + 8].try_into().unwrap());
        h ^= xxhash64_round(0, k);
        h = h.rotate_left(27).wrapping_mul(PRIME1).wrapping_add(PRIME4);
        i += 8;
    }
    if i + 4 <= len {
        let k = u32::from_le_bytes(data[i..i + 4].try_into().unwrap()) as u64;
        h ^= k.wrapping_mul(PRIME1);
        h = h.rotate_left(23).wrapping_mul(PRIME2).wrapping_add(PRIME3);
        i += 4;
    }
    while i < len {
        h ^= (data[i] as u64).wrapping_mul(PRIME5);
        h = h.rotate_left(11).wrapping_mul(PRIME1);
        i += 1;
    }

    h ^= h >> 33;
    h = h.wrapping_mul(PRIME2);
    h ^= h >> 29;
    h = h.wrapping_mul(PRIME3);
    h ^= h >> 32;
    h
}

pub fn cwd_hash_hex(cwd: &str) -> String {
    format!("{:016x}", xxhash64(0, cwd.as_bytes()))
}

fn normalize_canonical(raw: &str, windows_style: bool) -> String {
    if !windows_style {
        let mut s = raw.to_string();
        while s.len() > 1 && s.ends_with('/') {
            s.pop();
        }
        return s;
    }
    let stripped = raw
        .strip_prefix(r"\\?\UNC\")
        .map(|rest| format!(r"\\{rest}"))
        .or_else(|| raw.strip_prefix(r"\\?\").map(ToOwned::to_owned))
        .unwrap_or_else(|| raw.to_string());
    let mut s = stripped.replace('\\', "/");
    let bytes = s.as_bytes();
    if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
        s.replace_range(0..1, &(bytes[0] as char).to_ascii_uppercase().to_string());
    }
    while s.len() > 3 && s.ends_with('/') {
        s.pop();
    }
    s
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HashStyle {
    Host,
    Posix,
    Windows,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CwdHashes {
    pub canonical: String,
    pub legacy: Vec<String>,
}

impl CwdHashes {
    fn new(canonical: String) -> Self {
        Self {
            canonical,
            legacy: Vec::new(),
        }
    }

    fn add_legacy(&mut self, hash: String) {
        if hash != self.canonical && !self.legacy.contains(&hash) && self.legacy.len() < 2 {
            self.legacy.push(hash);
        }
    }
}

fn normalized(raw: &str, windows_style: bool) -> Option<String> {
    if raw.is_empty() {
        return None;
    }
    if windows_style && raw.starts_with(r"\\?\") && !raw.starts_with(r"\\?\UNC\") {
        let rest = &raw[4..];
        let bytes = rest.as_bytes();
        if !(bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':') {
            return None;
        }
    }
    Some(normalize_canonical(raw, windows_style))
}

fn hashes_for_style(raw: &str, windows_style: bool) -> CwdHashes {
    let canon = normalized(raw, windows_style);
    let mut out = CwdHashes::new(cwd_hash_hex(canon.as_deref().unwrap_or(raw)));
    if !raw.is_empty() {
        out.add_legacy(cwd_hash_hex(raw));
    }
    if windows_style && let Some(canon) = &canon {
        out.add_legacy(cwd_hash_hex(&canon.replace('/', "\\")));
    }
    out
}

pub fn canonical_session_cwd(raw: &str) -> Option<String> {
    if raw.is_empty() || raw.contains('\0') || !Path::new(raw).is_absolute() {
        return None;
    }
    let resolved = std::fs::canonicalize(raw).ok()?;
    normalized(resolved.to_str()?, cfg!(windows))
}

pub fn session_cwd_hashes(raw: &str, style: HashStyle) -> CwdHashes {
    match style {
        HashStyle::Posix => hashes_for_style(raw, false),
        HashStyle::Windows => hashes_for_style(raw, true),
        HashStyle::Host => match canonical_session_cwd(raw) {
            Some(canon) => {
                let mut out = CwdHashes::new(cwd_hash_hex(&canon));
                if !raw.is_empty() {
                    out.add_legacy(cwd_hash_hex(raw));
                }
                if cfg!(windows) {
                    out.add_legacy(cwd_hash_hex(&canon.replace('/', "\\")));
                }
                out
            }
            None => hashes_for_style(raw, cfg!(windows)),
        },
    }
}

pub fn session_cwd_hash(raw: &str) -> String {
    session_cwd_hashes(raw, HashStyle::Host).canonical
}

fn is_sep(b: u8) -> bool {
    b == b'/' || b == b'\\'
}

pub fn find_repo_root(start: &str) -> Option<String> {
    let bytes = start.as_bytes();
    let mut dir_len = bytes.len();
    while dir_len > 1 && is_sep(bytes[dir_len - 1]) {
        dir_len -= 1;
    }
    while dir_len > 0 {
        let dir = &start[..dir_len];
        let git = Path::new(&native_separators(dir)).join(".git");
        if std::fs::symlink_metadata(&git).is_ok() || git.exists() {
            return Some(dir.to_string());
        }
        if dir_len == 1 {
            break;
        }
        let mut parent_len = dir_len;
        while parent_len > 1 && !is_sep(bytes[parent_len - 1]) {
            parent_len -= 1;
        }
        while parent_len > 1 && is_sep(bytes[parent_len - 1]) {
            parent_len -= 1;
        }
        if parent_len == dir_len {
            break;
        }
        dir_len = parent_len;
    }
    None
}

#[derive(Debug, Clone, Copy)]
pub struct RulesLookup<'a> {
    pub session_dir: &'a str,
    pub state_root: Option<&'a str>,
    pub project_root: &'a str,
    pub cwd: &'a str,
    pub legacy_root: Option<&'a str>,
}

pub fn native_separators(path: &str) -> String {
    if cfg!(windows) {
        path.replace('/', "\\")
    } else {
        path.to_string()
    }
}

fn is_cwd_hash(text: &str) -> bool {
    text.len() == 16 && text.bytes().all(|b| b.is_ascii_hexdigit())
}

pub fn rules_candidates(lookup: &RulesLookup<'_>, style: HashStyle) -> Vec<String> {
    let mut roots: Vec<String> = Vec::new();
    let add_root = |roots: &mut Vec<String>, root: &str| {
        if !root.is_empty() && !roots.iter().any(|r| r == root) {
            roots.push(root.to_string());
        }
    };
    if style == HashStyle::Host {
        let start = if lookup.cwd.is_empty() {
            lookup.project_root
        } else {
            lookup.cwd
        };
        if !start.is_empty()
            && let Some(repo) = find_repo_root(start)
        {
            add_root(&mut roots, &repo);
        }
    }
    add_root(&mut roots, lookup.project_root);
    add_root(&mut roots, lookup.cwd);

    let per_root: Vec<CwdHashes> = roots
        .iter()
        .map(|root| session_cwd_hashes(root, style))
        .collect();
    let mut hashes: Vec<String> = Vec::new();
    for entry in &per_root {
        if !hashes.contains(&entry.canonical) {
            hashes.push(entry.canonical.clone());
        }
    }
    for entry in &per_root {
        for legacy in &entry.legacy {
            if !hashes.contains(legacy) {
                hashes.push(legacy.clone());
            }
        }
    }

    let mut candidates: Vec<String> = Vec::new();
    let mut add = |candidate: String| {
        let candidate = native_separators(&candidate);
        if !candidates.contains(&candidate) {
            candidates.push(candidate);
        }
    };
    let non_empty = |root: Option<&'_ str>| root.filter(|r| !r.is_empty()).map(str::to_string);
    if let Some(state) = non_empty(lookup.state_root) {
        for hash in &hashes {
            add(format!("{state}/projects/{hash}/project-rules"));
        }
    }
    let session_dir = native_separators(lookup.session_dir);
    let session_parent = Path::new(&session_dir)
        .parent()
        .and_then(Path::to_str)
        .unwrap_or("");
    add(format!("{session_parent}/project-rules"));
    let session_hash = Path::new(session_parent)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("");
    let session_hash_is_cwd_hash = is_cwd_hash(session_hash);
    if session_hash_is_cwd_hash
        && let Some(projects_dir) = Path::new(session_parent).parent().and_then(Path::to_str)
    {
        for hash in &hashes {
            add(format!("{projects_dir}/{hash}/project-rules"));
        }
    }
    if let Some(legacy) = non_empty(lookup.legacy_root) {
        if session_hash_is_cwd_hash {
            add(format!("{legacy}/projects/{session_hash}/project-rules"));
        }
        for hash in &hashes {
            add(format!("{legacy}/projects/{hash}/project-rules"));
        }
    }
    candidates
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RulesFound {
    None,
    Found(String),
    Unavailable(String),
}

pub fn lookup_active_rules(lookup: &RulesLookup<'_>, style: HashStyle) -> RulesFound {
    for candidate in rules_candidates(lookup, style) {
        match std::fs::symlink_metadata(Path::new(&candidate).join("active.json")) {
            Ok(_) => return RulesFound::Found(candidate),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
            Err(_) => return RulesFound::Unavailable(candidate),
        }
    }
    RulesFound::None
}

pub fn has_active_project_rules(lookup: &RulesLookup<'_>) -> bool {
    matches!(
        lookup_active_rules(lookup, HashStyle::Host),
        RulesFound::Found(_)
    )
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RulesPlace {
    pub session_dir: String,
    pub state_root: String,
    pub workspace_root: String,
    pub legacy_root: Option<String>,
}

impl RulesPlace {
    pub fn for_session(
        state_dir: &Path,
        sessions_dir: Option<&Path>,
        workspace_root: &Path,
        session_id: &str,
    ) -> Self {
        let state_root = state_dir.display().to_string();
        let sessions_root = sessions_dir.unwrap_or(state_dir).display().to_string();
        let workspace_root = workspace_root.display().to_string();
        let session_dir = Path::new(&sessions_root)
            .join("projects")
            .join(session_cwd_hash(&workspace_root))
            .join(session_id)
            .display()
            .to_string();
        let legacy_root = (sessions_root != state_root).then(|| state_root.clone());
        Self {
            session_dir,
            state_root,
            workspace_root,
            legacy_root,
        }
    }

    pub fn lookup(&self) -> RulesLookup<'_> {
        RulesLookup {
            session_dir: &self.session_dir,
            state_root: Some(&self.state_root),
            project_root: &self.workspace_root,
            cwd: &self.workspace_root,
            legacy_root: self.legacy_root.as_deref(),
        }
    }
}

pub fn lean_install_dir_active(dir: &Path) -> bool {
    if !dir.join("staging").is_dir() && !dir.join("downloads").is_dir() {
        return false;
    }
    let lock_path = dir.join("install.lock");
    let Ok(file) = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(&lock_path)
        .or_else(|_| std::fs::OpenOptions::new().read(true).open(&lock_path))
    else {
        return false;
    };
    matches!(file.try_lock(), Err(std::fs::TryLockError::WouldBlock))
}

pub fn lean_wait_active(
    prefix_dir: Option<&Path>,
    state_dir: &Path,
    rules: &RulesLookup<'_>,
) -> bool {
    if !has_active_project_rules(rules) {
        return false;
    }
    if let Some(prefix) = prefix_dir
        && lean_install_dir_active(&prefix.join("libexec").join("metacodes"))
    {
        return true;
    }
    lean_install_dir_active(&state_dir.join("components").join("lean-kernel"))
}

pub fn constraints_enforce_project_rules(constraints: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(constraints)
        .ok()
        .and_then(|v| v.get("project_rules").and_then(serde_json::Value::as_bool))
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xxhash64_matches_zig_std_vectors() {
        assert_eq!(cwd_hash_hex(""), "ef46db3751d8e999");
        assert_eq!(cwd_hash_hex("abc"), "44bc2cf5ad770999");
        assert_eq!(cwd_hash_hex("hello"), "26c7827d889f6da3");
    }

    #[test]
    fn lean_wait_active_uses_writable_lock_handle_and_scopes_to_cwd() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let base = tmp.path().canonicalize().expect("canonical tempdir");
        let state = base.join("state");
        let prefix = base.join("prefix");
        let current = base.join("current-project");
        let other = base.join("other-project");
        let target = prefix.join("libexec").join("metacodes");
        std::fs::create_dir_all(&state).expect("mkdir state");
        std::fs::create_dir_all(&current).expect("mkdir current");
        std::fs::create_dir_all(&other).expect("mkdir other");
        std::fs::create_dir_all(&target).expect("mkdir target");
        let sid = "0123456789abcdef01234601";
        let current_place = RulesPlace::for_session(&state, None, &current, sid);
        let other_place = RulesPlace::for_session(&state, None, &other, sid);

        assert!(!lean_wait_active(
            Some(&prefix),
            &state,
            &current_place.lookup()
        ));

        let lock_path = target.join("install.lock");
        let holder = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(&lock_path)
            .expect("open lock");
        holder.try_lock().expect("acquire exclusive lock");

        let other_rules = state
            .join("projects")
            .join(session_cwd_hash(other.to_str().unwrap()))
            .join("project-rules");
        std::fs::create_dir_all(&other_rules).expect("mkdir other rules");
        std::fs::write(other_rules.join("active.json"), "{}").expect("write other active");

        assert!(has_active_project_rules(&other_place.lookup()));
        assert!(!lean_wait_active(
            Some(&prefix),
            &state,
            &other_place.lookup()
        ));

        std::fs::create_dir_all(target.join("staging")).expect("mkdir staging");

        assert!(!has_active_project_rules(&current_place.lookup()));
        assert!(!lean_wait_active(
            Some(&prefix),
            &state,
            &current_place.lookup()
        ));
        assert!(has_active_project_rules(&other_place.lookup()));
        assert!(lean_wait_active(
            Some(&prefix),
            &state,
            &other_place.lookup()
        ));

        let current_rules = state
            .join("projects")
            .join(session_cwd_hash(current.to_str().unwrap()))
            .join("project-rules");
        std::fs::create_dir_all(&current_rules).expect("mkdir current rules");
        std::fs::write(current_rules.join("active.json"), "{}").expect("write current active");

        assert!(has_active_project_rules(&current_place.lookup()));
        assert!(lean_wait_active(
            Some(&prefix),
            &state,
            &current_place.lookup()
        ));

        holder.unlock().expect("unlock lock");
        drop(holder);
        assert!(!lean_wait_active(
            Some(&prefix),
            &state,
            &current_place.lookup()
        ));

        assert!(constraints_enforce_project_rules(
            r#"{"project_rules":true}"#
        ));
        assert!(!constraints_enforce_project_rules(
            r#"{"project_rules":false}"#
        ));
        assert!(!constraints_enforce_project_rules("{}"));
    }
}
