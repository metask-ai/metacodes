mod common;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::model_picker::Key;
use metacodes_tui::app::model_picker::Outcome;
use metacodes_tui::app::model_picker::Picker;
use metacodes_tui::app::model_picker::Row;
use metacodes_tui::app::model_picker::Scope;
use metacodes_tui::app::model_picker::matches;
use metacodes_tui::app::model_picker::nearest_level;
use metacodes_tui::app::model_picker::parse_offers;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::view;

const SEVEN: &str = r#"[{"id":"reasoning_effort","label":"Reasoning effort","kind":"enumeration","values":["none","minimal","low","medium","high","xhigh","max"]}]"#;
const FOUR: &str = r#"[{"id":"reasoning_effort","label":"Reasoning effort","kind":"enumeration","values":["low","medium","high","max"],"warning":"max costs more"}]"#;

fn offer(
    id: &str,
    provider: &str,
    channel: &str,
    model: &str,
    name: &str,
    controls: &str,
) -> String {
    format!(
        r#"{{"offer_id":"{id}","offer_revision":3,"provider":"{provider}","channel":"{channel}","model":"{model}","display_name":"{name}","protocol":"openai_chat","region":"{channel}","limits":{{"context_window":200000}},"controls":{controls}}}"#
    )
}

fn catalog() -> String {
    let offers = [
        offer(
            "o1",
            "openrouter",
            "main",
            "google/gemini-3",
            "Gemini 3",
            "[]",
        ),
        offer(
            "o2",
            "openrouter",
            "main",
            "deepseek/v4",
            "DeepSeek V4",
            FOUR,
        ),
        offer("m1", "metask", "cn", "glm-5", "GLM-5", SEVEN),
        offer("m2", "metask", "global", "glm-5", "GLM-5", SEVEN),
        offer(
            "m3",
            "metask",
            "cn",
            "claude-sonnet-5",
            "Claude Sonnet 5",
            FOUR,
        ),
    ];
    format!(r#"{{"offers":[{}]}}"#, offers.join(","))
}

fn picker(current: Option<&str>) -> Picker {
    let mut p = Picker::open(current.map(str::to_string), None);
    p.adopt(Ok(parse_offers(&catalog())));
    p
}

fn labels(p: &Picker) -> Vec<String> {
    labels_long(p)
}

fn text(lines: &[ratatui::text::Line<'_>]) -> Vec<String> {
    lines
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

#[test]
fn models_group_by_canonical_id_under_their_provider_with_the_one_in_use_first() {
    let p = picker(Some("m2"));
    assert_eq!(
        labels(&p),
        vec![
            "# metask",
            "GLM-5 x2",
            "  - cn",
            "  - global",
            "Claude Sonnet 5 x1",
            "# openrouter",
            "Gemini 3 x1",
            "DeepSeek V4 x1",
        ]
    );
    assert_eq!(p.cursor, 1, "the picker opens on the model in use");
    assert_eq!(
        p.focused_offer().unwrap().offer_id,
        "m2",
        "Enter keeps the route in use"
    );
}

#[test]
fn the_cursor_skips_headings_and_lists_routes_only_for_the_model_it_is_on() {
    let mut p = picker(None);
    assert_eq!(labels(&p)[1], "Gemini 3 x1");
    assert_eq!(p.cursor, 1);
    assert_eq!(p.on_key(Key::Down), Outcome::Redraw);
    assert_eq!(p.on_key(Key::Down), Outcome::Redraw);
    assert_eq!(labels(&p)[p.cursor], "GLM-5 x2");
    assert_eq!(labels(&p)[p.cursor + 1], "  - cn");
    p.on_key(Key::Down);
    assert_eq!(labels(&p)[p.cursor], "  - cn");
    p.on_key(Key::Down);
    p.on_key(Key::Down);
    assert_eq!(labels(&p)[p.cursor], "Claude Sonnet 5 x1");
    assert!(
        !labels(&p).iter().any(|l| l.starts_with("  - ")),
        "{:?}",
        labels(&p)
    );
    p.on_key(Key::Down);
    assert_eq!(
        labels(&p)[p.cursor],
        "Gemini 3 x1",
        "the list wraps past the last row"
    );
    p.on_key(Key::End);
    assert_eq!(labels(&p)[p.cursor], "Claude Sonnet 5 x1");
    p.on_key(Key::Home);
    assert_eq!(labels(&p)[p.cursor], "Gemini 3 x1");
}

#[test]
fn typing_filters_whole_matches_first_and_esc_clears_before_closing() {
    let mut p = picker(Some("o1"));
    for c in "glm".chars() {
        p.on_key(Key::Char(c));
    }
    assert_eq!(
        labels(&p),
        vec![
            "# metask",
            "GLM-5 x2",
            "  - cn",
            "  - global",
            "# openrouter",
            "Gemini 3 x1"
        ],
        "google/gemini holds g, l, m in order and comes after the whole match"
    );
    p.on_key(Key::Backspace);
    p.on_key(Key::Backspace);
    p.on_key(Key::Char('e'));
    let shown = labels(&p);
    assert_eq!(shown[0], "# openrouter", "{shown:?}");
    assert_eq!(p.on_key(Key::Escape), Outcome::Redraw);
    assert!(p.filter.is_empty());
    assert_eq!(p.on_key(Key::Escape), Outcome::Closed);
    assert!(matches("g46", "GLM-4.6"));
    assert!(!matches("x", "GLM"));
}

#[test]
fn arrows_walk_the_reasoning_level_and_routes_show_the_nearest_they_take() {
    let mut p = picker(Some("m1"));
    let spec = p.focused_offer().unwrap().controls[0].clone();
    assert_eq!(
        p.effective_value(&spec),
        None,
        "unset sits before the first value"
    );
    assert_eq!(p.on_key(Key::Left), Outcome::Ignored);
    for _ in 0..6 {
        p.on_key(Key::Right);
    }
    assert_eq!(p.effective_value(&spec), Some("xhigh"));
    p.on_key(Key::Down);
    p.on_key(Key::Down);
    p.on_key(Key::Down);
    let sonnet = p.focused_offer().unwrap().clone();
    assert_eq!(sonnet.display_name, "Claude Sonnet 5");
    assert_eq!(
        p.effective_value(&sonnet.controls[0]),
        Some("max"),
        "xhigh and max are one level"
    );
    assert_eq!(p.wanted_instead(&sonnet.controls[0]), None);
    let lines = text(&view::model_picker::lines(&p, 120, false));
    assert!(
        lines
            .iter()
            .any(|l| l.ends_with("[max]  ←/→  max costs more")),
        "{lines:#?}"
    );
    let Outcome::Commit(commit) = p.on_key(Key::Enter) else {
        panic!("enter commits");
    };
    assert_eq!(commit.offer_id, "m3");
    assert_eq!(commit.revision, 3);
    assert_eq!(
        commit.controls,
        vec![("reasoning_effort".into(), "max".into())]
    );
    let four = vec![
        "low".to_string(),
        "medium".into(),
        "high".into(),
        "max".into(),
    ];
    assert_eq!(nearest_level(&four, "minimal"), Some("low"));
    assert_eq!(nearest_level(&four, "none"), Some("low"));
    let gap = vec!["low".to_string(), "high".into()];
    assert_eq!(
        nearest_level(&gap, "medium"),
        Some("low"),
        "a tie goes to the lower level"
    );
}

#[test]
fn tab_cycles_the_scope_and_the_key_line_shows_it() {
    let mut p = picker(None);
    assert_eq!(p.scope, Scope::Session);
    let lines = text(&view::model_picker::lines(&p, 100, false));
    assert_eq!(lines[0], "  Model  / type to filter");
    assert_eq!(
        lines.last().unwrap(),
        &format!(
            "  enter apply to [this session] · tab scope · esc cancel{}1/4",
            " ".repeat(40)
        )
    );
    p.on_key(Key::CycleScope);
    assert_eq!(p.scope, Scope::Global);
    let lines = text(&view::model_picker::lines(&p, 100, false));
    assert_eq!(
        lines.last().unwrap(),
        &format!(
            "  enter apply to [from now on] · tab scope · esc cancel{}1/4",
            " ".repeat(41)
        )
    );
    p.on_key(Key::CycleScope);
    assert_eq!(p.scope, Scope::Once);
    let narrow = text(&view::model_picker::lines(&p, 40, false));
    let keys = narrow
        .iter()
        .position(|l| l.starts_with("  enter apply to"))
        .unwrap();
    assert_eq!(narrow[keys], "  enter apply to [this turn]");
    assert_eq!(
        narrow[keys + 1],
        format!("  · tab scope · esc cancel{}1/4", " ".repeat(10))
    );
    assert!(
        narrow.iter().all(|l| l.chars().count() <= 39),
        "{narrow:#?}"
    );
    p.on_key(Key::CycleScope);
    assert_eq!(p.scope, Scope::Session);
}

#[test]
fn the_picker_draws_rows_controls_and_keys() {
    let mut p = picker(Some("m1"));
    p.on_key(Key::Right);
    p.on_key(Key::Right);
    p.on_key(Key::Right);
    let lines = text(&view::model_picker::lines(&p, 80, false));
    assert_eq!(lines[0], "  Model  / type to filter");
    assert_eq!(lines[1], "  metask");
    assert!(lines[2].starts_with("  >* GLM-5"), "{lines:#?}");
    assert!(lines[2].ends_with("  200K"), "{lines:#?}");
    assert_eq!(lines[3], "   *   ├ cn");
    assert_eq!(lines[4], "       └ global");
    let controls = lines
        .iter()
        .position(|l| l.starts_with("  Reasoning effort"))
        .unwrap();
    assert!(
        lines[controls].contains("default   none   minimal  [low]"),
        "{lines:#?}"
    );
    assert_eq!(lines[controls + 1], "                     max   ←/→");
    assert_eq!(controls + 3, lines.len(), "{lines:#?}");
    assert_eq!(
        lines.last().unwrap(),
        &format!(
            "  enter apply to [this session] · tab scope · esc cancel{}1/6",
            " ".repeat(20)
        )
    );
    let replying = text(&view::model_picker::lines(&p, 80, true));
    assert_eq!(replying.len(), lines.len() + 1);
    assert_eq!(
        replying.last().unwrap(),
        "  a change takes effect on the next turn"
    );
    for _ in 0..4 {
        p.on_key(Key::Down);
    }
    assert_eq!(p.focused_offer().unwrap().offer_id, "o1");
    let lines = text(&view::model_picker::lines(&p, 80, false));
    assert!(
        lines.iter().any(|l| l == "  Reasoning effort   —"),
        "{lines:#?}"
    );
}

#[test]
fn a_long_list_pages_and_says_where_the_cursor_is() {
    let mut p = picker(None);
    p.set_page_rows(4);
    let lines = text(&view::model_picker::lines(&p, 80, false));
    let keys = lines.last().unwrap();
    assert!(
        keys.starts_with("  enter apply to [this session] · tab scope · esc cancel  "),
        "{lines:#?}"
    );
    assert!(keys.ends_with(" 1/4"), "{keys}");
    assert_eq!(keys.chars().count(), 79);
    p.on_key(Key::PageDown);
    assert_eq!(labels(&p)[p.cursor], "GLM-5 x2");
    assert!(p.window_top > 0);
    let lines = text(&view::model_picker::lines(&p, 80, false));
    assert!(lines.last().unwrap().ends_with(" 3/6"), "{lines:#?}");
}

fn sited(id: &str, provider: &str, channel: &str, region: &str, model: &str) -> String {
    let region = if region.is_empty() {
        "null".to_string()
    } else {
        format!(r#""{region}""#)
    };
    format!(
        r#"{{"offer_id":"{id}","offer_revision":1,"provider":"{provider}","channel":"{channel}","model":"{model}","display_name":"{model}","protocol":"openai_chat","region":{region},"limits":{{"context_window":262144}},"controls":[]}}"#
    )
}

#[test]
fn routes_open_only_where_the_site_differs_and_a_site_shows_its_route_in_use() {
    let offers = [
        sited("d1", "deepseek", "default", "", "deepseek-v4-pro"),
        sited("d2", "deepseek", "anthropic", "", "deepseek-v4-pro"),
        sited("k1", "kimi", "cn-openai", "cn", "kimi-k3"),
        sited("k2", "kimi", "cn-anthropic", "cn", "kimi-k3"),
        sited("k3", "kimi", "global-openai", "global", "kimi-k3"),
    ];
    let json = format!(r#"{{"offers":[{}]}}"#, offers.join(","));
    let mut p = Picker::open(Some("d2".into()), None);
    p.adopt(Ok(parse_offers(&json)));
    assert_eq!(
        labels(&p),
        vec!["# deepseek", "deepseek-v4-pro x2", "# kimi", "kimi-k3 x3"],
        "routes that differ only in protocol stay folded"
    );
    assert_eq!(p.focused_offer().unwrap().offer_id, "d2");
    let mut p = Picker::open(Some("k2".into()), None);
    p.adopt(Ok(parse_offers(&json)));
    assert_eq!(
        labels(&p),
        vec![
            "# kimi",
            "kimi-k3 x3",
            "  - cn-anthropic",
            "  - global-openai",
            "# deepseek",
            "deepseek-v4-pro x2",
        ],
        "one route per site, the one in use where there is one"
    );
    let lines = text(&view::model_picker::lines(&p, 80, false));
    assert_eq!(lines[3], "   *   ├ cn");
    assert_eq!(lines[4], "       └ global");
}

#[test]
fn ctrl_o_opens_the_picker_mid_reply_and_a_commit_takes_the_next_turn() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant working\nend\n", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.kernel.offer_in_use = Some("o1".into());
    d.state.offer_in_use = Some("o1".into());
    d.advance(2);
    assert!(d.state.is_generating());
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('o'),
        KeyModifiers::CONTROL,
    )));
    let p = d.state.picker.as_ref().expect("open");
    assert_eq!(p.focused_offer().unwrap().offer_id, "o1");
    let overlay = text(&view::overlay_lines(&d.state, 80).unwrap());
    assert!(overlay[0].starts_with("  Model"));
    d.event(key(KeyCode::Esc));
    assert!(d.state.picker.is_none(), "Esc closes the picker");
    assert!(
        d.state.is_generating(),
        "Esc in the picker does not interrupt"
    );
    d.kernel.preset = Some("work (from --preset)".into());
    d.state.info.preset = d.kernel.preset.clone();
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('o'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Paste("deep".into()));
    d.event(key(KeyCode::Tab));
    d.event(key(KeyCode::Enter));
    assert!(d.state.picker.is_none());
    assert_eq!(d.kernel.selections.len(), 1);
    assert_eq!(d.kernel.selections[0].offer_id, "o2");
    assert_eq!(d.kernel.selections[0].scope, Scope::Global);
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o2"));
    let last = d.state.transcript.cells().last().unwrap();
    assert_eq!(last.kind, CellKind::Notice);
    assert_eq!(last.text, "switched to DeepSeek V4 from now on");
    assert_eq!(d.state.info.preset, None);
    assert!(d.state.is_generating());
}

#[test]
fn slash_model_opens_the_picker_with_its_argument_as_the_filter() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.event(Event::Paste("/model sonnet".into()));
    d.event(key(KeyCode::Enter));
    let p = d.state.picker.as_ref().expect("open");
    assert_eq!(p.filter, "sonnet");
    assert_eq!(p.focused_offer().unwrap().offer_id, "m3");
    d.kernel.refuse_selection = Some("NoCredential".into());
    d.event(key(KeyCode::Enter));
    let p = d
        .state
        .picker
        .as_ref()
        .expect("a refused switch keeps the picker open");
    assert_eq!(
        p.notice.as_deref(),
        Some("switch failed (NoCredential); the previous route is still active")
    );
    let overlay = text(&view::overlay_lines(&d.state, 80).unwrap());
    assert!(overlay[1].starts_with("  switch failed"), "{overlay:#?}");
}

