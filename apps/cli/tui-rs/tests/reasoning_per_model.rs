mod common;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::calls::Ask;
use metacodes_tui::app::dispatch;
use metacodes_tui::app::metask::Stage;
use metacodes_tui::app::model_picker::Key;
use metacodes_tui::app::model_picker::ModelKey;
use metacodes_tui::app::model_picker::Outcome;
use metacodes_tui::app::model_picker::Picker;
use metacodes_tui::app::model_picker::parse_offers;
use metacodes_tui::app::reports;
use metacodes_tui::app::reports::Purpose;
use metacodes_tui::app::run::Pending;
use metacodes_tui::app::run::apply_all;
use metacodes_tui::app::startup_effects;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::Slot;
use metacodes_tui::route::RouteSummary;
use metacodes_tui::route::credentials::Origin;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::view;
use serde_json::json;

fn offer(id: &str, provider: &str, model: &str, name: &str, controls: serde_json::Value) -> String {
    json!({
        "offer_id": id,
        "offer_revision": 1,
        "provider": provider,
        "channel": "default",
        "model": model,
        "display_name": name,
        "protocol": "anthropic_messages",
        "limits": {"context_window": 200_000},
        "controls": controls,
    })
    .to_string()
}

fn five_class_catalog() -> String {
    let offers = [
        offer(
            "o-hy4",
            "metask",
            "hy4-flash",
            "HY4 Flash",
            json!([{
                "id": "reasoning_effort",
                "label": "Reasoning effort",
                "kind": "enumeration",
                "values": ["none", "low", "high"],
                "default": "high",
            }]),
        ),
        offer(
            "o-glm",
            "metask",
            "glm-5.3-flash",
            "GLM 5.3 Flash",
            json!([{
                "id": "reasoning_effort",
                "label": "Reasoning effort",
                "kind": "enumeration",
                "values": ["low", "high", "max"],
                "default": "max",
            }]),
        ),
        offer(
            "o-mimo-pro",
            "metask",
            "mimo-v2.6-pro",
            "MiMo v2.6 Pro",
            json!([{
                "id": "reasoning_effort",
                "label": "Thinking",
                "kind": "enumeration",
                "values": ["none", "medium"],
                "default": "none",
            }]),
        ),
        offer(
            "o-mimo-flash",
            "metask",
            "mimo-v2.6-flash",
            "MiMo v2.6 Flash",
            json!([]),
        ),
        offer(
            "o-gemini",
            "metask",
            "gemini-3.8-flash",
            "Gemini 3.8 Flash",
            json!([]),
        ),
        offer(
            "o-disable-none",
            "metask",
            "disable-default-none",
            "Disable Default None",
            json!([{
                "id": "reasoning_effort",
                "label": "Thinking",
                "kind": "enumeration",
                "values": ["none"],
                "default": "none",
            }]),
        ),
        offer(
            "o-disable-unset",
            "metask",
            "disable-default-null",
            "Disable Default Null",
            json!([{
                "id": "reasoning_effort",
                "label": "Thinking",
                "kind": "enumeration",
                "values": ["none"],
                "default": null,
            }]),
        ),
    ];
    format!(r#"{{"offers":[{}]}}"#, offers.join(","))
}

fn picker_lines(picker: &Picker) -> Vec<String> {
    view::model_picker::lines(picker, 120, false)
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn effort_calls(d: &Driver) -> Vec<serde_json::Value> {
    d.kernel
        .calls
        .iter()
        .filter_map(|call| match call {
            Call::Json(Slot::SetReasoningEffort, body) => {
                Some(serde_json::from_str(body).expect("json"))
            }
            _ => None,
        })
        .collect()
}

#[test]
fn adopt_route_clears_effort_when_null_or_absent() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.effort = Some("high".into());
    let _ = reports::adopt_route(
        &mut d.state,
        &json!({"model": "gemini-3.8-flash", "effort": null}).to_string(),
    );
    assert_eq!(d.state.effort, None);
    d.state.effort = Some("low".into());
    let _ = reports::adopt_route(
        &mut d.state,
        &json!({"model": "mimo-v2.6-flash"}).to_string(),
    );
    assert_eq!(d.state.effort, None);
}

#[test]
fn unchosen_model_highlights_default_but_commits_no_reasoning_control() {
    let mut p = Picker::open(Some("o-hy4".into()), None);
    p.adopt(Ok(parse_offers(&five_class_catalog())));
    let hy4 = p.focused_offer().unwrap().clone();
    assert_eq!(p.effective_value(&hy4.controls[0]), Some("high"));
    let lines = picker_lines(&p);
    assert!(
        lines.iter().any(|l| l.contains("off")
            && l.contains("low")
            && l.contains("[high]")
            && !l.contains("default")),
        "{lines:#?}"
    );
    assert!(
        lines
            .iter()
            .any(|l| l.contains("Deep reasoning for multi-step problems · model default")),
        "{lines:#?}"
    );
    let Outcome::Commit(commit) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert_eq!(commit.offer_id, "o-hy4");
    assert!(commit.controls.is_empty(), "{:?}", commit.controls);
}

#[test]
fn per_model_choice_does_not_bleed_across_models_and_is_remembered_on_return() {
    let mut p = Picker::open(Some("o-hy4".into()), None);
    p.adopt(Ok(parse_offers(&five_class_catalog())));
    p.on_key(Key::Left);
    let hy4 = p.focused_offer().unwrap().clone();
    assert_eq!(p.effective_value(&hy4.controls[0]), Some("low"));
    p.on_key(Key::Down);
    let glm = p.focused_offer().unwrap().clone();
    assert_eq!(glm.offer_id, "o-glm");
    assert_eq!(p.effective_value(&glm.controls[0]), Some("max"));
    let Outcome::Commit(glm_commit) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert!(glm_commit.controls.is_empty(), "{:?}", glm_commit.controls);
    p.on_key(Key::Up);
    let back = p.focused_offer().unwrap().clone();
    assert_eq!(back.offer_id, "o-hy4");
    assert_eq!(p.effective_value(&back.controls[0]), Some("low"));
    let Outcome::Commit(hy4_commit) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert_eq!(
        hy4_commit.controls,
        vec![("reasoning_effort".into(), "low".into())]
    );
}

#[test]
fn explicitly_selecting_default_level_commits_that_level() {
    let mut p = Picker::open(Some("o-hy4".into()), None);
    p.adopt(Ok(parse_offers(&five_class_catalog())));
    p.on_key(Key::Left);
    p.on_key(Key::Right);
    let Outcome::Commit(commit) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert_eq!(
        commit.controls,
        vec![("reasoning_effort".into(), "high".into())]
    );
}

#[test]
fn catalog_refresh_removing_remembered_effort_falls_back_to_default_and_none() {
    let initial = format!(
        r#"{{"offers":[{}]}}"#,
        offer(
            "o-hy4",
            "metask",
            "hy4-flash",
            "HY4 Flash",
            json!([{
                "id": "reasoning_effort",
                "label": "Reasoning effort",
                "kind": "enumeration",
                "values": ["none", "low", "medium", "high"],
                "default": "high",
            }]),
        )
    );
    let updated = format!(
        r#"{{"offers":[{}]}}"#,
        offer(
            "o-hy4",
            "metask",
            "hy4-flash",
            "HY4 Flash",
            json!([{
                "id": "reasoning_effort",
                "label": "Reasoning effort",
                "kind": "enumeration",
                "values": ["none", "low", "high"],
                "default": "high",
            }]),
        )
    );
    let mut p = Picker::open(Some("o-hy4".into()), None);
    p.adopt(Ok(parse_offers(&initial)));
    p.on_key(Key::Left);
    assert_eq!(
        p.effective_value(&p.focused_offer().unwrap().controls[0]),
        Some("medium")
    );
    p.adopt(Ok(parse_offers(&updated)));
    assert_eq!(
        p.effective_value(&p.focused_offer().unwrap().controls[0]),
        Some("high")
    );
    let Outcome::Commit(commit) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert!(commit.controls.is_empty(), "{:?}", commit.controls);
}

#[test]
fn thinking_switch_displays_off_and_on_and_effort_command_supports_on_off_default() {
    let mut p = Picker::open(Some("o-mimo-pro".into()), None);
    p.adopt(Ok(parse_offers(&five_class_catalog())));
    let lines = picker_lines(&p);
    assert!(
        lines
            .windows(2)
            .any(|w| w[0].contains("Thinking") && w[1].contains("[off]") && w[1].contains("on")),
        "{lines:#?}"
    );
    let Outcome::Commit(unchosen) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert!(unchosen.controls.is_empty(), "{:?}", unchosen.controls);
    p.on_key(Key::Right);
    let lines = picker_lines(&p);
    assert!(
        lines
            .windows(2)
            .any(|w| w[0].contains("Thinking") && w[1].contains("off") && w[1].contains("[on]")),
        "{lines:#?}"
    );
    let Outcome::Commit(on_commit) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert_eq!(
        on_commit.controls,
        vec![("reasoning_effort".into(), "medium".into())]
    );

    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-mimo-pro".into());
    reports::adopt_offers(&mut d.state, &five_class_catalog());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"medium"}"#.into()),
    );
    send(&mut d, "/effort on");
    assert_eq!(d.state.effort.as_deref(), Some("medium"));
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"none"}"#.into()),
    );
    send(&mut d, "/effort off");
    assert_eq!(d.state.effort.as_deref(), Some("none"));
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );
    send(&mut d, "/effort default");
    assert_eq!(d.state.effort, None);
    assert_eq!(
        effort_calls(&d),
        vec![
            json!({"reasoning_effort": "medium"}),
            json!({"reasoning_effort": "none"}),
            json!({"reasoning_effort": null}),
        ]
    );
}

#[test]
fn disable_only_models_offer_default_and_off_with_proper_highlight() {
    let mut p = Picker::open(Some("o-disable-none".into()), None);
    p.adopt(Ok(parse_offers(&five_class_catalog())));
    let lines = picker_lines(&p);
    assert!(
        lines
            .iter()
            .any(|l| l.contains("default") && l.contains("[off]")),
        "{lines:#?}"
    );
    let Outcome::Commit(unchosen) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert!(unchosen.controls.is_empty(), "{:?}", unchosen.controls);
    p.on_key(Key::Left);
    let lines = picker_lines(&p);
    assert!(
        lines
            .iter()
            .any(|l| l.contains("[default]") && l.contains("off")),
        "{lines:#?}"
    );
    p.on_key(Key::Right);
    let Outcome::Commit(explicit_off) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert_eq!(
        explicit_off.controls,
        vec![("reasoning_effort".into(), "none".into())]
    );

    let mut p2 = Picker::open(Some("o-disable-unset".into()), None);
    p2.adopt(Ok(parse_offers(&five_class_catalog())));
    let lines2 = picker_lines(&p2);
    assert!(
        lines2
            .iter()
            .any(|l| l.contains("[default]") && l.contains("off")),
        "{lines2:#?}"
    );
}

#[test]
fn empty_controls_model_rejects_effort_command_cleanly() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-gemini".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );
    reports::adopt_offers(&mut d.state, &five_class_catalog());
    for cmd in ["/effort high", "/effort on", "/effort off"] {
        send(&mut d, cmd);
        let cell = d.state.transcript.cells().last().unwrap();
        assert_eq!(cell.kind, CellKind::ResultDanger, "{cmd}");
        assert!(
            cell.text.contains("takes no reasoning level to choose"),
            "{cmd}: {}",
            cell.text
        );
    }
    assert!(effort_calls(&d).is_empty());

    send(&mut d, "/effort default");
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);
}

#[test]
fn effort_command_rejects_unsupported_levels_for_model_shape() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-glm".into());
    reports::adopt_offers(&mut d.state, &five_class_catalog());
    send(&mut d, "/effort off");
    assert!(effort_calls(&d).is_empty());
    send(&mut d, "/effort on");
    assert!(effort_calls(&d).is_empty());

    d.state.offer_in_use = Some("o-mimo-pro".into());
    reports::adopt_offers(&mut d.state, &five_class_catalog());
    send(&mut d, "/effort high");
    assert!(effort_calls(&d).is_empty());
}

#[test]
fn driver_switch_preserves_per_model_effort_without_bleeding_across_models() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.kernel.offers = Some(five_class_catalog());
    d.kernel.offer_in_use = Some("o-hy4".into());
    d.kernel.route = Some(RouteSummary {
        provider: "metask".into(),
        provider_name: "Metask".into(),
        channel: "default".into(),
        offer_id: Some("o-hy4".into()),
        model: "hy4-flash".into(),
        endpoint: "http://127.0.0.1:9/v1/messages".into(),
        origin: Origin::Environment,
        effort: None,
    });
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    reports::adopt_offers(&mut d.state, &five_class_catalog());

    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"low"}"#.into()),
    );
    send(&mut d, "/effort low");
    assert_eq!(d.state.effort.as_deref(), Some("low"));
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("metask", "hy4-flash"))
            .map(String::as_str),
        Some("low")
    );

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('o'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(d.kernel.selections.last().unwrap().offer_id, "o-glm");
    assert!(d.kernel.selections.last().unwrap().controls.is_empty());
    assert_eq!(d.state.effort, None);

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('o'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Key(KeyEvent::new(KeyCode::Up, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(d.kernel.selections.last().unwrap().offer_id, "o-hy4");
    assert_eq!(
        d.kernel.selections.last().unwrap().controls,
        vec![("reasoning_effort".into(), "low".into())]
    );
    assert_eq!(d.state.effort.as_deref(), Some("low"));

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('o'),
        KeyModifiers::CONTROL,
    )));
    for _ in 0..4 {
        d.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    }
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(d.kernel.selections.last().unwrap().offer_id, "o-gemini");
    assert!(d.kernel.selections.last().unwrap().controls.is_empty());
    assert_eq!(d.state.effort, None);
}

#[test]
fn remembered_efforts_isolate_providers_and_share_channels() {
    let offers_json = format!(
        r#"{{"offers":[{},{},{}]}}"#,
        json!({
            "offer_id": "m-msg",
            "offer_revision": 1,
            "provider": "metask",
            "channel": "default",
            "region": "messages",
            "model": "glm-5",
            "display_name": "GLM 5",
            "protocol": "anthropic_messages",
            "limits": {"context_window": 200_000},
            "controls": [{"id": "reasoning_effort", "label": "Reasoning effort", "kind": "enumeration", "values": ["none", "low", "high"], "default": "high"}],
        }),
        json!({
            "offer_id": "m-chat",
            "offer_revision": 1,
            "provider": "metask",
            "channel": "chat-completions",
            "region": "chat",
            "model": "glm-5",
            "display_name": "GLM 5",
            "protocol": "openai_chat",
            "limits": {"context_window": 200_000},
            "controls": [{"id": "reasoning_effort", "label": "Reasoning effort", "kind": "enumeration", "values": ["none", "low", "high"], "default": "high"}],
        }),
        json!({
            "offer_id": "d-direct",
            "offer_revision": 1,
            "provider": "deepseek",
            "channel": "default",
            "model": "glm-5",
            "display_name": "GLM 5",
            "protocol": "openai_chat",
            "limits": {"context_window": 200_000},
            "controls": [{"id": "reasoning_effort", "label": "Reasoning effort", "kind": "enumeration", "values": ["low", "high"], "default": "high"}],
        }),
    );
    let mut p = Picker::open(Some("m-msg".into()), None);
    p.adopt(Ok(parse_offers(&offers_json)));
    p.on_key(Key::Left);
    assert_eq!(
        p.effective_value(&p.focused_offer().unwrap().controls[0]),
        Some("low")
    );
    p.on_key(Key::Down);
    p.on_key(Key::Down);
    assert_eq!(p.focused_offer().unwrap().offer_id, "m-chat");
    assert_eq!(
        p.effective_value(&p.focused_offer().unwrap().controls[0]),
        Some("low")
    );
    p.on_key(Key::Down);
    assert_eq!(p.focused_offer().unwrap().offer_id, "d-direct");
    assert_eq!(
        p.effective_value(&p.focused_offer().unwrap().controls[0]),
        Some("high")
    );
    let Outcome::Commit(direct_commit) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert!(direct_commit.controls.is_empty());
}

