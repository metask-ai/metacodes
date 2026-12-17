mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::mcp::MCP_POLL;
use metacodes_tui::app::model_picker::Commit;
use metacodes_tui::app::model_picker::Control;
use metacodes_tui::app::model_picker::Offer;
use metacodes_tui::app::model_picker::Scope;
use metacodes_tui::app::reports;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CompactOutcome;
use metacodes_tui::kernel::CompactReport;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::event::AutoCompact;
use metacodes_tui::kernel::event::ContextWarning;
use metacodes_tui::kernel::event::CoreEvent;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::kernel::event::Usage;
use metacodes_tui::view;
use metacodes_tui::view::color::ColorCapability;
use metacodes_tui::view::theme::Look;
use metacodes_tui::view::theme::Theme;
use metacodes_tui::view::theme::Variant;
use ratatui::Terminal;
use ratatui::backend::TestBackend;
use ratatui::buffer::Buffer;
use ratatui::style::Color;
use ratatui::style::Modifier;
use unicode_width::UnicodeWidthStr;

fn make_offer(id: &str, model: &str, display_name: &str, context_window: Option<u64>) -> Offer {
    Offer {
        offer_id: id.into(),
        revision: 1,
        provider: "metask".into(),
        channel: "cn".into(),
        model: model.into(),
        display_name: display_name.into(),
        canonical: None,
        protocol: "openai_chat".into(),
        region: None,
        plan: None,
        context_window,
        price: None,
        controls: Vec::new(),
        is_default: false,
        start_candidate: None,
    }
}

fn saved_msg(index: usize, role: &str, text: &str) -> SavedMessage {
    SavedMessage {
        index,
        role: role.into(),
        origin: "participant".into(),
        blocks: vec![SavedBlock {
            kind: "text".into(),
            text: text.into(),
            ..Default::default()
        }],
    }
}

fn offers_json(offers: &[(&str, &str, &str, Option<u64>)]) -> String {
    let items: Vec<serde_json::Value> = offers
        .iter()
        .map(|(id, model, name, window)| {
            let mut obj = serde_json::json!({
                "offer_id": id,
                "offer_revision": 1,
                "provider": "metask",
                "channel": "cn",
                "model": model,
                "display_name": name,
                "protocol": "openai_chat",
                "controls": [],
            });
            if let Some(w) = window {
                obj["limits"] = serde_json::json!({ "context_window": w });
            }
            obj
        })
        .collect();
    serde_json::json!({ "offers": items }).to_string()
}

fn render_buffer(d: &Driver) -> Buffer {
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| view::render(&d.state, f)).unwrap();
    term.backend().buffer().clone()
}

fn buffer_row(buf: &Buffer, y: u16) -> String {
    let mut out = String::new();
    let mut col = buf.area.left();
    while col < buf.area.right() {
        let sym = buf[(col, y)].symbol();
        out.push_str(sym);
        col += sym.width().max(1) as u16;
    }
    out
}

fn footer_row(d: &Driver) -> (String, Buffer, u16) {
    let buf = render_buffer(d);
    let y = view::layout(&d.state).status.y;
    (buffer_row(&buf, y), buf, y)
}

fn assert_uniform_rows(buf: &Buffer, cols: u16) {
    for y in buf.area.top()..buf.area.bottom() {
        let row = buffer_row(buf, y);
        assert_eq!(
            row.width(),
            cols as usize,
            "row {y} width mismatch at {cols} cols: {row:?}"
        );
    }
}

fn theme_for(look: Look) -> Theme {
    match look {
        Look::Dark => Theme::new(Variant::Dark, ColorCapability::Truecolor),
        Look::Light => Theme::new(Variant::Light, ColorCapability::Truecolor),
        Look::Monochrome => Theme::new(Variant::Monochrome, ColorCapability::Truecolor),
        Look::NoColor => Theme::new(Variant::Dark, ColorCapability::None),
    }
}

fn configured_driver(
    width: u16,
    offer: Option<Offer>,
    model: &str,
    effort: Option<&str>,
    tokens: u64,
    look: Look,
) -> Driver {
    let mut d = Driver::new("", width, 24, Path::new("/work/project"));
    d.state.current_offer = offer;
    d.state.info.model = model.into();
    d.state.effort = effort.map(str::to_string);
    d.state.context_tokens = tokens;
    d.state.theme = theme_for(look);
    d
}

