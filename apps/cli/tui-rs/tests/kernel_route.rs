#![cfg(feature = "kernel")]

mod kernel_support;

use std::path::Path;
use std::sync::Mutex;
use std::time::Duration;
use std::time::Instant;

use kernel_support::Head;
use kernel_support::Inbox;
use kernel_support::MockProvider;
use kernel_support::Sandbox;
use kernel_support::Step;
use metacodes_tui::app::model_picker::Commit;
use metacodes_tui::app::model_picker::Scope;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::RequestOverrides;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::real::RealConfig;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::route::Secret;
use metacodes_tui::route::credentials::Env;
use metacodes_tui::route::credentials::Origin;
use metacodes_tui::route::start::Flags;
use metacodes_tui::route::start::StartInput;
use serde_json::Value;
use serde_json::json;

static STATE: Mutex<()> = Mutex::new(());

const SECRETS: [&str; 9] = [
    "sk-flag-1111",
    "sk-shell-metask-2222",
    "sk-file-deepseek-3333",
    "sk-workspace-4444",
    "sk-shell-deepseek-5555",
    "sk-stored-old-6666",
    "sk-stored-new-7777",
    "tok-session-8888",
    "sk-kimi-9999",
];

struct Boot {
    sandbox: Sandbox,
    provider: MockProvider,
    files: Vec<(String, String)>,
    workspace_files: Vec<(String, String)>,
    env: Vec<(String, String)>,
    flags: Flags,
    request: RequestOverrides,
}

impl Boot {
    fn new() -> Self {
        Boot {
            sandbox: kernel_support::sandbox(),
            provider: MockProvider::start(vec![Step::Text("ok".into()); 4]),
            files: Vec::new(),
            workspace_files: Vec::new(),
            env: Vec::new(),
            flags: Flags::default(),
            request: RequestOverrides::default(),
        }
    }

    fn file(mut self, name: &str, text: &str) -> Self {
        self.files.push((name.into(), text.into()));
        self
    }

    fn workspace_file(mut self, name: &str, text: &str) -> Self {
        self.workspace_files.push((name.into(), text.into()));
        self
    }

    fn env(mut self, name: &str, value: &str) -> Self {
        self.env.push((name.into(), value.into()));
        self
    }

    fn aimed_at_mock(self) -> Self {
        let origin = self.provider.origin();
        self.env("METACODES_BASE_URL", &origin)
    }

    fn start(self) -> Started {
        forget_the_gateway_list_this_process_holds();
        self.start_with_what_this_process_holds()
    }

    fn start_with_what_this_process_holds(self) -> Started {
        let state = &self.sandbox.state;
        for name in ["config.json", ".env", ".env.example", "auth.json"] {
            let _ = std::fs::remove_file(state.join(name));
        }
        for dir in ["keys", "oauth"] {
            let _ = std::fs::remove_dir_all(state.join(dir));
        }
        for (name, text) in &self.files {
            write(&state.join(name), text);
        }
        for (name, text) in &self.workspace_files {
            write(&self.sandbox.workspace.join(name), text);
        }
        let input = StartInput {
            state_root: state.clone(),
            cwd: self.sandbox.workspace.clone(),
            flags: self.flags.clone(),
            env: Env::from_pairs(self.env.clone()),
            now: metacodes_tui::route::start::now_seconds(),
        };
        let mut config = RealConfig::startup(state.clone(), self.sandbox.workspace.clone(), input);
        config.request_overrides = self.request;
        let (sink, inbox) = kernel_support::channel_sink();
        let kernel = RealKernel::start(config, sink);
        Started {
            boot: self,
            kernel,
            inbox,
        }
    }
}

struct Started {
    boot: Boot,
    kernel: Result<RealKernel, metacodes_tui::kernel::real::KernelError>,
    inbox: Inbox,
}

impl Started {
    fn kernel(&mut self) -> &mut RealKernel {
        match &mut self.kernel {
            Ok(kernel) => kernel,
            Err(err) => panic!("kernel did not start: {err}"),
        }
    }

    fn first_request(&mut self) -> (Head, Value) {
        let before = self.boot.provider.seen().len();
        self.kernel().run_input("hello").expect("run");
        let deadline = Instant::now() + kernel_support::TIMEOUT;
        while self.boot.provider.seen().len() <= before {
            assert!(Instant::now() < deadline, "no request reached the provider");
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        self.kernel().abort();
        self.inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let head = self.boot.provider.seen()[before].clone();
        let body = self.boot.provider.bodies()[before].clone();
        (head, body)
    }

    fn offers(&mut self, provider: &str) -> Vec<Value> {
        let reply = self
            .kernel()
            .call(&Call::Json(
                Slot::Offers,
                json!({ "provider": provider }).to_string(),
            ))
            .expect("offers");
        let Reply::Json(json) = reply else {
            panic!("offers reply")
        };
        let v: Value = serde_json::from_str(&json).expect("offers json");
        v["offers"].as_array().cloned().unwrap_or_default()
    }
}

fn write(path: &Path, text: &str) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("mkdir");
    }
    std::fs::write(path, text).expect("write");
}

fn carries(head: &Head, secret: &str) -> bool {
    head.headers.iter().any(|(_, v)| v.contains(secret))
}

fn leaks(head: &Head, body: &Value, wanted: &str) -> Vec<&'static str> {
    let text = body.to_string();
    SECRETS
        .iter()
        .copied()
        .filter(|s| *s != wanted && (carries(head, s) || text.contains(s)))
        .collect()
}

fn no_secret_in(text: &str) {
    for secret in SECRETS {
        assert!(!text.contains(secret), "a key leaked into: {text}");
    }
}

fn shows_no_secret(kernel: &RealKernel) {
    let info = kernel.session_info();
    no_secret_in(&format!("{info:?}"));
    no_secret_in(&format!("{:?}", kernel.route_summary()));
}

fn locked<F: FnOnce() + Send + 'static>(body: F) {
    kernel_support::run_on_big_stack(move || {
        let _guard = STATE.lock().unwrap_or_else(|e| e.into_inner());
        body();
    });
}

#[test]
fn a_flag_route_beats_every_key_and_sends_the_flag_key_and_model() {
    locked(|| {
        let mut boot = Boot::new()
            .env("METASK_API_KEY", "sk-shell-metask-2222")
            .file(".env", "DEEPSEEK_API_KEY=sk-file-deepseek-3333\n");
        let origin = boot.provider.origin();
        boot.flags = Flags {
            provider: Some("metask".into()),
            model: Some("flag-model".into()),
            api_key: Some(Secret::new("sk-flag-1111")),
            base_url: Some(origin),
            ..Flags::default()
        };
        let mut s = boot.start();
        assert_eq!(
            s.kernel().session_info().model_line,
            "flag-model · --api-key"
        );
        assert_eq!(s.kernel().session_info().unbound, None);
        shows_no_secret(s.kernel());
        let (head, body) = s.first_request();
        assert!(carries(&head, "sk-flag-1111"), "{head:?}");
        assert_eq!(body["model"], "flag-model");
        assert_eq!(head.path, "/v1/messages");
        assert!(leaks(&head, &body, "sk-flag-1111").is_empty());
    });
}

fn pick(offer: &Value) -> Commit {
    Commit {
        offer_id: offer["offer_id"].as_str().unwrap().to_string(),
        revision: offer["revision"].as_u64().unwrap_or(0),
        display_name: offer["model"].as_str().unwrap_or_default().to_string(),
        controls: Vec::new(),
        effort_label: None,
        scope: Scope::Session,
    }
}

#[test]
fn the_api_key_flag_belongs_only_to_the_provider_the_session_started_on() {
    locked(|| {
        let mut boot = Boot::new().env("MOONSHOT_API_KEY", "sk-kimi-9999");
        boot.flags = Flags {
            provider: Some("deepseek".into()),
            api_key: Some(Secret::new("sk-flag-1111")),
            ..Flags::default()
        };
        let mut s = boot.start();
        assert_eq!(s.kernel().session_info().unbound, None);
        let origin = |s: &mut Started| s.kernel().route_summary().expect("bound").origin;
        assert_eq!(origin(&mut s), Origin::Flag);
        let ready = s.kernel().readiness().judged().expect("judged");
        assert!(
            ready.providers.contains(&"deepseek".to_string()),
            "{ready:?}"
        );
        assert!(ready.providers.contains(&"kimi".to_string()), "{ready:?}");
        assert!(
            !ready.providers.contains(&"metask".to_string()),
            "{ready:?}"
        );
        let current = s.kernel().current_offer().expect("an offer");
        let other = s
            .offers("deepseek")
            .into_iter()
            .find(|o| o["offer_id"].as_str() != Some(current.as_str()))
            .expect("a second deepseek offer");
        s.kernel()
            .select_offer(&pick(&other))
            .expect("another model of the same provider keeps the flag key");
        assert_eq!(origin(&mut s), Origin::Flag);
        let kimi = s.offers("kimi").into_iter().next().expect("a kimi offer");
        s.kernel()
            .select_offer(&pick(&kimi))
            .expect("kimi has its own key");
        assert_ne!(origin(&mut s), Origin::Flag);
        shows_no_secret(s.kernel());
        let metask = s
            .offers("metask")
            .into_iter()
            .next()
            .expect("a metask offer");
        let refused = s.kernel().select_offer(&pick(&metask));
        assert!(refused.is_err(), "the deepseek key never reaches metask");
        assert_ne!(origin(&mut s), Origin::Flag);
    });
}

fn started_on_the_work_preset() -> Started {
    let mut boot = Boot::new()
        .aimed_at_mock()
        .env("METASK_API_KEY", "sk-shell-metask-2222")
        .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
        .file(
            "config.json",
            &json!({"presets": {"work": {
                "target": {"kind": "auto_route", "selector": "deepseek/deepseek-flash"},
                "controls": {"reasoning_effort": {"text": "high"}}
            }}})
            .to_string(),
        );
    boot.flags.preset = Some("work".into());
    boot.start()
}

#[test]
fn choosing_a_model_in_the_picker_drops_the_start_preset() {
    locked(|| {
        let mut s = started_on_the_work_preset();
        assert_eq!(
            s.kernel().session_info().preset.as_deref(),
            Some("work (from --preset)")
        );
        let offer = s
            .offers("deepseek")
            .into_iter()
            .find(|o| o["model"] == "deepseek-flash")
            .expect("deepseek flash offer");
        let commit = Commit {
            offer_id: offer["offer_id"].as_str().unwrap().to_string(),
            revision: offer["revision"].as_u64().unwrap_or(0),
            display_name: "deepseek-flash".into(),
            controls: Vec::new(),
            effort_label: None,
            scope: Scope::Session,
        };
        s.kernel().select_offer(&commit).expect("select");
        assert_eq!(s.kernel().session_info().preset, None);
    });
}

#[test]
fn a_preset_named_at_start_beats_the_metask_key() {
    locked(|| {
        let mut boot = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .file(
                "config.json",
                &json!({"presets": {"work": {
                    "target": {"kind": "auto_route", "selector": "deepseek/deepseek-flash"},
                    "controls": {"reasoning_effort": {"text": "high"}}
                }}})
                .to_string(),
            );
        boot.flags.preset = Some("work".into());
        let mut s = boot.start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "deepseek");
        assert_eq!(route.model, "deepseek-flash");
        assert_eq!(route.effort.as_deref(), Some("high"));
        assert_eq!(
            s.kernel().session_info().preset.as_deref(),
            Some("work (from --preset)")
        );
        let (head, body) = s.first_request();
        assert!(carries(&head, "sk-shell-deepseek-5555"), "{head:?}");
        assert_eq!(body["model"], "deepseek-flash");
        assert!(leaks(&head, &body, "sk-shell-deepseek-5555").is_empty());
        s.kernel()
            .rebind("deepseek", Some("deepseek-flash"), None)
            .expect("rebind");
        assert_eq!(s.kernel().session_info().preset, None);
    });
}

#[test]
fn an_unknown_preset_is_reported_and_the_start_goes_on_below_it() {
    locked(|| {
        let mut boot = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222");
        boot.flags.preset = Some("nope".into());
        let mut s = boot.start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "metask");
        assert_eq!(s.kernel().session_info().preset, None);
        let notices = s.kernel().session_info().notices;
        assert!(
            notices
                .iter()
                .any(|n| n.starts_with("--preset nope:") && n.ends_with("Started without it.")),
            "{notices:?}"
        );
    });
}

#[test]
fn the_preset_remembered_for_the_directory_comes_next() {
    locked(|| {
        let boot = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .workspace_file(".git/HEAD", "ref: refs/heads/main\n");
        let directory = boot.sandbox.workspace.display().to_string();
        let boot = boot.file(
            "config.json",
            &json!({
                "presets": {"here": {"target": {"kind": "auto_route", "selector": "deepseek/deepseek-flash"}}},
                "directory_presets": {directory.clone(): "here"}
            })
            .to_string(),
        );
        let mut s = boot.start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "deepseek");
        assert_eq!(
            s.kernel().session_info().preset,
            Some(format!("here (from directory_presets for {directory})"))
        );
        let (head, _) = s.first_request();
        assert!(carries(&head, "sk-shell-deepseek-5555"));
    });
}

#[test]
fn a_global_model_choice_switches_this_session_and_is_the_next_start() {
    locked(|| {
        let mut boot = Boot::new().env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555");
        let env = boot.env.clone();
        boot.flags.provider = Some("deepseek".into());
        boot.flags.model = Some("deepseek-v4-pro".into());
        boot.flags.channel = Some("anthropic".into());
        boot.flags.base_url = Some(boot.provider.origin());
        let mut s = boot.start();
        let (head, body) = s.first_request();
        assert!(carries(&head, "sk-shell-deepseek-5555"));
        assert_eq!(body["model"], "deepseek-v4-pro");
        let offer = s
            .offers("deepseek")
            .into_iter()
            .find(|o| o["channel"] == "anthropic" && o["model"] == "deepseek-flash")
            .expect("deepseek anthropic offer");
        let commit = Commit {
            offer_id: offer["offer_id"].as_str().unwrap().to_string(),
            revision: offer["revision"].as_u64().unwrap_or(0),
            display_name: "deepseek-flash".into(),
            controls: vec![("reasoning_effort".into(), "high".into())],
            effort_label: Some("high".into()),
            scope: Scope::Global,
        };
        s.kernel().select_offer(&commit).expect("select");
        assert_eq!(
            s.kernel().current_offer().as_deref(),
            Some(commit.offer_id.as_str())
        );
        let (head, body) = s.first_request();
        assert!(carries(&head, "sk-shell-deepseek-5555"), "{head:?}");
        assert_eq!(body["model"], "deepseek-flash");
        assert_eq!(head.path, "/v1/messages");
        let stored = std::fs::read_to_string(s.boot.sandbox.state.join("config.json"))
            .expect("config written");
        drop(s);

        let mut again = Boot::new();
        again.env = env;
        again
            .env
            .push(("METASK_API_KEY".into(), "sk-shell-metask-2222".into()));
        let mut s = again.file("config.json", &stored).start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "deepseek");
        assert_eq!(route.model, "deepseek-flash");
        assert_eq!(route.effort.as_deref(), Some("high"));
    });
}

#[test]
fn a_model_chosen_for_one_turn_goes_back_once_that_turn_ends() {
    locked(|| {
        let mut boot = Boot::new().env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555");
        boot.provider = MockProvider::start(vec![Step::Text("ok".into()); 8]);
        boot.flags.provider = Some("deepseek".into());
        boot.flags.model = Some("deepseek-v4-pro".into());
        boot.flags.channel = Some("anthropic".into());
        boot.flags.base_url = Some(boot.provider.origin());
        let mut s = boot.start();
        let original = s.kernel().current_offer();
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "deepseek-v4-pro");
        let offer = s
            .offers("deepseek")
            .into_iter()
            .find(|o| o["channel"] == "anthropic" && o["model"] == "deepseek-flash")
            .expect("deepseek anthropic offer");
        let commit = Commit {
            offer_id: offer["offer_id"].as_str().unwrap().to_string(),
            revision: offer["revision"].as_u64().unwrap_or(0),
            display_name: "deepseek-flash".into(),
            controls: Vec::new(),
            effort_label: None,
            scope: Scope::Once,
        };
        s.kernel().select_offer(&commit).expect("select");
        assert!(!s.kernel().run_finished(), "nothing ran on it yet");
        assert_eq!(
            s.kernel().route_summary().expect("route").model,
            "deepseek-flash"
        );
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "deepseek-flash");
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "deepseek-v4-pro");
        assert_eq!(s.kernel().current_offer(), original);

        s.kernel().select_offer(&commit).expect("select again");
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "deepseek-flash");
        assert!(s.kernel().run_finished());
        assert_eq!(
            s.kernel().route_summary().expect("route").model,
            "deepseek-v4-pro"
        );
        assert_eq!(s.kernel().current_offer(), original);
        assert!(!s.kernel().run_finished());
        assert!(!s.boot.sandbox.state.join("config.json").exists());

        let session = Commit {
            scope: Scope::Session,
            ..commit.clone()
        };
        s.kernel().select_offer(&commit).expect("once");
        s.kernel().select_offer(&session).expect("session");
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "deepseek-flash");
        assert!(!s.kernel().run_finished());
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "deepseek-flash");
    });
}

#[test]
fn a_stored_default_without_a_key_is_passed_over_with_a_notice() {
    locked(|| {
        let boot = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222");
        let stored = {
            let mut probe = Boot::new()
                .aimed_at_mock()
                .env("METASK_API_KEY", "sk-shell-metask-2222")
                .env("MOONSHOT_API_KEY", "sk-kimi-9999")
                .start();
            let offer = probe.offers("kimi").into_iter().next().expect("kimi offer");
            let commit = Commit {
                offer_id: offer["offer_id"].as_str().unwrap().to_string(),
                revision: 0,
                display_name: "kimi".into(),
                controls: Vec::new(),
                effort_label: None,
                scope: Scope::Global,
            };
            probe.kernel().select_offer(&commit).expect("select");
            std::fs::read_to_string(probe.boot.sandbox.state.join("config.json")).expect("config")
        };
        let mut s = boot.file("config.json", &stored).start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "metask");
        let notices = s.kernel().session_info().notices;
        assert!(
            notices.iter().any(|n| n.starts_with("The default model, ")
                && n.contains("has no key or sign-in; this session uses ")),
            "{notices:?}"
        );
    });
}

#[test]
fn the_metask_key_in_the_shell_is_used_when_nothing_above_it_is_set() {
    locked(|| {
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222")
            .start();
        let info = s.kernel().session_info();
        assert!(info.model_line.ends_with(" · Metask"), "{info:?}");
        assert_eq!(
            s.kernel().route_summary().expect("route").origin,
            Origin::Metask
        );
        let bound: Value =
            serde_json::from_str(&metacodes_tui::app::calls::bound_route(s.kernel())).unwrap();
        assert_eq!(bound["metask_sign_in"], false);
        let (head, body) = s.first_request();
        assert!(carries(&head, "sk-shell-metask-2222"));
        assert!(leaks(&head, &body, "sk-shell-metask-2222").is_empty());
    });
}

#[test]
fn a_metask_sign_in_goes_to_its_gateway_with_its_token_and_model() {
    locked(|| {
        let boot = Boot::new();
        let gateway = boot.provider.origin();
        let expires = metacodes_tui::route::start::now_seconds() + 3600;
        let mut s = boot
            .file(
                "oauth/metask.json",
                &json!({
                    "schema_version": 1,
                    "access_token": "tok-session-8888",
                    "refresh_token": "refresh",
                    "expires_at": expires,
                    "gateway_url": gateway,
                })
                .to_string(),
            )
            .file(
                "auth.json",
                &json!({"selected_model": "session-model", "reasoning_effort": "low"}).to_string(),
            )
            .start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "metask");
        assert_eq!(route.model, "session-model");
        assert_eq!(route.effort.as_deref(), Some("low"));
        assert_eq!(route.origin, Origin::MetaskSignIn);
        let bound: Value =
            serde_json::from_str(&metacodes_tui::app::calls::bound_route(s.kernel())).unwrap();
        assert_eq!(bound["metask_sign_in"], true);
        assert_eq!(bound["credential"], "Metask");
        let (head, body) = s.first_request();
        assert!(carries(&head, "tok-session-8888"), "{head:?}");
        assert_eq!(body["model"], "session-model");
    });
}

#[test]
fn a_metask_sign_in_that_expired_while_open_is_renewed_before_the_next_turn() {
    locked(|| {
        let site = MockProvider::start(vec![Step::Json(
            json!({
                "access_token": "tok-renewed-1212",
                "refresh_token": "refresh-renewed",
                "token_type": "Bearer",
                "expires_in": 3600,
            })
            .to_string(),
        )]);
        let boot = Boot::new();
        let gateway = boot.provider.origin();
        let sites = kernel_support::SiteEnv::loopback(
            &site.origin(),
            &gateway,
            &kernel_support::closed_loopback_origin(),
        );
        let stored = |expires_at: i64| {
            json!({
                "schema_version": 1,
                "access_token": "tok-session-8888",
                "refresh_token": "refresh",
                "expires_at": expires_at,
                "gateway_url": gateway,
            })
            .to_string()
        };
        let now = metacodes_tui::route::start::now_seconds();
        let mut s = boot
            .file("oauth/metask.json", &stored(now + 3600))
            .file(
                "auth.json",
                &json!({"selected_model": "session-model", "reasoning_effort": "low"}).to_string(),
            )
            .start();
        kernel_support::assert_kernel_sites_are_loopback(s.kernel());
        assert_eq!(
            s.kernel().route_summary().expect("route").provider,
            "metask"
        );
        write(
            &s.boot.sandbox.state.join("oauth/metask.json"),
            &stored(now - 60),
        );
        let (head, _) = s.first_request();
        drop(sites);
        assert!(carries(&head, "tok-renewed-1212"), "{head:?}");
        assert!(
            site.seen()
                .iter()
                .any(|h| h.path.ends_with("/api/oauth/token")),
            "{:?}",
            site.seen()
        );
        let saved = std::fs::read_to_string(s.boot.sandbox.state.join("oauth/metask.json"))
            .expect("sign-in file");
        assert!(saved.contains("tok-renewed-1212"));
    });
}

#[test]
fn a_metask_sign_in_that_cannot_be_renewed_at_start_is_reported_as_refused() {
    locked(|| {
        let site = MockProvider::start(vec![Step::Status(
            400,
            json!({"error": "invalid_grant"}).to_string(),
        )]);
        unsafe { std::env::set_var("METASK_SITE_URL", site.origin()) };
        let boot = Boot::new();
        let gateway = boot.provider.origin();
        let expired = metacodes_tui::route::start::now_seconds() - 60;
        let mut s = boot
            .file(
                "oauth/metask.json",
                &json!({
                    "schema_version": 1,
                    "access_token": "tok-session-8888",
                    "refresh_token": "refresh",
                    "expires_at": expired,
                    "gateway_url": gateway,
                })
                .to_string(),
            )
            .file(
                "auth.json",
                &json!({"selected_model": "session-model", "reasoning_effort": "low"}).to_string(),
            )
            .start();
        unsafe { std::env::remove_var("METASK_SITE_URL") };
        let info = s.kernel().session_info();
        let reminder = info.unbound.expect("unbound");
        assert!(
            reminder.starts_with("No model is set up: Metask has no sign-in.\n"),
            "{reminder}"
        );
        assert!(info.started_without_metask_sign_in);
        write(
            &s.boot.sandbox.state.join("keys/deepseek.json"),
            &json!({"key": "sk-deepseek-file-1111"}).to_string(),
        );
        s.kernel().rebind("deepseek", None, None).expect("rebind");
        let info = s.kernel().session_info();
        assert_eq!(info.unbound, None);
        assert!(!info.started_without_metask_sign_in);
    });
}

