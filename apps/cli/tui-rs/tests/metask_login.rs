mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use crossterm::event::MouseEvent;
use crossterm::event::MouseEventKind;
use metacodes_tui::app::Event;
use metacodes_tui::app::metask;
use metacodes_tui::app::metask::Stage;
use metacodes_tui::app::model_picker::Commit;
use metacodes_tui::app::model_picker::Scope;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::transcript::CellKind;
use serde_json::json;

const PROVIDERS: &str = r#""providers":[
{"id":"metask","label":"Metask","aliases":["anthropic"],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["browser","device_code"]},
{"id":"deepseek","label":"DeepSeek","aliases":[],"key":null,"oauth":false,"oauth_support":"documented","key_grant":null,"key_setup":{"note":null,"default_page":"platform","pages":[{"id":"platform","label":"DeepSeek Platform","url":"https://platform.deepseek.com/api_keys"}]},"methods":["api_key"]},
{"id":"chatgpt-codex","label":"ChatGPT (Codex)","aliases":[],"key":null,"oauth":true,"oauth_support":"unofficial","key_grant":null,"key_setup":null,"methods":["browser"]}]"#;

const MODELS: &str = r#""models":[
{"id":"glm-5","max_input_tokens":200000,"max_output_tokens":8192,"efforts":["none","low","medium","high"],"effort_vocabulary":"neutral"},
{"id":"switch-1","max_input_tokens":null,"max_output_tokens":null,"efforts":["high"],"effort_vocabulary":"on_off"}]"#;

fn driver(signed_in: bool) -> Driver {
    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    let session = if signed_in {
        r#"{"path":"/s/oauth/metask.json","gateway":"https://gw.example","expires_at":1}"#
    } else {
        "null"
    };
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(format!(
            r#"{{"metask":{{"session":{session}}},{PROVIDERS}}}"#
        )),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginSubmit, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
    d.kernel.json.insert(Slot::AuthLogout, Ok("{}".into()));
    d
}

fn key(d: &mut Driver, code: KeyCode) {
    d.event(Event::Key(KeyEvent::new(code, KeyModifiers::NONE)));
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    key(d, KeyCode::Enter);
}

fn poll(d: &mut Driver, json: &str) {
    d.kernel.json.insert(Slot::LoginPoll, Ok(json.into()));
    d.event(Event::Tick);
}

fn screen(d: &Driver) -> String {
    d.rows().join("\n")
}

fn texts(d: &Driver) -> Vec<(CellKind, String)> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| (c.kind, c.text.clone()))
        .collect()
}

fn calls(d: &Driver, slot: Slot) -> Vec<String> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(s, request) if *s == slot => Some(request.clone()),
            _ => None,
        })
        .collect()
}

fn stage(d: &Driver) -> Option<Stage> {
    d.state.metask_dialog.as_ref().map(|m| m.stage)
}

fn open_in_browser(d: &mut Driver) {
    send(d, "/login");
    if stage(d) == Some(Stage::ChooseWay) {
        key(d, KeyCode::Char('1'));
    }
    assert_eq!(stage(d), Some(Stage::SigningIn));
}

fn has(rows: &str, want: &str) {
    assert!(rows.contains(want), "missing {want:?} in\n{rows}");
}

#[test]
fn browser_sign_in_lists_models_then_levels_and_completes_with_the_choice() {
    let mut d = driver(false);
    open_in_browser(&mut d);
    assert_eq!(
        calls(&d, Slot::LoginBegin),
        vec![r#"{"method":"browser","open_browser":true,"provider":"metask"}"#.to_string()]
    );
    let rows = screen(&d);
    has(&rows, "  Sign in to Metask\n");
    has(&rows, "Starting the sign-in…");
    poll(
        &mut d,
        r#"{"state":"running","transcript":"Opening your browser to sign in:\nhttps://metask.example/authorize?x=1\n","accepts_pasted_address":true,"paste_refusal":null}"#,
    );
    let rows = screen(&d);
    for want in [
        "Sign in in your browser; you come back here to choose a model and a reasoning level.",
        "Opening your browser to sign in:",
        "https://metask.example/authorize?x=1",
        "Browser on another computer?",
        "Address: (paste it here)",
        "No browser on this machine? /login metask signs in with a short code instead.",
        "Another provider instead: /login <provider> (deepseek, chatgpt-codex)",
        "Esc to cancel",
    ] {
        has(&rows, want);
    }
    send(&mut d, "http://127.0.0.1:9/callback?code=abc");
    assert_eq!(
        calls(&d, Slot::LoginSubmit),
        vec!["http://127.0.0.1:9/callback?code=abc".to_string()]
    );
    poll(
        &mut d,
        &format!(
            r#"{{"state":"awaiting_completion","transcript":"","accepts_pasted_address":false,"account":"dev@example.com",{MODELS}}}"#
        ),
    );
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    let rows = screen(&d);
    has(&rows, "  Sign in to Metask");
    has(&rows, "Search:");
    has(&rows, "  >  glm-5           200K");
    has(&rows, "     switch-1           ?");
    has(&rows, "  Effort");
    has(&rows, "[default]");
    has(
        &rows,
        "↑/↓ navigate · enter select · esc cancel · ←/→ effort",
    );
    assert!(!rows.contains("apply to"), "{rows}");
    assert!(!rows.contains("tab scope"), "{rows}");
    let polls = calls(&d, Slot::LoginPoll).len();
    d.event(Event::Tick);
    assert_eq!(calls(&d, Slot::LoginPoll).len(), polls);
    key(&mut d, KeyCode::Tab);
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    key(&mut d, KeyCode::Right);
    key(&mut d, KeyCode::Right);
    key(&mut d, KeyCode::Right);
    let rows = screen(&d);
    has(&rows, "[medium]");
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"revoked","default_forgotten":false}"#.into()),
    );
    key(&mut d, KeyCode::Enter);
    assert_eq!(
        calls(&d, Slot::LoginComplete),
        vec![
            r#"{"action":"store","effort":"medium","model":"glm-5"}"#.to_string(),
            r#"{"action":"finish"}"#.to_string(),
        ]
    );
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("glm-5".to_string()),
            Some("medium".to_string())
        )]
    );
    assert!(d.state.metask_dialog.is_none());
    let t = texts(&d);
    assert!(t.contains(&(
        CellKind::CommandResult,
        "Signed in to Metask as dev@example.com · glm-5 · reasoning medium".into()
    )));
    assert!(t.contains(&(
        CellKind::ResultDim,
        "Metask revoked the previous sign-in.".into()
    )));
    assert!(t.contains(&(
        CellKind::ResultDim,
        "New sessions start on Metask too.".into()
    )));
    assert!(!calls(&d, Slot::LoginCancel).is_empty());
}

