mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::metask::Stage;
use metacodes_tui::app::model_picker::Key;
use metacodes_tui::app::model_picker::Outcome;
use metacodes_tui::app::model_picker::Picker;
use metacodes_tui::app::model_picker::Row;
use metacodes_tui::app::model_picker::parse_offers;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Slot;
use metacodes_tui::l10n;
use metacodes_tui::l10n::Lang;
use metacodes_tui::view;
use serde_json::json;
use unicode_width::UnicodeWidthStr;

fn offer_json(id: &str, provider: &str, model: &str, name: &str, window: u64) -> String {
    json!({
        "offer_id": id,
        "offer_revision": 1,
        "provider": provider,
        "channel": "default",
        "model": model,
        "display_name": name,
        "protocol": "openai_chat",
        "limits": {"context_window": window},
        "controls": [],
    })
    .to_string()
}

fn routed_offer_json(
    id: &str,
    provider: &str,
    region: &str,
    model: &str,
    name: &str,
    window: u64,
) -> String {
    json!({
        "offer_id": id,
        "offer_revision": 1,
        "provider": provider,
        "channel": region,
        "region": region,
        "model": model,
        "display_name": name,
        "protocol": "openai_chat",
        "limits": {"context_window": window},
        "controls": [],
    })
    .to_string()
}