#[test]
fn the_state_root_env_file_is_read_and_one_in_the_working_directory_is_not() {
    locked(|| {
        let mut s = Boot::new()
            .aimed_at_mock()
            .file(
                ".env",
                "DEEPSEEK_API_KEY=sk-file-deepseek-3333\nMETACODES_MODEL=deepseek-flash\n",
            )
            .workspace_file(
                ".env",
                "METACODES_PROVIDER=metask\nMETASK_API_KEY=sk-workspace-4444\nDEEPSEEK_API_KEY=sk-workspace-4444\n",
            )
            .start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "deepseek");
        assert_eq!(route.model, "deepseek-flash");
        assert!(
            s.kernel()
                .session_info()
                .model_line
                .ends_with(" · from .env")
        );
        let (head, body) = s.first_request();
        assert!(carries(&head, "sk-file-deepseek-3333"), "{head:?}");
        assert!(leaks(&head, &body, "sk-file-deepseek-3333").is_empty());
        shows_no_secret(s.kernel());
    });
}

#[test]
fn with_nothing_set_up_the_session_starts_unbound_with_the_first_start_notice() {
    locked(|| {
        let mut s = Boot::new().start();
        let info = s.kernel().session_info();
        assert_eq!(info.model_line, "not set — /login, or configure .env");
        assert!(info.first_start);
        assert!(!info.started_without_metask_sign_in);
        let reminder = info.unbound.expect("unbound");
        assert!(reminder.starts_with("No model is set up.\n"), "{reminder}");
        assert!(reminder.contains("  Sign in to Metask:            /login\n"));
        assert!(s.kernel().route_summary().is_none());
    });
}

#[test]
fn the_picker_lists_only_providers_with_a_credential_and_rereads_them() {
    locked(|| {
        let mut s = Boot::new()
            .env("DEEPSEEK_API_KEY", "sk-deepseek-env-1111")
            .file("keys/kimi.json", r#"{"key":"sk-kimi-9999"}"#)
            .start();
        let ready = s.kernel().readiness().judged().expect("judged");
        assert!(
            ready.providers.contains(&"deepseek".to_string()),
            "{ready:?}"
        );
        assert!(ready.providers.contains(&"kimi".to_string()), "{ready:?}");
        for absent in ["metask", "openai", "gemini", "qwen"] {
            assert!(!ready.providers.contains(&absent.to_string()), "{ready:?}");
        }
        let local = ready.local_config.expect("path");
        assert!(local.ends_with(".env"), "{local}");
        std::fs::remove_file(s.boot.sandbox.state.join("keys/kimi.json")).unwrap();
        let ready = s.kernel().readiness().judged().expect("judged");
        assert!(!ready.providers.contains(&"kimi".to_string()), "{ready:?}");
        assert!(
            ready.providers.contains(&"deepseek".to_string()),
            "{ready:?}"
        );
    });
}

#[test]
fn with_nothing_set_up_no_provider_is_ready() {
    locked(|| {
        let mut s = Boot::new().start();
        let ready = s.kernel().readiness().judged().expect("judged");
        assert!(ready.providers.is_empty(), "{ready:?}");
    });
}

#[test]
fn a_named_provider_without_a_key_starts_unbound_with_its_reminder() {
    locked(|| {
        let mut boot = Boot::new();
        boot.flags.provider = Some("deepseek".into());
        let mut s = boot.start();
        let info = s.kernel().session_info();
        let reminder = info.unbound.expect("unbound");
        assert!(
            reminder.starts_with("No model is set up: DeepSeek has no key.\n"),
            "{reminder}"
        );
        assert!(reminder.contains("  Put DEEPSEEK_API_KEY in your shell, or in "));
        assert!(!info.first_start);
        assert!(!info.started_without_metask_sign_in);
    });
}

#[test]
fn an_unknown_provider_named_at_start_is_refused_without_the_key() {
    locked(|| {
        let mut boot = Boot::new();
        boot.flags.provider = Some("nobody".into());
        boot.flags.api_key = Some(Secret::new("sk-flag-1111"));
        let s = boot.start();
        let Err(err) = s.kernel else {
            panic!("an unknown provider started")
        };
        assert!(
            err.detail.starts_with(
                "unknown provider 'nobody'; run with a registered provider id or alias"
            ),
            "{}",
            err.detail
        );
        no_secret_in(&err.detail);
    });
}

fn metask_session_file(gateway: &str) -> String {
    let expires = metacodes_tui::route::start::now_seconds() + 3600;
    json!({
        "schema_version": 1,
        "access_token": "tok-session-8888",
        "refresh_token": "refresh",
        "expires_at": expires,
        "gateway_url": gateway,
    })
    .to_string()
}

#[test]
fn a_metask_session_with_no_chosen_model_leaves_the_model_choice_pending() {
    locked(|| {
        let boot = Boot::new();
        let gateway = boot.provider.origin();
        let mut s = boot
            .file("oauth/metask.json", &metask_session_file(&gateway))
            .start();
        let info = s.kernel().session_info();
        assert!(info.unbound.is_some());
        assert!(info.model_choice_pending);
        assert_eq!(
            info.model_line,
            metacodes_tui::app::startup::MODEL_UNCHOSEN_LINE
        );
        assert_eq!(
            s.kernel().unbound_refusal(),
            metacodes_tui::kernel::real::MODEL_UNCHOSEN_REFUSAL
        );
        assert_eq!(
            s.kernel().run_input("hello"),
            Err(metacodes_tui::kernel::real::MODEL_UNCHOSEN_REFUSAL.to_string())
        );
    });
}

#[test]
fn a_metask_session_started_with_a_model_flag_is_not_left_pending() {
    locked(|| {
        let mut boot = Boot::new();
        let gateway = boot.provider.origin();
        boot.flags.provider = Some("metask".into());
        boot.flags.model = Some("flag-model".into());
        let mut s = boot
            .file("oauth/metask.json", &metask_session_file(&gateway))
            .start();
        assert_eq!(
            s.kernel().route_summary().expect("route").model,
            "flag-model"
        );
        assert!(!s.kernel().session_info().model_choice_pending);
    });
}

#[test]
fn a_metask_session_that_already_chose_a_model_is_not_pending() {
    locked(|| {
        let boot = Boot::new();
        let gateway = boot.provider.origin();
        let mut s = boot
            .file("oauth/metask.json", &metask_session_file(&gateway))
            .file(
                "auth.json",
                &json!({"selected_model": "session-model"}).to_string(),
            )
            .start();
        assert_eq!(
            s.kernel().route_summary().expect("route").model,
            "session-model"
        );
        assert!(!s.kernel().session_info().model_choice_pending);
    });
}

const DEEPSEEK_V4_PRO_MODELS: &str = r#"{"data":[{"id":"glm-5.3","max_tokens":8192,"max_input_tokens":200000},{"id":"deepseek-v3.2","max_tokens":8192,"max_input_tokens":128000},{"id":"deepseek-v4-pro","max_tokens":8192,"max_input_tokens":128000}]}"#;
const OTHER_DEEPSEEK_MODELS: &str = r#"{"data":[{"id":"glm-5.3","max_tokens":8192,"max_input_tokens":200000},{"id":"deepseek-v3.2","max_tokens":8192,"max_input_tokens":128000},{"id":"deepseek-r2","max_tokens":8192,"max_input_tokens":128000}]}"#;
const NO_DEEPSEEK_MODELS: &str = r#"{"data":[{"id":"glm-5.3","max_tokens":8192,"max_input_tokens":200000},{"id":"glm-5.3-air","max_tokens":8192,"max_input_tokens":128000}]}"#;

fn signed_in_on_a_gateway_listing(models: &str) -> Started {
    let mut boot = Boot::new();
    boot.provider = MockProvider::start(vec![
        Step::Json(models.into()),
        Step::Text("ok".into()),
        Step::Text("ok".into()),
    ]);
    let gateway = boot.provider.origin();
    boot.file("oauth/metask.json", &metask_session_file(&gateway))
        .start()
}

fn expect_started_on(s: &mut Started, model: &str) {
    let info = s.kernel().session_info();
    assert!(info.unbound.is_none(), "{:?}", info.unbound);
    assert!(!info.model_choice_pending);
    let notice = format!("No model was chosen; started on {model}. /model chooses another.");
    assert_eq!(
        info.notices.iter().filter(|n| **n == notice).count(),
        1,
        "{:?}",
        info.notices
    );
    let route = s.kernel().route_summary().expect("route");
    assert_eq!(route.provider, "metask");
    assert_eq!(route.model, model);
    assert_eq!(route.origin, Origin::MetaskSignIn);
    assert_eq!(model_list_requests(&s.boot.provider), 1);
    let (head, body) = s.first_request();
    assert!(carries(&head, "tok-session-8888"), "{head:?}");
    assert_eq!(body["model"], model);
    let auth = std::fs::read_to_string(s.boot.sandbox.state.join("auth.json")).unwrap_or_default();
    assert!(!auth.contains(model), "{auth}");
}

#[test]
fn a_metask_session_with_no_chosen_model_starts_on_deepseek_v4_pro_when_the_gateway_lists_it() {
    locked(|| {
        let mut s = signed_in_on_a_gateway_listing(DEEPSEEK_V4_PRO_MODELS);
        expect_started_on(&mut s, "deepseek-v4-pro");
    });
}

#[test]
fn a_metask_session_with_no_chosen_model_starts_on_the_first_listed_deepseek_model_without_deepseek_v4_pro()
 {
    locked(|| {
        let mut s = signed_in_on_a_gateway_listing(OTHER_DEEPSEEK_MODELS);
        expect_started_on(&mut s, "deepseek-v3.2");
    });
}

#[test]
fn a_metask_session_with_no_chosen_model_and_no_deepseek_model_listed_leaves_the_choice_pending() {
    locked(|| {
        let mut s = signed_in_on_a_gateway_listing(NO_DEEPSEEK_MODELS);
        let info = s.kernel().session_info();
        assert!(info.unbound.is_some());
        assert!(info.model_choice_pending);
        assert_eq!(
            info.model_line,
            metacodes_tui::app::startup::MODEL_UNCHOSEN_LINE
        );
        assert_eq!(
            s.kernel().unbound_refusal(),
            metacodes_tui::kernel::real::MODEL_UNCHOSEN_REFUSAL
        );
        assert_eq!(
            s.kernel().run_input("hello"),
            Err(metacodes_tui::kernel::real::MODEL_UNCHOSEN_REFUSAL.to_string())
        );
        assert!(
            !info
                .notices
                .iter()
                .any(|n| n.starts_with("No model was chosen")),
            "{:?}",
            info.notices
        );
        assert!(s.kernel().route_summary().is_none());
        assert_eq!(model_list_requests(&s.boot.provider), 1);
    });
}

#[test]
fn a_metask_login_moves_the_unbound_session_onto_the_new_sign_in() {
    locked(|| {
        let mut s = Boot::new().start();
        assert!(s.kernel().session_info().unbound.is_some());
        let expires = metacodes_tui::route::start::now_seconds() + 3600;
        let gateway = s.boot.provider.origin();
        write(
            &s.boot.sandbox.state.join("oauth/metask.json"),
            &json!({
                "schema_version": 1,
                "access_token": "tok-session-8888",
                "refresh_token": "refresh",
                "expires_at": expires,
                "gateway_url": gateway,
            })
            .to_string(),
        );
        s.kernel()
            .rebind("metask", Some("picked-model"), Some("low"))
            .expect("rebind");
        let info = s.kernel().session_info();
        assert_eq!(info.unbound, None);
        assert!(!info.first_start);
        assert_eq!(info.model_line, "picked-model · Metask");
        let (head, body) = s.first_request();
        assert!(carries(&head, "tok-session-8888"), "{head:?}");
        assert_eq!(body["model"], "picked-model");
        assert!(leaks(&head, &body, "tok-session-8888").is_empty());
    });
}

#[test]
fn a_login_on_the_session_provider_sends_the_new_key_and_keeps_the_model() {
    locked(|| {
        let mut boot = Boot::new()
            .aimed_at_mock()
            .file("keys/deepseek.json", r#"{"key":"sk-stored-old-6666"}"#);
        boot.flags.provider = Some("deepseek".into());
        boot.flags.model = Some("deepseek-flash".into());
        boot.flags.channel = Some("anthropic".into());
        boot.flags.base_url = Some(boot.provider.origin());
        let mut s = boot.start();
        let (head, _) = s.first_request();
        assert!(carries(&head, "sk-stored-old-6666"));
        write(
            &s.boot.sandbox.state.join("keys/deepseek.json"),
            r#"{"key":"sk-stored-new-7777"}"#,
        );
        assert!(!s.kernel().adopt_login("kimi").expect("other provider"));
        assert!(s.kernel().adopt_login("deepseek").expect("adopt"));
        let (head, body) = s.first_request();
        assert!(carries(&head, "sk-stored-new-7777"), "{head:?}");
        assert!(!carries(&head, "sk-stored-old-6666"));
        assert_eq!(body["model"], "deepseek-flash");
    });
}

#[test]
fn a_rebind_without_a_credential_keeps_the_previous_route() {
    locked(|| {
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222")
            .start();
        let err = s
            .kernel()
            .rebind("deepseek", Some("deepseek-flash"), None)
            .expect_err("no deepseek key");
        assert_eq!(err, "DeepSeek has no key");
        assert_eq!(
            s.kernel().route_summary().expect("route").provider,
            "metask"
        );
        let (head, _) = s.first_request();
        assert!(carries(&head, "sk-shell-metask-2222"));
    });
}

#[test]
fn directories_added_at_start_are_editable_without_asking_in_a_new_session_too() {
    locked(|| {
        let mut boot = Boot::new().env("METASK_API_KEY", "sk-shell-metask-2222");
        let extra = boot
            .sandbox
            .dir
            .path()
            .canonicalize()
            .expect("dir")
            .join("extra");
        std::fs::create_dir_all(&extra).expect("mkdir");
        let first = extra.join("first.txt");
        let second = extra.join("second.txt");
        boot.provider = MockProvider::start(vec![
            Step::Tool(
                "Write".into(),
                json!({"file_path": first.display().to_string(), "content": "one\n"}),
            ),
            Step::Text("done".into()),
            Step::Tool(
                "Write".into(),
                json!({"file_path": second.display().to_string(), "content": "two\n"}),
            ),
            Step::Text("done".into()),
        ]);
        let boot = boot.aimed_at_mock();
        let state = boot.sandbox.state.clone();
        for name in ["config.json", ".env", "auth.json"] {
            let _ = std::fs::remove_file(state.join(name));
        }
        let input = StartInput {
            state_root: state.clone(),
            cwd: boot.sandbox.workspace.clone(),
            flags: Flags::default(),
            env: Env::from_pairs(boot.env.clone()),
            now: metacodes_tui::route::start::now_seconds(),
        };
        let mut config = RealConfig::startup(state, boot.sandbox.workspace.clone(), input);
        config.additional_dirs = vec![extra.display().to_string()];
        config.permission_mode = "acceptEdits".into();
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel = RealKernel::start(config, sink).expect("start");
        let quiet = |inbox: &Inbox| {
            !inbox
                .seen
                .iter()
                .any(|m| matches!(m, KernelMsg::UiRequest(_)))
        };
        kernel.run_input("write one").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        assert!(quiet(&inbox), "{:#?}", inbox.seen);
        assert_eq!(std::fs::read_to_string(&first).expect("first"), "one\n");
        kernel.new_session().expect("new session");
        kernel.run_input("write two").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        assert!(quiet(&inbox), "{:#?}", inbox.seen);
        assert_eq!(std::fs::read_to_string(&second).expect("second"), "two\n");
        drop(boot);
    });
}

fn flag_routed(provider: &str, request: RequestOverrides) -> Boot {
    let mut boot = Boot::new();
    let origin = boot.provider.origin();
    boot.flags = Flags {
        provider: Some(provider.into()),
        model: Some("flag-model".into()),
        api_key: Some(Secret::new("sk-flag-1111")),
        base_url: Some(origin),
        reasoning_effort: Some("none".into()),
        ..Flags::default()
    };
    boot.request = request;
    boot
}

const SAMPLING: RequestOverrides = RequestOverrides {
    temperature: Some(0.25),
    top_p: Some(0.5),
    max_tokens: Some(777),
};

#[test]
fn request_flags_reach_the_provider_and_survive_a_new_session() {
    locked(|| {
        let mut s = flag_routed("deepseek", SAMPLING).start();
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/chat/completions");
        assert_eq!(body["temperature"], 0.25, "{body}");
        assert_eq!(body["top_p"], 0.5, "{body}");
        let saved = s.kernel().resume_id().expect("a saved session");
        s.kernel().new_session().expect("new session");
        let (_, body) = s.first_request();
        assert_eq!(body["temperature"], 0.25, "{body}");
        assert_eq!(body["top_p"], 0.5, "{body}");
        s.kernel()
            .call(&Call::Resume(saved))
            .expect("resume the first session");
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/chat/completions");
        assert_eq!(body["temperature"], 0.25, "{body}");

        let mut s = flag_routed("metask", SAMPLING).start();
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/messages");
        assert_eq!(body["max_tokens"], 777, "{body}");
        s.kernel().new_session().expect("new session");
        let (_, body) = s.first_request();
        assert_eq!(body["max_tokens"], 777, "{body}");
    });
}

#[test]
fn without_request_flags_the_provider_gets_its_usual_request() {
    locked(|| {
        let mut s = flag_routed("deepseek", RequestOverrides::default()).start();
        let (_, body) = s.first_request();
        assert!(body.get("temperature").is_none(), "{body}");
        assert!(body.get("top_p").is_none(), "{body}");
        let mut s = flag_routed("metask", RequestOverrides::default()).start();
        let (_, body) = s.first_request();
        assert_ne!(body["max_tokens"], 777, "{body}");
    });
}

#[test]
fn an_out_of_range_temperature_stops_the_start() {
    locked(|| {
        let s = flag_routed(
            "deepseek",
            RequestOverrides {
                temperature: Some(5.0),
                ..RequestOverrides::default()
            },
        )
        .start();
        let Err(err) = s.kernel else {
            panic!("a temperature of 5 started");
        };
        assert_eq!(err.detail, "the run policy is not valid");
    });
}

#[test]
fn the_cli_session_gives_subagents_the_model_tiers_from_config_json() {
    locked(|| {
        let tier = json!({"low": {"model": "deepseek-flash", "effort": "low"}});
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .file(
                "config.json",
                &json!({"model_tiers": {"openai": tier, "anthropic": tier}}).to_string(),
            )
            .start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "deepseek");
        let policy: Value = serde_json::from_str(&s.kernel().policy().expect("policy")).unwrap();
        assert_eq!(
            policy["model_tiers"],
            json!({"low": {"model": "deepseek-flash", "effort": "low"}}),
            "{policy}"
        );
        no_secret_in(&policy.to_string());
    });
}

#[test]
fn without_a_tier_table_the_session_sends_no_model_tiers() {
    locked(|| {
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .start();
        assert!(s.kernel().route_summary().is_some());
        let policy: Value = serde_json::from_str(&s.kernel().policy().expect("policy")).unwrap();
        assert!(policy.get("model_tiers").is_none(), "{policy}");
    });
}

const GATEWAY_MODELS: &str = r#"{"data":[{"id":"glm-5.3","max_tokens":8192,"max_input_tokens":200000,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}}}},{"id":"qwen4-max","max_tokens":8192,"max_input_tokens":128000,"capabilities":{"endpoints":{"messages":{"supported":false},"chat_completions":{"supported":true}}}},{"id":"seedance-2.0","capabilities":{"endpoints":{"messages":{"supported":false},"videos":{"supported":true}}}}]}"#;

fn signed_in_to(gateway: &MockProvider) -> Value {
    json!({
        "schema_version": 1,
        "access_token": "tok-session-8888",
        "refresh_token": "refresh",
        "expires_at": metacodes_tui::route::start::now_seconds() + 3600,
        "gateway_url": gateway.origin(),
    })
}

fn model_list_requests(gateway: &MockProvider) -> usize {
    gateway
        .seen()
        .iter()
        .filter(|h| h.path.ends_with("/v1/models"))
        .count()
}

fn refresh(s: &mut Started) -> Value {
    s.kernel().refresh_offers().expect("refresh");
    let msg = s
        .inbox
        .wait_for(|m| matches!(m, KernelMsg::OffersRefreshed { .. }));
    let KernelMsg::OffersRefreshed {
        listed: Ok(json), ..
    } = msg
    else {
        panic!("refresh failed: {msg:?}")
    };
    serde_json::from_str(&json).expect("offers json")
}

#[test]
fn a_session_started_on_another_provider_lists_metask_after_the_background_refresh() {
    locked(|| {
        let gateway = MockProvider::start(vec![
            Step::Json(GATEWAY_MODELS.into()),
            Step::Json(GATEWAY_MODELS.into()),
        ]);
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "glm-5.3"}).to_string(),
            )
            .start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "deepseek");
        assert_eq!(model_list_requests(&gateway), 0);
        let listed = refresh(&mut s);
        assert_eq!(listed["refresh"]["outcome"], "listed", "{listed}");
        assert_eq!(model_list_requests(&gateway), 1);
        let metask: Vec<&Value> = listed["offers"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|o| o["provider"] == "metask")
            .collect();
        let mut models: Vec<&str> = metask.iter().filter_map(|o| o["model"].as_str()).collect();
        models.sort();
        models.dedup();
        assert_eq!(models, vec!["glm-5.3", "qwen4-max"], "{metask:#?}");
        assert!(
            listed["offers"]
                .as_array()
                .unwrap()
                .iter()
                .any(|o| o["provider"] == "deepseek")
        );
        assert!(!s.offers("metask").is_empty());
        refresh(&mut s);
        assert_eq!(model_list_requests(&gateway), 2);
        assert!(
            s.boot
                .provider
                .seen()
                .iter()
                .all(|h| !h.path.ends_with("/v1/models"))
        );
    });
}

fn refresh_offers(screen: &mut Screen, s: &mut Started) {
    let asked = s.kernel().refresh_offers();
    screen.event(s, metacodes_tui::app::Event::OffersAsked(asked));
    let msg = s
        .inbox
        .wait_for(|m| matches!(m, KernelMsg::OffersRefreshed { .. }));
    screen.event(s, metacodes_tui::app::Event::Kernel(msg));
}