#[test]
fn the_models_a_sign_in_listed_are_in_the_picker_without_waiting_for_the_gateway_again() {
    use metacodes_tui::app::model_picker::Status;
    let mut d = driver(false);
    open_in_browser(&mut d);
    poll(
        &mut d,
        &format!(
            r#"{{"state":"awaiting_completion","transcript":"","accepts_pasted_address":false,"account":"dev@example.com",{MODELS}}}"#
        ),
    );
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"nothing_replaced","default_forgotten":false}"#.into()),
    );
    key(&mut d, KeyCode::Enter);
    assert!(d.state.metask_dialog.is_none());
    d.kernel.readiness =
        metacodes_tui::kernel::ReadinessCheck::Judged(metacodes_tui::kernel::Readiness {
            providers: vec!["metask".into()],
            metask: metacodes_tui::kernel::MetaskCredential {
                sign_in: true,
                key: false,
            },
            ..Default::default()
        });
    d.kernel.offers = Some(
        r#"{"offers":[{"offer_id":"g1","offer_revision":1,"provider":"metask","channel":"default","model":"glm-5","display_name":"glm-5","protocol":"anthropic_messages","controls":[]}]}"#
            .into(),
    );
    d.event(Event::Paste("/model".into()));
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::Key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE)),
        now,
    );
    d.apply_effects(fx);
    assert!(d.state.offers_awaited.any());
    let picker = d.state.picker.as_ref().expect("the picker is open");
    assert_eq!(picker.status, Status::Ready);
    assert_eq!(picker.offers.len(), 1);
    assert_eq!(picker.offers[0].model, "glm-5");
}

