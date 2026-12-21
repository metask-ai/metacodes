#![cfg(feature = "kernel")]

mod kernel_support;

use std::net::TcpListener;
use std::sync::Mutex;
use std::time::Duration;
use std::time::Instant;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::real::RealKernel;

static LEAN_ENV_LOCK: Mutex<()> = Mutex::new(());

struct EnvGuard {
    saved: Vec<(&'static str, Option<std::ffi::OsString>)>,
}

impl EnvGuard {
    fn save(keys: &[&'static str]) -> Self {
        let saved = keys
            .iter()
            .map(|&key| (key, std::env::var_os(key)))
            .collect();
        Self { saved }
    }
}

impl Drop for EnvGuard {
    fn drop(&mut self) {
        for (key, value) in &self.saved {
            unsafe {
                match value {
                    Some(v) => std::env::set_var(key, v),
                    None => std::env::remove_var(key),
                }
            }
        }
    }
}

struct TempDirGuard {
    path: std::path::PathBuf,
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

#[test]
fn a_graph_service_that_never_answers_does_not_hold_the_start() {
    let _lock = LEAN_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _guard = EnvGuard::save(&[
        "METACODES_KG_URL",
        "METACODES_KG_API_KEY",
        "METACODES_KG_EXPECTED_BUILD_ID",
    ]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for stream in listener.incoming().flatten() {
            held.push(stream);
        }
    });
    unsafe {
        std::env::set_var("METACODES_KG_URL", format!("http://127.0.0.1:{port}"));
        std::env::set_var("METACODES_KG_API_KEY", "silent-key");
        std::env::set_var(
            "METACODES_KG_EXPECTED_BUILD_ID",
            format!("sha256:{}", "0".repeat(64)),
        );
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("ok".into())]);
        let (sink, _inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        let started = Instant::now();
        let kernel = RealKernel::start(cfg, sink).expect("start");
        let took = started.elapsed();
        assert!(took < Duration::from_secs(10), "start took {took:?}");
        assert!(
            !kernel
                .session_info()
                .banner_alerts
                .iter()
                .any(|l| l.starts_with("KG ")),
        );
    });
}

fn run_one_tui_turn_without_active_bundle() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("tui-ok".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        let missing = sandbox.state.join("project-rules/active.json");
        assert!(!missing.exists());
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        kernel.run_input("hi").expect("run");
        let metacodes_tui::kernel::KernelMsg::RunEnded(end) =
            inbox.wait_for(|m| matches!(m, metacodes_tui::kernel::KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, metacodes_tui::kernel::RunOutcome::Completed);
    });
}

#[test]
fn a_missing_lean_kernel_does_not_block_tui_session_startup() {
    let _lock = LEAN_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _guard = EnvGuard::save(&[
        "METACODES_KG_URL",
        "METACODES_KG_API_KEY",
        "METACODES_KG_EXPECTED_BUILD_ID",
        "METACODES_LEAN_KERNEL_PATH",
        "METACODES_LEAN_KERNEL_SHA256",
        "METACODES_FORMAL_KERNEL_PATH",
        "METACODES_PROJECT_KERNEL_PATH",
    ]);
    unsafe {
        std::env::remove_var("METACODES_KG_URL");
        std::env::remove_var("METACODES_KG_API_KEY");
        std::env::remove_var("METACODES_KG_EXPECTED_BUILD_ID");
        std::env::remove_var("METACODES_LEAN_KERNEL_PATH");
        std::env::remove_var("METACODES_LEAN_KERNEL_SHA256");
        std::env::remove_var("METACODES_FORMAL_KERNEL_PATH");
        std::env::remove_var("METACODES_PROJECT_KERNEL_PATH");
    }
    run_one_tui_turn_without_active_bundle();
}

#[test]
fn a_corrupt_lean_kernel_does_not_block_tui_session_startup() {
    let _lock = LEAN_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _guard = EnvGuard::save(&[
        "METACODES_KG_URL",
        "METACODES_KG_API_KEY",
        "METACODES_KG_EXPECTED_BUILD_ID",
        "METACODES_LEAN_KERNEL_PATH",
        "METACODES_LEAN_KERNEL_SHA256",
        "METACODES_FORMAL_KERNEL_PATH",
        "METACODES_PROJECT_KERNEL_PATH",
    ]);
    let dir = TempDirGuard {
        path: std::env::temp_dir().join(format!("metacodes-corrupt-kernel-{}", std::process::id())),
    };
    std::fs::create_dir_all(&dir.path).unwrap();
    let kernel_path = dir.path.join("metacodes-lean-kernel");
    std::fs::write(&kernel_path, b"corrupt-bytes").unwrap();
    unsafe {
        std::env::remove_var("METACODES_KG_URL");
        std::env::remove_var("METACODES_KG_API_KEY");
        std::env::remove_var("METACODES_KG_EXPECTED_BUILD_ID");
        std::env::set_var("METACODES_LEAN_KERNEL_PATH", &kernel_path);
        std::env::set_var("METACODES_LEAN_KERNEL_SHA256", "0".repeat(64));
        std::env::remove_var("METACODES_FORMAL_KERNEL_PATH");
        std::env::remove_var("METACODES_PROJECT_KERNEL_PATH");
    }
    run_one_tui_turn_without_active_bundle();
}

#[test]
fn legacy_kernel_env_vars_do_not_block_tui_session_startup() {
    let _lock = LEAN_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let _guard = EnvGuard::save(&[
        "METACODES_KG_URL",
        "METACODES_KG_API_KEY",
        "METACODES_KG_EXPECTED_BUILD_ID",
        "METACODES_LEAN_KERNEL_PATH",
        "METACODES_LEAN_KERNEL_SHA256",
        "METACODES_FORMAL_KERNEL_PATH",
        "METACODES_PROJECT_KERNEL_PATH",
    ]);
    unsafe {
        std::env::remove_var("METACODES_KG_URL");
        std::env::remove_var("METACODES_KG_API_KEY");
        std::env::remove_var("METACODES_KG_EXPECTED_BUILD_ID");
        std::env::remove_var("METACODES_LEAN_KERNEL_PATH");
        std::env::remove_var("METACODES_LEAN_KERNEL_SHA256");
        std::env::set_var("METACODES_FORMAL_KERNEL_PATH", "/nonexistent/old-formal");
        std::env::set_var("METACODES_PROJECT_KERNEL_PATH", "/nonexistent/old-project");
    }
    run_one_tui_turn_without_active_bundle();
}
