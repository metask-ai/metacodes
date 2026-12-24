use std::path::Path;

fn main() {
    let source =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../packages/base/src/version.zig");
    println!("cargo:rerun-if-changed={}", source.display());
    let version = std::fs::read_to_string(&source)
        .ok()
        .and_then(|text| {
            text.lines()
                .find_map(|line| line.trim().strip_prefix("pub const semver = \""))
                .and_then(|rest| rest.split('"').next())
                .map(str::to_string)
        })
        .unwrap_or_else(|| std::env::var("CARGO_PKG_VERSION").unwrap_or_default());
    println!("cargo:rustc-env=METACODES_VERSION={version}");
    if std::env::var("TARGET").is_ok_and(|target| target.ends_with("-windows-msvc")) {
        println!("cargo:rustc-link-arg-bin=metacodes-tui=/STACK:8388608");
    }
}