#[test]
fn device_code_with_a_single_level_completes_at_once_and_a_refusal_changes_nothing() {
    let mut d = driver(false);
    send(&mut d, "/login metask");
    assert_eq!(
        calls(&d, Slot::LoginBegin),
        vec![r#"{"method":"device_code","open_browser":true,"provider":"metask"}"#.to_string()]
    );
    poll(
        &mut d,
        r#"{"state":"running","transcript":"Open https://metask.example/device and enter ABCD-EFGH\n","accepts_pasted_address":false}"#,
    );
    let rows = screen(&d);
    has(
        &rows,
        "Confirm the code below in a browser on any device; then choose a model and a reasoning",
    );
    has(&rows, "ABCD-EFGH");
    assert!(!rows.contains("Address:"));
    let gateway = serde_json::json!({"data": [
        {"id": "switch-1", "capabilities": {
            "endpoints": {"messages": {"supported": true}},
            "reasoning": {"supported": true, "translated": true, "efforts": ["high"], "default_effort": "high", "disable": {"supported": false}}}}
    ]})
    .to_string();
    poll(
        &mut d,
        &format!(
            r#"{{"state":"awaiting_completion","transcript":"",{MODELS},"models_json":{}}}"#,
            serde_json::Value::String(gateway)
        ),
    );
    d.kernel
        .json
        .insert(Slot::LoginComplete, Err("ModelNotOffered".into()));
    key(&mut d, KeyCode::Down);
    has(&screen(&d), "Effort    not adjustable");
    key(&mut d, KeyCode::Enter);
    assert_eq!(
        calls(&d, Slot::LoginComplete),
        vec![r#"{"action":"store","effort":null,"model":"switch-1"}"#.to_string()]
    );
    assert_eq!(
        texts(&d).last().unwrap(),
        &(
            CellKind::ResultDanger,
            "Login failed: ModelNotOffered; the previous sign-in, model default, and this session are unchanged".into()
        )
    );
    assert!(d.state.metask_dialog.is_none());
    assert!(d.kernel.rebinds.is_empty());
}

#[test]
fn a_failed_sign_in_says_so_and_enter_starts_again() {
    let mut d = driver(false);
    open_in_browser(&mut d);
    poll(
        &mut d,
        r#"{"state":"failed","transcript":"","failure":"CallbackTimedOut"}"#,
    );
    assert_eq!(stage(&d), Some(Stage::Failed));
    let rows = screen(&d);
    has(&rows, "Sign-in failed: CallbackTimedOut");
    has(&rows, "Nothing was stored.");
    has(&rows, "Enter to retry · Esc to close");
    assert_eq!(calls(&d, Slot::LoginBegin).len(), 1);
    key(&mut d, KeyCode::Enter);
    assert_eq!(calls(&d, Slot::LoginBegin).len(), 2);
    assert_eq!(stage(&d), Some(Stage::SigningIn));
    poll(
        &mut d,
        r#"{"state":"awaiting_completion","transcript":"","models":[]}"#,
    );
    assert_eq!(stage(&d), Some(Stage::Failed));
    has(
        &screen(&d),
        "Sign-in failed: no model this account can chat with",
    );
    key(&mut d, KeyCode::Esc);
    assert!(d.state.metask_dialog.is_none());
    assert_eq!(
        texts(&d).last().unwrap().1,
        "Login interrupted · nothing was changed"
    );
}

#[test]
fn a_stored_sign_in_asks_to_keep_sign_in_again_or_sign_out() {
    let mut d = driver(true);
    send(&mut d, "/login");
    assert!(d.state.metask_kept.is_some());
    let rows = screen(&d);
    for want in [
        "  Sign in to Metask\n",
        "Signed in to Metask",
        "❯ 1. Keep this sign-in",
        "2. Sign in again (another account, or a fresh sign-in)",
        "3. Sign out",
        "Signing in again ends this sign-in at Metask",
        "↑/↓ to select · Enter to choose · Esc to keep",
    ] {
        has(&rows, want);
    }
    key(&mut d, KeyCode::Esc);
    assert!(d.state.metask_kept.is_none());
    assert_eq!(
        texts(&d).last().unwrap().1,
        "Still signed in to Metask · /model to change the model"
    );
    assert!(calls(&d, Slot::LoginBegin).is_empty());

    send(&mut d, "/login");
    key(&mut d, KeyCode::Down);
    key(&mut d, KeyCode::Enter);
    assert!(d.state.metask_kept.is_none());
    assert!(d.state.metask_dialog.is_some());
    if stage(&d) == Some(Stage::ChooseWay) {
        key(&mut d, KeyCode::Char('1'));
    }
    assert_eq!(calls(&d, Slot::LoginBegin).len(), 1);
    key(&mut d, KeyCode::Esc);
    assert!(d.state.metask_dialog.is_none());

    send(&mut d, "/login");
    key(&mut d, KeyCode::Char('3'));
    assert_eq!(
        calls(&d, Slot::AuthLogout),
        vec![r#"{"provider":"metask"}"#.to_string()]
    );

    send(&mut d, "/login --reauth");
    assert!(d.state.metask_kept.is_none());
    assert!(d.state.metask_dialog.is_some());
}

fn choose_switch(d: &mut Driver, replies: Vec<Result<String, String>>) {
    send(d, "/login metask");
    poll(
        d,
        &format!(r#"{{"state":"awaiting_completion","transcript":"",{MODELS}}}"#),
    );
    d.kernel
        .json_queue
        .insert(Slot::LoginComplete, replies.into_iter().collect());
    key(d, KeyCode::Down);
    key(d, KeyCode::Right);
    key(d, KeyCode::Enter);
}

#[test]
fn a_session_that_cannot_move_rolls_the_sign_in_back() {
    let mut d = driver(false);
    d.kernel.refuse_rebind = Some("Metask has no API key".into());
    choose_switch(&mut d, vec![Ok("{}".into()), Ok("{}".into())]);
    assert_eq!(
        calls(&d, Slot::LoginComplete),
        vec![
            r#"{"action":"store","effort":"high","model":"switch-1"}"#.to_string(),
            r#"{"action":"rollback"}"#.to_string(),
        ]
    );
    assert_eq!(
        texts(&d).last().unwrap(),
        &(
            CellKind::ResultDanger,
            "Login failed: Metask has no API key; the previous sign-in, model default, and this session are unchanged".into()
        )
    );
    assert!(d.state.metask_dialog.is_none());
    assert!(!calls(&d, Slot::LoginCancel).is_empty());
}

#[test]
fn a_rollback_that_fails_says_the_previous_sign_in_was_not_restored() {
    let mut d = driver(false);
    d.kernel.refuse_rebind = Some("Unbound".into());
    choose_switch(
        &mut d,
        vec![
            Ok("{}".into()),
            Ok(r#"{"error":"SignInChanged","step":"session"}"#.into()),
        ],
    );
    assert_eq!(
        texts(&d).last().unwrap(),
        &(
            CellKind::ResultDanger,
            "Login failed: Unbound; the previous sign-in could not be restored (SignInChanged)"
                .into()
        )
    );
}

#[test]
fn a_finish_that_fails_is_reported_and_a_kept_default_is_warned_about() {
    let mut d = driver(false);
    choose_switch(&mut d, vec![Ok("{}".into()), Err("SignInChanged".into())]);
    assert_eq!(
        texts(&d).last().unwrap(),
        &(
            CellKind::ResultDanger,
            "Login completion failed: SignInChanged".into()
        )
    );
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("switch-1".to_string()),
            Some("high".to_string())
        )]
    );

    let mut d = driver(false);
    choose_switch(
        &mut d,
        vec![
            Ok("{}".into()),
            Ok(r#"{"replaced":"nothing_replaced","default_forgotten":false,"default_error":"AccessDenied"}"#.into()),
        ],
    );
    let t = texts(&d);
    assert!(t.contains(&(
        CellKind::ResultWarn,
        "The stored default model could not be cleared (AccessDenied); the next start may use it"
            .into()
    )));
    assert!(
        !t.iter()
            .any(|(_, line)| line.starts_with("New sessions start on Metask"))
    );

    let mut d = driver(false);
    choose_switch(
        &mut d,
        vec![
            Ok("{}".into()),
            Ok(r#"{"replaced":"nothing_replaced","default_forgotten":true}"#.into()),
        ],
    );
    assert!(texts(&d).contains(&(
        CellKind::ResultDim,
        "New sessions start on Metask too (the previous default model is forgotten).".into()
    )));
}

#[test]
fn models_only_chat_serves_are_offered_and_a_chosen_one_becomes_the_session_and_the_default() {
    let mut d = driver(false);
    send(&mut d, "/login metask");
    let gateway = serde_json::json!({"data": [
        {"id": "glm-5", "capabilities": {"endpoints": {"messages": {"supported": true}, "chat_completions": {"supported": true}}}},
        {"id": "qwen4-max", "max_input_tokens": 128000, "capabilities": {
            "endpoints": {"messages": {"supported": false}, "chat_completions": {"supported": true}},
            "reasoning": {"supported": true, "translated": true, "efforts": ["high"]}}},
        {"id": "seedance-2.0", "capabilities": {"endpoints": {"messages": {"supported": false}, "videos": {"supported": true}}}}
    ]})
    .to_string();
    poll(
        &mut d,
        &format!(
            r#"{{"state":"awaiting_completion","transcript":"",{MODELS},"models_json":{}}}"#,
            serde_json::Value::String(gateway)
        ),
    );
    let rows = screen(&d);
    has(&rows, "glm-5");
    has(&rows, "switch-1");
    has(&rows, "qwen4-max");
    assert!(!rows.contains("seedance"), "{rows}");
    assert_eq!(d.state.metask_dialog.as_ref().unwrap().models.len(), 3);
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"none","default_forgotten":false}"#.into()),
    );
    d.kernel
        .json
        .insert(Slot::ProviderSetDefault, Ok("{}".into()));
    key(&mut d, KeyCode::Down);
    key(&mut d, KeyCode::Right);
    key(&mut d, KeyCode::Enter);
    assert_eq!(
        calls(&d, Slot::LoginComplete),
        vec![r#"{"action":"complete","effort":null,"model":null}"#.to_string()]
    );
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("qwen4-max".to_string()),
            Some("high".to_string())
        )]
    );
    assert_eq!(
        calls(&d, Slot::ProviderSetDefault),
        vec![r#"{"effort":"high","model":"qwen4-max","provider":"metask"}"#.to_string()]
    );
    assert!(d.state.metask_dialog.is_none());
    assert!(texts(&d).contains(&(
        CellKind::CommandResult,
        "Signed in to Metask · qwen4-max · reasoning high".into()
    )));
}

#[test]
fn a_long_model_list_scrolls_filters_and_clears_search_before_cancelling() {
    let mut d = Driver::new("", 80, 24, Path::new("/work/project"));
    d.kernel.json = driver(false).kernel.json.clone();
    open_in_browser(&mut d);
    let models: Vec<String> = (1..=18)
        .map(|i| {
            format!(
                r#"{{"id":"model-{i}","max_input_tokens":1048576,"efforts":["low","high"],"effort_vocabulary":"neutral"}}"#
            )
        })
        .collect();
    poll(
        &mut d,
        &format!(
            r#"{{"state":"awaiting_completion","transcript":"","models":[{}]}}"#,
            models.join(",")
        ),
    );
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    let rows = screen(&d);
    has(&rows, "  >  model-1           1M");
    has(&rows, "1/18");
    assert!(!rows.contains("model-18"), "{rows}");

    key(&mut d, KeyCode::End);
    assert_eq!(
        d.state
            .metask_dialog
            .as_ref()
            .and_then(|m| m.chosen_model())
            .map(|m| m.id.as_str()),
        Some("model-18")
    );
    has(&screen(&d), "18/18");

    key(&mut d, KeyCode::Home);
    assert_eq!(
        d.state
            .metask_dialog
            .as_ref()
            .and_then(|m| m.chosen_model())
            .map(|m| m.id.as_str()),
        Some("model-1")
    );

    key(&mut d, KeyCode::Char('1'));
    key(&mut d, KeyCode::Char('5'));
    let rows = screen(&d);
    has(&rows, "Search: 15");
    has(&rows, "1 match");
    has(&rows, "  >  model-15          1M");
    has(&rows, "esc clear");
    assert_eq!(
        d.state
            .metask_dialog
            .as_ref()
            .and_then(|m| m.chosen_model())
            .map(|m| m.id.as_str()),
        Some("model-15")
    );

    key(&mut d, KeyCode::Char('z'));
    let rows = screen(&d);
    has(&rows, "Search: 15z");
    has(&rows, "0 matches");
    has(&rows, "no model matches the filter");
    assert!(!rows.contains("ctrl+r"), "{rows}");
    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    assert!(calls(&d, Slot::LoginComplete).is_empty());

    key(&mut d, KeyCode::Backspace);
    assert_eq!(
        d.state
            .metask_dialog
            .as_ref()
            .and_then(|m| m.chosen_model())
            .map(|m| m.id.as_str()),
        Some("model-15")
    );

    key(&mut d, KeyCode::Esc);
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    assert!(
        d.state
            .metask_dialog
            .as_ref()
            .unwrap()
            .picker
            .filter
            .is_empty()
    );
    has(&screen(&d), "esc cancel");

    key(&mut d, KeyCode::Esc);
    assert!(d.state.metask_dialog.is_none());
    assert_eq!(
        texts(&d).last().unwrap().1,
        "Login interrupted · nothing was changed"
    );
}

fn bind(d: &mut Driver, model: &str, effort: Option<&str>, provider: &str, sign_in: bool) {
    let commit = Commit {
        offer_id: format!("o-{model}"),
        revision: 1,
        display_name: model.into(),
        controls: Vec::new(),
        effort_label: None,
        scope: Scope::Session,
    };
    let route = json!({
        "model": model,
        "model_line": format!("{model} · {provider}"),
        "offer": format!("o-{model}"),
        "provider": provider,
        "endpoint": "https://gw.example/v1/messages",
        "credential": provider,
        "metask_sign_in": sign_in,
        "effort": effort,
        "failure_route": {"metask": provider == "Metask", "name": provider, "key_variable": null, "sign_in": null, "key_grant": false},
    })
    .to_string();
    d.event(Event::ModelSelected {
        commit,
        result: Ok(route),
    });
}

fn on_metask(d: &mut Driver, model: &str, effort: Option<&str>) {
    bind(d, model, effort, "Metask", true);
}

fn on_metask_key(d: &mut Driver, model: &str, effort: Option<&str>) {
    bind(d, model, effort, "Metask", false);
}

fn on_deepseek(d: &mut Driver) {
    bind(d, "deepseek-chat", None, "DeepSeek", false);
}

fn run_ends(d: &mut Driver, stop: StopReason, model_error: Option<&str>) {
    if let Some(json) = model_error {
        d.event(Event::Kernel(KernelMsg::Event(
            CoreEvent::decode(json).unwrap(),
        )));
    }
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
        stop, 1, 0,
    ))));
}

