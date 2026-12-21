mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::login::Stage;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;

const STATUS: &str = r#"{"metask":{"session":null},"providers":[
{"id":"metask","label":"Metask","aliases":["anthropic"],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["browser","device_code"]},
{"id":"deepseek","label":"DeepSeek","aliases":[],"key":null,"oauth":false,"oauth_support":"documented","key_grant":null,"key_setup":{"note":null,"default_page":"platform","pages":[{"id":"platform","label":"DeepSeek Platform","url":"https://platform.deepseek.com/api_keys"}]},"methods":["api_key"]},
{"id":"kimi","label":"Moonshot Kimi","aliases":["moonshot"],"key":null,"oauth":false,"oauth_support":"documented","key_grant":null,"key_setup":{"note":"Create the key on the Kimi API Platform.","default_page":"cn","pages":[{"id":"cn","label":"China · Kimi API Platform","url":"https://platform.kimi.com/console/api-keys"},{"id":"global","label":"Global · Kimi API Platform","url":"https://platform.kimi.ai/console/api-keys"}]},"methods":["api_key"]},
{"id":"chatgpt-codex","label":"ChatGPT (Codex)","aliases":[],"key":null,"oauth":true,"oauth_support":"unofficial","key_grant":null,"key_setup":null,"methods":["browser"]},
{"id":"openrouter","label":"OpenRouter","aliases":[],"key":{"state":"stored","manage_url":"https://openrouter.ai/settings/keys/old"},"oauth":false,"oauth_support":"documented","key_grant":{"origin":"https://openrouter.ai"},"key_setup":{"note":null,"default_page":"keys","pages":[{"id":"keys","label":"OpenRouter API keys","url":"https://openrouter.ai/keys"}]},"methods":["browser","device_code","api_key"]}]}"#;

fn driver() -> Driver {
    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    d.kernel.json.insert(Slot::AuthStatus, Ok(STATUS.into()));
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginSubmit, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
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

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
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
    d.state.login_dialog.as_ref().map(|l| l.stage)
}

#[test]
fn api_key_login_picks_the_plan_masks_the_key_and_stores_it() {
    let mut d = driver();
    send(&mut d, "/login moonshot");
    assert_eq!(stage(&d), Some(Stage::KeyPage));
    let rows = screen(&d);
    for want in [
        "  Login\n",
        "  Create an API key for Moonshot Kimi\n",
        "  Create the key on the Kimi API Platform.\n",
        "  Which plan is the key for?\n",
        "  ❯ 1. China · Kimi API Platform\n",
        "    2. Global · Kimi API Platform\n",
        "  ↑/↓ to select · Enter to continue · Esc to go back",
    ] {
        assert!(rows.contains(want), "{want}\n{rows}");
    }
    key(&mut d, KeyCode::Down);
    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::KeyEntry));
    let rows = screen(&d);
    assert!(rows.contains("  Create a key on this page, then paste it here:\n\nhttps://platform.kimi.ai/console/api-keys\n"), "{rows}");
    assert!(
        rows.contains("  Key: (paste it; it is not shown)"),
        "{rows}"
    );
    assert!(
        rows.contains("  Ctrl+Y copies the address · Enter to check and store · Esc to go back"),
        "{rows}"
    );
    d.event(Event::Paste(" sk-abc\n".into()));
    let rows = screen(&d);
    assert!(rows.contains("  Key: ••••••  (6 characters)"), "{rows}");
    assert!(!rows.contains("sk-abc"), "{rows}");
    key(&mut d, KeyCode::Enter);
    let begin: serde_json::Value = serde_json::from_str(&calls(&d, Slot::LoginBegin)[0]).unwrap();
    assert_eq!(begin["provider"], "kimi");
    assert_eq!(begin["method"], "api_key");
    assert_eq!(begin["key_page"], "global");
    assert_eq!(begin["check"], true);
    assert_eq!(calls(&d, Slot::LoginSubmit), vec!["sk-abc".to_string()]);
    assert_eq!(stage(&d), Some(Stage::SigningIn));
    assert!(screen(&d).contains("  Signing in to Moonshot Kimi…\n\n  Waiting for the provider…"));
    poll(
        &mut d,
        r#"{"state":"running","transcript":"Checking the key with Moonshot Kimi…"}"#,
    );
    assert!(screen(&d).contains("  Checking the key with Moonshot Kimi…"));
    poll(&mut d, r#"{"state":"succeeded","transcript":""}"#);
    assert!(d.state.login_dialog.is_none());
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Stored the key for Moonshot Kimi · /model to choose a model".into()
        )
    );
    assert_eq!(calls(&d, Slot::Providers).len(), 1);
}

