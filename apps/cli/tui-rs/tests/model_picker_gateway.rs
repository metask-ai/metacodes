mod common;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::model_picker::Status;
use metacodes_tui::commands::providers::NOT_SIGNED_IN as NOTHING_TO_REFRESH;
use metacodes_tui::commands::providers::REFRESHED;
use metacodes_tui::kernel::MetaskCredential;
use metacodes_tui::kernel::Readiness;
use metacodes_tui::kernel::ReadinessCheck;
use metacodes_tui::kernel::Slot;
use metacodes_tui::view;

const SIGN_IN: MetaskCredential = MetaskCredential {
    sign_in: true,
    key: false,
};
const KEY: MetaskCredential = MetaskCredential {
    sign_in: false,
    key: true,
};
const SIGN_IN_AND_KEY: MetaskCredential = MetaskCredential {
    sign_in: true,
    key: true,
};

fn offer(id: &str, provider: &str, model: &str, name: &str) -> String {
    format!(
        r#"{{"offer_id":"{id}","offer_revision":1,"provider":"{provider}","channel":"default","model":"{model}","display_name":"{name}","protocol":"anthropic_messages","limits":{{"context_window":200000}},"controls":[]}}"#
    )
}

fn built_in() -> Vec<String> {
    vec![
        offer("b1", "metask", "claude-opus-4-6", "Claude Opus 4.6"),
        offer("b2", "metask", "claude-sonnet-4-6", "Claude Sonnet 4.6"),
    ]
}

fn from_gateway() -> Vec<String> {
    vec![
        offer("g1", "metask", "glm-5.3", "glm-5.3"),
        offer("g2", "metask", "qwen4-max", "qwen4-max"),
    ]
}

fn deepseek() -> Vec<String> {
    vec![offer("d1", "deepseek", "deepseek-flash", "DeepSeek Flash")]
}