const REJECTED: &str = r#"{"model_error":{"category":"authentication","message":"invalid token"}}"#;

fn kept_sel(d: &Driver) -> usize {
    d.state.metask_kept.as_ref().expect("kept step").sel
}

fn close_kept(d: &mut Driver) {
    key(d, KeyCode::Esc);
    assert!(d.state.metask_kept.is_none());
}

#[test]
fn the_kept_step_shows_the_metask_model_and_its_active_level() {
    let mut d = driver(true);
    on_metask(&mut d, "glm-5", Some("high"));
    send(&mut d, "/login");
    has(&screen(&d), "Signed in to Metask · glm-5 · reasoning high");
    assert_eq!(kept_sel(&d), 0);
    close_kept(&mut d);
    assert_eq!(
        texts(&d).last().unwrap().1,
        "Still signed in to Metask · /model to change the model"
    );

    on_metask(&mut d, "glm-5", Some("none"));
    send(&mut d, "/login");
    let rows = screen(&d);
    has(&rows, "Signed in to Metask · glm-5\n");
    assert!(!rows.contains("reasoning"), "{rows}");
    close_kept(&mut d);

    on_deepseek(&mut d);
    send(&mut d, "/login");
    let rows = screen(&d);
    has(&rows, "Signed in to Metask\n");
    assert!(!rows.contains("Signed in to Metask ·"), "{rows}");
}

#[test]
fn the_kept_step_shows_minimal_as_an_active_reasoning_level() {
    assert!(metacodes_tui::app::metask::effort_active("minimal"));
    assert!(!metacodes_tui::app::metask::effort_active("none"));

    let mut d = driver(true);
    on_metask(&mut d, "glm-5", Some("minimal"));
    send(&mut d, "/login");
    has(
        &screen(&d),
        "Signed in to Metask · glm-5 · reasoning minimal",
    );
}

#[test]
fn a_metask_api_key_route_shows_no_model_and_its_401_is_not_a_refused_sign_in() {
    let mut d = driver(true);
    on_metask_key(&mut d, "glm-5", Some("high"));
    send(&mut d, "/login");
    let rows = screen(&d);
    has(&rows, "Signed in to Metask\n");
    assert!(!rows.contains("Signed in to Metask ·"), "{rows}");
    close_kept(&mut d);

    run_ends(&mut d, StopReason::ApiError, Some(REJECTED));
    send(&mut d, "/login");
    assert_eq!(kept_sel(&d), 0);
    assert!(!screen(&d).contains("no longer accepts"));
    close_kept(&mut d);
    assert_eq!(
        texts(&d).last().unwrap().1,
        "Still signed in to Metask · /model to change the model"
    );
}

#[test]
fn after_metask_refuses_the_sign_in_the_kept_step_picks_sign_in_again() {
    let mut d = driver(true);
    on_metask(&mut d, "glm-5", Some("high"));
    run_ends(&mut d, StopReason::ApiError, Some(REJECTED));
    send(&mut d, "/login");
    let rows = screen(&d);
    has(&rows, "Metask no longer accepts the stored sign-in.");
    has(
        &rows,
        "❯ 2. Sign in again (another account, or a fresh sign-in)",
    );
    assert!(!rows.contains("Signed in to Metask ·"), "{rows}");
    assert_eq!(kept_sel(&d), 1);
    close_kept(&mut d);
    assert_eq!(
        texts(&d).last().unwrap().1,
        "Kept the stored Metask sign-in · /login --reauth signs in again"
    );

    send(&mut d, "/login");
    key(&mut d, KeyCode::Enter);
    assert!(d.state.metask_kept.is_none());
    assert!(d.state.metask_dialog.is_some());
    key(&mut d, KeyCode::Esc);

    on_deepseek(&mut d);
    send(&mut d, "/login");
    assert_eq!(kept_sel(&d), 1);
    close_kept(&mut d);

    on_metask(&mut d, "glm-5", Some("high"));
    run_ends(&mut d, StopReason::EndTurn, None);
    send(&mut d, "/login");
    has(&screen(&d), "Signed in to Metask · glm-5 · reasoning high");
    assert_eq!(kept_sel(&d), 0);
}

#[test]
fn only_a_rejected_credential_on_the_metask_sign_in_counts_as_a_refusal() {
    let mut d = driver(true);
    on_metask(&mut d, "glm-5", None);
    run_ends(
        &mut d,
        StopReason::ApiError,
        Some(r#"{"model_error":{"category":"rate_limit","message":"Too many requests"}}"#),
    );
    send(&mut d, "/login");
    has(&screen(&d), "Signed in to Metask · glm-5\n");
    assert_eq!(kept_sel(&d), 0);
    close_kept(&mut d);

    on_deepseek(&mut d);
    run_ends(&mut d, StopReason::ApiError, Some(REJECTED));
    send(&mut d, "/login");
    assert_eq!(kept_sel(&d), 0);
    assert!(!screen(&d).contains("no longer accepts"));
    close_kept(&mut d);

    on_metask(&mut d, "glm-5", None);
    run_ends(&mut d, StopReason::ApiError, Some(REJECTED));
    on_deepseek(&mut d);
    run_ends(&mut d, StopReason::EndTurn, None);
    send(&mut d, "/login");
    assert_eq!(kept_sel(&d), 1);
}

fn started_without_sign_in() -> Driver {
    let mut d = driver(true);
    d.state.info.unbound = Some("No model is set up: Metask has no sign-in.\n".into());
    d.state.info.started_without_metask_sign_in = true;
    d
}

#[test]
fn a_session_that_started_without_its_metask_sign_in_picks_sign_in_again_while_unbound() {
    let mut d = started_without_sign_in();
    send(&mut d, "/login");
    has(&screen(&d), "Metask no longer accepts the stored sign-in.");
    assert_eq!(kept_sel(&d), 1);
    key(&mut d, KeyCode::Enter);
    if stage(&d) == Some(Stage::ChooseWay) {
        key(&mut d, KeyCode::Char('1'));
    }
    poll(
        &mut d,
        &format!(r#"{{"state":"awaiting_completion","transcript":"",{MODELS}}}"#),
    );
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"revoked","default_forgotten":false}"#.into()),
    );
    key(&mut d, KeyCode::Down);
    key(&mut d, KeyCode::Enter);
    assert!(d.state.metask_dialog.is_none());
    assert!(!d.state.metask_refused);
    assert!(!d.state.info.started_without_metask_sign_in);
    send(&mut d, "/login");
    assert_eq!(kept_sel(&d), 0);
    assert!(!screen(&d).contains("no longer accepts"));
}