fn hy4_offer() -> Offer {
    make_offer("hy4", "hy4-flash", "HY-4 Flash", Some(200_000))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

#[test]
fn render_matrix_across_widths_and_themes() {
    let widths = [120u16, 100, 80, 60, 50, 32];
    let looks = [Look::Dark, Look::Monochrome, Look::NoColor];

    for &look in &looks {
        for &w in &widths {
            let idle = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                45_000,
                look,
            );
            let mut replying = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                45_000,
                look,
            );
            replying.state.start_generating();

            let mut mode_badge = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                45_000,
                look,
            );
            mode_badge.state.info.permission_mode = "auto".into();

            let mut mcp_notice = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                45_000,
                look,
            );
            mcp_notice.kernel.json.insert(
                Slot::McpDescribe,
                Ok(r#"{"configured":{"total":2,"settled":2,"failed":2,"needs_auth":0}}"#.into()),
            );
            mcp_notice.event(Event::Tick);

            let mut exit_hint = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                45_000,
                look,
            );
            exit_hint.event(Event::Key(KeyEvent::new(
                KeyCode::Char('c'),
                KeyModifiers::CONTROL,
            )));

            let long_model = configured_driver(
                w,
                Some(make_offer(
                    "long",
                    "long-model",
                    "Super Long Custom Model Name",
                    Some(200_000),
                )),
                "long-model",
                Some("high"),
                45_000,
                look,
            );

            let cjk_model = configured_driver(
                w,
                Some(make_offer(
                    "qwen",
                    "qwen-3.5-max",
                    "通义千问 Qwen 3.5 Max",
                    Some(1_000_000),
                )),
                "qwen-3.5-max",
                Some("high"),
                120_000,
                look,
            );

            let warn75 = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                150_000,
                look,
            );
            let danger92 = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                184_000,
                look,
            );
            let unknown_window = configured_driver(w, None, "my-local-model", None, 45_000, look);
            let no_effort = configured_driver(
                w,
                Some(make_offer(
                    "gem",
                    "gemini-3.8-flash",
                    "Gemini 3.8 Flash",
                    Some(1_000_000),
                )),
                "gemini-3.8-flash",
                None,
                31_000,
                look,
            );
            let effort_off = configured_driver(
                w,
                Some(make_offer(
                    "mimo",
                    "mimo-v2.6-pro",
                    "MiMo V2.6 Pro",
                    Some(262_144),
                )),
                "mimo-v2.6-pro",
                Some("none"),
                13_108,
                look,
            );
            let post_compact = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                16_000,
                look,
            );
            let mut with_draft = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                45_000,
                look,
            );
            with_draft.event(Event::Paste("hello".into()));

            let mut unbound = configured_driver(w, None, "", None, 0, look);
            unbound.state.set_unbound(Some("not set up".into()));

            let cases = [
                ("idle", &idle),
                ("replying", &replying),
                ("mode_badge", &mode_badge),
                ("mcp_notice", &mcp_notice),
                ("exit_hint", &exit_hint),
                ("long_model", &long_model),
                ("cjk_model", &cjk_model),
                ("warn75", &warn75),
                ("danger92", &danger92),
                ("unknown_window", &unknown_window),
                ("no_effort", &no_effort),
                ("effort_off", &effort_off),
                ("post_compact", &post_compact),
                ("with_draft", &with_draft),
                ("unbound", &unbound),
            ];

            for (name, d) in cases {
                let raw_line = view::footer_line(&d.state).to_string();
                assert!(
                    raw_line.width() < w as usize,
                    "{name} at {w} ({look:?}) exceeded room: {raw_line:?}"
                );
                let (row, buf, y) = footer_row(d);
                assert_uniform_rows(&buf, w);
                if matches!(look, Look::Monochrome | Look::NoColor) {
                    for x in 0..w {
                        let cell = &buf[(x, y)];
                        assert_eq!(cell.fg, Color::Reset, "{name} {w} {look:?} col {x}");
                        assert_eq!(cell.bg, Color::Reset, "{name} {w} {look:?} col {x}");
                        assert!(
                            !cell.modifier.contains(Modifier::DIM),
                            "{name} {w} {look:?} col {x}"
                        );
                    }
                }
                if look == Look::Monochrome {
                    assert!(
                        !row.contains('·') && !row.contains('…'),
                        "{name} {w} Monochrome kept unicode: {row:?}"
                    );
                }
            }

            let (exit_row, _, _) = footer_row(&exit_hint);
            assert!(
                !exit_row.contains("HY-4") && !exit_row.contains("22%"),
                "exit hint must hide right group at {w} ({look:?}): {exit_row:?}"
            );

            let (unbound_row, _, _) = footer_row(&unbound);
            assert_eq!(
                unbound_row.trim_end(),
                " ? for shortcuts",
                "unbound must hide right group at {w} ({look:?})"
            );

            let (draft_row, _, _) = footer_row(&with_draft);
            assert!(
                draft_row.starts_with(' '),
                "draft row must keep 1-cell left margin at {w} ({look:?}): {draft_row:?}"
            );
            assert!(
                draft_row.ends_with(' '),
                "draft row must pad to room = width - 1 at {w} ({look:?}): {draft_row:?}"
            );
        }
    }

    let idle_80 = configured_driver(
        80,
        Some(hy4_offer()),
        "hy4-flash",
        Some("high"),
        45_000,
        Look::Dark,
    );
    let line_idle = view::footer_line(&idle_80.state);
    assert_eq!(line_idle.to_string().width(), 79);
    assert!(line_idle.to_string().starts_with(" ? for shortcuts  "));
    assert!(
        line_idle
            .to_string()
            .ends_with("HY-4 Flash · high · 22% (45K/200K)"),
        "{:?}",
        line_idle.to_string()
    );
    assert_eq!(line_idle.spans.last().unwrap().style, view::theme::dim());

    let idle_80_mono = configured_driver(
        80,
        Some(hy4_offer()),
        "hy4-flash",
        Some("high"),
        45_000,
        Look::Monochrome,
    );
    let (mono_row, _, _) = footer_row(&idle_80_mono);
    assert!(
        mono_row
            .trim_end()
            .ends_with("HY-4 Flash | high | 22% (45K/200K)"),
        "{mono_row:?}"
    );

    let idle_80_nocolor = configured_driver(
        80,
        Some(hy4_offer()),
        "hy4-flash",
        Some("high"),
        45_000,
        Look::NoColor,
    );
    let (nocolor_row, _, _) = footer_row(&idle_80_nocolor);
    assert!(
        nocolor_row
            .trim_end()
            .ends_with("HY-4 Flash · high · 22% (45K/200K)"),
        "{nocolor_row:?}"
    );

    let warn_80 = configured_driver(
        80,
        Some(hy4_offer()),
        "hy4-flash",
        Some("high"),
        150_000,
        Look::Dark,
    );
    let line_warn = view::footer_line(&warn_80.state);
    assert!(
        line_warn
            .to_string()
            .ends_with("HY-4 Flash · high · 75% (150K/200K)")
    );
    assert_eq!(line_warn.spans.last().unwrap().style, view::theme::warn());

    let danger_80 = configured_driver(
        80,
        Some(hy4_offer()),
        "hy4-flash",
        Some("high"),
        184_000,
        Look::Dark,
    );
    let line_danger = view::footer_line(&danger_80.state);
    assert!(
        line_danger
            .to_string()
            .ends_with("HY-4 Flash · high · 92% (184K/200K) · /compact")
    );
    assert_eq!(
        line_danger.spans.last().unwrap().style,
        view::theme::danger()
    );

    let unknown_80 = configured_driver(80, None, "my-local-model", None, 45_000, Look::Dark);
    let line_unknown = view::footer_line(&unknown_80.state);
    assert!(line_unknown.to_string().ends_with("my-local-model · 45K"));
    assert_eq!(line_unknown.spans.last().unwrap().style, view::theme::dim());

    let no_effort_80 = configured_driver(
        80,
        Some(make_offer(
            "gem",
            "gemini-3.8-flash",
            "Gemini 3.8 Flash",
            Some(1_000_000),
        )),
        "gemini-3.8-flash",
        None,
        31_000,
        Look::Dark,
    );
    assert!(
        view::footer_line(&no_effort_80.state)
            .to_string()
            .ends_with("Gemini 3.8 Flash · 3% (31K/1M)")
    );

    let off_80 = configured_driver(
        80,
        Some(make_offer(
            "mimo",
            "mimo-v2.6-pro",
            "MiMo V2.6 Pro",
            Some(262_144),
        )),
        "mimo-v2.6-pro",
        Some("none"),
        13_108,
        Look::Dark,
    );
    assert!(
        view::footer_line(&off_80.state)
            .to_string()
            .ends_with("MiMo V2.6 Pro · off · 5% (13K/262K)")
    );

    let cjk_80 = configured_driver(
        80,
        Some(make_offer(
            "qwen",
            "qwen-3.5-max",
            "通义千问 Qwen 3.5 Max",
            Some(1_000_000),
        )),
        "qwen-3.5-max",
        Some("high"),
        120_000,
        Look::Dark,
    );
    let cjk_line = view::footer_line(&cjk_80.state).to_string();
    assert_eq!(cjk_line.width(), 79);
    assert!(cjk_line.ends_with("通义千问 Qwen 3.5 Max · high · 12% (120K/1M)"));
}

