#![allow(dead_code)]

use std::path::Path;

#[cfg(unix)]
pub fn script_path() -> &'static Path {
    use std::path::PathBuf;
    use std::sync::OnceLock;

    static SCRIPT: OnceLock<PathBuf> = OnceLock::new();
    SCRIPT.get_or_init(|| {
        let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
        PathBuf::from(dir).join("tests/common/script.sh")
    })
}

#[cfg(unix)]
pub fn script(path: &Path, body: &str) {
    let mut text = path.as_os_str().to_owned();
    text.push(".body");
    std::fs::write(&text, body).expect("script body");
    if std::fs::symlink_metadata(path).is_err() {
        std::os::unix::fs::symlink(script_path(), path).expect("script link");
    }
}

#[cfg(unix)]
pub fn copy(from: &Path, to: &Path) {
    let status = std::process::Command::new("cp")
        .arg(from)
        .arg(to)
        .status()
        .expect("cp");
    assert!(
        status.success(),
        "cp {} {}: {status}",
        from.display(),
        to.display()
    );
}

#[cfg(not(unix))]
pub fn copy(from: &Path, to: &Path) {
    std::fs::copy(from, to).expect("copy");
}