#[test]
fn an_unreadable_list_says_so() {
    let mut p = Picker::open(None, None);
    let lines = text(&view::model_picker::lines(&p, 80, false));
    assert!(lines[0].starts_with("  Model (loading)"), "{lines:#?}");
    p.adopt(Err("CoreError: offline".into()));
    let lines = text(&view::model_picker::lines(&p, 80, false));
    assert!(
        lines[0].starts_with("  Model (catalog unavailable)"),
        "{lines:#?}"
    );
    assert_eq!(lines[1], "  the model list could not be read");
    assert_eq!(lines[2], "  CoreError: offline");
    assert_eq!(lines[3], "  ctrl+r retry · esc cancel");
}

fn long_catalog() -> String {
    let mut offers = vec![offer("m1", "metask", "cn", "glm-5", "GLM-5", SEVEN)];
    offers.push(offer(
        "r0",
        "openrouter",
        "main",
        "~anthropic/claude-latest",
        "Anthropic: Claude (latest)",
        "[]",
    ));
    for i in 0..44 {
        let vendor = if i % 2 == 0 { "zhipu" } else { "anthropic" };
        offers.push(offer(
            &format!("r{}", i + 1),
            "openrouter",
            "main",
            &format!("{vendor}/m{i}"),
            &format!("M{i}"),
            "[]",
        ));
    }
    format!(r#"{{"offers":[{}]}}"#, offers.join(","))
}

#[test]
fn a_long_list_folds_behind_all_models_and_esc_closes_it_first() {
    let mut p = Picker::open(Some("m1".into()), None);
    p.set_page_rows(50);
    p.adopt(Ok(parse_offers(&long_catalog())));
    let shown = labels_long(&p);
    assert_eq!(
        shown[..4],
        [
            "# metask",
            "GLM-5 x1",
            "# openrouter",
            "Anthropic: Claude (latest) x1"
        ]
    );
    assert_eq!(shown[4], "more 44 closed");
    assert_eq!(shown.len(), 5);
    p.on_key(Key::End);
    assert_eq!(shown[p.cursor], "more 44 closed");
    let lines = text(&view::model_picker::lines(&p, 80, false));
    assert!(
        lines
            .iter()
            .any(|l| l.contains("All models · 44 more · enter to show")),
        "{lines:#?}"
    );
    p.on_key(Key::Enter);
    let open = labels_long(&p);
    assert_eq!(open[4], "more 44 open");
    assert_eq!(open[5], "vendor anthropic");
    assert_eq!(open[6], "M1 x1");
    assert!(open.contains(&"vendor zhipu".to_string()));
    assert_eq!(open.len(), 5 + 2 + 44);
    p.on_key(Key::Down);
    assert_eq!(open[p.cursor], "M1 x1", "the cursor steps over vendor rows");
    assert_eq!(p.on_key(Key::Escape), Outcome::Redraw);
    assert_eq!(labels_long(&p).len(), 5);
    assert_eq!(labels_long(&p)[p.cursor], "more 44 closed");
    assert_eq!(p.on_key(Key::Escape), Outcome::Closed);
}

#[test]
fn a_scrolled_window_keeps_its_provider_heading_on_top() {
    let mut p = Picker::open(Some("m1".into()), None);
    p.set_page_rows(6);
    p.adopt(Ok(parse_offers(&long_catalog())));
    p.on_key(Key::End);
    assert_eq!(p.on_key(Key::Enter), Outcome::Redraw);
    p.on_key(Key::End);
    let lines = text(&view::model_picker::lines(&p, 80, false));
    assert_eq!(lines[1], "  openrouter", "{lines:#?}");
}

fn labels_long(p: &Picker) -> Vec<String> {
    p.rows()
        .iter()
        .map(|row| match row {
            Row::Heading { offer } => format!("# {}", p.offers[*offer].provider),
            Row::Model { offer, count, .. } => {
                format!("{} x{count}", p.offers[*offer].display_name)
            }
            Row::Route { offer, .. } => format!("  - {}", p.offers[*offer].channel),
            Row::More { hidden, open, .. } => {
                format!("more {hidden} {}", if *open { "open" } else { "closed" })
            }
            Row::Vendor { offer } => format!(
                "vendor {}",
                p.offers[*offer].model.split('/').next().unwrap_or("")
            ),
        })
        .collect()
}

#[test]
fn a_window_reads_as_people_say_it() {
    use view::model_picker::compact_tokens;
    assert_eq!(compact_tokens(1_048_576), "1M");
    assert_eq!(compact_tokens(1_050_000), "1.1M");
    assert_eq!(compact_tokens(200_000), "200K");
    assert_eq!(compact_tokens(128_000), "128K");
    assert_eq!(compact_tokens(512), "512");
}

#[test]
fn a_commit_the_kernel_refuses_mid_reply_is_applied_when_the_reply_ends() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant working\nend\n", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.kernel.offer_in_use = Some("o1".into());
    d.state.offer_in_use = Some("o1".into());
    d.advance(2);
    assert!(d.state.is_generating());
    d.kernel.refuse_selection = Some("Busy".into());
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('o'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Paste("deep".into()));
    d.event(key(KeyCode::Enter));
    assert!(d.state.picker.is_none());
    assert!(d.kernel.selections.is_empty());
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o1"));
    assert!(d.state.queued_commit.is_some());
    d.kernel.refuse_selection = None;
    d.advance(1);
    assert!(!d.state.is_generating());
    assert_eq!(d.kernel.selections.len(), 1);
    assert_eq!(d.kernel.selections[0].offer_id, "o2");
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o2"));
    assert_eq!(
        d.state.transcript.cells().last().unwrap().text,
        "switched to DeepSeek V4 for this session"
    );
}

