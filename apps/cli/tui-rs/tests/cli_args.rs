#[cfg(feature = "kernel")]
mod kernel_support;

use std::process::Command;
use std::process::Stdio;
use std::time::Duration;
use std::time::Instant;

fn run(args: &[&str]) -> (i32, String, String) {
    let home = tempfile::tempdir().expect("home");
    run_with_home(Some(home.path().as_os_str()), args)
}

fn run_with_home(home: Option<&std::ffi::OsStr>, args: &[&str]) -> (i32, String, String) {
    let mut command = Command::new(env!("CARGO_BIN_EXE_metacodes-tui"));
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
        (
            vec!["--resume", "--demo"],
            "missing session id for --resume",
        ),
        (vec!["--state-dir="], "empty value for --state-dir"),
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
        "--permission",
        "--temperature",
        "--top-p",
        "--max-tokens",
        "--version",
        "--demo",
    ] {
        assert!(out.contains(flag), "{flag}: {out}");
    }
    assert!(!out.contains("--kernel"));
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
        assert_eq!(
            err,
            "metacodes-tui: --state-dir, METACODES_HOME or HOME is required\n"
        );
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

#[test]
fn the_state_root_prefers_the_flag_then_the_environment_then_home() {
    use metacodes_tui::kernel::state_root_from;
    use std::path::PathBuf;
    let some = |s: &str| Some(std::ffi::OsString::from(s));
    assert_eq!(
        state_root_from(some("/f"), some("/e"), some("/h")),
        Some(PathBuf::from("/f"))
    );
    assert_eq!(
        state_root_from(some(""), some("/e"), some("/h")),
        Some(PathBuf::from("/e"))
    );
    assert_eq!(
        state_root_from(None, some(""), some("/h")),
        Some(PathBuf::from("/h/.metacodes"))
    );
    assert_eq!(state_root_from(None, None, some("")), None);
    assert_eq!(state_root_from(None, None, None), None);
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
fn the_zig_name_for_the_permission_flag_is_accepted() {
    let (code, _, err) = run(&["--permission", "yolo"]);
    assert_eq!(code, 2);
    assert_eq!(
        err,
        "error: invalid permission mode 'yolo' (use --help to list supported flags)\n"
    );
}