#[test]
fn moving_a_session_that_started_without_its_metask_sign_in_to_another_model_keeps_the_sign_in() {
    let mut d = started_without_sign_in();
    on_deepseek(&mut d);
    assert_eq!(d.state.info.unbound, None);
    send(&mut d, "/login");
    let rows = screen(&d);
    has(&rows, "Signed in to Metask\n");
    assert!(!rows.contains("no longer accepts"), "{rows}");
    assert_eq!(kept_sel(&d), 0);
    close_kept(&mut d);
    assert_eq!(
        texts(&d).last().unwrap().1,
        "Still signed in to Metask · /model to change the model"
    );
}

#[test]
fn the_wheel_scrolls_the_metask_model_list_over_the_dialog_and_the_transcript_elsewhere() {
    use crossterm::event::MouseEvent;
    use crossterm::event::MouseEventKind;
    let mouse = |kind, row| {
        Event::Mouse(MouseEvent {
            kind,
            column: 5,
            row,
            modifiers: KeyModifiers::NONE,
        })
    };
    let mut d = Driver::new("", 80, 40, Path::new("/work/project"));
    d.kernel.json = driver(false).kernel.json.clone();
    d.state.mouse = true;
    for i in 0..120 {
        d.state
            .transcript
            .push(CellKind::CommandResult, &format!("line {i}"));
    }
    open_in_browser(&mut d);
    poll(
        &mut d,
        &format!(r#"{{"state":"awaiting_completion","transcript":"",{MODELS}}}"#),
    );
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    let cursor = |d: &Driver| d.state.metask_dialog.as_ref().unwrap().picker.cursor;
    let areas = metacodes_tui::view::layout(&d.state);
    let row = areas.dialog.y + 1;
    let before = cursor(&d);
    d.event(mouse(MouseEventKind::ScrollDown, row));
    assert_ne!(cursor(&d), before);
    assert!(d.state.transcript.is_following());
    d.event(mouse(MouseEventKind::ScrollUp, row));
    assert_eq!(cursor(&d), before);
    d.event(mouse(MouseEventKind::ScrollUp, 0));
    assert!(!d.state.transcript.is_following());
    assert_eq!(cursor(&d), before);
    d.state.skills_dialog = Some(metacodes_tui::app::skills::SkillsDialog::new(
        None,
        Vec::new(),
    ));
    d.event(mouse(MouseEventKind::ScrollDown, row));
    assert_ne!(cursor(&d), before);
}

#[test]
fn no_paste_box_when_the_server_refuses_pasted_addresses() {
    let mut d = driver(false);
    open_in_browser(&mut d);
    poll(
        &mut d,
        r#"{"state":"running","transcript":"Opening your browser to sign in:\nhttps://metask.example/authorize?x=1\n","accepts_pasted_address":false,"paste_refusal":null}"#,
    );
    let rows = screen(&d);
    assert!(!rows.contains("Address: (paste it here)"), "{rows}");
}

#[test]
fn the_wheel_does_not_scroll_the_conversation_behind_the_sign_in_box() {
    let mut d = driver(false);
    d.state.mouse = true;
    open_in_browser(&mut d);
    for i in 0..60 {
        d.state
            .transcript
            .push(CellKind::Assistant, &format!("line {i}"));
    }
    d.state.transcript.scroll_to_bottom();
    d.event(Event::Mouse(MouseEvent {
        kind: MouseEventKind::ScrollUp,
        column: 0,
        row: 0,
        modifiers: KeyModifiers::NONE,
    }));
    assert!(
        d.state.transcript.is_following(),
        "the wheel scrolled behind the sign-in box"
    );
}

#[test]
fn a_paste_reaches_the_sign_in_box_over_the_agent_switcher() {
    let mut d = driver(false);
    open_in_browser(&mut d);
    poll(
        &mut d,
        r#"{"state":"running","transcript":"Opening your browser to sign in:\nhttps://metask.example/authorize?x=1\n","accepts_pasted_address":true,"paste_refusal":null}"#,
    );
    d.state.switcher.view = metacodes_tui::app::agents::AgentView::List;
    send(&mut d, "http://127.0.0.1:9/callback?code=abc");
    assert_eq!(
        calls(&d, Slot::LoginSubmit),
        vec!["http://127.0.0.1:9/callback?code=abc".to_string()]
    );
}

fn open_first_choice(d: &mut Driver) {
    let fx = metask::open_first_choice(&mut d.state);
    d.apply_effects(fx);
}

fn awaiting_models(d: &mut Driver) {
    poll(
        d,
        &format!(
            r#"{{"state":"awaiting_completion","transcript":"","accepts_pasted_address":false,"account":"dev@example.com",{MODELS}}}"#
        ),
    );
}

#[test]
fn first_choice_is_due_only_for_a_stored_sign_in_with_no_model_chosen() {
    let unchosen = json!({"metask": {"session": {"path": "p"}, "auth_file": {"state": "absent"}}});
    assert!(metask::first_choice_due(true, &unchosen));
    assert!(!metask::first_choice_due(false, &unchosen));

    let chosen = json!({"metask": {"session": {"path": "p"}, "auth_file": {"state": "stored", "model": "glm-5"}}});
    assert!(!metask::first_choice_due(true, &chosen));

    let logged_out = json!({"metask": {"session": null, "auth_file": {"state": "absent"}}});
    assert!(!metask::first_choice_due(true, &logged_out));

    let logged_in_again =
        json!({"metask": {"session": {"path": "p"}, "auth_file": {"state": "absent"}}});
    assert!(metask::first_choice_due(true, &logged_in_again));
}

#[test]
fn first_start_lists_the_kept_models_and_stores_the_chosen_one_with_action_choose() {
    let mut d = driver(true);
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"nothing_replaced"}"#.into()),
    );
    open_first_choice(&mut d);
    assert_eq!(
        calls(&d, Slot::LoginBegin),
        vec![r#"{"method":"stored_session","open_browser":false,"provider":"metask"}"#.to_string()]
    );
    awaiting_models(&mut d);
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    key(&mut d, KeyCode::Enter);
    key(&mut d, KeyCode::Enter);
    let completes = calls(&d, Slot::LoginComplete);
    assert_eq!(completes.len(), 1, "{completes:?}");
    assert!(
        completes[0].starts_with(r#"{"action":"choose","#),
        "{completes:?}"
    );
    assert!(completes[0].contains(r#""model":"glm-5""#), "{completes:?}");
    assert_eq!(d.kernel.rebinds.len(), 1, "{:?}", d.kernel.rebinds);
    assert_eq!(d.kernel.rebinds[0].0, "metask");
    assert_eq!(d.kernel.rebinds[0].1.as_deref(), Some("glm-5"));
    assert!(d.state.metask_dialog.is_none());
    assert!(
        texts(&d)
            .iter()
            .any(|(_, t)| t.starts_with("Default model set to glm-5"))
    );
}

#[test]
fn escape_at_the_first_choice_records_nothing_so_the_next_start_asks_again() {
    let mut d = driver(true);
    open_first_choice(&mut d);
    awaiting_models(&mut d);
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    key(&mut d, KeyCode::Esc);
    assert!(calls(&d, Slot::LoginComplete).is_empty());
    assert!(d.kernel.rebinds.is_empty());
    assert!(!calls(&d, Slot::LoginCancel).is_empty());
}

#[test]
fn a_refused_first_choice_says_so_and_binds_nothing() {
    let mut d = driver(true);
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"error":"model is not one the sign-in's model list offers","step":""}"#.into()),
    );
    open_first_choice(&mut d);
    awaiting_models(&mut d);
    key(&mut d, KeyCode::Enter);
    key(&mut d, KeyCode::Enter);
    assert!(d.kernel.rebinds.is_empty());
    assert!(
        texts(&d)
            .iter()
            .any(|(kind, t)| *kind == CellKind::ResultDanger
                && t.starts_with(
                    "Model not chosen: model is not one the sign-in's model list offers"
                ))
    );
}

#[test]
fn a_choice_that_cannot_be_written_to_auth_json_says_so_and_binds_nothing() {
    let mut d = driver(true);
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"error":"signed in, but the model choice could not be stored in auth.json: WriteFailed","step":"auth_file_write"}"#.into()),
    );
    open_first_choice(&mut d);
    awaiting_models(&mut d);
    key(&mut d, KeyCode::Enter);
    key(&mut d, KeyCode::Enter);
    assert!(d.kernel.rebinds.is_empty());
    assert!(texts(&d).iter().any(|(kind, t)| *kind == CellKind::ResultDanger
        && t.starts_with("Model not chosen: signed in, but the model choice could not be stored in auth.json")));
}

