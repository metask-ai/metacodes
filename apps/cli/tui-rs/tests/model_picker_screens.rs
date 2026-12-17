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

fn assert_screen_width(rendered: &str, expected_cols: usize) {
    use unicode_width::UnicodeWidthStr;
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

#[test]
fn picker_80x24() {
    let mut d = opened("", 80, 24);
    ctrl_o(&mut d);
    let rendered = screen(&d);
    assert_screen_width(&rendered, 80);
    insta::assert_snapshot!(rendered);
}

#[test]
fn picker_120x40() {
    let mut d = opened("", 120, 40);
    ctrl_o(&mut d);
    let rendered = screen(&d);
    assert_screen_width(&rendered, 120);
    insta::assert_snapshot!(rendered);
}

#[test]
fn the_key_line_shows_on_short_and_narrow_terminals() {
    for (w, h) in [(30u16, 24u16), (24, 24), (36, 24), (80, 15), (80, 12)] {
        let mut d = opened("", w, h);
        ctrl_o(&mut d);
        let rendered = screen(&d);
        assert_screen_width(&rendered, w as usize);
        assert!(rendered.contains("esc cancel"), "{w}x{h}\n{rendered}");
        assert!(rendered.contains("4/12"), "{w}x{h}\n{rendered}");
        assert!(rendered.contains("Search:"), "{w}x{h}\n{rendered}");
        let overlay = metacodes_tui::view::overlay_lines(&d.state, w).unwrap();
        assert!(
            overlay.len() < usize::from(h),
            "{w}x{h}: {} lines",
            overlay.len()
        );
        for _ in 0..12 {
            d.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
            let rendered = screen(&d);
            assert!(rendered.contains("esc cancel"), "{w}x{h}\n{rendered}");
        }
    }
}

#[test]
fn picker_filtered_k3_80x24() {
    let mut d = opened("", 80, 24);
    ctrl_o(&mut d);
    d.event(Event::Paste("k3".into()));
    let rendered = screen(&d);
    assert_screen_width(&rendered, 80);
    insta::assert_snapshot!(rendered);
}

#[test]
fn picker_during_a_reply_80x24() {
    let mut d = opened("user go\nassistant working\nend\n", 80, 24);
    d.state.start_generating();
    ctrl_o(&mut d);
    let rendered = screen(&d);
    assert_screen_width(&rendered, 80);
    insta::assert_snapshot!(rendered);
}

struct MockOffer<'a> {
    id: &'a str,
    provider: &'a str,
    channel: &'a str,
    region: Option<&'a str>,
    model: &'a str,
    name: &'a str,
    window: u64,
    controls: &'a str,
}