#[test]
fn shrink_stages_and_compact_hint_order() {
    let long_offer = make_offer(
        "long",
        "very-long-model",
        "Super Long Custom Model Name",
        Some(200_000),
    );
    let at = |width: u16, tokens: u64, look: Look| -> String {
        let d = configured_driver(
            width,
            Some(long_offer.clone()),
            "very-long-model",
            Some("high"),
            tokens,
            look,
        );
        footer_row(&d).0.trim_end().to_string()
    };

    assert!(
        at(80, 45_000, Look::Dark)
            .ends_with("Super Long Custom Model Name · high · 22% (45K/200K)")
    );
    assert!(at(68, 45_000, Look::Dark).ends_with("Super Long Custom Model Name · high · 22%"));
    assert!(at(56, 45_000, Look::Dark).ends_with("Super Long Custom Model Name · 22%"));
    assert!(at(42, 45_000, Look::Dark).ends_with("Super Long C… · 22%"));
    assert!(at(42, 45_000, Look::Monochrome).ends_with("Super Long C... | 22%"));
    assert!(at(30, 45_000, Look::Dark).ends_with("  22%"));
    assert_eq!(at(20, 45_000, Look::Dark), " ? for shortcuts");

    let cjk_offer = make_offer(
        "qwen",
        "qwen-3.5-max",
        "通义千问 Qwen 3.5 Max",
        Some(1_000_000),
    );
    let cjk_stage4 = configured_driver(
        40,
        Some(cjk_offer),
        "qwen-3.5-max",
        Some("high"),
        120_000,
        Look::Dark,
    );
    assert!(
        view::footer_line(&cjk_stage4.state)
            .to_string()
            .ends_with("通义千问 Qwe… · 12%"),
        "{:?}",
        view::footer_line(&cjk_stage4.state).to_string()
    );

    let d92 = |width: u16, auto_mode: bool| -> String {
        let mut d = configured_driver(
            width,
            Some(hy4_offer()),
            "hy4-flash",
            Some("high"),
            184_000,
            Look::Dark,
        );
        if auto_mode {
            d.state.info.permission_mode = "auto".into();
        }
        view::footer_line(&d.state).to_string()
    };
    assert!(d92(80, false).ends_with("HY-4 Flash · high · 92% (184K/200K) · /compact"));
    assert!(d92(60, false).ends_with("HY-4 Flash · high · 92% · /compact"));
    assert!(d92(50, false).ends_with("HY-4 Flash · 92% · /compact"));
    assert!(d92(40, false).ends_with("92% · /compact"));
    assert!(d92(32, false).ends_with("  92%"));
    assert_eq!(d92(21, false), " ? for shortcuts");
    assert!(d92(45, true).ends_with("  92%"));
    assert!(d92(27, true).starts_with(" ⏵⏵ auto on  "));
    assert!(d92(27, true).ends_with("  92%"));
    assert!(!d92(15, true).contains("92%"));
}

