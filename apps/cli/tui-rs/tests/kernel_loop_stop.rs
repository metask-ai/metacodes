#![cfg(feature = "kernel")]

mod kernel_support;

use std::time::Duration;
use std::time::Instant;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::app::goal::WAKEUP_CANCELLED;
use metacodes_tui::app::run::Pending;
use metacodes_tui::app::run::apply_all;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::ScheduledWakeup;
use metacodes_tui::kernel::Wakeup;
use metacodes_tui::kernel::real::RealKernel;
use serde_json::json;

const WAKE_PROMPT: &str = "WAKE-PROMPT check the build";
const STOPPED: &str = "Loop continuation stopped.";

struct Ui {
    state: UiState,
    kernel: RealKernel,
    inbox: kernel_support::Inbox,
    pending: Pending,
    now: Instant,
}

impl Ui {
    fn start(sandbox: &kernel_support::Sandbox, provider: &MockProvider) -> Self {
        let (sink, inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(sandbox, provider);
        cfg.cli_session();
        cfg.permission_mode = "bypassPermissions".into();
        let kernel = RealKernel::start(cfg, sink).expect("start");
        let mut state = UiState::new(kernel.session_info(), 100, 30);
        state.state_root = kernel.state_root();
        state.cron_poll = true;
        Ui {
            state,
            kernel,
            inbox,
            pending: Pending::default(),
            now: Instant::now(),
        }
    }

    fn event(&mut self, event: Event) {
        let fx = metacodes_tui::app::dispatch(&mut self.state, event, self.now);
        apply_all(&mut self.state, fx, &mut self.kernel, &mut self.pending);
    }

    fn enter(&mut self, line: &str) {
        self.event(Event::Paste(line.into()));
        self.event(Event::Key(KeyEvent::new(
            KeyCode::Enter,
            KeyModifiers::NONE,
        )));
    }

    fn tick(&mut self) {
        self.now += Duration::from_secs(1);
        self.event(Event::Tick);
    }

    fn run_to_end(&mut self) {
        loop {
            let msg = self.inbox.wait_for(|_| true);
            let ended = matches!(msg, KernelMsg::RunEnded(_));
            self.event(Event::Kernel(msg));
            if ended {
                return;
            }
        }
    }

    fn texts(&self) -> Vec<String> {
        self.state
            .transcript
            .cells()
            .iter()
            .map(|c| c.text.clone())
            .collect()
    }

    fn shows(&self, text: &str) -> bool {
        self.texts().iter().any(|t| t == text)
    }

    fn fired(&self) -> bool {
        self.texts().iter().any(|t| t.starts_with("[cron fired]"))
    }

    fn scheduled(&mut self) -> ScheduledWakeup {
        match self.kernel.pending_wakeup() {
            Ok(Wakeup::Pending(wakeup)) => wakeup,
            other => panic!("no wakeup in jobs->list: {other:?}\n{:#?}", self.texts()),
        }
    }

    fn poll_past(&mut self, wakeup: &ScheduledWakeup) {
        wait_until(wakeup.next_fire_unix + 2);
        for _ in 0..3 {
            self.tick();
            if self.state.is_generating() {
                self.run_to_end();
            }
        }
    }
}

fn unix_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_secs() as i64
}