struct LoopbackGateway {
    origin: String,
    port: u16,
    handle: Option<std::thread::JoinHandle<()>>,
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

impl LoopbackGateway {
    fn start(status: &'static str, body: &'static str) -> Self {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        listener.set_nonblocking(true).expect("nonblocking");
        let port = listener.local_addr().expect("local addr").port();
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_thread = stop.clone();
        let handle = std::thread::spawn(move || {
            use std::io::Read;
            use std::io::Write;
            while !stop_thread.load(std::sync::atomic::Ordering::SeqCst) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(2)));
                        let mut buf = [0u8; 4096];
                        let _ = stream.read(&mut buf);
                        let response = format!(
                            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                            body.len()
                        );
                        let _ = stream.write_all(response.as_bytes());
                        let _ = stream.flush();
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(std::time::Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });
        Self {
            origin: format!("http://127.0.0.1:{port}"),
            port,
            handle: Some(handle),
            stop,
        }
    }

    fn fetch_models(&self) -> Result<String, String> {
        use std::io::Read;
        use std::io::Write;
        let mut stream =
            std::net::TcpStream::connect(("127.0.0.1", self.port)).map_err(|e| e.to_string())?;
        stream
            .set_read_timeout(Some(std::time::Duration::from_secs(2)))
            .map_err(|e| e.to_string())?;
        let req = format!(
            "GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nConnection: close\r\n\r\n",
            self.port
        );
        stream
            .write_all(req.as_bytes())
            .map_err(|e| e.to_string())?;
        let mut raw = String::new();
        stream.read_to_string(&mut raw).map_err(|e| e.to_string())?;
        let (head, body) = raw
            .split_once("\r\n\r\n")
            .ok_or_else(|| "bad http response".to_string())?;
        if !head.starts_with("HTTP/1.1 200") {
            return Err(head.lines().next().unwrap_or("http error").to_string());
        }
        Ok(body.to_string())
    }
}

impl Drop for LoopbackGateway {
    fn drop(&mut self) {
        self.stop.store(true, std::sync::atomic::Ordering::SeqCst);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

struct LoopbackCatalog<'a> {
    gateway: &'a LoopbackGateway,
}

impl metacodes_tui::route::catalog::Catalog for LoopbackCatalog<'_> {
    fn providers(&mut self) -> Result<String, String> {
        Ok(json!({
            "providers": [
                {
                    "id": "metask",
                    "display_name": "Metask",
                    "aliases": ["anthropic"],
                    "auth": {"scheme": "bearer"},
                    "credential_kinds": ["api_key", "metask_oauth"],
                    "channels": [{"id": "default", "base_url": self.gateway.origin, "routes": [{"protocol": "anthropic_messages"}]}],
                    "key": {"env": [{"name": "METASK_API_KEY"}]}
                }
            ]
        })
        .to_string())
    }

    fn offers(&mut self, request: &str) -> Result<String, String> {
        let req: serde_json::Value =
            serde_json::from_str(request).unwrap_or(serde_json::Value::Null);
        if req["metask"]["via"] != "session" {
            return Ok(json!({"offers": []}).to_string());
        }
        let body = self.gateway.fetch_models()?;
        let parsed: serde_json::Value = serde_json::from_str(&body).map_err(|e| e.to_string())?;
        let offers: Vec<serde_json::Value> = parsed["data"]
            .as_array()
            .into_iter()
            .flatten()
            .enumerate()
            .filter_map(|(i, item)| {
                let id = item["id"].as_str()?;
                Some(json!({
                    "offer_id": format!("o-g{i}"),
                    "provider": "metask",
                    "channel": "default",
                    "model": id,
                    "protocol": "anthropic_messages",
                    "endpoint": format!("{}/v1/messages", self.gateway.origin),
                    "default": false
                }))
            })
            .collect();
        Ok(json!({"offers": offers}).to_string())
    }
}

fn choose_unchosen_metask(gateway: &LoopbackGateway) -> metacodes_tui::route::start::Chosen {
    let dir = tempfile::tempdir().expect("tempdir");
    let state_root = dir.path().join("state");
    let cwd = dir.path().join("work");
    let oauth_dir = state_root.join("oauth");
    std::fs::create_dir_all(&oauth_dir).expect("mkdir oauth");
    std::fs::create_dir_all(&cwd).expect("mkdir cwd");
    let now = metacodes_tui::route::start::now_seconds();
    let session = json!({
        "schema_version": 1,
        "access_token": "tok-loopback-test",
        "refresh_token": "ref-loopback-test",
        "expires_at": now + 3600,
        "gateway_url": gateway.origin,
    });
    std::fs::write(oauth_dir.join("metask.json"), session.to_string()).expect("write session");
    let input = metacodes_tui::route::start::StartInput {
        state_root,
        cwd,
        flags: metacodes_tui::route::start::Flags::default(),
        env: metacodes_tui::route::credentials::Env::from_pairs([] as [(&str, &str); 0]),
        now,
    };
    let mut catalog = LoopbackCatalog { gateway };
    metacodes_tui::route::start::choose(input, &mut catalog).expect("choose route")
}