#[test]
fn the_end_of_a_reply_lets_the_host_put_a_one_turn_model_back_before_a_queued_commit() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant working\nend\n", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.kernel.offer_in_use = Some("o2".into());
    d.state.offer_in_use = Some("o2".into());
    d.kernel.restore_offer = Some("o1".into());
    d.advance(2);
    assert!(d.state.is_generating());
    assert_eq!(d.kernel.runs_finished, 0);
    d.advance(1);
    assert!(!d.state.is_generating());
    assert_eq!(d.kernel.runs_finished, 1);
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o1"));
    let end =
        metacodes_tui::kernel::RunEnd::new(metacodes_tui::kernel::RunOutcome::Completed, None);
    d.state.queued_commit = Some(metacodes_tui::app::model_picker::Commit {
        offer_id: "o2".into(),
        revision: 0,
        display_name: "x".into(),
        controls: Vec::new(),
        scope: Scope::Session,
        via: None,
    });
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::Kernel(metacodes_tui::kernel::KernelMsg::RunEnded(end)),
        now,
    );
    let finished = fx
        .iter()
        .position(|e| matches!(e, metacodes_tui::app::Effect::RunFinished))
        .expect("the host hears the reply ended");
    let commit = fx
        .iter()
        .position(|e| matches!(e, metacodes_tui::app::Effect::SelectOffer(_)))
        .expect("queued commit");
    assert!(finished < commit, "{fx:?}");
}