const PIN_LACKING_MODELS: &str = r#"{"data":[{"id":"qwen4-max","max_tokens":8192,"max_input_tokens":128000,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}}}}]}"#;
const UNAVAILABLE_DEFAULT: &str = "The default model stored with /model (offer ";

fn pinned_on_the_gateway(gateway: &MockProvider) -> (String, String) {
    let mut s = Boot::new()
        .aimed_at_mock()
        .env("METACODES_PROVIDER", "deepseek")
        .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
        .file("oauth/metask.json", &signed_in_to(gateway).to_string())
        .start();
    let listed = refresh(&mut s);
    let offer = listed["offers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|o| {
            o["provider"] == "metask"
                && o["model"] == "glm-5.3"
                && o["protocol"] == "anthropic_messages"
        })
        .cloned()
        .expect("the gateway's glm-5.3 Messages offer");
    let commit = Commit {
        offer_id: offer["offer_id"].as_str().unwrap().to_string(),
        revision: offer["revision"].as_u64().unwrap_or(0),
        display_name: "glm-5.3".into(),
        controls: Vec::new(),
        effort_label: None,
        scope: Scope::Global,
    };
    s.kernel().select_offer(&commit).expect("select");
    let state = s.boot.sandbox.state.clone();
    let stored = std::fs::read_to_string(state.join("config.json")).expect("config written");
    assert!(stored.contains("pinned_offer"), "{stored}");
    drop(s);
    forget_the_gateway_list_this_process_holds();
    let _ = std::fs::remove_dir_all(state.join("cache"));
    (commit.offer_id, stored)
}

fn upgraded_start(gateway: &MockProvider, stored: &str) -> Started {
    Boot::new()
        .file("config.json", stored)
        .file("oauth/metask.json", &signed_in_to(gateway).to_string())
        .file(
            "auth.json",
            &json!({"selected_model": "qwen4-max"}).to_string(),
        )
        .start()
}

fn unavailable_default_notices(s: &mut Started) -> Vec<String> {
    s.kernel()
        .session_info()
        .notices
        .into_iter()
        .filter(|n| n.starts_with(UNAVAILABLE_DEFAULT))
        .collect()
}

#[test]
fn a_stored_default_no_kept_list_has_is_found_in_the_fetched_list_and_used() {
    locked(|| {
        let gateway = MockProvider::start(vec![
            Step::Json(GATEWAY_MODELS.into()),
            Step::Json(GATEWAY_MODELS.into()),
        ]);
        let (offer_id, stored) = pinned_on_the_gateway(&gateway);
        let mut s = upgraded_start(&gateway, &stored);
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "metask");
        assert_eq!(route.model, "glm-5.3");
        assert_eq!(route.offer_id.as_deref(), Some(offer_id.as_str()));
        assert_eq!(model_list_requests(&gateway), 2);
        assert!(
            unavailable_default_notices(&mut s).is_empty(),
            "{:?}",
            s.kernel().session_info().notices
        );
        let config =
            std::fs::read_to_string(s.boot.sandbox.state.join("config.json")).expect("config kept");
        assert_eq!(config, stored);
    });
}

#[test]
fn a_stored_default_whose_list_cannot_be_fetched_is_reported_and_stays_stored() {
    locked(|| {
        let gateway = MockProvider::start(vec![
            Step::Json(GATEWAY_MODELS.into()),
            Step::Status(503, json!({"error": "unavailable"}).to_string()),
        ]);
        let (offer_id, stored) = pinned_on_the_gateway(&gateway);
        let mut s = upgraded_start(&gateway, &stored);
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "metask");
        assert_eq!(route.model, "qwen4-max");
        assert_eq!(model_list_requests(&gateway), 2);
        let notices = unavailable_default_notices(&mut s);
        assert_eq!(notices.len(), 1, "{:?}", s.kernel().session_info().notices);
        let notice = &notices[0];
        assert!(notice.contains(&offer_id), "{notice}");
        assert!(
            notice.contains(") is unavailable for now: Metask's model list could not be fetched ("),
            "{notice}"
        );
        assert!(
            notice.contains("; this session uses qwen4-max · "),
            "{notice}"
        );
        assert!(notice.contains("It stays the default in "), "{notice}");
        no_secret_in(notice);
        let config =
            std::fs::read_to_string(s.boot.sandbox.state.join("config.json")).expect("config kept");
        assert_eq!(config, stored);
    });
}

#[test]
fn a_stored_default_the_fetched_list_lacks_is_reported_and_stays_stored() {
    locked(|| {
        let gateway = MockProvider::start(vec![
            Step::Json(GATEWAY_MODELS.into()),
            Step::Json(PIN_LACKING_MODELS.into()),
        ]);
        let (offer_id, stored) = pinned_on_the_gateway(&gateway);
        let mut s = upgraded_start(&gateway, &stored);
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "metask");
        assert_eq!(route.model, "qwen4-max");
        assert_eq!(model_list_requests(&gateway), 2);
        let notices = unavailable_default_notices(&mut s);
        assert_eq!(notices.len(), 1, "{:?}", s.kernel().session_info().notices);
        let notice = &notices[0];
        assert!(notice.contains(&offer_id), "{notice}");
        assert!(
            notice.contains(") is unavailable for now: Metask's model list does not have it; "),
            "{notice}"
        );
        assert!(
            notice.contains("; this session uses qwen4-max · "),
            "{notice}"
        );
        assert!(notice.contains("It stays the default in "), "{notice}");
        no_secret_in(notice);
        let config =
            std::fs::read_to_string(s.boot.sandbox.state.join("config.json")).expect("config kept");
        assert_eq!(config, stored);
    });
}

#[test]
fn a_stored_default_whose_gateway_is_slow_gives_up_within_the_listing_deadline() {
    locked(|| {
        let gateway = MockProvider::start(vec![
            Step::Json(GATEWAY_MODELS.into()),
            Step::LateJson(std::time::Duration::from_secs(12), GATEWAY_MODELS.into()),
        ]);
        let (offer_id, stored) = pinned_on_the_gateway(&gateway);
        let started = Instant::now();
        let mut s = upgraded_start(&gateway, &stored);
        let elapsed = started.elapsed();
        assert!(
            elapsed < std::time::Duration::from_millis(4500),
            "startup waited {elapsed:?} for a slow model list"
        );
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "metask");
        assert_eq!(route.model, "qwen4-max");
        assert_eq!(model_list_requests(&gateway), 2);
        let notices = unavailable_default_notices(&mut s);
        assert_eq!(notices.len(), 1, "{:?}", s.kernel().session_info().notices);
        let notice = &notices[0];
        assert!(notice.contains(&offer_id), "{notice}");
        assert!(notice.contains("no answer in time"), "{notice}");
        assert!(
            notice.contains("; this session uses qwen4-max · "),
            "{notice}"
        );
        assert!(notice.contains("It stays the default in "), "{notice}");
        no_secret_in(notice);
        let config =
            std::fs::read_to_string(s.boot.sandbox.state.join("config.json")).expect("config kept");
        assert_eq!(config, stored);
    });
}

#[test]
fn a_resolved_stored_default_and_no_default_make_no_list_request() {
    locked(|| {
        let gateway = MockProvider::start(vec![Step::Json(GATEWAY_MODELS.into())]);
        let mut setup = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
            .start();
        let listed = refresh(&mut setup);
        let offer = listed["offers"]
            .as_array()
            .unwrap()
            .iter()
            .find(|o| {
                o["provider"] == "metask"
                    && o["model"] == "glm-5.3"
                    && o["protocol"] == "anthropic_messages"
            })
            .cloned()
            .expect("the gateway's glm-5.3 Messages offer");
        let commit = Commit {
            offer_id: offer["offer_id"].as_str().unwrap().to_string(),
            revision: offer["revision"].as_u64().unwrap_or(0),
            display_name: "glm-5.3".into(),
            controls: Vec::new(),
            effort_label: None,
            scope: Scope::Global,
        };
        setup.kernel().select_offer(&commit).expect("select");
        let stored = std::fs::read_to_string(setup.boot.sandbox.state.join("config.json"))
            .expect("config written");
        drop(setup);

        let before_resolved = model_list_requests(&gateway);
        let mut resolved = upgraded_start(&gateway, &stored);
        assert_eq!(
            resolved.kernel().route_summary().expect("route").model,
            "glm-5.3"
        );
        assert_eq!(model_list_requests(&gateway), before_resolved);
        drop(resolved);

        let before_none = model_list_requests(&gateway);
        let mut none = Boot::new()
            .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "qwen4-max"}).to_string(),
            )
            .start();
        assert_eq!(
            none.kernel().route_summary().expect("route").model,
            "qwen4-max"
        );
        assert_eq!(model_list_requests(&gateway), before_none);
    });
}

#[test]
fn a_slow_token_renewal_at_startup_finishes_in_background_and_reuses_the_token() {
    locked(|| {
        let site = MockProvider::start(vec![Step::LateJson(
            std::time::Duration::from_secs(5),
            json!({
                "access_token": "tok-renewed-5s",
                "refresh_token": "refresh-renewed-5s",
                "token_type": "Bearer",
                "expires_in": 3600,
            })
            .to_string(),
        )]);
        let gateway = MockProvider::start(vec![Step::Json(GATEWAY_MODELS.into())]);
        let (offer_id, stored) = pinned_on_the_gateway(&gateway);
        let mut boot = Boot::new();
        boot.provider = MockProvider::start(vec![
            Step::Json(GATEWAY_MODELS.into()),
            Step::Text("ok".into()),
            Step::Text("ok".into()),
        ]);
        let gateway_origin = boot.provider.origin();
        let sites = kernel_support::SiteEnv::loopback(
            &site.origin(),
            &gateway_origin,
            &kernel_support::closed_loopback_origin(),
        );
        let now = metacodes_tui::route::start::now_seconds();
        let expired = json!({
            "schema_version": 1,
            "access_token": "tok-stale-0",
            "refresh_token": "refresh-0",
            "expires_at": now - 60,
            "gateway_url": gateway_origin,
        })
        .to_string();
        let started = Instant::now();
        let mut s = boot
            .file("config.json", &stored)
            .file("oauth/metask.json", &expired)
            .file(
                "auth.json",
                &json!({"selected_model": "qwen4-max"}).to_string(),
            )
            .start();
        let elapsed = started.elapsed();
        assert!(
            elapsed < std::time::Duration::from_millis(4500),
            "startup waited {elapsed:?} for a slow token renewal"
        );
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "metask");
        assert_eq!(route.model, "qwen4-max");
        let notices = unavailable_default_notices(&mut s);
        assert_eq!(notices.len(), 1, "{:?}", s.kernel().session_info().notices);
        assert!(notices[0].contains(&offer_id), "{:?}", notices[0]);
        assert!(notices[0].contains("no answer in time"), "{:?}", notices[0]);
        let deadline = Instant::now() + std::time::Duration::from_secs(10);
        let oauth_path = s.boot.sandbox.state.join("oauth/metask.json");
        loop {
            let saved = std::fs::read_to_string(&oauth_path).unwrap_or_default();
            if saved.contains("tok-renewed-5s") {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "rotated token was not saved in background: {saved}"
            );
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        s.kernel().run_input("hello").expect("run");
        let msg_deadline = Instant::now() + kernel_support::TIMEOUT;
        let head = loop {
            if let Some(found) = s
                .boot
                .provider
                .seen()
                .into_iter()
                .find(|h| h.path.ends_with("/v1/messages"))
            {
                break found;
            }
            assert!(
                Instant::now() < msg_deadline,
                "no /v1/messages request reached the gateway: {:?}",
                s.boot.provider.seen()
            );
            std::thread::sleep(std::time::Duration::from_millis(20));
        };
        s.kernel().abort();
        s.inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        drop(sites);
        assert!(carries(&head, "tok-renewed-5s"), "{head:?}");
        let token_requests = site
            .seen()
            .iter()
            .filter(|h| h.path.ends_with("/api/oauth/token"))
            .count();
        assert_eq!(token_requests, 1, "{:?}", site.seen());
        let config =
            std::fs::read_to_string(s.boot.sandbox.state.join("config.json")).expect("config kept");
        assert_eq!(config, stored);
    });
}

#[test]
fn signing_out_of_metask_while_its_list_downloads_leaves_no_metask_models() {
    locked(|| {
        let gateway = MockProvider::start(vec![Step::LateJson(
            std::time::Duration::from_secs(2),
            GATEWAY_MODELS.into(),
        )]);
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
            .start();
        s.kernel().refresh_offers().expect("refresh");
        let deadline = Instant::now() + std::time::Duration::from_secs(5);
        while model_list_requests(&gateway) == 0 {
            assert!(Instant::now() < deadline, "the list download never started");
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        s.kernel()
            .call(&Call::Json(
                Slot::AuthLogout,
                json!({"provider": "metask"}).to_string(),
            ))
            .expect("logout");
        s.inbox
            .wait_for(|m| matches!(m, KernelMsg::OffersRefreshed { .. }));
        let downloaded: Vec<String> = s
            .offers("metask")
            .iter()
            .filter_map(|o| o["model"].as_str())
            .filter(|m| ["glm-5.3", "qwen4-max"].contains(m))
            .map(str::to_string)
            .collect();
        assert_eq!(downloaded, Vec::<String>::new());
    });
}

#[test]
fn signing_out_of_metask_moves_the_session_to_the_env_provider_or_leaves_it_unbound() {
    use metacodes_tui::kernel::MetaskSignOut;
    use metacodes_tui::kernel::SIGNED_OUT_UNBOUND;
    locked(|| {
        for with_env_key in [true, false] {
            let gateway = MockProvider::start(vec![]);
            let mut boot = Boot::new()
                .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
                .file(
                    "auth.json",
                    &json!({"selected_model": "session-model", "reasoning_effort": "low"})
                        .to_string(),
                );
            if with_env_key {
                boot = boot.file(".env", "DEEPSEEK_API_KEY=sk-file-deepseek-5555\n");
            }
            let mut s = boot.start();
            assert_eq!(
                s.kernel().route_summary().expect("route").provider,
                "metask",
                "with_env_key={with_env_key}"
            );
            s.kernel()
                .call(&Call::Json(
                    Slot::AuthLogout,
                    json!({"provider": "metask"}).to_string(),
                ))
                .expect("logout");
            let after = s.kernel().adopt_metask_sign_out();
            if with_env_key {
                let MetaskSignOut::Switched(label) = after else {
                    panic!("{after:?}");
                };
                assert!(
                    label.contains("deepseek") || label.contains("DeepSeek"),
                    "{label}"
                );
                assert_eq!(
                    s.kernel().route_summary().expect("route").provider,
                    "deepseek"
                );
                assert_eq!(s.kernel().session_info().unbound, None);
            } else {
                assert_eq!(after, MetaskSignOut::Unbound(SIGNED_OUT_UNBOUND.into()));
                assert_eq!(s.kernel().route_summary(), None);
                assert_eq!(
                    s.kernel().session_info().unbound.as_deref(),
                    Some(SIGNED_OUT_UNBOUND)
                );
            }
            assert_eq!(s.kernel().adopt_metask_sign_out(), MetaskSignOut::Kept);
        }
    });
}

#[test]
fn adopt_metask_sign_out_keeps_flag_and_env_routes_and_unbinds_already_cleared_metask_session() {
    use metacodes_tui::kernel::MetaskSignOut;
    use metacodes_tui::kernel::SIGNED_OUT_UNBOUND;
    use metacodes_tui::route::credentials::AuthPrecedence;
    locked(|| {
        let mut flag_boot = Boot::new();
        let origin = flag_boot.provider.origin();
        flag_boot.flags = Flags {
            provider: Some("metask".into()),
            model: Some("flag-model".into()),
            api_key: Some(Secret::new("sk-flag-1111")),
            base_url: Some(origin),
            ..Flags::default()
        };
        let mut flag_session = flag_boot.start();
        assert_eq!(
            flag_session.kernel().adopt_metask_sign_out(),
            MetaskSignOut::Kept
        );
        assert_eq!(flag_session.kernel().session_info().unbound, None);
        assert_eq!(
            flag_session
                .kernel()
                .route_summary()
                .expect("route")
                .provider,
            "metask"
        );

        let mut metask_env_boot = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222");
        metask_env_boot.flags.provider = Some("metask".into());
        metask_env_boot.flags.model = Some("session-model".into());
        let mut metask_env_session = metask_env_boot.start();
        assert_eq!(
            metask_env_session.kernel().adopt_metask_sign_out(),
            MetaskSignOut::Kept
        );
        assert_eq!(metask_env_session.kernel().session_info().unbound, None);
        let metask_env_route = metask_env_session.kernel().route_summary().expect("route");
        assert_eq!(metask_env_route.provider, "metask");
        assert_eq!(metask_env_route.model, "session-model");
        assert_eq!(metask_env_route.origin, Origin::Metask);

        let mut signed_in_with_env =
            metask_key_and_sign_in(Some(AuthPrecedence::OAuthFirst)).start();
        assert_eq!(
            signed_in_with_env
                .kernel()
                .route_summary()
                .expect("route")
                .origin,
            Origin::MetaskSignIn
        );
        let _ = std::fs::remove_file(
            signed_in_with_env
                .boot
                .sandbox
                .state
                .join("oauth/metask.json"),
        );
        let after_env_switch = signed_in_with_env.kernel().adopt_metask_sign_out();
        assert!(
            matches!(after_env_switch, MetaskSignOut::Switched(_)),
            "{after_env_switch:?}"
        );
        assert_eq!(signed_in_with_env.kernel().session_info().unbound, None);
        let switched_route = signed_in_with_env.kernel().route_summary().expect("route");
        assert_eq!(switched_route.provider, "metask");
        assert_eq!(switched_route.model, "session-model");
        assert_eq!(switched_route.origin, Origin::Metask);
        let (head, body) = signed_in_with_env.first_request();
        assert!(carries(&head, "sk-shell-metask-2222"));
        assert!(leaks(&head, &body, "sk-shell-metask-2222").is_empty());

        let mut metask_dotenv_boot = Boot::new()
            .aimed_at_mock()
            .file(".env", "METASK_API_KEY=sk-dotenv-metask-3333\n");
        metask_dotenv_boot.flags.provider = Some("metask".into());
        metask_dotenv_boot.flags.model = Some("session-model".into());
        let mut metask_dotenv_session = metask_dotenv_boot.start();
        assert_eq!(
            metask_dotenv_session.kernel().adopt_metask_sign_out(),
            MetaskSignOut::Kept
        );
        assert_eq!(metask_dotenv_session.kernel().session_info().unbound, None);
        let metask_dotenv_route = metask_dotenv_session
            .kernel()
            .route_summary()
            .expect("route");
        assert_eq!(metask_dotenv_route.provider, "metask");
        assert_eq!(metask_dotenv_route.model, "session-model");
        assert_eq!(metask_dotenv_route.origin, Origin::Metask);

        let signed_in_dotenv_base = Boot::new();
        let dotenv_gateway = signed_in_dotenv_base.provider.origin();
        let dotenv_expires = metacodes_tui::route::start::now_seconds() + 3600;
        let mut signed_in_dotenv_boot = signed_in_dotenv_base
            .aimed_at_mock()
            .file(".env", "METASK_API_KEY=sk-dotenv-metask-4444\n")
            .file(
                "oauth/metask.json",
                &json!({
                    "schema_version": 1,
                    "access_token": "tok-session-8888",
                    "refresh_token": "refresh",
                    "expires_at": dotenv_expires,
                    "gateway_url": dotenv_gateway,
                })
                .to_string(),
            );
        signed_in_dotenv_boot.flags.provider = Some("metask".into());
        signed_in_dotenv_boot.flags.model = Some("session-model".into());
        signed_in_dotenv_boot.flags.auth_precedence = Some(AuthPrecedence::OAuthFirst);
        let mut signed_in_with_dotenv = signed_in_dotenv_boot.start();
        assert_eq!(
            signed_in_with_dotenv
                .kernel()
                .route_summary()
                .expect("route")
                .origin,
            Origin::MetaskSignIn
        );
        let _ = std::fs::remove_file(
            signed_in_with_dotenv
                .boot
                .sandbox
                .state
                .join("oauth/metask.json"),
        );
        let after_dotenv_switch = signed_in_with_dotenv.kernel().adopt_metask_sign_out();
        assert!(
            matches!(after_dotenv_switch, MetaskSignOut::Switched(_)),
            "{after_dotenv_switch:?}"
        );
        assert_eq!(signed_in_with_dotenv.kernel().session_info().unbound, None);
        let dotenv_switched_route = signed_in_with_dotenv
            .kernel()
            .route_summary()
            .expect("route");
        assert_eq!(dotenv_switched_route.provider, "metask");
        assert_eq!(dotenv_switched_route.model, "session-model");
        assert_eq!(dotenv_switched_route.origin, Origin::Metask);
        let (dotenv_head, dotenv_body) = signed_in_with_dotenv.first_request();
        assert!(carries(&dotenv_head, "sk-dotenv-metask-4444"));
        assert!(leaks(&dotenv_head, &dotenv_body, "sk-dotenv-metask-4444").is_empty());

        let blank_env_gateway = MockProvider::start(vec![]);
        let mut blank_env_boot = Boot::new()
            .env("METASK_API_KEY", "   \t ")
            .file(
                "oauth/metask.json",
                &signed_in_to(&blank_env_gateway).to_string(),
            )
            .file(
                "auth.json",
                &json!({"selected_model": "session-model", "reasoning_effort": "low"}).to_string(),
            );
        blank_env_boot.flags.auth_precedence = Some(AuthPrecedence::OAuthFirst);
        let mut blank_env_session = blank_env_boot.start();
        assert_eq!(
            blank_env_session
                .kernel()
                .route_summary()
                .expect("route")
                .origin,
            Origin::MetaskSignIn
        );
        let _ = std::fs::remove_file(
            blank_env_session
                .boot
                .sandbox
                .state
                .join("oauth/metask.json"),
        );
        let _ = std::fs::remove_file(blank_env_session.boot.sandbox.state.join("auth.json"));
        assert_eq!(
            blank_env_session.kernel().adopt_metask_sign_out(),
            MetaskSignOut::Unbound(SIGNED_OUT_UNBOUND.into())
        );
        assert_eq!(blank_env_session.kernel().route_summary(), None);
        assert_eq!(
            blank_env_session.kernel().session_info().unbound.as_deref(),
            Some(SIGNED_OUT_UNBOUND)
        );

        let mut env_session = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .start();
        assert_eq!(
            env_session.kernel().adopt_metask_sign_out(),
            MetaskSignOut::Kept
        );
        assert_eq!(env_session.kernel().session_info().unbound, None);
        assert_eq!(
            env_session
                .kernel()
                .route_summary()
                .expect("route")
                .provider,
            "deepseek"
        );

        let gateway = MockProvider::start(vec![]);
        let mut stored_session = Boot::new()
            .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "session-model", "reasoning_effort": "low"}).to_string(),
            )
            .start();
        assert_eq!(
            stored_session
                .kernel()
                .route_summary()
                .expect("route")
                .provider,
            "metask"
        );
        let _ = std::fs::remove_file(stored_session.boot.sandbox.state.join("oauth/metask.json"));
        let _ = std::fs::remove_file(stored_session.boot.sandbox.state.join("auth.json"));
        assert_eq!(
            stored_session.kernel().adopt_metask_sign_out(),
            MetaskSignOut::Unbound(SIGNED_OUT_UNBOUND.into())
        );
        assert_eq!(stored_session.kernel().route_summary(), None);
        assert_eq!(
            stored_session.kernel().session_info().unbound.as_deref(),
            Some(SIGNED_OUT_UNBOUND)
        );
    });
}

