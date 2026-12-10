#![cfg(feature = "kernel")]

mod kernel_support;

use std::sync::Mutex;
use std::time::Duration;
use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use kernel_support::Inbox;
use kernel_support::MockProvider;
use kernel_support::Sandbox;
use kernel_support::Step;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::app::run::Pending;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::real::RealConfig;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::route::credentials::Env;
use metacodes_tui::route::start::Flags;
use metacodes_tui::route::start::StartInput;
use metacodes_tui::transcript::CellKind;
use serde_json::Value;
use serde_json::json;

static STATE: Mutex<()> = Mutex::new(());

const KEY: &str = "sk-model-use-test";
const START_MODEL: &str = "deepseek-v4-pro";
const OTHER_MODEL: &str = "deepseek-flash";

struct Session {
    _sandbox: Sandbox,
    provider: MockProvider,
    kernel: RealKernel,
    inbox: Inbox,
    state: UiState,
    pending: Pending,
}

fn locked<F: FnOnce() + Send + 'static>(body: F) {
    kernel_support::run_on_big_stack(move || {
        let _guard = STATE.lock().unwrap_or_else(|e| e.into_inner());
        body();
    });
}

impl Session {
    fn on_deepseek(steps: Vec<Step>, config: Option<Value>) -> Self {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(steps);
        let state_root = sandbox.state.clone();
        for name in ["config.json", ".env", ".env.example", "auth.json"] {
            let _ = std::fs::remove_file(state_root.join(name));
        }
        for dir in ["keys", "oauth"] {
            let _ = std::fs::remove_dir_all(state_root.join(dir));
        }
        if let Some(config) = config {
            std::fs::write(state_root.join("config.json"), config.to_string()).expect("config");
        }
        let input = StartInput {
            state_root: state_root.clone(),
            cwd: sandbox.workspace.clone(),
            flags: Flags {
                provider: Some("deepseek".into()),
                model: Some(START_MODEL.into()),
                channel: Some("anthropic".into()),
                base_url: Some(provider.origin()),
                ..Flags::default()
            },
            env: Env::from_pairs([("DEEPSEEK_API_KEY", KEY)]),
            now: metacodes_tui::route::start::now_seconds(),
        };
        let config = RealConfig::startup(state_root.clone(), sandbox.workspace.clone(), input);
        let (sink, inbox) = kernel_support::channel_sink();
        let mut kernel = RealKernel::start(config, sink).expect("the kernel starts");
        let mut state = UiState::new(kernel.session_info(), 100, 40);
        state.state_root = Some(state_root);
        state.offer_in_use = kernel.current_offer();
        if let Ok(offers) = kernel.model_offers() {
            metacodes_tui::app::reports::adopt_offers(&mut state, &offers);
        }
        assert_eq!(state.info.unbound, None);
        Session {
            _sandbox: sandbox,
            provider,
            kernel,
            inbox,
            state,
            pending: Pending::default(),
        }
    }

    fn event(&mut self, event: Event) {
        let fx = metacodes_tui::app::dispatch(&mut self.state, event, Instant::now());
        metacodes_tui::app::run::apply_all(
            &mut self.state,
            fx,
            &mut self.kernel,
            &mut self.pending,
        );
    }

    fn enter(&mut self, text: &str) {
        self.event(Event::Paste(text.into()));
        self.event(Event::Key(KeyEvent::new(
            KeyCode::Enter,
            KeyModifiers::NONE,
        )));
    }

    fn reply_ends(&mut self) {
        loop {
            let msg = self.inbox.wait_for(|_| true);
            let ended = matches!(msg, KernelMsg::RunEnded(_));
            self.event(Event::Kernel(msg));
            if ended {
                return;
            }
        }
    }