#[test]
fn ctrl_o_and_ctrl_r_refresh_the_list_in_the_background_and_keep_the_cursor() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    let flash = offer(
        "d1",
        "deepseek",
        "default",
        "deepseek-flash",
        "DeepSeek Flash",
        "[]",
    );
    let pro = offer(
        "d2",
        "deepseek",
        "default",
        "deepseek-pro",
        "DeepSeek Pro",
        "[]",
    );
    let deepseek_only = format!(r#"{{"offers":[{flash},{pro}]}}"#);
    let with_metask = format!(
        r#"{{"refresh":{{"provider":"metask","outcome":"listed"}},"offers":[{},{flash},{pro}]}}"#,
        offer("m9", "metask", "default", "glm-5", "GLM-5", "[]")
    );
    d.kernel.offers = Some(deepseek_only);
    d.kernel.refreshed_offers = Some(with_metask);
    d.kernel.offer_in_use = Some("d1".into());
    d.state.offer_in_use = Some("d1".into());
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('o'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.kernel.refreshes, 1);
    let p = d.state.picker.as_ref().expect("open");
    let shown = labels(p);
    assert!(shown.contains(&"# metask".to_string()), "{shown:?}");
    assert!(shown.contains(&"GLM-5 x1".to_string()), "{shown:?}");
    assert_eq!(p.focused_offer().unwrap().offer_id, "d1");
    d.event(key(KeyCode::Down));
    let p = d.state.picker.as_ref().expect("open");
    assert_eq!(p.focused_offer().unwrap().offer_id, "d2");
    d.kernel.refreshed_offers = Some(format!(
        r#"{{"refresh":{{"provider":"metask","outcome":"listed"}},"offers":[{},{},{flash},{pro}]}}"#,
        offer("m9", "metask", "default", "glm-5", "GLM-5", "[]"),
        offer("m8", "metask", "default", "kimi-k3", "Kimi K3", "[]")
    ));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.kernel.refreshes, 2);
    let p = d.state.picker.as_ref().expect("open");
    assert!(
        labels(p).contains(&"Kimi K3 x1".to_string()),
        "{:?}",
        labels(p)
    );
    assert_eq!(p.focused_offer().unwrap().offer_id, "d2");
    d.event(key(KeyCode::Esc));
    d.event(Event::Kernel(
        metacodes_tui::kernel::KernelMsg::OffersRefreshed {
            ask: metacodes_tui::kernel::OffersAsk(d.kernel.offers_asked),
            listed: Err("late".into()),
        },
    ));
    assert!(d.state.picker.is_none());
}

