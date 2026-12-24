use std::sync::Arc;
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

const OPEN: u8 = 0;
const WRITING: u8 = 1;
const GIVEN_UP: u8 = 2;

#[derive(Debug, Clone, Default)]
pub struct Leaving(Arc<AtomicU8>);

impl Leaving {
    pub fn give_up(&self) {
        self.0.store(GIVEN_UP, Ordering::SeqCst);
    }

    fn anchor(&self, write: impl FnOnce()) {
        let step = |from, to| {
            self.0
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
    let saved = steps.save_goal();
    let anchored = saved == Ok(true);
    if anchored && let Ok(content_id) = steps.content_id() {
        leaving.anchor(|| steps.write_anchor(&content_id));
    }
    let prepared = steps.prepare(None);
    if anchored && let Ok(Prepared::Ready { content_id, .. }) = &prepared {
        leaving.anchor(|| steps.write_anchor(content_id));
    }
    Settlement {
        turn_unsaved: prepared == Ok(Prepared::NotReady(Refusal::ShareCopyUnsaved)),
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
    limit: Duration,
    stop: &mut dyn FnMut(Duration) -> bool,
) -> Exit {
    let until = Instant::now() + limit;
    loop {
        match settled.try_recv() {
            Ok(settlement) => return Exit::Settled(settlement),
            Err(TryRecvError::Disconnected) => break,
            Err(TryRecvError::Empty) => {}
        }
        let left = until.saturating_duration_since(Instant::now());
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
        let long = Duration::from_secs(60);
        let (tx, rx) = mpsc::channel();
        tx.send(Settlement::default()).unwrap();
        assert_eq!(
            wait_for_exit(&rx, &Leaving::default(), long, &mut |_| true),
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
            wait_for_exit(&rx, &leaving, long, &mut |_| true),
            Exit::Unfinished
        );
        assert!(gave_up(&leaving));
        assert!(started.elapsed() < Duration::from_secs(5));

        let leaving = Leaving::default();
        let limit = Duration::from_millis(60);
        let mut asked = 0;
        assert_eq!(
            wait_for_exit(&rx, &leaving, limit, &mut |wait| {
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
            wait_for_exit(&rx, &Leaving::default(), long, &mut |_| false),
            Exit::Unfinished
        );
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
