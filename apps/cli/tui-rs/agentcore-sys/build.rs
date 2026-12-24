use std::env;
use std::fs;
use std::path::Path;
use std::path::PathBuf;

#[path = "src/abi_features.rs"]
mod abi_features;
#[path = "src/link_mode.rs"]
mod link_mode;

use abi_features::AbiFeatures;
use abi_features::RELEASE_ENV;

use link_mode::parse_link_mode;
use link_mode::LinkMode;
use link_mode::LINK_ENV;

const BUNDLE_ENV: &str = "METASK_AGENTCORE_BUNDLE_DIR";

fn main() {
    if let Err(error) = configure() {
        panic!("metacodes-tui-agentcore-sys: {error}");
    }
}

fn configure() -> Result<(), String> {
    println!("cargo:rerun-if-env-changed={BUNDLE_ENV}");
    println!("cargo:rerun-if-env-changed={LINK_ENV}");
    let mode = link_mode()?;
    let bundle = env::var_os(BUNDLE_ENV).map(PathBuf::from).ok_or_else(|| {
        format!("set {BUNDLE_ENV} to an AgentCore bundle root (zig build agentcore:rust -Dtarget=<triple>)")
    })?;
    let out_dir = PathBuf::from(required_env("OUT_DIR")?);
    write_sources(&bundle, &out_dir)?;
    emit_abi_cfgs(&bundle)?;
    emit_bundle_version(&bundle)?;
    match mode {
        LinkMode::Static => link_library(&bundle, &out_dir),
        LinkMode::External => Ok(()),
    }
}

fn link_mode() -> Result<LinkMode, String> {
    parse_link_mode(env::var(LINK_ENV))
}

fn emit_abi_cfgs(bundle: &Path) -> Result<(), String> {
    println!("cargo:rustc-check-cfg=cfg(agentcore_has_sessions_dir)");
    println!("cargo:rustc-check-cfg=cfg(agentcore_has_auto_title)");
    println!("cargo:rustc-check-cfg=cfg(agentcore_has_rename_session)");
    println!("cargo:rustc-check-cfg=cfg(agentcore_has_shared_sessions)");
    println!("cargo:rustc-check-cfg=cfg(agentcore_has_import_progress)");
    println!("cargo:rerun-if-env-changed={RELEASE_ENV}");
    let source = |name: &str| -> Result<String, String> {
        let path = bundle.join("bindings/rust/src").join(name);
        if path.is_file() {
            read(&path)
        } else {
            Ok(String::new())
        }
    };
    let features = AbiFeatures::probe(&source("raw.rs")?, &source("lib.rs")?);
    if features.sessions_dir {
        println!("cargo:rustc-cfg=agentcore_has_sessions_dir");
    }
    if features.auto_title {
        println!("cargo:rustc-cfg=agentcore_has_auto_title");
    }
    if features.rename_session {
        println!("cargo:rustc-cfg=agentcore_has_rename_session");
    }
    if features.shared_sessions {
        println!("cargo:rustc-cfg=agentcore_has_shared_sessions");
    }
    if features.import_progress {
        println!("cargo:rustc-cfg=agentcore_has_import_progress");
    }
    if env::var_os(RELEASE_ENV).is_some_and(|v| v == "1") {
        if let Some(gap) = features.release_gap() {
            return Err(gap);
        }
    }
    Ok(())
}

fn emit_bundle_version(bundle: &Path) -> Result<(), String> {
    let manifest_path = bundle.join("manifest.json");
    let version = if manifest_path.is_file() {
        println!("cargo:rerun-if-changed={}", manifest_path.display());
        let text = read(&manifest_path)?;
        parse_top_level_json_string(&text, "version")
            .ok_or_else(|| format!("missing top-level version in {}", manifest_path.display()))?
    } else {
        let cargo_path = bundle.join("bindings/rust/Cargo.toml");
        println!("cargo:rerun-if-changed={}", cargo_path.display());
        let text = read(&cargo_path)?;
        parse_toml_string(&text, "version")
            .ok_or_else(|| format!("missing version in {}", cargo_path.display()))?
    };
    println!("cargo:rustc-env=METASK_AGENTCORE_BUNDLE_VERSION={version}");
    Ok(())
}

fn parse_top_level_json_string(text: &str, key: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut i = 0;
    let mut depth = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'{' => {
                depth += 1;
                i += 1;
            }
            b'}' => {
                depth = depth.saturating_sub(1);
                i += 1;
            }
            b'"' => {
                let (s, next) = parse_json_string(text, i)?;
                i = next;
                if depth == 1 && s == key {
                    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                        i += 1;
                    }
                    if bytes.get(i) == Some(&b':') {
                        i += 1;
                        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                            i += 1;
                        }
                        if bytes.get(i) == Some(&b'"') {
                            let (val, _) = parse_json_string(text, i)?;
                            return Some(val);
                        }
                    }
                }
            }
            _ => i += 1,
        }
    }
    None
}