fn ctrl_o() -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char('o'), KeyModifiers::CONTROL))
}

#[test]
fn esc_leaves_a_kept_receipt_only_when_slash_model_opened_the_picker() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.state.offer_in_use = Some("m3".into());
    d.event(ctrl_o());
    d.event(key(KeyCode::Esc));
    assert!(d.state.picker.is_none());
    let kept = |d: &Driver| {
        d.state
            .transcript
            .cells()
            .iter()
            .filter(|c| c.text.starts_with("Kept model as"))
            .map(|c| c.text.clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(kept(&d), Vec::<String>::new());
    d.event(Event::Paste("/model".into()));
    d.event(key(KeyCode::Enter));
    d.event(key(KeyCode::Esc));
    assert!(d.state.picker.is_none());
    assert_eq!(kept(&d), vec!["Kept model as Claude Sonnet 5".to_string()]);
}

#[test]
fn opening_the_picker_again_within_a_minute_reuses_the_last_download() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.kernel.refreshed_offers = Some(refreshed("listed"));
    d.event(ctrl_o());
    assert_eq!(d.kernel.refreshes, 1);
    d.event(key(KeyCode::Esc));
    d.state.clock += std::time::Duration::from_secs(59);
    d.event(ctrl_o());
    assert_eq!(d.kernel.refreshes, 1);
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.kernel.refreshes, 2);
    d.event(key(KeyCode::Esc));
    d.state.clock += std::time::Duration::from_secs(59);
    d.event(ctrl_o());
    assert_eq!(d.kernel.refreshes, 2);
    d.event(key(KeyCode::Esc));
    d.state.clock += std::time::Duration::from_secs(2);
    d.event(ctrl_o());
    assert_eq!(d.kernel.refreshes, 3);
    d.event(key(KeyCode::Esc));
    let ctrl_r = || Event::Key(KeyEvent::new(KeyCode::Char('r'), KeyModifiers::CONTROL));
    for outcome in ["failed", "not_signed_in"] {
        d.kernel.refreshed_offers = Some(refreshed("listed"));
        d.event(ctrl_o());
        d.event(ctrl_r());
        d.kernel.refreshed_offers = Some(refreshed(outcome));
        let before = d.kernel.refreshes;
        d.event(ctrl_r());
        d.event(key(KeyCode::Esc));
        d.state.clock += std::time::Duration::from_secs(1);
        d.event(ctrl_o());
        assert_eq!(d.kernel.refreshes, before + 2, "{outcome}");
        d.event(key(KeyCode::Esc));
    }
}