#[test]
fn compact_token_formatting_in_footer() {
    let cases = [
        (0u64, "0"),
        (999, "999"),
        (1_000, "1K"),
        (1_500, "1.5K"),
        (4_326, "4.3K"),
        (9_950, "10K"),
        (10_000, "10K"),
        (13_499, "13K"),
        (13_500, "14K"),
        (45_000, "45K"),
        (200_000, "200K"),
        (262_144, "262K"),
        (999_500, "1M"),
        (1_000_000, "1M"),
        (1_500_000, "1.5M"),
    ];
    for (tokens, expected) in cases {
        let d = configured_driver(80, None, "local", None, tokens, Look::Dark);
        let line = view::footer_line(&d.state).to_string();
        assert!(
            line.ends_with(&format!("local · {expected}")),
            "tokens={tokens}: expected {expected:?}, got {line:?}"
        );
    }
}

#[test]
fn refresh_triggers_update_cached_context() {
    let mut d = Driver::new(
        "user q\nassistant a\nend\nassistant after\nend\n",
        100,
        24,
        Path::new("/work/project"),
    );
    d.state.current_offer = Some(hy4_offer());
    d.state.info.model = "hy4-flash".into();
    d.state.effort = Some("high".into());

    d.event(Event::Kernel(KernelMsg::Event(CoreEvent::Usage(Usage {
        input_tokens: 40_000,
        output_tokens: 2_000,
        cache_creation_input_tokens: 1_000,
        cache_read_input_tokens: 2_000,
    }))));
    assert_eq!(d.state.context_tokens, 45_000);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("HY-4 Flash · high · 22% (45K/200K)")
    );

    d.event(Event::Kernel(KernelMsg::Event(CoreEvent::ContextWarning(
        ContextWarning {
            current_tokens: 184_000,
            warning_threshold: 140_000,
            auto_compact_threshold: 170_000,
            blocking_limit: 195_000,
        },
    ))));
    assert_eq!(d.state.context_tokens, 184_000);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("HY-4 Flash · high · 92% (184K/200K) · /compact")
    );
    assert_eq!(
        view::footer_line(&d.state).spans.last().unwrap().style,
        view::theme::danger()
    );

    d.kernel.compact_report = Some(CompactReport {
        outcome: CompactOutcome::Compacted,
        before_tokens: 184_000,
        after_tokens: 16_000,
        messages: 12,
        window_tokens: 200_000,
        threshold: 100_000,
    });
    send(&mut d, "/compact");
    assert_eq!(d.state.context_tokens, 16_000);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("HY-4 Flash · high · 8% (16K/200K)")
    );
    assert_eq!(
        view::footer_line(&d.state).spans.last().unwrap().style,
        view::theme::dim()
    );

    d.kernel.calls.clear();
    d.advance(2);
    assert!(d.state.is_generating());
    d.event(Event::Kernel(KernelMsg::Event(CoreEvent::AutoCompact(
        AutoCompact {
            dropped: 8,
            kept: 4,
            cause: "threshold".into(),
        },
    ))));
    let mid_run_describes = d
        .kernel
        .calls
        .iter()
        .filter(|c| matches!(c, Call::Json(Slot::Describe, _)))
        .count();
    assert_eq!(mid_run_describes, 0);

    d.event(Event::Kernel(KernelMsg::Event(CoreEvent::Usage(Usage {
        input_tokens: 24_000,
        output_tokens: 0,
        cache_creation_input_tokens: 0,
        cache_read_input_tokens: 0,
    }))));
    assert_eq!(d.state.context_tokens, 24_000);

    d.kernel.json.insert(
        Slot::Describe,
        Ok(
            r#"{"model":"hy4-flash","context":{"estimated_tokens":28000,"window_tokens":200000}}"#
                .into(),
        ),
    );
    d.advance(1);
    assert!(!d.state.is_generating());
    assert_eq!(d.state.context_tokens, 28_000);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("HY-4 Flash · high · 14% (28K/200K)")
    );

    send(&mut d, "/clear");
    assert_eq!(d.state.context_tokens, 0);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("HY-4 Flash · high · 0% (0/200K)")
    );

    let saved = vec![
        saved_msg(0, "user", "earlier"),
        saved_msg(1, "assistant", "reply"),
        saved_msg(2, "user", "second"),
    ];
    d.kernel.sessions_json = Some(
        r#"{"sessions":[{"session_id":"sess-1","title":"old","model":"hy4-flash","message_count":3}]}"#
            .into(),
    );
    d.kernel.saved_sessions.insert("sess-1".into(), saved);
    d.kernel.json.insert(
        Slot::Describe,
        Ok(
            r#"{"model":"hy4-flash","context":{"estimated_tokens":64000,"window_tokens":200000}}"#
                .into(),
        ),
    );
    send(&mut d, "/resume 1");
    assert_eq!(d.state.context_tokens, 64_000);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("HY-4 Flash · high · 32% (64K/200K)")
    );

    d.kernel.json.insert(
        Slot::Describe,
        Ok(
            r#"{"model":"hy4-flash","context":{"estimated_tokens":12000,"window_tokens":200000}}"#
                .into(),
        ),
    );
    send(&mut d, "/edit 3 revised");
    assert!(d.state.is_generating());
    assert_eq!(d.state.context_tokens, 12_000);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("HY-4 Flash · high · 6% (12K/200K)")
    );

    let mut resumed_start = Driver::new("", 100, 24, Path::new("/work/project"));
    resumed_start.state.current_offer = Some(hy4_offer());
    resumed_start.state.info.model = "hy4-flash".into();
    resumed_start.state.effort = Some("high".into());
    resumed_start.kernel.json.insert(
        Slot::Describe,
        Ok(
            r#"{"model":"hy4-flash","context":{"estimated_tokens":72000,"window_tokens":200000}}"#
                .into(),
        ),
    );
    metacodes_tui::app::run::seed_resumed_context(
        &mut resumed_start.state,
        &mut resumed_start.kernel,
    );
    assert_eq!(resumed_start.state.context_tokens, 72_000);
    assert!(
        view::footer_line(&resumed_start.state)
            .to_string()
            .ends_with("HY-4 Flash · high · 36% (72K/200K)")
    );
}