#[test]
fn startup_effects_triggers_refresh_only_on_metask_route() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    assert!(startup_effects(&d.state).is_empty());

    d.state.route_model = Some(ModelKey::new("deepseek", "deepseek-chat"));
    assert!(startup_effects(&d.state).is_empty());

    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    assert_eq!(startup_effects(&d.state), vec![Effect::RefreshOffers]);

    d.state.credential_label = Some(Origin::Metask.label().into());
    assert_eq!(startup_effects(&d.state), vec![Effect::RefreshOffers]);

    d.state.credential_label = Some(Origin::Flag.label().into());
    assert!(startup_effects(&d.state).is_empty());

    d.state.credential_label = Some(Origin::MetaskSignIn.label().into());
    d.state.route_model = None;
    d.state.metask_sign_in = true;
    assert_eq!(startup_effects(&d.state), vec![Effect::RefreshOffers]);
}

#[test]
fn effort_default_during_reply_queues_and_clears_effort_after_reply() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user q\nassistant a\nend\n", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    d.state.effort = Some("low".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "low".into());
    reports::adopt_offers(&mut d.state, &five_class_catalog());
    d.advance(2);
    assert!(d.state.is_generating());
    send(&mut d, "/effort default");
    assert!(effort_calls(&d).is_empty());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );
    d.advance(1);
    assert!(!d.state.is_generating());
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);
    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
}

fn streaming_driver(dir: &std::path::Path, offer_id: &str, model: &str) -> Driver {
    let mut d = Driver::new("user q\nassistant a\nend\n", 100, 30, dir);
    let catalog = five_class_catalog();
    d.kernel.offers = Some(catalog.clone());
    d.kernel.offer_in_use = Some(offer_id.into());
    d.kernel.route = Some(RouteSummary {
        provider: "metask".into(),
        provider_name: "Metask".into(),
        channel: "default".into(),
        offer_id: Some(offer_id.into()),
        model: model.into(),
        endpoint: "http://127.0.0.1:9/v1/messages".into(),
        origin: Origin::Environment,
        effort: None,
    });
    d.state.offer_in_use = Some(offer_id.into());
    d.state.route_model = Some(ModelKey::new("metask", model));
    reports::adopt_offers(&mut d.state, &catalog);
    d.advance(2);
    assert!(d.state.is_generating());
    d.kernel.refuse_selection = Some("Busy".into());
    d
}

fn queue_model_pick(d: &mut Driver, filter: &str) {
    send(d, "/model");
    d.event(Event::Paste(filter.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

#[test]
fn streaming_model_and_effort_in_both_orders_reject_no_controls_target() {
    for model_first in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = streaming_driver(dir.path(), "o-hy4", "hy4-flash");
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":"high"}"#.into()),
        );
        if model_first {
            queue_model_pick(&mut d, "Gemini 3.8");
            send(&mut d, "/effort high");
        } else {
            send(&mut d, "/effort high");
            queue_model_pick(&mut d, "Gemini 3.8");
        }
        assert!(effort_calls(&d).is_empty());
        d.kernel.refuse_selection = None;
        d.advance(1);
        assert!(!d.state.is_generating());
        assert_eq!(d.state.offer_in_use.as_deref(), Some("o-gemini"));
        assert_eq!(d.state.effort, None);
        assert!(d.state.pending_effort.is_none());
        assert!(
            effort_calls(&d).is_empty(),
            "model_first={model_first} sent incompatible effort: {:?}",
            effort_calls(&d)
        );
        assert!(
            d.state.transcript.cells().iter().any(|c| {
                c.kind == CellKind::ResultDanger && c.text.starts_with("/effort failed:")
            }),
            "model_first={model_first} missing /effort failed cell"
        );
    }
}

#[test]
fn streaming_model_and_effort_in_both_orders_reject_unsupported_level() {
    for model_first in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = streaming_driver(dir.path(), "o-hy4", "hy4-flash");
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":"none"}"#.into()),
        );
        if model_first {
            queue_model_pick(&mut d, "GLM 5.3");
            send(&mut d, "/effort off");
        } else {
            send(&mut d, "/effort off");
            queue_model_pick(&mut d, "GLM 5.3");
        }
        assert!(effort_calls(&d).is_empty());
        d.kernel.refuse_selection = None;
        d.advance(1);
        assert!(!d.state.is_generating());
        assert_eq!(d.state.offer_in_use.as_deref(), Some("o-glm"));
        assert_eq!(d.state.effort, None);
        assert!(d.state.pending_effort.is_none());
        assert!(
            effort_calls(&d).is_empty(),
            "model_first={model_first} sent incompatible effort: {:?}",
            effort_calls(&d)
        );
        assert!(
            d.state.transcript.cells().iter().any(|c| {
                c.kind == CellKind::ResultDanger && c.text.starts_with("/effort failed:")
            }),
            "model_first={model_first} missing /effort failed cell"
        );
    }
}

#[test]
fn streaming_model_and_effort_in_both_orders_succeed_on_post_switch_model() {
    for model_first in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = streaming_driver(dir.path(), "o-gemini", "gemini-3.8-flash");
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":"low"}"#.into()),
        );
        if model_first {
            queue_model_pick(&mut d, "HY4");
            send(&mut d, "/effort low");
        } else {
            send(&mut d, "/effort low");
            queue_model_pick(&mut d, "HY4");
        }
        assert!(effort_calls(&d).is_empty());
        d.kernel.refuse_selection = None;
        d.advance(1);
        assert!(!d.state.is_generating());
        assert_eq!(d.state.offer_in_use.as_deref(), Some("o-hy4"));
        assert_eq!(
            effort_calls(&d),
            vec![json!({"reasoning_effort": "low"})],
            "model_first={model_first}"
        );
        assert_eq!(d.state.effort.as_deref(), Some("low"));
        assert_eq!(
            d.state
                .remembered_efforts
                .get(&ModelKey::new("metask", "hy4-flash"))
                .map(String::as_str),
            Some("low")
        );
        assert!(d.state.pending_effort.is_none());
    }

    for model_first in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = streaming_driver(dir.path(), "o-glm", "glm-5.3-flash");
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":"medium"}"#.into()),
        );
        if model_first {
            queue_model_pick(&mut d, "MiMo v2.6 Pro");
            send(&mut d, "/effort on");
        } else {
            send(&mut d, "/effort on");
            queue_model_pick(&mut d, "MiMo v2.6 Pro");
        }
        assert!(effort_calls(&d).is_empty());
        d.kernel.refuse_selection = None;
        d.advance(1);
        assert!(!d.state.is_generating());
        assert_eq!(d.state.offer_in_use.as_deref(), Some("o-mimo-pro"));
        assert_eq!(
            effort_calls(&d),
            vec![json!({"reasoning_effort": "medium"})],
            "model_first={model_first}"
        );
        assert_eq!(d.state.effort.as_deref(), Some("medium"));
        assert_eq!(
            d.state
                .remembered_efforts
                .get(&ModelKey::new("metask", "mimo-v2.6-pro"))
                .map(String::as_str),
            Some("medium")
        );
        assert!(d.state.pending_effort.is_none());
    }

    for model_first in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = streaming_driver(dir.path(), "o-gemini", "gemini-3.8-flash");
        d.state
            .remembered_efforts
            .insert(ModelKey::new("metask", "hy4-flash"), "high".into());
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":null}"#.into()),
        );
        if model_first {
            queue_model_pick(&mut d, "HY4");
            send(&mut d, "/effort default");
        } else {
            send(&mut d, "/effort default");
            queue_model_pick(&mut d, "HY4");
        }
        d.kernel.refuse_selection = None;
        d.advance(1);
        assert_eq!(d.state.offer_in_use.as_deref(), Some("o-hy4"));
        assert_eq!(
            effort_calls(&d),
            vec![json!({"reasoning_effort": null})],
            "model_first={model_first}"
        );
        assert_eq!(d.state.effort, None);
        assert!(
            !d.state
                .remembered_efforts
                .contains_key(&ModelKey::new("metask", "hy4-flash"))
        );
    }
}

fn open_metask_login_dialog(d: &mut Driver) {
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[{"id":"metask","label":"Metask","aliases":[],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["device_code"]}]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"nothing_replaced","default_forgotten":false}"#.into()),
    );
    d.kernel
        .json
        .insert(Slot::ProviderSetDefault, Ok("{}".into()));
    send(d, "/login metask");
    d.kernel.json.insert(
        Slot::LoginPoll,
        Ok(r#"{"state":"awaiting_completion","transcript":"","models":[{"id":"hy4-flash","max_input_tokens":200000,"max_output_tokens":8192,"efforts":["none","low","high"],"effort_vocabulary":"neutral"}]}"#.into()),
    );
    d.event(Event::Tick);
    assert!(d.state.metask_dialog.is_some());
}

fn metask_bound_route_json(offer_id: &str, model: &str, effort: Option<&str>) -> String {
    json!({
        "model": model,
        "model_line": format!("{model} · Metask"),
        "offer": offer_id,
        "provider": "Metask",
        "provider_id": "metask",
        "model_id": model,
        "endpoint": "https://gw.example/v1/messages",
        "credential": "Metask",
        "metask_sign_in": true,
        "effort": effort,
    })
    .to_string()
}

#[test]
fn metask_login_bound_syncs_remembered_efforts_on_some_and_none() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.kernel.offers = Some(five_class_catalog());
    d.kernel.route = Some(RouteSummary {
        provider: "metask".into(),
        provider_name: "Metask".into(),
        channel: "default".into(),
        offer_id: Some("o-hy4".into()),
        model: "hy4-flash".into(),
        endpoint: "https://gw.example/v1/messages".into(),
        origin: Origin::MetaskSignIn,
        effort: Some("low".into()),
    });
    open_metask_login_dialog(&mut d);
    d.event(Event::KernelReply {
        ask: Ask::Rebind {
            purpose: Purpose::MetaskBound,
            provider: "metask".into(),
            model: Some("hy4-flash".into()),
            effort: Some("low".into()),
        },
        result: Ok(Reply::Json(metask_bound_route_json(
            "o-hy4",
            "hy4-flash",
            Some("low"),
        ))),
    });
    assert_eq!(d.state.effort.as_deref(), Some("low"));
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("metask", "hy4-flash"))
            .map(String::as_str),
        Some("low")
    );
    queue_model_pick(&mut d, "GLM 5.3");
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-glm"));
    queue_model_pick(&mut d, "HY4");
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-hy4"));
    assert_eq!(
        d.kernel.selections.last().unwrap().controls,
        vec![("reasoning_effort".into(), "low".into())]
    );
    assert_eq!(d.state.effort.as_deref(), Some("low"));

    open_metask_login_dialog(&mut d);
    d.event(Event::KernelReply {
        ask: Ask::Rebind {
            purpose: Purpose::MetaskBound,
            provider: "metask".into(),
            model: Some("hy4-flash".into()),
            effort: None,
        },
        result: Ok(Reply::Json(metask_bound_route_json(
            "o-hy4",
            "hy4-flash",
            None,
        ))),
    });
    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
    send(&mut d, "/model");
    let picker = d.state.picker.as_ref().expect("picker");
    assert_eq!(
        picker.effective_value(&picker.focused_offer().unwrap().controls[0]),
        Some("high")
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d.kernel.selections.last().unwrap().controls.is_empty());
}

#[test]
fn metask_login_chat_bound_syncs_remembered_efforts_on_some_and_none() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.kernel.offers = Some(five_class_catalog());
    d.kernel.route = Some(RouteSummary {
        provider: "metask".into(),
        provider_name: "Metask".into(),
        channel: "default".into(),
        offer_id: Some("o-hy4".into()),
        model: "hy4-flash".into(),
        endpoint: "https://gw.example/v1/messages".into(),
        origin: Origin::MetaskSignIn,
        effort: Some("low".into()),
    });
    open_metask_login_dialog(&mut d);
    d.event(Event::KernelReply {
        ask: Ask::Rebind {
            purpose: Purpose::MetaskChatBound(
                r#"{"replaced":"nothing_replaced","default_forgotten":false}"#.into(),
            ),
            provider: "metask".into(),
            model: Some("hy4-flash".into()),
            effort: Some("low".into()),
        },
        result: Ok(Reply::Json(metask_bound_route_json(
            "o-hy4",
            "hy4-flash",
            Some("low"),
        ))),
    });
    assert_eq!(d.state.effort.as_deref(), Some("low"));
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("metask", "hy4-flash"))
            .map(String::as_str),
        Some("low")
    );
    queue_model_pick(&mut d, "GLM 5.3");
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-glm"));
    queue_model_pick(&mut d, "HY4");
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-hy4"));
    assert_eq!(
        d.kernel.selections.last().unwrap().controls,
        vec![("reasoning_effort".into(), "low".into())]
    );
    assert_eq!(d.state.effort.as_deref(), Some("low"));

    open_metask_login_dialog(&mut d);
    d.event(Event::KernelReply {
        ask: Ask::Rebind {
            purpose: Purpose::MetaskChatBound(
                r#"{"replaced":"nothing_replaced","default_forgotten":false}"#.into(),
            ),
            provider: "metask".into(),
            model: Some("hy4-flash".into()),
            effort: None,
        },
        result: Ok(Reply::Json(metask_bound_route_json(
            "o-hy4",
            "hy4-flash",
            None,
        ))),
    });
    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
    send(&mut d, "/model");
    let picker = d.state.picker.as_ref().expect("picker");
    assert_eq!(
        picker.effective_value(&picker.focused_offer().unwrap().controls[0]),
        Some("high")
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d.kernel.selections.last().unwrap().controls.is_empty());
}

#[test]
fn streaming_effort_without_model_switch_validates_on_run_end() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = streaming_driver(dir.path(), "o-gemini", "gemini-3.8-flash");
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"high"}"#.into()),
    );
    send(&mut d, "/effort high");
    assert!(effort_calls(&d).is_empty());
    d.advance(1);
    assert!(!d.state.is_generating());
    assert!(effort_calls(&d).is_empty());
    assert!(d.state.pending_effort.is_none());
    assert!(d.state.transcript.cells().iter().any(|c| {
        c.kind == CellKind::ResultDanger
            && c.text == "/effort failed: the current model takes no reasoning level to choose"
    }));
}

#[test]
fn streaming_failed_model_switch_applies_pending_effort_to_previous_route() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = streaming_driver(dir.path(), "o-hy4", "hy4-flash");
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"low"}"#.into()),
    );
    queue_model_pick(&mut d, "Gemini 3.8");
    send(&mut d, "/effort low");
    d.kernel.refuse_selection = Some("NoCredential".into());
    d.advance(1);
    assert!(!d.state.is_generating());
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-hy4"));
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": "low"})]);
    assert_eq!(d.state.effort.as_deref(), Some("low"));
    assert!(d.state.pending_effort.is_none());
}

fn fallback_route_json(provider_id: &str, model_id: &str, effort: Option<&str>) -> String {
    json!({
        "model": model_id,
        "model_line": format!("{model_id} · {provider_id}"),
        "offer": format!("o-{model_id}"),
        "provider": provider_id,
        "provider_id": provider_id,
        "model_id": model_id,
        "endpoint": "https://api.example/v1/chat/completions",
        "credential": provider_id,
        "metask_sign_in": false,
        "effort": effort,
    })
    .to_string()
}