fn listing(refresh: Option<(&str, Option<&str>)>, groups: &[Vec<String>]) -> String {
    let offers: Vec<String> = groups.iter().flatten().cloned().collect();
    let refresh = match refresh {
        None => "null".to_string(),
        Some((outcome, reason)) => format!(
            r#"{{"provider":"metask","outcome":"{outcome}","reason":{}}}"#,
            reason.map_or("null".to_string(), |r| format!("\"{r}\""))
        ),
    };
    format!(r#"{{"refresh":{refresh},"offers":[{}]}}"#, offers.join(","))
}

fn driver(providers: &[&str], metask: MetaskCredential) -> (Driver, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.kernel.readiness = ReadinessCheck::Judged(Readiness {
        providers: providers.iter().map(|s| s.to_string()).collect(),
        local_config: Some("/state/.env".into()),
        metask,
    });
    (d, dir)
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ctrl(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

fn until_the_gateway_answers(d: &mut Driver, event: Event) -> String {
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(&mut d.state, event, now);
    d.apply_effects(fx);
    frame(d)
}

fn gateway_answers(d: &mut Driver) -> String {
    d.advance(1);
    frame(d)
}

fn open_model(d: &mut Driver) -> String {
    d.event(Event::Paste("/model".into()));
    until_the_gateway_answers(d, key(KeyCode::Enter))
}

fn frame(d: &Driver) -> String {
    view::overlay_lines(&d.state, 100)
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

fn status(d: &Driver) -> Status {
    d.state.picker.as_ref().expect("the picker is open").status
}

#[test]
fn a_metask_sign_in_shows_loading_until_the_gateway_answers_and_never_the_built_in_models() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    let waiting = open_model(&mut d);
    assert_eq!(status(&d), Status::Loading);
    let rule = format!("  {}", "─".repeat(97));
    assert_eq!(
        waiting.lines().collect::<Vec<_>>(),
        vec![
            "  Model (loading)",
            "  Search: Type to filter…",
            rule.as_str(),
            "  loading models…",
            rule.as_str(),
            "  esc cancel",
        ]
    );
    let listed = gateway_answers(&mut d);
    assert_eq!(d.kernel.refreshes, 1);
    assert_eq!(status(&d), Status::Ready);
    assert!(listed.contains("glm-5.3"), "{listed}");
    assert!(listed.contains("qwen4-max"), "{listed}");
    assert!(!listed.contains("Claude"), "{listed}");
    assert!(!listed.contains("loading"), "{listed}");
    assert!(!listed.contains("Asking Metask"), "{listed}");
}

#[test]
fn another_providers_models_are_listed_at_once_while_metask_is_asked() {
    let (mut d, _dir) = driver(&["metask", "deepseek"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in(), deepseek()]));
    d.kernel.refreshed_offers = Some(listing(
        Some(("listed", None)),
        &[from_gateway(), deepseek()],
    ));
    let waiting = open_model(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(waiting.contains("DeepSeek Flash"), "{waiting}");
    assert!(
        waiting.contains("Asking Metask for the models your account can use…"),
        "{waiting}"
    );
    assert!(!waiting.contains("Claude"), "{waiting}");
    assert!(!waiting.contains("metask"), "{waiting}");
    let filtered = until_the_gateway_answers(&mut d, Event::Paste("glm".into()));
    assert!(
        filtered.contains("nothing matches yet — Metask's models are still loading"),
        "{filtered}"
    );
    let listed = gateway_answers(&mut d);
    assert!(listed.contains("glm-5.3"), "{listed}");
    assert!(!listed.contains("Asking Metask"), "{listed}");
    d.event(key(KeyCode::Esc));
    let all = frame(&d);
    assert!(all.contains("DeepSeek Flash"), "{all}");
    assert!(all.contains("qwen4-max"), "{all}");
    assert!(!all.contains("Claude"), "{all}");
}

#[test]
fn a_gateway_that_does_not_answer_is_said_and_ctrl_r_asks_again() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(
        Some(("failed", Some("no answer in time"))),
        &[built_in()],
    ));
    open_model(&mut d);
    let failed = gateway_answers(&mut d);
    assert_eq!(status(&d), Status::Failed);
    assert_eq!(
        failed.lines().collect::<Vec<_>>(),
        vec![
            "  Model (catalog unavailable)",
            "  the model list could not be read",
            "  Metask did not list its models: no answer in time",
            "  ctrl+r retry · esc cancel",
        ]
    );
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    let asking = until_the_gateway_answers(&mut d, ctrl('r'));
    assert_eq!(status(&d), Status::Loading);
    assert!(asking.contains("loading models…"), "{asking}");
    assert!(!asking.contains("Claude"), "{asking}");
    let listed = gateway_answers(&mut d);
    assert_eq!(d.kernel.refreshes, 2);
    assert!(listed.contains("glm-5.3"), "{listed}");
    assert!(!listed.contains("Claude"), "{listed}");
    assert!(!listed.contains("could not be read"), "{listed}");
}

#[test]
fn a_refresh_the_kernel_cannot_start_is_said_too() {
    let (mut d, _dir) = driver(&["metask", "deepseek"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in(), deepseek()]));
    d.kernel
        .json
        .insert(Slot::Offers, Err("CoreError: offline".into()));
    open_model(&mut d);
    let failed = gateway_answers(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(failed.contains("DeepSeek Flash"), "{failed}");
    assert!(
        failed.contains(
            "Metask's model list could not be read (CoreError: offline) · ctrl+r retries"
        ),
        "{failed}"
    );
    assert!(!failed.contains("Claude"), "{failed}");
}

#[test]
fn with_a_metask_key_beside_the_sign_in_a_failed_listing_falls_back_to_the_keys_list() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN_AND_KEY);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(
        Some(("failed", Some("no connection"))),
        &[built_in()],
    ));
    let waiting = open_model(&mut d);
    assert_eq!(status(&d), Status::Loading);
    assert!(!waiting.contains("Claude"), "{waiting}");
    let failed = gateway_answers(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(failed.contains("Claude Opus 4.6"), "{failed}");
    assert!(
        failed.contains("Metask's model list could not be read (no connection); the built-in one is shown · ctrl+r retries"),
        "{failed}"
    );
}

#[test]
fn a_refresh_that_fails_later_keeps_the_last_gateway_list_and_says_so() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    open_model(&mut d);
    gateway_answers(&mut d);
    d.kernel.refreshed_offers = Some(listing(
        Some(("failed", Some("rate limited"))),
        &[from_gateway()],
    ));
    let asking = until_the_gateway_answers(&mut d, ctrl('r'));
    assert!(asking.contains("glm-5.3"), "{asking}");
    assert!(!asking.contains("loading"), "{asking}");
    let stale = gateway_answers(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(stale.contains("glm-5.3"), "{stale}");
    assert!(
        stale.contains("Metask's model list did not refresh (rate limited); the last one is shown · ctrl+r retries"),
        "{stale}"
    );
    let again = until_the_gateway_answers(&mut d, ctrl('r'));
    assert_eq!(status(&d), Status::Ready);
    assert!(again.contains("glm-5.3"), "{again}");
    assert!(!again.contains("did not refresh"), "{again}");
    assert!(!again.contains("loading"), "{again}");
}