#[test]
fn a_stored_key_names_a_shell_variable_read_before_it() {
    let mut d = driver();
    let home = tempfile::tempdir().unwrap();
    std::fs::write(home.path().join(".env"), "KIMI_FILE_ONLY_M2=sk\n").unwrap();
    d.state.state_root = Some(home.path().to_path_buf());
    let fx = metacodes_tui::app::reports::reply(
        &mut d.state,
        metacodes_tui::app::reports::Purpose::KeyShadow("kimi".into()),
        Ok(metacodes_tui::kernel::Reply::Json(r#"{"providers":[{"id":"kimi","key":{"env":[{"name":"KIMI_FILE_ONLY_M2"},{"name":"PATH"}]}}]}"#.into())),
    );
    assert!(!fx.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::Lines,
            "PATH is set in your shell and is used before the stored key: unset it to use the key you just stored.".into()
        )
    );
    metacodes_tui::app::reports::reply(
        &mut d.state,
        metacodes_tui::app::reports::Purpose::KeyShadow("kimi".into()),
        Ok(metacodes_tui::kernel::Reply::Json(
            r#"{"providers":[{"id":"kimi","key":{"env":[{"name":"KIMI_FILE_ONLY_M2"}]}}]}"#.into(),
        )),
    );
    let path = home.path().join(".env").display().to_string();
    assert_eq!(
        last(&d).1,
        format!(
            "KIMI_FILE_ONLY_M2 in {path} is used before the stored key: remove it from that file to use the key you just stored."
        )
    );
}

#[test]
fn a_refused_key_says_why_and_retries_on_the_same_page() {
    let mut d = driver();
    send(&mut d, "/login deepseek");
    key(&mut d, KeyCode::Enter);
    d.event(Event::Paste("sk-bad".into()));
    key(&mut d, KeyCode::Enter);
    let cancels = calls(&d, Slot::LoginCancel).len();
    poll(
        &mut d,
        r#"{"state":"failed","failure":"KeyRefused","failure_cause":null,"transcript":""}"#,
    );
    assert_eq!(stage(&d), Some(Stage::Failed));
    assert_eq!(calls(&d, Slot::LoginCancel).len(), cancels + 1);
    let rows = screen(&d);
    assert!(
        rows.contains("  The key for DeepSeek was not stored: KeyRefused\n"),
        "{rows}"
    );
    assert!(rows.contains("  The provider refused this key. Check that it was copied whole and that it is a key for the plan\n  you chose."), "{rows}");
    assert!(rows.contains("  Enter to retry · Esc to cancel"), "{rows}");
    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::KeyEntry));
    assert!(screen(&d).contains("  Key: (paste it; it is not shown)"));
    key(&mut d, KeyCode::Esc);
    assert_eq!(stage(&d), Some(Stage::KeyPage));
    key(&mut d, KeyCode::Esc);
    assert_eq!(stage(&d), Some(Stage::Choose));
    let rows = screen(&d);
    assert!(
        rows.contains(
            "  Sign in to a provider; the login is stored on this machine and used by new sessions."
        ),
        "{rows}"
    );
    assert!(
        rows.contains("  ❯ 1. deepseek       DeepSeek         API key"),
        "{rows}"
    );
    assert!(
        rows.contains("    3. chatgpt-codex  ChatGPT (Codex)  browser sign-in · unofficial"),
        "{rows}"
    );
    assert!(!rows.contains("metask "), "{rows}");
    key(&mut d, KeyCode::Esc);
    assert!(d.state.login_dialog.is_none());
    assert_eq!(
        last(&d),
        (CellKind::CommandResult, "Login interrupted".into())
    );
}

