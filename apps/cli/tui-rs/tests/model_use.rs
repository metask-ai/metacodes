mod common;

use std::collections::VecDeque;
use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::commands::model::Form;
use metacodes_tui::commands::model::HELP;
use metacodes_tui::commands::model::Outcome;
use metacodes_tui::commands::model::Query;
use metacodes_tui::commands::model::Resolution;
use metacodes_tui::commands::model::RouteChannel;
use metacodes_tui::commands::model::USAGE;
use metacodes_tui::commands::model::Within;
use metacodes_tui::commands::model::outcome;
use metacodes_tui::commands::model::parse;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Slot;
use metacodes_tui::route::RouteSummary;
use metacodes_tui::route::credentials::Origin;
use metacodes_tui::transcript::CellKind;
use serde_json::Value;
use serde_json::json;

const REPLY: &str = "user q\nassistant a\nstream b\nend\n";

fn offer(id: &str, provider: &str, channel: &str, model: &str, name: &str) -> Value {
    json!({
        "offer_id": id,
        "offer_revision": 3,
        "provider": provider,
        "channel": channel,
        "model": model,
        "display_name": name,
        "protocol": "openai_chat",
        "limits": {"context_window": 200000},
        "controls": [],
    })
}

fn flash() -> Value {
    offer(
        "o-flash",
        "deepseek",
        "openai",
        "deepseek-flash",
        "DeepSeek Flash",
    )
}

fn flash_on_anthropic() -> Value {
    offer(
        "o-flash-a",
        "deepseek",
        "anthropic",
        "deepseek-flash",
        "DeepSeek Flash",
    )
}

fn resolution(tier: Option<&str>, model: Option<&str>, matches: &[Value]) -> String {
    json!({
        "input": "typed",
        "tier": tier,
        "model": model,
        "effort": null,
        "resolved": if matches.len() == 1 { matches[0].clone() } else { Value::Null },
        "ambiguous": matches.len() > 1,
        "matches": matches,
    })
    .to_string()
}

fn on_deepseek(channel: &str) -> RouteSummary {
    RouteSummary {
        provider: "deepseek".into(),
        provider_name: "DeepSeek".into(),
        channel: channel.into(),
        offer_id: Some("o-pro".into()),
        model: "deepseek-v4-pro".into(),
        endpoint: "https://api.deepseek.com".into(),
        origin: Origin::Environment,
        effort: None,
    }
}

fn driver() -> Driver {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.kernel.route = Some(on_deepseek("openai"));
    d.kernel.offer_in_use = Some("o-pro".into());
    d.state.offer_in_use = Some("o-pro".into());
    d
}