#[test]
fn opening_again_within_a_minute_lists_the_gateways_models_at_once() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    open_model(&mut d);
    gateway_answers(&mut d);
    d.event(key(KeyCode::Esc));
    d.state.clock += std::time::Duration::from_secs(30);
    let again = open_model(&mut d);
    assert_eq!(d.kernel.refreshes, 1);
    assert_eq!(status(&d), Status::Ready);
    assert!(again.contains("glm-5.3"), "{again}");
    assert!(!again.contains("loading"), "{again}");
    d.event(key(KeyCode::Esc));
    d.state.clock += std::time::Duration::from_secs(60);
    let later = open_model(&mut d);
    assert_eq!(d.kernel.refreshes, 2);
    assert!(later.contains("glm-5.3"), "{later}");
    assert!(!later.contains("loading"), "{later}");
}

#[test]
fn a_metask_key_without_a_sign_in_lists_its_built_in_models_at_once() {
    let (mut d, _dir) = driver(&["metask"], KEY);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("not_signed_in", None)), &[built_in()]));
    let at_once = open_model(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(at_once.contains("Claude Opus 4.6"), "{at_once}");
    assert!(!at_once.contains("loading"), "{at_once}");
    let after = gateway_answers(&mut d);
    assert!(after.contains("Claude Opus 4.6"), "{after}");
    assert!(!after.contains("could not be read"), "{after}");
}

#[test]
fn signing_out_forgets_that_the_gateway_answered() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    open_model(&mut d);
    gateway_answers(&mut d);
    d.event(key(KeyCode::Esc));
    d.kernel.json.insert(
        Slot::AuthLogout,
        Ok(r#"{"provider":"metask","known":true,"removed":{"session":true,"auth_file":false,"key":false},"revocation":"revoked","default_cleared":false,"api_key_env":false}"#.into()),
    );
    d.event(Event::Paste("/logout".into()));
    d.event(key(KeyCode::Enter));
    let before = d.kernel.refreshes;
    let again = open_model(&mut d);
    assert_eq!(d.kernel.refreshes, before + 1);
    assert_eq!(status(&d), Status::Loading);
    assert!(!again.contains("Claude"), "{again}");
}

#[test]
fn signing_out_of_another_provider_keeps_the_gateways_list() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    open_model(&mut d);
    gateway_answers(&mut d);
    d.event(key(KeyCode::Esc));
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"providers":[{"id":"metask","aliases":["anthropic"]},{"id":"deepseek","aliases":[]}]}"#.into()),
    );
    d.kernel.json.insert(
        Slot::AuthLogout,
        Ok(r#"{"provider":"deepseek","known":true,"label":"DeepSeek","accepts":{"key":true,"sign_in":false},"removed":{"key":true,"sign_in":false},"revocation":"none"}"#.into()),
    );
    d.event(Event::Paste("/logout deepseek".into()));
    d.event(key(KeyCode::Enter));
    let before = d.kernel.refreshes;
    let again = open_model(&mut d);
    assert_eq!(d.kernel.refreshes, before);
    assert_eq!(status(&d), Status::Ready);
    assert!(again.contains("glm-5.3"), "{again}");
}

const SIGNED_OUT: &str = r#"{"provider":"metask","known":true,"removed":{"session":true,"auth_file":false,"key":false},"revocation":"revoked","default_cleared":false,"api_key_env":false}"#;

#[test]
fn a_list_that_arrives_after_the_sign_out_does_not_stand_for_a_later_sign_in() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    open_model(&mut d);
    until_the_gateway_answers(&mut d, key(KeyCode::Esc));
    d.kernel
        .json
        .insert(Slot::AuthLogout, Ok(SIGNED_OUT.into()));
    until_the_gateway_answers(&mut d, Event::Paste("/logout".into()));
    until_the_gateway_answers(&mut d, key(KeyCode::Enter));
    assert_eq!(d.kernel.refreshes, 1);
    gateway_answers(&mut d);
    let before = d.kernel.refreshes;
    let again = open_model(&mut d);
    assert_eq!(d.kernel.refreshes, before + 1, "{again}");
    assert_eq!(status(&d), Status::Loading);
    assert!(!again.contains("Claude"), "{again}");
    let listed = gateway_answers(&mut d);
    assert!(listed.contains("glm-5.3"), "{listed}");
    d.event(key(KeyCode::Esc));
    let held = open_model(&mut d);
    assert_eq!(d.kernel.refreshes, before + 1);
    assert!(held.contains("glm-5.3"), "{held}");
}

