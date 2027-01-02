use std::path::Path;

#[path = "build/l10n.rs"]
mod l10n;

fn main() {
    let manifest = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
    let manifest_dir = Path::new(&manifest);
    let source = manifest_dir.join("../../../packages/base/src/version.zig");
    println!("cargo:rerun-if-changed=../../../packages/base/src/version.zig");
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
    write_messages(manifest_dir);
}

fn write_messages(manifest_dir: &Path) {
    let read = |name: &str| {
        let path = manifest_dir.join("l10n").join(name);
        println!("cargo:rerun-if-changed=l10n/{name}");
        std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
    };
    println!("cargo:rerun-if-changed=build/l10n.rs");
    let source = l10n::generate(&read("en.json"), &read("zh-CN.json"))
        .unwrap_or_else(|why| panic!("l10n/{why}"));
    let out = std::env::var_os("OUT_DIR").expect("cargo sets OUT_DIR");
    std::fs::write(Path::new(&out).join("l10n.rs"), source).expect("write the messages");
}