#[test]
fn key_grant_on_another_device_takes_the_code_back() {
    let mut d = driver();
    send(&mut d, "/login openrouter");
    assert_eq!(stage(&d), Some(Stage::How));
    let rows = screen(&d);
    assert!(rows.contains("  Sign in to OpenRouter\n"), "{rows}");
    assert!(rows.contains("  OpenRouter creates an API key on your account; what you use is billed to your OpenRouter credits."), "{rows}");
    assert!(
        rows.contains("1. Sign in with the browser on this computer"),
        "{rows}"
    );
    assert!(
        rows.contains("2. Sign in on another device (SSH, no browser here)"),
        "{rows}"
    );
    assert!(
        rows.contains("3. Paste an API key you already have"),
        "{rows}"
    );
    key(&mut d, KeyCode::Char('2'));
    assert_eq!(stage(&d), Some(Stage::Starting));
    let begin: serde_json::Value = serde_json::from_str(&calls(&d, Slot::LoginBegin)[0]).unwrap();
    assert_eq!(begin["method"], "device_code");
    poll(
        &mut d,
        r#"{"state":"awaiting_input","transcript":"","verification_uri":"https://openrouter.ai/auth?code=XY"}"#,
    );
    assert_eq!(stage(&d), Some(Stage::CodeEntry));
    let rows = screen(&d);
    for want in [
        "  Sign in to OpenRouter on another device\n",
        "  1. Open this URL on any device:\nhttps://openrouter.ai/auth?code=XY\n",
        "  2. Approve the new API key. OpenRouter then shows a code.\n",
        "  3. Paste the code here (it works once, for 10 minutes):\n",
        "  Code: (paste it; it is not shown)",
        "  Ctrl+Y copies the address · Enter to finish · Esc to go back",
    ] {
        assert!(rows.contains(want), "{want}\n{rows}");
    }
    for c in "c0de".chars() {
        key(&mut d, KeyCode::Char(c));
    }
    assert!(screen(&d).contains("  Code: ••••  (4 characters)"));
    key(&mut d, KeyCode::Enter);
    assert_eq!(calls(&d, Slot::LoginSubmit), vec!["c0de".to_string()]);
    assert_eq!(stage(&d), Some(Stage::SigningIn));
    poll(
        &mut d,
        r#"{"state":"failed","failure":"KeyGrantCodeExpired","failure_cause":null}"#,
    );
    assert!(
        screen(&d)
            .contains("  That code expired (codes last 10 minutes). Run /login openrouter again.")
    );
    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::How));
    key(&mut d, KeyCode::Char('2'));
    poll(
        &mut d,
        r#"{"state":"awaiting_input","verification_uri":"https://openrouter.ai/auth?code=Z"}"#,
    );
    d.event(Event::Paste("c1".into()));
    key(&mut d, KeyCode::Enter);
    let after = STATUS.replace(
        r#""key":{"state":"stored","manage_url":"https://openrouter.ai/settings/keys/old"}"#,
        r#""key":{"state":"stored","obtained":"key_grant","described":true,"label":"metacodes","limit_usd":5,"expires_at":"2027-01-31T00:00:00Z","free_tier":true,"manage_url":"https://openrouter.ai/settings/keys/new"}"#,
    );
    d.kernel.json.insert(Slot::AuthStatus, Ok(after));
    poll(&mut d, r#"{"state":"succeeded"}"#);
    let tail: Vec<(CellKind, String)> = d
        .state
        .transcript
        .cells()
        .iter()
        .rev()
        .take(3)
        .rev()
        .map(|c| (c.kind, c.text.clone()))
        .collect();
    assert_eq!(
        tail,
        vec![
            (
                CellKind::CommandResult,
                "Signed in to OpenRouter · key metacodes on your account · spending limit $5.00 · expires 2027-01-31".into()
            ),
            (
                CellKind::ResultWarn,
                "Your OpenRouter account has no credits yet: only free models (:free) answer until you add some at https://openrouter.ai/credits".into()
            ),
            (
                CellKind::ResultWarn,
                "The key from your previous sign-in may still work on OpenRouter; delete it there if you no longer need it: https://openrouter.ai/settings/keys/old".into()
            ),
        ]
    );
    let picker = d.state.picker.as_ref().expect("the model picker opens");
    assert_eq!(picker.filter, ":free");
    assert_eq!(
        picker.scope,
        metacodes_tui::app::model_picker::Scope::Global
    );
    assert_eq!(calls(&d, Slot::Providers).len(), 1);
}