#[test]
fn sign_out_logout_and_provider_removed_purge_remembered_efforts_case_insensitively() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("Metask", "hy4-flash"), "low".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("deepseek", "deepseek-chat"), "high".into());
    let _ = reports::reply(
        &mut d.state,
        Purpose::MetaskSignedOut,
        Ok(Reply::Json(json!({"unbound": "Signed out"}).to_string())),
    );
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("Metask", "hy4-flash"))
    );
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("deepseek", "deepseek-chat"))
            .map(String::as_str),
        Some("high")
    );

    d.state
        .remembered_efforts
        .insert(ModelKey::new("METASK", "glm-5"), "medium".into());
    let switched = json!({
        "switched": "DeepSeek · deepseek-chat",
        "route": fallback_route_json("deepseek", "deepseek-chat", None),
    })
    .to_string();
    let _ = reports::reply(
        &mut d.state,
        Purpose::MetaskSignedOut,
        Ok(Reply::Json(switched)),
    );
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("METASK", "glm-5"))
    );
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("deepseek", "deepseek-chat"))
            .map(String::as_str),
        Some("high")
    );

    d.state.route_model = Some(ModelKey::new("deepseek", "deepseek-chat"));
    d.state
        .remembered_efforts
        .insert(ModelKey::new("OpenAI", "gpt-5"), "high".into());
    let _ = reports::reply(
        &mut d.state,
        Purpose::Logout,
        Ok(Reply::Json(
            json!({
                "provider": "openai",
                "known": true,
                "label": "OpenAI",
                "removed": {"key": true, "sign_in": false},
            })
            .to_string(),
        )),
    );
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("OpenAI", "gpt-5"))
    );
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("deepseek", "deepseek-chat"))
            .map(String::as_str),
        Some("high")
    );

    d.state
        .remembered_efforts
        .insert(ModelKey::new("OpenRouter", "claude"), "medium".into());
    let _ = reports::reply(
        &mut d.state,
        Purpose::LoggedOut("openrouter".into()),
        Err("NoCredential".into()),
    );
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("OpenRouter", "claude"))
    );
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("deepseek", "deepseek-chat"))
            .map(String::as_str),
        Some("high")
    );

    d.state
        .remembered_efforts
        .insert(ModelKey::new("CustomGW", "m1"), "high".into());
    let _ = reports::reply(
        &mut d.state,
        Purpose::ProviderRemoved("customgw".into()),
        Ok(Reply::Json(json!({"definition": true}).to_string())),
    );
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("CustomGW", "m1"))
    );
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("deepseek", "deepseek-chat"))
            .map(String::as_str),
        Some("high")
    );
}

#[test]
fn metask_signed_out_switched_preserves_none_and_updates_some_on_fallback_route() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "low".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("deepseek", "deepseek-chat"), "high".into());
    let _ = reports::reply(
        &mut d.state,
        Purpose::MetaskSignedOut,
        Ok(Reply::Json(
            json!({
                "switched": "DeepSeek · deepseek-chat",
                "route": fallback_route_json("deepseek", "deepseek-chat", None),
            })
            .to_string(),
        )),
    );
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
    assert_eq!(d.state.effort, None);
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("deepseek", "deepseek-chat"))
            .map(String::as_str),
        Some("high")
    );

    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "low".into());
    let _ = reports::reply(
        &mut d.state,
        Purpose::MetaskSignedOut,
        Ok(Reply::Json(
            json!({
                "switched": "DeepSeek · deepseek-chat",
                "route": fallback_route_json("deepseek", "deepseek-chat", Some("medium")),
            })
            .to_string(),
        )),
    );
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
    assert_eq!(d.state.effort.as_deref(), Some("medium"));
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("deepseek", "deepseek-chat"))
            .map(String::as_str),
        Some("medium")
    );
}

#[test]
fn loop_continuation_waits_for_post_switch_effort_before_starting_next_turn() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = streaming_driver(dir.path(), "o-gemini", "gemini-3.8-flash");
    d.kernel.goal = Some(json!({"status": "active"}));
    d.state.goal_status = Some("active".into());
    d.state.loop_remaining = Some(2);
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"low"}"#.into()),
    );
    queue_model_pick(&mut d, "HY4");
    send(&mut d, "/effort low");
    d.kernel.refuse_selection = None;
    d.kernel.debug_advance();

    let now = d.state.clock;
    let fx = dispatch(
        &mut d.state,
        Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
            RunOutcome::Completed,
            None,
        ))),
        now,
    );
    assert!(
        !fx.iter()
            .any(|e| matches!(e, Effect::Kernel(Ask::GoalContinue))),
        "GoalContinue emitted before post-switch effort settled: {fx:?}"
    );
    assert_eq!(d.state.loop_remaining, Some(2));

    let mut pending = Pending::default();
    apply_all(&mut d.state, fx, &mut d.kernel, &mut pending);
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-hy4"));
    assert_eq!(d.state.effort.as_deref(), Some("low"));
    assert!(d.state.pending_effort.is_none());
    assert_eq!(d.state.loop_remaining, Some(1));
    let effort_pos = d
        .kernel
        .calls
        .iter()
        .position(|c| matches!(c, Call::Json(Slot::SetReasoningEffort, _)))
        .expect("effort call");
    let continue_pos = d
        .kernel
        .calls
        .iter()
        .position(|c| *c == Call::GoalContinue)
        .expect("goal continue call");
    assert!(effort_pos < continue_pos, "{:?}", d.kernel.calls);

    let dir2 = tempfile::tempdir().unwrap();
    let mut d2 = streaming_driver(dir2.path(), "o-hy4", "hy4-flash");
    d2.kernel.goal = Some(json!({"status": "active"}));
    d2.state.goal_status = Some("active".into());
    d2.state.loop_remaining = Some(2);
    d2.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"high"}"#.into()),
    );
    queue_model_pick(&mut d2, "Gemini 3.8");
    send(&mut d2, "/effort high");
    d2.kernel.refuse_selection = None;
    d2.kernel.debug_advance();
    let now2 = d2.state.clock;
    let fx2 = dispatch(
        &mut d2.state,
        Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
            RunOutcome::Completed,
            None,
        ))),
        now2,
    );
    assert!(
        !fx2.iter()
            .any(|e| matches!(e, Effect::Kernel(Ask::GoalContinue))),
        "{fx2:?}"
    );
    let mut pending2 = Pending::default();
    apply_all(&mut d2.state, fx2, &mut d2.kernel, &mut pending2);
    assert_eq!(d2.state.offer_in_use.as_deref(), Some("o-gemini"));
    assert!(effort_calls(&d2).is_empty());
    assert!(d2.state.pending_effort.is_none());
    assert_eq!(d2.state.loop_remaining, Some(1));
    assert!(d2.kernel.calls.contains(&Call::GoalContinue));
    assert!(
        d2.state
            .transcript
            .cells()
            .iter()
            .any(|c| { c.kind == CellKind::ResultDanger && c.text.starts_with("/effort failed:") })
    );
}

#[test]
fn loop_continuation_runs_after_failed_switch_with_pending_effort() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = streaming_driver(dir.path(), "o-hy4", "hy4-flash");
    d.kernel.goal = Some(json!({"status": "active"}));
    d.state.goal_status = Some("active".into());
    d.state.loop_remaining = Some(2);
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"low"}"#.into()),
    );
    queue_model_pick(&mut d, "Gemini 3.8");
    send(&mut d, "/effort low");
    d.kernel.refuse_selection = Some("NoCredential".into());
    d.kernel.debug_advance();

    let now = d.state.clock;
    let fx = dispatch(
        &mut d.state,
        Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
            RunOutcome::Completed,
            None,
        ))),
        now,
    );
    assert!(
        !fx.iter()
            .any(|e| matches!(e, Effect::Kernel(Ask::GoalContinue))),
        "{fx:?}"
    );
    let mut pending = Pending::default();
    apply_all(&mut d.state, fx, &mut d.kernel, &mut pending);
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-hy4"));
    assert_eq!(d.state.effort.as_deref(), Some("low"));
    assert!(d.state.pending_effort.is_none());
    assert_eq!(d.state.loop_remaining, Some(1));
    let effort_pos = d
        .kernel
        .calls
        .iter()
        .position(|c| matches!(c, Call::Json(Slot::SetReasoningEffort, _)))
        .expect("effort call");
    let continue_pos = d
        .kernel
        .calls
        .iter()
        .position(|c| *c == Call::GoalContinue)
        .expect("goal continue call");
    assert!(effort_pos < continue_pos, "{:?}", d.kernel.calls);
}

#[test]
fn aborted_run_clears_loop_remaining_immediately_while_awaiting_post_switch_effort() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = streaming_driver(dir.path(), "o-hy4", "hy4-flash");
    d.kernel.goal = Some(json!({"status": "active"}));
    d.state.goal_status = Some("active".into());
    d.state.loop_remaining = Some(2);
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"low"}"#.into()),
    );
    queue_model_pick(&mut d, "GLM 5.3");
    send(&mut d, "/effort low");
    d.kernel.refuse_selection = None;
    d.kernel.abort();

    let now = d.state.clock;
    let fx = dispatch(
        &mut d.state,
        Event::Kernel(KernelMsg::RunEnded(RunEnd::new(RunOutcome::Aborted, None))),
        now,
    );
    assert_eq!(d.state.loop_remaining, None);
    assert!(d.state.awaiting_post_switch_effort());
    let mut pending = Pending::default();
    apply_all(&mut d.state, fx, &mut d.kernel, &mut pending);
    assert!(!d.kernel.calls.contains(&Call::GoalContinue));
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-glm"));
    assert_eq!(d.state.effort.as_deref(), Some("low"));
    assert!(d.state.pending_effort.is_none());
    assert_eq!(d.state.loop_remaining, None);
}

fn open_metask_login_with_models(d: &mut Driver, models_json: &str) {
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[{"id":"metask","label":"Metask","aliases":[],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["device_code"]}]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"nothing_replaced","default_forgotten":false}"#.into()),
    );
    send(d, "/login metask");
    d.kernel.json.insert(
        Slot::LoginPoll,
        Ok(format!(
            r#"{{"state":"awaiting_completion","transcript":"","models":{models_json}}}"#
        )),
    );
    d.event(Event::Tick);
    assert_eq!(
        d.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );
}

#[test]
fn metask_login_disable_only_on_off_offers_default_and_off_instead_of_auto_picking_none() {
    let models = r#"[
        {"id":"disable-only","max_input_tokens":128000,"max_output_tokens":8192,"efforts":["none"],"effort_vocabulary":"on_off"},
        {"id":"disable-only-default-none","max_input_tokens":128000,"max_output_tokens":8192,"efforts":["none"],"effort_vocabulary":"on_off","default_effort":"none"},
        {"id":"single-high","max_input_tokens":128000,"max_output_tokens":8192,"efforts":["high"],"effort_vocabulary":"on_off"}
    ]"#;

    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 40, dir.path());
    open_metask_login_with_models(&mut d, models);
    assert!(d.kernel.rebinds.is_empty());
    let rows = d.rows().join("\n");
    assert!(rows.contains("Thinking"), "{rows}");
    assert!(rows.contains("[default]"), "{rows}");
    assert!(rows.contains("off"), "{rows}");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d.state.metask_dialog.is_none());
    assert_eq!(
        d.kernel.rebinds,
        vec![("metask".to_string(), Some("disable-only".to_string()), None)]
    );
    assert!(d.state.transcript.cells().iter().any(|c| {
        c.kind == CellKind::CommandResult && c.text == "Signed in to Metask · disable-only"
    }));

    let dir2 = tempfile::tempdir().unwrap();
    let mut d2 = Driver::new("", 100, 40, dir2.path());
    open_metask_login_with_models(&mut d2, models);
    d2.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    d2.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d2.state.metask_dialog.is_none());
    assert_eq!(
        d2.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("disable-only".to_string()),
            Some("none".to_string()),
        )]
    );
    assert!(d2.state.transcript.cells().iter().any(|c| {
        c.kind == CellKind::CommandResult
            && c.text == "Signed in to Metask · disable-only · reasoning off"
    }));

    let dir3 = tempfile::tempdir().unwrap();
    let gateway3 = json!({
        "data": [{
            "id": "disable-only-default-none",
            "max_input_tokens": 128000,
            "capabilities": {
                "endpoints": {"messages": {"supported": true}},
                "reasoning": {"supported": true, "translated": true, "default_effort": "none", "disable": {"supported": true}}
            }
        }]
    })
    .to_string();
    let poll3 = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [
            {"id":"disable-only-default-none","max_input_tokens":128000,"max_output_tokens":8192,"efforts":["none"],"effort_vocabulary":"on_off"}
        ],
        "models_json": gateway3,
    });
    let mut d3 = setup_metask_login_driver(dir3.path(), &poll3);
    assert_eq!(
        d3.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );
    let rows3 = d3.rows().join("\n");
    assert!(rows3.contains("Thinking"), "{rows3}");
    assert!(rows3.contains("default"), "{rows3}");
    assert!(rows3.contains("[off]"), "{rows3}");
    d3.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d3.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("disable-only-default-none".to_string()),
            None,
        )]
    );

    let dir4 = tempfile::tempdir().unwrap();
    let mut d4 = Driver::new("", 100, 40, dir4.path());
    open_metask_login_with_models(&mut d4, models);
    d4.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    d4.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    d4.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    d4.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d4.state.metask_dialog.is_none());
    assert_eq!(
        d4.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("single-high".to_string()),
            Some("high".to_string()),
        )]
    );
}

#[test]
fn disable_only_model_with_default_none_picker_and_driver_reset_cycle() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    let catalog = five_class_catalog();
    d.kernel.offers = Some(catalog.clone());
    d.kernel.offer_in_use = Some("o-disable-none".into());
    d.kernel.route = Some(RouteSummary {
        provider: "metask".into(),
        provider_name: "Metask".into(),
        channel: "default".into(),
        offer_id: Some("o-disable-none".into()),
        model: "disable-default-none".into(),
        endpoint: "http://127.0.0.1:9/v1/messages".into(),
        origin: Origin::Environment,
        effort: None,
    });
    d.state.offer_in_use = Some("o-disable-none".into());
    d.state.route_model = Some(ModelKey::new("metask", "disable-default-none"));
    reports::adopt_offers(&mut d.state, &catalog);

    send(&mut d, "/model");
    let lines = picker_lines(d.state.picker.as_ref().expect("picker"));
    assert!(
        lines.windows(2).any(|w| w[0].contains("Thinking")
            && w[1].contains("default")
            && w[1].contains("[off]")),
        "{lines:#?}"
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d.kernel.selections.last().unwrap().controls.is_empty());
    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "disable-default-none"))
    );

    send(&mut d, "/model");
    d.event(Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    let lines = picker_lines(d.state.picker.as_ref().expect("picker"));
    assert!(
        lines.windows(2).any(|w| w[0].contains("Thinking")
            && w[1].contains("default")
            && w[1].contains("[off]")),
        "{lines:#?}"
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d.kernel.selections.last().unwrap().controls,
        vec![("reasoning_effort".into(), "none".into())]
    );
    assert_eq!(d.state.effort.as_deref(), Some("none"));
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("metask", "disable-default-none"))
            .map(String::as_str),
        Some("none")
    );

    send(&mut d, "/model");
    d.event(Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)));
    let lines = picker_lines(d.state.picker.as_ref().expect("picker"));
    assert!(
        lines.windows(2).any(|w| w[0].contains("Thinking")
            && w[1].contains("[default]")
            && w[1].contains("off")),
        "{lines:#?}"
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d.kernel.selections.last().unwrap().controls.is_empty());
    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "disable-default-none"))
    );

    send(&mut d, "/model");
    let lines = picker_lines(d.state.picker.as_ref().expect("picker"));
    assert!(
        lines.windows(2).any(|w| w[0].contains("Thinking")
            && w[1].contains("default")
            && w[1].contains("[off]")),
        "{lines:#?}"
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d.kernel.selections.last().unwrap().controls.is_empty());
}

