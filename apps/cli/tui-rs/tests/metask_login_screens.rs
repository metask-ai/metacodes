mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::metask::Stage;
use metacodes_tui::kernel::Slot;
use metacodes_tui::view;
use metacodes_tui::view::theme::Look;
use ratatui::Terminal;
use ratatui::backend::TestBackend;
use serde_json::json;
use unicode_width::UnicodeWidthStr;

fn five_class_poll() -> String {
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
    json!({
        "state": "awaiting_completion",
        "transcript": "",
        "account": "dev@example.com",
        "models": [
            {"id": "hy4-flash", "max_input_tokens": 200_000, "max_output_tokens": 8192, "efforts": ["none", "low", "high"], "effort_vocabulary": "neutral"},
            {"id": "glm-5.3-flash", "max_input_tokens": 200_000, "max_output_tokens": 8192, "efforts": ["low", "high", "max"], "effort_vocabulary": "neutral"},
            {"id": "mimo-v2.6-pro", "max_input_tokens": 262_144, "max_output_tokens": 8192, "efforts": ["none", "medium"], "effort_vocabulary": "on_off"},
            {"id": "mimo-v2.6-flash", "max_input_tokens": 262_144, "max_output_tokens": 8192, "efforts": [], "effort_vocabulary": "neutral"},
            {"id": "gemini-3.8-flash", "max_input_tokens": 1_000_000, "max_output_tokens": 8192, "efforts": [], "effort_vocabulary": "neutral"}
        ],
        "models_json": gateway,
    })
    .to_string()
}

fn open_choice(w: u16, h: u16, poll_json: String) -> Driver {
    let mut d = Driver::new("", w, h, Path::new("/work/project"));
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[{"id":"metask","label":"Metask","aliases":[],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["device_code"]}]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
    d.event(Event::Paste("/login metask".into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    d.kernel.json.insert(Slot::LoginPoll, Ok(poll_json));
    d.event(Event::Tick);
    assert_eq!(
        d.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );
    d
}

fn screen_and_cursor(d: &Driver) -> (String, (u16, u16)) {
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| view::render(&d.state, f)).unwrap();
    let pos = term.get_cursor_position().unwrap();
    (format!("{}", term.backend()), (pos.x, pos.y))
}

fn screen(d: &Driver) -> String {
    screen_and_cursor(d).0
}

fn assert_screen_width(rendered: &str, expected_cols: usize) {
    for line in rendered.lines() {
        let inner = line
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix('"'))
            .unwrap_or(line);
        assert_eq!(
            inner.width(),
            expected_cols,
            "screen row width mismatch: {line:?}"
        );
    }
}

fn render_metask_box(d: &Driver, cols: u16, look: Look) -> String {
    let dialog = d.state.metask_dialog.as_ref().expect("metask dialog");
    let lines = view::metask::lines_for(dialog, cols, look.unicode());
    let height = lines.len().max(1) as u16;
    let mut term = Terminal::new(TestBackend::new(cols, height)).unwrap();
    term.draw(|f| {
        let area = f.area();
        let buf = f.buffer_mut();
        for (row, line) in lines.iter().enumerate() {
            buf.set_line(0, row as u16, line, cols);
        }
        view::theme::apply(buf, area, look);
    })
    .unwrap();
    let buf = term.backend().buffer();
    let mut out = Vec::with_capacity(height as usize);
    for y in 0..height {
        let mut row = String::new();
        let mut x = 0u16;
        while x < cols {
            let sym = buf[(x, y)].symbol();
            row.push_str(sym);
            let step = sym.width().max(1) as u16;
            x = x.saturating_add(step);
        }
        out.push(row);
    }
    out.join("\n")
}

#[test]
fn login_choice_80x24() {
    let d = open_choice(80, 24, five_class_poll());
    let rendered = screen(&d);
    assert_screen_width(&rendered, 80);
    assert!(rendered.contains("Sign in to Metask"));
    assert!(!rendered.contains("apply to"));
    assert!(!rendered.contains("tab scope"));
    insta::assert_snapshot!(rendered);
}

#[test]
fn login_choice_120x40() {
    let d = open_choice(120, 40, five_class_poll());
    let rendered = screen(&d);
    assert_screen_width(&rendered, 120);
    assert!(rendered.contains("Sign in to Metask"));
    assert!(!rendered.contains("apply to"));
    assert!(!rendered.contains("tab scope"));
    insta::assert_snapshot!(rendered);
}

#[test]
fn login_choice_filtered_mimo_80x24() {
    let mut d = open_choice(80, 24, five_class_poll());
    d.event(Event::Paste("mimo".into()));
    let rendered = screen(&d);
    assert_screen_width(&rendered, 80);
    assert!(rendered.contains("Search: mimo"));
    assert!(rendered.contains("2 matches"));
    assert!(rendered.contains("Thinking"));
    assert!(rendered.contains("[off]"));
    assert!(rendered.contains("esc clear"));
    assert!(!rendered.contains("tab scope"));
    insta::assert_snapshot!(rendered);
}