#[test]
fn metask_model_unchosen_login_defaults_to_choose_model() {
    let gateway = LoopbackGateway::start(
        "200 OK",
        r#"{"data":[{"id":"glm-5.3","max_input_tokens":200000},{"id":"glm-5.3-air","max_input_tokens":128000}]}"#,
    );
    let chosen = choose_unchosen_metask(&gateway);
    assert!(chosen.route.is_none());
    assert_eq!(
        chosen.unbound,
        Some(metacodes_tui::route::Unbound::MetaskModelUnchosen)
    );
    let reminder = chosen.reminder_text().expect("reminder");

    let mut d = driver(true);
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(format!(
            r#"{{"metask":{{"session":{{"path":"/s/oauth/metask.json","gateway":"{}","expires_at":1}},"auth_file":{{"state":"absent"}}}},"providers":[{{"id":"metask","label":"Metask","aliases":["anthropic"],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["browser","device_code"]}}]}}"#,
            gateway.origin
        )),
    );
    d.state.info.unbound = Some(reminder);
    d.state.info.model_choice_pending = true;

    send(&mut d, "/login");
    assert!(d.state.metask_kept.is_some());
    let rows = screen(&d);
    assert!(
        !rows.contains("Keep this sign-in"),
        "expected no Keep option while model is unchosen:\n{rows}"
    );
    has(&rows, "Signed in to Metask · no model chosen yet.");
    has(&rows, "❯ 1. Choose a model");
    has(
        &rows,
        "2. Sign in again (another account, or a fresh sign-in)",
    );
    has(&rows, "3. Sign out");

    key(&mut d, KeyCode::Esc);
    assert!(d.state.metask_kept.is_none());
    assert_eq!(
        texts(&d).last().unwrap().1,
        "No model chosen yet · /model chooses one"
    );

    send(&mut d, "/login");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('c'),
        KeyModifiers::CONTROL,
    )));
    assert!(d.state.metask_kept.is_none());
    assert_eq!(
        texts(&d).last().unwrap().1,
        "No model chosen yet · /model chooses one"
    );

    send(&mut d, "/login");
    key(&mut d, KeyCode::Enter);
    assert!(d.state.metask_kept.is_none());
    assert!(d.state.metask_dialog.is_some());
    assert_eq!(
        calls(&d, Slot::LoginBegin),
        vec![r#"{"method":"stored_session","open_browser":false,"provider":"metask"}"#.to_string()]
    );
    key(&mut d, KeyCode::Esc);
    assert!(d.state.metask_dialog.is_none());

    on_metask(&mut d, "glm-5.3", None);
    assert_eq!(d.state.info.unbound, None);
    assert!(!d.state.info.model_choice_pending);
    send(&mut d, "/login");
    let after = screen(&d);
    has(&after, "Signed in to Metask · glm-5.3\n");
    has(&after, "❯ 1. Keep this sign-in");
    assert_eq!(kept_sel(&d), 0);
}

#[test]
fn metask_model_unchosen_prompts_guide_model_not_login() {
    use metacodes_tui::app::lines::LineMode;
    use metacodes_tui::app::lines::Recv;
    use metacodes_tui::kernel::fake::FakeKernel;
    use metacodes_tui::kernel::fake::Pace;
    use metacodes_tui::kernel::fake::Script;
    use metacodes_tui::route::Unbound;

    let cases = [
        (
            "non_deepseek_list",
            "200 OK",
            r#"{"data":[{"id":"glm-5.3","max_input_tokens":200000},{"id":"glm-5.3-air","max_input_tokens":128000}]}"#,
        ),
        (
            "no_list",
            "500 Internal Server Error",
            r#"{"error":"down"}"#,
        ),
    ];

    for (label, status, body) in cases {
        let gateway = LoopbackGateway::start(status, body);
        let chosen = choose_unchosen_metask(&gateway);
        assert!(chosen.route.is_none(), "{label}");
        assert_eq!(
            chosen.unbound,
            Some(Unbound::MetaskModelUnchosen),
            "{label}"
        );
        let reminder = chosen.reminder_text().expect("reminder");
        assert!(
            reminder.contains("  Choose a model:               /model\n"),
            "{label}: {reminder}"
        );
        assert!(
            !reminder.contains("Sign in to Metask:            /login"),
            "{label}: {reminder}"
        );
        assert!(
            !reminder.contains("Sign in to Metask: /login"),
            "{label}: {reminder}"
        );

        let short = metacodes_tui::route::short_reason(&Unbound::MetaskModelUnchosen);
        assert!(short.contains("/model"), "{label}: {short}");
        assert!(!short.contains("/login"), "{label}: {short}");

        let mut d = driver(true);
        d.kernel.unbound = Some(reminder.clone());
        d.kernel.json.insert(Slot::Describe, Ok("{}".into()));
        d.state.info.unbound = Some(reminder.clone());
        d.state.info.model_choice_pending = true;
        send(&mut d, "hi");
        let full: String = texts(&d).into_iter().map(|(_, t)| t + "\n").collect();
        assert!(full.contains("Choose a model:"), "{label}: {full}");
        assert!(full.contains("/model"), "{label}: {full}");
        assert!(
            !full.contains("Sign in to Metask:            /login"),
            "{label}: {full}"
        );

        send(&mut d, "/status");
        let status_out: String = texts(&d).into_iter().map(|(_, t)| t + "\n").collect();
        assert!(
            status_out.contains("  Model:       not set — /model chooses one"),
            "{label}: {status_out}"
        );
        assert!(
            !status_out.contains("not set — /login, or configure .env"),
            "{label}: {status_out}"
        );

        let mut kernel = FakeKernel::new(
            Script::parse("").unwrap(),
            Pace::Instant,
            std::sync::Arc::new(|_| {}),
        );
        kernel.unbound = Some(reminder.clone());
        kernel.model_choice_pending = true;
        let mut line_state = metacodes_tui::app::UiState::new(
            metacodes_tui::kernel::Kernel::session_info(&kernel),
            80,
            24,
        );
        line_state.info.unbound = Some(reminder);
        line_state.info.model_choice_pending = true;
        line_state.info.model_line = metacodes_tui::app::startup::MODEL_UNCHOSEN_LINE.into();
        line_state.transcript.clear();
        line_state.push_banner();
        let mut out = Vec::new();
        let mut tty_out = Vec::new();
        let mut reader = std::io::Cursor::new(b"hi\n/exit\n".to_vec());
        let mut recv = |_| Recv::Timeout;
        let mut mode = LineMode::new(&mut line_state, &mut kernel, 80);
        mode.banner(true, &mut tty_out).unwrap();
        let tty_banner = String::from_utf8(tty_out).unwrap();
        assert!(
            tty_banner.contains(metacodes_tui::app::startup::MODEL_UNCHOSEN_LINE),
            "{label}: {tty_banner}"
        );
        assert!(
            !tty_banner.contains(metacodes_tui::app::startup::NOT_SET_LINE),
            "{label}: {tty_banner}"
        );
        mode.banner(false, &mut out).unwrap();
        mode.run(&mut reader, &mut out, &mut recv).unwrap();
        let printed = String::from_utf8(out).unwrap();
        assert!(printed.contains("Choose a model:"), "{label}: {printed}");
        assert!(printed.contains("/model"), "{label}: {printed}");
        assert!(
            !printed.contains("Sign in to Metask:            /login"),
            "{label}: {printed}"
        );
    }
}

