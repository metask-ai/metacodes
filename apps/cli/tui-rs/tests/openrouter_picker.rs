mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::fake::FakeListing;
use metacodes_tui::route::openrouter_listing::Failure;
use metacodes_tui::route::openrouter_listing::When;
use metacodes_tui::transcript::CellKind;

const BEFORE: &str = r#"{"offers":[{"offer_id":"m1","offer_revision":1,"provider":"metask","channel":"cn","model":"glm-5","display_name":"GLM-5","protocol":"anthropic"}]}"#;
const AFTER: &str = r#"{"offers":[{"offer_id":"m1","offer_revision":1,"provider":"metask","channel":"cn","model":"glm-5","display_name":"GLM-5","protocol":"anthropic"},{"offer_id":"f1","offer_revision":1,"provider":"openrouter","channel":"main","model":"probe/alpha:free","display_name":"Probe Alpha (free)","protocol":"openai_chat"}]}"#;

fn driver() -> Driver {
    let mut d = Driver::new("", 100, 40, Path::new("/work/project"));
    d.kernel.offers = Some(BEFORE.into());
    d
}

fn key(d: &mut Driver, code: KeyCode, modifiers: KeyModifiers) {
    d.event(Event::Key(KeyEvent::new(code, modifiers)));
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    key(d, KeyCode::Enter, KeyModifiers::NONE);
}

fn ctrl_r(d: &mut Driver) {
    key(d, KeyCode::Char('r'), KeyModifiers::CONTROL);
}

fn screen(d: &Driver) -> String {
    d.rows().join("\n")
}

fn start(d: &mut Driver) {
    metacodes_tui::app::openrouter::at_start(&mut d.state, &mut d.kernel);
    d.event(Event::Tick);
}

fn ready(ids: &[&str]) -> metacodes_tui::kernel::ReadinessCheck {
    metacodes_tui::kernel::ReadinessCheck::Judged(metacodes_tui::kernel::Readiness {
        providers: ids.iter().map(|s| s.to_string()).collect(),
        local_config: None,
        ..Default::default()
    })
}

fn cells(d: &Driver) -> Vec<(CellKind, String)> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| (c.kind, c.text.clone()))
        .collect()
}

#[test]
fn a_start_with_a_fresh_kept_listing_downloads_nothing() {
    let mut d = driver();
    d.kernel.listing = FakeListing::Held;
    d.kernel.listing_fresh = true;
    start(&mut d);
    assert_eq!(d.kernel.listing_asks, vec![When::MissingOrStale]);
    assert_eq!(d.state.listing, None);
    send(&mut d, "/model");
    assert!(!screen(&d).contains("OpenRouter"), "{}", screen(&d));
}

#[test]
fn a_failed_download_at_start_is_noted_in_model_and_ctrl_r_fetches_it_again() {
    let mut d = driver();
    d.kernel.listing = FakeListing::Answer(Err(Failure::Connection));
    let before = cells(&d);
    start(&mut d);
    assert_eq!(d.kernel.listing_asks, vec![When::MissingOrStale]);
    assert_eq!(cells(&d), before, "a start says nothing in the transcript");
    send(&mut d, "/model");
    let shown = screen(&d);
    assert!(
        shown.contains("OpenRouter's model list did not download (no connection) · ctrl+r retries"),
        "{shown}"
    );
    assert!(!shown.contains("Probe Alpha"), "{shown}");
    let refreshes = d.kernel.refreshes;
    d.kernel.listing = FakeListing::Answer(Ok(1));
    d.kernel.listed_offers = Some(AFTER.into());
    ctrl_r(&mut d);
    assert_eq!(
        d.kernel.listing_asks,
        vec![When::MissingOrStale, When::Always]
    );
    assert_eq!(
        d.kernel.refreshes, refreshes,
        "ctrl+r fetched the listing only"
    );
    let shown = screen(&d);
    assert!(shown.contains("Probe Alpha (free)"), "{shown}");
    assert!(!shown.contains("did not download"), "{shown}");
}

