mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::model_picker::Commit;
use metacodes_tui::app::model_picker::Scope;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;
use serde_json::json;

const REMINDER: &str = "No model is set up.\n  Sign in to Metask:            /login\n  How to: https://github.com/metask-ai/metacodes/blob/main/doc/LOCAL_CONFIG.md\n";

fn unbound() -> Driver {
    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    d.kernel.unbound = Some(REMINDER.into());
    d.state.info.unbound = Some(REMINDER.into());
    d.state.info.model_line = metacodes_tui::app::startup::NOT_SET_LINE.into();
    d
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn texts(d: &Driver) -> Vec<(CellKind, String)> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| (c.kind, c.text.clone()))
        .collect()
}

fn reminder_lines() -> Vec<(CellKind, String)> {
    REMINDER
        .trim_end_matches('\n')
        .split('\n')
        .map(|l| (CellKind::ResultDanger, l.to_string()))
        .collect()
}

#[test]
fn a_message_without_a_model_stays_in_history_and_gets_the_reminder() {
    let mut d = unbound();
    send(&mut d, "hello there");
    assert!(d.kernel.inputs.is_empty(), "{:?}", d.kernel.inputs);
    assert!(!d.state.is_generating());
    assert_eq!(
        d.state.history.last().map(String::as_str),
        Some("hello there")
    );
    let t = texts(&d);
    assert!(
        t.iter().any(|(_, line)| line.contains("hello there")),
        "{t:?}"
    );
    assert!(t.ends_with(&reminder_lines()), "{t:?}");
}

#[test]
fn commands_that_reach_a_model_are_refused_too() {
    for line in [
        "/retry",
        "/init",
        "/review",
        "/commit",
        "/edit 1 again",
        "/compact",
        "/goal run",
        "/goal run 2",
        "/loop on",
        "/loop on 3",
    ] {
        let mut d = unbound();
        send(&mut d, line);
        assert!(d.kernel.inputs.is_empty(), "{line}: {:?}", d.kernel.inputs);
        assert!(
            texts(&d).ends_with(&reminder_lines()),
            "{line}: {:?}",
            texts(&d)
        );
    }
    for line in [
        "/help",
        "/goal set tidy up",
        "/goal",
        "/loop off",
        "/loop status",
        "/goal runway",
        "/loop once",
    ] {
        let mut d = unbound();
        send(&mut d, line);
        assert!(!texts(&d).ends_with(&reminder_lines()), "{line}");
    }
}

#[test]
fn choosing_a_model_binds_the_session_and_messages_go_out_again() {
    let mut d = unbound();
    let commit = Commit {
        offer_id: "o-1".into(),
        revision: 1,
        display_name: "glm-5".into(),
        controls: Vec::new(),
        effort_label: None,
        scope: Scope::Session,
        via: None,
    };
    let route = json!({
        "model": "glm-5",
        "model_line": "glm-5 · Metask",
        "offer": "o-1",
        "provider": "Metask",
        "endpoint": "https://napi.example/v1/messages",
        "credential": "Metask",
        "effort": "low",
    })
    .to_string();
    d.event(Event::ModelSelected {
        commit,
        result: Ok(route),
    });
    assert_eq!(d.state.info.unbound, None);
    assert_eq!(d.state.info.model_line, "glm-5 · Metask");
    assert_eq!(d.state.credential_label.as_deref(), Some("Metask"));
    assert_eq!(d.state.effort.as_deref(), Some("low"));
    d.kernel.unbound = None;
    send(&mut d, "now it goes");
    assert_eq!(d.kernel.inputs, vec!["now it goes".to_string()]);
}

#[test]
fn status_without_a_model_says_not_set_and_skips_the_route_lines() {
    let mut d = unbound();
    d.kernel.json.insert(Slot::Describe, Ok("{}".into()));
    send(&mut d, "/status");
    let all: String = texts(&d).into_iter().map(|(_, t)| t + "\n").collect();
    assert!(
        all.contains("  Model:       not set — /login, or configure .env"),
        "{all}"
    );
    assert!(!all.contains("  Provider:"), "{all}");
    assert!(!all.contains("  Credential:"), "{all}");
    assert!(all.contains("  Permissions: "), "{all}");
}