#[test]
fn a_session_left_unbound_by_a_logout_refuses_runs_and_sends_nothing() {
    use metacodes_tui::kernel::real::UNBOUND_REFUSAL;
    locked(|| {
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .start();
        assert_eq!(
            s.kernel().route_summary().expect("route").provider,
            "deepseek"
        );
        let before = s.boot.provider.seen().len();
        s.kernel().mark_unbound("signed out of deepseek");
        assert_eq!(
            s.kernel().session_info().unbound.as_deref(),
            Some("signed out of deepseek")
        );
        assert_eq!(s.kernel().route_summary(), None);
        let run = s.kernel().run_input("hello");
        std::thread::sleep(std::time::Duration::from_secs(2));
        assert_eq!(
            s.boot.provider.seen().len(),
            before,
            "a request reached the signed-out provider"
        );
        assert_eq!(run, Err(UNBOUND_REFUSAL.to_string()));
        for call in [Call::GoalContinue, Call::Compact, Call::Retry] {
            let err = s.kernel().call(&call).expect_err("refused");
            assert!(err.contains(UNBOUND_REFUSAL), "{call:?}: {err}");
        }
        assert_eq!(s.boot.provider.seen().len(), before);
    });
}

fn deepseek_answering(steps: Vec<Step>) -> Started {
    let mut boot = Boot::new().env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555");
    boot.provider = MockProvider::start(steps);
    boot.flags.provider = Some("deepseek".into());
    boot.flags.model = Some("deepseek-v4-pro".into());
    boot.flags.channel = Some("anthropic".into());
    boot.flags.base_url = Some(boot.provider.origin());
    boot.start()
}

fn started_state(s: &mut Started) -> metacodes_tui::app::UiState {
    let info = s.kernel().session_info();
    let mut state = metacodes_tui::app::UiState::new(info, 100, 30);
    state.state_root = Some(s.boot.sandbox.state.clone());
    state.failure_route = s.kernel().failure_route();
    state
}

fn notice_after_a_turn(s: &mut Started, state: &mut metacodes_tui::app::UiState) -> String {
    use metacodes_tui::app::Event;
    let before = s.inbox.seen.len();
    s.kernel().run_input("hello").expect("run");
    s.inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
    for msg in s.inbox.seen[before..].iter().cloned() {
        let now = state.clock;
        metacodes_tui::app::dispatch(state, Event::Kernel(msg), now);
    }
    state
        .transcript
        .cells()
        .iter()
        .rev()
        .find(|c| c.kind == metacodes_tui::transcript::CellKind::Error)
        .unwrap()
        .text
        .clone()
}

fn failed_turn_notice(s: &mut Started) -> String {
    let mut state = started_state(s);
    notice_after_a_turn(s, &mut state)
}

const GENERIC_NEXT: &str = "Retry with /retry, or switch models or compact the context first.";

#[test]
fn a_rejected_key_names_its_variable_and_the_env_file_to_check() {
    locked(|| {
        let mut s = deepseek_answering(vec![Step::Status(
            401,
            r#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.into(),
        )]);
        let env = s.boot.sandbox.state.join(".env");
        let text = failed_turn_notice(&mut s);
        assert!(text.starts_with("API request failed"), "{text}");
        assert!(
            text.ends_with(&format!(
                "\nDeepSeek rejected the API key. Check DEEPSEEK_API_KEY in {} or your shell, then restart.",
                env.display()
            )),
            "{text}"
        );
        assert!(!text.contains("sk-shell-deepseek-5555"), "{text}");
    });
}

#[test]
fn a_messages_base_ending_in_v1_sends_to_v1_messages_once() {
    if kernel_support::skip_below_abi_revision(36) {
        return;
    }
    locked(|| {
        let boot = Boot::new().env("RELAY_API_KEY", "sk-shell-relay-6666");
        let origin = boot.provider.origin();
        let config = json!({"custom_providers": {"relay": {
            "display_name": "House relay",
            "env_aliases": [{"name": "RELAY_API_KEY", "kind": "api_key", "canonical": true}],
            "channels": [{"id": "primary", "base_url": format!("{origin}/relay/v1"), "protocol": {"wire": "anthropic_messages"}}],
            "models": [{"request_model_id": "relay-pro"}]
        }}});
        let mut boot = boot.file("config.json", &config.to_string());
        boot.flags.provider = Some("relay".into());
        boot.flags.model = Some("relay-pro".into());
        let mut s = boot.start();
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/relay/v1/messages");
        assert_eq!(body["model"], "relay-pro");
        drop(s);

        let mut boot = Boot::new().env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555");
        let origin = boot.provider.origin();
        boot.flags.provider = Some("deepseek".into());
        boot.flags.channel = Some("anthropic".into());
        boot.flags.model = Some("deepseek-v4-pro".into());
        boot.flags.base_url = Some(format!("{origin}/anthropic/v1"));
        let mut s = boot.start();
        let (head, _) = s.first_request();
        assert_eq!(head.path, "/anthropic/v1/messages");
    });
}

#[test]
fn a_rejected_key_after_a_model_switch_names_the_provider_switched_to() {
    use metacodes_tui::app::Event;
    locked(|| {
        let mut boot = Boot::new()
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .env("RELAY_API_KEY", "sk-shell-relay-6666");
        boot.provider = MockProvider::start(vec![Step::Status(
            401,
            r#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.into(),
        )]);
        let origin = boot.provider.origin();
        boot.flags.provider = Some("deepseek".into());
        boot.flags.model = Some("deepseek-v4-pro".into());
        boot.flags.channel = Some("anthropic".into());
        boot.flags.base_url = Some(origin.clone());
        let config = json!({"custom_providers": {"relay": {
            "display_name": "House relay",
            "env_aliases": [{"name": "RELAY_API_KEY", "kind": "api_key", "canonical": true}],
            "channels": [{"id": "primary", "base_url": origin, "protocol": {"wire": "anthropic_messages"}}],
            "models": [{"request_model_id": "relay-pro"}]
        }}});
        let mut s = boot.file("config.json", &config.to_string()).start();
        let mut state = started_state(&mut s);
        assert_eq!(
            state.failure_route.as_ref().map(|r| r.name.as_str()),
            Some("DeepSeek")
        );
        let offer = s.offers("relay").into_iter().next().expect("relay offer");
        let commit = Commit {
            offer_id: offer["offer_id"].as_str().unwrap().to_string(),
            revision: offer["revision"].as_u64().unwrap_or(0),
            display_name: "relay-pro".into(),
            controls: Vec::new(),
            effort_label: None,
            scope: Scope::Session,
        };
        let result = s
            .kernel()
            .select_offer(&commit)
            .map(|()| metacodes_tui::app::calls::bound_route(s.kernel()));
        let now = state.clock;
        metacodes_tui::app::dispatch(&mut state, Event::ModelSelected { commit, result }, now);
        let env = s.boot.sandbox.state.join(".env");
        let text = notice_after_a_turn(&mut s, &mut state);
        assert!(
            text.ends_with(&format!(
                "\nHouse relay rejected the API key. Check RELAY_API_KEY in {} or your shell, then restart.",
                env.display()
            )),
            "{text}"
        );
    });
}

#[test]
fn a_quota_used_up_says_top_up_and_a_plain_rate_limit_keeps_retry() {
    locked(|| {
        let quota = r#"{"type":"error","error":{"type":"rate_limit_error","code":"insufficient_quota","message":"You exceeded your current quota"}}"#;
        let mut s = deepseek_answering(vec![
            Step::StatusWith(
                429,
                "retry-after: 0".into(),
                quota.into()
            );
            16
        ]);
        let text = failed_turn_notice(&mut s);
        assert!(
            text.ends_with("\nDeepSeek reports no balance or quota left. Top up with DeepSeek, or switch provider: /model"),
            "{text}"
        );
        drop(s);
        let busy = r#"{"type":"error","error":{"type":"rate_limit_error","message":"slow down"}}"#;
        let mut s = deepseek_answering(vec![
            Step::StatusWith(
                429,
                "retry-after: 0".into(),
                busy.into()
            );
            16
        ]);
        let text = failed_turn_notice(&mut s);
        assert!(text.ends_with(&format!("\n{GENERIC_NEXT}")), "{text}");
    });
}

#[test]
fn a_context_too_long_keeps_the_compact_advice() {
    locked(|| {
        let long = r#"{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 250000 tokens > 200000 maximum"}}"#;
        let mut s = deepseek_answering(vec![Step::Status(400, long.into()); 4]);
        let text = failed_turn_notice(&mut s);
        assert!(text.ends_with(&format!("\n{GENERIC_NEXT}")), "{text}");
        assert!(text.contains("prompt is too long"), "{text}");
    });
}

#[test]
fn a_rejected_metask_key_says_sign_in_again() {
    locked(|| {
        let mut boot = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222");
        boot.provider = MockProvider::start(vec![Step::Status(
            401,
            r#"{"type":"error","error":{"type":"authentication_error","message":"expired"}}"#
                .into(),
        )]);
        let origin = boot.provider.origin();
        boot.env.retain(|(k, _)| k != "METACODES_BASE_URL");
        let mut s = boot.env("METACODES_BASE_URL", &origin).start();
        let text = failed_turn_notice(&mut s);
        assert!(
            text.ends_with("\nYour Metask sign-in is no longer valid. Sign in again: /login"),
            "{text}"
        );
    });
}

#[test]
fn a_background_agent_started_before_the_session_is_unbound_sends_nothing_after() {
    locked(|| {
        let mut boot = Boot::new()
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .workspace_file("note.txt", "hello\n");
        let note = boot.sandbox.workspace.join("note.txt");
        let read = Step::Tool(
            "Read".into(),
            json!({"file_path": note.display().to_string()}),
        );
        let held = Duration::from_secs(2);
        boot.provider = MockProvider::start(vec![
            Step::Tool(
                "Agent".into(),
                json!({"description": "look", "prompt": "read the note", "run_in_background": true}),
            ),
            Step::After(held, Box::new(read.clone())),
            Step::After(held, Box::new(read)),
        ]);
        boot.flags.provider = Some("deepseek".into());
        boot.flags.model = Some("deepseek-v4-pro".into());
        boot.flags.channel = Some("anthropic".into());
        boot.flags.base_url = Some(boot.provider.origin());
        let mut s = boot.start();
        s.kernel().run_input("start a helper").expect("run");
        let deadline = Instant::now() + Duration::from_secs(10);
        while s.boot.provider.bodies().len() < 3 {
            assert!(Instant::now() < deadline, "{:#?}", s.boot.provider.bodies());
            std::thread::sleep(Duration::from_millis(20));
        }
        s.kernel().mark_unbound("No model is set up now.");
        std::thread::sleep(held + Duration::from_secs(2));
        let sent: Vec<String> = s
            .boot
            .provider
            .bodies()
            .iter()
            .map(|b| {
                let last =
                    &b["messages"].as_array().unwrap()[b["messages"].as_array().unwrap().len() - 1];
                format!(
                    "{} | {}",
                    b["system"]
                        .as_str()
                        .unwrap_or("")
                        .chars()
                        .take(40)
                        .collect::<String>(),
                    last["content"]
                        .to_string()
                        .chars()
                        .take(160)
                        .collect::<String>()
                )
            })
            .collect();
        assert_eq!(sent.len(), 3, "{sent:#?}");
    });
}

#[test]
fn a_turn_already_running_when_the_session_is_unbound_sends_its_next_request_nowhere() {
    use metacodes_tui::kernel::RunOutcome;
    use metacodes_tui::kernel::UiRequest;
    use metacodes_tui::kernel::UiResponse;
    use metacodes_tui::kernel::event::PermissionChoice;
    locked(|| {
        let mut boot = Boot::new().env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555");
        let target = boot.sandbox.workspace.join("note.txt");
        boot.provider = MockProvider::start(vec![
            Step::Tool(
                "Write".into(),
                json!({"file_path": target.display().to_string(), "content": "hello\n"}),
            ),
            Step::Text("written".into()),
            Step::Text("written".into()),
        ]);
        boot.flags.provider = Some("deepseek".into());
        boot.flags.model = Some("deepseek-v4-pro".into());
        boot.flags.channel = Some("anthropic".into());
        boot.flags.base_url = Some(boot.provider.origin());
        let mut s = boot.start();
        s.kernel().run_input("write a note").expect("run");
        let asked = s
            .inbox
            .wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)));
        let KernelMsg::UiRequest(UiRequest::Permission(request)) = asked else {
            panic!("expected a permission request, saw {:#?}", s.inbox.seen);
        };
        assert_eq!(s.boot.provider.seen().len(), 1);
        s.kernel().mark_unbound("signed out");
        assert!(!s.kernel().is_running());
        s.kernel().answer(UiResponse::Permission {
            choice: PermissionChoice::AllowOnce,
            request_id: request.request_id.clone(),
            policy_generation: request.policy_generation,
            rule_id: None,
        });
        let end = s.inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let KernelMsg::RunEnded(end) = end else {
            unreachable!()
        };
        std::thread::sleep(std::time::Duration::from_millis(500));
        assert!(!target.exists(), "the write was never allowed");
        assert_eq!(
            s.boot.provider.seen().len(),
            1,
            "the turn after the tool reached the provider it was signed out of"
        );
        assert_ne!(end.outcome, RunOutcome::Completed, "{end:?}");
    });
}

fn picker_frame(state: &metacodes_tui::app::UiState) -> String {
    metacodes_tui::view::overlay_lines(state, 100)
        .map(|lines| {
            lines
                .iter()
                .map(|l| {
                    l.spans
                        .iter()
                        .map(|s| s.content.as_ref())
                        .collect::<String>()
                })
                .collect::<Vec<_>>()
                .join("\n")
        })
        .unwrap_or_default()
}

struct Screen {
    state: metacodes_tui::app::UiState,
    pending: metacodes_tui::app::run::Pending,
}

impl Screen {
    fn on(s: &mut Started) -> Self {
        let mut state = metacodes_tui::app::UiState::new(s.kernel().session_info(), 100, 40);
        state.offer_in_use = s.kernel().current_offer();
        Screen {
            state,
            pending: metacodes_tui::app::run::Pending::default(),
        }
    }

    fn event(&mut self, s: &mut Started, event: metacodes_tui::app::Event) {
        let fx = metacodes_tui::app::dispatch(&mut self.state, event, Instant::now());
        metacodes_tui::app::run::apply_all(&mut self.state, fx, s.kernel(), &mut self.pending);
        while !self.pending.after_frame.is_empty() {
            let held = std::mem::take(&mut self.pending.after_frame);
            metacodes_tui::app::run::apply_all(
                &mut self.state,
                held,
                s.kernel(),
                &mut self.pending,
            );
        }
    }

    fn key(&mut self, s: &mut Started, code: crossterm::event::KeyCode) {
        use crossterm::event::KeyEvent;
        use crossterm::event::KeyModifiers;
        self.event(
            s,
            metacodes_tui::app::Event::Key(KeyEvent::new(code, KeyModifiers::NONE)),
        );
    }

    fn submit(&mut self, s: &mut Started, line: &str) {
        self.event(s, metacodes_tui::app::Event::Paste(line.into()));
        self.key(s, crossterm::event::KeyCode::Enter);
    }

    fn open_model(&mut self, s: &mut Started) -> String {
        use crossterm::event::KeyCode;
        use crossterm::event::KeyEvent;
        use crossterm::event::KeyModifiers;
        self.event(s, metacodes_tui::app::Event::Paste("/model".into()));
        self.event(
            s,
            metacodes_tui::app::Event::Key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE)),
        );
        picker_frame(&self.state)
    }

    fn gateway_answers(&mut self, s: &mut Started) -> String {
        let msg = s
            .inbox
            .wait_for(|m| matches!(m, KernelMsg::OffersRefreshed { .. }));
        self.event(s, metacodes_tui::app::Event::Kernel(msg));
        picker_frame(&self.state)
    }
}

const BUILT_IN_METASK_MODEL: &str = "Claude";

fn forget_the_gateway_list_this_process_holds() {
    let mut s = Boot::new()
        .aimed_at_mock()
        .env("METACODES_PROVIDER", "deepseek")
        .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
        .start_with_what_this_process_holds();
    s.kernel()
        .call(&Call::Json(
            Slot::AuthLogout,
            json!({"provider": "metask"}).to_string(),
        ))
        .expect("logout");
}

#[test]
fn the_picker_on_a_metask_sign_in_waits_for_the_gateway_and_never_lists_the_built_in_models() {
    locked(|| {
        let gateway = MockProvider::start(vec![Step::LateJson(
            Duration::from_millis(1500),
            GATEWAY_MODELS.into(),
        )]);
        let mut s = Boot::new()
            .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "glm-5.3"}).to_string(),
            )
            .start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.origin, Origin::MetaskSignIn);
        let mut screen = Screen::on(&mut s);
        let waiting = screen.open_model(&mut s);
        assert!(!waiting.contains(BUILT_IN_METASK_MODEL), "{waiting}");
        assert!(waiting.contains("Model (loading)"), "{waiting}");
        assert!(waiting.contains("loading models…"), "{waiting}");
        let listed = screen.gateway_answers(&mut s);
        assert_eq!(model_list_requests(&gateway), 1);
        assert!(listed.contains("glm-5.3"), "{listed}");
        assert!(listed.contains("qwen4-max"), "{listed}");
        assert!(!listed.contains(BUILT_IN_METASK_MODEL), "{listed}");
        assert!(!listed.contains("loading"), "{listed}");
        no_secret_in(&format!("{waiting}{listed}"));
    });
}

#[test]
fn the_picker_lists_another_providers_models_at_once_while_the_metask_gateway_is_asked() {
    locked(|| {
        let gateway = MockProvider::start(vec![Step::LateJson(
            Duration::from_millis(1500),
            GATEWAY_MODELS.into(),
        )]);
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
            .start();
        let mut screen = Screen::on(&mut s);
        let waiting = screen.open_model(&mut s);
        assert!(waiting.contains("deepseek"), "{waiting}");
        assert!(
            waiting.contains("Asking Metask for the models your account can use…"),
            "{waiting}"
        );
        assert!(!waiting.contains(BUILT_IN_METASK_MODEL), "{waiting}");
        assert!(!waiting.contains("metask"), "{waiting}");
        let listed = screen.gateway_answers(&mut s);
        assert!(listed.contains("deepseek"), "{listed}");
        assert!(listed.contains("metask"), "{listed}");
        assert!(listed.contains("glm-5.3"), "{listed}");
        assert!(!listed.contains(BUILT_IN_METASK_MODEL), "{listed}");
        assert!(!listed.contains("Asking Metask"), "{listed}");
    });
}

#[test]
fn a_metask_gateway_that_cannot_be_reached_is_said_in_the_picker_without_the_built_in_models() {
    locked(|| {
        let mut session = signed_in_to(&MockProvider::start(Vec::new()));
        session["gateway_url"] = json!("http://127.0.0.1:1");
        let mut s = Boot::new()
            .file("oauth/metask.json", &session.to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "glm-5.3"}).to_string(),
            )
            .start();
        let mut screen = Screen::on(&mut s);
        let waiting = screen.open_model(&mut s);
        assert!(waiting.contains("loading models…"), "{waiting}");
        assert!(!waiting.contains(BUILT_IN_METASK_MODEL), "{waiting}");
        let failed = screen.gateway_answers(&mut s);
        assert!(failed.contains("Model (catalog unavailable)"), "{failed}");
        assert!(
            failed.contains("the model list could not be read"),
            "{failed}"
        );
        assert!(
            failed.contains("Metask did not list its models: "),
            "{failed}"
        );
        assert!(failed.contains("ctrl+r retry"), "{failed}");
        assert!(!failed.contains(BUILT_IN_METASK_MODEL), "{failed}");
        no_secret_in(&failed);
    });
}

#[test]
fn a_metask_api_key_without_a_sign_in_lists_its_built_in_models_at_once() {
    locked(|| {
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222")
            .start();
        let mut screen = Screen::on(&mut s);
        let at_once = screen.open_model(&mut s);
        assert!(at_once.contains("Claude Opus 4.6"), "{at_once}");
        assert!(!at_once.contains("loading"), "{at_once}");
        let after = screen.gateway_answers(&mut s);
        assert!(after.contains("Claude Opus 4.6"), "{after}");
        assert!(!after.contains("could not be read"), "{after}");
        no_secret_in(&format!("{at_once}{after}"));
    });
}

fn until_the_list_is_asked_of(gateway: &MockProvider) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while model_list_requests(gateway) == 0 {
        assert!(Instant::now() < deadline, "the list download never started");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn a_gateway_list_that_arrives_after_the_sign_out_does_not_stand_for_a_later_sign_in() {
    locked(|| {
        let first = MockProvider::start(vec![Step::LateJson(
            Duration::from_millis(1500),
            GATEWAY_MODELS.into(),
        )]);
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .file("oauth/metask.json", &signed_in_to(&first).to_string())
            .start();
        let mut screen = Screen::on(&mut s);
        screen.open_model(&mut s);
        until_the_list_is_asked_of(&first);
        screen.key(&mut s, crossterm::event::KeyCode::Esc);
        screen.submit(&mut s, "/logout");
        let late = screen.gateway_answers(&mut s);
        assert_eq!(late, "");
        assert!(!s.boot.sandbox.state.join("oauth/metask.json").exists());
        let second = MockProvider::start(vec![Step::LateJson(
            Duration::from_millis(1500),
            GATEWAY_MODELS.into(),
        )]);
        write(
            &s.boot.sandbox.state.join("oauth/metask.json"),
            &signed_in_to(&second).to_string(),
        );
        let waiting = screen.open_model(&mut s);
        assert!(!waiting.contains(BUILT_IN_METASK_MODEL), "{waiting}");
        assert!(
            waiting.contains("Asking Metask for the models your account can use…"),
            "{waiting}"
        );
        let listed = screen.gateway_answers(&mut s);
        assert_eq!(model_list_requests(&second), 1);
        assert!(listed.contains("glm-5.3"), "{listed}");
        assert!(!listed.contains(BUILT_IN_METASK_MODEL), "{listed}");
        no_secret_in(&format!("{waiting}{listed}"));
    });
}

const NOT_SIGNED_IN: &str = "not signed in";

#[test]
fn a_session_file_the_kernel_answers_not_signed_in_for_is_said_instead_of_the_built_in_models() {
    locked(|| {
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .file(
                "oauth/metask.json",
                &json!({"access_token": "tok-session-8888"}).to_string(),
            )
            .start();
        let mut screen = Screen::on(&mut s);
        let waiting = screen.open_model(&mut s);
        assert!(!waiting.contains(BUILT_IN_METASK_MODEL), "{waiting}");
        let unread = screen.gateway_answers(&mut s);
        assert!(unread.contains("deepseek"), "{unread}");
        assert!(!unread.contains(BUILT_IN_METASK_MODEL), "{unread}");
        let said = unread.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(
            said.contains(&format!(
                "ctrl+r retries · Metask's model list could not be read ({NOT_SIGNED_IN})"
            )),
            "{unread}"
        );
        no_secret_in(&format!("{waiting}{unread}"));
    });
}

#[test]
fn a_metask_gateway_that_never_answers_its_tls_handshake_ends_the_pickers_wait() {
    locked(|| {
        let silent = std::net::TcpListener::bind(("127.0.0.1", 0)).expect("bind");
        let port = silent.local_addr().expect("address").port();
        let mut session = signed_in_to(&MockProvider::start(Vec::new()));
        session["gateway_url"] = json!(format!("https://127.0.0.1:{port}"));
        let mut s = Boot::new()
            .file("oauth/metask.json", &session.to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "glm-5.3"}).to_string(),
            )
            .start();
        let mut screen = Screen::on(&mut s);
        let waiting = screen.open_model(&mut s);
        assert!(waiting.contains("loading models…"), "{waiting}");
        let asked = Instant::now();
        let failed = screen.gateway_answers(&mut s);
        assert!(asked.elapsed() < Duration::from_secs(15), "{failed}");
        assert!(
            failed.contains("Metask did not list its models: no answer in time"),
            "{failed}"
        );
        assert!(failed.contains("ctrl+r retry"), "{failed}");
        assert!(!failed.contains(BUILT_IN_METASK_MODEL), "{failed}");
        drop(silent);
    });
}