#[test]
fn a_key_grant_on_an_account_with_credits_opens_model_unfiltered() {
    let mut d = driver();
    send(&mut d, "/login openrouter");
    key(&mut d, KeyCode::Char('2'));
    poll(
        &mut d,
        r#"{"state":"awaiting_input","verification_uri":"https://openrouter.ai/auth?code=Z"}"#,
    );
    let after = STATUS.replace(
        r#""key":{"state":"stored","manage_url":"https://openrouter.ai/settings/keys/old"}"#,
        r#""key":{"state":"stored","obtained":"pasted","described":true,"limit_usd":null,"free_tier":false,"manage_url":"https://openrouter.ai/settings/keys/old"}"#,
    );
    d.kernel.json.insert(Slot::AuthStatus, Ok(after));
    d.event(Event::Paste("c1".into()));
    key(&mut d, KeyCode::Enter);
    poll(&mut d, r#"{"state":"succeeded"}"#);
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Stored the key for OpenRouter · a new key on your account · no spending limit · never expires".into()
        )
    );
    let picker = d.state.picker.as_ref().expect("the model picker opens");
    assert_eq!(picker.filter, "");
    assert_eq!(
        picker.scope,
        metacodes_tui::app::model_picker::Scope::Global
    );
}

#[test]
fn the_key_page_opens_in_the_browser_unless_told_not_to() {
    use metacodes_tui::app::Effect;
    let opened = |d: &Driver| -> Vec<String> {
        d.terminal
            .iter()
            .filter_map(|e| match e {
                Effect::OpenUrl(url) => Some(url.clone()),
                _ => None,
            })
            .collect()
    };
    let mut d = driver();
    send(&mut d, "/login moonshot");
    key(&mut d, KeyCode::Down);
    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::KeyEntry));
    assert_eq!(
        opened(&d),
        vec!["https://platform.kimi.ai/console/api-keys".to_string()]
    );
    let mut d = driver();
    send(&mut d, "/login moonshot --no-browser");
    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::KeyEntry));
    assert!(opened(&d).is_empty());
}

#[test]
fn a_pasted_login_key_never_prints_and_is_wiped_once_sent() {
    use metacodes_tui::app::Event as AppEvent;
    use metacodes_tui::app::calls::Ask;
    use metacodes_tui::app::login::Action;
    use metacodes_tui::app::reports::Purpose;
    use metacodes_tui::route::credentials::Secret;
    let plain = "sk-or-plain-7788";
    let begun = Purpose::LoginBegun(Some(Secret::new(plain)));
    assert!(!format!("{begun:?}").contains(plain), "{begun:?}");
    let action = Action::Begin {
        method: "api_key",
        key_page: None,
        then_submit: Some(Secret::new(plain)),
    };
    assert!(!format!("{action:?}").contains(plain), "{action:?}");
    let mut d = driver();
    let ask = Ask::Slot {
        purpose: Purpose::LoginSubmitted,
        slot: Slot::LoginSubmit,
        request: plain.to_string(),
    };
    let event = metacodes_tui::app::calls::perform(&mut d.kernel, ask);
    assert_eq!(calls(&d, Slot::LoginSubmit), vec![plain.to_string()]);
    let AppEvent::KernelReply {
        ask: Ask::Slot { request, .. },
        ..
    } = &event
    else {
        panic!("{event:?}");
    };
    assert!(request.is_empty());
    assert!(!format!("{event:?}").contains(plain));
}