const NOT_SIGNED_IN: &str = "not signed in";

#[test]
fn a_sign_in_the_kernel_answers_not_signed_in_for_is_said_instead_of_the_built_in_models() {
    let (mut d, _dir) = driver(&["metask", "deepseek"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in(), deepseek()]));
    d.kernel.refreshed_offers = Some(listing(
        Some(("not_signed_in", None)),
        &[built_in(), deepseek()],
    ));
    open_model(&mut d);
    let unread = gateway_answers(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(unread.contains("DeepSeek Flash"), "{unread}");
    assert!(!unread.contains("Claude"), "{unread}");
    let said = unread.split_whitespace().collect::<Vec<_>>().join(" ");
    assert!(
        said.contains(&format!(
            "Metask's model list could not be read ({NOT_SIGNED_IN}) · ctrl+r retries"
        )),
        "{unread}"
    );
}

#[test]
fn with_only_a_sign_in_the_kernel_answers_not_signed_in_for_the_picker_says_so() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("not_signed_in", None)), &[built_in()]));
    open_model(&mut d);
    let unread = gateway_answers(&mut d);
    assert_eq!(status(&d), Status::Failed);
    assert_eq!(
        unread.lines().collect::<Vec<_>>(),
        vec![
            "  Model (catalog unavailable)".to_string(),
            "  the model list could not be read".to_string(),
            format!("  Metask did not list its models: {NOT_SIGNED_IN}"),
            "  ctrl+r retry · esc cancel".to_string(),
        ]
    );
}

#[test]
fn not_signed_in_beside_a_metask_key_lists_the_keys_models_and_says_so() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN_AND_KEY);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("not_signed_in", None)), &[built_in()]));
    open_model(&mut d);
    let unread = gateway_answers(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(unread.contains("Claude Opus 4.6"), "{unread}");
    let said = unread.split_whitespace().collect::<Vec<_>>().join(" ");
    assert!(
        said.contains(&format!(
            "Metask's model list could not be read ({NOT_SIGNED_IN}); the built-in one is shown · ctrl+r retries"
        )),
        "{unread}"
    );
}

fn oldest_answer(d: &mut Driver) -> String {
    let msg = d.inbox.lock().unwrap().remove(0);
    until_the_gateway_answers(d, Event::Kernel(msg))
}

fn submit(d: &mut Driver, line: &str) -> String {
    until_the_gateway_answers(d, Event::Paste(line.into()));
    until_the_gateway_answers(d, key(KeyCode::Enter))
}

fn said(d: &Driver) -> Vec<String> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect()
}

fn times_said(d: &Driver, line: &str) -> usize {
    said(d).iter().filter(|t| t.as_str() == line).count()
}

#[test]
fn a_providers_refresh_overtaken_by_a_sign_out_reports_the_list_asked_for_afterwards() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    d.state.offer_in_use = Some("g1".into());
    submit(&mut d, "/providers refresh");
    assert_eq!(d.kernel.refreshes, 1);
    d.kernel
        .json
        .insert(Slot::AuthLogout, Ok(SIGNED_OUT.into()));
    d.kernel.refreshed_offers = Some(listing(Some(("not_signed_in", None)), &[built_in()]));
    submit(&mut d, "/logout");
    assert_eq!(d.kernel.refreshes, 2, "{:?}", said(&d));
    assert_eq!(d.inbox.lock().unwrap().len(), 2);
    oldest_answer(&mut d);
    assert_eq!(times_said(&d, REFRESHED), 0, "{:?}", said(&d));
    assert!(d.state.current_offer.is_none());
    assert!(d.state.providers_refresh);
    assert!(d.state.offers_awaited.any());
    oldest_answer(&mut d);
    assert_eq!(times_said(&d, REFRESHED), 0, "{:?}", said(&d));
    assert_eq!(times_said(&d, NOTHING_TO_REFRESH), 1, "{:?}", said(&d));
    assert!(!d.state.providers_refresh);
    assert!(!d.state.offers_awaited.any());
}