#[test]
fn metask_login_chat_only_empty_efforts_array_stays_off_on_while_missing_efforts_is_default_off() {
    let gateway = json!({
        "data": [
            {
                "id": "chat-switch",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {
                        "messages": {"supported": false},
                        "chat_completions": {"supported": true}
                    },
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": [],
                        "default_effort": "medium",
                        "disable": {"supported": true}
                    }
                }
            },
            {
                "id": "chat-missing-efforts",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {
                        "messages": {"supported": false},
                        "chat_completions": {"supported": true}
                    },
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "disable": {"supported": true}
                    }
                }
            }
        ]
    })
    .to_string();
    let poll_json = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [],
        "models_json": gateway,
    });
    let parsed = metacodes_tui::app::metask::parse_models(&poll_json);
    assert_eq!(parsed.len(), 2);
    assert_eq!(parsed[0].id, "chat-switch");
    let switch_ctrl = parsed[0].control.as_ref().expect("switch control");
    assert_eq!(switch_ctrl.values, vec!["none", "medium"]);
    assert!(metacodes_tui::app::model_picker::is_thinking_switch(
        switch_ctrl
    ));
    assert_eq!(parsed[1].id, "chat-missing-efforts");
    let disable_ctrl = parsed[1].control.as_ref().expect("disable control");
    assert_eq!(disable_ctrl.values, vec!["none"]);
    assert!(metacodes_tui::app::model_picker::is_disable_only(
        disable_ctrl
    ));

    let dir = tempfile::tempdir().unwrap();
    let mut d = setup_metask_login_driver(dir.path(), &poll_json);
    assert_eq!(
        d.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );
    let rows = d.rows().join("\n");
    assert!(rows.contains("Thinking"), "{rows}");
    assert!(rows.contains("off"), "{rows}");
    assert!(rows.contains("[on]"), "{rows}");
    assert!(!rows.contains("[default]"), "{rows}");
    d.event(Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("chat-switch".to_string()),
            Some("medium".to_string()),
        )]
    );

    let dir2 = tempfile::tempdir().unwrap();
    let mut d2 = setup_metask_login_driver(dir2.path(), &poll_json);
    d2.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    assert_eq!(
        d2.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );
    let rows2 = d2.rows().join("\n");
    assert!(rows2.contains("[default]"), "{rows2}");
    assert!(rows2.contains("off"), "{rows2}");
    d2.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d2.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("chat-missing-efforts".to_string()),
            None,
        )]
    );
}

fn setup_metask_login_driver(dir: &std::path::Path, poll_json: &serde_json::Value) -> Driver {
    let mut d = Driver::new("", 100, 40, dir);
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[{"id":"metask","label":"Metask","aliases":[],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["device_code"]}]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"nothing_replaced","default_forgotten":false}"#.into()),
    );
    d.kernel
        .json
        .insert(Slot::ProviderSetDefault, Ok("{}".into()));
    send(&mut d, "/login metask");
    d.kernel
        .json
        .insert(Slot::LoginPoll, Ok(poll_json.to_string()));
    d.event(Event::Tick);
    d
}

fn login_complete_calls(d: &Driver) -> Vec<serde_json::Value> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(Slot::LoginComplete, body) => Some(serde_json::from_str(body).unwrap()),
            _ => None,
        })
        .collect()
}

#[test]
fn login_chat_only_requires_supported_and_translated_reasoning() {
    let gateway = json!({
        "data": [
            {
                "id": "chat-unsupported",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": false}, "chat_completions": {"supported": true}},
                    "reasoning": {"supported": false, "translated": true, "efforts": ["low", "high"], "disable": {"supported": true}}
                }
            },
            {
                "id": "chat-untranslated",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": false}, "chat_completions": {"supported": true}},
                    "reasoning": {"supported": true, "translated": false, "efforts": ["low", "high"], "disable": {"supported": true}}
                }
            }
        ]
    })
    .to_string();
    let poll_json = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [],
        "models_json": gateway,
    });

    for (downs, expected_id) in [(0usize, "chat-unsupported"), (1, "chat-untranslated")] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = setup_metask_login_driver(dir.path(), &poll_json);
        for _ in 0..downs {
            d.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
        }
        d.event(Event::Key(KeyEvent::new(
            KeyCode::Enter,
            KeyModifiers::NONE,
        )));
        assert!(
            d.state.metask_dialog.is_none(),
            "{expected_id} should complete immediately"
        );
        assert_eq!(
            d.kernel.rebinds,
            vec![("metask".to_string(), Some(expected_id.to_string()), None)]
        );
    }
}

#[test]
fn login_chat_only_leveled_with_disable_filters_and_deduplicates_efforts() {
    let gateway = json!({
        "data": [
            {
                "id": "chat-leveled",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": false}, "chat_completions": {"supported": true}},
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": ["low", "unknown", "low", "high", "none"],
                        "default_effort": "high",
                        "disable": {"supported": true}
                    }
                }
            },
            {
                "id": "chat-unknown-only",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": false}, "chat_completions": {"supported": true}},
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": ["unknown", "none"],
                        "disable": {"supported": true}
                    }
                }
            }
        ]
    })
    .to_string();
    let poll_json = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [],
        "models_json": gateway,
    });

    let dir = tempfile::tempdir().unwrap();
    let mut d = setup_metask_login_driver(dir.path(), &poll_json);
    assert_eq!(
        d.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );
    let rows = d.rows().join("\n");
    let slider_row = d
        .rows()
        .into_iter()
        .find(|line| line.contains("[high]"))
        .unwrap_or_default();
    assert!(slider_row.contains("off"), "{rows}");
    assert!(slider_row.contains("low"), "{rows}");
    assert!(slider_row.contains("[high]"), "{rows}");
    assert!(!slider_row.contains("unknown"), "{rows}");
    assert!(!slider_row.contains("default"), "{rows}");
    d.event(Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("chat-leveled".to_string()),
            Some("none".to_string()),
        )]
    );

    let dir2 = tempfile::tempdir().unwrap();
    let mut d2 = setup_metask_login_driver(dir2.path(), &poll_json);
    d2.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    assert_eq!(
        d2.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );
    let rows2 = d2.rows().join("\n");
    assert!(rows2.contains("[default]"), "{rows2}");
    assert!(rows2.contains("off"), "{rows2}");
    assert!(!rows2.contains("[on]"), "{rows2}");
}

#[test]
fn login_zero_reasoning_choices_completes_immediately_without_trapping() {
    let gateway = json!({
        "data": [
            {
                "id": "always-on",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": false}, "chat_completions": {"supported": true}},
                    "reasoning": {"supported": true, "translated": true, "efforts": [], "disable": {"supported": false}}
                }
            },
            {
                "id": "no-reasoning",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": false}, "chat_completions": {"supported": true}}
                }
            }
        ]
    })
    .to_string();
    let poll_json = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [],
        "models_json": gateway,
    });

    for (downs, expected_id) in [(0usize, "always-on"), (1, "no-reasoning")] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = setup_metask_login_driver(dir.path(), &poll_json);
        for _ in 0..downs {
            d.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
        }
        assert!(d.rows().join("\n").contains("Effort    not adjustable"));
        d.event(Event::Key(KeyEvent::new(
            KeyCode::Enter,
            KeyModifiers::NONE,
        )));
        assert!(
            d.state.metask_dialog.is_none(),
            "{expected_id} should complete on Enter"
        );
        assert_eq!(
            d.kernel.rebinds,
            vec![("metask".to_string(), Some(expected_id.to_string()), None)]
        );
    }
}

#[test]
fn login_messages_model_with_no_reasoning_control_commits_none_not_string_none() {
    let legacy_poll = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [
            {"id": "legacy-no-ctrl", "max_input_tokens": 128000, "max_output_tokens": 8192, "efforts": ["none"], "effort_vocabulary": "neutral"}
        ],
    });
    let dir = tempfile::tempdir().unwrap();
    let mut d = setup_metask_login_driver(dir.path(), &legacy_poll);
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d.state.metask_dialog.is_none());
    assert_eq!(
        login_complete_calls(&d)[0],
        json!({"action": "store", "model": "legacy-no-ctrl", "effort": null})
    );
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("legacy-no-ctrl".to_string()),
            None
        )]
    );

    let gateway = json!({
        "data": [
            {
                "id": "gemini-3.8-flash",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}, "chat_completions": {"supported": true}},
                    "reasoning": {"supported": true, "translated": false}
                }
            }
        ]
    })
    .to_string();
    let catalog_poll = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [
            {"id": "gemini-3.8-flash", "max_input_tokens": 128000, "max_output_tokens": 8192, "efforts": ["none"], "effort_vocabulary": "neutral"}
        ],
        "models_json": gateway,
    });
    let dir2 = tempfile::tempdir().unwrap();
    let mut d2 = setup_metask_login_driver(dir2.path(), &catalog_poll);
    d2.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d2.state.metask_dialog.is_none());
    assert_eq!(
        login_complete_calls(&d2)[0],
        json!({"action": "store", "model": "gemini-3.8-flash", "effort": null})
    );
    assert_eq!(
        d2.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("gemini-3.8-flash".to_string()),
            None
        )]
    );
}

#[test]
fn login_respects_default_effort_and_untouched_enter_commits_none() {
    let gateway = json!({
        "data": [
            {
                "id": "mimo-v2.6-pro",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}},
                    "reasoning": {"supported": true, "translated": true, "efforts": [], "default_effort": "none", "disable": {"supported": true}}
                }
            },
            {
                "id": "hy4-flash",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}},
                    "reasoning": {"supported": true, "translated": true, "efforts": ["low", "high"], "default_effort": "high", "disable": {"supported": true}}
                }
            },
            {
                "id": "no-default-leveled",
                "max_input_tokens": 128000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}},
                    "reasoning": {"supported": true, "translated": true, "efforts": ["low", "high"], "disable": {"supported": true}}
                }
            }
        ]
    })
    .to_string();
    let poll_json = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [
            {"id": "mimo-v2.6-pro", "max_input_tokens": 128000, "max_output_tokens": 8192, "efforts": ["none", "medium"], "effort_vocabulary": "on_off"},
            {"id": "hy4-flash", "max_input_tokens": 128000, "max_output_tokens": 8192, "efforts": ["none", "low", "high"], "effort_vocabulary": "neutral"},
            {"id": "no-default-leveled", "max_input_tokens": 128000, "max_output_tokens": 8192, "efforts": ["none", "low", "high"], "effort_vocabulary": "neutral"}
        ],
        "models_json": gateway,
    });

    let dir = tempfile::tempdir().unwrap();
    let mut d = setup_metask_login_driver(dir.path(), &poll_json);
    let rows = d.rows().join("\n");
    assert!(rows.contains("Thinking"), "{rows}");
    assert!(rows.contains("[off]"), "{rows}");
    assert!(rows.contains("on"), "{rows}");
    assert!(!rows.contains("[default]"), "{rows}");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("mimo-v2.6-pro".to_string()),
            None
        )]
    );

    let dir2 = tempfile::tempdir().unwrap();
    let mut d2 = setup_metask_login_driver(dir2.path(), &poll_json);
    d2.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    d2.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d2.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("mimo-v2.6-pro".to_string()),
            Some("medium".to_string()),
        )]
    );

    let dir3 = tempfile::tempdir().unwrap();
    let mut d3 = setup_metask_login_driver(dir3.path(), &poll_json);
    d3.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    let rows3 = d3.rows().join("\n");
    assert!(rows3.contains("off"), "{rows3}");
    assert!(rows3.contains("low"), "{rows3}");
    assert!(rows3.contains("[high]"), "{rows3}");
    assert!(!rows3.contains("[default]"), "{rows3}");
    d3.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d3.kernel.rebinds,
        vec![("metask".to_string(), Some("hy4-flash".to_string()), None)]
    );

    let dir4 = tempfile::tempdir().unwrap();
    let mut d4 = setup_metask_login_driver(dir4.path(), &poll_json);
    d4.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    d4.event(Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)));
    d4.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d4.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("hy4-flash".to_string()),
            Some("low".to_string()),
        )]
    );

    let dir5 = tempfile::tempdir().unwrap();
    let mut d5 = setup_metask_login_driver(dir5.path(), &poll_json);
    d5.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    d5.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    let rows5 = d5.rows().join("\n");
    assert!(rows5.contains("[default]"), "{rows5}");
    assert!(rows5.contains("off"), "{rows5}");
    assert!(rows5.contains("low"), "{rows5}");
    assert!(rows5.contains("high"), "{rows5}");
    d5.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d5.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("no-default-leveled".to_string()),
            None
        )]
    );

    let dir6 = tempfile::tempdir().unwrap();
    let mut d6 = setup_metask_login_driver(dir6.path(), &poll_json);
    d6.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    d6.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    d6.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    d6.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    d6.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    d6.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d6.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("no-default-leveled".to_string()),
            Some("high".to_string()),
        )]
    );
}