#[test]
fn browser_sign_in_takes_a_pasted_address_and_esc_cancels() {
    let mut d = driver();
    send(&mut d, "/login chatgpt-codex --no-browser");
    assert_eq!(stage(&d), Some(Stage::SigningIn));
    let begin: serde_json::Value = serde_json::from_str(&calls(&d, Slot::LoginBegin)[0]).unwrap();
    assert_eq!(begin["method"], "browser");
    assert_eq!(begin["open_browser"], false);
    poll(
        &mut d,
        "{\"state\":\"running\",\"transcript\":\"Open this page to sign in:\\nhttps://auth.example/start\\n\",\"accepts_pasted_address\":true}",
    );
    let rows = screen(&d);
    assert!(rows.contains("  Signing in to ChatGPT (Codex)…\n\n  Open this page to sign in:\nhttps://auth.example/start\n"), "{rows}");
    assert!(rows.contains("  Browser on another computer? Once you sign in there, it ends on a page that does not load: paste"), "{rows}");
    assert!(rows.contains("  Address: (paste it here)"), "{rows}");
    d.event(Event::Paste("http://localhost:1455/cb?state=1".into()));
    assert!(
        screen(&d)
            .contains("  Address: http://localhost:1455/cb… (32 characters) · Enter to use it")
    );
    key(&mut d, KeyCode::Enter);
    assert_eq!(
        calls(&d, Slot::LoginSubmit),
        vec!["http://localhost:1455/cb?state=1".to_string()]
    );
    poll(
        &mut d,
        "{\"state\":\"running\",\"transcript\":\"Open this page to sign in:\\nhttps://auth.example/start\\n\",\"accepts_pasted_address\":true,\"paste_refusal\":\"no_code\"}",
    );
    assert!(screen(&d).contains("  That address carries no code. Paste the address the browser ended on after you signed in."));
    let cancels = calls(&d, Slot::LoginCancel).len();
    key(&mut d, KeyCode::Esc);
    assert_eq!(calls(&d, Slot::LoginCancel).len(), cancels + 1);
    assert!(d.state.login_dialog.is_none());
    assert_eq!(last(&d).1, "Login interrupted");
}

#[test]
fn login_arguments_and_metask() {
    let mut d = driver();
    send(&mut d, "/login --bogus");
    let texts: Vec<String> = d
        .state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect();
    assert!(texts.contains(&"Unknown /login argument '--bogus'".to_string()));
    assert!(last(&d).1.starts_with("Usage: /login [--no-browser] [--reauth]\n       /login <provider> [--device-code] [--no-browser] [--client-id <id>]\n"));
    send(&mut d, "/login a b");
    let texts: Vec<String> = d
        .state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect();
    assert!(texts.contains(&"Unknown /login argument 'b'".to_string()));
    for line in ["/login", "/login metask", "/login anthropic"] {
        send(&mut d, line);
        assert!(d.state.login_dialog.is_none());
        assert!(d.state.metask_dialog.is_some());
        key(&mut d, KeyCode::Esc);
        assert!(d.state.metask_dialog.is_none());
        assert_eq!(last(&d).1, "Login interrupted · nothing was changed");
    }
    send(&mut d, "/login kimi --reauth");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "--reauth goes with the Metask sign-in: /login --reauth, or /login metask --reauth"
                .into()
        )
    );
    send(&mut d, "/login nope");
    assert_eq!(
        last(&d),
        (CellKind::ResultDanger, "Unknown provider 'nope'".into())
    );
    let begun = calls(&d, Slot::LoginBegin).len();
    send(&mut d, "/login --device-code");
    assert_eq!(stage(&d), Some(Stage::Choose));
    assert_eq!(calls(&d, Slot::LoginBegin).len(), begun);
    key(&mut d, KeyCode::Esc);
    assert_eq!(last(&d).1, "Login interrupted");
}