#[test]
fn a_refused_key_points_at_login_and_ctrl_r_refreshes_the_catalog_instead() {
    let mut d = driver();
    d.kernel.listing = FakeListing::Answer(Err(Failure::Refused));
    start(&mut d);
    send(&mut d, "/model");
    let shown = screen(&d);
    assert!(
        shown.contains("OpenRouter refused the key · /login openrouter"),
        "{shown}"
    );
    let refreshes = d.kernel.refreshes;
    ctrl_r(&mut d);
    assert_eq!(d.kernel.listing_asks, vec![When::MissingOrStale]);
    assert_eq!(d.kernel.refreshes, refreshes + 1);
}

#[test]
fn the_note_shows_only_while_openrouter_has_a_key() {
    let mut d = driver();
    d.kernel.listing = FakeListing::Answer(Err(Failure::Busy));
    start(&mut d);
    d.kernel.readiness = ready(&["metask"]);
    send(&mut d, "/model");
    assert!(!screen(&d).contains("OpenRouter"), "{}", screen(&d));
    key(&mut d, KeyCode::Esc, KeyModifiers::NONE);
    d.kernel.readiness = ready(&["metask", "openrouter"]);
    send(&mut d, "/model");
    assert!(
        screen(&d).contains("OpenRouter's model list did not download (rate limited)"),
        "{}",
        screen(&d)
    );
}

#[test]
fn the_downloading_note_is_dim_and_a_failure_is_a_warning() {
    let mut d = driver();
    d.kernel.listing = FakeListing::Held;
    start(&mut d);
    send(&mut d, "/model");
    let picker = d.state.picker.as_ref().unwrap();
    let lines = metacodes_tui::view::model_picker::lines(picker, 100, false);
    let note = lines
        .iter()
        .find(|l| {
            l.spans.iter().any(|s| {
                s.content
                    .contains("Downloading the models your OpenRouter account")
            })
        })
        .expect("the note");
    assert_eq!(note.style, metacodes_tui::view::theme::dim());
    d.inbox
        .lock()
        .unwrap()
        .push(metacodes_tui::kernel::KernelMsg::OpenRouterListed(Err(
            Failure::Stalled,
        )));
    d.event(Event::Tick);
    let picker = d.state.picker.as_ref().unwrap();
    let lines = metacodes_tui::view::model_picker::lines(picker, 100, false);
    let note = lines
        .iter()
        .find(|l| {
            l.spans
                .iter()
                .any(|s| s.content.contains("did not download (no data for 60 s)"))
        })
        .expect("the failure");
    assert_eq!(note.style, metacodes_tui::view::theme::warn());
}

#[test]
fn providers_refresh_downloads_the_listing_and_says_how_it_went() {
    let mut d = driver();
    d.kernel.listing = FakeListing::Answer(Ok(2));
    d.kernel.listed_offers = Some(AFTER.into());
    send(&mut d, "/providers refresh");
    assert_eq!(d.kernel.listing_asks, vec![When::Always]);
    let said = cells(&d);
    let downloading = said
        .iter()
        .position(|c| {
            *c == (
                CellKind::ResultDim,
                "Downloading OpenRouter's model list…".into(),
            )
        })
        .expect("the download is announced");
    let listed = said
        .iter()
        .position(|c| {
            *c == (
                CellKind::CommandResult,
                "2 OpenRouter models take tools; /model lists them.".into(),
            )
        })
        .expect("the count is reported");
    assert!(downloading < listed, "{said:?}");

    let mut d = driver();
    d.kernel.listing = FakeListing::Answer(Err(Failure::Busy));
    send(&mut d, "/providers refresh");
    assert!(cells(&d).contains(&(
        CellKind::ResultWarn,
        "OpenRouter's model list did not refresh (rate limited); /providers refresh retries".into()
    )));

    let mut d = driver();
    d.kernel.listing = FakeListing::Refused("the provider list could not be read".into());
    send(&mut d, "/providers refresh");
    assert!(cells(&d).contains(&(
        CellKind::ResultWarn,
        "OpenRouter's model list did not refresh (unexpected error); /providers refresh retries"
            .into()
    )));

    let mut d = driver();
    send(&mut d, "/providers refresh");
    assert_eq!(d.kernel.listing_asks, vec![When::Always]);
    assert!(
        cells(&d)
            .iter()
            .all(|(_, text)| !text.contains("OpenRouter")),
        "no key, no download: {:?}",
        cells(&d)
    );
}