#[test]
fn status_names_the_session_route_its_endpoint_and_credential() {
    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    d.state.offer_in_use = Some("o-d".into());
    d.state.route_provider = Some("DeepSeek".into());
    d.state.route_endpoint = Some("http://127.0.0.1:9/chat/completions".into());
    d.state.credential_label = Some("from .env".into());
    metacodes_tui::app::reports::adopt_offers(
        &mut d.state,
        &json!({"offers": [
            {"offer_id": "o-m", "revision": 1, "provider": "metask", "channel": "default", "model": "glm-5", "display_name": "glm-5", "protocol": "anthropic_messages", "default": true},
            {"offer_id": "o-d", "revision": 1, "provider": "deepseek", "channel": "default", "model": "deepseek-flash", "display_name": "DeepSeek Flash", "protocol": "openai_chat", "default": false, "limits": {"context_window": 128000}}
        ]})
        .to_string(),
    );
    d.kernel.json.insert(Slot::Describe, Ok("{}".into()));
    send(&mut d, "/status");
    let all: String = texts(&d).into_iter().map(|(_, t)| t + "\n").collect();
    assert!(all.contains("  Provider:    DeepSeek\n"), "{all}");
    assert!(
        all.contains("  Route:       default · openai_chat\n"),
        "{all}"
    );
    assert!(
        all.contains("  Endpoint:    http://127.0.0.1:9/chat/completions\n"),
        "{all}"
    );
    assert!(all.contains("  Credential:  from .env\n"), "{all}");
}

#[test]
fn a_route_outside_the_offer_list_is_not_mistaken_for_the_default_offer() {
    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    d.state.offer_in_use = None;
    d.state.route_provider = Some("DeepSeek".into());
    metacodes_tui::app::reports::adopt_offers(
        &mut d.state,
        &json!({"offers": [
            {"offer_id": "o-m", "revision": 1, "provider": "metask", "channel": "default", "model": "glm-5", "display_name": "glm-5", "protocol": "anthropic_messages", "default": true}
        ]})
        .to_string(),
    );
    assert!(d.state.current_offer.is_none());

    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    metacodes_tui::app::reports::adopt_offers(
        &mut d.state,
        &json!({"offers": [
            {"offer_id": "o-m", "revision": 1, "provider": "metask", "channel": "default", "model": "glm-5", "display_name": "glm-5", "protocol": "anthropic_messages", "default": true}
        ]})
        .to_string(),
    );
    assert_eq!(
        d.state.current_offer.as_ref().map(|o| o.offer_id.as_str()),
        Some("o-m")
    );
}

#[test]
fn the_first_start_notice_shows_only_when_nothing_is_set_up() {
    let mut d = unbound();
    assert!(!metacodes_tui::app::startup::starts_unconfigured(&d.state));
    d.state.info.first_start = true;
    assert!(metacodes_tui::app::startup::starts_unconfigured(&d.state));
}

#[test]
fn command_line_permission_rules_come_first_and_the_settings_file_is_a_layer() {
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::settings::PermissionPlaces;
    let dir = tempfile::tempdir().expect("dir");
    let settings = dir.path().join("extra.json");
    std::fs::write(
        &settings,
        r#"{"permissions":{"allow":["Read(./docs/**)"],"deny":["WebFetch"]}}"#,
    )
    .expect("write");
    let mut cli = CliPermissions {
        settings: Some(settings.clone()),
        ..CliPermissions::default()
    };
    cli.add_allowed("Read, Bash(git status) ,,");
    cli.add_disallowed("Bash(rm *)");
    let places = PermissionPlaces::discover(dir.path(), None).with_cli(cli);
    let rules = places.load();
    assert_eq!(
        rules.allow,
        vec!["Read", "Bash(git status)", "Read(./docs/**)"]
    );
    assert_eq!(rules.deny, vec!["Bash(rm *)", "WebFetch"]);
    assert_eq!(places.files().first(), Some(&settings));
    assert_eq!(places.layer_files().first(), Some(&("cli", settings)));
}