#[test]
fn reauth_preselects_current_model_and_switches_only_after_confirm() {
    let dir = tempfile::tempdir().expect("tempdir");
    let models_path = dir.path().join("models.toml");
    let config_path = dir.path().join("config.json");
    let models_before = "[models]\n\"switch-1\" = 128000\n";
    let config_before = "{\"keep\":true}\n";
    std::fs::write(&models_path, models_before).expect("write models.toml");
    std::fs::write(&config_path, config_before).expect("write config.json");

    let mut d = driver(true);
    d.state.state_root = Some(dir.path().to_path_buf());
    d.state.metask_sign_in = true;
    d.state.info.model = "switch-1".into();
    d.state.effort = Some("high".into());

    send(&mut d, "/login --reauth");
    if stage(&d) == Some(Stage::ChooseWay) {
        key(&mut d, KeyCode::Char('1'));
    }
    assert_eq!(stage(&d), Some(Stage::SigningIn));
    assert!(d.kernel.rebinds.is_empty());

    poll(
        &mut d,
        &format!(
            r#"{{"state":"awaiting_completion","transcript":"","accepts_pasted_address":false,"account":"new@example.com",{MODELS}}}"#
        ),
    );
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    assert!(d.kernel.rebinds.is_empty());
    assert!(calls(&d, Slot::LoginComplete).is_empty());
    assert_eq!(
        d.state
            .metask_dialog
            .as_ref()
            .and_then(|dialog| dialog.chosen_model())
            .map(|m| m.id.as_str()),
        Some("switch-1")
    );
    let rows = screen(&d);
    has(&rows, ">* switch-1");
    has(&rows, "this session and future default");
    assert_eq!(
        std::fs::read_to_string(&models_path).unwrap(),
        models_before
    );
    assert_eq!(
        std::fs::read_to_string(&config_path).unwrap(),
        config_before
    );

    let mut cancelled = driver(true);
    cancelled.state.state_root = Some(dir.path().to_path_buf());
    cancelled.state.metask_sign_in = true;
    cancelled.state.info.model = "switch-1".into();
    send(&mut cancelled, "/login --reauth");
    if stage(&cancelled) == Some(Stage::ChooseWay) {
        key(&mut cancelled, KeyCode::Char('1'));
    }
    poll(
        &mut cancelled,
        &format!(
            r#"{{"state":"awaiting_completion","transcript":"","accepts_pasted_address":false,"account":"new@example.com",{MODELS}}}"#
        ),
    );
    assert_eq!(stage(&cancelled), Some(Stage::ChooseModel));
    key(&mut cancelled, KeyCode::Esc);
    assert!(cancelled.state.metask_dialog.is_none());
    assert!(cancelled.kernel.rebinds.is_empty());
    assert!(calls(&cancelled, Slot::LoginComplete).is_empty());
    assert_eq!(cancelled.state.info.model, "switch-1");

    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"revoked","default_forgotten":false}"#.into()),
    );
    key(&mut d, KeyCode::Enter);
    assert_eq!(
        calls(&d, Slot::LoginComplete),
        vec![
            r#"{"action":"store","effort":"high","model":"switch-1"}"#.to_string(),
            r#"{"action":"finish"}"#.to_string(),
        ]
    );
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("switch-1".to_string()),
            Some("high".to_string()),
        )]
    );
    assert!(calls(&d, Slot::ProviderSetDefault).is_empty());
    assert_eq!(
        std::fs::read_to_string(&models_path).unwrap(),
        models_before
    );
    assert_eq!(
        std::fs::read_to_string(&config_path).unwrap(),
        config_before
    );
}

#[test]
fn reauth_when_current_model_is_unavailable_explains_why_and_waits_for_confirmation() {
    let dir = tempfile::tempdir().expect("tempdir");
    let models_path = dir.path().join("models.toml");
    let config_path = dir.path().join("config.json");
    let models_before = "[models]\n\"claude-opus-4-8\" = 1000000\n";
    let config_before = "{\"keep\":true}\n";
    std::fs::write(&models_path, models_before).expect("write models.toml");
    std::fs::write(&config_path, config_before).expect("write config.json");

    let mut d = driver(true);
    d.state.state_root = Some(dir.path().to_path_buf());
    d.state.metask_sign_in = true;
    d.state.info.model = "claude-opus-4-8".into();

    send(&mut d, "/login --reauth");
    if stage(&d) == Some(Stage::ChooseWay) {
        key(&mut d, KeyCode::Char('1'));
    }
    assert_eq!(stage(&d), Some(Stage::SigningIn));

    poll(
        &mut d,
        &format!(
            r#"{{"state":"awaiting_completion","transcript":"","accepts_pasted_address":false,"account":"new@example.com",{MODELS}}}"#
        ),
    );
    assert_eq!(stage(&d), Some(Stage::ChooseModel));
    assert!(d.kernel.rebinds.is_empty());
    assert!(calls(&d, Slot::LoginComplete).is_empty());
    let rows = screen(&d);
    has(&rows, "claude-opus-4-8");
    has(&rows, "unavailable on this account");
    has(&rows, "this session and future default");
    assert_eq!(
        std::fs::read_to_string(&models_path).unwrap(),
        models_before
    );
    assert_eq!(
        std::fs::read_to_string(&config_path).unwrap(),
        config_before
    );

    key(&mut d, KeyCode::Down);
    assert!(d.kernel.rebinds.is_empty());
    assert!(calls(&d, Slot::LoginComplete).is_empty());
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"revoked","default_forgotten":false}"#.into()),
    );
    key(&mut d, KeyCode::Enter);
    assert_eq!(
        calls(&d, Slot::LoginComplete),
        vec![
            r#"{"action":"store","effort":null,"model":"switch-1"}"#.to_string(),
            r#"{"action":"finish"}"#.to_string(),
        ]
    );
    assert_eq!(
        d.kernel.rebinds,
        vec![("metask".to_string(), Some("switch-1".to_string()), None)]
    );
    assert_eq!(
        std::fs::read_to_string(&models_path).unwrap(),
        models_before
    );
    assert_eq!(
        std::fs::read_to_string(&config_path).unwrap(),
        config_before
    );
}

#[test]
fn reauth_notices_render_in_chinese_l10n_for_preselected_unavailable_and_unbound_cases() {
    metacodes_tui::l10n::with(metacodes_tui::l10n::Lang::ZhCn, || {
        let mut preselected = driver(true);
        preselected.state.metask_sign_in = true;
        preselected.state.info.model = "switch-1".into();
        send(&mut preselected, "/login --reauth");
        if stage(&preselected) == Some(Stage::ChooseWay) {
            key(&mut preselected, KeyCode::Char('1'));
        }
        poll(
            &mut preselected,
            &format!(
                r#"{{"state":"awaiting_completion","transcript":"","accepts_pasted_address":false,"account":"new@example.com",{MODELS}}}"#
            ),
        );
        let rows = screen(&preselected);
        has(&rows, "已先选中原来的模型 switch-1");
        has(&rows, "本次会话和以后默认");

        let mut unavailable = driver(true);
        unavailable.state.metask_sign_in = true;
        unavailable.state.info.model = "claude-opus-4-8".into();
        send(&mut unavailable, "/login --reauth");
        if stage(&unavailable) == Some(Stage::ChooseWay) {
            key(&mut unavailable, KeyCode::Char('1'));
        }
        poll(
            &mut unavailable,
            &format!(
                r#"{{"state":"awaiting_completion","transcript":"","accepts_pasted_address":false,"account":"new@example.com",{MODELS}}}"#
            ),
        );
        let rows = screen(&unavailable);
        has(&rows, "新账号用不了原来的模型 claude-opus-4-8");
        has(&rows, "本次会话和以后默认");

        let mut unbound = driver(true);
        unbound.state.info.model.clear();
        send(&mut unbound, "/login --reauth");
        if stage(&unbound) == Some(Stage::ChooseWay) {
            key(&mut unbound, KeyCode::Char('1'));
        }
        poll(
            &mut unbound,
            &format!(
                r#"{{"state":"awaiting_completion","transcript":"","accepts_pasted_address":false,"account":"new@example.com",{MODELS}}}"#
            ),
        );
        let rows = screen(&unbound);
        has(&rows, "请选择一个模型");
        has(&rows, "本次会话和以后默认");
    });
}
