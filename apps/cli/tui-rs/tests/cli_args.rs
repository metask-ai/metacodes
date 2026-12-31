#[cfg(feature = "kernel")]
mod kernel_support;
#[cfg(feature = "kernel")]
#[path = "common/runnable.rs"]
mod runnable;

use std::process::Command;
use std::process::Stdio;
use std::time::Duration;
use std::time::Instant;

fn abs(name: &str) -> String {
    if cfg!(windows) {
        format!(r"C:\{name}")
    } else {
        format!("/{name}")
    }
}

fn with_trailing_separators(path: &str) -> String {
    let sep = std::path::MAIN_SEPARATOR;
    format!("{path}{sep}{sep}")
}

fn run(args: &[&str]) -> (i32, String, String) {
    let home = tempfile::tempdir().expect("home");
    run_with_home(Some(home.path().as_os_str()), args)
}

fn run_with_home(home: Option<&std::ffi::OsStr>, args: &[&str]) -> (i32, String, String) {
    run_program(
        std::path::Path::new(env!("CARGO_BIN_EXE_metacodes-tui")),
        home,
        args,
    )
}

fn run_program(
    program: &std::path::Path,
    home: Option<&std::ffi::OsStr>,
    args: &[&str],
) -> (i32, String, String) {
    run_program_in(program, home, None, args)
}

