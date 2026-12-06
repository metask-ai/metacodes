use std::path::Path;
use std::sync::Arc;
use std::sync::Barrier;
use std::sync::atomic::AtomicUsize;
use std::sync::atomic::Ordering;
use std::time::Duration;

use metacodes_tui::route::config_store;
use serde_json::Value;

#[test]
fn the_claim_name_matches_the_zig_lock() {
    let content = b"4242 1733480000123";
    assert_eq!(
        config_store::fingerprint(1_733_480_000_123_456_789, 15, content),
        0x32aa_a7b1_6030_c796
    );
    assert_eq!(
        config_store::claim_path(
            Path::new("/s/config.json.lock"),
            1_733_480_000_123_456_789,
            15,
            content,
            3
        ),
        Path::new("/s/config.json.lock.claim.32aaa7b16030c796.3")
    );
}

fn writers_never_overlap(root: &Path, writers: usize) -> usize {
    let inside = Arc::new(AtomicUsize::new(0));
    let most = Arc::new(AtomicUsize::new(0));
    let start = Arc::new(Barrier::new(writers));
    let handles: Vec<_> = (0..writers)
        .map(|_| {
            let (root, inside, most, start) = (
                root.to_path_buf(),
                inside.clone(),
                most.clone(),
                start.clone(),
            );
            std::thread::spawn(move || {
                start.wait();
                config_store::commit(&root, |doc| {
                    let now = inside.fetch_add(1, Ordering::SeqCst) + 1;
                    most.fetch_max(now, Ordering::SeqCst);
                    std::thread::sleep(Duration::from_millis(15));
                    let n = doc.get("n").and_then(Value::as_u64).unwrap_or(0);
                    doc.insert("n".into(), Value::from(n + 1));
                    inside.fetch_sub(1, Ordering::SeqCst);
                    Ok(())
                })
                .expect("commit")
            })
        })
        .collect();
    for h in handles {
        h.join().unwrap();
    }
    most.load(Ordering::SeqCst)
}

fn count(root: &Path) -> u64 {
    config_store::load(root).unwrap()["n"].as_u64().unwrap()
}

fn leftovers(root: &Path) -> Vec<String> {
    std::fs::read_dir(root)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|n| n != "config.json")
        .collect()
}

#[test]
fn concurrent_writers_take_turns() {
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(writers_never_overlap(dir.path(), 8), 1);
    assert_eq!(count(dir.path()), 8);
    assert_eq!(leftovers(dir.path()), Vec::<String>::new());
}

#[test]
fn writers_racing_for_one_stale_lock_get_it_one_at_a_time() {
    let dir = tempfile::tempdir().unwrap();
    for round in 1..=10u64 {
        std::fs::write(dir.path().join("config.json.lock"), "1 1000").unwrap();
        assert_eq!(writers_never_overlap(dir.path(), 8), 1, "round {round}");
        assert_eq!(count(dir.path()), round * 8);
        assert_eq!(leftovers(dir.path()), Vec::<String>::new(), "round {round}");
    }
}

#[test]
fn a_stale_lock_someone_else_already_replaced_is_left_alone() {
    let dir = tempfile::tempdir().unwrap();
    let lock = dir.path().join("config.json.lock");
    std::fs::write(&lock, "1 1000").unwrap();
    let seen = config_store::record_of(&lock).expect("stale lock");
    std::fs::remove_file(&lock).unwrap();
    std::fs::write(&lock, "4242 9999999999999").unwrap();
    assert!(!config_store::steal_observed(&lock, &seen));
    assert_eq!(
        std::fs::read_to_string(&lock).unwrap(),
        "4242 9999999999999"
    );
    std::fs::remove_file(&lock).unwrap();
    assert_eq!(leftovers(dir.path()), Vec::<String>::new());
}

#[test]
fn a_thief_backs_off_when_someone_else_holds_a_fresh_claim() {
    let dir = tempfile::tempdir().unwrap();
    let lock = dir.path().join("config.json.lock");
    std::fs::write(&lock, "1 1000").unwrap();
    let seen = config_store::record_of(&lock).expect("stale lock");
    let first = seen.claim(&lock, 0);
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis();
    std::fs::write(&first, format!("4242 {now}")).unwrap();
    assert!(!config_store::steal_observed(&lock, &seen));
    assert!(!seen.claim(&lock, 1).exists());
    assert!(first.exists());
    assert_eq!(std::fs::read_to_string(&lock).unwrap(), "1 1000");
}

#[test]
fn a_thief_skips_a_stale_claim_and_takes_the_lock() {
    let dir = tempfile::tempdir().unwrap();
    let lock = dir.path().join("config.json.lock");
    std::fs::write(&lock, "1 1000").unwrap();
    let seen = config_store::record_of(&lock).expect("stale lock");
    let first = seen.claim(&lock, 0);
    std::fs::write(&first, "4242 1000").unwrap();
    assert!(config_store::steal_observed(&lock, &seen));
    assert_ne!(std::fs::read_to_string(&lock).unwrap(), "1 1000");
    assert!(!seen.claim(&lock, 1).exists());
    std::fs::remove_file(&first).unwrap();
    std::fs::remove_file(&lock).unwrap();
    assert_eq!(leftovers(dir.path()), Vec::<String>::new());
}

#[cfg(unix)]
#[test]
fn the_config_file_is_written_private_and_whole() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let target = config_store::path(dir.path());
    std::fs::write(&target, "{\"keep\": 1}\n").unwrap();
    std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o644)).unwrap();
    std::fs::write(dir.path().join("config.json.tmp"), "left by a crash").unwrap();
    config_store::commit(dir.path(), |doc| {
        doc.insert("added".into(), Value::from(true));
        Ok(())
    })
    .unwrap();
    let mode = std::fs::metadata(&target).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600);
    let doc = config_store::load(dir.path()).unwrap();
    assert_eq!(doc["keep"], 1);
    assert_eq!(doc["added"], true);
    assert_eq!(leftovers(dir.path()), Vec::<String>::new());
}