#[test]
fn login_choice_no_match_and_tab_ignored() {
    let mut d = open_choice(80, 24, five_class_poll());
    let before = screen(&d);
    d.event(Event::Key(KeyEvent::new(KeyCode::Tab, KeyModifiers::NONE)));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::BackTab,
        KeyModifiers::SHIFT,
    )));
    assert_eq!(screen(&d), before);

    d.event(Event::Paste("no-such-model".into()));
    let rendered = screen(&d);
    assert_screen_width(&rendered, 80);
    assert!(rendered.contains("0 matches"));
    assert!(rendered.contains("no model matches the filter"));
    assert!(rendered.contains("esc clear"));
    assert!(!rendered.contains("ctrl+r"));
    assert!(!rendered.contains("tab scope"));
}

#[test]
fn login_choice_monochrome_nocolor_cjk_and_narrow_widths() {
    let poll = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "models": [
            {"id": "hy4-flash", "max_input_tokens": 200_000, "max_output_tokens": 8192, "efforts": ["none", "low", "high"], "effort_vocabulary": "neutral"},
            {"id": "通义千问-qwen-3.5-max", "max_input_tokens": 1_000_000, "max_output_tokens": 8192, "efforts": ["low", "high"], "effort_vocabulary": "neutral"}
        ],
        "models_json": json!({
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
                    "id": "通义千问-qwen-3.5-max",
                    "max_input_tokens": 1_000_000,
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
                }
            ]
        }).to_string(),
    })
    .to_string();

    let d = open_choice(80, 24, poll);
    let assert_width = |name: &str, rendered: &str, cols: usize| {
        for line in rendered.lines() {
            assert_eq!(line.width(), cols, "{name} width mismatch: {line:?}");
            assert!(
                line.trim_end().width() < cols,
                "{name} overflowed cols-1: {line:?}"
            );
        }
    };

    for cols in [32u16, 40, 48, 60, 79, 80, 120] {
        for look in [Look::Dark, Look::NoColor, Look::Monochrome] {
            let rendered = render_metask_box(&d, cols, look);
            assert_width(&format!("login-{cols}-{look:?}"), &rendered, cols as usize);
            assert!(!rendered.contains("apply to"), "{rendered}");
            assert!(!rendered.contains("tab scope"), "{rendered}");
            if look == Look::Monochrome {
                for ch in rendered.chars() {
                    if !ch.is_ascii() {
                        assert!(
                            "通义千问".contains(ch),
                            "monochrome {cols} leaked non-ASCII UI glyph {ch:?}:\n{rendered}"
                        );
                    }
                }
            }
        }
    }

    let mono_80 = render_metask_box(&d, 80, Look::Monochrome);
    assert!(mono_80.contains("Sign in to Metask"), "{mono_80}");
    assert!(mono_80.contains("Search: Type to filter..."), "{mono_80}");
    assert!(mono_80.contains("Effort    <"), "{mono_80}");
    assert!(
        mono_80.contains("^/v navigate | </> effort | enter select | esc cancel"),
        "{mono_80}"
    );
}

#[test]
fn login_choice_hardware_cursor_tracks_search_box() {
    let mut d = Driver::new("", 80, 24, Path::new("/work/project"));
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[{"id":"metask","label":"Metask","aliases":[],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["device_code"]}]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
    d.event(Event::Paste("/login metask".into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::SigningIn)
    );
    assert_eq!(view::overlay_cursor(&d.state, 80), None);

    d.kernel.json.insert(Slot::LoginPoll, Ok(five_class_poll()));
    d.event(Event::Tick);
    assert_eq!(
        d.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );

    let dialog_area = view::layout(&d.state).dialog;
    let (_, cursor_empty) = screen_and_cursor(&d);
    assert_eq!(cursor_empty, (10, dialog_area.y + 1));

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('h'),
        KeyModifiers::NONE,
    )));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('y'),
        KeyModifiers::NONE,
    )));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('4'),
        KeyModifiers::NONE,
    )));
    let dialog_area = view::layout(&d.state).dialog;
    let (rendered, cursor_filtered) = screen_and_cursor(&d);
    assert_screen_width(&rendered, 80);
    assert_eq!(cursor_filtered, (13, dialog_area.y + 1));

    d.event(Event::Key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE)));
    d.event(Event::Paste("通义".into()));
    let dialog_area = view::layout(&d.state).dialog;
    let (_, cursor_cjk) = screen_and_cursor(&d);
    assert_eq!(cursor_cjk, (14, dialog_area.y + 1));

    d.state.theme.look = Look::Monochrome;
    let dialog_area = view::layout(&d.state).dialog;
    let (_, cursor_mono) = screen_and_cursor(&d);
    assert_eq!(cursor_mono, (14, dialog_area.y + 1));
}
