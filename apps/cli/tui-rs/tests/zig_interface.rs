use std::path::Path;
use std::path::PathBuf;
use std::process::Command;
use std::process::Stdio;
use std::time::Duration;
use std::time::Instant;

#[path = "common/runnable.rs"]
mod runnable;

const HEADLESS_ONLY_ENVS: [&str; 3] = [
    "METACODES_API_KEY_FD",
    "METACODES_RECORD_DIR",
    "METACODES_LONG_HORIZON_ARM",
];

const ZIG_PROGRAM: &str = if cfg!(windows) {
    "metacodes.exe"
} else {
    "metacodes"
};

static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());

struct Install {
    _serial: std::sync::MutexGuard<'static, ()>,
    _dir: tempfile::TempDir,
    bin: PathBuf,
    tui: PathBuf,
}

fn copy_tui(to: &Path) {
    let bin = std::env::var_os("CARGO_BIN_EXE_metacodes-tui")
        .expect("cargo sets CARGO_BIN_EXE_metacodes-tui");
    runnable::copy(Path::new(&bin), to);
}

fn install(with_zig: bool) -> Install {
    let serial = SERIAL
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let dir = tempfile::tempdir().expect("prefix");
    let bin = dir.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let tui = bin.join(if cfg!(windows) {
        "metacodes-tui.exe"
    } else {
        "metacodes-tui"
    });
    copy_tui(&tui);
    if with_zig {
        write_zig_stub(&bin.join(ZIG_PROGRAM), &bin.join("seen"));
    }
    Install {
        _serial: serial,
        _dir: dir,
        bin,
        tui,
    }
}

#[cfg(unix)]
fn write_zig_stub(path: &Path, seen: &Path) {
    let script = format!(
        "{{ for a in \"$@\"; do printf 'arg=%s\\n' \"$a\"; done; printf 'tui=%s\\n' \"$METACODES_TUI\"; printf 'update=%s\\n' \"$METACODES_NO_UPDATE_CHECK\"; printf 'setup=%s\\n' \"$METACODES_NO_TERMINAL_SETUP_OFFER\"; printf 'invoked=%s\\n' \"$METACODES_INVOKED_COMMAND\"; }} > '{}'\necho zig-interface-ran\nexit 7\n",
        seen.display()
    );
    runnable::script(path, &script);
}

#[cfg(windows)]
fn write_zig_stub(path: &Path, _seen: &Path) {
    copy_tui(path);
}

