mod common;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::calls::Ask;
use metacodes_tui::app::model_picker::Commit;
use metacodes_tui::app::model_picker::Scope;
use metacodes_tui::app::reports::Purpose;
use metacodes_tui::app::startup::NOT_SET_LINE;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::Slot;
use serde_json::json;

const OFFERS: &str = r#"{"offers":[
    {"offer_id":"o-m","offer_revision":1,"provider":"metask","channel":"default","model":"glm-5","display_name":"glm-5","protocol":"anthropic_messages","controls":[]},
    {"offer_id":"o-d","offer_revision":3,"provider":"deepseek","channel":"default","model":"deepseek-flash","display_name":"DeepSeek Flash","protocol":"openai_chat","limits":{"context_window":128000},
     "controls":[{"id":"reasoning_effort","kind":"enumeration","values":["low","high"]}]}]}"#;

const STILL_ROUTED: &str = "This session is still routed through it until you pick another route.";
const WAS_USING: &str =
    "This session was using it: no model is set up now (/model, or /login deepseek).";

fn route_on_deepseek() -> String {
    json!({
        "model": "deepseek-flash",
        "model_line": "deepseek-flash · stored key",
        "offer": "o-d",
        "provider": "DeepSeek",
        "endpoint": "http://127.0.0.1:9/chat/completions",
        "credential": "stored key",
        "metask_sign_in": false,
        "effort": "high",
        "failure_route": {"provider": "DeepSeek", "variables": ["DEEPSEEK_API_KEY"]},
    })
    .to_string()
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn said(d: &Driver) -> Vec<String> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect()
}

fn rebind(purpose: Purpose, provider: &str, result: Result<Reply, String>) -> Event {
    Event::KernelReply {
        ask: Ask::Rebind {
            purpose,
            provider: provider.into(),
            model: None,
            effort: None,
        },
        result,
    }
}