#[test]
fn model_switch_clears_cached_window_and_ignores_mismatched_describe() {
    let mut d = Driver::new(
        "user q\nassistant a\nend\nassistant after\nend\n",
        100,
        24,
        Path::new("/work/project"),
    );
    let catalog = offers_json(&[
        ("hy4", "hy4-flash", "HY-4 Flash", Some(200_000)),
        (
            "gem",
            "gemini-3.8-flash",
            "Gemini 3.8 Flash",
            Some(1_000_000),
        ),
        ("loc", "my-local-model", "my-local-model", None),
    ]);
    d.kernel.offers = Some(catalog.clone());
    d.state.offer_in_use = Some("hy4".into());
    d.state.info.model = "hy4-flash".into();
    reports::adopt_offers(&mut d.state, &catalog);

    d.kernel.json.insert(
        Slot::Describe,
        Ok(
            r#"{"model":"hy4-flash","context":{"estimated_tokens":45000,"window_tokens":200000}}"#
                .into(),
        ),
    );
    d.advance(3);
    assert_eq!(d.state.context_tokens, 45_000);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("HY-4 Flash · 22% (45K/200K)")
    );

    let to_gemini = Commit {
        offer_id: "gem".into(),
        revision: 1,
        display_name: "Gemini 3.8 Flash".into(),
        scope: Scope::Session,
        controls: Vec::new(),
        effort_label: None,
    };
    let route = serde_json::json!({
        "model": "gemini-3.8-flash",
        "model_line": "gemini-3.8-flash",
        "offer": "gem",
        "provider": "Metask",
        "provider_id": "metask",
        "model_id": "gemini-3.8-flash",
        "endpoint": "https://example.invalid/v1/chat/completions",
        "credential": "metask",
        "metask_sign_in": true,
        "effort": null,
        "preset": null,
        "failure_route": null,
    })
    .to_string();
    d.event(Event::ModelSelected {
        commit: to_gemini,
        result: Ok(route),
    });
    assert_eq!(d.state.context_tokens, 45_000);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("Gemini 3.8 Flash · 4% (45K/1M)"),
        "{:?}",
        view::footer_line(&d.state).to_string()
    );

    d.kernel.json.insert(
        Slot::Describe,
        Ok(
            r#"{"model":"hy4-flash","context":{"estimated_tokens":50000,"window_tokens":200000}}"#
                .into(),
        ),
    );
    d.event(Event::Kernel(KernelMsg::Event(CoreEvent::Usage(Usage {
        input_tokens: 50_000,
        output_tokens: 0,
        cache_creation_input_tokens: 0,
        cache_read_input_tokens: 0,
    }))));
    let mut d_stale = Driver::new(
        "user q\nassistant a\nend\n",
        100,
        24,
        Path::new("/work/project"),
    );
    d_stale.state.current_offer = Some(make_offer(
        "gem",
        "gemini-3.8-flash",
        "Gemini 3.8 Flash",
        Some(1_000_000),
    ));
    d_stale.state.info.model = "gemini-3.8-flash".into();
    d_stale.kernel.json.insert(
        Slot::Describe,
        Ok(
            r#"{"model":"hy4-flash","context":{"estimated_tokens":50000,"window_tokens":200000}}"#
                .into(),
        ),
    );
    d_stale.advance(3);
    assert_eq!(d_stale.state.context_tokens, 50_000);
    assert!(
        view::footer_line(&d_stale.state)
            .to_string()
            .ends_with("Gemini 3.8 Flash · 5% (50K/1M)"),
        "{:?}",
        view::footer_line(&d_stale.state).to_string()
    );

    let to_local = Commit {
        offer_id: "loc".into(),
        revision: 1,
        display_name: "my-local-model".into(),
        scope: Scope::Session,
        controls: Vec::new(),
        effort_label: None,
    };
    let local_route = serde_json::json!({
        "model": "my-local-model",
        "model_line": "my-local-model",
        "offer": "loc",
        "provider": "Local",
        "provider_id": "local",
        "model_id": "my-local-model",
        "endpoint": "http://127.0.0.1:11434/v1/chat/completions",
        "credential": "none",
        "metask_sign_in": false,
        "effort": null,
        "preset": null,
        "failure_route": null,
    })
    .to_string();
    d.event(Event::ModelSelected {
        commit: to_local,
        result: Ok(local_route),
    });
    assert_eq!(d.state.context_tokens, 50_000);
    assert!(
        view::footer_line(&d.state)
            .to_string()
            .ends_with("my-local-model · 50K"),
        "{:?}",
        view::footer_line(&d.state).to_string()
    );
}