#[test]
fn metask_login_commits_byte_identical_payloads_across_all_five_model_classes() {
    let gateway = json!({
        "data": [
            {
                "id": "hy4-flash",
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
            },
            {
                "id": "glm-5.3-flash",
                "max_input_tokens": 200_000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}},
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": ["low", "high", "max"],
                        "default_effort": "max",
                        "disable": {"supported": false}
                    }
                }
            },
            {
                "id": "mimo-v2.6-pro",
                "max_input_tokens": 262_144,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}},
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": [],
                        "default_effort": "none",
                        "disable": {"supported": true}
                    }
                }
            },
            {
                "id": "mimo-v2.6-flash",
                "max_input_tokens": 262_144,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}},
                    "reasoning": {
                        "supported": true,
                        "translated": true,
                        "efforts": [],
                        "disable": {"supported": false}
                    }
                }
            },
            {
                "id": "gemini-3.8-flash",
                "max_input_tokens": 1_000_000,
                "capabilities": {
                    "endpoints": {"messages": {"supported": true}}
                }
            }
        ]
    })
    .to_string();
    let poll_json = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [
            {"id": "hy4-flash", "max_input_tokens": 200_000, "max_output_tokens": 8192, "efforts": ["none", "low", "high"], "effort_vocabulary": "neutral"},
            {"id": "glm-5.3-flash", "max_input_tokens": 200_000, "max_output_tokens": 8192, "efforts": ["low", "high", "max"], "effort_vocabulary": "neutral"},
            {"id": "mimo-v2.6-pro", "max_input_tokens": 262_144, "max_output_tokens": 8192, "efforts": ["none", "medium"], "effort_vocabulary": "on_off"},
            {"id": "mimo-v2.6-flash", "max_input_tokens": 262_144, "max_output_tokens": 8192, "efforts": [], "effort_vocabulary": "neutral"},
            {"id": "gemini-3.8-flash", "max_input_tokens": 1_000_000, "max_output_tokens": 8192, "efforts": [], "effort_vocabulary": "neutral"}
        ],
        "models_json": gateway,
    });

    struct PayloadCase<'a> {
        downs: usize,
        moves: &'a [KeyCode],
        model: &'a str,
        effort: Option<&'a str>,
        store: &'a str,
    }

    let cases = [
        PayloadCase {
            downs: 0,
            moves: &[],
            model: "hy4-flash",
            effort: None,
            store: r#"{"action":"store","effort":null,"model":"hy4-flash"}"#,
        },
        PayloadCase {
            downs: 0,
            moves: &[KeyCode::Left],
            model: "hy4-flash",
            effort: Some("low"),
            store: r#"{"action":"store","effort":"low","model":"hy4-flash"}"#,
        },
        PayloadCase {
            downs: 0,
            moves: &[KeyCode::Left, KeyCode::Left],
            model: "hy4-flash",
            effort: Some("none"),
            store: r#"{"action":"store","effort":"none","model":"hy4-flash"}"#,
        },
        PayloadCase {
            downs: 0,
            moves: &[KeyCode::Left, KeyCode::Right],
            model: "hy4-flash",
            effort: Some("high"),
            store: r#"{"action":"store","effort":"high","model":"hy4-flash"}"#,
        },
        PayloadCase {
            downs: 1,
            moves: &[],
            model: "glm-5.3-flash",
            effort: None,
            store: r#"{"action":"store","effort":null,"model":"glm-5.3-flash"}"#,
        },
        PayloadCase {
            downs: 1,
            moves: &[KeyCode::Left],
            model: "glm-5.3-flash",
            effort: Some("high"),
            store: r#"{"action":"store","effort":"high","model":"glm-5.3-flash"}"#,
        },
        PayloadCase {
            downs: 1,
            moves: &[KeyCode::Left, KeyCode::Left],
            model: "glm-5.3-flash",
            effort: Some("low"),
            store: r#"{"action":"store","effort":"low","model":"glm-5.3-flash"}"#,
        },
        PayloadCase {
            downs: 2,
            moves: &[],
            model: "mimo-v2.6-pro",
            effort: None,
            store: r#"{"action":"store","effort":null,"model":"mimo-v2.6-pro"}"#,
        },
        PayloadCase {
            downs: 2,
            moves: &[KeyCode::Right],
            model: "mimo-v2.6-pro",
            effort: Some("medium"),
            store: r#"{"action":"store","effort":"medium","model":"mimo-v2.6-pro"}"#,
        },
        PayloadCase {
            downs: 2,
            moves: &[KeyCode::Right, KeyCode::Left],
            model: "mimo-v2.6-pro",
            effort: Some("none"),
            store: r#"{"action":"store","effort":"none","model":"mimo-v2.6-pro"}"#,
        },
        PayloadCase {
            downs: 3,
            moves: &[],
            model: "mimo-v2.6-flash",
            effort: None,
            store: r#"{"action":"store","effort":null,"model":"mimo-v2.6-flash"}"#,
        },
        PayloadCase {
            downs: 3,
            moves: &[KeyCode::Left, KeyCode::Right],
            model: "mimo-v2.6-flash",
            effort: None,
            store: r#"{"action":"store","effort":null,"model":"mimo-v2.6-flash"}"#,
        },
        PayloadCase {
            downs: 4,
            moves: &[],
            model: "gemini-3.8-flash",
            effort: None,
            store: r#"{"action":"store","effort":null,"model":"gemini-3.8-flash"}"#,
        },
        PayloadCase {
            downs: 4,
            moves: &[KeyCode::Left, KeyCode::Right],
            model: "gemini-3.8-flash",
            effort: None,
            store: r#"{"action":"store","effort":null,"model":"gemini-3.8-flash"}"#,
        },
    ];

    for case in cases {
        let dir = tempfile::tempdir().unwrap();
        let mut d = setup_metask_login_driver(dir.path(), &poll_json);
        for _ in 0..case.downs {
            d.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
        }
        for &code in case.moves {
            d.event(Event::Key(KeyEvent::new(code, KeyModifiers::NONE)));
        }
        d.event(Event::Key(KeyEvent::new(
            KeyCode::Enter,
            KeyModifiers::NONE,
        )));
        assert!(d.state.metask_dialog.is_none());
        let raw_complete: Vec<String> = d
            .kernel
            .calls
            .iter()
            .filter_map(|c| match c {
                Call::Json(Slot::LoginComplete, body) => Some(body.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(
            raw_complete,
            vec![case.store.to_string(), r#"{"action":"finish"}"#.to_string()],
            "store payload mismatch for {} with {:?}",
            case.model,
            case.moves
        );
        assert_eq!(
            d.kernel.rebinds,
            vec![(
                "metask".to_string(),
                Some(case.model.to_string()),
                case.effort.map(str::to_string),
            )],
            "rebind mismatch for {} with {:?}",
            case.model,
            case.moves
        );
    }
}

#[test]
fn gateway_reasoning_control_matches_kernel_parity_t1_through_t11_and_case_sensitivity() {
    use metacodes_tui::app::model_picker::control_from_gateway_reasoning;
    use metacodes_tui::app::model_picker::control_highlighted_value;
    use metacodes_tui::app::model_picker::control_slots;

    let slot_labels = |spec: &metacodes_tui::app::model_picker::Control| -> Vec<String> {
        control_slots(spec).into_iter().map(|s| s.label).collect()
    };

    let t1 = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": ["low", "high"],
        "default_effort": "high",
        "disable": {"supported": true, "status": "supported"}
    }))
    .expect("T1");
    assert_eq!(t1.label, "Reasoning effort");
    assert_eq!(t1.values, vec!["none", "low", "high"]);
    assert_eq!(t1.default.as_deref(), Some("high"));
    assert_eq!(slot_labels(&t1), vec!["off", "low", "high"]);
    assert_eq!(control_highlighted_value(&t1, None), Some("high"));

    let t2 = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": ["low", "high", "max"],
        "default_effort": "high",
        "disable": {"supported": true, "status": "supported"}
    }))
    .expect("T2");
    assert_eq!(t2.values, vec!["none", "low", "high", "max"]);
    assert_eq!(t2.default.as_deref(), Some("high"));
    assert_eq!(slot_labels(&t2), vec!["off", "low", "high", "max"]);
    assert_eq!(control_highlighted_value(&t2, None), Some("high"));

    let t3 = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": ["low", "high", "max"],
        "default_effort": "max",
        "disable": {"supported": false, "status": "unsupported"}
    }))
    .expect("T3");
    assert_eq!(t3.values, vec!["low", "high", "max"]);
    assert_eq!(t3.default.as_deref(), Some("max"));
    assert_eq!(slot_labels(&t3), vec!["low", "high", "max"]);
    assert_eq!(control_highlighted_value(&t3, None), Some("max"));

    let t4_none = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": [],
        "default_effort": "none",
        "disable": {"supported": true, "status": "supported"}
    }))
    .expect("T4 none");
    assert_eq!(t4_none.label, "Thinking");
    assert_eq!(t4_none.values, vec!["none", "medium"]);
    assert_eq!(t4_none.default.as_deref(), Some("none"));
    assert_eq!(slot_labels(&t4_none), vec!["off", "on"]);
    assert_eq!(control_highlighted_value(&t4_none, None), Some("none"));

    let t4_med = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": [],
        "default_effort": "medium",
        "disable": {"supported": true}
    }))
    .expect("T4 medium");
    assert_eq!(t4_med.label, "Thinking");
    assert_eq!(t4_med.values, vec!["none", "medium"]);
    assert_eq!(t4_med.default.as_deref(), Some("medium"));
    assert_eq!(slot_labels(&t4_med), vec!["off", "on"]);
    assert_eq!(control_highlighted_value(&t4_med, None), Some("medium"));

    for bad_switch_default in ["high", "low", "minimal", "xhigh", "max", "unknown"] {
        let t4b = control_from_gateway_reasoning(&json!({
            "supported": true,
            "translated": true,
            "efforts": [],
            "default_effort": bad_switch_default,
            "disable": {"supported": true}
        }))
        .expect("T4b");
        assert_eq!(t4b.label, "Thinking", "{bad_switch_default}");
        assert_eq!(t4b.values, vec!["none", "medium"], "{bad_switch_default}");
        assert_eq!(t4b.default, None, "{bad_switch_default}");
        assert_eq!(
            slot_labels(&t4b),
            vec!["default", "off", "on"],
            "{bad_switch_default}"
        );
        assert_eq!(
            control_highlighted_value(&t4b, None),
            None,
            "{bad_switch_default}"
        );
    }

    assert_eq!(
        control_from_gateway_reasoning(&json!({
            "supported": true,
            "translated": true,
            "efforts": [],
            "default_effort": "medium",
            "disable": {"supported": false}
        })),
        None
    );

    assert_eq!(
        control_from_gateway_reasoning(&serde_json::Value::Null),
        None
    );
    assert_eq!(control_from_gateway_reasoning(&json!({})), None);

    for t7 in [
        json!({"supported": true, "translated": false, "efforts": ["low", "high"], "disable": {"supported": true}}),
        json!({"supported": true, "efforts": ["low", "high"], "disable": {"supported": true}}),
        json!({"supported": false, "translated": true, "efforts": ["low", "high"], "disable": {"supported": true}}),
        json!({"translated": true, "efforts": ["low", "high"], "disable": {"supported": true}}),
        json!({"supported": "true", "translated": "true", "efforts": ["low", "high"], "disable": {"supported": true}}),
    ] {
        assert_eq!(control_from_gateway_reasoning(&t7), None, "{t7}");
    }

    let t8_null = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "disable": {"supported": true}
    }))
    .expect("T8 null");
    assert_eq!(t8_null.label, "Thinking");
    assert_eq!(t8_null.values, vec!["none"]);
    assert_eq!(t8_null.default, None);
    assert_eq!(slot_labels(&t8_null), vec!["default", "off"]);
    assert_eq!(control_highlighted_value(&t8_null, None), None);

    let t8_none = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "default_effort": "none",
        "disable": {"supported": true}
    }))
    .expect("T8 none");
    assert_eq!(t8_none.label, "Thinking");
    assert_eq!(t8_none.values, vec!["none"]);
    assert_eq!(t8_none.default.as_deref(), Some("none"));
    assert_eq!(slot_labels(&t8_none), vec!["default", "off"]);
    assert_eq!(control_highlighted_value(&t8_none, None), Some("none"));

    assert_eq!(
        control_from_gateway_reasoning(&json!({
            "supported": true,
            "translated": true,
            "disable": {"supported": false}
        })),
        None
    );

    for t10 in [
        json!({"supported": true, "translated": true, "efforts": ["low", "high"], "disable": {"supported": true}}),
        json!({"supported": true, "translated": true, "efforts": ["low", "high"], "default_effort": "medium", "disable": {"supported": true}}),
    ] {
        let ctrl = control_from_gateway_reasoning(&t10).expect("T10");
        assert_eq!(ctrl.values, vec!["none", "low", "high"]);
        assert_eq!(ctrl.default, None);
        assert_eq!(slot_labels(&ctrl), vec!["default", "off", "low", "high"]);
        assert_eq!(control_highlighted_value(&ctrl, None), None);
    }

    let t11 = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": ["minimal", "low", "medium", "high", "xhigh", "max"],
        "default_effort": "minimal",
        "disable": {"supported": true}
    }))
    .expect("T11");
    assert_eq!(
        t11.values,
        vec!["none", "minimal", "low", "medium", "high", "xhigh", "max"]
    );
    assert_eq!(t11.default.as_deref(), Some("minimal"));
    assert_eq!(
        slot_labels(&t11),
        vec!["off", "minimal", "low", "medium", "high", "xhigh", "max"]
    );
    assert_eq!(control_highlighted_value(&t11, None), Some("minimal"));
}

#[test]
fn gateway_reasoning_control_is_case_sensitive_on_canonical_efforts() {
    use metacodes_tui::app::model_picker::control_from_gateway_reasoning;
    use metacodes_tui::app::model_picker::control_highlighted_value;
    use metacodes_tui::app::model_picker::control_slots;

    let slot_labels = |spec: &metacodes_tui::app::model_picker::Control| -> Vec<String> {
        control_slots(spec).into_iter().map(|s| s.label).collect()
    };

    let case_leveled = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": ["High", "low", "MEDIUM"],
        "default_effort": "High",
        "disable": {"supported": true}
    }))
    .expect("case leveled");
    assert_eq!(case_leveled.values, vec!["none", "low"]);
    assert_eq!(case_leveled.default, None);
    assert_eq!(slot_labels(&case_leveled), vec!["default", "off", "low"]);
    assert_eq!(control_highlighted_value(&case_leveled, None), None);

    let case_default_none = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": ["low", "high"],
        "default_effort": "NONE",
        "disable": {"supported": true}
    }))
    .expect("case NONE");
    assert_eq!(case_default_none.default, None);

    let case_switch = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": [],
        "default_effort": "NONE",
        "disable": {"supported": true}
    }))
    .expect("case switch NONE");
    assert_eq!(case_switch.default, None);

    let case_switch_med = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "efforts": [],
        "default_effort": "Medium",
        "disable": {"supported": true}
    }))
    .expect("case switch Medium");
    assert_eq!(case_switch_med.default, None);

    let case_missing = control_from_gateway_reasoning(&json!({
        "supported": true,
        "translated": true,
        "default_effort": "NONE",
        "disable": {"supported": true}
    }))
    .expect("case missing NONE");
    assert_eq!(case_missing.default, None);
}

fn offers_json(offers: &[String]) -> String {
    format!("{{\"offers\":[{}]}}", offers.join(","))
}

fn deliver_offers_refreshed(d: &mut Driver, catalog_json: String) {
    let ask = metacodes_tui::kernel::OffersAsk(d.kernel.offers_asked + 1);
    d.kernel.offers_asked = ask.0;
    d.state.offers_awaited.request();
    d.event(Event::OffersAsked(Ok(ask)));
    d.event(Event::Kernel(KernelMsg::OffersRefreshed {
        ask,
        listed: Ok(catalog_json),
    }));
}

#[test]
fn offers_refreshed_reconciles_removed_effort_level_and_clears_kernel_session() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    d.state.effort = Some("medium".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "medium".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );
    let initial = offers_json(&[offer(
        "o-hy4",
        "metask",
        "hy4-flash",
        "HY4 Flash",
        json!([{
            "id": "reasoning_effort",
            "label": "Reasoning effort",
            "kind": "enumeration",
            "values": ["none", "low", "medium", "high"],
            "default": "medium",
        }]),
    )]);
    reports::adopt_offers(&mut d.state, &initial);
    assert_eq!(d.state.effort.as_deref(), Some("medium"));
    assert!(effort_calls(&d).is_empty());

    let refreshed = refreshed_metask_offers_json(
        &[offer_with_start_candidate(
            "o-hy4",
            "metask",
            "hy4-flash",
            "HY4 Flash",
            true,
            json!([{
                "id": "reasoning_effort",
                "label": "Reasoning effort",
                "kind": "enumeration",
                "values": ["none", "low", "high"],
                "default": "low",
            }]),
        )],
        "listed",
    );
    deliver_offers_refreshed(&mut d, refreshed);

    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);
}

#[test]
fn offers_refreshed_reconciles_empty_controls_and_allows_effort_default() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    d.state.effort = Some("high".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "high".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );
    reports::adopt_offers(&mut d.state, &five_class_catalog());

    let untranslated = refreshed_metask_offers_json(
        &[offer_with_start_candidate(
            "o-hy4",
            "metask",
            "hy4-flash",
            "HY4 Flash",
            true,
            json!([]),
        )],
        "listed",
    );
    deliver_offers_refreshed(&mut d, untranslated);

    assert_eq!(d.state.effort, None);
    assert_eq!(d.state.effort_levels, Some(Vec::new()));
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);

    d.kernel.calls.clear();
    d.state.effort = Some("high".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "high".into());
    send(&mut d, "/effort low");
    let rejected = d.state.transcript.cells().last().unwrap();
    assert_eq!(rejected.kind, CellKind::ResultDanger);
    assert!(effort_calls(&d).is_empty());

    send(&mut d, "/effort default");
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);
    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
}

#[test]
fn startup_async_refresh_reconciles_disallowed_legacy_or_flag_effort() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.offer_in_use = None;
    d.state.route_provider = Some("Metask".into());
    d.state.route_model = Some(ModelKey::new("metask", "glm-5.3-flash"));
    d.state.effort = Some("high".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "glm-5.3-flash"), "high".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );

    let refreshed = refreshed_metask_offers_json(
        &[offer_with_start_candidate(
            "metask:gw:glm-5.3-flash",
            "metask",
            "glm-5.3-flash",
            "GLM 5.3 Flash",
            true,
            json!([{
                "id": "reasoning_effort",
                "label": "Reasoning effort",
                "kind": "enumeration",
                "values": ["low", "medium"],
                "default": "low",
            }]),
        )],
        "listed",
    );
    deliver_offers_refreshed(&mut d, refreshed);

    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "glm-5.3-flash"))
    );
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);
}

