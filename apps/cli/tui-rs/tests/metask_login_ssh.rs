mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::metask::Stage;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Slot;

const PROVIDERS: &str = r#""providers":[
{"id":"metask","label":"Metask","aliases":["anthropic"],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["browser","device_code"]}]"#;

const FORWARD: &str =
    "Over SSH? Forward the port first: ssh -L 1455:127.0.0.1:1455 <you>@<this machine>";

fn driver() -> Driver {
    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(format!(r#"{{"metask":{{"session":null}},{PROVIDERS}}}"#)),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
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

fn stage(d: &Driver) -> Option<Stage> {
    d.state.metask_dialog.as_ref().map(|m| m.stage)
}

fn begun(d: &Driver) -> Vec<serde_json::Value> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(Slot::LoginBegin, request) => serde_json::from_str(request).ok(),
            _ => None,
        })
        .collect()
}

fn poll_forward(d: &mut Driver) {
    d.kernel.json.insert(
        Slot::LoginPoll,
        Ok(serde_json::json!({
            "state": "running",
            "transcript": format!("{FORWARD}\nWaiting for the browser…\n"),
            "accepts_pasted_address": true,
            "paste_refusal": null,
        })
        .to_string()),
    );
    d.event(Event::Tick);
}

#[test]
fn over_ssh_login_asks_which_way_takes_the_code_first_and_names_the_forward_for_the_browser() {
    unsafe {
        std::env::set_var("SSH_CONNECTION", "192.0.2.1 50000 192.0.2.2 22");
    }

    let mut d = driver();
    send(&mut d, "/login");
    assert_eq!(stage(&d), Some(Stage::ChooseWay));
    let rows = d.rows().join("\n");
    assert!(
        rows.contains("Sign in with a code on another device (SSH, no browser here)"),
        "{rows}"
    );
    assert!(
        begun(&d).is_empty(),
        "nothing starts before a way is chosen"
    );
    key(&mut d, KeyCode::Enter);
    assert_eq!(stage(&d), Some(Stage::SigningIn));
    let begin = begun(&d);
    assert_eq!(begin.len(), 1, "{begin:?}");
    assert_eq!(begin[0]["method"], "device_code");

    let mut d = driver();
    send(&mut d, "/login");
    assert_eq!(stage(&d), Some(Stage::ChooseWay));
    key(&mut d, KeyCode::Char('1'));
    let begin = begun(&d);
    assert_eq!(begin.len(), 1, "{begin:?}");
    assert_eq!(begin[0]["method"], "browser");
    assert_eq!(begin[0]["open_browser"], true);
    poll_forward(&mut d);
    let rows = d.rows().join("\n");
    assert!(rows.contains("ssh -L 1455:127.0.0.1:1455"), "{rows}");

    let mut d = driver();
    send(&mut d, "/login --no-browser");
    assert_eq!(
        stage(&d),
        Some(Stage::SigningIn),
        "--no-browser asks no way"
    );
    let begin = begun(&d);
    assert_eq!(begin.len(), 1, "{begin:?}");
    assert_eq!(begin[0]["method"], "browser");
    assert_eq!(begin[0]["open_browser"], false);
    poll_forward(&mut d);
    let rows = d.rows().join("\n");
    assert!(rows.contains("ssh -L 1455:127.0.0.1:1455"), "{rows}");
}
