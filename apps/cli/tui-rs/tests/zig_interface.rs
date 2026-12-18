use std::ffi::OsString;
use std::path::Path;
use std::path::PathBuf;
use std::process::Command;
use std::process::Stdio;
use std::time::Duration;
use std::time::Instant;

use metacodes_tui::zig_interface::HandBack;

#[path = "common/runnable.rs"]
mod runnable;

const ZIG_PROGRAM: &str = if cfg!(windows) {
    "metacodes.exe"
} else {
    "metacodes"
};

fn envs(command: &Command) -> Vec<(String, Option<String>)> {
    command
        .get_envs()
        .map(|(name, value)| {
            (
                name.to_string_lossy().into_owned(),
                value.map(|v| v.to_string_lossy().into_owned()),
            )
        })
        .collect()
}

#[test]
fn the_zig_interface_is_the_metacodes_beside_the_tui_with_the_same_arguments() {
    let install = Path::new("/opt/metacodes/bin");
    let args: Vec<OsString> = ["--harnessmm", "--model", "m"]
        .iter()
        .map(OsString::from)
        .collect();
    let back = HandBack::beside(install, args.clone(), Some("metacodes-dev".into()));
    let command = back.command();
    assert_eq!(command.get_program(), install.join(ZIG_PROGRAM).as_os_str());
    assert_eq!(command.get_args().collect::<Vec<_>>(), args);
    let envs = envs(&command);
    assert!(envs.contains(&("METACODES_TUI".into(), Some("zig".into()))));
    assert!(envs.contains(&("METACODES_NO_UPDATE_CHECK".into(), Some("1".into()))));
    assert!(envs.contains(&("METACODES_NO_TERMINAL_SETUP_OFFER".into(), Some("1".into()))));
    assert_eq!(back.command_name(), Some("metacodes-dev"));
}

#[test]
fn a_tui_started_by_hand_still_lets_the_zig_interface_ask_its_questions() {
    let back = HandBack::beside(Path::new("/p"), Vec::new(), None);
    let envs = envs(&back.command());
    assert_eq!(envs, vec![("METACODES_TUI".into(), Some("zig".into()))]);
    assert_eq!(back.command_name(), None);
}

#[test]
fn a_handed_over_name_that_is_no_command_is_not_used_as_argv0() {
    for name in ["", "-x", "../metacodes", "a b"] {
        let back = HandBack::beside(Path::new("/p"), Vec::new(), Some(name.into()));
        assert_eq!(back.command_name(), None, "{name:?}");
    }
}

static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());