#[test]
fn offers_refreshed_during_streaming_defers_effort_clear_until_run_ended() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user q\nassistant a\nend\n", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    d.state.effort = Some("high".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "high".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );
    reports::adopt_offers(&mut d.state, &five_class_catalog());
    d.advance(2);
    assert!(d.state.is_generating());

    let refreshed = refreshed_metask_offers_json(
        &[offer_with_start_candidate(
            "o-hy4",
            "metask",
            "hy4-flash",
            "HY4 Flash",
            true,
            json!([]),
        )],
        "listed",
    );
    deliver_offers_refreshed(&mut d, refreshed);

    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
    assert!(effort_calls(&d).is_empty());

    d.advance(1);
    assert!(!d.state.is_generating());
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);
}

#[test]
fn offers_refreshed_without_active_model_does_not_clear_effort() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    d.state.effort = Some("high".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "high".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );

    deliver_offers_refreshed(&mut d, r#"{"offers":[]}"#.into());
    assert_eq!(d.state.effort.as_deref(), Some("high"));
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("metask", "hy4-flash"))
            .map(String::as_str),
        Some("high")
    );
    assert!(effort_calls(&d).is_empty());
}

#[test]
fn conformance_matrix_c1_through_c8_dual_wire_and_all_actions() {
    use metacodes_tui::app::model_picker::control_from_gateway_reasoning;
    use metacodes_tui::app::model_picker::control_highlighted_value;

    struct Row {
        id: &'static str,
        reasoning: Option<serde_json::Value>,
        expected_values: &'static [&'static str],
        expected_highlight: Option<&'static str>,
        accepts_off: bool,
        accepts_on: bool,
        valid_positive: &'static [&'static str],
        invalid_levels: &'static [&'static str],
    }

    let rows = [
        Row {
            id: "hy4-flash",
            reasoning: Some(json!({
                "supported": true,
                "translated": true,
                "efforts": ["minimal", "low", "medium", "high", "xhigh", "max"],
                "default_effort": "high",
                "disable": {"supported": true}
            })),
            expected_values: &["none", "minimal", "low", "medium", "high", "xhigh", "max"],
            expected_highlight: Some("high"),
            accepts_off: true,
            accepts_on: false,
            valid_positive: &["minimal", "low", "medium", "high", "xhigh", "max"],
            invalid_levels: &["on"],
        },
        Row {
            id: "glm-5.3-flash",
            reasoning: Some(json!({
                "supported": true,
                "translated": true,
                "efforts": ["low", "high", "max"],
                "default_effort": "max",
                "disable": {"supported": false}
            })),
            expected_values: &["low", "high", "max"],
            expected_highlight: Some("max"),
            accepts_off: false,
            accepts_on: false,
            valid_positive: &["low", "high", "max"],
            invalid_levels: &["off", "none", "minimal", "medium", "xhigh", "on"],
        },
        Row {
            id: "mimo-v2.6-pro",
            reasoning: Some(json!({
                "supported": true,
                "translated": true,
                "efforts": [],
                "default_effort": "none",
                "disable": {"supported": true}
            })),
            expected_values: &["none", "medium"],
            expected_highlight: Some("none"),
            accepts_off: true,
            accepts_on: true,
            valid_positive: &["medium"],
            invalid_levels: &["minimal", "low", "high", "xhigh", "max"],
        },
        Row {
            id: "kimi-k3.1-pro",
            reasoning: Some(json!({
                "supported": true,
                "translated": true,
                "disable": {"supported": true}
            })),
            expected_values: &["none"],
            expected_highlight: None,
            accepts_off: true,
            accepts_on: false,
            valid_positive: &[],
            invalid_levels: &["on", "minimal", "low", "medium", "high", "xhigh", "max"],
        },
        Row {
            id: "mimo-v2.6-flash",
            reasoning: Some(json!({
                "supported": true,
                "translated": true,
                "efforts": [],
                "default_effort": "medium",
                "disable": {"supported": false}
            })),
            expected_values: &[],
            expected_highlight: None,
            accepts_off: false,
            accepts_on: false,
            valid_positive: &[],
            invalid_levels: &["off", "none", "on", "low", "medium", "high"],
        },
        Row {
            id: "qwen-always-on",
            reasoning: Some(json!({
                "supported": true,
                "translated": true,
                "disable": {"supported": false}
            })),
            expected_values: &[],
            expected_highlight: None,
            accepts_off: false,
            accepts_on: false,
            valid_positive: &[],
            invalid_levels: &["off", "none", "on", "low", "high"],
        },
        Row {
            id: "deepseek-no-reason",
            reasoning: Some(json!({
                "supported": false,
                "translated": true,
                "efforts": ["low", "high"],
                "default_effort": "low",
                "disable": {"supported": true}
            })),
            expected_values: &[],
            expected_highlight: None,
            accepts_off: false,
            accepts_on: false,
            valid_positive: &[],
            invalid_levels: &["off", "none", "on", "low", "high"],
        },
        Row {
            id: "minimax-untranslated",
            reasoning: Some(json!({
                "supported": true,
                "translated": false,
                "efforts": ["low", "high"],
                "default_effort": "high",
                "disable": {"supported": true}
            })),
            expected_values: &[],
            expected_highlight: None,
            accepts_off: false,
            accepts_on: false,
            valid_positive: &[],
            invalid_levels: &["off", "none", "on", "low", "high"],
        },
        Row {
            id: "gemini-3.8-flash",
            reasoning: None,
            expected_values: &[],
            expected_highlight: None,
            accepts_off: false,
            accepts_on: false,
            valid_positive: &[],
            invalid_levels: &["off", "none", "on", "low", "high"],
        },
    ];

    let mut all_offers = Vec::new();
    for row in &rows {
        let spec = row
            .reasoning
            .as_ref()
            .and_then(control_from_gateway_reasoning);
        if row.expected_values.is_empty() {
            assert!(spec.is_none(), "{}: {spec:?}", row.id);
        } else {
            let spec = spec
                .as_ref()
                .unwrap_or_else(|| panic!("spec for {}", row.id));
            assert_eq!(spec.values, row.expected_values, "{}", row.id);
            assert_eq!(
                control_highlighted_value(spec, None),
                row.expected_highlight,
                "{}",
                row.id
            );
        }
        let controls = match &spec {
            Some(c) => json!([{
                "id": c.id,
                "label": c.label,
                "kind": "enumeration",
                "values": c.values,
                "default": c.default,
            }]),
            None => json!([]),
        };
        for (channel, protocol) in [
            ("default", "anthropic_messages"),
            ("chat-completions", "openai_chat"),
        ] {
            all_offers.push(
                json!({
                    "offer_id": format!("o-{}-{channel}", row.id),
                    "offer_revision": 1,
                    "provider": "metask",
                    "channel": channel,
                    "model": row.id,
                    "display_name": row.id,
                    "protocol": protocol,
                    "start_candidate": true,
                    "limits": {"context_window": 200_000},
                    "controls": controls,
                })
                .to_string(),
            );
        }
    }
    let full_catalog = offers_json(&all_offers);

    for channel in ["default", "chat-completions"] {
        for row in &rows {
            let dir = tempfile::tempdir().unwrap();
            let mut d = Driver::new("", 100, 30, dir.path());
            let oid = format!("o-{}-{channel}", row.id);
            d.state.offer_in_use = Some(oid.clone());
            d.state.route_model = Some(ModelKey::new("metask", row.id));
            d.kernel.json.insert(
                Slot::SetReasoningEffort,
                Ok(r#"{"reasoning_effort":null}"#.into()),
            );
            reports::adopt_offers(&mut d.state, &full_catalog);

            let mut p =
                Picker::open_with_remembered(Some(oid.clone()), &d.state.remembered_efforts);
            p.adopt(Ok(parse_offers(&full_catalog)));
            let Outcome::Commit(untouched) = p.on_key(Key::Enter) else {
                panic!("untouched enter for {} {channel}", row.id);
            };
            assert!(untouched.controls.is_empty(), "{} {channel}", row.id);

            for level in row.valid_positive {
                d.kernel.calls.clear();
                send(&mut d, &format!("/effort {level}"));
                assert_eq!(
                    effort_calls(&d),
                    vec![json!({"reasoning_effort": level})],
                    "{} {channel} {level}",
                    row.id
                );
                assert_eq!(d.state.effort.as_deref(), Some(*level));
            }
            if row.accepts_off {
                d.kernel.calls.clear();
                send(&mut d, "/effort off");
                assert_eq!(
                    effort_calls(&d),
                    vec![json!({"reasoning_effort": "none"})],
                    "{} {channel} off",
                    row.id
                );
            }
            if row.accepts_on {
                d.kernel.calls.clear();
                send(&mut d, "/effort on");
                assert_eq!(
                    effort_calls(&d),
                    vec![json!({"reasoning_effort": "medium"})],
                    "{} {channel} on",
                    row.id
                );
            }
            for bad in row.invalid_levels {
                d.kernel.calls.clear();
                send(&mut d, &format!("/effort {bad}"));
                assert!(
                    effort_calls(&d).is_empty(),
                    "{} {channel} should reject {bad}",
                    row.id
                );
            }

            d.kernel.calls.clear();
            send(&mut d, "/effort default");
            assert_eq!(
                effort_calls(&d),
                vec![json!({"reasoning_effort": null})],
                "{} {channel} default",
                row.id
            );
            assert_eq!(d.state.effort, None);
            assert!(
                !d.state
                    .remembered_efforts
                    .contains_key(&ModelKey::new("metask", row.id))
            );
        }

        let mut remembered = std::collections::BTreeMap::new();
        remembered.insert(ModelKey::new("metask", "hy4-flash"), "xhigh".to_string());
        for row in &rows[1..] {
            let oid = format!("o-{}-{channel}", row.id);
            let mut p = Picker::open_with_remembered(Some(oid), &remembered);
            p.adopt(Ok(parse_offers(&full_catalog)));
            let Outcome::Commit(commit) = p.on_key(Key::Enter) else {
                panic!("commit {}", row.id);
            };
            assert!(
                commit.controls.is_empty(),
                "effort bled from hy4-flash to {} ({channel})",
                row.id
            );
        }
        let mut back =
            Picker::open_with_remembered(Some(format!("o-hy4-flash-{channel}")), &remembered);
        back.adopt(Ok(parse_offers(&full_catalog)));
        let Outcome::Commit(commit) = back.on_key(Key::Enter) else {
            panic!("commit hy4 back");
        };
        assert_eq!(
            commit.controls,
            vec![("reasoning_effort".into(), "xhigh".into())],
            "hy4-flash should restore remembered xhigh on {channel}"
        );
    }

    let refreshed_full_catalog = refreshed_metask_offers_json(&all_offers, "listed");
    for row in &rows[4..] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = Driver::new("", 100, 30, dir.path());
        d.state.offer_in_use = None;
        d.state.route_provider = Some("Metask".into());
        d.state.route_model = Some(ModelKey::new("metask", row.id));
        d.state.effort = Some("none".into());
        d.state
            .remembered_efforts
            .insert(ModelKey::new("metask", row.id), "none".into());
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":null}"#.into()),
        );
        deliver_offers_refreshed(&mut d, refreshed_full_catalog.clone());
        assert_eq!(d.state.effort, None, "legacy none on {}", row.id);
        assert!(
            !d.state
                .remembered_efforts
                .contains_key(&ModelKey::new("metask", row.id))
        );
        assert_eq!(
            effort_calls(&d),
            vec![json!({"reasoning_effort": null})],
            "reconcile clear on {}",
            row.id
        );
    }
}

fn refreshed_metask_offers_json(offers: &[String], outcome: &str) -> String {
    format!(
        "{{\"refresh\":{{\"provider\":\"metask\",\"outcome\":\"{outcome}\",\"reason\":null}},\"offers\":[{}]}}",
        offers.join(",")
    )
}

#[test]
fn cold_start_adopt_offers_preserves_effort_on_compiled_claude_stubs() {
    for (offer_id, model) in [
        ("metask:default:claude-opus-4-6", "claude-opus-4-6"),
        ("metask:default:claude-sonnet-4-6", "claude-sonnet-4-6"),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = Driver::new("", 100, 30, dir.path());
        d.state.offer_in_use = Some(offer_id.into());
        d.state.route_provider = Some("Metask".into());
        d.state.route_model = Some(ModelKey::new("metask", model));
        d.state.effort = Some("high".into());
        d.state
            .remembered_efforts
            .insert(ModelKey::new("metask", model), "high".into());
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":null}"#.into()),
        );

        let stub_catalog = offers_json(&[offer(offer_id, "metask", model, model, json!([]))]);
        reports::adopt_offers(&mut d.state, &stub_catalog);

        assert_eq!(d.state.effort.as_deref(), Some("high"), "{model}");
        assert_eq!(
            d.state
                .remembered_efforts
                .get(&ModelKey::new("metask", model))
                .map(String::as_str),
            Some("high"),
            "{model}"
        );
        assert!(effort_calls(&d).is_empty(), "{model}");

        for outcome in ["not_signed_in", "failed"] {
            deliver_offers_refreshed(
                &mut d,
                refreshed_metask_offers_json(
                    &[offer(offer_id, "metask", model, model, json!([]))],
                    outcome,
                ),
            );
            assert_eq!(d.state.effort.as_deref(), Some("high"), "{model} {outcome}");
            assert!(effort_calls(&d).is_empty(), "{model} {outcome}");
        }
    }
}

#[test]
fn cold_start_and_metask_refresh_preserve_effort_on_openrouter_seed_and_custom_provider() {
    for (offer_id, provider, model) in [
        (
            "openrouter:default:openrouter/auto",
            "openrouter",
            "openrouter/auto",
        ),
        ("my-relay:default:relay-mini", "my-relay", "relay-mini"),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = Driver::new("", 100, 30, dir.path());
        d.state.offer_in_use = Some(offer_id.into());
        d.state.route_provider = Some(provider.into());
        d.state.route_model = Some(ModelKey::new(provider, model));
        d.state.effort = Some("high".into());
        d.state
            .remembered_efforts
            .insert(ModelKey::new(provider, model), "high".into());
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":null}"#.into()),
        );

        let seed_catalog = offers_json(&[offer(offer_id, provider, model, model, json!([]))]);
        reports::adopt_offers(&mut d.state, &seed_catalog);

        assert_eq!(
            d.state.effort.as_deref(),
            Some("high"),
            "{provider}/{model}"
        );
        assert_eq!(
            d.state
                .remembered_efforts
                .get(&ModelKey::new(provider, model))
                .map(String::as_str),
            Some("high"),
            "{provider}/{model}"
        );
        assert!(effort_calls(&d).is_empty(), "{provider}/{model}");

        let metask_listed = refreshed_metask_offers_json(
            &[
                offer(offer_id, provider, model, model, json!([])),
                offer("o-hy4", "metask", "hy4-flash", "HY4 Flash", json!([])),
            ],
            "listed",
        );
        deliver_offers_refreshed(&mut d, metask_listed);

        assert_eq!(
            d.state.effort.as_deref(),
            Some("high"),
            "after metask refresh on {provider}/{model}"
        );
        assert_eq!(
            d.state
                .remembered_efforts
                .get(&ModelKey::new(provider, model))
                .map(String::as_str),
            Some("high"),
            "after metask refresh on {provider}/{model}"
        );
        assert!(
            effort_calls(&d).is_empty(),
            "after metask refresh on {provider}/{model}"
        );
    }
}

