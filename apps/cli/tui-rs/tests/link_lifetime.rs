mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::Slot;
use metacodes_tui::view;
use metacodes_tui::view::hyperlink;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn sign_in(d: &mut Driver, state: &str) -> String {
    let url = format!("https://sign-in.invalid/authorize?state={state}");
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
    d.event(Event::Paste("/login metask".into()));
    d.event(key(KeyCode::Enter));
    d.kernel.json.insert(
        Slot::LoginPoll,
        Ok(serde_json::json!({
            "state": "running",
            "transcript": format!("Open this URL:\n{url}\n"),
            "accepts_pasted_address": true,
        })
        .to_string()),
    );
    d.event(Event::Tick);
    url
}

#[test]
fn a_sign_in_address_is_forgotten_once_its_dialog_is_gone() {
    let mut d = Driver::new("", 100, 40, Path::new("/work"));
    let first = sign_in(&mut d, "FIRSTSTATE");
    d.rows();
    assert_eq!(
        view::overlay_link(&d.state).as_deref(),
        Some(first.as_str())
    );
    let marker = hyperlink::scoped_marker(&first);
    d.event(key(KeyCode::Esc));
    assert!(d.state.metask_dialog.is_none());
    d.rows();
    assert_eq!(hyperlink::scoped_len(), 0);
    assert_eq!(hyperlink::url_of(marker), None);
    let second = sign_in(&mut d, "SECONDSTATE");
    d.rows();
    assert_eq!(hyperlink::scoped_len(), 1);
    assert_eq!(
        view::overlay_link(&d.state).as_deref(),
        Some(second.as_str())
    );
    assert_eq!(hyperlink::url_of(marker).as_deref(), Some(second.as_str()));
    d.event(key(KeyCode::Esc));
    d.rows();
    assert_eq!(hyperlink::scoped_len(), 0);
}