fn refreshed(outcome: &str) -> String {
    catalog().replacen(
        "{",
        &format!(r#"{{"refresh":{{"provider":"metask","outcome":"{outcome}"}},"#),
        1,
    )
}

#[test]
fn only_providers_with_a_credential_are_listed() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.kernel.readiness =
        metacodes_tui::kernel::ReadinessCheck::Judged(metacodes_tui::kernel::Readiness {
            providers: vec!["metask".into()],
            local_config: Some("/state/.env".into()),
            ..Default::default()
        });
    d.event(Event::Paste("/model".into()));
    d.event(key(KeyCode::Enter));
    let p = d.state.picker.as_ref().expect("open");
    assert!(
        p.offers.iter().all(|o| o.provider == "metask"),
        "{:?}",
        p.offers
    );
    assert_eq!(p.offers.len(), 3);
    let overlay = text(&view::overlay_lines(&d.state, 80).unwrap()).join("\n");
    assert!(!overlay.contains("openrouter"), "{overlay}");
    assert!(!overlay.contains("Gemini 3"), "{overlay}");
}

#[test]
fn with_no_credential_anywhere_model_only_says_where_one_goes_and_keeps_the_input() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.kernel.readiness =
        metacodes_tui::kernel::ReadinessCheck::Judged(metacodes_tui::kernel::Readiness {
            providers: Vec::new(),
            local_config: Some("/state/.env".into()),
            ..Default::default()
        });
    d.event(Event::Paste("/model".into()));
    d.event(key(KeyCode::Enter));
    assert!(d.state.picker.is_none(), "no picker to get stuck in");
    let said: Vec<String> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Warning)
        .map(|c| c.text.clone())
        .collect();
    assert_eq!(
        said,
        vec!["No provider has a key or sign-in: /login, or configure /state/.env".to_string()]
    );
    d.event(Event::Paste("/login".into()));
    assert_eq!(d.state.composer.text(), "/login");
}