fn on_deepseek() -> (Driver, tempfile::TempDir) {
    let home = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, home.path());
    d.state.state_root = Some(home.path().to_path_buf());
    d.kernel.offers = Some(OFFERS.into());
    d.kernel.json.insert(Slot::Offers, Ok(OFFERS.into()));
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"providers":[{"id":"metask","aliases":["anthropic"]},{"id":"deepseek","aliases":[]}]}"#.into()),
    );
    d.kernel.json.insert(
        Slot::AuthLogout,
        Ok(r#"{"provider":"deepseek","known":true,"label":"DeepSeek","key_grant":false,"accepts":{"key":true,"sign_in":false},"removed":{"key":true,"sign_in":false},"revocation":"none","key_manage_url":null}"#.into()),
    );
    d.kernel.json.insert(
        Slot::Providers,
        Ok(r#"{"config_revision":4,"providers":[]}"#.into()),
    );
    d.event(rebind(
        Purpose::Rebound("deepseek".into()),
        "deepseek",
        Ok(Reply::Json(route_on_deepseek())),
    ));
    d.apply_effects(vec![Effect::LoadOffers]);
    assert_eq!(
        d.state.current_offer.as_ref().map(|o| o.offer_id.as_str()),
        Some("o-d")
    );
    (d, home)
}

fn logged_out_of_deepseek() -> (Driver, tempfile::TempDir) {
    let (mut d, home) = on_deepseek();
    d.kernel.refuse_adopt = Some("MissingCredential".into());
    send(&mut d, "/logout deepseek");
    assert!(d.state.info.unbound.is_some(), "{:?}", said(&d));
    assert_eq!(
        said(&d).iter().filter(|t| t.as_str() == WAS_USING).count(),
        1,
        "{:?}",
        said(&d)
    );
    (d, home)
}

fn nothing_is_left_of_the_route(d: &Driver) {
    let s = &d.state;
    assert_eq!(s.offer_in_use, None);
    assert_eq!(s.current_offer, None);
    assert_eq!(s.effort_levels, None);
    assert_eq!(s.route_provider, None);
    assert_eq!(s.route_endpoint, None);
    assert_eq!(s.credential_label, None);
    assert!(!s.metask_sign_in);
    assert_eq!(s.failure_route, None);
    assert_eq!(s.info.model, "");
    assert_eq!(s.info.model_line, NOT_SET_LINE);
}

fn route_on_metask() -> String {
    json!({
        "model": "glm-5",
        "model_line": "glm-5 · Metask",
        "offer": "o-m",
        "provider": "Metask",
        "endpoint": "http://127.0.0.1:9/v1/messages",
        "credential": "Metask",
        "metask_sign_in": true,
    })
    .to_string()
}

fn the_session_is_on_metask(d: &Driver) {
    let s = &d.state;
    assert_eq!(s.info.unbound, None);
    assert_eq!(s.offer_in_use.as_deref(), Some("o-m"));
    assert_eq!(
        s.current_offer.as_ref().map(|o| o.offer_id.as_str()),
        Some("o-m")
    );
    assert_eq!(s.effort_levels, Some(Vec::new()));
    assert_eq!(s.route_provider.as_deref(), Some("Metask"));
    assert_eq!(s.credential_label.as_deref(), Some("Metask"));
    assert!(s.metask_sign_in);
}

#[test]
fn a_logout_that_leaves_no_route_forgets_everything_read_from_the_route() {
    let (d, _home) = logged_out_of_deepseek();
    nothing_is_left_of_the_route(&d);
}

#[test]
fn a_metask_sign_out_that_leaves_no_route_forgets_everything_read_from_the_route() {
    let (mut d, _home) = on_deepseek();
    d.state.metask_sign_in = true;
    d.event(rebind(
        Purpose::MetaskSignedOut,
        "metask",
        Ok(Reply::Json(
            r#"{"unbound":"Signed out of Metask: no model is set up now."}"#.into(),
        )),
    ));
    assert!(d.state.info.unbound.is_some());
    nothing_is_left_of_the_route(&d);
}

#[test]
fn removing_the_provider_after_the_logout_does_not_say_the_session_is_routed_through_it() {
    let (mut d, _home) = logged_out_of_deepseek();
    d.kernel.json.insert(
        Slot::ProviderRemove,
        Ok(r#"{"definition":true,"settings":true,"key":{"removed":false},"login":{"removed":false}}"#.into()),
    );
    send(&mut d, "/providers remove deepseek");
    let all = said(&d);
    assert!(
        all.last()
            .is_some_and(|t| t.starts_with("Removed 'deepseek'")),
        "{all:?}"
    );
    assert!(!all.iter().any(|t| t.contains(STILL_ROUTED)), "{all:?}");

    let (mut d, _home) = logged_out_of_deepseek();
    d.kernel
        .json
        .insert(Slot::ProviderRemove, Err("builtin_id".into()));
    send(&mut d, "/providers remove deepseek");
    let all = said(&d);
    assert_eq!(
        all.last().map(String::as_str),
        Some("Removed the configuration for 'deepseek'."),
        "{all:?}"
    );
}

#[test]
fn an_alias_cannot_be_pinned_to_the_offer_the_session_was_on_before_the_logout() {
    let (mut d, home) = logged_out_of_deepseek();
    send(&mut d, "/alias pin work");
    assert_eq!(
        said(&d).last().map(String::as_str),
        Some(metacodes_tui::commands::alias::NO_OFFER)
    );
    let written = std::fs::read_to_string(home.path().join("config.json")).unwrap_or_default();
    assert!(!written.contains("o-d"), "{written}");
}

#[test]
fn a_second_logout_does_not_say_again_that_the_session_was_using_the_provider() {
    let (mut d, _home) = logged_out_of_deepseek();
    send(&mut d, "/logout deepseek");
    assert_eq!(
        said(&d).iter().filter(|t| t.as_str() == WAS_USING).count(),
        1,
        "{:?}",
        said(&d)
    );
}

#[test]
fn the_banner_after_clear_does_not_name_the_model_the_session_was_on_before_the_logout() {
    let (mut d, _home) = logged_out_of_deepseek();
    send(&mut d, "/clear");
    let banner = said(&d).first().cloned().unwrap_or_default();
    assert!(banner.contains(NOT_SET_LINE), "{banner}");
    assert!(!banner.contains("deepseek-flash"), "{banner}");
}

#[test]
fn a_login_that_binds_the_session_again_brings_its_offer() {
    let (mut d, _home) = logged_out_of_deepseek();
    d.event(rebind(
        Purpose::Rebound("metask".into()),
        "metask",
        Ok(Reply::Json(route_on_metask())),
    ));
    the_session_is_on_metask(&d);
}

#[test]
fn a_logout_that_moves_the_session_to_another_route_brings_that_routes_offer() {
    let (mut d, _home) = on_deepseek();
    d.event(rebind(
        Purpose::LoggedOut("deepseek".into()),
        "deepseek",
        Ok(Reply::Json(route_on_metask())),
    ));
    the_session_is_on_metask(&d);
}

#[test]
fn a_metask_sign_out_that_moves_the_session_to_a_key_brings_that_routes_offer() {
    let (mut d, _home) = on_deepseek();
    d.state.offer_in_use = Some("o-m".into());
    d.apply_effects(vec![Effect::LoadOffers]);
    d.event(rebind(
        Purpose::MetaskSignedOut,
        "metask",
        Ok(Reply::Json(
            json!({"switched": "DeepSeek · deepseek-flash", "route": route_on_deepseek()})
                .to_string(),
        )),
    ));
    let s = &d.state;
    assert_eq!(s.offer_in_use.as_deref(), Some("o-d"));
    assert_eq!(
        s.current_offer.as_ref().map(|o| o.offer_id.as_str()),
        Some("o-d")
    );
    assert_eq!(
        s.effort_levels,
        Some(vec!["low".to_string(), "high".to_string()])
    );
}

#[test]
fn choosing_a_model_after_the_logout_binds_the_session_and_brings_its_offer() {
    let (mut d, _home) = logged_out_of_deepseek();
    d.event(Event::ModelSelected {
        commit: Commit {
            offer_id: "o-m".into(),
            revision: 1,
            display_name: "glm-5".into(),
            controls: Vec::new(),
            effort_label: None,
            scope: Scope::Session,
            via: None,
        },
        result: Ok(route_on_metask()),
    });
    the_session_is_on_metask(&d);
    send(&mut d, "/alias pin work");
    assert_eq!(
        said(&d).last().map(String::as_str),
        Some("Pinned 'work' to metask/default glm-5")
    );
}

#[test]
fn choosing_another_model_moves_the_offer_in_use_with_it() {
    let (mut d, _home) = on_deepseek();
    d.event(Event::ModelSelected {
        commit: Commit {
            offer_id: "o-m".into(),
            revision: 1,
            display_name: "glm-5".into(),
            controls: Vec::new(),
            effort_label: None,
            scope: Scope::Session,
            via: None,
        },
        result: Ok(route_on_metask()),
    });
    the_session_is_on_metask(&d);
}
