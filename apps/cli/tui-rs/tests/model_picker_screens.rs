mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use ratatui::Terminal;
use ratatui::backend::TestBackend;

const FOUR: &str = r#"[{"id":"reasoning_effort","label":"Reasoning effort","kind":"enumeration","values":["low","high","max"]}]"#;

fn offer(id: &str, provider: &str, channel: &str, region: &str, name: &str, window: u64) -> String {
    let region = if region.is_empty() {
        "null".to_string()
    } else {
        format!(r#""{region}""#)
    };
    let controls = if provider == "metask" { "[]" } else { FOUR };
    let model = name.to_ascii_lowercase().replace(' ', "-");
    format!(
        r#"{{"offer_id":"{id}","offer_revision":1,"provider":"{provider}","channel":"{channel}","model":"{model}","display_name":"{name}","protocol":"openai_chat","region":{region},"limits":{{"context_window":{window}}},"controls":{controls}}}"#
    )
}

fn catalog() -> String {
    let offers = [
        offer("m1", "metask", "default", "", "Claude Opus 4.6", 200_000),
        offer("m2", "metask", "default", "", "Claude Opus 4.5", 200_000),
        offer("m3", "metask", "default", "", "Claude Sonnet 4.6", 200_000),
        offer("m4", "metask", "default", "", "Claude Sonnet 4", 200_000),
        offer("m5", "metask", "default", "", "Claude Haiku 4.5", 200_000),
        offer("m6", "metask", "default", "", "Claude Haiku 3.5", 200_000),
        offer(
            "d1",
            "deepseek",
            "default",
            "",
            "DeepSeek V4 Pro",
            1_048_576,
        ),
        offer(
            "d2",
            "deepseek",
            "anthropic",
            "",
            "DeepSeek V4 Pro",
            1_048_576,
        ),
        offer(
            "d3",
            "deepseek",
            "default",
            "",
            "DeepSeek V4.1 Flash",
            1_048_576,
        ),
        offer("k1", "kimi-code", "cn", "cn", "Kimi K3.1 Pro", 262_144),
        offer(
            "k2",
            "kimi-code",
            "global",
            "global",
            "Kimi K3.1 Pro",
            262_144,
        ),
        offer(
            "k3",
            "kimi-code",
            "global",
            "global",
            "Kimi K3.1 Pro Highspeed",
            1_048_576,
        ),
        offer("k4", "kimi-code", "global", "global", "Kimi K3", 262_144),
        offer(
            "k5",
            "kimi-code",
            "global",
            "global",
            "Kimi K3 256K",
            262_144,
        ),
    ];
    format!(r#"{{"offers":[{}]}}"#, offers.join(","))
}

fn screen(d: &Driver) -> String {
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| metacodes_tui::view::render(&d.state, f))
        .unwrap();
    format!("{}", term.backend())
}

fn opened(script: &str, w: u16, h: u16) -> Driver {
    let mut d = Driver::new(script, w, h, Path::new("/work/project"));
    d.kernel.offers = Some(catalog());
    d.kernel.offer_in_use = Some("m4".into());
    d.state.offer_in_use = Some("m4".into());
    d
}

fn ctrl_o(d: &mut Driver) {
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('o'),
        KeyModifiers::CONTROL,
    )));
}

#[test]
fn picker_80x24() {
    let mut d = opened("", 80, 24);
    ctrl_o(&mut d);
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn picker_120x40() {
    let mut d = opened("", 120, 40);
    ctrl_o(&mut d);
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn picker_filtered_k3_80x24() {
    let mut d = opened("", 80, 24);
    ctrl_o(&mut d);
    d.event(Event::Paste("k3".into()));
    insta::assert_snapshot!(screen(&d));
}

#[test]
fn picker_during_a_reply_80x24() {
    let mut d = opened("user go\nassistant working\nend\n", 80, 24);
    d.state.start_generating();
    ctrl_o(&mut d);
    insta::assert_snapshot!(screen(&d));
}
