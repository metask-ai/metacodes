use std::env;
use std::fs;
use std::path::Path;
use std::path::PathBuf;

const BUNDLE_ENV: &str = "METASK_AGENTCORE_BUNDLE_DIR";

fn main() {
    if let Err(error) = configure() {
        panic!("metacodes-tui-agentcore-sys: {error}");
    }
}

fn configure() -> Result<(), String> {
    println!("cargo:rerun-if-env-changed={BUNDLE_ENV}");
    let bundle = env::var_os(BUNDLE_ENV).map(PathBuf::from).ok_or_else(|| {
        format!("set {BUNDLE_ENV} to an AgentCore bundle root (zig build agentcore:rust -Dtarget=<triple>)")
    })?;
    let out_dir = PathBuf::from(required_env("OUT_DIR")?);
    write_sources(&bundle, &out_dir)?;
    emit_abi_cfgs(&bundle)?;
    link_library(&bundle, &out_dir)
}

fn emit_abi_cfgs(bundle: &Path) -> Result<(), String> {
    println!("cargo:rustc-check-cfg=cfg(agentcore_has_sessions_dir)");
    let raw_path = bundle.join("bindings/rust/src/raw.rs");
    if raw_path.is_file() {
        let raw_src = read(&raw_path)?;
        if raw_src.contains("pub sessions_dir:") {
            println!("cargo:rustc-cfg=agentcore_has_sessions_dir");
        }
    }
    Ok(())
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