fn said(screen: &Screen) -> Vec<String> {
    screen
        .state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect()
}

#[test]
fn a_list_asked_for_before_the_sign_out_that_arrives_after_the_next_ask_is_not_its_answer() {
    locked(|| {
        let first = MockProvider::start(vec![Step::LateJson(
            Duration::from_millis(1500),
            GATEWAY_MODELS.into(),
        )]);
        let mut s = Boot::new()
            .aimed_at_mock()
            .env("METACODES_PROVIDER", "deepseek")
            .env("DEEPSEEK_API_KEY", "sk-shell-deepseek-5555")
            .file("oauth/metask.json", &signed_in_to(&first).to_string())
            .start();
        let mut screen = Screen::on(&mut s);
        screen.open_model(&mut s);
        until_the_list_is_asked_of(&first);
        screen.key(&mut s, crossterm::event::KeyCode::Esc);
        screen.submit(&mut s, "/logout");
        let second = MockProvider::start(vec![Step::LateJson(
            Duration::from_millis(1500),
            GATEWAY_MODELS.into(),
        )]);
        write(
            &s.boot.sandbox.state.join("oauth/metask.json"),
            &signed_in_to(&second).to_string(),
        );
        let asking = screen.open_model(&mut s);
        until_the_list_is_asked_of(&second);
        assert!(
            asking.contains("Asking Metask for the models your account can use…"),
            "{asking}"
        );
        let after_the_old_one = screen.gateway_answers(&mut s);
        assert_eq!(model_list_requests(&first), 1);
        assert!(
            after_the_old_one.contains("Asking Metask for the models your account can use…"),
            "{after_the_old_one}"
        );
        assert!(
            !after_the_old_one.contains(BUILT_IN_METASK_MODEL),
            "{after_the_old_one}"
        );
        assert!(
            !after_the_old_one.contains("glm-5.3"),
            "{after_the_old_one}"
        );
        let listed = screen.gateway_answers(&mut s);
        assert_eq!(model_list_requests(&second), 1);
        assert!(listed.contains("glm-5.3"), "{listed}");
        assert!(!listed.contains(BUILT_IN_METASK_MODEL), "{listed}");
        assert!(!listed.contains("Asking Metask"), "{listed}");
    });
}

#[test]
fn an_answer_that_arrives_after_ctrl_r_asked_again_is_not_the_retrys_answer() {
    use crossterm::event::KeyCode;
    use crossterm::event::KeyEvent;
    use crossterm::event::KeyModifiers;
    locked(|| {
        let gateway = MockProvider::start(vec![
            Step::Status(500, r#"{"error":"down"}"#.into()),
            Step::LateJson(Duration::from_millis(1500), GATEWAY_MODELS.into()),
        ]);
        let mut s = Boot::new()
            .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "glm-5.3"}).to_string(),
            )
            .start();
        let mut screen = Screen::on(&mut s);
        let waiting = screen.open_model(&mut s);
        assert!(waiting.contains("loading models…"), "{waiting}");
        let first = s
            .inbox
            .wait_for(|m| matches!(m, KernelMsg::OffersRefreshed { .. }));
        let KernelMsg::OffersRefreshed {
            listed: Ok(json), ..
        } = &first
        else {
            panic!("the first refresh did not answer: {first:?}")
        };
        let answer: Value = serde_json::from_str(json).expect("offers json");
        assert_eq!(answer["refresh"]["outcome"], "failed", "{answer}");
        std::thread::sleep(Duration::from_millis(300));
        let before = model_list_requests(&gateway);
        screen.event(
            &mut s,
            metacodes_tui::app::Event::Key(KeyEvent::new(
                KeyCode::Char('r'),
                KeyModifiers::CONTROL,
            )),
        );
        let deadline = Instant::now() + Duration::from_secs(5);
        while model_list_requests(&gateway) == before {
            assert!(Instant::now() < deadline, "the retry asked nothing");
            std::thread::sleep(Duration::from_millis(20));
        }
        screen.event(&mut s, metacodes_tui::app::Event::Kernel(first));
        let after_the_old_one = picker_frame(&screen.state);
        assert!(
            after_the_old_one.contains("loading models…"),
            "{after_the_old_one}"
        );
        assert!(
            !after_the_old_one.contains("did not list"),
            "{after_the_old_one}"
        );
        let listed = screen.gateway_answers(&mut s);
        assert!(listed.contains("glm-5.3"), "{listed}");
        assert!(!listed.contains("loading"), "{listed}");
        assert!(!listed.contains(BUILT_IN_METASK_MODEL), "{listed}");
    });
}

#[test]
fn a_session_left_unbound_by_a_logout_has_no_offer_in_use() {
    locked(|| {
        let mut boot = Boot::new()
            .aimed_at_mock()
            .file("keys/deepseek.json", r#"{"key":"sk-stored-old-6666"}"#);
        boot.flags.provider = Some("deepseek".into());
        let mut s = boot.start();
        let offer = s.kernel().current_offer().expect("an offer in use");
        let mut screen = Screen::on(&mut s);
        screen.open_model(&mut s);
        screen.gateway_answers(&mut s);
        screen.key(&mut s, crossterm::event::KeyCode::Esc);
        assert_eq!(screen.state.offer_in_use.as_deref(), Some(offer.as_str()));
        screen.submit(&mut s, "/logout deepseek");
        assert!(screen.state.info.unbound.is_some(), "{:?}", said(&screen));
        assert_eq!(s.kernel().route_summary(), None);
        assert_eq!(s.kernel().current_offer(), None);
        assert_eq!(screen.state.offer_in_use, None);
        no_secret_in(&said(&screen).join("\n"));
    });
}

#[test]
fn after_a_logout_leaves_no_route_nothing_acts_on_its_offer_and_a_new_choice_brings_its_own() {
    locked(|| {
        let mut boot = Boot::new()
            .aimed_at_mock()
            .file("keys/deepseek.json", r#"{"key":"sk-stored-old-6666"}"#);
        boot.flags.provider = Some("deepseek".into());
        let mut s = boot.start();
        let mut screen = Screen::on(&mut s);
        screen.state.state_root = Some(s.boot.sandbox.state.clone());
        screen.open_model(&mut s);
        screen.gateway_answers(&mut s);
        screen.key(&mut s, crossterm::event::KeyCode::Esc);
        assert_eq!(
            screen
                .state
                .current_offer
                .as_ref()
                .map(|o| o.provider.as_str()),
            Some("deepseek")
        );

        let was_using =
            "This session was using it: no model is set up now (/model, or /login deepseek).";
        let times =
            |screen: &Screen, line: &str| said(screen).iter().filter(|t| *t == line).count();
        screen.submit(&mut s, "/logout deepseek");
        assert!(screen.state.info.unbound.is_some(), "{:?}", said(&screen));
        assert_eq!(times(&screen, was_using), 1, "{:?}", said(&screen));
        assert_eq!(screen.state.current_offer, None);
        assert_eq!(screen.state.route_provider, None);

        screen.submit(&mut s, "/logout deepseek");
        assert_eq!(times(&screen, was_using), 1, "{:?}", said(&screen));

        write(
            &s.boot.sandbox.state.join("keys/deepseek.json"),
            r#"{"key":"sk-stored-new-7777"}"#,
        );
        screen.open_model(&mut s);
        screen.gateway_answers(&mut s);
        screen.key(&mut s, crossterm::event::KeyCode::Enter);
        assert_eq!(screen.state.info.unbound, None, "{:?}", said(&screen));
        let in_use = s.kernel().current_offer().expect("an offer in use");
        assert_eq!(screen.state.offer_in_use.as_deref(), Some(in_use.as_str()));
        assert_eq!(
            screen
                .state
                .current_offer
                .as_ref()
                .map(|o| o.offer_id.as_str()),
            Some(in_use.as_str())
        );
        assert!(screen.state.route_provider.is_some());
        no_secret_in(&said(&screen).join("\n"));
    });
}

#[test]
fn switching_to_a_route_without_effort_clears_kernel_reasoning_effort() {
    locked(|| {
        let mut boot = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222");
        boot.flags.reasoning_effort = Some("high".into());
        let mut s = boot.start();
        let (_, first_body) = s.first_request();
        assert_eq!(
            first_body["output_config"]["effort"], "high",
            "{first_body}"
        );

        let offers = s.offers("metask");
        let next = offers
            .iter()
            .find(|o| o["offer_id"].as_str() != s.kernel().current_offer().as_deref())
            .cloned()
            .expect("second metask offer");
        let commit = pick(&next);
        assert!(commit.controls.is_empty());
        s.kernel().select_offer(&commit).expect("switch");
        assert_eq!(s.kernel().route_summary().expect("route").effort, None);

        let (_, second_body) = s.first_request();
        assert!(
            second_body.get("output_config").is_none(),
            "effort leaked into next model request: {second_body}"
        );
        assert!(
            second_body.get("thinking").is_none(),
            "thinking leaked into next model request: {second_body}"
        );

        s.kernel()
            .call(&Call::Json(
                Slot::SetReasoningEffort,
                json!({"reasoning_effort": "low"}).to_string(),
            ))
            .expect("set effort");
        assert_eq!(
            s.kernel().route_summary().expect("route").effort.as_deref(),
            Some("low")
        );
        let first_offer = offers[0].clone();
        s.kernel()
            .select_offer(&pick(&first_offer))
            .expect("switch back without effort");
        assert_eq!(s.kernel().route_summary().expect("route").effort, None);
        let (_, third_body) = s.first_request();
        assert!(
            third_body.get("output_config").is_none(),
            "effort from /effort leaked after switch: {third_body}"
        );
        shows_no_secret(s.kernel());
    });
}

#[test]
fn metask_api_key_route_refreshes_models_from_loopback_gateway_with_key_via() {
    locked(|| {
        let mut boot = Boot::new().env("METASK_API_KEY", "sk-shell-metask-2222");
        boot.provider = MockProvider::start(vec![Step::Json(GATEWAY_MODELS.into())]);
        let origin = boot.provider.origin();
        boot = boot.env("METACODES_BASE_URL", &origin);
        let mut s = boot.start();
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "metask");
        assert_eq!(route.origin, Origin::Metask);

        let listed = refresh(&mut s);
        if !metacodes_tui::kernel::real::SUPPORTS_METASK_LIST_ROUTE {
            assert_eq!(listed["refresh"]["outcome"], "not_signed_in", "{listed}");
            assert_eq!(model_list_requests(&s.boot.provider), 0);
            shows_no_secret(s.kernel());
            no_secret_in(&listed.to_string());
            return;
        }
        assert_eq!(listed["refresh"]["outcome"], "listed", "{listed}");
        assert_eq!(model_list_requests(&s.boot.provider), 1);
        let seen = s.boot.provider.seen();
        let models_head = seen
            .iter()
            .find(|h| h.path.ends_with("/v1/models"))
            .expect("models request");
        assert!(
            carries(models_head, "sk-shell-metask-2222"),
            "{models_head:?}"
        );
        let models: Vec<String> = s
            .offers("metask")
            .iter()
            .filter_map(|o| o["model"].as_str().map(str::to_string))
            .collect();
        assert!(models.iter().any(|m| m == "glm-5.3"), "{models:?}");
        shows_no_secret(s.kernel());
        no_secret_in(&listed.to_string());
    });
}

fn booted_screen(s: &mut Started) -> Screen {
    let mut screen = Screen::on(s);
    screen.state.state_root = Some(s.boot.sandbox.state.clone());
    screen.state.failure_route = s.kernel().failure_route();
    if let Some(route) = s.kernel().route_summary() {
        screen.state.route_provider = Some(route.provider_name.clone());
        screen.state.route_endpoint = Some(route.endpoint.clone());
        screen.state.credential_label = Some(route.origin.label().to_string());
        screen.state.metask_sign_in = route.origin == Origin::MetaskSignIn;
        screen.state.effort = route.effort.clone();
        let key = metacodes_tui::app::model_picker::ModelKey::new(route.provider, route.model);
        if let Some(effort) = &route.effort {
            screen
                .state
                .remembered_efforts
                .insert(key.clone(), effort.clone());
        }
        screen.state.route_model = Some(key);
    }
    if let Ok(json) = s.kernel().model_offers() {
        metacodes_tui::app::reports::adopt_offers(&mut screen.state, &json);
    }
    screen
}

fn assert_omit_msg(body: &Value) {
    assert!(body.get("thinking").is_none(), "{body}");
    assert!(body.get("output_config").is_none(), "{body}");
    assert!(body.get("reasoning_effort").is_none(), "{body}");
}

fn assert_omit_chat(body: &Value) {
    for key in [
        "reasoning_effort",
        "reasoning",
        "thinking",
        "enable_thinking",
        "reasoning_split",
        "chat_template_kwargs",
        "clear_thinking",
    ] {
        assert!(body.get(key).is_none(), "{key} leaked: {body}");
    }
}

fn assert_msg_lvl(body: &Value, expected: &str) {
    assert_eq!(body["output_config"]["effort"], expected, "{body}");
}

#[test]
fn table_3a_act_6_overridden_model_omits_auth_and_preset_effort() {
    use metacodes_tui::app::model_picker::ModelKey;
    locked(|| {
        let auth = json!({
            "selected_model": "hy4-flash",
            "reasoning_effort": "high"
        })
        .to_string();

        for use_oauth in [false, true] {
            let make_boot = || {
                let b = Boot::new().aimed_at_mock().file("auth.json", &auth);
                if use_oauth {
                    let session = signed_in_to(&b.provider).to_string();
                    b.file("oauth/metask.json", &session)
                } else {
                    b.env("METASK_API_KEY", "sk-shell-metask-2222")
                }
            };

            let mut overridden = make_boot();
            overridden.flags.model = Some("glm-5.3-flash".into());
            let mut s = overridden.start();
            let screen = booted_screen(&mut s);
            assert_eq!(screen.state.effort, None);
            assert!(screen.state.remembered_efforts.is_empty());
            let (_, body) = s.first_request();
            assert_eq!(body["model"], "glm-5.3-flash", "{body}");
            assert_omit_msg(&body);
            shows_no_secret(s.kernel());

            let env_overridden = make_boot().env("METACODES_MODEL", "glm-5.3-flash");
            let mut s = env_overridden.start();
            let screen = booted_screen(&mut s);
            assert_eq!(screen.state.effort, None);
            assert!(screen.state.remembered_efforts.is_empty());
            let (_, body) = s.first_request();
            assert_eq!(body["model"], "glm-5.3-flash", "{body}");
            assert_omit_msg(&body);

            let same_model = make_boot();
            let mut s = same_model.start();
            let screen = booted_screen(&mut s);
            assert_eq!(screen.state.effort.as_deref(), Some("high"));
            assert_eq!(
                screen
                    .state
                    .remembered_efforts
                    .get(&ModelKey::new("metask", "hy4-flash"))
                    .map(String::as_str),
                Some("high")
            );
            let (_, body) = s.first_request();
            assert_eq!(body["model"], "hy4-flash", "{body}");
            assert_msg_lvl(&body, "high");
        }

        let preset_cfg = json!({
            "presets": {
                "work": {
                    "target": {"kind": "auto_route", "selector": "metask/hy4-flash"},
                    "controls": {"reasoning_effort": {"text": "high"}}
                }
            }
        })
        .to_string();
        let mut preset_boot = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222")
            .file("config.json", &preset_cfg);
        preset_boot.flags.preset = Some("work".into());
        preset_boot.flags.model = Some("glm-5.3-flash".into());
        let mut s = preset_boot.start();
        let screen = booted_screen(&mut s);
        assert_eq!(screen.state.effort, None);
        assert!(screen.state.remembered_efforts.is_empty());
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "glm-5.3-flash", "{body}");
        assert_omit_msg(&body);
        shows_no_secret(s.kernel());
    });
}

#[test]
fn table_3a_act_8_oauth_refresh_reconciles_removed_level_and_empty_controls() {
    use metacodes_tui::app::model_picker::ModelKey;
    if !metacodes_tui::kernel::real::SUPPORTS_METASK_LIST_ROUTE {
        return;
    }
    locked(|| {
        let v1 = json!({
            "object": "list",
            "data": [{
                "id": "hy4-sparse",
                "display_name": "HY4 Sparse",
                "max_input_tokens": 200_000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}},
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": ["low", "medium", "high"],
                        "default_effort": "high",
                        "disable": {"supported": true}
                    }
                }
            }]
        })
        .to_string();
        let v2 = json!({
            "object": "list",
            "data": [{
                "id": "hy4-sparse",
                "display_name": "HY4 Sparse",
                "max_input_tokens": 200_000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}},
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": ["low", "high"],
                        "default_effort": "high",
                        "disable": {"supported": true}
                    }
                }
            }]
        })
        .to_string();
        let v3 = json!({
            "object": "list",
            "data": [{
                "id": "hy4-sparse",
                "display_name": "HY4 Sparse",
                "max_input_tokens": 200_000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}}
                }
            }]
        })
        .to_string();

        let mut boot = Boot::new();
        boot.provider = MockProvider::start(vec![
            Step::Json(v1),
            Step::Text("turn 1".into()),
            Step::Json(v2),
            Step::Text("turn 2".into()),
            Step::Json(v3),
            Step::Text("turn 3".into()),
        ]);
        let session = signed_in_to(&boot.provider).to_string();
        let mut s = boot
            .file("oauth/metask.json", &session)
            .file(
                "auth.json",
                &json!({"selected_model": "hy4-sparse"}).to_string(),
            )
            .start();
        let mut screen = booted_screen(&mut s);

        refresh_offers(&mut screen, &mut s);
        screen.submit(&mut s, "/effort medium");
        assert_eq!(screen.state.effort.as_deref(), Some("medium"));
        assert_eq!(
            screen
                .state
                .remembered_efforts
                .get(&ModelKey::new("metask", "hy4-sparse"))
                .map(String::as_str),
            Some("medium")
        );

        let (_, body1) = s.first_request();
        assert_eq!(body1["model"], "hy4-sparse", "{body1}");
        assert_msg_lvl(&body1, "medium");

        refresh_offers(&mut screen, &mut s);
        assert_eq!(screen.state.effort, None);
        assert!(
            !screen
                .state
                .remembered_efforts
                .contains_key(&ModelKey::new("metask", "hy4-sparse"))
        );
        assert_eq!(s.kernel().route_summary().expect("route").effort, None);

        let (_, body2) = s.first_request();
        assert_eq!(body2["model"], "hy4-sparse", "{body2}");
        assert_omit_msg(&body2);

        screen.submit(&mut s, "/effort high");
        assert_eq!(screen.state.effort.as_deref(), Some("high"));

        refresh_offers(&mut screen, &mut s);
        assert_eq!(screen.state.effort, None);
        assert_eq!(screen.state.effort_levels, Some(Vec::new()));
        assert!(
            !screen
                .state
                .remembered_efforts
                .contains_key(&ModelKey::new("metask", "hy4-sparse"))
        );
        assert_eq!(s.kernel().route_summary().expect("route").effort, None);

        let (_, body3) = s.first_request();
        assert_eq!(body3["model"], "hy4-sparse", "{body3}");
        assert_omit_msg(&body3);

        screen.submit(&mut s, "/effort high");
        assert_eq!(screen.state.effort, None);
        screen.submit(&mut s, "/effort default");
        assert_eq!(screen.state.effort, None);
        shows_no_secret(s.kernel());
    });
}