fn answers(d: &mut Driver, replies: Vec<Result<String, String>>) {
    d.kernel
        .json_queue
        .insert(Slot::ResolveSelection, VecDeque::from(replies));
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

fn asked(d: &Driver) -> Vec<Value> {
    d.kernel
        .calls
        .iter()
        .filter_map(|call| match call {
            Call::Json(Slot::ResolveSelection, request) => {
                Some(serde_json::from_str(request).expect("request json"))
            }
            _ => None,
        })
        .collect()
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().expect("a cell");
    (cell.kind, cell.text.clone())
}

fn selected(d: &Driver) -> Vec<&str> {
    d.kernel
        .selections
        .iter()
        .map(|commit| commit.offer_id.as_str())
        .collect()
}

#[test]
fn a_word_after_model_is_a_filter_unless_it_is_use_or_reads_as_a_model_id() {
    let verb = |selector| Query::Use {
        selector,
        form: Form::Verb,
    };
    let bare = |selector| Query::Use {
        selector,
        form: Form::Bare,
    };
    assert_eq!(parse(""), Query::Pick(""));
    for word in ["help", "--help", "-h"] {
        assert_eq!(parse(word), Query::Help);
    }
    assert_eq!(parse("use deepseek-flash"), verb("deepseek-flash"));
    assert_eq!(parse("use \t high "), verb("high"));
    assert_eq!(parse("select o3"), verb("o3"));
    assert_eq!(parse("use"), verb(""));
    assert_eq!(
        parse("use deepseek/deepseek-flash"),
        verb("deepseek/deepseek-flash")
    );
    for id in [
        "claude-sonnet-4-20250514",
        "GPT-5",
        "gpt5",
        "o3",
        "O1",
        "gemini",
        "glm-5.3",
        "offer-0123456789abcdef0123456789abcdef",
    ] {
        assert_eq!(parse(id), bare(id), "{id}");
    }
    for filter in [
        "sonnet",
        "deep",
        "high",
        "list",
        "kimi",
        "used",
        "selector",
        "gpt 5",
        "deep seek-v4",
        "openai/o3",
    ] {
        assert_eq!(parse(filter), Query::Pick(filter), "{filter}");
    }
}

#[test]
fn several_matches_narrow_to_the_channel_the_session_is_on() {
    let offers = |values: &[Value]| {
        metacodes_tui::app::model_picker::parse_offers(&Value::Array(values.to_vec()).to_string())
    };
    let both = Resolution {
        tier: None,
        model: Some("deepseek-flash".into()),
        matches: offers(&[flash(), flash_on_anthropic()]),
    };
    let on = |channel: &str| RouteChannel {
        provider: "deepseek".into(),
        channel: channel.into(),
    };
    assert_eq!(
        outcome(both.clone(), Within::RouteProvider, Some(&on("anthropic"))),
        Outcome::Switch(Box::new(offers(&[flash_on_anthropic()]).remove(0)))
    );
    assert_eq!(
        outcome(both.clone(), Within::RouteProvider, Some(&on("openai"))),
        Outcome::Switch(Box::new(offers(&[flash()]).remove(0)))
    );
    for elsewhere in [
        Some(on("beta")),
        Some(RouteChannel {
            provider: "kimi".into(),
            channel: "openai".into(),
        }),
        None,
    ] {
        assert_eq!(
            outcome(both.clone(), Within::Catalog, elsewhere.as_ref()),
            Outcome::Ambiguous(both.matches.clone())
        );
    }
    let none = Resolution::default();
    assert_eq!(
        outcome(none.clone(), Within::RouteProvider, None),
        Outcome::Wider
    );
    assert_eq!(outcome(none, Within::Catalog, None), Outcome::Unknown);
}

#[test]
fn model_use_switches_to_the_one_model_the_kernel_resolves_in_the_session_provider() {
    let mut d = driver();
    answers(
        &mut d,
        vec![Ok(resolution(None, Some("deepseek-flash"), &[flash()]))],
    );
    send(&mut d, "/model use deepseek-flash");
    assert_eq!(
        asked(&d),
        vec![json!({"input": "deepseek-flash", "provider": "deepseek"})]
    );
    assert!(d.state.picker.is_none());
    assert_eq!(selected(&d), vec!["o-flash"]);
    assert_eq!(d.kernel.selections[0].revision, 3);
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-flash"));
    assert_eq!(
        last(&d),
        (
            CellKind::Notice,
            "switched to DeepSeek Flash for this session".to_string()
        )
    );
}

#[test]
fn a_model_the_session_provider_lacks_is_looked_up_in_the_whole_catalog() {
    let mut d = driver();
    let kimi = offer("o-kimi", "kimi", "cn-openai", "kimi-k3", "Kimi K3");
    answers(
        &mut d,
        vec![
            Ok(resolution(None, Some("kimi-k3"), &[])),
            Ok(resolution(None, Some("kimi-k3"), &[kimi])),
        ],
    );
    send(&mut d, "/model use kimi-k3");
    assert_eq!(
        asked(&d),
        vec![
            json!({"input": "kimi-k3", "provider": "deepseek"}),
            json!({"input": "kimi-k3", "provider": null}),
        ]
    );
    assert_eq!(selected(&d), vec!["o-kimi"]);
}

#[test]
fn an_unknown_model_is_explained_and_the_route_stays() {
    let mut d = driver();
    answers(
        &mut d,
        vec![
            Ok(resolution(None, Some("no-such-model"), &[])),
            Ok(resolution(None, Some("no-such-model"), &[])),
        ],
    );
    send(&mut d, "/model use no-such-model");
    assert_eq!(asked(&d).len(), 2);
    assert!(d.kernel.selections.is_empty());
    assert!(d.state.picker.is_none());
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-pro"));
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "No model matches 'no-such-model'; the route is unchanged. /model lists the models to choose from."
                .to_string()
        )
    );
}

#[test]
fn a_kernel_that_cannot_resolve_says_why_and_the_route_stays() {
    let mut d = driver();
    answers(
        &mut d,
        vec![
            Err("InvalidArgument: unknown_provider".into()),
            Err("CoreError: catalog unavailable".into()),
        ],
    );
    send(&mut d, "/model use deepseek-flash");
    assert_eq!(
        asked(&d),
        vec![
            json!({"input": "deepseek-flash", "provider": "deepseek"}),
            json!({"input": "deepseek-flash", "provider": null}),
        ]
    );
    assert!(d.kernel.selections.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "'deepseek-flash' did not resolve: CoreError: catalog unavailable; the route is unchanged."
                .to_string()
        )
    );
}

#[test]
fn a_model_on_several_routes_takes_the_session_channel_or_lists_them() {
    let mut d = driver();
    d.kernel.route = Some(on_deepseek("anthropic"));
    let both = [flash(), flash_on_anthropic()];
    answers(
        &mut d,
        vec![Ok(resolution(None, Some("deepseek-flash"), &both))],
    );
    send(&mut d, "/model use deepseek-flash");
    assert_eq!(selected(&d), vec!["o-flash-a"]);

    let mut d = driver();
    d.kernel.route = Some(on_deepseek("beta"));
    answers(
        &mut d,
        vec![Ok(resolution(None, Some("deepseek-flash"), &both))],
    );
    send(&mut d, "/model use deepseek-flash");
    assert!(d.kernel.selections.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "'deepseek-flash' matches 2 routes; name one with /model use <offer-id> or pick it in /model:\n  deepseek/openai [openai_chat] o-flash\n  deepseek/anthropic [openai_chat] o-flash-a"
                .to_string()
        )
    );
}

