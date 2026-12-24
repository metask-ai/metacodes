mod common;

use std::path::Path;

use common::Driver;
use metacodes_tui::app::share_text::NO_RESULT;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;

fn message(role: &str, block: SavedBlock) -> SavedMessage {
    SavedMessage {
        role: role.into(),
        origin: "participant".into(),
        blocks: vec![block],
        ..Default::default()
    }
}

fn called(id: &str) -> SavedMessage {
    message(
        "assistant",
        SavedBlock {
            kind: "tool_use".into(),
            id: id.into(),
            name: "Bash".into(),
            input: r#"{"command":"sleep 60"}"#.into(),
            ..Default::default()
        },
    )
}

fn returned(id: &str) -> SavedMessage {
    message(
        "user",
        SavedBlock {
            kind: "tool_result".into(),
            tool_use_id: id.into(),
            content: r#"{"stdout":"done","stderr":"","exit_code":0}"#.into(),
            ..Default::default()
        },
    )
}

#[test]
fn a_replayed_call_without_a_result_is_shown_and_takes_the_result_later() {
    let mut d = Driver::new("", 80, 24, Path::new("/work/project"));
    metacodes_tui::app::replay(&mut d.state, &[called("a"), returned("a"), called("b")]);
    let screen = d.rows().join("\n");
    assert_eq!(screen.matches(NO_RESULT).count(), 1, "{screen}");
    assert!(screen.contains("sleep 60"), "{screen}");
    assert!(d.state.live_cards.is_empty());
    metacodes_tui::app::replay_after(&mut d.state, &[called("b"), returned("b")], 1);
    let screen = d.rows().join("\n");
    assert!(!screen.contains(NO_RESULT), "{screen}");
    assert_eq!(screen.matches("Ran 1 shell command").count(), 2, "{screen}");
}