#[test]
fn render_makes_zero_kernel_calls() {
    let mut d = configured_driver(
        80,
        Some(hy4_offer()),
        "hy4-flash",
        Some("high"),
        45_000,
        Look::Dark,
    );
    d.kernel.calls.clear();
    for look in [Look::Dark, Look::Monochrome, Look::NoColor] {
        d.state.theme = theme_for(look);
        let _ = view::footer_line(&d.state);
        let _ = render_buffer(&d);
    }
    d.state.start_generating();
    d.state.context_tokens = 184_000;
    let _ = view::footer_line(&d.state);
    let _ = render_buffer(&d);
    assert!(d.kernel.calls.is_empty(), "{:?}", d.kernel.calls);
}

#[test]
fn mcp_notice_has_priority_over_right_group() {
    let mut d = configured_driver(
        80,
        Some(hy4_offer()),
        "hy4-flash",
        Some("high"),
        45_000,
        Look::Dark,
    );
    d.kernel.json.insert(
        Slot::McpDescribe,
        Ok(r#"{"configured":{"total":2,"settled":2,"failed":2,"needs_auth":1}}"#.into()),
    );
    d.event(Event::Tick);
    d.state.clock += MCP_POLL;
    let line = view::footer_line(&d.state).to_string();
    assert!(
        line.starts_with(" ? for shortcuts · 1 MCP server failed, 1 MCP server needs auth · /mcp"),
        "{line:?}"
    );
    assert_eq!(line.width(), 79);
    assert!(line.ends_with("  22%"), "{line:?}");
}

#[test]
fn replying_mode_drops_cycle_hint_before_truncating() {
    for &look in &[Look::Dark, Look::Monochrome, Look::NoColor] {
        let sep = if look == Look::Monochrome { "|" } else { "·" };
        for &(w, expect_pct) in &[(45u16, true), (35, false), (31, false)] {
            let mut d = configured_driver(
                w,
                Some(hy4_offer()),
                "hy4-flash",
                Some("high"),
                45_000,
                look,
            );
            d.state.info.permission_mode = "auto".into();
            d.state.start_generating();
            let raw = view::footer_line(&d.state).to_string();
            assert!(raw.width() < w as usize, "{w} {look:?}: {raw:?}");
            let (row, buf, y) = footer_row(&d);
            assert_uniform_rows(&buf, w);
            let expected_left = format!(" ⏵⏵ auto on {sep} esc to interrupt");
            assert!(
                row.starts_with(&expected_left),
                "{w} {look:?}: expected {expected_left:?}, got {row:?}"
            );
            assert!(
                !row.contains("shift+tab"),
                "{w} {look:?}: cycle hint should be dropped: {row:?}"
            );
            if expect_pct {
                assert_eq!(raw.width(), (w - 1) as usize, "{w} {look:?}: {raw:?}");
                assert!(row.trim_end().ends_with("  22%"), "{w} {look:?}: {row:?}");
            } else {
                assert_eq!(row.trim_end(), expected_left, "{w} {look:?}: {row:?}");
            }
            if look == Look::Monochrome {
                assert!(!row.contains('·') && !row.contains('…'), "{w}: {row:?}");
                for x in 0..w {
                    assert_eq!(buf[(x, y)].fg, Color::Reset);
                    assert_eq!(buf[(x, y)].bg, Color::Reset);
                    assert!(!buf[(x, y)].modifier.contains(Modifier::DIM));
                }
            }
        }
    }

    let mut d92 = configured_driver(
        45,
        Some(hy4_offer()),
        "hy4-flash",
        Some("high"),
        184_000,
        Look::Dark,
    );
    d92.state.info.permission_mode = "auto".into();
    d92.state.start_generating();
    let line92 = view::footer_line(&d92.state);
    let text92 = line92.to_string();
    assert_eq!(text92.width(), 44);
    assert!(
        text92.starts_with(" ⏵⏵ auto on · esc to interrupt"),
        "{text92:?}"
    );
    assert!(text92.ends_with("  92%"), "{text92:?}");
    assert_eq!(line92.spans.last().unwrap().style, view::theme::danger());

    for &(mode, short_left, tight_w) in &[
        (
            "accept_edits",
            " ⏵⏵ accept edits on · esc to interrupt",
            39u16,
        ),
        (
            "full_access",
            " ⏵⏵ full access on · esc to interrupt",
            38u16,
        ),
        (
            "dont_ask",
            " ⏵⏵ allow rules only on · esc to interrupt",
            43u16,
        ),
    ] {
        let mut d50 = configured_driver(
            50,
            Some(hy4_offer()),
            "hy4-flash",
            Some("high"),
            45_000,
            Look::Dark,
        );
        d50.state.info.permission_mode = mode.into();
        d50.state.start_generating();
        let line50 = view::footer_line(&d50.state).to_string();
        assert_eq!(line50.width(), 49, "{mode}: {line50:?}");
        assert!(line50.starts_with(short_left), "{mode}: {line50:?}");
        assert!(line50.ends_with("  22%"), "{mode}: {line50:?}");

        let mut dtight = configured_driver(
            tight_w,
            Some(hy4_offer()),
            "hy4-flash",
            Some("high"),
            45_000,
            Look::Dark,
        );
        dtight.state.info.permission_mode = mode.into();
        dtight.state.start_generating();
        let (row, buf, _) = footer_row(&dtight);
        assert_uniform_rows(&buf, tight_w);
        assert_eq!(row.trim_end(), short_left, "{mode} at {tight_w}: {row:?}");
    }
}

#[test]
fn verbatim_rendered_footer_samples() {
    for &w in &[120u16, 80, 50, 40] {
        let idle = configured_driver(
            w,
            Some(hy4_offer()),
            "hy4-flash",
            Some("high"),
            45_000,
            Look::Dark,
        );
        let mut replying = configured_driver(
            w,
            Some(hy4_offer()),
            "hy4-flash",
            Some("high"),
            45_000,
            Look::Dark,
        );
        replying.state.start_generating();
        let mut replying_auto = configured_driver(
            w,
            Some(hy4_offer()),
            "hy4-flash",
            Some("high"),
            45_000,
            Look::Dark,
        );
        replying_auto.state.info.permission_mode = "auto".into();
        replying_auto.state.start_generating();
        let warn75 = configured_driver(
            w,
            Some(hy4_offer()),
            "hy4-flash",
            Some("high"),
            150_000,
            Look::Dark,
        );
        let danger92 = configured_driver(
            w,
            Some(hy4_offer()),
            "hy4-flash",
            Some("high"),
            184_000,
            Look::Dark,
        );
        for (label, d) in [
            ("idle", &idle),
            ("replying", &replying),
            ("replying_auto", &replying_auto),
            ("75%", &warn75),
            ("92%", &danger92),
        ] {
            let (row, buf, _) = footer_row(d);
            assert_uniform_rows(&buf, w);
            println!("VERBATIM w={w} state={label} |{row}|");
        }
    }
}

#[test]
fn footer_uses_control_value_labels_for_thinking_and_multilevel_models() {
    let mut thinking_offer = make_offer("glm-flash", "glm-5.3-flash", "GLM Flash", Some(200_000));
    thinking_offer.controls.push(Control {
        id: "reasoning_effort".into(),
        label: "Thinking".into(),
        values: vec!["none".into(), "medium".into()],
        default: Some("medium".into()),
        warning: None,
    });
    let thinking_on = configured_driver(
        80,
        Some(thinking_offer.clone()),
        "glm-5.3-flash",
        Some("medium"),
        0,
        Look::Dark,
    );
    let on_line = view::footer_line(&thinking_on.state).to_string();
    assert!(
        on_line.ends_with("GLM Flash · on · 0% (0/200K)"),
        "{on_line}"
    );
    assert!(!on_line.contains("medium"), "{on_line}");

    let thinking_off = configured_driver(
        80,
        Some(thinking_offer),
        "glm-5.3-flash",
        Some("none"),
        0,
        Look::Dark,
    );
    let off_line = view::footer_line(&thinking_off.state).to_string();
    assert!(
        off_line.ends_with("GLM Flash · off · 0% (0/200K)"),
        "{off_line}"
    );
    assert!(!off_line.contains("none"), "{off_line}");

    let mut multilevel_offer = make_offer("hy4", "hy4-flash", "HY4 Flash", Some(200_000));
    multilevel_offer.controls.push(Control {
        id: "reasoning_effort".into(),
        label: "Reasoning effort".into(),
        values: vec!["none".into(), "low".into(), "medium".into(), "high".into()],
        default: None,
        warning: None,
    });
    let multi_off = configured_driver(
        80,
        Some(multilevel_offer.clone()),
        "hy4-flash",
        Some("none"),
        0,
        Look::Dark,
    );
    let multi_off_line = view::footer_line(&multi_off.state).to_string();
    assert!(
        multi_off_line.ends_with("HY4 Flash · off · 0% (0/200K)"),
        "{multi_off_line}"
    );

    let multi_med = configured_driver(
        80,
        Some(multilevel_offer),
        "hy4-flash",
        Some("medium"),
        0,
        Look::Dark,
    );
    let multi_med_line = view::footer_line(&multi_med.state).to_string();
    assert!(
        multi_med_line.ends_with("HY4 Flash · medium · 0% (0/200K)"),
        "{multi_med_line}"
    );
}
