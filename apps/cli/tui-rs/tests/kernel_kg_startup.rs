#![cfg(feature = "kernel")]

mod kernel_support;

use std::net::TcpListener;
use std::time::Duration;
use std::time::Instant;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::real::RealKernel;

#[test]
fn a_graph_service_that_never_answers_does_not_hold_the_start() {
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