#[test]
fn menu_offers_login_and_logout_rows_once_the_command_is_typed() {
    let mut d = driver();
    let status: serde_json::Value = serde_json::from_str(STATUS).unwrap();
    d.state.slash_rows = metacodes_tui::app::login::menu_rows(&status);
    d.event(Event::Paste("/login".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(
        names,
        vec![
            "/login",
            "/login openrouter",
            "/login deepseek",
            "/login kimi",
            "/login chatgpt-codex"
        ]
    );
    let rows = screen(&d);
    assert!(
        rows.contains("Sign in to OpenRouter: in the browser, on another device, or with a key"),
        "{rows}"
    );
    assert!(rows.contains("Store a DeepSeek API key"), "{rows}");
    assert!(rows.contains("Sign in to ChatGPT (Codex)"), "{rows}");
    key(&mut d, KeyCode::Down);
    key(&mut d, KeyCode::Down);
    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::KeyPage));
    assert!(screen(&d).contains("Create an API key for DeepSeek"));
    key(&mut d, KeyCode::Esc);
    key(&mut d, KeyCode::Esc);
    assert!(d.state.login_dialog.is_none());

    d.event(Event::Paste("/lo".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert!(!names.iter().any(|n| n.contains(' ')), "{names:?}");
    for _ in 0..3 {
        key(&mut d, KeyCode::Backspace);
    }
    d.event(Event::Paste("/logout".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(names, vec!["/logout", "/logout openrouter"]);
    assert!(screen(&d).contains("Forget the OpenRouter key stored here"));
}

#[test]
fn login_and_logout_menu_stays_open_and_filters_after_space() {
    let mut d = driver();
    let status: serde_json::Value = serde_json::from_str(STATUS).unwrap();
    d.state.slash_rows = metacodes_tui::app::login::menu_rows(&status);

    d.event(Event::Paste("/lo".into()));
    key(&mut d, KeyCode::Tab);
    assert_eq!(d.state.composer.text(), "/login ");
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(
        names,
        vec![
            "/login openrouter",
            "/login deepseek",
            "/login kimi",
            "/login chatgpt-codex",
        ]
    );

    d.event(Event::Paste("de".into()));
    assert_eq!(d.state.composer.text(), "/login de");
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(names, vec!["/login deepseek", "/login chatgpt-codex"]);

    d.event(Event::Paste("ep".into()));
    assert_eq!(d.state.composer.text(), "/login deep");
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(names, vec!["/login deepseek"]);

    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::KeyPage));
    assert!(screen(&d).contains("Create an API key for DeepSeek"));
    key(&mut d, KeyCode::Esc);
    key(&mut d, KeyCode::Esc);

    d.event(Event::Paste("/logout ".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(names, vec!["/logout openrouter"]);

    d.event(Event::Paste("op".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(names, vec!["/logout openrouter"]);

    d.event(Event::Paste(" extra".into()));
    assert!(d.state.slash_menu().is_empty());
}

#[test]
fn a_stored_key_refreshes_the_menu_rows() {
    let mut d = driver();
    send(&mut d, "/login deepseek");
    key(&mut d, KeyCode::Enter);
    d.event(Event::Paste("sk-1".into()));
    key(&mut d, KeyCode::Enter);
    let before = d
        .kernel
        .calls
        .iter()
        .filter(|c| matches!(c, Call::Json(Slot::AuthStatus, _)))
        .count();
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(STATUS.replace(
            r#""id":"deepseek","label":"DeepSeek","aliases":[],"key":null"#,
            r#""id":"deepseek","label":"DeepSeek","aliases":[],"key":{"state":"stored"}"#,
        )),
    );
    poll(&mut d, r#"{"state":"succeeded"}"#);
    let after = d
        .kernel
        .calls
        .iter()
        .filter(|c| matches!(c, Call::Json(Slot::AuthStatus, _)))
        .count();
    assert_eq!(after, before + 1);
    assert!(
        d.state
            .slash_rows
            .iter()
            .any(|r| r.name == "/logout deepseek")
    );
}

fn key_bytes(d: &Driver) -> Vec<u8> {
    d.state.login_dialog.as_ref().unwrap().secret.raw().to_vec()
}

#[test]
fn the_key_field_is_zeroed_whenever_it_shrinks_or_is_sent() {
    let plain = "sk-abcdef";
    let mut d = driver();
    send(&mut d, "/login moonshot");
    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::KeyEntry));
    d.event(Event::Paste(plain.into()));
    let dialog = d.state.login_dialog.as_ref().unwrap();
    assert_eq!(dialog.secret.as_str(), plain);
    assert!(!format!("{dialog:?}").contains(plain), "{dialog:?}");
    assert_eq!(&key_bytes(&d)[..plain.len()], plain.as_bytes());

    key(&mut d, KeyCode::Backspace);
    let bytes = key_bytes(&d);
    assert_eq!(
        &bytes[..plain.len() - 1],
        &plain.as_bytes()[..plain.len() - 1]
    );
    assert!(bytes[plain.len() - 1..].iter().all(|b| *b == 0));

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('u'),
        KeyModifiers::CONTROL,
    )));
    assert!(key_bytes(&d).iter().all(|b| *b == 0));

    d.event(Event::Paste(plain.into()));
    key(&mut d, KeyCode::Esc);
    assert!(key_bytes(&d).iter().all(|b| *b == 0));

    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::KeyEntry));
    d.event(Event::Paste(plain.into()));
    key(&mut d, KeyCode::Enter);
    assert_eq!(calls(&d, Slot::LoginSubmit), vec![plain.to_string()]);
    assert!(key_bytes(&d).iter().all(|b| *b == 0));
}

