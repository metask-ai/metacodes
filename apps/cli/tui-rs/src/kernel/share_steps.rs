use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicU8;
use std::sync::atomic::Ordering;
use std::sync::mpsc::Receiver;
use std::sync::mpsc::TryRecvError;
use std::time::Duration;
use std::time::Instant;

use super::share::Confirmed;
use super::share::ContentId;
use super::share::Exit;
use super::share::Prepared;
use super::share::Refusal;
use super::share::RequestId;
use super::share::Settlement;

const STOP_CHECK: Duration = Duration::from_millis(20);

pub trait SessionSteps {
    fn quiesce(&mut self);
    fn save_goal(&mut self) -> Result<bool, String>;
    fn prepare(&mut self, request: Option<&RequestId>) -> Result<Prepared, String>;
    fn content_id(&mut self) -> Result<ContentId, String>;
    fn write_anchor(&mut self, content_id: &ContentId);
    fn confirm(&mut self, offered: &ContentId) -> Result<Confirmed, String>;
    fn offer(&mut self);
}

#[derive(Debug)]
struct Clock {
    started: Instant,
    limit: Duration,
    ceiling: Duration,
    last: Mutex<Instant>,
}

#[derive(Debug, Clone)]
pub struct ExitClock(Arc<Clock>);

impl ExitClock {
    pub fn new(limit: Duration, ceiling: Duration) -> Self {
        let started = Instant::now();
        Self(Arc::new(Clock {
            started,
            limit,
            ceiling: ceiling.max(limit),
            last: Mutex::new(started),
        }))
    }

    pub fn fixed(limit: Duration) -> Self {
        Self::new(limit, limit)
    }

    pub fn limit(&self) -> Duration {
        self.0.limit
    }

    pub fn ceiling(&self) -> Duration {
        self.0.ceiling
    }

    pub fn progressed(&self) {
        let now = Instant::now();
        let mut last = self.0.last.lock().unwrap_or_else(|e| e.into_inner());
        *last = (*last).max(now);
    }

    pub fn deadline(&self) -> Instant {
        let last = *self.0.last.lock().unwrap_or_else(|e| e.into_inner());
        (last + self.0.limit).min(self.0.started + self.0.ceiling)
    }

    pub fn left(&self) -> Duration {
        self.deadline().saturating_duration_since(Instant::now())
    }
}

const OPEN: u8 = 0;
const WRITING: u8 = 1;
const GIVEN_UP: u8 = 2;

#[derive(Debug, Clone, Default)]
pub struct Leaving {
    state: Arc<AtomicU8>,
    clock: Option<ExitClock>,
}

impl Leaving {
    pub fn timed_by(clock: &ExitClock) -> Self {
        Self {
            state: Arc::default(),
            clock: Some(clock.clone()),
        }
    }

    pub fn give_up(&self) {
        self.state.store(GIVEN_UP, Ordering::SeqCst);
    }

    pub fn progressed(&self) {
        if let Some(clock) = &self.clock {
            clock.progressed();
        }
    }

    fn anchor(&self, write: impl FnOnce()) {
        let step = |from, to| {
            self.state
                .compare_exchange(from, to, Ordering::SeqCst, Ordering::SeqCst)
        };
        if step(OPEN, WRITING).is_ok() {
            write();
            let _ = step(WRITING, OPEN);
        }
    }
}

pub fn give_way<S: SessionSteps + ?Sized>(
    steps: &mut S,
    request: Option<&RequestId>,
) -> Result<Prepared, String> {
    let has_goal = match steps.save_goal() {
        Ok(has_goal) => has_goal,
        Err(why) => return Ok(Prepared::GoalUnsaved(why)),
    };
    let prepared = steps.prepare(request)?;
    if has_goal && let Prepared::Ready { content_id, .. } = &prepared {
        steps.write_anchor(content_id);
    }
    Ok(prepared)
}