fn run(program: &Path, args: &[&str], envs: &[(&str, &str)]) -> (i32, String, String) {
    let home = tempfile::tempdir().expect("home");
    let mut command = Command::new(program);
    command
        .args(args)
        .env_clear()
        .env("PATH", std::env::var("PATH").unwrap_or_default())
        .env("HOME", home.path())
        .envs(envs.iter().copied())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command.spawn().expect("spawn");
    let deadline = Instant::now() + Duration::from_secs(20);
    while child.try_wait().expect("wait").is_none() {
        if Instant::now() > deadline {
            let _ = child.kill();
            panic!("{args:?} did not exit");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let out = child.wait_with_output().expect("output");
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

#[test]
fn an_unsupported_flag_is_refused_with_metacodes_beside_the_tui_and_nothing_else_starts() {
    let install = install(true);
    let (code, out, err) = run(
        &install.tui,
        &["--model", "m", "--plugin-dir", "p", "--lsp", "two words"],
        &[("METACODES_INVOKED_COMMAND", "metacodes-dev")],
    );
    assert_eq!(code, 2, "{out}{err}");
    assert_eq!(out, "");
    assert_eq!(
        err,
        "error: unknown flag '--plugin-dir' (use --help to list supported flags)\n"
    );
    assert!(!install.bin.join("seen").exists());
}

#[test]
fn the_built_in_interface_switch_is_an_unknown_flag() {
    let install = install(true);
    let (code, _, err) = run(&install.tui, &["--zig-tui"], &[("METACODES_TUI", "zig")]);
    assert_eq!(code, 2, "{err}");
    assert_eq!(
        err,
        "error: unknown flag '--zig-tui' (use --help to list supported flags)\n"
    );
    assert!(!install.bin.join("seen").exists());
}

#[cfg(unix)]
#[test]
fn a_non_utf8_argument_is_refused_with_exit_2() {
    use std::os::unix::ffi::OsStrExt;
    let install = install(true);
    let raw = std::ffi::OsStr::from_bytes(b"caf\xe9");
    let out = Command::new(&install.tui)
        .arg("--add-dir")
        .arg(raw)
        .env("HOME", install.bin.as_os_str())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .expect("output");
    assert_eq!(out.status.code(), Some(2));
    assert_eq!(
        String::from_utf8_lossy(&out.stderr),
        "error: argument 'caf\u{fffd}' is not UTF-8 (use --help to list supported flags)\n"
    );
    assert!(!install.bin.join("seen").exists());
}

#[test]
fn an_environment_setting_only_a_headless_run_reads_is_refused_with_metacodes_beside_the_tui() {
    for name in HEADLESS_ONLY_ENVS {
        for value in ["3", ""] {
            let install = install(true);
            let (code, out, err) = run(&install.tui, &["--model", "m"], &[(name, value)]);
            assert_eq!(code, 2, "{name}={value:?}: {out}{err}");
            assert_eq!(out, "", "{name}");
            assert_eq!(
                err,
                format!(
                    "error: an interactive session does not read {name}; unset it, or pass -p/--print to run headless\n"
                )
            );
            assert!(!install.bin.join("seen").exists(), "{name}");
        }
    }
}

#[test]
fn an_environment_setting_only_a_headless_run_reads_is_refused_without_metacodes_beside_it() {
    let install = install(false);
    for name in HEADLESS_ONLY_ENVS {
        let (code, out, err) = run(&install.tui, &["--demo"], &[(name, "x")]);
        assert_eq!(code, 2, "{name}: {out}{err}");
        assert_eq!(
            err,
            format!(
                "error: an interactive session does not read {name}; unset it, or pass -p/--print to run headless\n"
            )
        );
    }
}

#[test]
fn a_supported_flag_with_a_bad_value_is_refused_before_an_environment_refusal() {
    let install = install(true);
    let (code, _, err) = run(
        &install.tui,
        &["--model"],
        &[("METACODES_RECORD_DIR", "/tmp/r")],
    );
    assert_eq!(code, 2, "{err}");
    assert_eq!(
        err,
        "error: missing value for --model (use --help to list supported flags)\n"
    );
    assert!(!install.bin.join("seen").exists());
}

#[test]
fn a_supported_flag_with_a_bad_value_is_refused_before_an_unknown_flag() {
    let install = install(true);
    let (code, out, err) = run(
        &install.tui,
        &["--permission", "yolo", "--plugin-dir", "p"],
        &[],
    );
    assert_eq!(code, 2, "{out}{err}");
    assert_eq!(
        err,
        "error: invalid permission mode 'yolo' (use --help to list supported flags)\n"
    );
    assert!(!install.bin.join("seen").exists());
}

#[test]
fn without_metacodes_beside_it_an_unsupported_flag_is_refused() {
    let install = install(false);
    let (code, _, err) = run(&install.tui, &["--plugin-dir", "p"], &[]);
    assert_eq!(code, 2);
    assert_eq!(
        err,
        "error: unknown flag '--plugin-dir' (use --help to list supported flags)\n"
    );
}

#[test]
fn a_metacodes_beside_the_tui_that_cannot_start_is_never_tried() {
    let install = install(false);
    std::fs::write(install.bin.join(ZIG_PROGRAM), b"not a program").unwrap();
    let (code, _, err) = run(&install.tui, &["--plugin-dir", "p"], &[]);
    assert_eq!(code, 2, "{err}");
    assert_eq!(
        err,
        "error: unknown flag '--plugin-dir' (use --help to list supported flags)\n"
    );
}

#[test]
fn the_openai_protocol_and_auth_precedence_flags_start_the_tui_without_starting_metacodes() {
    for args in [
        [
            "--openai-protocol",
            "responses",
            "--auth-precedence",
            "oauth-first",
        ],
        [
            "--openai-protocol",
            "chat",
            "--auth-precedence",
            "api-key-first",
        ],
        [
            "--openai-protocol",
            "chat_completions",
            "--auth-precedence",
            "oauth_first",
        ],
        [
            "--auth-precedence",
            "api_key_first",
            "--openai-protocol",
            "responses",
        ],
    ] {
        let install = install(true);
        let mut argv = args.to_vec();
        argv.push("--demo");
        let (code, out, err) = run(&install.tui, &argv, &[]);
        assert_eq!(code, 0, "{argv:?}: {out}{err}");
        assert!(!out.contains("zig-interface-ran"), "{argv:?}: {out}");
        assert!(!err.contains("built-in interface"), "{argv:?}: {err}");
        assert!(!install.bin.join("seen").exists(), "{argv:?}");
    }
}

#[test]
fn the_openai_protocol_variable_starts_the_tui_without_starting_metacodes() {
    for value in ["responses", "chat", "chat_completions"] {
        let install = install(true);
        let (code, out, err) = run(
            &install.tui,
            &["--demo"],
            &[("METACODES_OPENAI_PROTOCOL", value)],
        );
        assert_eq!(code, 0, "{value}: {out}{err}");
        assert!(!out.contains("zig-interface-ran"), "{value}: {out}");
        assert!(!err.contains("built-in interface"), "{value}: {err}");
        assert!(!install.bin.join("seen").exists(), "{value}");
    }
}

#[test]
fn an_openai_protocol_variable_metacodes_would_refuse_exits_2() {
    for value in ["completions", "Responses", ""] {
        let install = install(true);
        let (code, out, err) = run(
            &install.tui,
            &["--demo", "--openai-protocol", "chat"],
            &[("METACODES_OPENAI_PROTOCOL", value)],
        );
        assert_eq!(code, 2, "{value:?}: {out}{err}");
        assert_eq!(
            err,
            format!("error: invalid METACODES_OPENAI_PROTOCOL '{value}'\n")
        );
        assert!(!install.bin.join("seen").exists(), "{value:?}");
    }
}

#[test]
fn an_auth_precedence_variable_starts_the_tui_without_starting_metacodes() {
    for value in ["oauth-first", "api-key-first", "unknown"] {
        let install = install(true);
        let (code, out, err) = run(
            &install.tui,
            &["--demo", "--auth-precedence", "oauth-first"],
            &[("METACODES_AUTH_PRECEDENCE", value)],
        );
        assert_eq!(code, 0, "{value}: {out}{err}");
        assert!(!err.contains("built-in interface"), "{value}: {err}");
        assert!(!install.bin.join("seen").exists(), "{value}");
    }
}