#[test]
fn failed_queued_model_switch_preserves_pending_effort_clear_before_next_turn() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = streaming_driver(dir.path(), "o-hy4", "hy4-flash");
    d.state.effort = Some("medium".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "medium".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );
    let v1 = offers_json(&[
        offer(
            "o-hy4",
            "metask",
            "hy4-flash",
            "HY4 Flash",
            json!([{
                "id": "reasoning_effort",
                "label": "Reasoning effort",
                "kind": "enumeration",
                "values": ["none", "low", "medium", "high"],
                "default": "high",
            }]),
        ),
        offer(
            "o-glm",
            "metask",
            "glm-5.3-flash",
            "GLM 5.3 Flash",
            json!([{
                "id": "reasoning_effort",
                "label": "Reasoning effort",
                "kind": "enumeration",
                "values": ["low", "high", "max"],
                "default": "max",
            }]),
        ),
    ]);
    d.kernel.offers = Some(v1.clone());
    reports::adopt_offers(&mut d.state, &v1);

    let v2 = refreshed_metask_offers_json(
        &[
            offer_with_start_candidate(
                "o-hy4",
                "metask",
                "hy4-flash",
                "HY4 Flash",
                true,
                json!([{
                    "id": "reasoning_effort",
                    "label": "Reasoning effort",
                    "kind": "enumeration",
                    "values": ["none", "low", "high"],
                    "default": "high",
                }]),
            ),
            offer_with_start_candidate(
                "o-glm",
                "metask",
                "glm-5.3-flash",
                "GLM 5.3 Flash",
                true,
                json!([{
                    "id": "reasoning_effort",
                    "label": "Reasoning effort",
                    "kind": "enumeration",
                    "values": ["low", "high", "max"],
                    "default": "max",
                }]),
            ),
        ],
        "listed",
    );
    d.kernel.offers = Some(v2.clone());
    deliver_offers_refreshed(&mut d, v2);
    assert_eq!(d.state.effort, None);
    assert!(effort_calls(&d).is_empty());

    queue_model_pick(&mut d, "GLM");
    assert!(d.state.queued_commit.is_some());

    d.state.queued.push(metacodes_tui::app::Queued {
        local: 1,
        text: "follow up on A".into(),
        sent: false,
        input_id: None,
    });

    d.kernel.refuse_selection = Some("no credentials".into());
    d.advance(1);

    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-hy4"));
    assert_eq!(d.state.effort, None);
    assert_eq!(
        effort_calls(&d),
        vec![json!({"reasoning_effort": null})],
        "failed switch must still send SetReasoningEffort(null)"
    );
    assert_eq!(
        d.kernel.inputs,
        vec!["q".to_string(), "follow up on A".to_string()],
        "queued prompt should run after effort clear settles"
    );
}

#[test]
fn scope_once_streaming_effort_validates_against_reverted_model_not_temporary_model() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = streaming_driver(dir.path(), "o-hy4", "hy4-flash");
    d.kernel.route = Some(RouteSummary {
        provider: "metask".into(),
        provider_name: "Metask".into(),
        channel: "default".into(),
        offer_id: Some("o-hy4".into()),
        model: "hy4-flash".into(),
        endpoint: "https://gw.example/v1/messages".into(),
        origin: Origin::MetaskSignIn,
        effort: None,
    });
    d.kernel.restore_offer = Some("o-gemini".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"low"}"#.into()),
    );
    send(&mut d, "/effort low");
    assert!(effort_calls(&d).is_empty());

    d.advance(1);
    assert!(!d.state.is_generating());
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-gemini"));
    assert_eq!(d.state.effort, None);
    assert!(
        effort_calls(&d).is_empty(),
        "effort validated against temporary model leaked onto reverted no-control model: {:?}",
        effort_calls(&d)
    );
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "gemini-3.8-flash"))
    );
    assert!(d.state.transcript.cells().iter().any(|c| {
        c.kind == CellKind::ResultDanger
            && c.text == "/effort failed: the current model takes no reasoning level to choose"
    }));

    let dir2 = tempfile::tempdir().unwrap();
    let mut d2 = streaming_driver(dir2.path(), "o-gemini", "gemini-3.8-flash");
    d2.kernel.route = Some(RouteSummary {
        provider: "metask".into(),
        provider_name: "Metask".into(),
        channel: "default".into(),
        offer_id: Some("o-gemini".into()),
        model: "gemini-3.8-flash".into(),
        endpoint: "https://gw.example/v1/messages".into(),
        origin: Origin::MetaskSignIn,
        effort: None,
    });
    d2.kernel.restore_offer = Some("o-hy4".into());
    d2.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"low"}"#.into()),
    );
    send(&mut d2, "/effort low");
    assert!(effort_calls(&d2).is_empty());

    d2.advance(1);
    assert!(!d2.state.is_generating());
    assert_eq!(d2.state.offer_in_use.as_deref(), Some("o-hy4"));
    assert_eq!(
        effort_calls(&d2),
        vec![json!({"reasoning_effort": "low"})],
        "effort should apply to reverted model A that supports low"
    );
    assert_eq!(d2.state.effort.as_deref(), Some("low"));
    assert_eq!(
        d2.state
            .remembered_efforts
            .get(&ModelKey::new("metask", "hy4-flash"))
            .map(String::as_str),
        Some("low")
    );
}

#[test]
fn adopt_offers_model_key_fallback_backfills_offer_in_use_for_picker_and_providers() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    let cat = five_class_catalog();
    d.kernel.offers = Some(cat.clone());
    d.kernel.json.insert(Slot::Offers, Ok(cat.clone()));
    d.state.offer_in_use = None;
    d.state.route_provider = Some("Metask".into());
    d.state.route_model = Some(ModelKey::new("metask", "glm-5.3-flash"));

    reports::adopt_offers(&mut d.state, &cat);
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-glm"));

    send(&mut d, "/model");
    let focused = d
        .state
        .picker
        .as_ref()
        .and_then(|p| p.focused_offer())
        .map(|o| o.offer_id.as_str());
    assert_eq!(focused, Some("o-glm"));
    d.event(Event::Key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE)));

    send(&mut d, "/providers");
    let listed = d.state.transcript.cells().last().unwrap().text.clone();
    assert!(
        listed
            .lines()
            .any(|l| l.starts_with("* ") && l.contains("glm-5.3-flash")),
        "{listed}"
    );
}

fn offer_with_start_candidate(
    id: &str,
    provider: &str,
    model: &str,
    name: &str,
    start_candidate: bool,
    controls: serde_json::Value,
) -> String {
    json!({
        "offer_id": id,
        "offer_revision": 1,
        "provider": provider,
        "channel": "default",
        "model": model,
        "display_name": name,
        "protocol": "anthropic_messages",
        "start_candidate": start_candidate,
        "limits": {"context_window": 200_000},
        "controls": controls,
    })
    .to_string()
}

#[test]
fn cached_metask_offers_reconcile_disallowed_effort_even_when_refresh_fails() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_provider = Some("Metask".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    d.state.effort = Some("medium".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "medium".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );

    let cached_on_failed_fetch = refreshed_metask_offers_json(
        &[offer_with_start_candidate(
            "o-hy4",
            "metask",
            "hy4-flash",
            "HY4 Flash",
            true,
            json!([{
                "id": "reasoning_effort",
                "label": "Reasoning effort",
                "kind": "enumeration",
                "values": ["none", "low", "high"],
                "default": "high",
            }]),
        )],
        "failed",
    );
    deliver_offers_refreshed(&mut d, cached_on_failed_fetch);

    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);

    for (offer_id, provider, model, start_candidate) in [
        (
            "metask:default:claude-opus-4-6",
            "metask",
            "claude-opus-4-6",
            false,
        ),
        (
            "openrouter:default:openrouter/auto",
            "openrouter",
            "openrouter/auto",
            true,
        ),
        (
            "my-relay:default:relay-mini",
            "my-relay",
            "relay-mini",
            true,
        ),
    ] {
        let dir2 = tempfile::tempdir().unwrap();
        let mut d2 = Driver::new("", 100, 30, dir2.path());
        d2.state.offer_in_use = Some(offer_id.into());
        d2.state.route_provider = Some(provider.into());
        d2.state.route_model = Some(ModelKey::new(provider, model));
        d2.state.effort = Some("high".into());
        d2.state
            .remembered_efforts
            .insert(ModelKey::new(provider, model), "high".into());
        d2.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":null}"#.into()),
        );

        let catalog = refreshed_metask_offers_json(
            &[offer_with_start_candidate(
                offer_id,
                provider,
                model,
                model,
                start_candidate,
                json!([]),
            )],
            "failed",
        );
        deliver_offers_refreshed(&mut d2, catalog);

        assert_eq!(
            d2.state.effort.as_deref(),
            Some("high"),
            "{provider}/{model}"
        );
        assert!(effort_calls(&d2).is_empty(), "{provider}/{model}");
    }
}

#[test]
fn scope_once_refresh_plus_queued_model_switch_does_not_hang_on_ok_or_leak_on_err() {
    let build_catalog = |hy4_vals: serde_json::Value, glm_vals: serde_json::Value| {
        refreshed_metask_offers_json(
            &[
                offer_with_start_candidate(
                    "o-hy4",
                    "metask",
                    "hy4-flash",
                    "HY4 Flash",
                    true,
                    json!([{
                        "id": "reasoning_effort",
                        "label": "Reasoning effort",
                        "kind": "enumeration",
                        "values": hy4_vals,
                        "default": "high",
                    }]),
                ),
                offer_with_start_candidate(
                    "o-glm",
                    "metask",
                    "glm-5.3-flash",
                    "GLM 5.3 Flash",
                    true,
                    json!([{
                        "id": "reasoning_effort",
                        "label": "Reasoning effort",
                        "kind": "enumeration",
                        "values": glm_vals,
                        "default": "low",
                    }]),
                ),
                offer_with_start_candidate(
                    "o-mimo",
                    "metask",
                    "mimo-v2.6-pro",
                    "MiMo v2.6 Pro",
                    true,
                    json!([{
                        "id": "reasoning_effort",
                        "label": "Thinking",
                        "kind": "enumeration",
                        "values": ["none", "medium"],
                        "default": "none",
                    }]),
                ),
            ],
            "listed",
        )
    };

    for (refuse_switch, use_goal) in [(false, false), (false, true), (true, false), (true, true)] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = streaming_driver(dir.path(), "o-glm", "glm-5.3-flash");
        let v1 = build_catalog(json!(["low", "medium", "high"]), json!(["low", "high"]));
        let v2 = build_catalog(json!(["low"]), json!(["low"]));
        d.kernel.offers = Some(v1.clone());
        d.kernel.route = Some(RouteSummary {
            provider: "metask".into(),
            provider_name: "Metask".into(),
            channel: "default".into(),
            offer_id: Some("o-glm".into()),
            model: "glm-5.3-flash".into(),
            endpoint: "https://gw.example/v1/messages".into(),
            origin: Origin::MetaskSignIn,
            effort: Some("high".into()),
        });
        d.kernel.restore_offer = Some("o-hy4".into());
        d.state.effort = Some("high".into());
        d.state
            .remembered_efforts
            .insert(ModelKey::new("metask", "glm-5.3-flash"), "high".into());
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":null}"#.into()),
        );
        reports::adopt_offers(&mut d.state, &v1);

        d.kernel.offers = Some(v2.clone());
        deliver_offers_refreshed(&mut d, v2);
        assert_eq!(d.state.effort, None);
        assert!(effort_calls(&d).is_empty());

        queue_model_pick(&mut d, "MiMo");
        assert!(d.state.queued_commit.is_some());

        if use_goal {
            d.kernel.goal = Some(json!({"status": "active"}));
            d.state.goal_status = Some("active".into());
            d.state.loop_remaining = Some(2);
        } else {
            d.state.queued.push(metacodes_tui::app::Queued {
                local: 1,
                text: "follow up after once".into(),
                sent: false,
                input_id: None,
            });
        }

        d.kernel.refuse_selection = refuse_switch.then(|| "NoCredential".into());
        d.kernel.debug_advance();
        let now = d.state.clock;
        let fx = dispatch(
            &mut d.state,
            Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
                RunOutcome::Completed,
                None,
            ))),
            now,
        );
        let mut pending = Pending::default();
        apply_all(&mut d.state, fx, &mut d.kernel, &mut pending);

        if refuse_switch {
            assert_eq!(
                d.state.offer_in_use.as_deref(),
                Some("o-hy4"),
                "refuse={refuse_switch} goal={use_goal}"
            );
            assert_eq!(
                d.state.effort, None,
                "refuse={refuse_switch} goal={use_goal}"
            );
            assert_eq!(
                effort_calls(&d),
                vec![json!({"reasoning_effort": null})],
                "refuse={refuse_switch} goal={use_goal}"
            );
        } else {
            assert_eq!(
                d.state.offer_in_use.as_deref(),
                Some("o-mimo"),
                "refuse={refuse_switch} goal={use_goal}"
            );
        }

        if use_goal {
            assert_eq!(
                d.state.loop_remaining,
                Some(1),
                "goal hung: refuse={refuse_switch}"
            );
            assert!(
                d.kernel.calls.contains(&Call::GoalContinue),
                "goal hung: refuse={refuse_switch} calls={:?}",
                d.kernel.calls
            );
            if refuse_switch {
                let clear_pos = d
                    .kernel
                    .calls
                    .iter()
                    .position(|c| matches!(c, Call::Json(Slot::SetReasoningEffort, _)))
                    .expect("clear before goal continue");
                let goal_pos = d
                    .kernel
                    .calls
                    .iter()
                    .position(|c| *c == Call::GoalContinue)
                    .expect("goal continue");
                assert!(clear_pos < goal_pos, "{:?}", d.kernel.calls);
            }
        } else {
            assert_eq!(
                d.kernel.inputs,
                vec!["q".to_string(), "follow up after once".to_string()],
                "queued prompt hung: refuse={refuse_switch}"
            );
        }
    }
}

#[test]
fn scope_once_revert_reconciles_stale_previous_effort_for_idle_and_next_turn() {
    let build_catalog = |hy4_vals: serde_json::Value| {
        refreshed_metask_offers_json(
            &[
                offer_with_start_candidate(
                    "o-hy4",
                    "metask",
                    "hy4-flash",
                    "HY4 Flash",
                    true,
                    json!([{
                        "id": "reasoning_effort",
                        "label": "Reasoning effort",
                        "kind": "enumeration",
                        "values": hy4_vals,
                        "default": "high",
                    }]),
                ),
                offer_with_start_candidate(
                    "o-glm",
                    "metask",
                    "glm-5.3-flash",
                    "GLM 5.3 Flash",
                    true,
                    json!([{
                        "id": "reasoning_effort",
                        "label": "Reasoning effort",
                        "kind": "enumeration",
                        "values": ["low", "high"],
                        "default": "high",
                    }]),
                ),
            ],
            "listed",
        )
    };

    for queue_follow_up in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = streaming_driver(dir.path(), "o-glm", "glm-5.3-flash");
        let v1 = build_catalog(json!(["low", "medium", "high"]));
        let v2 = build_catalog(json!(["low", "high"]));
        d.kernel.offers = Some(v1.clone());
        d.kernel.route = Some(RouteSummary {
            provider: "metask".into(),
            provider_name: "Metask".into(),
            channel: "default".into(),
            offer_id: Some("o-glm".into()),
            model: "glm-5.3-flash".into(),
            endpoint: "https://gw.example/v1/messages".into(),
            origin: Origin::MetaskSignIn,
            effort: Some("medium".into()),
        });
        d.kernel.restore_offer = Some("o-hy4".into());
        d.state.effort = Some("high".into());
        d.state
            .remembered_efforts
            .insert(ModelKey::new("metask", "hy4-flash"), "medium".into());
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":null}"#.into()),
        );
        reports::adopt_offers(&mut d.state, &v1);

        d.kernel.offers = Some(v2.clone());
        deliver_offers_refreshed(&mut d, v2);
        assert_eq!(d.state.effort.as_deref(), Some("high"));
        assert!(effort_calls(&d).is_empty());

        if queue_follow_up {
            d.state.queued.push(metacodes_tui::app::Queued {
                local: 1,
                text: "next on A".into(),
                sent: false,
                input_id: None,
            });
        }

        d.kernel.debug_advance();
        let now = d.state.clock;
        let fx = dispatch(
            &mut d.state,
            Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
                RunOutcome::Completed,
                None,
            ))),
            now,
        );
        let mut pending = Pending::default();
        apply_all(&mut d.state, fx, &mut d.kernel, &mut pending);

        assert_eq!(
            d.state.offer_in_use.as_deref(),
            Some("o-hy4"),
            "queue={queue_follow_up}"
        );
        assert_eq!(d.state.effort, None, "queue={queue_follow_up}");
        assert!(
            !d.state
                .remembered_efforts
                .contains_key(&ModelKey::new("metask", "hy4-flash")),
            "queue={queue_follow_up}"
        );
        assert_eq!(
            effort_calls(&d),
            vec![json!({"reasoning_effort": null})],
            "queue={queue_follow_up}"
        );
        if queue_follow_up {
            assert_eq!(
                d.kernel.inputs,
                vec!["q".to_string(), "next on A".to_string()]
            );
        }
    }
}