struct Install {
    _serial: std::sync::MutexGuard<'static, ()>,
    _dir: tempfile::TempDir,
    bin: PathBuf,
    tui: PathBuf,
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
    runnable::copy(Path::new(env!("CARGO_BIN_EXE_metacodes-tui")), &tui);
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
    runnable::copy(Path::new(env!("CARGO_BIN_EXE_metacodes-tui")), path);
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

#[cfg(unix)]
#[test]
fn an_unsupported_flag_hands_the_session_back_to_the_zig_interface_beside_the_tui() {
    let install = install(true);
    let (code, out, err) = run(
        &install.tui,
        &["--model", "m", "--harnessmm", "--lsp", "two words"],
        &[("METACODES_INVOKED_COMMAND", "metacodes-dev")],
    );
    assert_eq!(code, 7, "{out}{err}");
    assert_eq!(out, "zig-interface-ran\n");
    assert_eq!(
        err,
        "note: metacodes-tui does not take '--harnessmm'; using the built-in interface\n"
    );
    let seen = std::fs::read_to_string(install.bin.join("seen")).unwrap();
    assert_eq!(
        seen,
        "arg=--model\narg=m\narg=--harnessmm\narg=--lsp\narg=two words\ntui=zig\nupdate=1\nsetup=1\ninvoked=metacodes-dev\n"
    );
}

#[cfg(unix)]
#[test]
fn a_tui_started_by_hand_hands_back_and_leaves_the_launcher_questions_on() {
    let install = install(true);
    let (code, _, err) = run(&install.tui, &["--rsi"], &[]);
    assert_eq!(code, 7, "{err}");
    let seen = std::fs::read_to_string(install.bin.join("seen")).unwrap();
    assert_eq!(seen, "arg=--rsi\ntui=zig\nupdate=\nsetup=\ninvoked=\n");
}

#[cfg(unix)]
#[test]
fn a_non_utf8_argument_is_handed_back_unchanged() {
    use std::os::unix::ffi::OsStrExt;
    let install = install(true);
    let raw = std::ffi::OsStr::from_bytes(b"caf\xe9");
    let status = Command::new(&install.tui)
        .arg("--plugin-dir")
        .arg(raw)
        .env("HOME", install.bin.as_os_str())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .expect("status");
    assert_eq!(status.code(), Some(7));
    let seen = std::fs::read(install.bin.join("seen")).unwrap();
    let want: &[u8] = b"arg=--plugin-dir\narg=caf\xe9\ntui=zig\n";
    assert!(
        seen.windows(want.len()).any(|w| w == want),
        "{}",
        String::from_utf8_lossy(&seen)
    );
}

#[cfg(unix)]
#[test]
fn an_environment_setting_only_the_zig_interface_reads_hands_the_session_back_like_its_flag() {
    for name in ["METACODES_RECORD_DIR", "METACODES_LONG_HORIZON_ARM"] {
        for value in ["responses", ""] {
            let install = install(true);
            let (code, out, err) = run(&install.tui, &["--model", "m"], &[(name, value)]);
            assert_eq!(code, 7, "{name}={value:?}: {out}{err}");
            assert_eq!(out, "zig-interface-ran\n", "{name}");
            assert_eq!(
                err,
                format!("note: metacodes-tui does not read {name}; using the built-in interface\n")
            );
            let seen = std::fs::read_to_string(install.bin.join("seen")).unwrap();
            assert_eq!(
                seen,
                "arg=--model\narg=m\ntui=zig\nupdate=\nsetup=\ninvoked=\n"
            );
        }
    }
}

#[test]
fn an_environment_setting_only_the_zig_interface_reads_is_refused_without_it() {
    let install = install(false);
    for name in metacodes_tui::zig_interface::ZIG_ONLY_ENVS {
        let (code, out, err) = run(&install.tui, &["--demo"], &[(name, "x")]);
        assert_eq!(code, 2, "{name}: {out}{err}");
        assert_eq!(
            err,
            format!("error: metacodes-tui does not read {name}; unset it to start metacodes-tui\n")
        );
    }
}

#[test]
fn a_supported_flag_with_a_bad_value_is_refused_before_an_environment_hand_back() {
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
fn a_supported_flag_with_a_bad_value_is_still_refused_beside_the_zig_interface() {
    let install = install(true);
    let (code, out, err) = run(&install.tui, &["--permission", "yolo", "--harnessmm"], &[]);
    assert_eq!(code, 2, "{out}{err}");
    assert_eq!(
        err,
        "error: invalid permission mode 'yolo' (use --help to list supported flags)\n"
    );
    assert!(!install.bin.join("seen").exists());
}

#[test]
fn without_a_zig_interface_beside_it_an_unsupported_flag_is_refused() {
    let install = install(false);
    let (code, _, err) = run(&install.tui, &["--harnessmm"], &[]);
    assert_eq!(code, 2);
    assert_eq!(
        err,
        "error: unknown flag '--harnessmm' (use --help to list supported flags)\n"
    );
}

#[test]
fn a_zig_interface_that_cannot_start_says_so_and_exits_2() {
    let install = install(false);
    let zig = install.bin.join(ZIG_PROGRAM);
    std::fs::write(&zig, b"not a program").unwrap();
    let (code, _, err) = run(&install.tui, &["--harnessmm"], &[]);
    assert_eq!(code, 2, "{err}");
    let real = metacodes_tui::kernel::real_path(&zig).unwrap();
    let mut lines = err.lines();
    assert_eq!(
        lines.next(),
        Some("note: metacodes-tui does not take '--harnessmm'; using the built-in interface")
    );
    let failure = lines.next().unwrap_or_default();
    assert!(
        failure.starts_with(&format!("error: cannot start {}: ", real.display())),
        "{err}"
    );
    assert_eq!(lines.next(), None, "{err}");
}

#[test]
fn the_openai_protocol_and_auth_precedence_flags_start_the_tui_without_a_hand_back() {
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
fn the_openai_protocol_variable_starts_the_tui_without_a_hand_back() {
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
fn an_openai_protocol_variable_the_zig_interface_would_refuse_exits_2() {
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
fn an_auth_precedence_variable_starts_the_tui_without_a_hand_back() {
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