#[test]
fn a_tier_switches_to_its_model_and_a_tier_without_one_is_explained() {
    let mut d = driver();
    answers(
        &mut d,
        vec![Ok(resolution(
            Some("high"),
            Some("deepseek-flash"),
            &[flash()],
        ))],
    );
    send(&mut d, "/model use opus");
    assert_eq!(
        asked(&d),
        vec![json!({"input": "opus", "provider": "deepseek"})]
    );
    assert_eq!(selected(&d), vec!["o-flash"]);
    assert!(d.kernel.selections[0].controls.is_empty());

    let mut d = driver();
    answers(&mut d, vec![Ok(resolution(Some("low"), None, &[]))]);
    send(&mut d, "/model use low");
    assert_eq!(asked(&d).len(), 1);
    assert!(d.kernel.selections.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "No model is set for the low tier of this provider (model_tiers in config.json); the route is unchanged."
                .to_string()
        )
    );

    let mut d = driver();
    answers(
        &mut d,
        vec![Ok(resolution(Some("mid"), Some("gpt-9"), &[]))],
    );
    send(&mut d, "/model use mid");
    assert_eq!(asked(&d).len(), 1);
    assert!(d.kernel.selections.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "The mid tier names gpt-9, which this provider does not list; the route is unchanged."
                .to_string()
        )
    );
}

#[test]
fn a_bare_model_id_switches_when_it_names_one_model_and_filters_the_picker_otherwise() {
    let mut d = driver();
    answers(
        &mut d,
        vec![Ok(resolution(None, Some("deepseek-flash"), &[flash()]))],
    );
    send(&mut d, "/model deepseek-flash");
    assert!(d.state.picker.is_none());
    assert_eq!(selected(&d), vec!["o-flash"]);

    for replies in [
        vec![
            Ok(resolution(None, Some("deepseek-fl"), &[])),
            Ok(resolution(None, Some("deepseek-fl"), &[])),
        ],
        vec![Ok(resolution(
            None,
            Some("deepseek-fl"),
            &[flash(), flash_on_anthropic()],
        ))],
        vec![Err("Unsupported".into()), Err("Unsupported".into())],
    ] {
        let mut d = driver();
        d.kernel.route = Some(on_deepseek("beta"));
        d.kernel.offers = Some(json!({"offers": [flash(), flash_on_anthropic()]}).to_string());
        answers(&mut d, replies);
        send(&mut d, "/model deepseek-fl");
        assert!(d.kernel.selections.is_empty());
        let picker = d.state.picker.as_ref().expect("the picker opened");
        assert_eq!(picker.filter, "deepseek-fl");
        assert!(picker.receipt_on_cancel);
        assert_eq!(last(&d).0, CellKind::User);
    }
}

#[test]
fn an_ordinary_word_still_filters_the_picker_without_asking_the_kernel_to_resolve() {
    let mut d = driver();
    d.kernel.offers = Some(json!({"offers": [flash()]}).to_string());
    send(&mut d, "/model flash");
    assert!(asked(&d).is_empty());
    let picker = d.state.picker.as_ref().expect("the picker opened");
    assert_eq!(picker.filter, "flash");
    assert!(d.kernel.selections.is_empty());
}

#[test]
fn model_use_alone_and_model_help_print_usage() {
    let mut d = driver();
    send(&mut d, "/model use");
    assert_eq!(last(&d), (CellKind::CommandResult, USAGE.to_string()));
    send(&mut d, "/model help");
    assert_eq!(last(&d), (CellKind::CommandResult, HELP.to_string()));
    assert!(asked(&d).is_empty());
    assert!(d.state.picker.is_none());
}

#[test]
fn model_use_during_a_reply_resolves_at_once_and_switches_when_the_reply_ends() {
    let mut d = Driver::new(REPLY, 100, 30, Path::new("/work/project"));
    d.kernel.route = Some(on_deepseek("openai"));
    d.kernel.offer_in_use = Some("o-pro".into());
    d.state.offer_in_use = Some("o-pro".into());
    d.advance(2);
    assert!(d.state.is_generating());
    answers(
        &mut d,
        vec![Ok(resolution(None, Some("deepseek-flash"), &[flash()]))],
    );
    d.kernel.refuse_selection = Some("Busy".into());
    send(&mut d, "/model use deepseek-flash");
    d.kernel.refuse_selection = None;
    assert_eq!(asked(&d).len(), 1);
    assert!(d.state.is_generating());
    assert!(d.state.queued.is_empty());
    assert!(d.kernel.selections.is_empty());
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-pro"));
    assert_eq!(
        last(&d),
        (
            CellKind::Notice,
            "→ DeepSeek Flash once this reply finishes".to_string()
        )
    );
    d.advance(2);
    assert!(!d.state.is_generating());
    assert_eq!(selected(&d), vec!["o-flash"]);
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o-flash"));
    assert_eq!(
        last(&d),
        (
            CellKind::Notice,
            "switched to DeepSeek Flash for this session".to_string()
        )
    );
    assert_eq!(d.kernel.inputs, vec!["q".to_string()]);
}
