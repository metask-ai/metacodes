mod common;

use std::path::Path;

use common::Driver;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::event::RequestOverridesUnsent;
use metacodes_tui::transcript::CellKind;

fn driver(script: &str) -> Driver {
    Driver::new(script, 80, 24, Path::new("/work/project"))
}

#[test]
fn request_overrides_unsent_decodes_and_renders_warning() {
    let raw = r#"{"request_overrides_unsent":{"fields":["response_format"],"protocol":"anthropic_messages","message":"Not sent on Anthropic Messages: response_format."}}"#;
    assert_eq!(
        CoreEvent::decode(raw).unwrap(),
        CoreEvent::RequestOverridesUnsent(RequestOverridesUnsent {
            fields: vec!["response_format".into()],
            protocol: "anthropic_messages".into(),
            message: "Not sent on Anthropic Messages: response_format.".into(),
        })
    );

    let mut d = driver(&format!("user q\nevent {raw}\nassistant ok\nend\n"));
    d.advance(2);
    let cell = d.state.transcript.cells().last().unwrap();
    assert_eq!(cell.kind, CellKind::Warning);
    assert_eq!(
        cell.text,
        "Not sent on Anthropic Messages: response_format."
    );
}

#[test]
fn request_overrides_unsent_with_empty_message_is_ignored() {
    let raw = r#"{"request_overrides_unsent":{"fields":["temperature"],"protocol":"anthropic_messages","message":""}}"#;
    let mut d = driver(&format!("user q\nevent {raw}\nassistant ok\nend\n"));
    let before = d.state.transcript.cells().len();
    d.advance(2);
    assert_eq!(d.state.transcript.cells().len(), before + 1);
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .all(|c| c.kind != CellKind::Warning)
    );
}

#[test]
fn request_overrides_unsent_sanitizes_control_characters() {
    let raw = serde_json::json!({
        "request_overrides_unsent": {
            "fields": ["temperature"],
            "protocol": "anthropic_messages",
            "message": "Not sent\u{1b}[2J\u{7}."
        }
    });
    let mut d = driver(&format!("user q\nevent {raw}\nassistant ok\nend\n"));
    d.advance(2);
    let cell = d.state.transcript.cells().last().unwrap();
    assert_eq!(cell.kind, CellKind::Warning);
    assert_eq!(cell.text, "Not sent\u{FFFD}[2J\u{FFFD}.");
}