#[test]
fn table_3b_source_kernel_api_key_reconciliation_and_dual_wire_switch() {
    use metacodes_tui::app::model_picker::ModelKey;
    if !metacodes_tui::kernel::real::SUPPORTS_METASK_LIST_ROUTE {
        return;
    }
    locked(|| {
        let api_key_models = json!({
            "object": "list",
            "data": [{
                "id": "gemini-3.8-flash",
                "display_name": "Gemini 3.8 Flash",
                "max_input_tokens": 200_000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}}
                }
            }]
        })
        .to_string();
        let mut boot = Boot::new().env("METASK_API_KEY", "sk-shell-metask-2222");
        boot.provider =
            MockProvider::start(vec![Step::Json(api_key_models), Step::Text("clean".into())]);
        let origin = boot.provider.origin();
        let mut s = boot
            .env("METACODES_BASE_URL", &origin)
            .file(
                "auth.json",
                &json!({
                    "selected_model": "gemini-3.8-flash",
                    "reasoning_effort": "high"
                })
                .to_string(),
            )
            .start();
        let mut screen = booted_screen(&mut s);
        assert_eq!(screen.state.effort.as_deref(), Some("high"));

        let startup_fx = metacodes_tui::app::startup_effects(&screen.state);
        assert_eq!(startup_fx, vec![metacodes_tui::app::Effect::RefreshOffers]);
        let prepared = metacodes_tui::app::prepare_startup_effects(&mut screen.state, startup_fx);
        metacodes_tui::app::run::apply_all(
            &mut screen.state,
            prepared,
            s.kernel(),
            &mut screen.pending,
        );
        let msg = s
            .inbox
            .wait_for(|m| matches!(m, KernelMsg::OffersRefreshed { .. }));
        screen.event(&mut s, metacodes_tui::app::Event::Kernel(msg));

        assert_eq!(screen.state.effort, None);
        assert!(
            !screen
                .state
                .remembered_efforts
                .contains_key(&ModelKey::new("metask", "gemini-3.8-flash"))
        );
        assert_eq!(s.kernel().route_summary().expect("route").effort, None);
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "gemini-3.8-flash", "{body}");
        assert_omit_msg(&body);
        shows_no_secret(s.kernel());

        let dual_wire_models = json!({
            "object": "list",
            "data": [
                {
                    "id": "hy4-flash",
                    "display_name": "HY4 Flash",
                    "max_input_tokens": 200_000,
                    "capabilities": {
                        "endpoints": {
                            "messages": {"supported": true},
                            "chat_completions": {"supported": true}
                        },
                        "reasoning": {
                            "supported": true,
                            "translated": true,
                            "efforts": ["low", "medium", "high"],
                            "default_effort": "high",
                            "disable": {"supported": true}
                        }
                    }
                },
                {
                    "id": "gemini-3.8-flash",
                    "display_name": "Gemini 3.8 Flash",
                    "max_input_tokens": 200_000,
                    "capabilities": {
                        "endpoints": {
                            "messages": {"supported": true},
                            "chat_completions": {"supported": true}
                        }
                    }
                }
            ]
        })
        .to_string();
        let mut boot = Boot::new();
        boot.provider = MockProvider::start(vec![
            Step::Json(dual_wire_models),
            Step::Text("e1 hy4".into()),
            Step::Text("e1 gemini".into()),
            Step::Text("e2 hy4".into()),
            Step::Text("e2 gemini".into()),
        ]);
        let session = signed_in_to(&boot.provider).to_string();
        let mut s = boot
            .file("oauth/metask.json", &session)
            .file(
                "auth.json",
                &json!({"selected_model": "hy4-flash"}).to_string(),
            )
            .start();
        let mut screen = booted_screen(&mut s);
        refresh_offers(&mut screen, &mut s);

        let offers = s.offers("metask");
        let find_offer = |model: &str, protocol: &str| {
            offers
                .iter()
                .find(|o| o["model"] == model && o["protocol"] == protocol)
                .cloned()
                .unwrap_or_else(|| panic!("missing offer {model} {protocol}: {offers:#?}"))
        };

        screen.submit(&mut s, "/effort low");
        let (head1, body1) = s.first_request();
        assert!(head1.path.ends_with("/v1/messages"), "{head1:?}");
        assert_msg_lvl(&body1, "low");

        let gemini_e1 = find_offer("gemini-3.8-flash", "anthropic_messages");
        s.kernel()
            .select_offer(&pick(&gemini_e1))
            .expect("switch e1 gemini");
        let (head2, body2) = s.first_request();
        assert!(head2.path.ends_with("/v1/messages"), "{head2:?}");
        assert_omit_msg(&body2);

        let mut hy4_e2_commit = pick(&find_offer("hy4-flash", "openai_chat"));
        hy4_e2_commit.controls = vec![("reasoning_effort".into(), "low".into())];
        s.kernel()
            .select_offer(&hy4_e2_commit)
            .expect("switch e2 hy4");
        let (head3, body3) = s.first_request();
        assert!(head3.path.ends_with("/v1/chat/completions"), "{head3:?}");
        assert_eq!(body3["reasoning_effort"], "low", "{body3}");

        let gemini_e2 = find_offer("gemini-3.8-flash", "openai_chat");
        s.kernel()
            .select_offer(&pick(&gemini_e2))
            .expect("switch e2 gemini");
        let (head4, body4) = s.first_request();
        assert!(head4.path.ends_with("/v1/chat/completions"), "{head4:?}");
        assert_omit_chat(&body4);
        shows_no_secret(s.kernel());
    });
}

#[test]
fn compiled_claude_fallback_cold_start_preserves_flag_and_auth_effort() {
    use metacodes_tui::app::model_picker::ModelKey;
    locked(|| {
        let mut default_flag = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222");
        default_flag.flags.reasoning_effort = Some("high".into());
        let mut s = default_flag.start();
        let screen = booted_screen(&mut s);
        let default_model = screen
            .state
            .route_model
            .as_ref()
            .expect("default model key")
            .model
            .clone();
        assert_eq!(screen.state.effort.as_deref(), Some("high"));
        assert_eq!(
            screen
                .state
                .remembered_efforts
                .get(&ModelKey::new("metask", &default_model))
                .map(String::as_str),
            Some("high")
        );
        let (_, body) = s.first_request();
        assert_msg_lvl(&body, "high");

        let stored_sonnet = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222")
            .file(
                "auth.json",
                &json!({
                    "selected_model": "claude-sonnet-4-6",
                    "reasoning_effort": "high"
                })
                .to_string(),
            );
        let mut s = stored_sonnet.start();
        let screen = booted_screen(&mut s);
        assert_eq!(screen.state.effort.as_deref(), Some("high"));
        assert_eq!(
            screen
                .state
                .remembered_efforts
                .get(&ModelKey::new("metask", "claude-sonnet-4-6"))
                .map(String::as_str),
            Some("high")
        );
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "claude-sonnet-4-6", "{body}");
        assert_msg_lvl(&body, "high");

        let mut flag_sonnet = Boot::new().aimed_at_mock();
        flag_sonnet.flags.provider = Some("metask".into());
        flag_sonnet.flags.api_key = Some(metacodes_tui::route::Secret::new("sk-flag-metask-1111"));
        flag_sonnet.flags.model = Some("claude-sonnet-4-6".into());
        flag_sonnet.flags.reasoning_effort = Some("high".into());
        let mut s = flag_sonnet.start();
        let screen = booted_screen(&mut s);
        assert_eq!(screen.state.effort.as_deref(), Some("high"));
        assert!(metacodes_tui::app::startup_effects(&screen.state).is_empty());
        let (_, body) = s.first_request();
        assert_eq!(body["model"], "claude-sonnet-4-6", "{body}");
        assert_msg_lvl(&body, "high");
        shows_no_secret(s.kernel());
    });
}

#[test]
fn metask_login_completes_every_offered_level_against_linked_kernel() {
    use metacodes_tui::app::metask::parse_models;
    use metacodes_tui::app::model_picker::control_slots;
    locked(|| {
        let models_body = json!({
            "object": "list",
            "data": [
                {
                    "id": "hy4-flash",
                    "max_input_tokens": 200_000,
                    "max_tokens": 32_000,
                    "capabilities": {
                        "endpoints": {"messages": {"supported": true}},
                        "reasoning": {
                            "supported": true,
                            "translated": true,
                            "efforts": ["minimal", "low", "medium", "high", "xhigh", "max"],
                            "default_effort": "high",
                            "disable": {"supported": true}
                        }
                    }
                },
                {
                    "id": "mimo-v2.6-pro",
                    "max_input_tokens": 200_000,
                    "max_tokens": 32_000,
                    "capabilities": {
                        "endpoints": {"messages": {"supported": true}},
                        "reasoning": {
                            "supported": true,
                            "translated": true,
                            "efforts": [],
                            "default_effort": "none",
                            "disable": {"supported": true}
                        },
                        "thinking": {
                            "supported": true,
                            "types": {
                                "enabled": {"supported": true},
                                "adaptive": {"supported": false}
                            }
                        }
                    }
                },
                {
                    "id": "gemini-3.8-flash",
                    "max_input_tokens": 200_000,
                    "max_tokens": 32_000,
                    "capabilities": {
                        "endpoints": {"messages": {"supported": true}}
                    }
                }
            ]
        })
        .to_string();

        let device_grant = json!({
            "device_code": "dev-login-1",
            "user_code": "CODE-LOGIN",
            "verification_uri": "http://127.0.0.1:9/device",
            "expires_in": 60,
            "interval": 0
        })
        .to_string();
        let userinfo = json!({"name": "Ada"}).to_string();

        let run_poll = |s: &mut Started| -> Value {
            kernel_support::assert_kernel_sites_are_loopback(s.kernel());
            s.kernel()
                .call(&Call::Json(
                    Slot::LoginBegin,
                    json!({
                        "provider": "metask",
                        "method": "device_code",
                        "open_browser": false
                    })
                    .to_string(),
                ))
                .expect("begin_login");
            let deadline = Instant::now() + Duration::from_secs(10);
            loop {
                let Ok(Reply::Json(text)) =
                    s.kernel().call(&Call::Json(Slot::LoginPoll, String::new()))
                else {
                    panic!("poll_login failed");
                };
                let v: Value = serde_json::from_str(&text).expect("poll json");
                if v["state"] == "awaiting_completion" {
                    return v;
                }
                assert_ne!(v["state"], "failed", "login failed: {v}");
                assert!(Instant::now() < deadline, "login poll timed out: {v}");
                std::thread::sleep(Duration::from_millis(20));
            }
        };

        let start_login_servers = || -> (MockProvider, MockProvider) {
            let gateway = MockProvider::start(vec![Step::Json(models_body.clone())]);
            let token = json!({
                "access_token": "at-loopback-login-1",
                "refresh_token": "rt-loopback-login-1",
                "expires_in": 3600,
                "gateway_url": gateway.origin(),
                "models_url": format!("{}/v1/models", gateway.origin())
            })
            .to_string();
            let site = MockProvider::start(vec![
                Step::Json(device_grant.clone()),
                Step::Json(token),
                Step::Json(userinfo.clone()),
            ]);
            (site, gateway)
        };

        let (site, gateway) = start_login_servers();
        let sites = kernel_support::SiteEnv::loopback(
            &site.origin(),
            &gateway.origin(),
            &kernel_support::closed_loopback_origin(),
        );
        let mut s = Boot::new().start();
        let polled = run_poll(&mut s);
        let parsed = parse_models(&polled);
        let hy4 = parsed.iter().find(|m| m.id == "hy4-flash").expect("hy4");
        assert_eq!(
            hy4.control.as_ref().expect("hy4 control").values,
            vec!["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        );
        let mimo = parsed
            .iter()
            .find(|m| m.id == "mimo-v2.6-pro")
            .expect("mimo");
        let mimo_slots = control_slots(mimo.control.as_ref().expect("mimo control"));
        assert!(
            mimo_slots
                .iter()
                .any(|s| s.label == "off" && s.value.as_deref() == Some("none")),
            "{mimo_slots:?}"
        );
        assert!(
            mimo_slots
                .iter()
                .any(|s| s.label == "on" && s.value.as_deref() == Some("medium")),
            "{mimo_slots:?}"
        );
        let gemini = parsed
            .iter()
            .find(|m| m.id == "gemini-3.8-flash")
            .expect("gemini");
        assert!(gemini.control.is_none());

        let bundle_requires_new_reasoning_catalog = |version: &str, abi_revision: u32| -> bool {
            if abi_revision >= 35 {
                return true;
            }
            let core = version.split(['-', '+']).next().unwrap_or(version);
            let mut parts = core.split('.');
            let (Some(maj), Some(min), Some(pat)) = (
                parts.next().and_then(|s| s.parse::<u32>().ok()),
                parts.next().and_then(|s| s.parse::<u32>().ok()),
                parts.next().and_then(|s| s.parse::<u32>().ok()),
            ) else {
                return false;
            };
            (maj, min, pat) >= (0, 22, 0)
        };
        assert!(!bundle_requires_new_reasoning_catalog("0.21.1", 31));
        assert!(!bundle_requires_new_reasoning_catalog("0.21.2-dev+abc", 34));
        assert!(bundle_requires_new_reasoning_catalog("0.22.0", 34));
        assert!(bundle_requires_new_reasoning_catalog("0.22.0-rc.1", 34));
        assert!(bundle_requires_new_reasoning_catalog("0.21.9", 35));

        let kernel_offered = |model_id: &str| -> Vec<String> {
            polled["models"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|m| m["id"].as_str() == Some(model_id))
                .and_then(|m| m["efforts"].as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|v| v.as_str().map(str::to_string))
                        .collect()
                })
                .unwrap_or_default()
        };
        let require_all_new_spec_levels = bundle_requires_new_reasoning_catalog(
            metacodes_tui::kernel::real::BUNDLE_VERSION,
            metacodes_tui::kernel::real::ABI_REVISION,
        );

        let mut choices_to_verify: Vec<(String, Option<String>)> = Vec::new();
        for model in &parsed {
            choices_to_verify.push((model.id.clone(), None));
            let offered_by_kernel = kernel_offered(&model.id);
            if let Some(ctrl) = &model.control {
                for slot in control_slots(ctrl) {
                    if let Some(value) = slot.value
                        && (require_all_new_spec_levels
                            || offered_by_kernel.iter().any(|v| v == &value))
                    {
                        choices_to_verify.push((model.id.clone(), Some(value)));
                    }
                }
            }
        }
        let _ = s
            .kernel()
            .call(&Call::Json(Slot::LoginCancel, String::new()));
        drop(sites);

        if require_all_new_spec_levels {
            for expected in [
                ("hy4-flash", None),
                ("hy4-flash", Some("none")),
                ("hy4-flash", Some("minimal")),
                ("hy4-flash", Some("low")),
                ("hy4-flash", Some("medium")),
                ("hy4-flash", Some("high")),
                ("hy4-flash", Some("xhigh")),
                ("hy4-flash", Some("max")),
                ("mimo-v2.6-pro", None),
                ("mimo-v2.6-pro", Some("none")),
                ("mimo-v2.6-pro", Some("medium")),
                ("gemini-3.8-flash", None),
            ] {
                assert!(
                    choices_to_verify
                        .iter()
                        .any(|(m, e)| m == expected.0 && e.as_deref() == expected.1),
                    "missing required 0.22+ choice {expected:?} in {choices_to_verify:?}"
                );
            }
        } else {
            assert!(
                choices_to_verify.len() >= 5,
                "expected offered levels: {choices_to_verify:?}"
            );
        }
        for (model_id, effort) in choices_to_verify {
            let (site, gateway) = start_login_servers();
            let _sites = kernel_support::SiteEnv::loopback(
                &site.origin(),
                &gateway.origin(),
                &kernel_support::closed_loopback_origin(),
            );
            let mut s = Boot::new().start();
            let _ = run_poll(&mut s);
            let req = json!({
                "action": "store",
                "model": model_id,
                "effort": effort,
            })
            .to_string();
            let completed = s.kernel().call(&Call::Json(Slot::LoginComplete, req));
            assert!(
                completed.is_ok(),
                "complete_login store rejected ({model_id}, {effort:?}): {completed:?}"
            );
            let finished = s.kernel().call(&Call::Json(
                Slot::LoginComplete,
                json!({ "action": "finish" }).to_string(),
            ));
            assert!(
                finished.is_ok(),
                "complete_login finish rejected ({model_id}, {effort:?}): {finished:?}"
            );
            let auth_path = s.boot.sandbox.state.join("auth.json");
            let auth_text = std::fs::read_to_string(&auth_path)
                .unwrap_or_else(|e| panic!("read {}: {e}", auth_path.display()));
            let stored: Value = serde_json::from_str(&auth_text).expect("auth.json json");
            assert_eq!(
                stored["selected_model"].as_str(),
                Some(model_id.as_str()),
                "stored auth.json for ({model_id}, {effort:?}): {stored}"
            );
            match effort.as_deref() {
                Some(expected) => assert_eq!(
                    stored["reasoning_effort"].as_str(),
                    Some(expected),
                    "stored auth.json for ({model_id}, {effort:?}): {stored}"
                ),
                None => assert!(
                    stored.get("reasoning_effort").is_none_or(Value::is_null),
                    "expected omitted/null reasoning_effort for ({model_id}, None): {stored}"
                ),
            }
        }
    });
}

fn kernel_binds_chat_only_metask_models(version: &str) -> bool {
    let core = version.split(['-', '+']).next().unwrap_or(version);
    let parts: Vec<u32> = core.split('.').filter_map(|s| s.parse().ok()).collect();
    matches!(parts.as_slice(), [maj, min, pat] if (*maj, *min, *pat) >= (0, 22, 1))
}

fn bundle_predates_1559() -> bool {
    let version = metacodes_tui::kernel::real::BUNDLE_VERSION;
    if kernel_binds_chat_only_metask_models(version) {
        return false;
    }
    kernel_support::record_skip(
        kernel_support::SkipKind::Version,
        &format!(
            "AgentCore {version} predates #1559 (cold offers read the kept Metask list, the sign-in lists Chat-only models)"
        ),
    );
    true
}

#[test]
fn the_1559_kernel_is_any_agentcore_from_0_22_1_on() {
    assert!(!kernel_binds_chat_only_metask_models("0.22.0"));
    assert!(!kernel_binds_chat_only_metask_models("0.21.9"));
    assert!(kernel_binds_chat_only_metask_models(
        "0.22.1-dev+5df6693bcbfa"
    ));
    assert!(kernel_binds_chat_only_metask_models("0.22.1"));
    assert!(kernel_binds_chat_only_metask_models("0.23.0"));
}

const FLASH_NICE: &str = "GLM-5.3-Flash-Nice";

fn chat_only_models(messages_endpoint: &str) -> String {
    format!(
        r#"{{"data":[{{"id":"{FLASH_NICE}","max_tokens":2048,"max_input_tokens":204798,"capabilities":{{"endpoints":{{{messages_endpoint}"responses":{{"supported":false}},"chat_completions":{{"supported":true}}}}}}}},{{"id":"glm-5.3","max_tokens":8192,"max_input_tokens":200000,"capabilities":{{"endpoints":{{"messages":{{"supported":true}},"chat_completions":{{"supported":true}}}}}}}}]}}"#
    )
}

fn chat_only_listings() -> [(&'static str, String); 3] {
    [
        (
            "messages false",
            chat_only_models(r#""messages":{"supported":false},"#),
        ),
        ("messages missing", chat_only_models("")),
        (
            "messages unknown",
            chat_only_models(r#""messages":{"supported":"unknown"},"#),
        ),
    ]
}

fn signed_in_on(listing: &str) -> Boot {
    let mut boot = Boot::new();
    boot.provider = MockProvider::start(vec![
        Step::Json(listing.to_string()),
        Step::Text("ok".into()),
        Step::Text("ok".into()),
        Step::Text("ok".into()),
    ]);
    let session = signed_in_to(&boot.provider).to_string();
    boot.file("oauth/metask.json", &session)
}

fn messages_requests(gateway: &MockProvider) -> usize {
    gateway
        .seen()
        .iter()
        .filter(|h| h.path.ends_with("/v1/messages"))
        .count()
}

fn restart_cold(s: Started) -> Started {
    let Started {
        boot,
        kernel,
        inbox,
    } = s;
    drop(kernel);
    drop(inbox);
    boot.start()
}

fn chat_offer(s: &mut Started) -> Value {
    s.offers("metask")
        .into_iter()
        .find(|o| o["model"] == FLASH_NICE)
        .expect("the chat-only model is offered")
}

fn expect_chat_turn(s: &mut Started, case: &str) {
    let (head, body) = s.first_request();
    assert_eq!(head.path, "/v1/chat/completions", "{case}");
    assert_eq!(body["model"], FLASH_NICE, "{case}");
    assert!(carries(&head, "tok-session-8888"), "{case}: {head:?}");
    assert_eq!(messages_requests(&s.boot.provider), 0, "{case}");
}

#[test]
fn a_chat_only_metask_model_chosen_at_sign_in_goes_to_chat_completions_after_a_cold_start() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        for (case, listing) in chat_only_listings() {
            let mut s = signed_in_on(&listing)
                .file(
                    "auth.json",
                    &json!({ "selected_model": FLASH_NICE }).to_string(),
                )
                .start();
            refresh(&mut s);
            let mut s = restart_cold(s);
            let route = s.kernel().route_summary().expect("route");
            assert_eq!(route.model, FLASH_NICE, "{case}");
            expect_chat_turn(&mut s, case);
        }
    });
}

#[test]
fn a_chat_only_metask_default_chosen_in_model_goes_to_chat_completions_after_a_cold_start() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let listing = chat_only_listings()[0].1.clone();
        for (model, path, other) in [
            (FLASH_NICE, "/v1/chat/completions", "/v1/messages"),
            ("glm-5.3", "/v1/messages", "/v1/chat/completions"),
        ] {
            let mut s = signed_in_on(&listing)
                .file(
                    "auth.json",
                    &json!({ "selected_model": "glm-5.3" }).to_string(),
                )
                .start();
            refresh(&mut s);
            let offer = s
                .offers("metask")
                .into_iter()
                .find(|o| {
                    o["model"] == model
                        && (model == FLASH_NICE || o["protocol"] == "anthropic_messages")
                })
                .expect("the model is offered");
            let mut commit = pick(&offer);
            commit.scope = Scope::Global;
            s.kernel().select_offer(&commit).expect("select");
            let stored = std::fs::read_to_string(s.boot.sandbox.state.join("config.json"))
                .expect("config written");
            s.boot.files.retain(|(name, _)| name != "auth.json");
            s.boot.files.push(("config.json".into(), stored));
            let mut s = restart_cold(s);
            let route = s.kernel().route_summary().expect("route");
            assert_eq!(route.model, model);
            let (head, body) = s.first_request();
            assert_eq!(head.path, path, "{model}");
            assert_eq!(body["model"], model);
            assert_eq!(
                s.boot
                    .provider
                    .seen()
                    .iter()
                    .filter(|h| h.path.ends_with(other))
                    .count(),
                0,
                "{model}"
            );
        }
    });
}

#[test]
fn switching_to_a_chat_only_metask_model_in_the_session_sends_the_next_turn_to_chat_completions() {
    locked(|| {
        let listing = chat_only_listings()[0].1.clone();
        let mut s = signed_in_on(&listing)
            .file(
                "auth.json",
                &json!({ "selected_model": "glm-5.3" }).to_string(),
            )
            .start();
        refresh(&mut s);
        let offer = chat_offer(&mut s);
        s.kernel().select_offer(&pick(&offer)).expect("select");
        expect_chat_turn(&mut s, "session switch");
    });
}

fn choose_at_sign_in(s: &mut Started, model: &str) {
    s.kernel()
        .call(&Call::Json(
            Slot::LoginBegin,
            json!({"provider": "metask", "method": "stored_session", "open_browser": false})
                .to_string(),
        ))
        .expect("begin the stored sign-in's model choice");
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let Ok(Reply::Json(text)) = s.kernel().call(&Call::Json(Slot::LoginPoll, String::new()))
        else {
            panic!("poll_login failed");
        };
        let polled: Value = serde_json::from_str(&text).expect("poll json");
        if polled["state"] == "awaiting_completion" {
            let offered: Vec<&str> = polled["models"]
                .as_array()
                .expect("the sign-in lists its models")
                .iter()
                .filter_map(|m| m["id"].as_str())
                .collect();
            assert!(offered.contains(&model), "{model} is not offered: {polled}");
            break;
        }
        assert_ne!(polled["state"], "failed", "{polled}");
        assert!(Instant::now() < deadline, "{polled}");
        std::thread::sleep(Duration::from_millis(20));
    }
    let chosen = s.kernel().call(&Call::Json(
        Slot::LoginComplete,
        json!({"action": "choose", "model": model, "effort": null}).to_string(),
    ));
    assert!(chosen.is_ok(), "choosing {model} was refused: {chosen:?}");
    let stored: Value = serde_json::from_str(
        &std::fs::read_to_string(s.boot.sandbox.state.join("auth.json")).expect("auth.json"),
    )
    .expect("auth.json json");
    assert_eq!(stored["selected_model"], model);
}