#[test]
fn an_unbound_session_gets_its_own_reminder_from_model() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.kernel.readiness =
        metacodes_tui::kernel::ReadinessCheck::Judged(metacodes_tui::kernel::Readiness {
            providers: Vec::new(),
            local_config: Some("/state/.env".into()),
            ..Default::default()
        });
    d.state.info.unbound =
        Some("No model is set up.\n  Sign in to Metask:            /login\n".into());
    d.event(Event::Paste("/model".into()));
    d.event(key(KeyCode::Enter));
    assert!(d.state.picker.is_none());
    let said: Vec<String> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Warning)
        .map(|c| c.text.clone())
        .collect();
    assert_eq!(
        said,
        vec![
            "No model is set up.".to_string(),
            "  Sign in to Metask:            /login".to_string()
        ]
    );
}

#[test]
fn a_kernel_that_does_not_judge_readiness_lists_everything() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.event(Event::Paste("/model".into()));
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.picker.as_ref().expect("open").offers.len(), 5);
}

fn kept_notices(d: &Driver) -> Vec<String> {
    d.state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.text.starts_with("Kept model"))
        .map(|c| c.text.clone())
        .collect()
}

fn open_and_close_model(d: &mut Driver) {
    d.event(Event::Paste("/model".into()));
    d.event(key(KeyCode::Enter));
    assert!(d.state.picker.is_some(), "the picker opened");
    d.event(key(KeyCode::Esc));
    assert!(d.state.picker.is_none());
}

#[test]
fn an_unbound_session_keeps_no_model_even_with_an_old_name() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.state.info.model = "old-model".into();
    d.state.info.unbound = Some("No model is set up.".into());
    open_and_close_model(&mut d);
    assert!(kept_notices(&d).is_empty(), "{:?}", kept_notices(&d));
    d.state.info.unbound = None;
    open_and_close_model(&mut d);
    assert_eq!(kept_notices(&d), ["Kept model as old-model"]);
}