pub fn settle_exit<S: SessionSteps + ?Sized>(steps: &mut S, leaving: &Leaving) -> Settlement {
    steps.quiesce();
    leaving.progressed();
    let saved = steps.save_goal();
    leaving.progressed();
    let anchored = saved == Ok(true);
    if anchored && let Ok(content_id) = steps.content_id() {
        leaving.anchor(|| steps.write_anchor(&content_id));
    }
    let prepared = steps.prepare(None);
    leaving.progressed();
    if anchored && let Ok(Prepared::Ready { content_id, .. }) = &prepared {
        leaving.anchor(|| steps.write_anchor(content_id));
    }
    Settlement {
        turn_unsaved: matches!(
            prepared,
            Ok(Prepared::NotReady(Refusal::ShareCopyUnsaved) | Prepared::NotReadyUnsaved(_))
        ),
        goal_unsaved: saved.err(),
    }
}

pub fn confirm_and_offer<S: SessionSteps + ?Sized>(
    steps: &mut S,
    offered: &ContentId,
) -> Result<Confirmed, String> {
    let confirmed = steps.confirm(offered)?;
    if matches!(confirmed, Confirmed::Synced { .. }) {
        steps.offer();
    }
    Ok(confirmed)
}

pub fn wait_for_exit(
    settled: &Receiver<Settlement>,
    leaving: &Leaving,
    clock: &ExitClock,
    stop: &mut dyn FnMut(Duration) -> bool,
) -> Exit {
    loop {
        match settled.try_recv() {
            Ok(settlement) => return Exit::Settled(settlement),
            Err(TryRecvError::Disconnected) => break,
            Err(TryRecvError::Empty) => {}
        }
        let left = clock.left();
        if left.is_zero() || stop(left.min(STOP_CHECK)) {
            break;
        }
    }
    leaving.give_up();
    Exit::Unfinished
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kernel::share::NO_CONTENT;
    use std::sync::mpsc;

    #[derive(Default)]
    struct Steps {
        goal: Option<Result<bool, String>>,
        prepared: Option<Result<Prepared, String>>,
        confirmed: Option<Result<Confirmed, String>>,
        give_up_while_preparing: Option<Leaving>,
        did: Vec<String>,
    }

    fn id(text: &str) -> ContentId {
        ContentId::new(text)
    }

    fn ready(content: &str) -> Prepared {
        Prepared::Ready {
            wakeups: 0,
            content_id: id(content),
        }
    }

    impl SessionSteps for Steps {
        fn quiesce(&mut self) {
            self.did.push("quiesce".into());
        }
        fn save_goal(&mut self) -> Result<bool, String> {
            self.did.push("save".into());
            self.goal.clone().unwrap_or(Ok(true))
        }
        fn prepare(&mut self, _request: Option<&RequestId>) -> Result<Prepared, String> {
            self.did.push("prepare".into());
            if let Some(leaving) = &self.give_up_while_preparing {
                leaving.give_up();
            }
            self.prepared.clone().unwrap_or_else(|| Ok(ready("later")))
        }
        fn content_id(&mut self) -> Result<ContentId, String> {
            Ok(id("now"))
        }
        fn write_anchor(&mut self, content_id: &ContentId) {
            self.did.push(format!("anchor {}", content_id.as_str()));
        }
        fn confirm(&mut self, _offered: &ContentId) -> Result<Confirmed, String> {
            self.did.push("confirm".into());
            self.confirmed.clone().expect("confirmed")
        }
        fn offer(&mut self) {
            self.did.push("offer".into());
        }
    }

    #[test]
    fn the_goal_is_saved_before_the_session_is_given_away_and_anchored_after() {
        let mut steps = Steps::default();
        assert_eq!(give_way(&mut steps, None), Ok(ready("later")));
        assert_eq!(steps.did, ["save", "prepare", "anchor later"]);
    }

    #[test]
    fn a_goal_that_cannot_be_saved_keeps_the_session_here() {
        let mut steps = Steps {
            goal: Some(Err("disk full".into())),
            ..Steps::default()
        };
        assert_eq!(
            give_way(&mut steps, None),
            Ok(Prepared::GoalUnsaved("disk full".into()))
        );
        assert_eq!(steps.did, ["save"]);
    }

    #[test]
    fn nothing_is_anchored_without_a_goal_or_without_a_handover() {
        let mut steps = Steps {
            goal: Some(Ok(false)),
            ..Steps::default()
        };
        assert_eq!(give_way(&mut steps, None), Ok(ready("later")));
        assert_eq!(steps.did, ["save", "prepare"]);

        for prepared in [Ok(Prepared::RetryLater), Err("CoreError".to_string())] {
            let mut steps = Steps {
                prepared: Some(prepared.clone()),
                ..Steps::default()
            };
            assert_eq!(give_way(&mut steps, None), prepared);
            assert_eq!(steps.did, ["save", "prepare"]);
        }
    }

    #[test]
    fn leaving_waits_for_the_run_then_anchors_what_the_disk_holds() {
        let mut steps = Steps::default();
        let settled = settle_exit(&mut steps, &Leaving::default());
        assert_eq!(settled, Settlement::default());
        assert_eq!(
            steps.did,
            ["quiesce", "save", "anchor now", "prepare", "anchor later"]
        );
    }

    #[test]
    fn leaving_reports_an_unsaved_goal_and_an_unsaved_turn_and_anchors_no_unsaved_goal() {
        let mut steps = Steps {
            goal: Some(Err("disk full".into())),
            prepared: Some(Ok(Prepared::NotReady(Refusal::ShareCopyUnsaved))),
            ..Steps::default()
        };
        assert_eq!(
            settle_exit(&mut steps, &Leaving::default()),
            Settlement {
                turn_unsaved: true,
                goal_unsaved: Some("disk full".into()),
            }
        );
        assert_eq!(steps.did, ["quiesce", "save", "prepare"]);
        let mut bg = Steps {
            prepared: Some(Ok(Prepared::NotReadyUnsaved(Refusal::Busy(
                crate::kernel::share::BusyReason::BackgroundJob,
            )))),
            ..Steps::default()
        };
        assert_eq!(
            settle_exit(&mut bg, &Leaving::default()),
            Settlement {
                turn_unsaved: true,
                goal_unsaved: None,
            }
        );
    }

    #[test]
    fn nothing_is_anchored_once_leaving_gave_up() {
        let leaving = Leaving::default();
        leaving.give_up();
        let mut steps = Steps::default();
        settle_exit(&mut steps, &leaving);
        assert_eq!(steps.did, ["quiesce", "save", "prepare"]);

        let leaving = Leaving::default();
        let mut steps = Steps {
            give_up_while_preparing: Some(leaving.clone()),
            ..Steps::default()
        };
        settle_exit(&mut steps, &leaving);
        assert_eq!(steps.did, ["quiesce", "save", "anchor now", "prepare"]);
    }

    #[test]
    fn waiting_ends_with_the_settlement_the_limit_or_a_stop() {
        let long = ExitClock::fixed(Duration::from_secs(60));
        let (tx, rx) = mpsc::channel();
        tx.send(Settlement::default()).unwrap();
        assert_eq!(
            wait_for_exit(&rx, &Leaving::default(), &long, &mut |_| true),
            Exit::Settled(Settlement::default())
        );

        let gave_up = |leaving: &Leaving| {
            let mut wrote = false;
            leaving.anchor(|| wrote = true);
            !wrote
        };
        let started = Instant::now();
        let leaving = Leaving::default();
        assert_eq!(
            wait_for_exit(&rx, &leaving, &long, &mut |_| true),
            Exit::Unfinished
        );
        assert!(gave_up(&leaving));
        assert!(started.elapsed() < Duration::from_secs(5));

        let leaving = Leaving::default();
        let limit = ExitClock::fixed(Duration::from_millis(60));
        let mut asked = 0;
        assert_eq!(
            wait_for_exit(&rx, &leaving, &limit, &mut |wait| {
                asked += 1;
                std::thread::sleep(wait);
                false
            }),
            Exit::Unfinished
        );
        assert!(gave_up(&leaving));
        assert!(asked > 0);

        drop(tx);
        assert_eq!(
            wait_for_exit(&rx, &Leaving::default(), &long, &mut |_| false),
            Exit::Unfinished
        );
    }

    #[test]
    fn progress_moves_the_exit_deadline_but_never_past_the_ceiling() {
        let limit = Duration::from_millis(400);
        let clock = ExitClock::new(limit, Duration::from_millis(900));
        let first = clock.deadline();
        assert!(clock.left() <= limit);
        std::thread::sleep(Duration::from_millis(300));
        clock.progressed();
        let moved = clock.deadline();
        assert!(
            moved >= first + Duration::from_millis(300),
            "{moved:?} {first:?}"
        );
        std::thread::sleep(Duration::from_millis(500));
        clock.progressed();
        assert_eq!(clock.deadline(), first - limit + Duration::from_millis(900));
        std::thread::sleep(Duration::from_millis(150));
        assert!(clock.left().is_zero());

        let fixed = ExitClock::fixed(limit);
        let until = fixed.deadline();
        std::thread::sleep(Duration::from_millis(50));
        fixed.progressed();
        assert_eq!(fixed.deadline(), until);
        assert_eq!((fixed.limit(), fixed.ceiling()), (limit, limit));
    }

    #[test]
    fn every_step_of_a_settling_exit_is_progress() {
        let clock = ExitClock::new(Duration::from_millis(300), Duration::from_secs(60));
        let before = clock.deadline();
        std::thread::sleep(Duration::from_millis(100));
        settle_exit(&mut Steps::default(), &Leaving::timed_by(&clock));
        assert!(clock.deadline() >= before + Duration::from_millis(100));
    }

    #[test]
    fn a_progressing_exit_is_waited_for_past_its_limit_and_a_silent_one_is_not() {
        let (tx, rx) = mpsc::channel();
        let clock = ExitClock::new(Duration::from_millis(200), Duration::from_secs(30));
        let leaving = Leaving::timed_by(&clock);
        let started = Instant::now();
        let mut asked = 0;
        let exit = wait_for_exit(&rx, &leaving, &clock, &mut |wait| {
            asked += 1;
            std::thread::sleep(wait);
            if started.elapsed() < Duration::from_millis(600) {
                leaving.progressed();
            } else if asked < 1000 {
                tx.send(Settlement::default()).unwrap();
                asked = 1000;
            }
            false
        });
        assert_eq!(exit, Exit::Settled(Settlement::default()));
        assert!(started.elapsed() >= Duration::from_millis(600));

        let clock = ExitClock::new(Duration::from_millis(200), Duration::from_secs(30));
        let started = Instant::now();
        let exit = wait_for_exit(&rx, &Leaving::timed_by(&clock), &clock, &mut |wait| {
            std::thread::sleep(wait);
            false
        });
        assert_eq!(exit, Exit::Unfinished);
        assert!(started.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn a_session_is_offered_only_once_its_content_is_confirmed() {
        let mut steps = Steps {
            confirmed: Some(Ok(Confirmed::ChangedElsewhere {
                content_id: id(NO_CONTENT),
            })),
            ..Steps::default()
        };
        assert!(confirm_and_offer(&mut steps, &id("a")).is_ok());
        assert_eq!(steps.did, ["confirm"]);

        steps.confirmed = Some(Ok(Confirmed::Synced {
            wrote: crate::kernel::share::Wrote::Nothing,
            content_id: id("a"),
        }));
        assert!(confirm_and_offer(&mut steps, &id("a")).is_ok());
        assert_eq!(steps.did, ["confirm", "confirm", "offer"]);
    }
}