#[test]
fn a_chat_only_metask_model_chosen_in_the_sign_in_chooser_is_stored_and_sent_to_chat_completions() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let listing = chat_only_listings()[0].1.clone();
        for (model, path) in [
            (FLASH_NICE, "/v1/chat/completions"),
            ("glm-5.3", "/v1/messages"),
        ] {
            let mut s = signed_in_on(&listing).start();
            refresh(&mut s);
            choose_at_sign_in(&mut s, model);
            let stored =
                std::fs::read_to_string(s.boot.sandbox.state.join("auth.json")).expect("auth.json");
            s.boot.files.push(("auth.json".into(), stored));
            let mut s = restart_cold(s);
            let route = s.kernel().route_summary().expect("route");
            assert_eq!(route.model, model);
            let (head, body) = s.first_request();
            assert_eq!(head.path, path, "{model}");
            assert_eq!(body["model"], model);
            let other = if path == "/v1/messages" {
                "/v1/chat/completions"
            } else {
                "/v1/messages"
            };
            assert_eq!(
                s.boot
                    .provider
                    .seen()
                    .iter()
                    .filter(|h| h.path.ends_with(other))
                    .count(),
                0,
                "{model}"
            );
        }
    });
}

fn relay_and_skewed(origin: &str) -> String {
    json!({"custom_providers": {
        "relay": {
            "display_name": "House relay",
            "env_aliases": [{"name": "RELAY_API_KEY", "kind": "api_key", "canonical": true}],
            "channels": [{"id": "primary", "base_url": format!("{origin}/v1"), "protocol": {"wire": "openai_chat"}}],
            "models": [{"request_model_id": "relay-pro"}]
        },
        "skewed": {
            "display_name": "Skewed relay",
            "env_aliases": [{"name": "SKEWED_API_KEY", "kind": "api_key", "canonical": true}],
            "channels": [{"id": "primary", "base_url": format!("{origin}/skewed"), "protocol": {"wire": "openai_responses", "path_suffix": "/chat/completions"}}],
            "models": [{"request_model_id": "skewed-model"}]
        }
    }})
    .to_string()
}

#[test]
fn a_session_whose_base_url_ends_in_another_protocols_endpoint_is_refused_with_both_protocols() {
    if kernel_support::skip_below_abi_revision(36) {
        return;
    }
    locked(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("ok".into())]);
        let origin = provider.origin();
        for (kind, path, endpoint, selected) in [
            (
                "openai",
                "/v1/responses",
                "OpenAI Responses",
                "OpenAI Chat Completions",
            ),
            (
                "anthropic",
                "/v1/chat/completions",
                "OpenAI Chat Completions",
                "Anthropic Messages",
            ),
        ] {
            let mut config = kernel_support::config(&sandbox, &provider);
            config.provider = metacodes_tui::kernel::real::Provider::parse(kind).expect("provider");
            config.base_url = format!("{origin}{path}");
            let (sink, _inbox) = kernel_support::channel_sink();
            let Err(err) = RealKernel::start(config, sink) else {
                panic!("a {kind} Session at {path} was created");
            };
            assert_eq!(
                metacodes_tui::kernel::real::status_name(err.status),
                "InvalidArgument",
                "{err}"
            );
            let diagnostic = format!(
                "base_url ends in the {endpoint} endpoint path, but provider_kind_code and protocol_kind_code select {selected}"
            );
            assert!(err.detail.contains(&diagnostic), "{err}");
        }
        assert!(provider.seen().is_empty());
    });
}

#[test]
fn a_route_switch_to_another_protocols_endpoint_is_refused_and_the_session_keeps_its_route() {
    if kernel_support::skip_below_abi_revision(36) {
        return;
    }
    locked(|| {
        let mut boot = Boot::new()
            .env("RELAY_API_KEY", "sk-workspace-4444")
            .env("SKEWED_API_KEY", "sk-stored-new-7777");
        let origin = boot.provider.origin();
        boot.flags.provider = Some("relay".into());
        boot.flags.model = Some("relay-pro".into());
        boot.flags.reasoning_effort = Some("high".into());
        let mut s = boot.file("config.json", &relay_and_skewed(&origin)).start();
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/chat/completions");
        assert_eq!(body["model"], "relay-pro");
        assert_eq!(body["reasoning_effort"], "high");

        let offer = s.offers("skewed").into_iter().next().expect("skewed offer");
        assert_eq!(offer["protocol"], "openai_responses");
        let commit = Commit {
            offer_id: offer["offer_id"].as_str().unwrap().to_string(),
            revision: offer["revision"].as_u64().unwrap_or(0),
            display_name: "skewed-model".into(),
            controls: Vec::new(),
            effort_label: None,
            scope: Scope::Session,
        };
        let refused = s
            .kernel()
            .select_offer(&commit)
            .expect_err("the skewed route was taken");
        assert!(
            refused.contains("base_url ends in the OpenAI Chat Completions endpoint path, but provider_kind_code and protocol_kind_code select OpenAI Responses"),
            "{refused}"
        );
        no_secret_in(&refused);
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.provider, "relay");
        assert_eq!(route.model, "relay-pro");

        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/chat/completions");
        assert!(carries(&head, "sk-workspace-4444"), "{head:?}");
        assert!(leaks(&head, &body, "sk-workspace-4444").is_empty());
        assert_eq!(body["model"], "relay-pro");
        assert_eq!(body["reasoning_effort"], "high");
        assert!(
            s.boot
                .provider
                .seen()
                .iter()
                .all(|h| !h.path.starts_with("/skewed"))
        );
    });
}

fn on_openai(protocol: metacodes_tui::route::OpenAiProtocol) -> Boot {
    let mut boot = Boot::new();
    let origin = boot.provider.origin();
    boot.flags = Flags {
        provider: Some("openai".into()),
        model: Some("gpt-4o".into()),
        api_key: Some(Secret::new("sk-flag-1111")),
        base_url: Some(format!("{origin}/v1")),
        openai_protocol: Some(protocol),
        ..Flags::default()
    };
    boot
}

#[test]
fn the_openai_protocol_flag_sends_the_turn_on_that_wire() {
    use metacodes_tui::route::OpenAiProtocol;
    locked(|| {
        for (protocol, path, field) in [
            (OpenAiProtocol::Responses, "/v1/responses", "input"),
            (
                OpenAiProtocol::ChatCompletions,
                "/v1/chat/completions",
                "messages",
            ),
        ] {
            let mut s = on_openai(protocol).start();
            let (head, body) = s.first_request();
            assert_eq!(head.path, path, "{protocol:?}");
            assert!(body.get(field).is_some(), "{protocol:?}: {body}");
            assert!(carries(&head, "sk-flag-1111"), "{head:?}");
            shows_no_secret(s.kernel());
        }
    });
}

#[test]
fn the_openai_protocol_flag_wins_over_the_variable_on_the_wire() {
    use metacodes_tui::route::OpenAiProtocol;
    locked(|| {
        let mut s = on_openai(OpenAiProtocol::ChatCompletions)
            .env("METACODES_OPENAI_PROTOCOL", "responses")
            .start();
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/chat/completions");
        assert!(body.get("messages").is_some(), "{body}");
        let mut boot = on_openai(OpenAiProtocol::ChatCompletions)
            .env("METACODES_OPENAI_PROTOCOL", "responses");
        boot.flags.openai_protocol = None;
        let mut s = boot.start();
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/responses");
        assert!(body.get("input").is_some(), "{body}");
    });
}

#[test]
fn metask_on_chat_completions_sends_the_turn_to_its_chat_endpoint() {
    use metacodes_tui::route::OpenAiProtocol;
    locked(|| {
        let mut boot = Boot::new();
        let origin = boot.provider.origin();
        boot.flags = Flags {
            provider: Some("metask".into()),
            model: Some("flag-model".into()),
            api_key: Some(Secret::new("sk-flag-1111")),
            base_url: Some(origin),
            openai_protocol: Some(OpenAiProtocol::ChatCompletions),
            ..Flags::default()
        };
        let mut s = boot.start();
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/chat/completions");
        assert_eq!(body["model"], "flag-model");
        assert!(body.get("messages").is_some(), "{body}");
        assert!(carries(&head, "sk-flag-1111"), "{head:?}");
    });
}

#[test]
fn metask_on_the_responses_wire_stops_the_start() {
    use metacodes_tui::route::OpenAiProtocol;
    locked(|| {
        let mut boot = Boot::new()
            .aimed_at_mock()
            .env("METASK_API_KEY", "sk-shell-metask-2222");
        boot.flags.provider = Some("metask".into());
        boot.flags.openai_protocol = Some(OpenAiProtocol::Responses);
        let s = boot.start();
        let Err(err) = s.kernel else {
            panic!("the start was not refused");
        };
        assert_eq!(
            err.detail,
            "Metask exposes the OpenAI chat/completions route, not Responses API"
        );
        assert!(s.boot.provider.seen().is_empty());
    });
}

fn metask_key_and_sign_in(
    precedence: Option<metacodes_tui::route::credentials::AuthPrecedence>,
) -> Boot {
    let boot = Boot::new();
    let gateway = boot.provider.origin();
    let expires = metacodes_tui::route::start::now_seconds() + 3600;
    let mut boot = boot
        .aimed_at_mock()
        .env("METASK_API_KEY", "sk-shell-metask-2222")
        .file(
            "oauth/metask.json",
            &json!({
                "schema_version": 1,
                "access_token": "tok-session-8888",
                "refresh_token": "refresh",
                "expires_at": expires,
                "gateway_url": gateway,
            })
            .to_string(),
        );
    boot.flags.provider = Some("metask".into());
    boot.flags.model = Some("session-model".into());
    boot.flags.auth_precedence = precedence;
    boot
}

#[test]
fn the_auth_precedence_flag_decides_between_the_metask_key_and_the_sign_in() {
    use metacodes_tui::route::credentials::AuthPrecedence;
    locked(|| {
        for (precedence, env, wanted, origin) in [
            (None, None, "sk-shell-metask-2222", Origin::Metask),
            (
                Some(AuthPrecedence::OAuthFirst),
                None,
                "tok-session-8888",
                Origin::MetaskSignIn,
            ),
            (
                Some(AuthPrecedence::OAuthFirst),
                Some("api-key-first"),
                "tok-session-8888",
                Origin::MetaskSignIn,
            ),
            (
                Some(AuthPrecedence::ApiKeyFirst),
                Some("oauth-first"),
                "sk-shell-metask-2222",
                Origin::Metask,
            ),
            (
                None,
                Some("oauth-first"),
                "tok-session-8888",
                Origin::MetaskSignIn,
            ),
        ] {
            let mut boot = metask_key_and_sign_in(precedence);
            if let Some(value) = env {
                boot = boot.env("METACODES_AUTH_PRECEDENCE", value);
            }
            let mut s = boot.start();
            let route = s.kernel().route_summary().expect("route");
            assert_eq!(route.origin, origin, "{precedence:?} {env:?}");
            let (head, body) = s.first_request();
            assert!(carries(&head, wanted), "{precedence:?} {env:?}: {head:?}");
            assert!(
                leaks(&head, &body, wanted).is_empty(),
                "{precedence:?} {env:?}"
            );
        }
    });
}

#[test]
fn a_login_keeps_a_route_the_openai_protocol_moved_to_another_wire() {
    use metacodes_tui::route::OpenAiProtocol;
    locked(|| {
        let mut boot = on_openai(OpenAiProtocol::ChatCompletions)
            .file("keys/openai.json", r#"{"key":"sk-stored-old-6666"}"#);
        boot.flags.api_key = None;
        let mut s = boot.start();
        let (head, _) = s.first_request();
        assert_eq!(head.path, "/v1/chat/completions");
        assert!(carries(&head, "sk-stored-old-6666"));
        write(
            &s.boot.sandbox.state.join("keys/openai.json"),
            r#"{"key":"sk-stored-new-7777"}"#,
        );
        assert!(s.kernel().adopt_login("openai").expect("adopt"));
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/chat/completions");
        assert!(carries(&head, "sk-stored-new-7777"), "{head:?}");
        assert_eq!(body["model"], "gpt-4o");
    });
}

fn house_messages(origin: &str, with_openai: bool) -> String {
    let openai = if with_openai {
        format!(
            r#", {{"id": "openai", "base_url": "{origin}/relay/v1", "protocol": "openai_chat"}}"#
        )
    } else {
        String::new()
    };
    format!(
        r#"{{"custom_providers": {{"house-messages": {{
  "display_name": "House messages",
  "credential_kinds": ["api_key"],
  "env_aliases": [{{"name": "HOUSE_MESSAGES_KEY", "kind": "api_key", "canonical": true}}],
  "channels": [{{"id": "anthropic", "base_url": "{origin}", "protocol": "anthropic_messages"}}{openai}],
  "models": [{{"request_model_id": "house-model", "display_name": "House model"}}]}}}}}}"#
    )
}

fn on_house_messages(with_openai: bool, channel: Option<&str>) -> Boot {
    let boot = Boot::new();
    let origin = boot.provider.origin();
    let mut boot = boot
        .env("HOUSE_MESSAGES_KEY", "sk-workspace-4444")
        .file("config.json", &house_messages(&origin, with_openai));
    boot.flags = Flags {
        provider: Some("house-messages".into()),
        model: Some("house-model".into()),
        channel: channel.map(str::to_string),
        openai_protocol: Some(metacodes_tui::route::OpenAiProtocol::ChatCompletions),
        ..Flags::default()
    };
    boot
}

#[test]
fn an_openai_protocol_on_a_messages_provider_moves_the_session_to_its_openai_route_and_says_so() {
    locked(|| {
        let mut plain = on_house_messages(true, None);
        plain.flags.openai_protocol = None;
        let mut s = plain.start();
        let (head, _) = s.first_request();
        assert_eq!(head.path, "/v1/messages");
        assert!(s.kernel().session_info().notices.is_empty());

        let mut s = on_house_messages(true, None).start();
        let origin = s.boot.provider.origin();
        let notices = s.kernel().session_info().notices;
        assert_eq!(
            notices,
            vec![format!(
                "the OpenAI protocol chat_completions moves House messages from its Anthropic Messages route to its OpenAI route: {origin}/relay/v1/chat/completions"
            )]
        );
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/relay/v1/chat/completions");
        assert_eq!(body["model"], "house-model");
        assert!(body.get("messages").is_some(), "{body}");
        assert!(carries(&head, "sk-workspace-4444"), "{head:?}");
    });
}

#[test]
fn an_openai_protocol_on_a_messages_provider_without_an_openai_route_or_beside_its_channel_stops_the_start()
 {
    locked(|| {
        for (with_openai, channel, want) in [
            (
                false,
                None,
                "the OpenAI protocol chat_completions (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route, and House messages has none: its route speaks Anthropic Messages. Drop the protocol, or choose a provider with an OpenAI route.",
            ),
            (
                true,
                Some("anthropic"),
                "--channel or --offer chose the Anthropic Messages route of House messages, and the OpenAI protocol chat_completions (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route. Drop one of them, or choose its OpenAI route: --channel openai",
            ),
        ] {
            let s = on_house_messages(with_openai, channel).start();
            let Err(err) = s.kernel else {
                panic!("the start was not refused: {with_openai} {channel:?}");
            };
            assert_eq!(err.detail, want);
            assert!(s.boot.provider.seen().is_empty());
        }
    });
}

const STALE_MESSAGES_LISTING: &str = r#"{"data":[{"id":"GLM-5.3-Flash-Nice","max_tokens":2048,"max_input_tokens":204798,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":false}}}},{"id":"glm-5.3","max_tokens":8192,"max_input_tokens":200000,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}}}}]}"#;
const UNSUPPORTED_MESSAGES: &str = r#"{"error":{"code":"unsupported_endpoint","message":"model GLM-5.3-Flash-Nice is not served on /v1/messages","type":"invalid_request_error"}}"#;

fn moved_to_chat_completions() -> Started {
    moved_to_chat_completions_after(|_| {})
}

fn moved_to_chat_completions_after(before_the_turn: impl FnOnce(&mut Started)) -> Started {
    let mut boot = Boot::new();
    let current = chat_only_listings()[0].1.clone();
    let mut script = vec![
        Step::Json(STALE_MESSAGES_LISTING.into()),
        Step::Status(400, UNSUPPORTED_MESSAGES.into()),
        Step::Json(current),
    ];
    script.extend(vec![Step::Text("ok".into()); 8]);
    boot.provider = MockProvider::start(script);
    let session = signed_in_to(&boot.provider).to_string();
    let mut s = boot
        .file("oauth/metask.json", &session)
        .file(
            "auth.json",
            &json!({ "selected_model": FLASH_NICE }).to_string(),
        )
        .start();
    refresh(&mut s);
    let mut s = restart_cold(s);
    let route = s.kernel().route_summary().expect("route");
    assert!(route.endpoint.ends_with("/v1/messages"), "{route:?}");
    before_the_turn(&mut s);
    s.kernel().run_input("hello").expect("run");
    s.inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
    let paths: Vec<String> = s
        .boot
        .provider
        .seen()
        .iter()
        .map(|h| h.path.clone())
        .collect();
    assert_eq!(
        paths,
        [
            "/v1/models",
            "/v1/messages",
            "/v1/models",
            "/v1/chat/completions"
        ],
        "{paths:?}"
    );
    s
}

fn moved_notices(s: &Started) -> Vec<String> {
    s.inbox
        .seen
        .iter()
        .filter_map(|m| match m {
            KernelMsg::Event(metacodes_tui::kernel::CoreEvent::Notification(n)) => {
                Some(n.message.clone())
            }
            _ => None,
        })
        .collect()
}

fn expect_moved_turn(s: &mut Started, token: &str, case: &str) {
    let (head, body) = s.first_request();
    assert_eq!(head.path, "/v1/chat/completions", "{case}");
    assert_eq!(body["model"], FLASH_NICE, "{case}");
    assert!(carries(&head, token), "{case}: {head:?}");
    assert_eq!(messages_requests(&s.boot.provider), 1, "{case}");
}

#[test]
fn a_metask_route_the_kernel_moves_to_chat_completions_is_announced_and_followed() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let mut s = moved_to_chat_completions();
        let notices = moved_notices(&s);
        assert_eq!(notices.len(), 1, "{notices:?}");
        assert!(
            notices[0].contains("Chat Completions, not Messages"),
            "{notices:?}"
        );
        assert!(s.kernel().run_finished(), "the TUI follows the moved route");
        assert_eq!(switched_notices(&mut s), [SWITCHED_FLASH]);
        let route = s.kernel().route_summary().expect("route");
        assert_eq!(route.model, FLASH_NICE);
        assert!(
            route.endpoint.ends_with("/v1/chat/completions"),
            "{route:?}"
        );
        let bound: Value =
            serde_json::from_str(&metacodes_tui::app::calls::bound_route(s.kernel())).unwrap();
        assert!(
            bound["endpoint"]
                .as_str()
                .is_some_and(|e| e.ends_with("/v1/chat/completions")),
            "{bound}"
        );
        assert!(!s.kernel().run_finished(), "the route is followed once");
        expect_moved_turn(&mut s, "tok-session-8888", "next turn");
        assert_eq!(switched_notices(&mut s), Vec::<String>::new(), "said once");
    });
}

#[test]
fn a_new_session_after_the_move_to_chat_completions_starts_on_chat_completions() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let mut s = moved_to_chat_completions();
        s.kernel().run_finished();
        s.kernel().new_session().expect("new session");
        expect_moved_turn(&mut s, "tok-session-8888", "new session");
    });
}

#[test]
fn a_renewed_sign_in_after_the_move_to_chat_completions_stays_on_chat_completions() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let mut s = moved_to_chat_completions();
        s.kernel().run_finished();
        let mut renewed = signed_in_to(&s.boot.provider);
        renewed["access_token"] = json!("tok-renewed-1212");
        write(
            &s.boot.sandbox.state.join("oauth").join("metask.json"),
            &renewed.to_string(),
        );
        expect_moved_turn(&mut s, "tok-renewed-1212", "renewed sign-in");
    });
}

#[test]
fn a_model_used_for_one_turn_after_the_move_goes_back_to_chat_completions() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let mut s = moved_to_chat_completions();
        s.kernel().run_finished();
        let offer = s
            .offers("metask")
            .into_iter()
            .find(|o| o["model"] == "glm-5.3" && o["protocol"] == "anthropic_messages")
            .expect("glm-5.3 on Messages");
        let mut commit = pick(&offer);
        commit.scope = Scope::Once;
        s.kernel().select_offer(&commit).expect("select once");
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/messages");
        assert_eq!(body["model"], "glm-5.3");
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/chat/completions", "{head:?}");
        assert_eq!(body["model"], FLASH_NICE);
        assert_eq!(messages_requests(&s.boot.provider), 2);
    });
}

#[test]
fn an_effort_used_for_the_turn_that_moved_to_chat_completions_goes_back_on_chat_completions() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let mut s = moved_to_chat_completions_after(|s| {
            let offer = s
                .offers("metask")
                .into_iter()
                .find(|o| o["model"] == FLASH_NICE)
                .expect("the stale Messages offer");
            assert_eq!(offer["protocol"], "anthropic_messages");
            let mut commit = pick(&offer);
            commit.scope = Scope::Once;
            commit.controls = vec![("reasoning_effort".into(), "low".into())];
            s.kernel().select_offer(&commit).expect("select once");
        });
        assert!(s.kernel().run_finished());
        let route = s.kernel().route_summary().expect("route");
        assert!(
            route.endpoint.ends_with("/v1/chat/completions"),
            "{route:?}"
        );
        assert_eq!(route.effort, None);
        expect_moved_turn(&mut s, "tok-session-8888", "after the one turn");
    });
}

fn switched_notices(s: &mut Started) -> Vec<String> {
    let mut notices = s.kernel().take_notices();
    let seen = s.inbox.seen.len();
    notices.extend(s.inbox.drain()[seen..].iter().filter_map(|m| match m {
        KernelMsg::Warning(text) => Some(text.clone()),
        _ => None,
    }));
    notices.retain(|text| text.starts_with("Switched "));
    notices
}

const SWITCHED_FLASH: &str =
    "Switched GLM-5.3-Flash-Nice to Chat Completions: the Metask gateway now offers it only there.";