#[test]
fn a_bound_session_with_no_model_name_keeps_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    let nameless = offer("e1", "openrouter", "main", "x/y", "", "[]");
    d.kernel.offers = Some(format!(r#"{{"offers":[{nameless}]}}"#));
    d.state.info.model = String::new();
    d.state.info.unbound = None;
    open_and_close_model(&mut d);
    assert!(kept_notices(&d).is_empty(), "{:?}", kept_notices(&d));
    d.state.info.model = "x/y".into();
    open_and_close_model(&mut d);
    assert_eq!(kept_notices(&d), ["Kept model as x/y"]);
}

fn ready(providers: &[&str]) -> metacodes_tui::kernel::ReadinessCheck {
    metacodes_tui::kernel::ReadinessCheck::Judged(metacodes_tui::kernel::Readiness {
        providers: providers.iter().map(|p| p.to_string()).collect(),
        local_config: Some("/state/.env".into()),
        ..Default::default()
    })
}

fn providers_shown(d: &Driver) -> Vec<String> {
    let mut shown: Vec<String> = d
        .state
        .picker
        .as_ref()
        .expect("open")
        .offers
        .iter()
        .map(|o| o.provider.clone())
        .collect();
    shown.sort();
    shown.dedup();
    shown
}

#[test]
fn a_failed_readiness_check_is_a_catalog_error_that_ctrl_r_retries() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.kernel.readiness =
        metacodes_tui::kernel::ReadinessCheck::Failed("provider list: offline".into());
    d.event(Event::Paste("/model".into()));
    d.event(key(KeyCode::Enter));
    let p = d.state.picker.as_ref().expect("still open, not a hint");
    assert!(
        p.offers.is_empty(),
        "nothing is taken as ready: {:?}",
        p.offers
    );
    let overlay = text(&view::overlay_lines(&d.state, 80).unwrap()).join("\n");
    assert!(overlay.contains("Model (catalog unavailable)"), "{overlay}");
    assert!(
        overlay.contains("could not tell which providers have a key: provider list: offline"),
        "{overlay}"
    );
    assert!(overlay.contains("ctrl+r retry · esc cancel"), "{overlay}");
    d.kernel.readiness = ready(&["openrouter"]);
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(providers_shown(&d), ["openrouter"]);
    let overlay = text(&view::overlay_lines(&d.state, 80).unwrap()).join("\n");
    assert!(!overlay.contains("catalog unavailable"), "{overlay}");
    assert!(!overlay.contains("ctrl+r retry"), "{overlay}");
}

#[test]
fn a_refresh_rereads_which_providers_have_a_key() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 30, dir.path());
    d.kernel.offers = Some(catalog());
    d.kernel.readiness = ready(&["openrouter"]);
    d.event(Event::Paste("/model".into()));
    d.event(key(KeyCode::Enter));
    assert_eq!(providers_shown(&d), ["openrouter"]);
    d.kernel.readiness = ready(&["metask", "openrouter"]);
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(providers_shown(&d), ["metask", "openrouter"]);
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::Key(KeyEvent::new(KeyCode::Char('r'), KeyModifiers::CONTROL)),
        now,
    );
    d.apply_effects(fx);
    d.kernel.readiness = ready(&["metask"]);
    d.advance(1);
    assert_eq!(providers_shown(&d), ["metask"]);
}

#[test]
fn a_long_path_or_reason_wraps_inside_the_width() {
    use unicode_width::UnicodeWidthStr;
    let offers = parse_offers(&catalog());
    for (local, cols) in [
        (
            "/home/someone/with/a/rather/long/path/to/the/install/state/root/.env",
            80,
        ),
        (
            "/home/someone/with/a/rather/long/path/to/the/install/state/root/.env",
            60,
        ),
        (
            "/home/某人/一个/相当/长的/路径/通往/安装/状态/根目录/还有/更多/层级/和/更多/层级/.env",
            60,
        ),
    ] {
        let mut p = Picker::open(None, None);
        let _ = p.set_readiness(metacodes_tui::kernel::ReadinessCheck::Judged(
            metacodes_tui::kernel::Readiness {
                providers: Vec::new(),
                local_config: Some(local.into()),
                ..Default::default()
            },
        ));
        p.adopt(Ok(offers.clone()));
        let lines = text(&view::model_picker::lines(&p, cols, false));
        let joined: String = lines.iter().map(|l| l.trim()).collect();
        assert!(joined.contains(&local.replace(' ', "")), "{lines:#?}");
        for line in &lines {
            assert!(line.width() < usize::from(cols), "{cols}: {line:?}");
        }
    }
    let mut p = Picker::open(None, None);
    let reason = format!("CoreError: https://gateway.invalid/{}", "x".repeat(150));
    p.adopt(Err(reason.clone()));
    let lines = text(&view::model_picker::lines(&p, 60, false));
    for line in &lines {
        assert!(line.width() < 60, "{line:?}");
    }
    let joined: String = lines.iter().map(|l| l.trim()).collect();
    assert!(joined.contains(&reason.replace(' ', "")), "{lines:#?}");
}