fn offers_doc(items: &[String]) -> String {
    format!(r#"{{"offers":[{}]}}"#, items.join(","))
}

fn heading_order(picker: &Picker) -> Vec<String> {
    picker
        .rows()
        .iter()
        .filter_map(|row| match row {
            Row::Heading { offer } => Some(picker.offers[*offer].provider.clone()),
            _ => None,
        })
        .collect()
}

fn model_ids(picker: &Picker) -> Vec<String> {
    picker
        .rows()
        .iter()
        .filter_map(|row| match row {
            Row::Model { offer, .. } => Some(picker.offers[*offer].model.clone()),
            _ => None,
        })
        .collect()
}

fn render_text(lines: &[ratatui::text::Line<'_>]) -> Vec<String> {
    lines
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

fn metask_fifteen_offers() -> Vec<String> {
    vec![
        offer_json(
            "m1",
            "metask",
            "DeepSeek-V4.1-Flash-1214",
            "DeepSeek-V4.1-Flash-1214",
            1_048_576,
        ),
        offer_json("m2", "metask", "glm-5.4", "GLM-5.4", 1_000_000),
        offer_json("m3", "metask", "hy4-flash", "Hy4 flash", 1_048_576),
        offer_json(
            "m4",
            "metask",
            "kimi-k3.2-flash",
            "Kimi K3.2 Flash",
            1_048_576,
        ),
        offer_json("m5", "metask", "glm-5.3", "glm-5.3", 1_000_000),
        offer_json("m6", "metask", "glm-5.3-flash", "glm-5.3-flash", 1_000_000),
        offer_json("m7", "metask", "hy4", "hy4", 1_048_576),
        offer_json("m8", "metask", "kimi-k3.1-pro", "kimi-k3.1-pro", 1_048_576),
        offer_json(
            "m9",
            "metask",
            "claude-opus-4-5",
            "Claude Opus 4.5",
            200_000,
        ),
        offer_json(
            "m10",
            "metask",
            "claude-sonnet-4-6",
            "Claude Sonnet 4.6",
            200_000,
        ),
        offer_json(
            "m11",
            "metask",
            "claude-opus-4-6",
            "Claude Opus 4.6",
            200_000,
        ),
        offer_json("m12", "metask", "claude-opus-5", "Claude Opus 5", 200_000),
        offer_json("m13", "metask", "glm-4.6", "GLM-4.6", 200_000),
        offer_json("m14", "metask", "glm-4.10", "GLM-4.10", 200_000),
        offer_json(
            "m15",
            "metask",
            "custom-internal-alpha",
            "Custom Alpha",
            128_000,
        ),
    ]
}

#[test]
fn metask_always_ranks_first_active_second_and_keeps_active_visible() {
    let mut items = vec![
        offer_json("o1", "openrouter", "openai/gpt-5", "OpenAI: GPT-5", 200_000),
        offer_json(
            "d1",
            "deepseek",
            "deepseek-v4-pro",
            "DeepSeek V4 Pro",
            1_048_576,
        ),
    ];
    items.extend(metask_fifteen_offers());
    items.push(offer_json("k1", "kimi", "kimi-k3", "Kimi K3", 262_144));

    let mut p = Picker::open(Some("d1".into()), None);
    p.adopt(Ok(parse_offers(&offers_doc(&items))));
    assert_eq!(
        heading_order(&p),
        vec!["metask", "deepseek", "openrouter", "kimi"],
        "RED-01: expected metask first and active provider second"
    );
    assert_eq!(p.focused_offer().unwrap().offer_id, "d1");

    let opts = view::model_picker::Options::standard(false, true);
    let page = view::model_picker::page_rows(&p, 80, 17, opts);
    p.set_page_rows(page);
    let rendered = render_text(&view::model_picker::lines_with(&p, 80, opts));
    assert!(
        rendered.len() <= 16,
        "picker must fit inside 80x17: {} lines",
        rendered.len()
    );
    assert!(
        rendered
            .iter()
            .any(|line| line.contains(">*") && line.contains("DeepSeek V4 Pro")),
        "active model must remain visible in 80x17:\n{}",
        rendered.join("\n")
    );

    let without_metask = vec![
        offer_json("o1", "openrouter", "openai/gpt-5", "OpenAI: GPT-5", 200_000),
        offer_json(
            "d1",
            "deepseek",
            "deepseek-v4-pro",
            "DeepSeek V4 Pro",
            1_048_576,
        ),
        offer_json("k1", "kimi", "kimi-k3", "Kimi K3", 262_144),
    ];
    let mut p_no_metask = Picker::open(Some("d1".into()), None);
    p_no_metask.adopt(Ok(parse_offers(&offers_doc(&without_metask))));
    assert_eq!(
        heading_order(&p_no_metask),
        vec!["deepseek", "openrouter", "kimi"]
    );

    p.on_paste("kimi");
    assert_eq!(heading_order(&p), vec!["metask", "kimi"]);
}

#[test]
fn metask_models_group_by_vendor_with_first_appearance_order_newer_first_and_unknowns_last() {
    let mut items = metask_fifteen_offers();
    items.insert(
        2,
        offer_json(
            "m-unk-first",
            "metask",
            "mystery-beta",
            "Mystery Beta",
            128_000,
        ),
    );
    let mut p = Picker::open(None, None);
    p.adopt(Ok(parse_offers(&offers_doc(&items))));

    assert!(
        !p.rows().iter().any(|row| matches!(row, Row::Vendor { .. })),
        "Metask list must not insert vendor subheaders"
    );
    assert_eq!(
        model_ids(&p),
        vec![
            "DeepSeek-V4.1-Flash-1214",
            "glm-5.4",
            "glm-5.3",
            "glm-5.3-flash",
            "glm-4.10",
            "glm-4.6",
            "hy4-flash",
            "hy4",
            "kimi-k3.2-flash",
            "kimi-k3.1-pro",
            "claude-opus-5",
            "claude-sonnet-4-6",
            "claude-opus-4-6",
            "claude-opus-4-5",
            "mystery-beta",
            "custom-internal-alpha",
        ],
        "RED-02: expected metask models grouped by vendor with newer versions first"
    );

    let dated = vec![
        offer_json(
            "d1",
            "metask",
            "claude-opus-4-5-20250929",
            "Claude Opus 4.5 (Sep)",
            200_000,
        ),
        offer_json(
            "d2",
            "metask",
            "claude-opus-4-5-20251101",
            "Claude Opus 4.5 (Nov)",
            200_000,
        ),
        offer_json("d3", "metask", "gpt-4o-2024-08-06", "GPT-4o (Aug)", 128_000),
        offer_json("d4", "metask", "gpt-4o-2024-11-20", "GPT-4o (Nov)", 128_000),
        offer_json("d5", "metask", "kimi-k3-250929", "Kimi K3 (Sep)", 262_144),
        offer_json("d6", "metask", "kimi-k3-251101", "Kimi K3 (Nov)", 262_144),
        offer_json(
            "d7",
            "metask",
            "DeepSeek-V4.1-Flash-1001",
            "DeepSeek V4.1 (Oct)",
            1_048_576,
        ),
        offer_json(
            "d8",
            "metask",
            "DeepSeek-V4.1-Flash-1214",
            "DeepSeek V4.1 (Dec)",
            1_048_576,
        ),
    ];
    let mut p_dated = Picker::open(None, None);
    p_dated.adopt(Ok(parse_offers(&offers_doc(&dated))));
    assert_eq!(
        model_ids(&p_dated),
        vec![
            "claude-opus-4-5-20251101",
            "claude-opus-4-5-20250929",
            "gpt-4o-2024-11-20",
            "gpt-4o-2024-08-06",
            "kimi-k3-251101",
            "kimi-k3-250929",
            "DeepSeek-V4.1-Flash-1001",
            "DeepSeek-V4.1-Flash-1214",
        ]
    );

    let cases: &[&[&str]] = &[
        &["foo-2-0105", "foo-2-1214"],
        &["gpt-2-0105", "gpt-2-1214"],
        &["gpt-2-1214", "gpt-2-20250929"],
        &["gpt-2-20250929", "gpt-2-1214"],
        &["gpt-2-20250929", "gpt-2-1214", "gpt-2-20251101"],
    ];
    for case in cases {
        let items: Vec<String> = case
            .iter()
            .enumerate()
            .map(|(i, id)| offer_json(&format!("c{i}"), "metask", id, id, 128_000))
            .collect();
        let mut picker = Picker::open(None, None);
        picker.adopt(Ok(parse_offers(&offers_doc(&items))));
        let expected: Vec<String> = case.iter().map(|s| (*s).to_string()).collect();
        assert_eq!(model_ids(&picker), expected);
    }
}

#[test]
fn scroll_and_end_of_list_indicators_show_in_zh_and_en_with_steady_height_at_80x17() {
    let items = metask_fifteen_offers();
    let offers = parse_offers(&offers_doc(&items));

    let opts = view::model_picker::Options::standard(false, true);

    l10n::with(Lang::ZhCn, || {
        let mut tall = Picker::open(Some("m1".into()), None);
        tall.adopt(Ok(offers.clone()));
        let tall_page = view::model_picker::page_rows(&tall, 120, 40, opts);
        tall.set_page_rows(tall_page);
        let tall_lines = render_text(&view::model_picker::lines_with(&tall, 120, opts));
        assert!(
            tall_lines
                .iter()
                .any(|line| line.contains("共 15 个，已全部列出")),
            "RED-03: expected ZH all-listed indicator:\n{}",
            tall_lines.join("\n")
        );

        let mut small = Picker::open(Some("m1".into()), None);
        small.adopt(Ok(offers.clone()));
        let small_page = view::model_picker::page_rows(&small, 80, 17, opts);
        small.set_page_rows(small_page);

        let top_lines = render_text(&view::model_picker::lines_with(&small, 80, opts));
        let top_height = top_lines.len();
        assert!(top_height <= 16, "80x17 overflow: {top_height}");
        assert!(top_lines.iter().all(|l| l.width() < 80), "{top_lines:#?}");
        assert!(
            top_lines.iter().any(|l| l.contains("下面还有 ")),
            "expected ZH below indicator at top:\n{}",
            top_lines.join("\n")
        );
        assert!(
            !top_lines.iter().any(|l| l.contains("上面还有 ")),
            "{top_lines:#?}"
        );

        for _ in 0..7 {
            small.on_key(Key::Down);
        }
        let mid_lines = render_text(&view::model_picker::lines_with(&small, 80, opts));
        assert_eq!(mid_lines.len(), top_height, "height jumped in middle");
        assert!(
            mid_lines
                .iter()
                .any(|l| l.contains("上面还有 ") && l.contains("下面还有 ")),
            "expected both ZH above and below indicators in middle:\n{}",
            mid_lines.join("\n")
        );

        small.on_key(Key::End);
        let end_lines = render_text(&view::model_picker::lines_with(&small, 80, opts));
        assert_eq!(end_lines.len(), top_height, "height jumped at bottom");
        assert!(
            end_lines.iter().any(|l| l.contains("上面还有 ")),
            "expected ZH above indicator at bottom:\n{}",
            end_lines.join("\n")
        );
        assert!(
            !end_lines.iter().any(|l| l.contains("下面还有 ")),
            "{end_lines:#?}"
        );

        tall.on_paste("glm");
        let search_lines = render_text(&view::model_picker::lines_with(&tall, 120, opts));
        assert_eq!(tall.match_count(), 5);
        assert!(
            search_lines
                .iter()
                .any(|l| l.contains("共 5 个，已全部列出")),
            "expected search result count in ZH indicator:\n{}",
            search_lines.join("\n")
        );
    });

    l10n::with(Lang::En, || {
        let mut tall = Picker::open(Some("m1".into()), None);
        tall.adopt(Ok(offers.clone()));
        let tall_page = view::model_picker::page_rows(&tall, 120, 40, opts);
        tall.set_page_rows(tall_page);
        let tall_lines = render_text(&view::model_picker::lines_with(&tall, 120, opts));
        assert!(
            tall_lines
                .iter()
                .any(|line| line.contains("15 total, all listed")),
            "expected EN all-listed indicator:\n{}",
            tall_lines.join("\n")
        );

        let mut small = Picker::open(Some("m1".into()), None);
        small.adopt(Ok(offers.clone()));
        let small_page = view::model_picker::page_rows(&small, 80, 17, opts);
        small.set_page_rows(small_page);
        let top_lines = render_text(&view::model_picker::lines_with(&small, 80, opts));
        let top_height = top_lines.len();
        assert!(top_height <= 16, "80x17 EN overflow: {top_height}");
        assert!(
            top_lines.iter().any(|l| l.contains("more below")),
            "{top_lines:#?}"
        );

        for _ in 0..7 {
            small.on_key(Key::Down);
        }
        let mid_lines = render_text(&view::model_picker::lines_with(&small, 80, opts));
        assert_eq!(mid_lines.len(), top_height);
        assert!(
            mid_lines
                .iter()
                .any(|l| l.contains("more above") && l.contains("more below")),
            "{mid_lines:#?}"
        );

        small.on_key(Key::End);
        let end_lines = render_text(&view::model_picker::lines_with(&small, 80, opts));
        assert_eq!(end_lines.len(), top_height);
        assert!(
            end_lines.iter().any(|l| l.contains("more above")),
            "{end_lines:#?}"
        );
        assert!(
            !end_lines.iter().any(|l| l.contains("more below")),
            "{end_lines:#?}"
        );
    });
}

#[test]
fn search_drops_scattered_matches_when_whole_matches_exist_and_supports_multi_word_terms() {
    let items = vec![
        offer_json(
            "or1",
            "openrouter",
            "z-ai/glm-5.4",
            "Z.ai: GLM 5.4",
            1_000_000,
        ),
        offer_json(
            "or2",
            "openrouter",
            "z-ai/glm-5.3",
            "Z.ai: GLM 5.3",
            1_000_000,
        ),
        offer_json(
            "or3",
            "openrouter",
            "z-ai/glm-4.6",
            "Z.ai: GLM 4.6",
            200_000,
        ),
        offer_json(
            "or4",
            "openrouter",
            "meta/muse-glimmer-1.5",
            "Meta: Muse Glimmer 1.5",
            200_000,
        ),
        offer_json(
            "or5",
            "openrouter",
            "google/gemini-3.8-flash",
            "Google: Gemini 3.8 Flash",
            1_000_000,
        ),
        offer_json(
            "or6",
            "openrouter",
            "google/gemma-4-31b-it",
            "Google: Gemma 4 31B",
            200_000,
        ),
        offer_json(
            "or7",
            "openrouter",
            "anthropic/claude-opus-5.6",
            "Anthropic: Claude Opus 5.6",
            200_000,
        ),
        offer_json(
            "or8",
            "openrouter",
            "anthropic/claude-opus-5.5",
            "Anthropic: Claude Opus 5.5",
            200_000,
        ),
        offer_json(
            "or9",
            "openrouter",
            "anthropic/claude-opus-5",
            "Anthropic: Claude Opus 5",
            200_000,
        ),
        offer_json(
            "or10",
            "openrouter",
            "anthropic/claude-sonnet-5.6",
            "Anthropic: Claude Sonnet 5.6",
            200_000,
        ),
    ];
    let mut p = Picker::open(None, None);
    p.adopt(Ok(parse_offers(&offers_doc(&items))));

    p.on_paste("glm");
    assert_eq!(
        p.match_count(),
        3,
        "RED-04: expected glm search to drop scattered matches"
    );
    assert_eq!(
        model_ids(&p),
        vec!["z-ai/glm-5.4", "z-ai/glm-5.3", "z-ai/glm-4.6"]
    );

    p.on_key(Key::ClearFilter);
    p.on_paste("opus 5");
    assert_eq!(
        model_ids(&p),
        vec![
            "anthropic/claude-opus-5.6",
            "anthropic/claude-opus-5.5",
            "anthropic/claude-opus-5",
        ]
    );

    p.on_key(Key::ClearFilter);
    p.on_paste("claude 5");
    assert_eq!(
        model_ids(&p),
        vec![
            "anthropic/claude-opus-5.6",
            "anthropic/claude-opus-5.5",
            "anthropic/claude-opus-5",
            "anthropic/claude-sonnet-5.6",
        ]
    );

    p.on_key(Key::ClearFilter);
    p.on_paste("g46");
    assert_eq!(model_ids(&p), vec!["z-ai/glm-4.6"]);
}

#[test]
fn login_page_shows_platform_display_name_falls_back_to_id_searches_id_and_submits_raw_id() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[{"id":"metask","label":"Metask","aliases":[],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["device_code"]}]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"nothing_replaced","default_forgotten":false}"#.into()),
    );

    d.event(Event::Paste("/login metask".into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));

    let models_json = json!({
        "data": [
            {
                "id": "glm-5.4",
                "display_name": "GLM-5.4",
                "max_input_tokens": 1_000_000,
                "capabilities": {"endpoints": {"messages": {"supported": true}, "chat_completions": {"supported": true}}}
            },
            {
                "id": "hy4-flash",
                "display_name": "Hy4 flash",
                "max_input_tokens": 1_048_576,
                "capabilities": {"endpoints": {"messages": {"supported": false}, "chat_completions": {"supported": true}}}
            },
            {
                "id": "kimi-k3.2-flash",
                "display_name": "Kimi K3.2 Flash",
                "max_input_tokens": 1_048_576,
                "capabilities": {"endpoints": {"messages": {"supported": true}, "chat_completions": {"supported": true}}}
            },
            {
                "id": "glm-5.3",
                "display_name": "",
                "max_input_tokens": 1_000_000,
                "capabilities": {"endpoints": {"messages": {"supported": true}, "chat_completions": {"supported": true}}}
            },
            {
                "id": "hy4",
                "max_input_tokens": 1_048_576,
                "capabilities": {"endpoints": {"messages": {"supported": true}, "chat_completions": {"supported": true}}}
            }
        ]
    })
    .to_string();

    let poll_json = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "account": "dev@example.com",
        "models": [
            {"id": "glm-5.4", "max_input_tokens": 1_000_000, "efforts": [], "effort_vocabulary": "neutral"},
            {"id": "kimi-k3.2-flash", "max_input_tokens": 1_048_576, "efforts": [], "effort_vocabulary": "neutral"},
            {"id": "glm-5.3", "max_input_tokens": 1_000_000, "efforts": [], "effort_vocabulary": "neutral"},
            {"id": "hy4", "max_input_tokens": 1_048_576, "efforts": [], "effort_vocabulary": "neutral"}
        ],
        "models_json": models_json,
    })
    .to_string();

    d.kernel.json.insert(Slot::LoginPoll, Ok(poll_json));
    d.event(Event::Tick);
    assert_eq!(
        d.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );

    let shown = d.rows().join("\n");
    assert!(
        shown.contains("GLM-5.4"),
        "RED-05: expected login page to show platform display_name:\n{shown}"
    );
    assert!(shown.contains("Kimi K3.2 Flash"), "{shown}");
    assert!(shown.contains("Hy4 flash"), "{shown}");
    assert!(shown.contains("glm-5.3"), "{shown}");
    assert!(shown.contains("hy4"), "{shown}");
    assert!(!shown.contains("kimi-k3.2-flash"), "{shown}");

    let dialog = d.state.metask_dialog.as_ref().unwrap();
    assert_eq!(
        model_ids(&dialog.picker),
        vec!["glm-5.4", "glm-5.3", "hy4-flash", "hy4", "kimi-k3.2-flash"]
    );

    d.event(Event::Paste("kimi-k3.2".into()));
    let filtered = d.rows().join("\n");
    assert!(filtered.contains("Kimi K3.2 Flash"), "{filtered}");
    assert!(filtered.contains("1 match"), "{filtered}");

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    let complete_calls: Vec<String> = d
        .kernel
        .calls
        .iter()
        .filter_map(|call| match call {
            Call::Json(Slot::LoginComplete, body) => Some(body.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(
        complete_calls,
        vec![
            r#"{"action":"store","effort":null,"model":"kimi-k3.2-flash"}"#.to_string(),
            r#"{"action":"finish"}"#.to_string(),
        ]
    );
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("kimi-k3.2-flash".to_string()),
            None
        )]
    );
}