fn parse_json_string(text: &str, start: usize) -> Option<(String, usize)> {
    let mut chars = text[start..].char_indices();
    if chars.next()?.1 != '"' {
        return None;
    }
    let mut out = String::new();
    let mut escaped = false;
    for (rel, ch) in chars {
        if escaped {
            out.push(ch);
            escaped = false;
            continue;
        }
        match ch {
            '\\' => escaped = true,
            '"' => return Some((out, start + rel + 1)),
            _ => out.push(ch),
        }
    }
    None
}

fn parse_toml_string(text: &str, key: &str) -> Option<String> {
    for line in text.lines() {
        let trimmed = line.trim();
        let Some((lhs, rhs)) = trimmed.split_once('=') else {
            continue;
        };
        if lhs.trim() == key {
            let rhs = rhs.trim();
            if let Some(inner) = rhs.strip_prefix('"').and_then(|s| s.strip_suffix('"')) {
                return Some(inner.to_string());
            }
        }
    }
    None
}

fn write_sources(bundle: &Path, out_dir: &Path) -> Result<(), String> {
    let src = bundle.join("bindings/rust/src");
    let lib = read(&src.join("lib.rs"))?;
    let mut generated = String::new();
    for line in lib.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("#![") {
            continue;
        }
        if let Some(name) = module_decl(trimmed) {
            let file = src.join(format!("{name}.rs"));
            if !file.is_file() {
                return Err(format!("missing {}", file.display()));
            }
            println!("cargo:rerun-if-changed={}", file.display());
            generated.push_str(&format!("#[path = {:?}]\n", file.display().to_string()));
            generated.push_str(line);
            generated.push('\n');
            continue;
        }
        generated.push_str(line);
        generated.push('\n');
    }
    println!("cargo:rerun-if-changed={}", src.join("lib.rs").display());
    fs::write(out_dir.join("agentcore_sdk.rs"), generated)
        .map_err(|error| format!("cannot write generated bindings: {error}"))
}

fn module_decl(line: &str) -> Option<&str> {
    let body = line.strip_suffix(';')?;
    let name = body
        .strip_prefix("pub mod ")
        .or_else(|| body.strip_prefix("mod "))?;
    if name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
        Some(name)
    } else {
        None
    }
}

fn link_library(bundle: &Path, out_dir: &Path) -> Result<(), String> {
    let config_path = bundle.join("bindings/rust/link.cfg");
    println!("cargo:rerun-if-changed={}", config_path.display());
    let config = read(&config_path)?;
    let cargo_target = required_env("TARGET")?;
    let directives = parse_link_config(&config, &cargo_target)?;
    let windows = cargo_target.contains("windows");
    let library_file = if windows {
        "metask_agentcore.lib"
    } else {
        "libmetask_agentcore.a"
    };
    let library_path = bundle.join("lib").join(library_file);
    if !library_path.is_file() {
        return Err(format!("missing static library {}", library_path.display()));
    }
    println!("cargo:rerun-if-changed={}", library_path.display());
    let search_dir = if windows {
        bundle.join("lib")
    } else {
        let archive = out_dir.join(library_file);
        fs::copy(&library_path, &archive)
            .map_err(|error| format!("cannot copy {}: {error}", library_path.display()))?;
        out_dir.to_path_buf()
    };
    println!("cargo:rustc-link-search=native={}", search_dir.display());
    if windows {
        println!("cargo:rustc-link-lib=static:+verbatim={library_file}");
    } else {
        println!("cargo:rustc-link-lib=static=metask_agentcore");
    }
    for (kind, name) in directives {
        if kind == "framework" {
            println!("cargo:rustc-link-lib=framework={name}");
        } else {
            println!("cargo:rustc-link-lib={name}");
        }
    }
    Ok(())
}

fn parse_link_config<'a>(
    config: &'a str,
    cargo_target: &str,
) -> Result<Vec<(&'a str, &'a str)>, String> {
    let mut lines = config.lines();
    let bundle_target = lines
        .next()
        .and_then(|line| line.strip_prefix("target="))
        .filter(|target| valid_name(target))
        .ok_or_else(|| "invalid or missing target in bindings/rust/link.cfg".to_owned())?;
    if cargo_target != bundle_target {
        return Err(format!(
            "bundle target mismatch: Cargo TARGET={cargo_target}, bundle target={bundle_target}"
        ));
    }
    let mut directives = Vec::new();
    for (index, line) in lines.enumerate() {
        let (kind, name) = line
            .split_once('=')
            .filter(|(_, name)| valid_name(name))
            .ok_or_else(|| format!("invalid link.cfg line {}", index + 2))?;
        match kind {
            "library" | "framework" => directives.push((kind, name)),
            _ => return Err(format!("unknown link.cfg directive {kind}")),
        }
    }
    Ok(directives)
}

fn valid_name(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-' | b'.'))
}

fn read(path: &Path) -> Result<String, String> {
    fs::read_to_string(path).map_err(|error| format!("cannot read {}: {error}", path.display()))
}

fn required_env(name: &str) -> Result<String, String> {
    env::var(name).map_err(|_| format!("required environment variable {name} is missing"))
}
