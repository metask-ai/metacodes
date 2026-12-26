use std::path::Path;

#[path = "build/l10n.rs"]
mod l10n;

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
    write_messages();
}

fn write_messages() {
    let read = |name: &str| {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("l10n")
            .join(name);
        println!("cargo:rerun-if-changed={}", path.display());
        std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
    };
    println!("cargo:rerun-if-changed=build/l10n.rs");
    let source = l10n::generate(&read("en.json"), &read("zh-CN.json"))
        .unwrap_or_else(|why| panic!("l10n/{why}"));
    let out = std::env::var_os("OUT_DIR").expect("cargo sets OUT_DIR");
    std::fs::write(Path::new(&out).join("l10n.rs"), source).expect("write the messages");
}