fn run_program_in(
    program: &std::path::Path,
    home: Option<&std::ffi::OsStr>,
    cwd: Option<&std::path::Path>,
    args: &[&str],
) -> (i32, String, String) {
    let mut command = Command::new(program);
    if let Some(cwd) = cwd {
        command.current_dir(cwd);
    }
    command
        .args(args)
        .env_clear()
        .env("PATH", std::env::var("PATH").unwrap_or_default());
    if let Some(home) = home {
        command.env("HOME", home);
    }
    #[cfg(feature = "kernel")]
    command.envs(kernel_support::bundle_tools_env());
    let mut child = command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn");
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
fn the_old_switches_are_gone_and_refused_like_zig_refuses_a_flag() {
    let (code, _, err) = run(&["--kernel"]);
    assert_eq!(code, 2);
    assert_eq!(
        err,
        "error: unknown flag '--kernel' (use --help to list supported flags)\n"
    );
}

#[test]
fn flag_values_are_checked_with_the_zig_wording() {
    for (args, want) in [
        (vec!["--provider"], "missing value for --provider"),
        (vec!["--preset"], "missing value for --preset"),
        (
            vec!["--permission-mode", "yolo"],
            "invalid permission mode 'yolo'",
        ),
        (
            vec!["--reasoning-effort", "huge"],
            "invalid value 'huge' for --reasoning-effort",
        ),
        (vec!["--resume="], "empty value for --resume"),
        (vec!["--resume", ""], "empty value for --resume"),
        (vec!["--state-dir="], "empty value for --state-dir"),
        (vec!["--sessions-dir="], "empty value for --sessions-dir"),
        (vec!["--temperature"], "missing value for --temperature"),
        (
            vec!["--temperature", "warm"],
            "invalid value 'warm' for --temperature",
        ),
        (vec!["--top-p", "x"], "invalid value 'x' for --top-p"),
        (
            vec!["--max-tokens", "-3"],
            "invalid value '-3' for --max-tokens",
        ),
        (
            vec!["--max-tokens", "0"],
            "invalid value '0' for --max-tokens: use 1 or more, or leave the flag out",
        ),
        (
            vec!["--openai-protocol"],
            "missing value for --openai-protocol",
        ),
        (
            vec!["--openai-protocol", "completions"],
            "invalid value 'completions' for --openai-protocol (chat|chat_completions|responses)",
        ),
        (
            vec!["--auth-precedence"],
            "missing value for --auth-precedence",
        ),
        (
            vec!["--auth-precedence", "token-first"],
            "invalid value 'token-first' for --auth-precedence (api-key-first|oauth-first)",
        ),
    ] {
        let (code, _, err) = run(&args);
        assert_eq!(code, 2, "{args:?}");
        assert_eq!(
            err,
            format!("error: {want} (use --help to list supported flags)\n"),
            "{args:?}"
        );
    }
}

#[test]
fn a_flag_without_its_value_is_refused_and_not_ignored() {
    for flag in [
        "--model",
        "--base-url",
        "--api-key",
        "--settings",
        "--allowedTools",
        "--allowed-tools",
        "--disallowedTools",
        "--disallowed-tools",
        "--add-dir",
        "--sessions-dir",
    ] {
        for args in [vec!["--demo", flag], vec![flag]] {
            let (code, out, err) = run(&args);
            assert_eq!(code, 2, "{args:?}: {out}{err}");
            assert_eq!(
                err,
                format!("error: missing value for {flag} (use --help to list supported flags)\n"),
                "{args:?}"
            );
            assert_eq!(out, "", "{args:?}");
        }
    }
}

#[test]
fn help_lists_the_zig_flags() {
    let (code, out, _) = run(&["--help"]);
    assert_eq!(code, 0);
    for flag in [
        "--provider",
        "--preset",
        "--api-key",
        "--settings",
        "--allowedTools",
        "--disallowedTools",
        "--add-dir",
        "--sessions-dir",
        "--permission",
        "--temperature",
        "--top-p",
        "--max-tokens",
        "--openai-protocol",
        "--auth-precedence",
        "--version",
        "--demo",
    ] {
        assert!(out.contains(flag), "{flag}: {out}");
    }
    assert!(!out.contains("--kernel"));
    assert!(out.contains("--resume [<title>]"), "{out}");
    assert!(!out.contains("<session id>"), "{out}");
}

#[test]
fn resume_flag_parses_a1_through_a14_vectors() {
    use metacodes_tui::entry::ResumeArg;
    use metacodes_tui::entry::parse_resume_summary;

    let parse =
        |args: &[&str]| parse_resume_summary(args.iter().map(|s| (*s).to_string()).collect());

    let a1 = parse(&["--resume"]).expect("A1");
    assert_eq!(a1.resume, Some(ResumeArg::Latest));

    let a2 = parse(&["--resume", "--model", "m"]).expect("A2");
    assert_eq!(a2.resume, Some(ResumeArg::Latest));
    assert_eq!(a2.model.as_deref(), Some("m"));

    let resume_demo = parse(&["--resume", "--demo"]).expect("--resume --demo");
    assert_eq!(resume_demo.resume, Some(ResumeArg::Latest));
    assert!(resume_demo.demo);

    let a3 = parse(&["--resume", "-p", "hi"]).unwrap_err();
    assert_eq!(a3, "unknown flag '-p'");

    let a4 = parse(&["--resume", "-"]).unwrap_err();
    assert_eq!(a4, "unknown flag '-'");

    let a5 = parse(&["--model", "m", "--resume"]).expect("A5");
    assert_eq!(a5.resume, Some(ResumeArg::Latest));
    assert_eq!(a5.model.as_deref(), Some("m"));

    let a6 = parse(&["--resume", "fix the build"]).expect("A6");
    assert_eq!(a6.resume, Some(ResumeArg::Query("fix the build".into())));

    let a7 = parse(&["--resume", "fix the build", "--model", "m"]).expect("A7");
    assert_eq!(a7.resume, Some(ResumeArg::Query("fix the build".into())));
    assert_eq!(a7.model.as_deref(), Some("m"));

    let a8 = parse(&["--resume=-foo"]).expect("A8");
    assert_eq!(a8.resume, Some(ResumeArg::Query("-foo".into())));

    let a9 = parse(&["--resume=--model"]).expect("A9");
    assert_eq!(a9.resume, Some(ResumeArg::Query("--model".into())));
    assert_eq!(a9.model, None);

    let a10 = parse(&["--resume=你好 · 12-19 16:56:07"]).expect("A10");
    assert_eq!(
        a10.resume,
        Some(ResumeArg::Query("你好 · 12-19 16:56:07".into()))
    );

    for bad in [&["--resume", ""][..], &["--resume="][..]] {
        let err = parse(bad).unwrap_err();
        assert_eq!(err, "empty value for --resume", "{bad:?}");
        assert!(!err.contains("id"), "{err}");
    }

    let a12 = parse(&["--resume", "a", "--resume", "b"]).expect("A12");
    assert_eq!(a12.resume, Some(ResumeArg::Query("b".into())));

    let a13 = parse(&["--resume", "foo", "bar"]).unwrap_err();
    assert_eq!(a13, "unknown flag 'bar'");

    let a14 = parse(&["--resume", "000001a25100000000000005"]).expect("A14");
    assert_eq!(
        a14.resume,
        Some(ResumeArg::Query("000001a25100000000000005".into()))
    );
}

#[cfg(not(feature = "kernel"))]
#[test]
fn without_the_kernel_a_plain_start_points_at_the_fake_modes() {
    let (code, _, err) = run(&[]);
    assert_eq!(code, 2);
    assert!(err.contains("--demo or --fake-script"), "{err}");
}

#[cfg(feature = "kernel")]
#[test]
fn a_real_start_without_any_state_root_or_home_says_what_it_needs() {
    for home in [None, Some(std::ffi::OsStr::new(""))] {
        let (code, _, err) = run_with_home(home, &[]);
        assert_eq!(code, 2);
        let expected = if cfg!(windows) {
            "metacodes-tui: --state-dir, METACODES_HOME, HOME or USERPROFILE is required; a HOME that is not a Windows absolute path (drive, UNC or MSYS form) is not used\n"
        } else {
            "metacodes-tui: --state-dir, METACODES_HOME or HOME is required\n"
        };
        assert_eq!(err, expected);
    }
}

#[cfg(feature = "kernel")]
#[test]
fn a_real_start_without_a_state_root_uses_dot_metacodes_in_home() {
    let home = tempfile::tempdir().expect("home");
    let (code, out, err) = run_with_home(Some(home.path().as_os_str()), &[]);
    assert_eq!(code, 0, "{out}{err}");
    assert!(home.path().join(".metacodes/projects").is_dir());

    let other = tempfile::tempdir().expect("home");
    let given = home.path().join("given");
    let (code, out, err) = run_with_home(
        Some(other.path().as_os_str()),
        &["--state-dir", given.to_str().unwrap()],
    );
    assert_eq!(code, 0, "{out}{err}");
    assert!(given.join("projects").is_dir());
    assert!(!other.path().join(".metacodes").exists());
}

#[cfg(all(windows, feature = "kernel"))]
#[test]
fn the_interface_starts_in_and_from_a_drive_root_folder_whose_name_starts_with_a_non_ascii_character()
 {
    struct Cleanup(std::path::PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    let drive = std::env::var("SystemDrive").unwrap_or_else(|_| "C:".to_string());
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let root = std::path::PathBuf::from(format!("{drive}\\工作-{}-{stamp}", std::process::id()));
    if let Err(err) = std::fs::create_dir(&root) {
        eprintln!("skipped: cannot create {}: {err}", root.display());
        return;
    }
    let _cleanup = Cleanup(root.clone());
    let work = root.join("仓库");
    std::fs::create_dir(&work).unwrap();
    let home = tempfile::tempdir().expect("home");

    let (code, out, err) = run_program_in(
        std::path::Path::new(env!("CARGO_BIN_EXE_metacodes-tui")),
        Some(home.path().as_os_str()),
        Some(&work),
        &[],
    );
    assert!(!err.contains("panicked"), "{out}{err}");
    assert_eq!(code, 0, "{out}{err}");

    let bin = root.join("软件").join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let program = bin.join("metacodes-tui.exe");
    runnable::copy(
        std::path::Path::new(env!("CARGO_BIN_EXE_metacodes-tui")),
        &program,
    );
    let (code, out, err) = run_program_in(&program, Some(home.path().as_os_str()), Some(&bin), &[]);
    assert!(!err.contains("panicked"), "{out}{err}");
    assert_eq!(code, 0, "{out}{err}");
}

#[cfg(feature = "kernel")]
#[test]
fn an_installed_binary_keeps_its_state_where_install_json_says() {
    let prefix = tempfile::tempdir().expect("prefix");
    let bin = prefix.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let program = bin.join("metacodes-tui");
    runnable::copy(
        std::path::Path::new(env!("CARGO_BIN_EXE_metacodes-tui")),
        &program,
    );
    let manifest = prefix.path().join("etc/metacodes/install.json");
    std::fs::create_dir_all(manifest.parent().unwrap()).unwrap();
    std::fs::write(
        &manifest,
        r#"{"schema_version":"metacodes-install-v1","state_root":"state"}"#,
    )
    .unwrap();
    let home = tempfile::tempdir().expect("home");
    let (code, out, err) = run_program(&program, Some(home.path().as_os_str()), &[]);
    assert_eq!(code, 0, "{out}{err}");
    assert!(prefix.path().join("state/projects").is_dir(), "{out}{err}");
    assert!(!home.path().join(".metacodes").exists());

    std::fs::write(&manifest, "{}").unwrap();
    let (code, _, err) = run_program(&program, Some(home.path().as_os_str()), &[]);
    assert_eq!(code, 2);
    assert_eq!(
        err,
        "error: this install's etc/metacodes/install.json is invalid; fix it, or override with --state-dir / METACODES_HOME\n"
    );
    assert!(!home.path().join(".metacodes").exists());
}

#[test]
fn the_state_root_prefers_the_flag_then_the_environment_then_the_install_then_home() {
    use metacodes_tui::kernel::HomeInputs;
    use metacodes_tui::kernel::StateRootError;
    use metacodes_tui::kernel::resolve_state_root;
    use std::path::Path;
    use std::path::PathBuf;
    let some = |s: &str| Some(std::ffi::OsString::from(s));
    let prefix = tempfile::tempdir().unwrap();
    let exe = prefix.path().join("bin").join("metacodes-tui");
    let manifest = prefix.path().join("etc/metacodes/install.json");
    let resolve = |flag: Option<&str>, env, home| {
        resolve_state_root(
            flag.map(Path::new),
            env,
            Some(&exe),
            HomeInputs {
                home,
                ..Default::default()
            },
        )
    };
    let (f, e, h) = (abs("f"), abs("e"), abs("h"));
    assert_eq!(
        resolve(Some(&with_trailing_separators(&f)), some(&e), some(&h))
            .map(PathBuf::into_os_string),
        Ok(std::ffi::OsString::from(&f))
    );
    assert_eq!(resolve(Some(""), some(&e), some(&h)), Ok(PathBuf::from(&e)));
    assert_eq!(
        resolve(None, some("relative"), some(&h)),
        Err(StateRootError::NotAbsolute)
    );
    assert_eq!(
        resolve(None, some(""), some(&h)),
        Ok(Path::new(&h).join(".metacodes"))
    );
    assert_eq!(
        resolve(None, None, some("")),
        Err(StateRootError::NoStateRoot)
    );
    assert_eq!(resolve(None, None, None), Err(StateRootError::NoStateRoot));

    std::fs::create_dir_all(manifest.parent().unwrap()).unwrap();
    std::fs::write(
        &manifest,
        r#"{"schema_version":"metacodes-install-v1","state_root":"state","extra":1}"#,
    )
    .unwrap();
    assert_eq!(
        resolve(None, None, some(&h)),
        Ok(prefix.path().join("state"))
    );
    assert_eq!(
        resolve(None, some(&e), some(&h)),
        Ok(PathBuf::from(&e)),
        "the environment outranks the install"
    );
    let shared = Path::new(&abs("shared")).join(".metacodes");
    std::fs::write(
        &manifest,
        serde_json::json!({"schema_version": "metacodes-install-v1", "state_root": shared})
            .to_string(),
    )
    .unwrap();
    assert_eq!(resolve(None, None, some(&h)), Ok(shared));
    for broken in [
        "not json",
        r#"{"schema_version":"metacodes-install-v2","state_root":"state"}"#,
        r#"{"schema_version":"metacodes-install-v1","state_root":""}"#,
        r#"{"schema_version":"metacodes-install-v1"}"#,
    ] {
        std::fs::write(&manifest, broken).unwrap();
        assert_eq!(
            resolve(None, None, some(&h)),
            Err(StateRootError::ManifestInvalid),
            "{broken}"
        );
    }
    std::fs::write(&manifest, vec![b' '; 16 * 1024]).unwrap();
    assert_eq!(
        resolve(None, None, some(&h)),
        Err(StateRootError::ManifestInvalid)
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::write(
            &manifest,
            r#"{"schema_version":"metacodes-install-v1","state_root":"state"}"#,
        )
        .unwrap();
        std::fs::set_permissions(&manifest, std::fs::Permissions::from_mode(0o000)).unwrap();
        let unreadable = std::fs::File::open(&manifest).is_err();
        let result = resolve(None, None, some(&h));
        std::fs::set_permissions(&manifest, std::fs::Permissions::from_mode(0o644)).unwrap();
        if unreadable {
            assert_eq!(result, Err(StateRootError::ManifestUnreadable));
        }
    }
    assert_eq!(
        StateRootError::ManifestInvalid.message(),
        "error: this install's etc/metacodes/install.json is invalid; fix it, or override with --state-dir / METACODES_HOME"
    );
}

#[test]
fn the_sessions_root_prefers_the_flag_then_the_environment_then_none() {
    use metacodes_tui::kernel::SessionsRootError;
    use metacodes_tui::kernel::resolve_sessions_root;
    use std::path::Path;
    use std::path::PathBuf;
    let some = |s: &str| Some(std::ffi::OsString::from(s));
    let resolve =
        |flag: Option<&str>, env, metask| resolve_sessions_root(flag.map(Path::new), env, metask);

    let (f, e, m) = (abs("f"), abs("e"), abs("m"));
    let m_sessions = PathBuf::from(&m).join("sessions");
    assert_eq!(
        resolve(Some(&with_trailing_separators(&f)), some(&e), some(&m)),
        Ok(Some(PathBuf::from(&f)))
    );
    assert_eq!(
        resolve(Some(""), some(&e), some(&m)),
        Ok(Some(PathBuf::from(&e)))
    );
    assert_eq!(
        resolve(None, some(""), some(&with_trailing_separators(&m))),
        Ok(Some(m_sessions.clone()))
    );
    assert_eq!(resolve(None, None, some(&m)), Ok(Some(m_sessions)));
    assert_eq!(
        resolve(None, some("relative"), some(&m)),
        Err(SessionsRootError::NotAbsolute)
    );
    assert_eq!(
        resolve(Some("relative"), some(&e), some(&m)),
        Err(SessionsRootError::NotAbsolute)
    );
    assert_eq!(
        resolve(None, None, some("relative")),
        Err(SessionsRootError::NotAbsolute)
    );
    assert_eq!(
        resolve(
            None,
            None,
            some(r"\\?\Volume{0b3d8a4e-0000-0000-0000-100000000000}\metask")
        ),
        Err(SessionsRootError::VerbatimUnsupported)
    );
    assert_eq!(
        resolve(None, None, some(r"\\?\C:\CON\metask")),
        Err(SessionsRootError::VerbatimUnsupported)
    );
    assert_eq!(
        resolve(
            None,
            some(r"\\?\Volume{0b3d8a4e-0000-0000-0000-100000000000}\sessions"),
            None
        ),
        Err(SessionsRootError::VerbatimUnsupported)
    );
    assert_eq!(
        resolve(
            Some(r"\\?\Volume{0b3d8a4e-0000-0000-0000-100000000000}\sessions"),
            None,
            None
        ),
        Err(SessionsRootError::VerbatimUnsupported)
    );
    if cfg!(windows) {
        assert_eq!(
            resolve(None, None, some(r"\\?\C:\Users\me\.metask\")),
            Ok(Some(PathBuf::from(r"C:\Users\me\.metask\sessions")))
        );
        assert_eq!(
            resolve(None, None, some(r"\\?\unc\srv\share\metask\")),
            Ok(Some(PathBuf::from(r"\\srv\share\metask\sessions")))
        );
    } else {
        assert_eq!(
            resolve(None, None, some(r"\\?\C:\metask")),
            Err(SessionsRootError::NotAbsolute)
        );
    }
    assert_eq!(resolve(None, some(""), None), Ok(None));
    assert_eq!(resolve(None, some(""), some("")), Ok(None));
    assert_eq!(resolve(None, None, None), Ok(None));
    assert_eq!(
        SessionsRootError::NotAbsolute.message(),
        "error: the sessions root must be an absolute path (--sessions-dir / METACODES_SESSIONS_DIR / METASK_HOME)"
    );
    assert!(
        SessionsRootError::VerbatimUnsupported
            .message()
            .contains("METASK_HOME")
    );
}

#[test]
fn the_sessions_root_matches_zig_5_level_d19_precedence() {
    use metacodes_tui::kernel::HomeInputs;
    use metacodes_tui::kernel::SessionsRootSource;
    use metacodes_tui::kernel::resolve_sessions_root_with_defaults_in;
    use std::path::Path;
    use std::path::PathBuf;

    let some = |s: &str| Some(std::ffi::OsString::from(s));
    let posix_home = HomeInputs {
        home: some("/home/u"),
        ..Default::default()
    };
    let state_default = Path::new("/home/u/.metacodes");

    let level5 = resolve_sessions_root_with_defaults_in(
        None,
        None,
        None,
        None,
        None,
        state_default,
        posix_home.clone(),
        false,
    )
    .unwrap();
    assert_eq!(level5.source, SessionsRootSource::DefaultShared);
    assert_eq!(level5.path, PathBuf::from("/home/u/.metask/sessions"));

    let install_default = resolve_sessions_root_with_defaults_in(
        None,
        None,
        None,
        None,
        None,
        Path::new("/opt/mc/state"),
        posix_home.clone(),
        false,
    )
    .unwrap();
    assert_eq!(install_default.source, SessionsRootSource::DefaultShared);
    assert_eq!(
        install_default.path,
        PathBuf::from("/home/u/.metask/sessions")
    );

    let install_no_home = resolve_sessions_root_with_defaults_in(
        None,
        None,
        None,
        None,
        None,
        Path::new("/opt/mc/state"),
        HomeInputs::default(),
        false,
    )
    .unwrap();
    assert_eq!(install_no_home.source, SessionsRootSource::StateRoot);
    assert_eq!(install_no_home.path, PathBuf::from("/opt/mc/state"));

    let level4_flag = resolve_sessions_root_with_defaults_in(
        None,
        None,
        None,
        Some(Path::new("/explicit/state")),
        None,
        Path::new("/explicit/state"),
        posix_home.clone(),
        false,
    )
    .unwrap();
    assert_eq!(level4_flag.source, SessionsRootSource::StateRoot);
    assert_eq!(level4_flag.path, PathBuf::from("/explicit/state"));

    let level4_env = resolve_sessions_root_with_defaults_in(
        None,
        None,
        None,
        None,
        some("/env/state"),
        Path::new("/env/state"),
        posix_home.clone(),
        false,
    )
    .unwrap();
    assert_eq!(level4_env.source, SessionsRootSource::StateRoot);
    assert_eq!(level4_env.path, PathBuf::from("/env/state"));

    let level3 = resolve_sessions_root_with_defaults_in(
        None,
        None,
        some(&abs("mk")),
        Some(Path::new("/explicit/state")),
        some("/env/state"),
        Path::new("/explicit/state"),
        posix_home.clone(),
        false,
    )
    .unwrap();
    assert_eq!(level3.source, SessionsRootSource::MetaskHome);
    assert_eq!(level3.path, PathBuf::from(&abs("mk")).join("sessions"));

    let level2 = resolve_sessions_root_with_defaults_in(
        None,
        some(&abs("sess-env")),
        some(&abs("mk")),
        Some(Path::new("/explicit/state")),
        None,
        Path::new("/explicit/state"),
        posix_home.clone(),
        false,
    )
    .unwrap();
    assert_eq!(level2.source, SessionsRootSource::Env);
    assert_eq!(level2.path, PathBuf::from(&abs("sess-env")));

    let level1 = resolve_sessions_root_with_defaults_in(
        Some(Path::new(&abs("sess-flag"))),
        some(&abs("sess-env")),
        some(&abs("mk")),
        Some(Path::new("/explicit/state")),
        None,
        Path::new("/explicit/state"),
        posix_home,
        false,
    )
    .unwrap();
    assert_eq!(level1.source, SessionsRootSource::Flag);
    assert_eq!(level1.path, PathBuf::from(&abs("sess-flag")));

    let win_default = resolve_sessions_root_with_defaults_in(
        None,
        None,
        None,
        None,
        None,
        Path::new(r"C:\Users\me\.metacodes"),
        HomeInputs {
            profile: some(r"C:\Users\me"),
            ..Default::default()
        },
        true,
    )
    .unwrap();
    assert_eq!(win_default.source, SessionsRootSource::DefaultShared);
    assert_eq!(
        win_default.path,
        PathBuf::from(r"C:\Users\me")
            .join(".metask")
            .join("sessions")
    );

    let win_verbatim_ok = resolve_sessions_root_with_defaults_in(
        None,
        None,
        None,
        None,
        None,
        Path::new(r"C:\Users\me\.metacodes"),
        HomeInputs {
            profile: some(r"\\?\C:\Users\me"),
            ..Default::default()
        },
        true,
    )
    .unwrap();
    assert_eq!(win_verbatim_ok.source, SessionsRootSource::DefaultShared);
    assert_eq!(
        win_verbatim_ok.path,
        PathBuf::from(r"C:\Users\me")
            .join(".metask")
            .join("sessions")
    );

    assert_eq!(
        resolve_sessions_root_with_defaults_in(
            None,
            None,
            None,
            None,
            None,
            Path::new(r"C:\Users\me\.metacodes"),
            HomeInputs {
                profile: some(r"\\?\Volume{01234567-89ab-cdef-0123-456789abcdef}\Users\me"),
                ..Default::default()
            },
            true,
        ),
        Err(metacodes_tui::kernel::SessionsRootError::VerbatimUnsupported)
    );
    assert_eq!(
        resolve_sessions_root_with_defaults_in(
            None,
            None,
            None,
            None,
            None,
            Path::new("/home/me/.metacodes"),
            HomeInputs {
                home: some(r"\\?\C:\CON\home"),
                ..Default::default()
            },
            false,
        ),
        Err(metacodes_tui::kernel::SessionsRootError::VerbatimUnsupported)
    );
}

#[test]
fn prepare_tui_sessions_dir_passes_state_dir_on_unwritable_fallback_to_avoid_duplicate_warning() {
    let dir = std::env::temp_dir().join(format!("mc-tui-sessions-fallback-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let blocker = dir.join("not-a-dir");
    std::fs::write(&blocker, b"file").unwrap();
    let blocked_sessions = blocker.join("sessions");
    let state_dir = dir.join("state");

    let (sessions_dir, warning) = metacodes_tui::kernel::prepare_tui_sessions_dir(
        metacodes_tui::kernel::ResolvedSessionsRoot {
            path: blocked_sessions,
            source: metacodes_tui::kernel::SessionsRootSource::DefaultShared,
        },
        &state_dir,
    );
    assert_eq!(sessions_dir, Some(state_dir));
    assert!(
        warning
            .as_deref()
            .is_some_and(|w| w.contains("falling back"))
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(feature = "kernel")]
#[test]
fn a_real_start_with_sessions_dir_keeps_state_files_in_state_dir() {
    let root = tempfile::tempdir().expect("root");
    let state = root.path().join("state");
    let sessions = root.path().join("sessions");
    let (code, out, err) = run_with_home(
        Some(root.path().as_os_str()),
        &[
            "--state-dir",
            state.to_str().unwrap(),
            "--sessions-dir",
            sessions.to_str().unwrap(),
        ],
    );
    if !metacodes_tui::kernel::real::SUPPORTS_SESSIONS_DIR {
        assert_ne!(code, 0, "{out}{err}");
        assert!(err.contains("--sessions-dir"), "{out}{err}");
        return;
    }
    assert_eq!(code, 0, "{out}{err}");
    assert!(state.join("models.toml").is_file(), "{out}{err}");
    assert!(!sessions.join("models.toml").exists(), "{out}{err}");
}

#[cfg(feature = "kernel")]
#[test]
fn an_unknown_provider_stops_the_start_and_never_prints_the_key() {
    let state = tempfile::tempdir().expect("state");
    let dir = state.path().display().to_string();
    let (code, out, err) = run(&[
        "--state-dir",
        &dir,
        "--provider",
        "nobody",
        "--api-key",
        "sk-cli-secret-1234",
    ]);
    assert_eq!(code, 2, "{err}");
    assert!(
        err.starts_with(
            "error: unknown provider 'nobody'; run with a registered provider id or alias"
        ),
        "{err}"
    );
    assert!(!err.contains("sk-cli-secret-1234") && !out.contains("sk-cli-secret-1234"));
}

#[test]
fn version_prints_the_zig_first_line_and_needs_no_state_root() {
    let (code, out, err) = run(&["--version"]);
    assert_eq!(code, 0, "{err}");
    assert_eq!(out, format!("metacodes {}\n", env!("METACODES_VERSION")));
    assert!(err.is_empty(), "{err}");
}

#[test]
fn the_permission_flag_takes_full_access_and_full_access_with_a_hyphen() {
    for name in ["full_access", "full-access", "bypassPermissions", "bypass"] {
        let (code, _, err) = run(&["--permission", name, "--kernel"]);
        assert_eq!(code, 2, "{name}");
        assert_eq!(
            err, "error: unknown flag '--kernel' (use --help to list supported flags)\n",
            "{name}"
        );
    }
}

#[test]
fn the_permission_flag_does_not_take_the_other_mode_display_names() {
    for name in [
        "full access",
        "fullaccess",
        "Full_Access",
        "allow rules only",
        "accept edits",
    ] {
        let (code, _, err) = run(&["--permission", name]);
        assert_eq!(code, 2, "{name}");
        assert_eq!(
            err,
            format!(
                "error: invalid permission mode '{name}' (use --help to list supported flags)\n"
            )
        );
    }
}

#[test]
fn the_zig_name_for_the_permission_flag_is_accepted() {
    let (code, _, err) = run(&["--permission", "yolo"]);
    assert_eq!(code, 2);
    assert_eq!(
        err,
        "error: invalid permission mode 'yolo' (use --help to list supported flags)\n"
    );
}

#[cfg(feature = "kernel")]
#[test]
fn an_openai_protocol_on_a_provider_without_an_openai_route_stops_the_start_with_exit_2() {
    let state = tempfile::tempdir().expect("state");
    std::fs::write(
        state.path().join("config.json"),
        r#"{"custom_providers": {"house-messages": {
  "display_name": "House messages",
  "credential_kinds": ["api_key"],
  "env_aliases": [{"name": "HOUSE_MESSAGES_KEY", "kind": "api_key", "canonical": true}],
  "channels": [{"id": "anthropic", "base_url": "http://127.0.0.1:9", "protocol": "anthropic_messages"}],
  "models": [{"request_model_id": "house-model", "display_name": "House model"}]}}}"#,
    )
    .expect("config.json");
    let dir = state.path().display().to_string();
    let (code, out, err) = run(&[
        "--state-dir",
        &dir,
        "--provider",
        "house-messages",
        "--model",
        "house-model",
        "--openai-protocol",
        "chat",
    ]);
    assert_eq!(code, 2, "{out}{err}");
    assert_eq!(
        err.lines().last(),
        Some(
            "error: the OpenAI protocol chat_completions (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route, and House messages has none: its route speaks Anthropic Messages. Drop the protocol, or choose a provider with an OpenAI route."
        ),
        "{err}"
    );
    assert!(!err.contains("built-in interface"), "{err}");
}

#[test]
fn a_resume_the_engine_refuses_at_startup_is_reported_once_with_the_cli_exit_code() {
    use metacodes_tui::entry::EXIT_FAILURE;
    use metacodes_tui::entry::EXIT_USAGE;
    use metacodes_tui::entry::start_refusal;
    assert_eq!(
        start_refusal("error: --resume: no saved sessions in this directory."),
        (
            "error: --resume: no saved sessions in this directory.\n".to_string(),
            EXIT_FAILURE
        )
    );
    assert_eq!(
        start_refusal(
            "error: --resume: no session matching 'x' (3 sessions in this directory). Run --resume in a terminal to pick one."
        ),
        (
            "error: --resume: no session matching 'x' (3 sessions in this directory). Run --resume in a terminal to pick one.\n"
                .to_string(),
            EXIT_FAILURE
        )
    );
    assert_eq!(
        start_refusal(
            "error: cannot resume session 'fix the build': session is already open in another process (pid 42)"
        ),
        (
            "error: cannot resume session 'fix the build': session is already open in another process (pid 42)\n"
                .to_string(),
            EXIT_FAILURE
        )
    );
    assert_eq!(
        start_refusal("unknown provider 'x'"),
        ("error: unknown provider 'x'\n".to_string(), EXIT_USAGE)
    );
}

#[test]
fn start_refusal_for_strips_picker_hint_for_piped_stdin_and_dumb_term() {
    use metacodes_tui::app::lines::draws_tui;
    use metacodes_tui::entry::EXIT_FAILURE;
    use metacodes_tui::entry::start_refusal_for;

    let raw = "error: --resume: no session matching 'x' (3 sessions in this directory). Run --resume in a terminal to pick one.";
    let trimmed = "error: --resume: no session matching 'x' (3 sessions in this directory).\n";

    assert_eq!(
        start_refusal_for(raw, draws_tui(false, Some("xterm-256color"))),
        (trimmed.to_string(), EXIT_FAILURE)
    );
    assert_eq!(
        start_refusal_for(raw, draws_tui(true, Some("dumb"))),
        (trimmed.to_string(), EXIT_FAILURE)
    );
    assert_eq!(
        start_refusal_for(raw, draws_tui(true, Some("xterm-256color"))),
        (format!("{raw}\n"), EXIT_FAILURE)
    );
}