#[test]
fn separator_free_compact_queries_rank_literal_first_and_respect_vendor_boundaries() {
    let items = vec![
        offer_json("m1", "metask", "gpt-6", "GPT-6", 400_000),
        offer_json(
            "m2",
            "metask",
            "kimi-k3.2-flash",
            "Kimi K3.2 Flash",
            1_048_576,
        ),
        offer_json("m3", "metask", "claude-opus-5", "Claude Opus 5", 200_000),
        offer_json(
            "m4",
            "metask",
            "claude-opus-4-6",
            "Claude Opus 4.6",
            200_000,
        ),
        offer_json(
            "m5",
            "metask",
            "claude-opus-4-5",
            "Claude Opus 4.5",
            200_000,
        ),
        offer_json("m6", "metask", "glm-5.4", "GLM-5.4", 1_000_000),
        offer_json("m7", "metask", "glm-4.5", "GLM-4.5", 200_000),
        offer_json("m8", "metask", "gpt-4-0613", "GPT-4 0613", 128_000),
        offer_json(
            "or1",
            "openrouter",
            "openai/gpt-6",
            "OpenAI: GPT-6",
            400_000,
        ),
        offer_json(
            "or2",
            "openrouter",
            "thirdparty/foo-gpt6",
            "ThirdParty: Foo GPT6",
            128_000,
        ),
        offer_json(
            "or3",
            "openrouter",
            "vendor/foo-opus5",
            "Vendor: Foo Opus5",
            128_000,
        ),
        offer_json(
            "or4",
            "openrouter",
            "anthropic/claude-opus-5",
            "Anthropic: Claude Opus 5",
            200_000,
        ),
        offer_json(
            "or5",
            "openrouter",
            "moonshotai/kimi-k3",
            "MoonshotAI: Kimi K3",
            262_144,
        ),
        offer_json(
            "or6",
            "openrouter",
            "z-ai/glm-5.4",
            "Z.ai: GLM 5.4",
            1_000_000,
        ),
        offer_json(
            "or7",
            "openrouter",
            "vendor/glm-54",
            "Vendor: GLM 54",
            128_000,
        ),
        offer_json(
            "or8",
            "openrouter",
            "google/gemini-helium",
            "Google: Gemini Helium",
            1_000_000,
        ),
        offer_json(
            "or9",
            "openrouter",
            "~google/gemini-helium-latest",
            "Google: Gemini Helium Latest",
            1_000_000,
        ),
        offer_json(
            "or10",
            "openrouter",
            "meta/muse-glimmer-1.5",
            "Meta: Muse Glimmer 1.5",
            200_000,
        ),
        offer_json("or11", "openrouter", "foo-g/lm-1", "FooG: LM 1", 128_000),
        offer_json("or12", "openrouter", "x-ai/grok-3", "xAI: Grok 3", 200_000),
        offer_json(
            "or13",
            "openrouter",
            "custom/ic-claude-1",
            "Custom: IC Claude 1",
            128_000,
        ),
        offer_json(
            "or14",
            "openrouter",
            "custom/ai-grok-1",
            "Custom: AI Grok 1",
            128_000,
        ),
    ];
    let mut p = Picker::open(None, None);
    p.adopt(Ok(parse_offers(&offers_doc(&items))));

    p.on_paste("gpt6");
    assert_eq!(
        model_ids(&p),
        vec!["gpt-6", "thirdparty/foo-gpt6", "openai/gpt-6"],
        "RED-06: expected gpt6 compact match with literal before compact and no scattered noise"
    );
    assert_eq!(heading_order(&p), vec!["metask", "openrouter"]);

    p.on_key(Key::ClearFilter);
    p.on_paste("kimik3");
    assert_eq!(model_ids(&p), vec!["kimi-k3.2-flash", "moonshotai/kimi-k3"]);

    p.on_key(Key::ClearFilter);
    p.on_paste("opus5");
    assert_eq!(heading_order(&p), vec!["metask", "openrouter"]);
    assert_eq!(
        model_ids(&p),
        vec![
            "claude-opus-5",
            "vendor/foo-opus5",
            "anthropic/claude-opus-5",
        ]
    );

    p.on_key(Key::ClearFilter);
    p.on_paste("glm5");
    assert_eq!(
        model_ids(&p),
        vec!["glm-5.4", "z-ai/glm-5.4", "vendor/glm-54"]
    );

    p.on_key(Key::ClearFilter);
    p.on_paste("glm-5.4");
    assert_eq!(model_ids(&p), vec!["glm-5.4", "z-ai/glm-5.4"]);

    p.on_key(Key::ClearFilter);
    p.on_paste("opus46");
    assert_eq!(model_ids(&p), vec!["claude-opus-4-6"]);

    p.on_key(Key::ClearFilter);
    p.on_paste("zai/glm5");
    assert_eq!(model_ids(&p), vec!["z-ai/glm-5.4"]);

    p.on_key(Key::ClearFilter);
    p.on_paste("glm");
    assert_eq!(
        model_ids(&p),
        vec!["glm-5.4", "glm-4.5", "z-ai/glm-5.4", "vendor/glm-54"]
    );

    p.on_key(Key::ClearFilter);
    p.on_paste("icclaude");
    assert_eq!(model_ids(&p), vec!["custom/ic-claude-1"]);

    p.on_key(Key::ClearFilter);
    p.on_paste("aigrok");
    assert_eq!(model_ids(&p), vec!["custom/ai-grok-1"]);
}