#[test]
fn a_providers_refresh_overtaken_by_a_sign_in_reports_the_list_asked_for_afterwards() {
    use metacodes_tui::app::reports;
    let (mut d, _dir) = driver(&["metask"], KEY);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("not_signed_in", None)), &[built_in()]));
    submit(&mut d, "/providers refresh");
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    d.kernel
        .json
        .insert(Slot::LoginComplete, Ok(r#"{"action":"finish"}"#.into()));
    d.apply_effects(vec![reports::ask(
        reports::Purpose::MetaskCompleted,
        Slot::LoginComplete,
        r#"{"action":"finish"}"#.into(),
    )]);
    assert_eq!(d.kernel.refreshes, 2);
    oldest_answer(&mut d);
    assert_eq!(times_said(&d, NOTHING_TO_REFRESH), 0, "{:?}", said(&d));
    assert!(d.state.providers_refresh);
    oldest_answer(&mut d);
    assert_eq!(times_said(&d, NOTHING_TO_REFRESH), 0, "{:?}", said(&d));
    assert_eq!(times_said(&d, REFRESHED), 1, "{:?}", said(&d));
}

#[test]
fn a_list_asked_for_before_the_sign_out_that_arrives_after_the_next_ask_is_not_its_answer() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    open_model(&mut d);
    until_the_gateway_answers(&mut d, key(KeyCode::Esc));
    d.kernel
        .json
        .insert(Slot::AuthLogout, Ok(SIGNED_OUT.into()));
    submit(&mut d, "/logout");
    assert_eq!(d.kernel.refreshes, 1);
    let asking = submit(&mut d, "/model");
    assert_eq!(d.kernel.refreshes, 2);
    assert_eq!(d.inbox.lock().unwrap().len(), 2);
    assert_eq!(status(&d), Status::Loading, "{asking}");
    let after_the_old_one = oldest_answer(&mut d);
    assert_eq!(status(&d), Status::Loading, "{after_the_old_one}");
    assert!(!after_the_old_one.contains("Claude"), "{after_the_old_one}");
    assert!(
        !after_the_old_one.contains("glm-5.3"),
        "{after_the_old_one}"
    );
    assert!(d.state.offers_awaited.any());
    until_the_gateway_answers(&mut d, key(KeyCode::Esc));
    submit(&mut d, "/logout");
    oldest_answer(&mut d);
    assert!(d.inbox.lock().unwrap().is_empty());
    let again = open_model(&mut d);
    assert_eq!(d.kernel.refreshes, 3);
    assert_eq!(status(&d), Status::Loading, "{again}");
    assert!(!again.contains("Claude"), "{again}");
    let listed = gateway_answers(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(listed.contains("glm-5.3"), "{listed}");
}

#[test]
fn an_answer_that_arrives_after_ctrl_r_asked_again_is_not_the_retrys_answer() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(
        Some(("failed", Some("no answer in time"))),
        &[built_in()],
    ));
    open_model(&mut d);
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    until_the_gateway_answers(&mut d, ctrl('r'));
    assert_eq!(d.kernel.refreshes, 2);
    let after_the_old_one = oldest_answer(&mut d);
    assert_eq!(status(&d), Status::Loading, "{after_the_old_one}");
    assert!(
        !after_the_old_one.contains("did not list"),
        "{after_the_old_one}"
    );
    assert!(d.state.offers_awaited.any());
    let listed = oldest_answer(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(listed.contains("glm-5.3"), "{listed}");
    assert!(!listed.contains("Claude"), "{listed}");
    assert!(!d.state.offers_awaited.any());
}

#[test]
fn asking_again_while_the_refresh_is_under_way_takes_that_refreshs_answer() {
    let (mut d, _dir) = driver(&["metask"], SIGN_IN);
    d.kernel.offers = Some(listing(None, &[built_in()]));
    d.kernel.refreshed_offers = Some(listing(Some(("listed", None)), &[from_gateway()]));
    open_model(&mut d);
    d.kernel.refresh_under_way = true;
    until_the_gateway_answers(&mut d, ctrl('r'));
    assert_eq!(d.kernel.refreshes, 2);
    assert_eq!(d.inbox.lock().unwrap().len(), 1);
    let listed = oldest_answer(&mut d);
    assert_eq!(status(&d), Status::Ready);
    assert!(listed.contains("glm-5.3"), "{listed}");
    assert!(!d.state.offers_awaited.any());
}