#[test]
fn the_key_field_has_a_fixed_size_and_wipes_a_whole_character() {
    use metacodes_tui::route::credentials::KEY_BUFFER_LEN;
    use metacodes_tui::route::credentials::KeyBuffer;
    let mut buffer = KeyBuffer::new();
    let start = buffer.raw().as_ptr();
    for _ in 0..KEY_BUFFER_LEN {
        assert!(buffer.push('k'));
    }
    assert!(!buffer.push('k'));
    assert_eq!(buffer.len(), KEY_BUFFER_LEN);
    assert_eq!(buffer.raw().as_ptr(), start);
    buffer.clear();
    assert!(buffer.raw().iter().all(|b| *b == 0));
    assert!(buffer.push('é'));
    assert!(buffer.pop());
    assert!(buffer.raw().iter().all(|b| *b == 0));
    assert!(!buffer.pop());
}

#[test]
fn scrub_zeroes_the_text_in_place_before_emptying_it() {
    let mut text = String::from("sk-or-plain-7788");
    let (at, len) = (text.as_ptr(), text.len());
    metacodes_tui::app::calls::scrub(&mut text);
    assert!(text.is_empty());
    assert_eq!(text.as_ptr(), at);
    let left = unsafe { std::slice::from_raw_parts(at, len) };
    assert!(left.iter().all(|b| *b == 0), "{left:?}");
}

#[test]
fn a_pasted_address_never_shows_its_query_or_fragment() {
    for (pasted, head, n, secret) in [
        (
            "https://local.invalid/cb?code=DEMOSECRET",
            "https://local.invalid/cb",
            40,
            "DEMOSECRET",
        ),
        (
            "https://local.invalid/路径路径路径/cb?code=DEMOSECRET",
            "https://local.invalid/路径路径路径/cb",
            47,
            "DEMOSECRET",
        ),
        (
            "https://local.invalid/cb#state=DEMOFRAGMENT",
            "https://local.invalid/cb",
            43,
            "DEMOFRAGMENT",
        ),
    ] {
        let mut d = driver();
        send(&mut d, "/login chatgpt-codex --no-browser");
        poll(
            &mut d,
            "{\"state\":\"running\",\"transcript\":\"Open this page to sign in:\\nhttps://auth.example/start\\n\",\"accepts_pasted_address\":true}",
        );
        d.event(Event::Paste(pasted.into()));
        let rows = screen(&d);
        assert!(
            rows.contains(&format!(
                "  Address: {head}… ({n} characters) · Enter to use it"
            )),
            "{rows}"
        );
        assert!(!rows.contains(secret), "{rows}");
        assert!(!rows.contains("code="), "{rows}");
    }
}