fn mockup_offer(spec: MockOffer<'_>) -> String {
    let region_json = match spec.region {
        Some(r) => format!(r#""{r}""#),
        None => "null".to_string(),
    };
    format!(
        r#"{{"offer_id":"{}","offer_revision":1,"provider":"{}","channel":"{}","model":"{}","display_name":"{}","protocol":"openai_chat","region":{region_json},"limits":{{"context_window":{}}},"controls":{}}}"#,
        spec.id, spec.provider, spec.channel, spec.model, spec.name, spec.window, spec.controls
    )
}

fn mockup_catalog(with_fold: bool) -> String {
    let hy4_ctrl = r#"[{"id":"reasoning_effort","label":"Reasoning effort","kind":"enumeration","values":["none","low","high"],"default":"high"}]"#;
    let switch_ctrl = r#"[{"id":"reasoning_effort","label":"Thinking","kind":"enumeration","values":["none","medium"],"default":"none"}]"#;
    let warn_ctrl = r#"[{"id":"reasoning_effort","label":"Reasoning effort","kind":"enumeration","values":["none","low","high","max"],"default":"high","warning":"max costs more"}]"#;
    let eight_ctrl = r#"[{"id":"reasoning_effort","label":"Reasoning effort","kind":"enumeration","values":["none","minimal","low","medium","high","xhigh","max"]}]"#;

    let mut offers = vec![
        mockup_offer(MockOffer {
            id: "m-hy4-cn",
            provider: "metask",
            channel: "cn",
            region: Some("cn"),
            model: "hy4-flash",
            name: "HY-4 Flash",
            window: 200_000,
            controls: hy4_ctrl,
        }),
        mockup_offer(MockOffer {
            id: "m-hy4-global",
            provider: "metask",
            channel: "global",
            region: Some("global"),
            model: "hy4-flash",
            name: "HY-4 Flash",
            window: 200_000,
            controls: hy4_ctrl,
        }),
        mockup_offer(MockOffer {
            id: "m-qwen",
            provider: "metask",
            channel: "cn",
            region: None,
            model: "qwen-3.5-max",
            name: "通义千问 Qwen 3.5 Max",
            window: 1_000_000,
            controls: eight_ctrl,
        }),
        mockup_offer(MockOffer {
            id: "m-mimo",
            provider: "metask",
            channel: "cn",
            region: None,
            model: "mimo-v2.6-pro",
            name: "MiMo V2.6 Pro",
            window: 262_144,
            controls: switch_ctrl,
        }),
        mockup_offer(MockOffer {
            id: "m-gemini",
            provider: "metask",
            channel: "cn",
            region: None,
            model: "gemini-3.8-flash",
            name: "Gemini 3.8 Flash",
            window: 1_000_000,
            controls: "[]",
        }),
        mockup_offer(MockOffer {
            id: "or-ds",
            provider: "openrouter",
            channel: "main",
            region: None,
            model: "~deepseek/v4.1-flash",
            name: "DeepSeek V4.1 Flash",
            window: 1_000_000,
            controls: warn_ctrl,
        }),
        mockup_offer(MockOffer {
            id: "or-sonnet",
            provider: "openrouter",
            channel: "main",
            region: None,
            model: "~anthropic/claude-sonnet-4.6",
            name: "Claude Sonnet 4.6",
            window: 200_000,
            controls: hy4_ctrl,
        }),
    ];
    if with_fold {
        for i in 0..44 {
            let id = format!("or-extra-{i}");
            let model = format!("vendor/model-{i}");
            let name = format!("Model {i}");
            offers.push(mockup_offer(MockOffer {
                id: &id,
                provider: "openrouter",
                channel: "main",
                region: None,
                model: &model,
                name: &name,
                window: 128_000,
                controls: "[]",
            }));
        }
    }
    format!(r#"{{"offers":[{}]}}"#, offers.join(","))
}

fn render_picker_box(
    picker: &metacodes_tui::app::model_picker::Picker,
    cols: u16,
    replying: bool,
    look: metacodes_tui::view::theme::Look,
) -> String {
    let lines =
        metacodes_tui::view::model_picker::lines_for(picker, cols, replying, look.unicode());
    let height = lines.len().max(1) as u16;
    let mut term = Terminal::new(TestBackend::new(cols, height)).unwrap();
    term.draw(|f| {
        let area = f.area();
        let buf = f.buffer_mut();
        for (row, line) in lines.iter().enumerate() {
            buf.set_line(0, row as u16, line, cols);
        }
        metacodes_tui::view::theme::apply(buf, area, look);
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
            let step = unicode_width::UnicodeWidthStr::width(sym).max(1) as u16;
            x = x.saturating_add(step);
        }
        out.push(row);
    }
    out.join("\n")
}

#[test]
fn section_4_mockups_render_cleanly_at_80_and_120_columns() {
    use metacodes_tui::app::model_picker::Key;
    use metacodes_tui::app::model_picker::Picker;
    use metacodes_tui::app::model_picker::Scope;
    use metacodes_tui::app::model_picker::parse_offers;
    use metacodes_tui::view::theme::Look;
    use unicode_width::UnicodeWidthStr;

    let offers_fold = parse_offers(&mockup_catalog(true));
    let offers_flat = parse_offers(&mockup_catalog(false));

    let assert_width = |name: &str, rendered: &str, cols: usize| {
        for line in rendered.lines() {
            assert_eq!(line.width(), cols, "{name} line width mismatch: {line:?}");
            assert!(
                line.trim_end().width() < cols,
                "{name} content overflowed cols-1: {line:?}"
            );
        }
    };

    let mut p_levels = Picker::open(Some("m-hy4-cn".into()), None);
    p_levels.adopt(Ok(offers_fold.clone()));
    let r41_80 = render_picker_box(&p_levels, 80, false, Look::Dark);
    assert_width("4.1-80", &r41_80, 80);
    assert!(r41_80.contains("HY-4 Flash"));
    assert!(r41_80.contains("通义千问 Qwen 3.5 Max"));
    assert!(r41_80.contains("Deep reasoning for multi-step problems · model default"));
    assert!(r41_80.contains("apply to  [this session]  from now on  this turn"));

    let mut p_eight = Picker::open(Some("m-qwen".into()), None);
    p_eight.adopt(Ok(offers_flat.clone()));
    for _ in 0..3 {
        p_eight.on_key(Key::Right);
    }
    let r41_8slot_80 = render_picker_box(&p_eight, 80, false, Look::Dark);
    assert_width("4.1-8slot-80", &r41_8slot_80, 80);
    assert!(r41_8slot_80.contains("default   off   minimal  [low]  medium   high   xhigh   max"));
    assert!(r41_8slot_80.contains("Light reasoning for everyday questions"));
    let r41_8slot_120 = render_picker_box(&p_eight, 120, false, Look::Dark);
    assert_width("4.1-8slot-120", &r41_8slot_120, 120);

    let mut p_warn = Picker::open(Some("or-ds".into()), None);
    p_warn.adopt(Ok(offers_fold.clone()));
    p_warn.on_key(Key::Right);
    let r41_120 = render_picker_box(&p_warn, 120, false, Look::Dark);
    assert_width("4.1-120", &r41_120, 120);
    assert!(r41_120.contains("Maximum reasoning depth; slowest, highest cost · max costs more"));

    let mut p_switch_on = Picker::open(Some("m-mimo".into()), None);
    p_switch_on.adopt(Ok(offers_flat.clone()));
    p_switch_on.on_key(Key::Right);
    let r42_80 = render_picker_box(&p_switch_on, 80, false, Look::Dark);
    assert_width("4.2-80", &r42_80, 80);
    assert!(r42_80.contains("Thinking  ◀"));
    assert!(r42_80.contains("[on]"));
    assert!(r42_80.contains("Enable thinking before answering"));

    let mut p_switch_off = Picker::open(Some("m-mimo".into()), None);
    p_switch_off.adopt(Ok(offers_flat.clone()));
    let r42_120 = render_picker_box(&p_switch_off, 120, false, Look::Dark);
    assert_width("4.2-120", &r42_120, 120);
    assert!(r42_120.contains("Thinking  ◀"));
    assert!(r42_120.contains("[off]"));
    assert!(r42_120.contains("No reasoning; fastest replies, lowest cost · model default"));

    let mut p_noopt = Picker::open(Some("m-gemini".into()), None);
    p_noopt.adopt(Ok(offers_flat.clone()));
    p_noopt.scope = Scope::Global;
    p_noopt.on_paste("gemini");
    let r43_80 = render_picker_box(&p_noopt, 80, true, Look::Dark);
    assert_width("4.3-80", &r43_80, 80);
    assert!(r43_80.contains("1 match"));
    assert!(r43_80.contains("Effort    not adjustable"));
    assert!(r43_80.contains("a change takes effect on the next turn"));
    assert!(!r43_80.contains("←/→ effort"));
    let r43_120 = render_picker_box(&p_noopt, 120, false, Look::Dark);
    assert_width("4.3-120", &r43_120, 120);
    assert!(r43_120.contains("Effort    not adjustable"));

    let mut p_nomatch = Picker::open(Some("m-hy4-cn".into()), None);
    p_nomatch.adopt(Ok(offers_flat.clone()));
    p_nomatch.on_paste("qwen-99");
    let r44_80 = render_picker_box(&p_nomatch, 80, false, Look::Dark);
    assert_width("4.4-80", &r44_80, 80);
    assert!(r44_80.contains("0 matches"));
    assert!(r44_80.contains("no model matches the filter"));
    assert!(r44_80.contains("ctrl+r refresh · esc clear"));
    let r44_120 = render_picker_box(&p_nomatch, 120, false, Look::Dark);
    assert_width("4.4-120", &r44_120, 120);

    let p_loading = Picker::open(None, None);
    let r45_load_80 = render_picker_box(&p_loading, 80, false, Look::Dark);
    assert_width("4.5-load-80", &r45_load_80, 80);
    assert!(r45_load_80.contains("Model (loading)"));
    assert!(r45_load_80.contains("Search:"));
    assert!(r45_load_80.contains("loading models…"));
    let r45_load_120 = render_picker_box(&p_loading, 120, false, Look::Dark);
    assert_width("4.5-load-120", &r45_load_120, 120);

    let mut p_failed = Picker::open(None, None);
    p_failed.adopt(Err("CoreError: offline".into()));
    let r45_fail_80 = render_picker_box(&p_failed, 80, false, Look::Dark);
    assert_width("4.5-fail-80", &r45_fail_80, 80);
    assert!(r45_fail_80.contains("Model (catalog unavailable)"));
    assert!(!r45_fail_80.contains("Search:"));
    assert!(r45_fail_80.contains("ctrl+r retry · esc cancel"));
    let r45_fail_120 = render_picker_box(&p_failed, 120, false, Look::Dark);
    assert_width("4.5-fail-120", &r45_fail_120, 120);

    let assert_mono_ascii = |name: &str, rendered: &str| {
        assert!(rendered.contains("Search:"), "{name}:\n{rendered}");
        assert!(rendered.contains("Effort    <"), "{name}:\n{rendered}");
        assert!(rendered.contains("*=========="), "{name}:\n{rendered}");
        assert!(rendered.contains("@   >"), "{name}:\n{rendered}");
        assert!(rendered.contains("[high]"), "{name}:\n{rendered}");
        assert!(
            rendered.contains("^/v navigate | enter select | tab scope | esc cancel | </> effort"),
            "{name}:\n{rendered}"
        );
        assert!(
            rendered.contains("Deep reasoning for multi-step problems | model default"),
            "{name}:\n{rendered}"
        );
        for ch in rendered.chars() {
            if !ch.is_ascii() {
                assert!(
                    "通义千问".contains(ch),
                    "{name} leaked non-ASCII UI glyph {ch:?}:\n{rendered}"
                );
            }
        }
    };

    let r_mono_80 = render_picker_box(&p_levels, 80, false, Look::Monochrome);
    assert_width("mono-80", &r_mono_80, 80);
    assert_mono_ascii("mono-80", &r_mono_80);
    let r_mono_120 = render_picker_box(&p_levels, 120, false, Look::Monochrome);
    assert_width("mono-120", &r_mono_120, 120);
    assert_mono_ascii("mono-120", &r_mono_120);

    for narrow_cols in [32u16, 40, 48, 60, 79] {
        for look in [Look::Dark, Look::Monochrome] {
            let rendered = render_picker_box(&p_levels, narrow_cols, false, look);
            assert_width(
                &format!("narrow-{narrow_cols}-{look:?}"),
                &rendered,
                usize::from(narrow_cols),
            );
            if look == Look::Monochrome {
                for ch in rendered.chars() {
                    if !ch.is_ascii() {
                        assert!(
                            "通义千问".contains(ch),
                            "narrow-{narrow_cols} monochrome leaked non-ASCII UI glyph {ch:?}:\n{rendered}"
                        );
                    }
                }
            }
        }
    }

    let frame_box = |title: &str, body: &str, cols: usize| -> String {
        let top = format!("┌{}┐", "─".repeat(cols));
        let bot = format!("└{}┘", "─".repeat(cols));
        let inner: Vec<String> = body.lines().map(|l| format!("│{l}│")).collect();
        format!("=== {title} ===\n{top}\n{}\n{bot}", inner.join("\n"))
    };

    let all_80 = [
        frame_box("4.1 Levels (80 cols)", &r41_80, 80),
        frame_box("4.1 8-Slot Stress (80 cols)", &r41_8slot_80, 80),
        frame_box("4.2 Off/On Switch (80 cols)", &r42_80, 80),
        frame_box("4.3 No Options + Replying (80 cols)", &r43_80, 80),
        frame_box("4.4 No Matches (80 cols)", &r44_80, 80),
        frame_box("4.5 Loading (80 cols)", &r45_load_80, 80),
        frame_box("4.5 Failed (80 cols)", &r45_fail_80, 80),
        frame_box("Monochrome (80 cols)", &r_mono_80, 80),
    ]
    .join("\n\n");

    let all_120 = [
        frame_box("4.1 Levels + Warning (120 cols)", &r41_120, 120),
        frame_box("4.1 8-Slot Stress (120 cols)", &r41_8slot_120, 120),
        frame_box("4.2 Off/On Switch Default Off (120 cols)", &r42_120, 120),
        frame_box("4.3 No Options Idle (120 cols)", &r43_120, 120),
        frame_box("4.4 No Matches (120 cols)", &r44_120, 120),
        frame_box("4.5 Loading (120 cols)", &r45_load_120, 120),
        frame_box("4.5 Failed (120 cols)", &r45_fail_120, 120),
        frame_box("Monochrome (120 cols)", &r_mono_120, 120),
    ]
    .join("\n\n");

    for (label, framed, expected) in [("all_80", &all_80, 82), ("all_120", &all_120, 122)] {
        for line in framed.lines() {
            if line.starts_with(['┌', '│', '└']) {
                assert_eq!(
                    line.width(),
                    expected,
                    "{label} framed width mismatch: {line:?}"
                );
            }
        }
    }

    insta::assert_snapshot!("section_4_mockups_80_cols", all_80);
    insta::assert_snapshot!("section_4_mockups_120_cols", all_120);
}

fn window_column_ends(rendered: &str) -> Vec<usize> {
    use unicode_width::UnicodeWidthStr;
    rendered
        .lines()
        .filter_map(|line| {
            let inner = line
                .strip_prefix('"')
                .and_then(|s| s.strip_suffix('"'))
                .unwrap_or(line)
                .trim_end();
            let mut tail = inner.chars().rev();
            let unit = tail.next()?;
            let digit = tail.next()?;
            ((unit == 'K' || unit == 'M') && digit.is_ascii_digit()).then(|| inner.width())
        })
        .collect()
}

#[test]
fn the_window_column_stays_put_while_scrolling_past_longer_names() {
    let mut d = opened("", 80, 24);
    ctrl_o(&mut d);
    let mut ends = window_column_ends(&screen(&d));
    for _ in 0..20 {
        d.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
        ends.extend(window_column_ends(&screen(&d)));
    }
    ends.sort_unstable();
    ends.dedup();
    assert_eq!(ends.len(), 1, "window column moved: {ends:?}");
}

#[test]
fn a_long_name_folded_behind_all_models_does_not_widen_the_window_column() {
    use metacodes_tui::app::model_picker::Picker;
    use metacodes_tui::app::model_picker::parse_offers;
    use metacodes_tui::view::theme::Look;

    let long_name = "NousResearch: DeepHermes 3 Llama 3.1 70B Preview (free) extended";
    let plain = mockup_catalog(true);
    let with_long = plain.replace(
        r#""display_name":"Model 43""#,
        &format!(r#""display_name":"{long_name}""#),
    );
    assert_ne!(plain, with_long);

    let ends_for = |catalog: &str| {
        let mut picker = Picker::open(Some("m-hy4-cn".into()), None);
        picker.adopt(Ok(parse_offers(catalog)));
        let rendered = render_picker_box(&picker, 120, false, Look::Dark);
        assert!(!rendered.contains(long_name), "{rendered}");
        let mut ends = window_column_ends(&rendered);
        ends.sort_unstable();
        ends.dedup();
        ends
    };
    let plain_ends = ends_for(&plain);
    assert_eq!(plain_ends.len(), 1, "{plain_ends:?}");
    assert_eq!(ends_for(&with_long), plain_ends);
}
