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

pub fn workspace_cwd_hashes(workspace_root: &Path) -> Vec<String> {
    let mut hashes = Vec::new();
    let mut push_unique = |candidate: &str| {
        if candidate.is_empty() {
            return;
        }
        let h = cwd_hash_hex(candidate);
        if !hashes.contains(&h) {
            hashes.push(h);
        }
    };

    if let Ok(resolved) = workspace_root.canonicalize()
        && let Some(text) = resolved.to_str()
    {
        let canonical = normalize_canonical(text, cfg!(windows));
        push_unique(&canonical);
    }

    if let Some(raw) = workspace_root.to_str() {
        push_unique(raw);
        if cfg!(windows) {
            push_unique(&raw.replace('\\', "/"));
        }
    }

    hashes
}

pub fn has_active_project_rules(state_dir: &Path, workspace_root: &Path) -> bool {
    let legacy = state_dir.join("project-rules").join("active.json");
    if std::fs::symlink_metadata(legacy).is_ok() {
        return true;
    }
    let projects_dir = state_dir.join("projects");
    workspace_cwd_hashes(workspace_root)
        .into_iter()
        .any(|hash| {
            std::fs::symlink_metadata(
                projects_dir
                    .join(hash)
                    .join("project-rules")
                    .join("active.json"),
            )
            .is_ok()
        })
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
    workspace_root: &Path,
) -> bool {
    if !has_active_project_rules(state_dir, workspace_root) {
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
        let state = tmp.path().join("state");
        let prefix = tmp.path().join("prefix");
        let current = tmp.path().join("current-project");
        let other = tmp.path().join("other-project");
        let target = prefix.join("libexec").join("metacodes");
        std::fs::create_dir_all(&state).expect("mkdir state");
        std::fs::create_dir_all(&current).expect("mkdir current");
        std::fs::create_dir_all(&other).expect("mkdir other");
        std::fs::create_dir_all(&target).expect("mkdir target");

        assert!(!lean_wait_active(Some(&prefix), &state, &current));

        let lock_path = target.join("install.lock");
        let holder = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(&lock_path)
            .expect("open lock");
        holder.try_lock().expect("acquire exclusive lock");

        let other_hash = workspace_cwd_hashes(&other)
            .into_iter()
            .next()
            .expect("other hash");
        let other_rules = state
            .join("projects")
            .join(other_hash)
            .join("project-rules");
        std::fs::create_dir_all(&other_rules).expect("mkdir other rules");
        std::fs::write(other_rules.join("active.json"), "{}").expect("write other active");

        assert!(has_active_project_rules(&state, &other));
        assert!(!lean_wait_active(Some(&prefix), &state, &other));

        std::fs::create_dir_all(target.join("staging")).expect("mkdir staging");

        assert!(!has_active_project_rules(&state, &current));
        assert!(!lean_wait_active(Some(&prefix), &state, &current));
        assert!(has_active_project_rules(&state, &other));
        assert!(lean_wait_active(Some(&prefix), &state, &other));

        let current_hash = workspace_cwd_hashes(&current)
            .into_iter()
            .next()
            .expect("current hash");
        let current_rules = state
            .join("projects")
            .join(current_hash)
            .join("project-rules");
        std::fs::create_dir_all(&current_rules).expect("mkdir current rules");
        std::fs::write(current_rules.join("active.json"), "{}").expect("write current active");

        assert!(has_active_project_rules(&state, &current));
        assert!(lean_wait_active(Some(&prefix), &state, &current));

        holder.unlock().expect("unlock lock");
        drop(holder);
        assert!(!lean_wait_active(Some(&prefix), &state, &current));

        assert!(constraints_enforce_project_rules(
            r#"{"project_rules":true}"#
        ));
        assert!(!constraints_enforce_project_rules(
            r#"{"project_rules":false}"#
        ));
        assert!(!constraints_enforce_project_rules("{}"));
    }
}