    fn requests_reach(&self, count: usize) {
        let deadline = Instant::now() + kernel_support::TIMEOUT;
        while self.provider.bodies().len() < count {
            assert!(
                Instant::now() < deadline,
                "request {count} never reached the provider"
            );
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn turn(&mut self, text: &str) -> Value {
        let before = self.provider.bodies().len();
        self.enter(text);
        assert!(self.state.is_generating(), "{}", self.said());
        self.reply_ends();
        assert!(!self.state.is_generating());
        self.provider.bodies()[before].clone()
    }

    fn model_on_route(&self) -> String {
        self.kernel.route_summary().expect("a route").model
    }

    fn cells(&self, kind: CellKind) -> Vec<String> {
        self.state
            .transcript
            .cells()
            .iter()
            .filter(|c| c.kind == kind)
            .map(|c| c.text.clone())
            .collect()
    }

    fn said(&self) -> String {
        let text = self
            .state
            .transcript
            .cells()
            .iter()
            .map(|c| format!("{:?}: {}", c.kind, c.text))
            .collect::<Vec<_>>()
            .join("\n");
        assert!(!text.contains(KEY), "the key reached the transcript");
        text
    }
}

fn answers(n: usize) -> Vec<Step> {
    vec![Step::Text("ok".into()); n]
}

#[test]
fn model_use_sends_the_next_message_to_the_named_model() {
    locked(|| {
        let mut s = Session::on_deepseek(answers(3), None);
        assert_eq!(s.turn("first")["model"], START_MODEL);
        s.enter(&format!("/model use {OTHER_MODEL}"));
        assert!(s.state.picker.is_none(), "{}", s.said());
        assert_eq!(s.model_on_route(), OTHER_MODEL, "{}", s.said());
        let notices = s.cells(CellKind::Notice);
        assert!(
            notices
                .last()
                .is_some_and(|n| n.starts_with("switched to ") && n.ends_with(" for this session")),
            "{}",
            s.said()
        );
        assert_eq!(s.turn("second")["model"], OTHER_MODEL);
        s.enter(&format!("/model {START_MODEL}"));
        assert!(s.state.picker.is_none(), "{}", s.said());
        assert_eq!(s.turn("third")["model"], START_MODEL);
    });
}

#[test]
fn an_unknown_model_id_is_explained_and_the_next_message_keeps_the_route() {
    locked(|| {
        let mut s = Session::on_deepseek(answers(2), None);
        let route = s.kernel.route_summary().expect("a route");
        s.enter("/model use no-such-model-9");
        assert!(s.state.picker.is_none(), "{}", s.said());
        assert_eq!(
            s.cells(CellKind::ResultDanger),
            vec![
                "No model matches 'no-such-model-9'; the route is unchanged. /model lists the models to choose from."
                    .to_string()
            ],
            "{}",
            s.said()
        );
        assert_eq!(s.kernel.route_summary(), Some(route));
        assert_eq!(s.turn("hello")["model"], START_MODEL);
        assert_eq!(s.provider.bodies().len(), 1);
    });
}

#[test]
fn model_use_during_a_reply_switches_once_the_reply_has_ended() {
    locked(|| {
        let slow = Step::After(
            Duration::from_millis(1500),
            Box::new(Step::Text("slow answer".into())),
        );
        let mut s = Session::on_deepseek(vec![slow, Step::Text("ok".into())], None);
        s.enter("first");
        assert!(s.state.is_generating(), "{}", s.said());
        s.requests_reach(1);
        s.enter(&format!("/model use {OTHER_MODEL}"));
        assert!(s.kernel.is_running(), "the reply was still running");
        assert_eq!(s.model_on_route(), START_MODEL, "{}", s.said());
        assert!(s.state.queued_commit.is_some(), "{}", s.said());
        assert!(
            s.cells(CellKind::Notice)
                .last()
                .is_some_and(|n| n.starts_with("→ ") && n.ends_with(" once this reply finishes")),
            "{}",
            s.said()
        );
        s.reply_ends();
        assert_eq!(s.provider.bodies()[0]["model"], START_MODEL);
        assert_eq!(s.model_on_route(), OTHER_MODEL, "{}", s.said());
        assert!(s.state.queued_commit.is_none());
        assert!(
            s.cells(CellKind::Notice)
                .last()
                .is_some_and(|n| n.starts_with("switched to ")),
            "{}",
            s.said()
        );
        assert_eq!(s.turn("second")["model"], OTHER_MODEL);
        assert_eq!(s.provider.bodies().len(), 2);
    });
}

#[test]
fn a_tier_name_switches_to_the_model_config_json_gives_that_tier() {
    locked(|| {
        let tiers = json!({"high": {"model": OTHER_MODEL, "effort": "high"}});
        let config = json!({"model_tiers": {"openai": tiers, "anthropic": tiers}});
        let mut s = Session::on_deepseek(answers(2), Some(config));
        s.enter("/model use high");
        assert_eq!(s.model_on_route(), OTHER_MODEL, "{}", s.said());
        assert_eq!(s.turn("hello")["model"], OTHER_MODEL);
        s.enter("/model use low");
        assert_eq!(
            s.cells(CellKind::ResultDanger),
            vec![
                "No model is set for the low tier of this provider (model_tiers in config.json); the route is unchanged."
                    .to_string()
            ],
            "{}",
            s.said()
        );
        assert_eq!(s.model_on_route(), OTHER_MODEL);
        assert_eq!(s.turn("again")["model"], OTHER_MODEL);
    });
}