fn wait_until(unix: i64) {
    while unix_now() < unix {
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn wait_for_requests(provider: &MockProvider, count: usize) {
    let deadline = Instant::now() + kernel_support::TIMEOUT;
    while provider.bodies().len() < count {
        assert!(
            Instant::now() < deadline,
            "the provider saw {} of {count} requests",
            provider.bodies().len()
        );
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn schedule_wakeup() -> Step {
    Step::Tool(
        "ScheduleWakeup".into(),
        json!({
            "delaySeconds": 60,
            "reason": "keep checking the build",
            "prompt": WAKE_PROMPT,
            "noop": false,
        }),
    )
}

fn one_loop_turn(provider: &MockProvider, sandbox: &kernel_support::Sandbox) -> Ui {
    let mut ui = Ui::start(sandbox, provider);
    ui.enter("/goal set keep the build green");
    ui.enter("/loop on 1");
    assert!(ui.state.is_generating(), "{:#?}", ui.texts());
    ui.run_to_end();
    assert!(!ui.state.is_generating(), "{:#?}", ui.texts());
    assert!(
        ui.shows("[loop continuation stopped: limit reached]"),
        "{:#?}",
        ui.texts()
    );
    ui
}

#[derive(Debug, PartialEq)]
struct Outcome {
    listed: Result<Wakeup, String>,
    requests_after_the_stop: usize,
    fired: bool,
    said_stopped: bool,
    said_cancelled: bool,
}

const CANCELLED: Outcome = Outcome {
    listed: Ok(Wakeup::Absent),
    requests_after_the_stop: 0,
    fired: false,
    said_stopped: true,
    said_cancelled: true,
};

fn the_stop_cancels_the_wakeup_before_it_is_due(command: &'static str) {
    kernel_support::run_on_big_stack(move || {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            schedule_wakeup(),
            Step::Text("checking again in a minute".into()),
        ]);
        let mut ui = one_loop_turn(&provider, &sandbox);
        let wakeup = ui.scheduled();
        assert!(wakeup.next_fire_unix > unix_now(), "{wakeup:?}");
        let requests = provider.bodies().len();

        ui.enter(command);
        let listed = ui.kernel.pending_wakeup();
        ui.poll_past(&wakeup);

        assert_eq!(
            Outcome {
                listed,
                requests_after_the_stop: provider.bodies().len() - requests,
                fired: ui.fired(),
                said_stopped: ui.shows(STOPPED),
                said_cancelled: ui.shows(WAKEUP_CANCELLED),
            },
            CANCELLED,
            "{command}: {:#?}",
            ui.texts()
        );
    });
}

#[test]
fn loop_off_cancels_the_scheduled_wakeup_and_nothing_runs_when_it_was_due() {
    the_stop_cancels_the_wakeup_before_it_is_due("/loop off");
}

#[test]
fn goal_stop_cancels_the_scheduled_wakeup_and_nothing_runs_when_it_was_due() {
    the_stop_cancels_the_wakeup_before_it_is_due("/goal stop");
}

#[test]
fn a_wakeup_that_is_due_but_not_yet_taken_is_cancelled_not_run() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            schedule_wakeup(),
            Step::Text("checking again in a minute".into()),
        ]);
        let mut ui = one_loop_turn(&provider, &sandbox);
        let wakeup = ui.scheduled();
        let requests = provider.bodies().len();
        wait_until(wakeup.next_fire_unix + 1);
        assert_eq!(ui.scheduled(), wakeup);

        ui.enter("/loop off");
        let listed = ui.kernel.pending_wakeup();
        ui.poll_past(&wakeup);

        assert_eq!(
            Outcome {
                listed,
                requests_after_the_stop: provider.bodies().len() - requests,
                fired: ui.fired(),
                said_stopped: ui.shows(STOPPED),
                said_cancelled: ui.shows(WAKEUP_CANCELLED),
            },
            CANCELLED,
            "{:#?}",
            ui.texts()
        );
    });
}

fn a_stop_during_the_reply_that_schedules_the_wakeup(command: &'static str) {
    kernel_support::run_on_big_stack(move || {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            schedule_wakeup(),
            Step::After(
                Duration::from_secs(5),
                Box::new(Step::Text("checking again in a minute".into())),
            ),
        ]);
        let mut ui = Ui::start(&sandbox, &provider);
        ui.enter("/goal set keep the build green");
        ui.enter("/loop on 3");
        assert!(ui.state.is_generating(), "{:#?}", ui.texts());
        wait_for_requests(&provider, 2);

        ui.enter(command);
        assert!(ui.shows(STOPPED), "{command}: {:#?}", ui.texts());
        assert!(ui.state.wakeup_stop_owed, "{command}");
        assert_eq!(
            ui.kernel.pending_wakeup(),
            Ok(Wakeup::Unlisted),
            "{command}"
        );
        assert!(!ui.shows(WAKEUP_CANCELLED), "{command}: {:#?}", ui.texts());

        ui.run_to_end();
        assert!(!ui.state.is_generating(), "{command}: {:#?}", ui.texts());
        assert_eq!(ui.kernel.pending_wakeup(), Ok(Wakeup::Absent), "{command}");
        assert!(!ui.state.wakeup_stop_owed, "{command}");
        assert!(ui.shows(WAKEUP_CANCELLED), "{command}: {:#?}", ui.texts());
        assert_eq!(ui.state.loop_remaining, None, "{command}");

        let requests = provider.bodies().len();
        for _ in 0..3 {
            ui.tick();
        }
        assert!(!ui.state.is_generating(), "{command}: {:#?}", ui.texts());
        assert_eq!(provider.bodies().len(), requests, "{command}");
    });
}

#[test]
fn loop_off_during_the_reply_that_schedules_the_wakeup_cancels_it_when_the_reply_ends() {
    a_stop_during_the_reply_that_schedules_the_wakeup("/loop off");
}

#[test]
fn goal_stop_during_the_reply_that_schedules_the_wakeup_cancels_it_when_the_reply_ends() {
    a_stop_during_the_reply_that_schedules_the_wakeup("/goal stop");
}

#[test]
fn stopping_a_loop_that_scheduled_no_wakeup_cancels_nothing() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("done for now".into())]);
        let mut ui = one_loop_turn(&provider, &sandbox);
        assert_eq!(ui.kernel.pending_wakeup(), Ok(Wakeup::Absent));
        ui.enter("/loop off");
        assert!(ui.shows(STOPPED), "{:#?}", ui.texts());
        assert!(!ui.shows(WAKEUP_CANCELLED), "{:#?}", ui.texts());
        assert!(!ui.state.wakeup_stop_owed);
    });
}
