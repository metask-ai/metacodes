#![cfg(feature = "kernel")]

mod kernel_support;

use std::io::BufRead;
use std::io::BufReader;
use std::io::Write;
use std::net::TcpListener;
use std::sync::Arc;
use std::sync::Mutex;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::model_picker::parse_offers;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::real::RealConfig;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::route::credentials::Env;
use metacodes_tui::route::openrouter_listing as listing;
use metacodes_tui::route::start::Flags;
use metacodes_tui::route::start::StartInput;

const LISTING: &str = r#"{"data":[
{"id":"probe/alpha:free","name":"Probe Alpha (free)","context_length":131072,"pricing":{"prompt":"0","completion":"0"},"supported_parameters":["tools","temperature"],"top_provider":{"max_completion_tokens":8192},"architecture":{"input_modalities":["text"]},"endpoints":["/api/v1/chat/completions"]},
{"id":"probe/beta","name":"Probe Beta","context_length":65536,"pricing":{"prompt":"0.000001","completion":"0.000002"},"supported_parameters":["tools"]},
{"id":"probe/no-tools","name":"Probe No Tools","supported_parameters":["temperature"]}
]}"#;

fn serve(body: &'static str) -> (String, Arc<Mutex<Vec<Vec<String>>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = seen.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut head = Vec::new();
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 {
                    break;
                }
                let line = line.trim_end().to_string();
                if line.is_empty() {
                    break;
                }
                head.push(line);
            }
            log.lock().unwrap().push(head);
            let mut stream = stream;
            let _ = stream.write_all(
                format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                    body.len()
                )
                .as_bytes(),
            );
        }
    });
    (origin, seen)
}

fn openrouter_models(kernel: &mut RealKernel) -> Vec<String> {
    let json = kernel.model_offers().expect("list_offers answers");
    let mut models: Vec<String> = parse_offers(&json)
        .into_iter()
        .filter(|o| o.provider == listing::PROVIDER)
        .map(|o| o.model)
        .collect();
    models.sort();
    models.dedup();
    models
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1780: the kernel reads METACODES_OPENROUTER_URL from the CRT copy of the environment"
)]
fn a_fetched_listing_is_kept_where_the_kernel_reads_it_and_model_lists_it() {
    if std::process::Command::new(listing::CURL)
        .arg("--version")
        .output()
        .is_err()
    {
        kernel_support::record_skip(
            kernel_support::SkipKind::Environment,
            "no curl on this machine",
        );
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let (origin, seen) = serve(LISTING);
        unsafe {
            std::env::set_var(listing::ORIGIN_ENV, &origin);
        }
        let provider = MockProvider::start(vec![Step::Text("unused".into())]);
        let input = StartInput {
            state_root: sandbox.state.clone(),
            cwd: sandbox.workspace.clone(),
            flags: Flags::default(),
            env: Env::from_pairs([("OPENROUTER_API_KEY", "sk-or-probe-key")]),
            now: metacodes_tui::route::start::now_seconds(),
        };
        let mut cfg = RealConfig::startup(sandbox.state.clone(), sandbox.workspace.clone(), input);
        cfg.base_url = provider.origin();
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");

        assert!(
            openrouter_models(&mut kernel)
                .iter()
                .all(|m| !m.starts_with("probe/")),
            "nothing is listed before the fetch"
        );
        assert_eq!(
            kernel.refresh_openrouter(listing::When::MissingOrStale),
            Ok(true)
        );
        let listed = inbox.wait_for(|m| matches!(m, KernelMsg::OpenRouterListed(_)));
        assert_eq!(listed, KernelMsg::OpenRouterListed(Ok(2)));

        let heads = seen.lock().unwrap().clone();
        assert_eq!(heads.len(), 1, "{heads:?}");
        assert_eq!(heads[0][0], "GET /api/v1/models/user HTTP/1.1");
        assert!(
            heads[0]
                .iter()
                .any(|h| h.eq_ignore_ascii_case("authorization: Bearer sk-or-probe-key")),
            "{heads:?}"
        );

        let url = listing::listing_url();
        assert_eq!(url, format!("{origin}/api/v1/models/user"));
        let now = metacodes_tui::route::start::now_seconds();
        assert_eq!(
            listing::kept(&sandbox.state, &url, now),
            listing::Kept::Fresh
        );
        let models = openrouter_models(&mut kernel);
        assert!(
            models.contains(&"probe/alpha:free".to_string())
                && models.contains(&"probe/beta".to_string()),
            "{models:?}"
        );
        assert!(
            !models.contains(&"probe/no-tools".to_string()),
            "{models:?}"
        );

        assert_eq!(
            kernel.refresh_openrouter(listing::When::MissingOrStale),
            Ok(false),
            "a fresh copy is not fetched again at start"
        );
        assert_eq!(seen.lock().unwrap().len(), 1);
        unsafe {
            std::env::remove_var(listing::ORIGIN_ENV);
        }
    });
}