#[test]
fn metask_offer_without_start_candidate_is_non_authoritative_even_when_listed() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_provider = Some("Metask".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    d.state.effort = Some("medium".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "medium".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );

    let legacy_listed = refreshed_metask_offers_json(
        &[offer(
            "o-hy4",
            "metask",
            "hy4-flash",
            "HY4 Flash",
            json!([]),
        )],
        "listed",
    );
    deliver_offers_refreshed(&mut d, legacy_listed);

    assert_eq!(d.state.effort.as_deref(), Some("medium"));
    assert_eq!(
        d.state
            .remembered_efforts
            .get(&ModelKey::new("metask", "hy4-flash"))
            .map(String::as_str),
        Some("medium")
    );
    assert!(effort_calls(&d).is_empty());
}

#[test]
fn compact_reconciles_disallowed_effort_before_invoking_provider() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    let cat = offers_json(&[offer_with_start_candidate(
        "o-hy4",
        "metask",
        "hy4-flash",
        "HY4 Flash",
        true,
        json!([{
            "id": "reasoning_effort",
            "label": "Reasoning effort",
            "kind": "enumeration",
            "values": ["low", "high"],
            "default": "high",
        }]),
    )]);
    d.kernel.offers = Some(cat.clone());
    d.kernel.offer_in_use = Some("o-hy4".into());
    d.kernel.route = Some(RouteSummary {
        provider: "metask".into(),
        provider_name: "Metask".into(),
        channel: "default".into(),
        offer_id: Some("o-hy4".into()),
        model: "hy4-flash".into(),
        endpoint: "https://gw.example/v1/messages".into(),
        origin: Origin::MetaskSignIn,
        effort: Some("medium".into()),
    });
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_provider = Some("Metask".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    d.state.effort = Some("medium".into());
    d.state
        .remembered_efforts
        .insert(ModelKey::new("metask", "hy4-flash"), "medium".into());
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );

    let mut pending = Pending::default();
    apply_all(
        &mut d.state,
        vec![Effect::Kernel(Ask::Compact)],
        &mut d.kernel,
        &mut pending,
    );

    assert_eq!(d.state.effort, None);
    assert!(
        !d.state
            .remembered_efforts
            .contains_key(&ModelKey::new("metask", "hy4-flash"))
    );
    let clear_pos = d
        .kernel
        .calls
        .iter()
        .position(|c| matches!(c, Call::Json(Slot::SetReasoningEffort, _)))
        .expect("SetReasoningEffort(null) before Compact");
    let compact_pos = d
        .kernel
        .calls
        .iter()
        .position(|c| *c == Call::Compact)
        .expect("Compact call");
    assert!(clear_pos < compact_pos, "{:?}", d.kernel.calls);
    assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);
}

#[test]
fn teamwork_prepare_interview_and_start_reconcile_disallowed_effort() {
    let cat = offers_json(&[offer_with_start_candidate(
        "o-hy4",
        "metask",
        "hy4-flash",
        "HY4 Flash",
        true,
        json!([{
            "id": "reasoning_effort",
            "label": "Reasoning effort",
            "kind": "enumeration",
            "values": ["low", "high"],
            "default": "high",
        }]),
    )]);
    let cases = [
        (
            "prepare",
            Effect::Kernel(Ask::Slot {
                purpose: Purpose::TeamworkPrepared,
                slot: Slot::TeamworkPrepare,
                request: r#"{"request":"ship it"}"#.into(),
            }),
            Call::Json(Slot::TeamworkPrepare, r#"{"request":"ship it"}"#.into()),
        ),
        (
            "interview",
            Effect::Kernel(Ask::TeamworkInterview(r#"{"run_id":"r1"}"#.into())),
            Call::TeamworkInterview(r#"{"run_id":"r1"}"#.into()),
        ),
        (
            "start",
            Effect::Kernel(Ask::Slot {
                purpose: Purpose::TeamworkStarted,
                slot: Slot::TeamworkStart,
                request: r#"{"run_id":"r1","decision":"approve"}"#.into(),
            }),
            Call::Json(
                Slot::TeamworkStart,
                r#"{"run_id":"r1","decision":"approve"}"#.into(),
            ),
        ),
    ];

    for (label, effect, expected_call) in cases {
        let dir = tempfile::tempdir().unwrap();
        let mut d = Driver::new("", 100, 30, dir.path());
        d.kernel.offers = Some(cat.clone());
        d.kernel.offer_in_use = Some("o-hy4".into());
        d.kernel.route = Some(RouteSummary {
            provider: "metask".into(),
            provider_name: "Metask".into(),
            channel: "default".into(),
            offer_id: Some("o-hy4".into()),
            model: "hy4-flash".into(),
            endpoint: "https://gw.example/v1/messages".into(),
            origin: Origin::MetaskSignIn,
            effort: Some("medium".into()),
        });
        d.state.offer_in_use = Some("o-hy4".into());
        d.state.route_provider = Some("Metask".into());
        d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
        d.state.effort = Some("medium".into());
        d.state
            .remembered_efforts
            .insert(ModelKey::new("metask", "hy4-flash"), "medium".into());
        d.kernel.json.insert(
            Slot::SetReasoningEffort,
            Ok(r#"{"reasoning_effort":null}"#.into()),
        );
        d.kernel.json.insert(
            Slot::TeamworkPrepare,
            Ok(r#"{"run_id":"r1","terms":"","request":"ship it"}"#.into()),
        );
        d.kernel
            .json
            .insert(Slot::TeamworkStart, Ok(r#"{"run_id":"r1"}"#.into()));

        let mut pending = Pending::default();
        apply_all(&mut d.state, vec![effect], &mut d.kernel, &mut pending);

        assert_eq!(d.state.effort, None, "{label}");
        assert!(
            !d.state
                .remembered_efforts
                .contains_key(&ModelKey::new("metask", "hy4-flash")),
            "{label}"
        );
        let clear_pos = d
            .kernel
            .calls
            .iter()
            .position(|c| matches!(c, Call::Json(Slot::SetReasoningEffort, _)))
            .unwrap_or_else(|| {
                panic!(
                    "{label}: missing SetReasoningEffort(null): {:?}",
                    d.kernel.calls
                )
            });
        let tw_pos = d
            .kernel
            .calls
            .iter()
            .position(|c| *c == expected_call)
            .unwrap_or_else(|| panic!("{label}: missing teamwork call: {:?}", d.kernel.calls));
        assert!(clear_pos < tw_pos, "{label}: {:?}", d.kernel.calls);
        assert_eq!(
            effort_calls(&d),
            vec![json!({"reasoning_effort": null})],
            "{label}"
        );
    }
}

#[test]
fn refresh_during_teamwork_interview_busy_preserves_stale_effort_until_start_or_compact() {
    for follow_with_compact in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = Driver::new("", 100, 30, dir.path());
        let refreshed = refreshed_metask_offers_json(
            &[offer_with_start_candidate(
                "o-hy4",
                "metask",
                "hy4-flash",
                "HY4 Flash",
                true,
                json!([{
                    "id": "reasoning_effort",
                    "label": "Reasoning effort",
                    "kind": "enumeration",
                    "values": ["low", "high"],
                    "default": "high",
                }]),
            )],
            "listed",
        );
        d.kernel.offers = Some(refreshed.clone());
        d.kernel.offer_in_use = Some("o-hy4".into());
        d.state.offer_in_use = Some("o-hy4".into());
        d.state.route_provider = Some("Metask".into());
        d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
        d.state.effort = Some("medium".into());
        d.state
            .remembered_efforts
            .insert(ModelKey::new("metask", "hy4-flash"), "medium".into());
        assert!(!d.state.is_generating());

        d.kernel
            .json_queue
            .entry(Slot::SetReasoningEffort)
            .or_default()
            .extend([
                Err("Busy: teamwork interview in progress".into()),
                Ok(r#"{"reasoning_effort":null}"#.into()),
            ]);
        d.kernel
            .json
            .insert(Slot::TeamworkStart, Ok(r#"{"run_id":"r1"}"#.into()));

        deliver_offers_refreshed(&mut d, refreshed);

        assert_eq!(
            d.state.effort.as_deref(),
            Some("medium"),
            "UiState must remain consistent after Busy reconcile refusal (compact={follow_with_compact})"
        );
        assert_eq!(
            d.state.stale_kernel_offer.as_deref(),
            Some("o-hy4"),
            "stale_kernel_offer must be preserved after Busy refusal (compact={follow_with_compact})"
        );
        assert!(
            !d.state
                .remembered_efforts
                .contains_key(&ModelKey::new("metask", "hy4-flash")),
            "disallowed effort must not remain remembered (compact={follow_with_compact})"
        );
        assert_eq!(effort_calls(&d).len(), 1);
        d.kernel.calls.clear();

        let (effect, expected_call) = if follow_with_compact {
            (Effect::Kernel(Ask::Compact), Call::Compact)
        } else {
            let req = r#"{"run_id":"r1","decision":"approve"}"#.to_string();
            (
                Effect::Kernel(Ask::Slot {
                    purpose: Purpose::TeamworkStarted,
                    slot: Slot::TeamworkStart,
                    request: req.clone(),
                }),
                Call::Json(Slot::TeamworkStart, req),
            )
        };
        let mut pending = Pending::default();
        apply_all(&mut d.state, vec![effect], &mut d.kernel, &mut pending);

        assert_eq!(d.state.effort, None, "compact={follow_with_compact}");
        assert_eq!(
            d.state.stale_kernel_offer, None,
            "compact={follow_with_compact}"
        );
        let clear_pos = d
            .kernel
            .calls
            .iter()
            .position(|c| matches!(c, Call::Json(Slot::SetReasoningEffort, _)))
            .expect("retry SetReasoningEffort(null) before next model request");
        let next_pos = d
            .kernel
            .calls
            .iter()
            .position(|c| *c == expected_call)
            .expect("subsequent model request");
        assert!(clear_pos < next_pos, "{:?}", d.kernel.calls);
        assert_eq!(effort_calls(&d), vec![json!({"reasoning_effort": null})]);
    }
}

#[test]
fn switch_notice_uses_user_facing_labels_on_immediate_queued_and_model_use_paths() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    d.kernel.offers = Some(five_class_catalog());
    d.kernel.offer_in_use = Some("o-hy4".into());
    d.state.offer_in_use = Some("o-hy4".into());
    d.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    reports::adopt_offers(&mut d.state, &five_class_catalog());

    send(&mut d, "/model mimo-v2.6-pro");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d.kernel.selections.last().unwrap().controls,
        vec![("reasoning_effort".into(), "medium".into())]
    );
    let notices: Vec<&str> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Notice)
        .map(|c| c.text.as_str())
        .collect();
    assert_eq!(
        notices.last().copied(),
        Some("switched to MiMo v2.6 Pro for this session · reasoning on")
    );

    send(&mut d, "/model mimo-v2.6-pro");
    d.event(Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d.kernel.selections.last().unwrap().controls,
        vec![("reasoning_effort".into(), "none".into())]
    );
    let notices: Vec<&str> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Notice)
        .map(|c| c.text.as_str())
        .collect();
    assert_eq!(
        notices.last().copied(),
        Some("switched to MiMo v2.6 Pro for this session · reasoning off")
    );

    send(&mut d, "/model hy4-flash");
    d.event(Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(KeyCode::Left, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d.kernel.selections.last().unwrap().controls,
        vec![("reasoning_effort".into(), "none".into())]
    );
    let notices: Vec<&str> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Notice)
        .map(|c| c.text.as_str())
        .collect();
    assert_eq!(
        notices.last().copied(),
        Some("switched to HY4 Flash for this session · reasoning off")
    );

    let mut d_q = Driver::new("user q\nassistant a\nstream b\nend\n", 100, 30, dir.path());
    d_q.kernel.offers = Some(five_class_catalog());
    d_q.kernel.offer_in_use = Some("o-hy4".into());
    d_q.state.offer_in_use = Some("o-hy4".into());
    d_q.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    reports::adopt_offers(&mut d_q.state, &five_class_catalog());
    send(&mut d_q, "q");
    d_q.advance(1);
    assert!(d_q.state.is_generating());
    d_q.kernel.refuse_selection = Some("Busy: run active".into());

    send(&mut d_q, "/model mimo-v2.6-pro");
    d_q.event(Event::Key(KeyEvent::new(
        KeyCode::Right,
        KeyModifiers::NONE,
    )));
    d_q.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert!(d_q.state.queued_commit.is_some());
    assert_eq!(
        d_q.state
            .transcript
            .cells()
            .iter()
            .filter(|c| c.kind == CellKind::Notice)
            .map(|c| c.text.as_str())
            .next_back(),
        Some("→ MiMo v2.6 Pro once this reply finishes")
    );

    d_q.kernel.refuse_selection = None;
    d_q.advance(3);
    assert!(!d_q.state.is_generating());
    assert!(d_q.state.queued_commit.is_none());
    assert_eq!(
        d_q.kernel.selections.last().unwrap().controls,
        vec![("reasoning_effort".into(), "medium".into())]
    );
    assert_eq!(
        d_q.state
            .transcript
            .cells()
            .iter()
            .filter(|c| c.kind == CellKind::Notice)
            .map(|c| c.text.as_str())
            .next_back(),
        Some("switched to MiMo v2.6 Pro for this session · reasoning on")
    );

    let mut d_use = Driver::new("", 100, 30, dir.path());
    d_use.kernel.offers = Some(five_class_catalog());
    d_use.kernel.offer_in_use = Some("o-hy4".into());
    d_use.state.offer_in_use = Some("o-hy4".into());
    d_use.state.route_model = Some(ModelKey::new("metask", "hy4-flash"));
    reports::adopt_offers(&mut d_use.state, &five_class_catalog());
    d_use
        .state
        .remembered_efforts
        .insert(ModelKey::new("metask", "mimo-v2.6-pro"), "medium".into());
    let mimo_offer: serde_json::Value = serde_json::from_str(&offer(
        "o-mimo-pro",
        "metask",
        "mimo-v2.6-pro",
        "MiMo v2.6 Pro",
        json!([{
            "id": "reasoning_effort",
            "label": "Thinking",
            "kind": "enumeration",
            "values": ["none", "medium"],
            "default": "none",
        }]),
    ))
    .unwrap();
    d_use.kernel.json.insert(
        Slot::ResolveSelection,
        Ok(json!({
            "input": "mimo-v2.6-pro",
            "tier": null,
            "model": "mimo-v2.6-pro",
            "effort": null,
            "resolved": mimo_offer,
            "ambiguous": false,
            "matches": [mimo_offer],
        })
        .to_string()),
    );
    send(&mut d_use, "/model use mimo-v2.6-pro");
    assert_eq!(
        d_use.kernel.selections.last().unwrap().controls,
        vec![("reasoning_effort".into(), "medium".into())]
    );
    assert_eq!(
        d_use
            .state
            .transcript
            .cells()
            .iter()
            .filter(|c| c.kind == CellKind::Notice)
            .map(|c| c.text.as_str())
            .next_back(),
        Some("switched to MiMo v2.6 Pro for this session · reasoning on")
    );
}