#[test]
fn an_openrouter_sign_in_downloads_the_account_listing_and_model_shows_it_when_it_lands() {
    use metacodes_tui::kernel::KernelMsg;
    use metacodes_tui::kernel::fake::FakeListing;
    use metacodes_tui::route::openrouter_listing::When;
    let mut d = driver();
    d.kernel.listing = FakeListing::Held;
    d.kernel.offers = Some(r#"{"offers":[]}"#.into());
    send(&mut d, "/login openrouter");
    key(&mut d, KeyCode::Char('2'));
    poll(
        &mut d,
        r#"{"state":"awaiting_input","verification_uri":"https://openrouter.ai/auth?code=Z"}"#,
    );
    d.event(Event::Paste("c1".into()));
    key(&mut d, KeyCode::Enter);
    let after = STATUS.replace(
        r#""key":{"state":"stored","manage_url":"https://openrouter.ai/settings/keys/old"}"#,
        r#""key":{"state":"stored","obtained":"key_grant","described":true,"label":"metacodes","limit_usd":null,"free_tier":true,"manage_url":"https://openrouter.ai/settings/keys/new"}"#,
    );
    d.kernel.json.insert(Slot::AuthStatus, Ok(after));
    poll(&mut d, r#"{"state":"succeeded"}"#);
    assert_eq!(d.kernel.listing_asks, vec![When::Always]);
    let shown = screen(&d);
    assert!(
        shown.contains("Downloading the models your OpenRouter account can use…"),
        "{shown}"
    );
    assert!(
        shown.contains("nothing matches yet — OpenRouter's models are still downloading"),
        "{shown}"
    );
    d.kernel.offers = Some(
        r#"{"offers":[{"offer_id":"f1","offer_revision":1,"provider":"openrouter","channel":"main","model":"probe/alpha:free","display_name":"Probe Alpha (free)","protocol":"openai_chat"},{"offer_id":"p1","offer_revision":1,"provider":"openrouter","channel":"main","model":"probe/beta","display_name":"Probe Beta","protocol":"openai_chat"}]}"#
            .into(),
    );
    d.inbox
        .lock()
        .unwrap()
        .push(KernelMsg::OpenRouterListed(Ok(2)));
    d.event(Event::Tick);
    let shown = screen(&d);
    assert!(shown.contains("Probe Alpha (free)"), "{shown}");
    assert!(!shown.contains("Probe Beta"), "{shown}");
    assert!(!shown.contains("Downloading the models"), "{shown}");
}

const RELAY: &str = r#"{"metask":{"session":null},"providers":[
{"id":"deepseek","label":"DeepSeek","aliases":[],"key":null,"oauth":false,"oauth_support":"documented","key_grant":null,"key_setup":{"note":null,"default_page":"platform","pages":[{"id":"platform","label":"DeepSeek Platform","url":"https://platform.deepseek.com/api_keys"}]},"methods":["api_key"]},
{"id":"relay","label":"House relay","aliases":[],"key":null,"oauth":false,"oauth_support":"documented","key_grant":null,"key_setup":{"note":null,"default_page":"key","pages":[{"id":"key","label":"House relay","url":null}]},"methods":["api_key"]}]}"#;

#[test]
fn custom_provider_login_skips_method_choice_straight_to_key_paste() {
    for pasted in ["sk-relay-7731", "none"] {
        let mut d = driver();
        d.kernel.json.insert(Slot::AuthStatus, Ok(RELAY.into()));
        send(&mut d, "/login relay");
        assert_eq!(stage(&d), Some(Stage::KeyEntry));
        let rows = screen(&d);
        assert!(rows.contains("  Login\n"), "{rows}");
        assert!(
            rows.contains("  Key: (paste it; it is not shown)"),
            "{rows}"
        );
        for absent in [
            "Which plan",
            "How do you want to sign in",
            "❯ 1.",
            "https://",
        ] {
            assert!(!rows.contains(absent), "{absent}\n{rows}");
        }
        d.event(Event::Paste(pasted.into()));
        let rows = screen(&d);
        assert!(
            rows.contains(&format!(
                "  Key: {}  ({} characters)",
                "•".repeat(pasted.len()),
                pasted.len()
            )),
            "{rows}"
        );
        assert!(!rows.contains(pasted), "{rows}");
        assert!(calls(&d, Slot::LoginBegin).is_empty());
        key(&mut d, KeyCode::Enter);
        let begin: serde_json::Value =
            serde_json::from_str(&calls(&d, Slot::LoginBegin)[0]).unwrap();
        assert_eq!(begin["provider"], "relay");
        assert_eq!(begin["method"], "api_key");
        assert_eq!(begin["key_page"], "key");
        assert_eq!(begin["check"], true);
        assert_eq!(calls(&d, Slot::LoginSubmit), vec![pasted.to_string()]);
        assert_eq!(stage(&d), Some(Stage::SigningIn));
        poll(&mut d, r#"{"state":"succeeded","transcript":""}"#);
        assert!(d.state.login_dialog.is_none());
        assert_eq!(
            last(&d),
            (
                CellKind::CommandResult,
                "Stored the key for House relay · /model to choose a model".into()
            )
        );
    }
}
