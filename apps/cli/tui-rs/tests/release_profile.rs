use std::collections::BTreeMap;
use std::path::PathBuf;

fn release_profile() -> BTreeMap<String, String> {
    let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
    let manifest =
        std::fs::read_to_string(PathBuf::from(dir).join("Cargo.toml")).expect("read Cargo.toml");
    let mut in_release = false;
    let mut seen = false;
    let mut keys = BTreeMap::new();
    for line in manifest.lines().map(str::trim) {
        if line.starts_with('[') {
            in_release = line == "[profile.release]";
            seen |= in_release;
            continue;
        }
        if !in_release || line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (key, value) = line.split_once('=').expect("key = value");
        let previous = keys.insert(key.trim().to_string(), value.trim().to_string());
        assert!(
            previous.is_none(),
            "{} is set twice in [profile.release]",
            key.trim()
        );
    }
    assert!(seen, "Cargo.toml has no [profile.release]");
    keys
}

#[test]
fn release_profile_links_one_optimized_unit_for_size() {
    let profile = release_profile();
    let expected: BTreeMap<String, String> = [
        ("codegen-units", "1"),
        ("lto", "\"fat\""),
        ("opt-level", "\"z\""),
        ("strip", "true"),
    ]
    .into_iter()
    .map(|(key, value)| (key.to_string(), value.to_string()))
    .collect();
    assert_eq!(profile, expected);
}

#[test]
fn release_profile_keeps_panics_unwinding() {
    let profile = release_profile();
    assert_eq!(profile.get("panic"), None);
}