fn turn_with_a_push_notification(
    bound_on: &str,
    listed_later: Option<&str>,
    model: &str,
) -> Started {
    let mut boot = Boot::new();
    let mut script = vec![Step::Json(bound_on.into())];
    script.extend(listed_later.map(|later| Step::Json(later.into())));
    script.push(Step::Tool(
        "PushNotification".into(),
        json!({ "message": "the build finished" }),
    ));
    script.extend(vec![Step::Text("ok".into()); 4]);
    boot.provider = MockProvider::start(script);
    let session = signed_in_to(&boot.provider).to_string();
    let mut s = boot
        .file("oauth/metask.json", &session)
        .file("auth.json", &json!({ "selected_model": model }).to_string())
        .start();
    refresh(&mut s);
    let mut s = restart_cold(s);
    if listed_later.is_some() {
        refresh(&mut s);
    }
    let before = s.kernel().route_summary().expect("route");
    assert!(before.endpoint.ends_with("/v1/messages"), "{before:?}");
    s.kernel().run_input("hello").expect("run");
    s.inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
    s
}

#[test]
fn a_push_notification_in_the_turn_leaves_a_route_the_list_still_offers_on_messages() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let current = chat_only_listings()[0].1.clone();
        for (case, listing, model) in [
            ("stale list", STALE_MESSAGES_LISTING.to_string(), FLASH_NICE),
            ("model on both wires", current, "glm-5.3"),
        ] {
            let mut s = turn_with_a_push_notification(&listing, None, model);
            let notices = moved_notices(&s);
            assert_eq!(notices, ["the build finished"], "{case}");
            assert!(!s.kernel().run_finished(), "{case}");
            let route = s.kernel().route_summary().expect("route");
            assert_eq!(route.model, model, "{case}");
            assert!(
                route.endpoint.ends_with("/v1/messages"),
                "{case}: {route:?}"
            );
            assert_eq!(switched_notices(&mut s), Vec::<String>::new(), "{case}");
            let (head, body) = s.first_request();
            assert_eq!(head.path, "/v1/messages", "{case}");
            assert_eq!(body["model"], model, "{case}");
        }
    });
}

#[test]
fn a_push_notification_with_a_list_offering_the_model_on_chat_completions_only_switches_and_says_why()
 {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let current = chat_only_listings()[0].1.clone();
        let mut s =
            turn_with_a_push_notification(STALE_MESSAGES_LISTING, Some(&current), FLASH_NICE);
        assert_eq!(moved_notices(&s), ["the build finished"]);
        assert!(s.kernel().run_finished());
        let route = s.kernel().route_summary().expect("route");
        assert!(
            route.endpoint.ends_with("/v1/chat/completions"),
            "{route:?}"
        );
        assert_eq!(switched_notices(&mut s), [SWITCHED_FLASH]);
        assert!(!s.kernel().run_finished());
        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/chat/completions");
        assert_eq!(body["model"], FLASH_NICE);
        assert_eq!(switched_notices(&mut s), Vec::<String>::new(), "said once");
    });
}

#[test]
fn a_move_the_session_cannot_switch_to_keeps_both_routes_says_so_and_is_tried_again() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let mut s = moved_to_chat_completions_after(|s| {
            let offer = s
                .offers("metask")
                .into_iter()
                .find(|o| o["model"] == FLASH_NICE)
                .expect("the stale Messages offer");
            let mut commit = pick(&offer);
            commit.scope = Scope::Once;
            commit.controls = vec![("reasoning_effort".into(), "low".into())];
            s.kernel().select_offer(&commit).expect("select once");
        });
        let oauth = s.boot.sandbox.state.join("oauth").join("metask.json");
        let mut refused = signed_in_to(&s.boot.provider);
        refused["access_token"] = json!("tok refused-1313");
        write(&oauth, &refused.to_string());
        s.kernel().run_finished();
        let route = s.kernel().route_summary().expect("route");
        assert!(route.endpoint.ends_with("/v1/messages"), "{route:?}");
        assert_eq!(
            route.effort, None,
            "the one-turn route went back to the one before it"
        );
        let notices = s.kernel().take_notices();
        assert_eq!(notices.len(), 1, "{notices:?}");
        assert!(
            notices[0].contains("could not switch") && notices[0].contains("tried again"),
            "{notices:?}"
        );

        let mut renewed = signed_in_to(&s.boot.provider);
        renewed["access_token"] = json!("tok-renewed-1212");
        write(&oauth, &renewed.to_string());
        assert!(s.kernel().run_finished(), "the move is tried again");
        let route = s.kernel().route_summary().expect("route");
        assert!(
            route.endpoint.ends_with("/v1/chat/completions"),
            "{route:?}"
        );
        assert_eq!(route.effort, None);
        assert_eq!(switched_notices(&mut s), [SWITCHED_FLASH]);
        expect_moved_turn(&mut s, "tok-renewed-1212", "after the retry");
    });
}

#[test]
fn a_move_whose_offer_cannot_be_bound_yet_is_tried_again() {
    if bundle_predates_1559() {
        return;
    }
    locked(|| {
        let mut s = moved_to_chat_completions();
        let oauth = s.boot.sandbox.state.join("oauth").join("metask.json");
        let stored = std::fs::read_to_string(&oauth).expect("sign-in file");
        std::fs::remove_file(&oauth).expect("remove the sign-in");
        assert!(!s.kernel().run_finished());
        let route = s.kernel().route_summary().expect("route");
        assert!(route.endpoint.ends_with("/v1/messages"), "{route:?}");
        write(&oauth, &stored);
        assert!(s.kernel().run_finished(), "the move is tried again");
        expect_moved_turn(&mut s, "tok-session-8888", "after the retry");
    });
}

fn drive_retired_refresh(s: &mut Started, state: &mut metacodes_tui::app::UiState) {
    let ask = s.kernel().refresh_offers().expect("refresh offers");
    state.offers_awaited = metacodes_tui::app::gateway_list::Awaited::Answer(ask);
    let msg = s
        .inbox
        .wait_for(|m| matches!(m, KernelMsg::OffersRefreshed { .. }));
    let mut queue = std::collections::VecDeque::from(metacodes_tui::app::dispatch(
        state,
        metacodes_tui::app::Event::Kernel(msg),
        state.clock,
    ));
    while let Some(effect) = queue.pop_front() {
        if let metacodes_tui::app::Effect::Kernel(ask) = effect {
            let ev = metacodes_tui::app::calls::perform(s.kernel(), ask);
            for next in metacodes_tui::app::dispatch(state, ev, state.clock) {
                queue.push_back(next);
            }
        }
    }
}

fn transcript_texts(state: &metacodes_tui::app::UiState) -> Vec<String> {
    state
        .transcript
        .cells()
        .iter()
        .map(|cell| cell.text.to_string())
        .collect()
}

fn ui_state_for_started(s: &mut Started) -> metacodes_tui::app::UiState {
    let info = s.kernel().session_info();
    let mut state = metacodes_tui::app::UiState::new(info, 100, 30);
    state.state_root = Some(s.boot.sandbox.state.clone());
    if let Some(route) = s.kernel().route_summary() {
        state.route_provider = Some(route.provider_name.clone());
        state.route_endpoint = Some(route.endpoint.clone());
        state.credential_label = Some(route.origin.label().to_string());
        state.metask_sign_in = route.origin == Origin::MetaskSignIn;
        state.effort = route.effort.clone();
        state.route_model = Some(metacodes_tui::app::model_picker::ModelKey::new(
            route.provider,
            route.model,
        ));
    }
    state.start_model_source = s.kernel().start_model_source();
    state.has_endpoint_override = s.kernel().has_endpoint_override();
    state
}

#[test]
fn retired_metask_session_auth_model_switches_on_background_offers_refresh_and_writes_back_auth_json()
 {
    locked(|| {
        let live_models = json!({
            "object": "list",
            "data": [{
                "id": "DeepSeek-V4.1-Flash-1214",
                "display_name": "DeepSeek V4.1 Flash 1214",
                "capabilities": {
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": ["low", "medium", "high"],
                        "default_effort": "medium"
                    }
                }
            }]
        })
        .to_string();
        let mut boot = Boot::new();
        boot.provider = MockProvider::start(vec![Step::Json(live_models), Step::Text("ok".into())]);
        let signed = signed_in_to(&boot.provider).to_string();
        let mut s = boot
            .file("oauth/metask.json", &signed)
            .file(
                "auth.json",
                &json!({
                    "selected_model": "DeepSeek-V4.1-Flash-1017",
                    "reasoning_effort": "xhigh",
                    "extra_keep": true
                })
                .to_string(),
            )
            .start();

        assert_eq!(model_list_requests(&s.boot.provider), 0);
        let route_before = s.kernel().route_summary().expect("route before");
        assert_eq!(route_before.model, "DeepSeek-V4.1-Flash-1017");
        assert_eq!(route_before.origin, Origin::MetaskSignIn);
        assert!(matches!(
            s.kernel().start_model_source(),
            Some(metacodes_tui::route::start::StartModelSource::StoredAuth { .. })
        ));

        let mut state = ui_state_for_started(&mut s);
        drive_retired_refresh(&mut s, &mut state);

        let route_after = s.kernel().route_summary().expect("route after");
        assert_eq!(route_after.model, "DeepSeek-V4.1-Flash-1214");
        assert_eq!(route_after.effort.as_deref(), Some("medium"));
        let auth_after: Value = serde_json::from_str(
            &std::fs::read_to_string(s.boot.sandbox.state.join("auth.json")).expect("read auth"),
        )
        .expect("parse auth");
        assert_eq!(auth_after["selected_model"], "DeepSeek-V4.1-Flash-1214");
        assert_eq!(auth_after["reasoning_effort"], "medium");
        assert_eq!(auth_after["extra_keep"], true);
        assert!(
            state
                .transcript
                .cells()
                .iter()
                .any(|c| c.text.contains("DeepSeek-V4.1-Flash-1017")
                    && c.text.contains("DeepSeek-V4.1-Flash-1214"))
        );
        let (_head, body) = s.first_request();
        assert_eq!(body["model"], "DeepSeek-V4.1-Flash-1214");
    });
}

fn started_on_a_stored_default_the_gateway_drops_next(
    named_model: Option<&str>,
) -> (Started, String) {
    let old_models = json!({
        "object": "list",
        "data": [{
            "id": "DeepSeek-V4.1-Flash-1017",
            "display_name": "DeepSeek V4.1 Flash 1017",
            "capabilities": {
                "reasoning": {
                    "supported": true,
                    "translated": true,
                    "efforts": ["low", "medium", "high", "xhigh"],
                    "default_effort": "medium"
                }
            }
        }]
    })
    .to_string();
    let new_models = json!({
        "object": "list",
        "data": [
            {
                "id": "DeepSeek-V4.1-Flash-1214",
                "display_name": "DeepSeek V4.1 Flash 1214",
                "capabilities": {
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": ["low", "medium", "high"],
                        "default_effort": "medium"
                    }
                }
            },
            {
                "id": "glm-5",
                "display_name": "GLM-5",
                "capabilities": {
                    "endpoints": {
                        "messages": {"supported": true},
                        "chat_completions": {"supported": false}
                    }
                }
            },
            {
                "id": "glm-chat-only",
                "display_name": "GLM Chat Only",
                "capabilities": {
                    "endpoints": {
                        "messages": {"supported": false},
                        "chat_completions": {"supported": true}
                    }
                }
            }
        ]
    })
    .to_string();
    let mut seed_boot = Boot::new();
    seed_boot.provider = MockProvider::start(vec![
        Step::Json(old_models),
        Step::Json(new_models),
        Step::Text("ok".into()),
    ]);
    let signed = signed_in_to(&seed_boot.provider).to_string();

    let mut seed = seed_boot
        .file("oauth/metask.json", &signed)
        .file(
            "auth.json",
            &json!({"selected_model": "DeepSeek-V4.1-Flash-1017"}).to_string(),
        )
        .start();
    let _ = refresh(&mut seed);
    seed.kernel()
        .call(&Call::Json(
            Slot::ProviderSetDefault,
            json!({"provider": "metask", "model": "DeepSeek-V4.1-Flash-1017", "effort": "xhigh"})
                .to_string(),
        ))
        .expect("set global default");
    let old_offer_id =
        metacodes_tui::route::config_store::global_selection_offer_id(&seed.boot.sandbox.state)
            .expect("old offer id");
    let Started {
        boot: kept_boot,
        kernel: seed_kernel,
        inbox: seed_inbox,
    } = seed;
    drop(seed_kernel);
    drop(seed_inbox);
    let saved_state = kept_boot.sandbox.state.clone();
    let kept_files: Vec<(std::path::PathBuf, String)> =
        ["config.json", "auth.json", "oauth/metask.json"]
            .iter()
            .map(|name| {
                let path = saved_state.join(name);
                let text = std::fs::read_to_string(&path).expect(name);
                (path, text)
            })
            .collect();
    forget_the_gateway_list_this_process_holds();
    for (path, text) in &kept_files {
        write(path, text);
    }

    let saved_workspace = kept_boot.sandbox.workspace.clone();
    let input = StartInput {
        state_root: saved_state.clone(),
        cwd: saved_workspace.clone(),
        flags: Flags {
            model: named_model.map(str::to_string),
            ..Flags::default()
        },
        env: Env::from_pairs(Vec::<(String, String)>::new()),
        now: metacodes_tui::route::start::now_seconds(),
    };
    let config = RealConfig::startup(saved_state.clone(), saved_workspace.clone(), input);
    let (sink, inbox) = kernel_support::channel_sink();
    let s = Started {
        boot: kept_boot,
        kernel: RealKernel::start(config, sink),
        inbox,
    };
    (s, old_offer_id)
}

#[test]
fn retired_metask_session_global_selection_switches_on_background_offers_refresh_and_writes_back_config_json()
 {
    locked(|| {
        let (mut s, old_offer_id) = started_on_a_stored_default_the_gateway_drops_next(None);
        let saved_state = s.boot.sandbox.state.clone();

        assert_eq!(model_list_requests(&s.boot.provider), 1);
        let route_before = s.kernel().route_summary().expect("route before");
        assert_eq!(route_before.model, "DeepSeek-V4.1-Flash-1017");
        assert!(matches!(
            s.kernel().start_model_source(),
            Some(metacodes_tui::route::start::StartModelSource::StoredGlobal { .. })
        ));

        let mut state = ui_state_for_started(&mut s);
        drive_retired_refresh(&mut s, &mut state);

        let route_after = s.kernel().route_summary().expect("route after");
        assert_eq!(route_after.model, "DeepSeek-V4.1-Flash-1214");
        assert_eq!(route_after.effort.as_deref(), Some("medium"));
        let new_offer_id =
            metacodes_tui::route::config_store::global_selection_offer_id(&saved_state)
                .expect("new offer id");
        assert_ne!(new_offer_id, old_offer_id);
        let (_head, body) = s.first_request();
        assert_eq!(body["model"], "DeepSeek-V4.1-Flash-1214");
    });
}

#[test]
fn a_named_model_keeps_a_retired_stored_default_unswitched_and_unwritten() {
    locked(|| {
        let (mut s, old_offer_id) =
            started_on_a_stored_default_the_gateway_drops_next(Some("glm-5"));
        let config_path = s.boot.sandbox.state.join("config.json");
        let auth_path = s.boot.sandbox.state.join("auth.json");
        let config_before = std::fs::read_to_string(&config_path).expect("config before");
        let auth_before = std::fs::read_to_string(&auth_path).expect("auth before");
        assert!(config_before.contains(&old_offer_id));
        let route_before = s.kernel().route_summary().expect("route before");
        assert_eq!(route_before.model, "glm-5");
        assert_eq!(route_before.effort, None);
        assert_eq!(
            s.kernel().start_model_source(),
            Some(metacodes_tui::route::start::StartModelSource::Explicit {
                model: "glm-5".into()
            })
        );

        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/messages");
        assert!(carries(&head, "tok-session-8888"), "{head:?}");
        assert_eq!(body["model"], "glm-5");
        assert!(body.get("reasoning_effort").is_none());
        assert_eq!(
            std::fs::read_to_string(&config_path).expect("config after"),
            config_before
        );
        assert_eq!(
            std::fs::read_to_string(&auth_path).expect("auth after"),
            auth_before
        );
    });
}

#[test]
fn a_named_model_recalculates_protocol_and_endpoint_and_rejects_incompatible_model_unbound() {
    locked(|| {
        let (mut s, old_offer_id) =
            started_on_a_stored_default_the_gateway_drops_next(Some("glm-chat-only"));
        let config_path = s.boot.sandbox.state.join("config.json");
        let config_before = std::fs::read_to_string(&config_path).expect("config before");
        assert!(config_before.contains(&old_offer_id));
        let route = s.kernel().route_summary().expect("chat route");
        assert_eq!(route.model, "glm-chat-only");
        assert_eq!(route.effort, None);
        assert!(
            route.endpoint.ends_with("/v1/chat/completions"),
            "{}",
            route.endpoint
        );

        let (head, body) = s.first_request();
        assert_eq!(head.path, "/v1/chat/completions");
        assert!(carries(&head, "tok-session-8888"), "{head:?}");
        assert_eq!(body["model"], "glm-chat-only");
        assert!(body.get("reasoning_effort").is_none());
        assert_eq!(
            std::fs::read_to_string(&config_path).expect("config after"),
            config_before
        );
    });

    locked(|| {
        let (mut s, old_offer_id) =
            started_on_a_stored_default_the_gateway_drops_next(Some("not-on-metask"));
        let config_path = s.boot.sandbox.state.join("config.json");
        let config_before = std::fs::read_to_string(&config_path).expect("config before");
        assert!(config_before.contains(&old_offer_id));
        assert!(s.kernel().route_summary().is_none());
        let unbound = s.kernel().session_info().unbound.expect("unbound reminder");
        assert!(unbound.contains("not-on-metask"), "{unbound}");
        assert!(unbound.contains("/model"), "{unbound}");
        assert!(
            unbound.contains("--provider <id> --model not-on-metask"),
            "{unbound}"
        );
        assert!(!unbound.contains("METACODES_MODEL"), "{unbound}");
        assert_eq!(
            std::fs::read_to_string(&config_path).expect("config after"),
            config_before
        );
    });
}

fn kernel_reports_a_truncated_metask_list(version: &str) -> bool {
    let core = version.split(['-', '+']).next().unwrap_or(version);
    let parts: Vec<u32> = core.split('.').filter_map(|s| s.parse().ok()).collect();
    matches!(parts.as_slice(), [maj, min, pat] if (*maj, *min, *pat) >= (0, 24, 1))
}

fn bundle_takes_a_truncated_list_as_complete() -> bool {
    let version = metacodes_tui::kernel::real::BUNDLE_VERSION;
    if kernel_reports_a_truncated_metask_list(version) {
        return false;
    }
    kernel_support::record_skip(
        kernel_support::SkipKind::Version,
        &format!(
            "AgentCore {version} predates telling a truncated Metask model list from a complete one"
        ),
    );
    true
}

#[test]
fn a_truncated_metask_list_is_told_apart_from_agentcore_0_24_1_on() {
    assert!(!kernel_reports_a_truncated_metask_list("0.23.0"));
    assert!(!kernel_reports_a_truncated_metask_list("0.24.0"));
    assert!(kernel_reports_a_truncated_metask_list(
        "0.24.1-dev+5df6693bcbfa"
    ));
    assert!(kernel_reports_a_truncated_metask_list("0.25.0"));
}

#[test]
fn retired_metask_session_truncated_refresh_does_not_replace_stored_model() {
    if bundle_takes_a_truncated_list_as_complete() {
        return;
    }
    locked(|| {
        let page_one = json!({
            "object": "list",
            "data": [{ "id": "DeepSeek-V4.1-Flash-1214" }],
            "has_more": true,
            "last_id": "DeepSeek-V4.1-Flash-1214"
        })
        .to_string();
        let gateway = MockProvider::start(vec![
            Step::Json(page_one),
            Step::Status(500, "internal error".into()),
        ]);
        let mut s = Boot::new()
            .file("oauth/metask.json", &signed_in_to(&gateway).to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "DeepSeek-V4.1-Flash-1017"}).to_string(),
            )
            .start();

        let mut state = ui_state_for_started(&mut s);
        drive_retired_refresh(&mut s, &mut state);

        let route_after = s.kernel().route_summary().expect("route after");
        assert_eq!(route_after.model, "DeepSeek-V4.1-Flash-1017");
        let auth_after: Value = serde_json::from_str(
            &std::fs::read_to_string(s.boot.sandbox.state.join("auth.json")).expect("read auth"),
        )
        .expect("parse auth");
        assert_eq!(auth_after["selected_model"], "DeepSeek-V4.1-Flash-1017");
    });
}

#[test]
fn retired_metask_session_custom_base_url_never_replaces_warns_or_writes_back() {
    locked(|| {
        let gw_a_models = json!({
            "object": "list",
            "data": [{ "id": "DeepSeek-V4.1-Flash-1214" }]
        })
        .to_string();
        let gw_a = MockProvider::start(vec![Step::Json(gw_a_models.clone())]);
        let gw_b = MockProvider::start(vec![Step::Text("ok".into())]);
        let mut boot = Boot::new();
        boot.flags.base_url = Some(gw_b.origin());
        let mut s = boot
            .file("oauth/metask.json", &signed_in_to(&gw_a).to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "DeepSeek-V4.1-Flash-1017"}).to_string(),
            )
            .start();

        assert!(s.kernel().has_endpoint_override());
        assert!(s.kernel().start_model_source().is_none());
        let mut state = ui_state_for_started(&mut s);
        let shown = transcript_texts(&state);
        drive_retired_refresh(&mut s, &mut state);

        let route_after = s.kernel().route_summary().expect("route after");
        assert_eq!(route_after.model, "DeepSeek-V4.1-Flash-1017");
        assert_eq!(transcript_texts(&state), shown);
        let auth_after: Value = serde_json::from_str(
            &std::fs::read_to_string(s.boot.sandbox.state.join("auth.json")).expect("read auth"),
        )
        .expect("parse auth");
        assert_eq!(auth_after["selected_model"], "DeepSeek-V4.1-Flash-1017");

        let gw_a_env = MockProvider::start(vec![Step::Json(gw_a_models)]);
        let gw_b_env = MockProvider::start(vec![Step::Text("ok".into())]);
        let mut s_env = Boot::new()
            .env("METACODES_BASE_URL", &gw_b_env.origin())
            .file("oauth/metask.json", &signed_in_to(&gw_a_env).to_string())
            .file(
                "auth.json",
                &json!({"selected_model": "DeepSeek-V4.1-Flash-1017"}).to_string(),
            )
            .start();

        assert!(s_env.kernel().has_endpoint_override());
        assert!(s_env.kernel().start_model_source().is_none());
        let mut state_env = ui_state_for_started(&mut s_env);
        let shown = transcript_texts(&state_env);
        drive_retired_refresh(&mut s_env, &mut state_env);

        let route_env_after = s_env.kernel().route_summary().expect("route env after");
        assert_eq!(route_env_after.model, "DeepSeek-V4.1-Flash-1017");
        assert_eq!(transcript_texts(&state_env), shown);
        let auth_env_after: Value = serde_json::from_str(
            &std::fs::read_to_string(s_env.boot.sandbox.state.join("auth.json"))
                .expect("read auth"),
        )
        .expect("parse auth");
        assert_eq!(auth_env_after["selected_model"], "DeepSeek-V4.1-Flash-1017");
    });
}