#[test]
fn display_name_sanitization_and_login_duplicate_disambiguation() {
    let items = vec![
        offer_json("o1", "metask", "m-blank", "   \t ", 128_000),
        offer_json("o2", "metask", "m-ws", "  GLM\t5.4\nFast\r ", 128_000),
        offer_json("o3", "metask", "m-csi", "\x1b[31mEvil\x1b[0m", 128_000),
        offer_json("o4", "metask", "m-osc", "\x1b]52;c;YWJj\x07Safe", 128_000),
        offer_json("o5", "metask", "m-ctrl", "Clean\x00Name\x7f", 128_000),
        offer_json(
            "o6",
            "metask",
            "m-sep",
            "Line\u{2028}Break\u{2029}Here",
            128_000,
        ),
        offer_json(
            "o7",
            "metask",
            "m-ansi-blank",
            "\x1b[31m   \x1b[0m",
            128_000,
        ),
    ];
    let offers = parse_offers(&offers_doc(&items));
    assert_eq!(
        offers[0].display_name, "m-blank",
        "RED-07: expected whitespace-only display_name to fall back to raw model id"
    );
    assert_eq!(offers[1].display_name, "GLM 5.4 Fast");
    assert_eq!(offers[2].display_name, "Evil");
    assert_eq!(offers[3].display_name, "Safe");
    assert_eq!(offers[4].display_name, "CleanName");
    assert_eq!(offers[5].display_name, "Line Break Here");
    assert_eq!(offers[6].display_name, "m-ansi-blank");

    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[{"id":"metask","label":"Metask","aliases":[],"key":null,"oauth":true,"oauth_support":"documented","key_grant":null,"key_setup":null,"methods":["device_code"]}]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.kernel.json.insert(Slot::LoginCancel, Ok("{}".into()));
    d.kernel.json.insert(
        Slot::LoginComplete,
        Ok(r#"{"replaced":"nothing_replaced","default_forgotten":false}"#.into()),
    );

    d.event(Event::Paste("/login metask".into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));

    let models_json = json!({
        "data": [
            {
                "id": "glm-5.4-cn",
                "display_name": "GLM-5.4",
                "max_input_tokens": 1_000_000,
                "capabilities": {"endpoints": {"messages": {"supported": true}, "chat_completions": {"supported": true}}}
            },
            {
                "id": "glm-5.4-global",
                "display_name": "\x1b[31mGLM-5.4\x1b[0m",
                "max_input_tokens": 1_000_000,
                "capabilities": {"endpoints": {"messages": {"supported": true}, "chat_completions": {"supported": true}}}
            },
            {
                "id": "hy4-blank",
                "display_name": "   \t ",
                "max_input_tokens": 1_048_576,
                "capabilities": {"endpoints": {"messages": {"supported": false}, "chat_completions": {"supported": true}}}
            },
            {
                "id": "kimi-k3-dirty",
                "display_name": "\x1b]52;c;YWJj\x07Kimi\tK3\nPro\x00\x7f",
                "max_input_tokens": 1_048_576,
                "capabilities": {"endpoints": {"messages": {"supported": true}, "chat_completions": {"supported": true}}}
            }
        ]
    })
    .to_string();

    let poll_json = json!({
        "state": "awaiting_completion",
        "transcript": "",
        "account": "dev@example.com",
        "models": [
            {"id": "glm-5.4-cn", "max_input_tokens": 1_000_000, "efforts": [], "effort_vocabulary": "neutral"},
            {"id": "glm-5.4-global", "max_input_tokens": 1_000_000, "efforts": [], "effort_vocabulary": "neutral"},
            {"id": "kimi-k3-dirty", "max_input_tokens": 1_048_576, "efforts": [], "effort_vocabulary": "neutral"}
        ],
        "models_json": models_json,
    })
    .to_string();

    d.kernel.json.insert(Slot::LoginPoll, Ok(poll_json));
    d.event(Event::Tick);
    assert_eq!(
        d.state.metask_dialog.as_ref().map(|m| m.stage),
        Some(Stage::ChooseModel)
    );

    let shown = d.rows().join("\n");
    assert!(shown.contains("GLM-5.4 (glm-5.4-cn)"), "{shown}");
    assert!(shown.contains("GLM-5.4 (glm-5.4-global)"), "{shown}");
    assert!(shown.contains("hy4-blank"), "{shown}");
    assert!(shown.contains("Kimi K3 Pro"), "{shown}");
    assert!(!shown.contains('\x1b'), "{shown}");
    assert!(!shown.contains('\x00'), "{shown}");
    assert!(!shown.contains('\x7f'), "{shown}");

    d.event(Event::Paste("glm-5.4-global".into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
    assert_eq!(
        d.kernel.rebinds,
        vec![(
            "metask".to_string(),
            Some("glm-5.4-global".to_string()),
            None
        )]
    );
}

#[test]
fn offscreen_folded_more_routes_and_whitespace_filter_status() {
    let mut folded_items = vec![
        offer_json("l1", "openrouter", "~a/m1", "Latest 1", 200_000),
        offer_json("l2", "openrouter", "~a/m2", "Latest 2", 200_000),
        offer_json("l3", "openrouter", "~a/m3", "Latest 3", 200_000),
        offer_json("l4", "openrouter", "~a/m4", "Latest 4", 200_000),
    ];
    for i in 0..44 {
        folded_items.push(offer_json(
            &format!("e{i}"),
            "openrouter",
            &format!("v/extra-{i}"),
            &format!("Extra {i}"),
            128_000,
        ));
    }
    let folded_offers = parse_offers(&offers_doc(&folded_items));
    let opts = view::model_picker::Options::standard(false, true);

    let mut p = Picker::open(Some("l1".into()), None);
    p.adopt(Ok(folded_offers.clone()));
    p.set_page_rows(3);

    l10n::with(Lang::ZhCn, || {
        let lines = render_text(&view::model_picker::lines_with(&p, 80, opts));
        assert!(
            lines
                .iter()
                .any(|l| l.contains("下面还有 2 个，另有 44 个已折叠")),
            "RED-08: expected folded-below status indicator:\n{}",
            lines.join("\n")
        );
    });
    l10n::with(Lang::En, || {
        let lines = render_text(&view::model_picker::lines_with(&p, 80, opts));
        assert!(
            lines.iter().any(|l| l.contains("2 more below, 44 folded")),
            "{lines:#?}"
        );
    });

    p.on_key(Key::Down);
    p.on_key(Key::Down);
    l10n::with(Lang::ZhCn, || {
        let lines = render_text(&view::model_picker::lines_with(&p, 80, opts));
        assert!(
            lines
                .iter()
                .any(|l| l.contains("上面还有 1 个 · 下面还有 1 个，另有 44 个已折叠")),
            "{lines:#?}"
        );
    });
    l10n::with(Lang::En, || {
        let lines = render_text(&view::model_picker::lines_with(&p, 80, opts));
        assert!(
            lines
                .iter()
                .any(|l| l.contains("1 more above · 1 more below, 44 folded")),
            "{lines:#?}"
        );
    });

    p.on_key(Key::Down);
    l10n::with(Lang::ZhCn, || {
        let lines = render_text(&view::model_picker::lines_with(&p, 80, opts));
        assert!(
            lines
                .iter()
                .any(|l| l.contains("上面还有 2 个 · 下面还有 44 个已折叠")),
            "{lines:#?}"
        );
        assert!(
            !lines.iter().any(|l| l.contains("下面还有 1 个")),
            "{lines:#?}"
        );
    });
    l10n::with(Lang::En, || {
        let lines = render_text(&view::model_picker::lines_with(&p, 80, opts));
        assert!(
            lines
                .iter()
                .any(|l| l.contains("2 more above · 44 folded below")),
            "{lines:#?}"
        );
        assert!(
            !lines.iter().any(|l| l.contains("1 more below")),
            "{lines:#?}"
        );
    });

    p.on_key(Key::Down);
    l10n::with(Lang::ZhCn, || {
        let lines = render_text(&view::model_picker::lines_with(&p, 80, opts));
        assert!(
            lines.iter().any(|l| l.contains("上面还有 3 个")),
            "{lines:#?}"
        );
        assert!(!lines.iter().any(|l| l.contains("下面还有")), "{lines:#?}");
    });

    let mut p_more_only = Picker::open(Some("l1".into()), None);
    p_more_only.adopt(Ok(folded_offers));
    p_more_only.set_page_rows(5);
    l10n::with(Lang::ZhCn, || {
        let lines = render_text(&view::model_picker::lines_with(&p_more_only, 80, opts));
        assert!(
            lines.iter().any(|l| l.contains("下面还有 44 个已折叠")),
            "{lines:#?}"
        );
    });
    l10n::with(Lang::En, || {
        let lines = render_text(&view::model_picker::lines_with(&p_more_only, 80, opts));
        assert!(
            lines.iter().any(|l| l.contains("44 folded below")),
            "{lines:#?}"
        );
    });

    let routed_items = vec![
        offer_json("r1", "kimi-code", "kimi-k3", "Kimi K3", 262_144),
        routed_offer_json("r2a", "kimi-code", "cn", "kimi-k3.1", "Kimi K3.1", 262_144),
        routed_offer_json(
            "r2b",
            "kimi-code",
            "global",
            "kimi-k3.1",
            "Kimi K3.1",
            262_144,
        ),
    ];
    let mut pr = Picker::open(Some("r1".into()), None);
    pr.adopt(Ok(parse_offers(&offers_doc(&routed_items))));
    pr.set_page_rows(3);

    pr.on_key(Key::Down);
    l10n::with(Lang::En, || {
        let lines = render_text(&view::model_picker::lines_with(&pr, 80, opts));
        assert!(
            lines.iter().any(|l| l.contains("2 more routes below")),
            "{lines:#?}"
        );
    });
    l10n::with(Lang::ZhCn, || {
        let lines = render_text(&view::model_picker::lines_with(&pr, 80, opts));
        assert!(
            lines.iter().any(|l| l.contains("下面还有 2 条线路")),
            "{lines:#?}"
        );
    });

    pr.on_key(Key::Down);
    l10n::with(Lang::En, || {
        let lines = render_text(&view::model_picker::lines_with(&pr, 80, opts));
        assert!(
            lines
                .iter()
                .any(|l| l.contains("1 more above · 1 more route below")),
            "{lines:#?}"
        );
    });
    l10n::with(Lang::ZhCn, || {
        let lines = render_text(&view::model_picker::lines_with(&pr, 80, opts));
        assert!(
            lines
                .iter()
                .any(|l| l.contains("上面还有 1 个 · 下面还有 1 条线路")),
            "{lines:#?}"
        );
    });

    pr.on_key(Key::Down);
    l10n::with(Lang::En, || {
        let lines = render_text(&view::model_picker::lines_with(&pr, 80, opts));
        assert!(
            lines.iter().any(|l| l.contains("2 more above")),
            "{lines:#?}"
        );
        assert!(!lines.iter().any(|l| l.contains("below")), "{lines:#?}");
    });

    let mut pw = Picker::open(Some("r1".into()), None);
    pw.adopt(Ok(parse_offers(&offers_doc(&routed_items))));
    pw.set_page_rows(6);
    pw.on_paste("   ");
    l10n::with(Lang::En, || {
        let lines = render_text(&view::model_picker::lines_with(&pw, 80, opts));
        assert!(
            !lines.iter().any(|l| l.contains("match")),
            "whitespace-only filter must hide match badge:\n{}",
            lines.join("\n")
        );
        assert!(
            lines.iter().any(|l| l.contains("esc clear")),
            "whitespace-only filter must keep esc clear:\n{}",
            lines.join("\n")
        );
    });
    l10n::with(Lang::ZhCn, || {
        let lines = render_text(&view::model_picker::lines_with(&pw, 80, opts));
        assert!(
            !lines.iter().any(|l| l.contains("个结果")),
            "whitespace-only filter must hide ZH match badge:\n{}",
            lines.join("\n")
        );
        assert!(
            lines.iter().any(|l| l.contains("esc 清空")),
            "whitespace-only filter must keep ZH esc clear:\n{}",
            lines.join("\n")
        );
    });
    assert_eq!(pw.on_key(Key::Escape), Outcome::Redraw);
    assert!(pw.filter.is_empty());
}

#[test]
fn five_hundred_model_catalog_filters_accurately_across_keystrokes() {
    let mut items: Vec<String> = Vec::with_capacity(500);

    items.push(offer_json(
        "or-latest-1",
        "openrouter",
        "~z-ai/glm-5.4",
        "Z.ai: GLM 5.4",
        1_000_000,
    ));
    items.push(offer_json(
        "or-latest-2",
        "openrouter",
        "~anthropic/claude-opus-5",
        "Anthropic: Claude Opus 5",
        200_000,
    ));
    items.push(offer_json(
        "or-latest-3",
        "openrouter",
        "~openai/gpt-6",
        "OpenAI: GPT-6",
        400_000,
    ));
    items.push(offer_json(
        "or-gpt6-lit",
        "openrouter",
        "thirdparty/foo-gpt6",
        "ThirdParty: Foo GPT6",
        128_000,
    ));
    items.push(offer_json(
        "or-gpt6-noise",
        "openrouter",
        "openai/gpt-4-0613",
        "OpenAI: GPT-4 0613",
        128_000,
    ));
    items.push(offer_json(
        "or-glm-2",
        "openrouter",
        "z-ai/glm-4.6",
        "Z.ai: GLM 4.6",
        200_000,
    ));
    items.push(offer_json(
        "or-glm-trap-1",
        "openrouter",
        "foo-g/lm-1",
        "FooG: LM 1",
        128_000,
    ));
    items.push(offer_json(
        "or-glm-trap-2",
        "openrouter",
        "meta/muse-glimmer-1.5",
        "Meta: Muse Glimmer 1.5",
        200_000,
    ));
    items.push(offer_json(
        "or-glm-trap-3",
        "openrouter",
        "google/gemini-3.8-flash",
        "Google: Gemini 3.8 Flash",
        1_000_000,
    ));
    items.push(offer_json(
        "or-opus-2",
        "openrouter",
        "anthropic/claude-opus-4-5",
        "Anthropic: Claude Opus 4.5",
        200_000,
    ));
    items.push(offer_json(
        "or-kimi",
        "openrouter",
        "moonshotai/kimi-k3",
        "MoonshotAI: Kimi K3",
        262_144,
    ));
    items.push(offer_json(
        "or-rare",
        "openrouter",
        "openrouter/r-alpha-r-echo-x-y-z",
        "OpenRouter: Rare Echo",
        128_000,
    ));
    for i in 0..6 {
        items.push(offer_json(
            &format!("or-alias-{i}"),
            "openrouter",
            &format!("~vendor/alias-{i}"),
            &format!("Vendor: Alias {i}"),
            128_000,
        ));
    }
    for i in 0..50 {
        items.push(offer_json(
            &format!("or-gem-{i:02}"),
            "openrouter",
            &format!("google/gemini-bulk-{i:02}"),
            &format!("Google: Gemini Bulk {i:02}"),
            128_000,
        ));
    }
    for i in 0..400 {
        items.push(offer_json(
            &format!("or-bulk-{i:03}"),
            "openrouter",
            &format!("catalog/node-{i:03}"),
            &format!("Catalog: Node {i:03}"),
            128_000,
        ));
    }

    items.push(offer_json(
        "ds-active",
        "deepseek",
        "deepseek-v4-pro",
        "DeepSeek V4 Pro",
        1_048_576,
    ));
    items.push(offer_json(
        "ds-2",
        "deepseek",
        "deepseek-v4-chat",
        "DeepSeek V4 Chat",
        1_048_576,
    ));
    items.push(offer_json(
        "ds-3",
        "deepseek",
        "deepseek-r2",
        "DeepSeek R2",
        1_048_576,
    ));
    items.push(offer_json(
        "ds-4",
        "deepseek",
        "deepseek-r2-lite",
        "DeepSeek R2 Lite",
        1_048_576,
    ));

    items.push(offer_json(
        "an-1",
        "anthropic",
        "claude-opus-5",
        "Claude Opus 5",
        200_000,
    ));
    items.push(offer_json(
        "an-2",
        "anthropic",
        "claude-sonnet-4-6",
        "Claude Sonnet 4.6",
        200_000,
    ));
    items.push(offer_json(
        "an-3",
        "anthropic",
        "claude-haiku-4-5",
        "Claude Haiku 4.5",
        200_000,
    ));
    items.push(offer_json(
        "an-4",
        "anthropic",
        "claude-sonnet-4",
        "Claude Sonnet 4",
        200_000,
    ));

    items.push(offer_json("oa-1", "openai", "gpt-6", "GPT-6", 400_000));
    items.push(offer_json(
        "oa-2",
        "openai",
        "gpt-4-0613",
        "GPT-4 0613",
        128_000,
    ));
    items.push(offer_json("oa-3", "openai", "o3-pro", "o3 Pro", 200_000));
    items.push(offer_json(
        "oa-4",
        "openai",
        "gpt-5-mini",
        "GPT-5 Mini",
        200_000,
    ));

    items.push(routed_offer_json(
        "kc-1a",
        "kimi-code",
        "cn",
        "kimi-k3",
        "Kimi K3",
        262_144,
    ));
    items.push(routed_offer_json(
        "kc-1b",
        "kimi-code",
        "global",
        "kimi-k3",
        "Kimi K3",
        262_144,
    ));
    items.push(offer_json(
        "kc-2",
        "kimi-code",
        "kimi-k2.5",
        "Kimi K2.5",
        262_144,
    ));
    items.push(offer_json(
        "kc-3",
        "kimi-code",
        "kimi-k2-turbo",
        "Kimi K2 Turbo",
        262_144,
    ));

    items.push(offer_json(
        "m-ds-1",
        "metask",
        "DeepSeek-V4.1-Flash-1001",
        "DeepSeek V4.1 1001",
        1_048_576,
    ));
    items.push(offer_json(
        "m-ds-2",
        "metask",
        "DeepSeek-V4.1-Flash-1214",
        "DeepSeek V4.1 1214",
        1_048_576,
    ));
    items.push(offer_json(
        "m-glm-1", "metask", "glm-5.3", "GLM-5.3", 1_000_000,
    ));
    items.push(offer_json(
        "m-glm-2", "metask", "glm-5.4", "GLM-5.4", 1_000_000,
    ));
    items.push(offer_json("m-gpt-1", "metask", "gpt-6", "GPT-6", 400_000));
    items.push(offer_json(
        "m-gpt-2",
        "metask",
        "gpt-4-0613",
        "GPT-4 0613",
        128_000,
    ));
    items.push(offer_json(
        "m-gpt-3",
        "metask",
        "gpt-2-1214",
        "GPT-2 1214",
        128_000,
    ));
    items.push(offer_json(
        "m-gpt-4",
        "metask",
        "gpt-2-20250929",
        "GPT-2 20250929",
        128_000,
    ));
    items.push(offer_json(
        "m-claude-1",
        "metask",
        "claude-opus-4-5-20250929",
        "Claude Opus 4.5 Sep",
        200_000,
    ));
    items.push(offer_json(
        "m-claude-2",
        "metask",
        "claude-opus-4-5-20251101",
        "Claude Opus 4.5 Nov",
        200_000,
    ));
    items.push(offer_json(
        "m-claude-3",
        "metask",
        "claude-opus-5",
        "Claude Opus 5",
        200_000,
    ));
    items.push(offer_json(
        "m-kimi-1",
        "metask",
        "kimi-k3-250929",
        "Kimi K3 Sep",
        262_144,
    ));
    items.push(offer_json(
        "m-kimi-2",
        "metask",
        "kimi-k3-251101",
        "Kimi K3 Nov",
        262_144,
    ));
    items.push(offer_json(
        "m-kimi-3",
        "metask",
        "kimi-k3.2-flash",
        "Kimi K3.2 Flash",
        1_048_576,
    ));
    items.push(offer_json(
        "m-rare",
        "metask",
        "metask-r-alpha-r-echo-x-y-z",
        "Metask Rare Echo",
        128_000,
    ));
    items.push(offer_json(
        "m-unk",
        "metask",
        "custom-zeta-1",
        "Custom Zeta 1",
        128_000,
    ));

    assert_eq!(items.len(), 500);

    let mut p = Picker::open(Some("ds-active".into()), None);
    p.adopt(Ok(parse_offers(&offers_doc(&items))));

    assert_eq!(
        heading_order(&p),
        vec![
            "metask",
            "deepseek",
            "openrouter",
            "anthropic",
            "openai",
            "kimi-code",
        ],
        "RED-09: expected 500-model catalog with metask first and active provider second"
    );
    assert!(p.rows().iter().any(|row| matches!(
        row,
        Row::More {
            hidden: 459,
            open: false,
            ..
        }
    )));

    let metask_models: Vec<String> = p
        .rows()
        .iter()
        .filter_map(|row| match row {
            Row::Model { offer, .. } if p.offers[*offer].provider == "metask" => {
                Some(p.offers[*offer].model.clone())
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        metask_models,
        vec![
            "DeepSeek-V4.1-Flash-1001",
            "DeepSeek-V4.1-Flash-1214",
            "glm-5.4",
            "glm-5.3",
            "gpt-6",
            "gpt-4-0613",
            "gpt-2-1214",
            "gpt-2-20250929",
            "claude-opus-5",
            "claude-opus-4-5-20251101",
            "claude-opus-4-5-20250929",
            "kimi-k3.2-flash",
            "kimi-k3-251101",
            "kimi-k3-250929",
            "metask-r-alpha-r-echo-x-y-z",
            "custom-zeta-1",
        ]
    );

    p.on_key(Key::Char('g'));
    p.on_key(Key::Char('l'));
    p.on_key(Key::Char('m'));
    assert_eq!(heading_order(&p), vec!["metask", "openrouter"]);
    assert_eq!(p.match_count(), 4);
    assert_eq!(
        model_ids(&p),
        vec!["glm-5.4", "glm-5.3", "~z-ai/glm-5.4", "z-ai/glm-4.6"]
    );

    p.on_key(Key::Backspace);
    p.on_key(Key::Backspace);
    p.on_key(Key::Char('p'));
    p.on_key(Key::Char('t'));
    p.on_key(Key::Char('6'));
    assert_eq!(heading_order(&p), vec!["metask", "openrouter", "openai"]);
    assert_eq!(p.match_count(), 4);
    assert_eq!(
        model_ids(&p),
        vec!["gpt-6", "thirdparty/foo-gpt6", "~openai/gpt-6", "gpt-6"]
    );

    p.on_key(Key::ClearFilter);
    p.on_paste("opus 5");
    assert_eq!(heading_order(&p), vec!["metask", "openrouter", "anthropic"]);
    assert_eq!(p.match_count(), 6);
    assert_eq!(
        model_ids(&p),
        vec![
            "claude-opus-5",
            "claude-opus-4-5-20251101",
            "claude-opus-4-5-20250929",
            "~anthropic/claude-opus-5",
            "anthropic/claude-opus-4-5",
            "claude-opus-5",
        ]
    );

    p.on_key(Key::ClearFilter);
    p.on_paste("kimik3");
    assert_eq!(heading_order(&p), vec!["metask", "openrouter", "kimi-code"]);
    assert_eq!(p.match_count(), 5);
    assert_eq!(
        model_ids(&p),
        vec![
            "kimi-k3.2-flash",
            "kimi-k3-251101",
            "kimi-k3-250929",
            "moonshotai/kimi-k3",
            "kimi-k3",
        ]
    );
    for _ in 0..4 {
        p.on_key(Key::Down);
    }
    let routes: Vec<String> = p
        .rows()
        .iter()
        .filter_map(|row| match row {
            Row::Route { offer, .. } => p.offers[*offer].region.clone(),
            _ => None,
        })
        .collect();
    assert_eq!(routes, vec!["cn", "global"]);

    p.on_key(Key::ClearFilter);
    p.on_paste("rarexyz");
    assert_eq!(heading_order(&p), vec!["metask", "openrouter"]);
    assert_eq!(p.match_count(), 2);
    assert_eq!(
        model_ids(&p),
        vec![
            "metask-r-alpha-r-echo-x-y-z",
            "openrouter/r-alpha-r-echo-x-y-z",
        ]
    );

    p.on_key(Key::ClearFilter);
    assert_eq!(
        heading_order(&p),
        vec![
            "metask",
            "deepseek",
            "openrouter",
            "anthropic",
            "openai",
            "kimi-code",
        ]
    );
}
