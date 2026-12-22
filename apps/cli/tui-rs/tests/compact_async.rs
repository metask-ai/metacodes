mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CompactOutcome;
use metacodes_tui::kernel::CompactReport;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;

const CHAT: &str = "user hello there\nassistant first answer\nend\n";

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

fn screen(d: &Driver) -> String {
    d.rows().join("\n")
}

fn later(d: &mut Driver, ms: u64) {
    let at = d.state.clock + Duration::from_millis(ms);
    d.state.clock = at;
    d.event(Event::Tick);
}

fn cells(d: &Driver) -> Vec<(CellKind, String)> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| (c.kind, c.text.clone()))
        .collect()
}

fn compacted() -> CompactReport {
    CompactReport {
        outcome: CompactOutcome::Compacted,
        before_tokens: 120_000,
        after_tokens: 8_200,
        ..Default::default()
    }
}

const OFFERS: &str = r#"{"offers":[
{"offer_id":"o1","offer_revision":3,"provider":"openrouter","channel":"main","model":"google/gemini-3","display_name":"Gemini 3","protocol":"openai_chat","region":"main","limits":{"context_window":200000},"controls":[]},
{"offer_id":"o2","offer_revision":3,"provider":"openrouter","channel":"main","model":"deepseek/v4","display_name":"DeepSeek V4","protocol":"openai_chat","region":"main","limits":{"context_window":200000},"controls":[]}]}"#;

const SKILL_LIST: &str = r#"{"schema":"metask.skill-catalog/v1","health":"healthy","skills":[{"invocation_name":"tidy","description":"Tidies files","source":{"source_scope":"workspace"},"user_invocable":true},{"invocation_name":"release","description":"Cuts a release","source":{"source_scope":"user"},"user_invocable":true}],"issues":[]}"#;

fn queued(d: &Driver) -> Vec<&str> {
    d.state.queued.iter().map(|q| q.text.as_str()).collect()
}

fn last_text(d: &Driver) -> String {
    d.state.transcript.cells().last().unwrap().text.clone()
}

fn json_calls(d: &Driver, slot: Slot) -> Vec<String> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(s, request) if *s == slot => Some(request.clone()),
            _ => None,
        })
        .collect()
}

fn override_writes(d: &Driver) -> Vec<serde_json::Value> {
    json_calls(d, Slot::SkillOverrides)
        .iter()
        .filter_map(|request| {
            let v: serde_json::Value = serde_json::from_str(request).unwrap();
            v["changes"]
                .as_array()
                .is_some_and(|c| !c.is_empty())
                .then(|| v["changes"].clone())
        })
        .collect()
}

fn held_compaction() -> Driver {
    let mut d = Driver::new(CHAT, 100, 30, Path::new("/work/project"));
    send(&mut d, "hello there");
    d.advance(3);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    d.kernel.compact_report = Some(compacted());
    d.kernel.compact_held = true;
    send(&mut d, "/compact");
    assert!(d.kernel.calls.contains(&Call::Compact));
    d
}

#[test]
fn the_screen_stays_live_while_compaction_runs() {
    let mut d = held_compaction();
    assert!(d.state.is_compacting(), "{}", screen(&d));
    let s = screen(&d);
    assert!(s.contains("Compacting conversation…"), "{s}");
    assert!(s.contains("esc to interrupt"), "{s}");
    d.event(Event::Paste("typed while waiting".into()));
    assert!(screen(&d).contains("typed while waiting"), "{}", screen(&d));
    later(&mut d, 4_000);
    assert!(
        screen(&d).contains("Compacting conversation… (4s)"),
        "{}",
        screen(&d)
    );
    d.kernel.release_compact();
    d.event(Event::Tick);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    assert_eq!(d.kernel.compact_finishes, 1);
    assert!(
        screen(&d).contains("Compacted the conversation: 120000 → 8200 context tokens."),
        "{}",
        screen(&d)
    );
    assert!(
        !screen(&d).contains("Compacting conversation"),
        "{}",
        screen(&d)
    );
}

#[test]
fn escape_cancels_compaction_and_keeps_the_transcript() {
    let mut d = held_compaction();
    let before = cells(&d);
    d.event(key(KeyCode::Esc));
    assert_eq!(d.kernel.compact_aborts, 1);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    assert_eq!(d.kernel.compact_finishes, 1);
    let after = cells(&d);
    assert_eq!(after[..before.len()], before[..]);
    assert_eq!(
        after[before.len()..],
        [(
            CellKind::CommandResult,
            "Compaction cancelled; history was not changed.".to_string()
        )]
    );
}

#[test]
fn input_typed_during_compaction_is_queued_and_sent_after_it() {
    let mut d = held_compaction();
    let sent = d.kernel.inputs.clone();
    send(&mut d, "next question");
    assert_eq!(d.kernel.inputs, sent);
    assert!(d.kernel.submitted.is_empty());
    assert!(screen(&d).contains("next question"), "{}", screen(&d));
    d.event(key(KeyCode::Tab));
    assert!(d.kernel.submitted.is_empty());
    d.kernel.release_compact();
    d.event(Event::Tick);
    assert_eq!(d.kernel.inputs[..sent.len()], sent[..]);
    assert_eq!(d.kernel.inputs[sent.len()..], ["next question".to_string()]);
    assert!(!d.state.is_compacting());
}

#[test]
fn clear_and_exit_wait_for_compaction_to_end() {
    let mut d = held_compaction();
    send(&mut d, "/clear");
    send(&mut d, "/exit");
    assert!(d.state.is_compacting(), "{}", screen(&d));
    assert!(!d.quit, "{}", screen(&d));
    assert!(!d.kernel.history.is_empty(), "{}", screen(&d));
    d.kernel.release_compact();
    d.event(Event::Tick);
    d.event(Event::Tick);
    assert_eq!(d.kernel.compact_finishes, 1);
    assert!(d.kernel.history.is_empty(), "{}", screen(&d));
    assert!(d.quit, "{}", screen(&d));
}

#[test]
fn a_failed_compaction_names_the_reason_and_keeps_the_history() {
    let mut d = held_compaction();
    d.kernel.compact_failure = Some("Provider error: HTTP 529 overloaded".into());
    let sent = d.kernel.inputs.clone();
    send(&mut d, "after the failure");
    let before = cells(&d);
    let history = d.kernel.history.clone();
    d.kernel.release_compact();
    d.event(Event::Tick);
    let after = cells(&d);
    assert_eq!(after[..before.len()], before[..]);
    assert!(
        after[before.len()..].contains(&(
            CellKind::ResultDanger,
            "/compact failed: Provider error: HTTP 529 overloaded".to_string()
        )),
        "{after:#?}"
    );
    assert_eq!(d.kernel.history[..history.len()], history[..]);
    assert_eq!(d.kernel.inputs[..sent.len()], sent[..]);
    assert_eq!(
        d.kernel.inputs[sent.len()..],
        ["after the failure".to_string()]
    );
}

#[test]
fn effort_set_during_compaction_applies_and_the_queued_message_follows() {
    let mut d = held_compaction();
    d.kernel
        .json
        .insert(Slot::SetReasoningEffort, Ok("{}".into()));
    let sent = d.kernel.inputs.clone();
    send(&mut d, "/effort high");
    assert_eq!(
        last_text(&d),
        "→ reasoning effort high once this reply finishes"
    );
    send(&mut d, "after the effort");
    assert!(json_calls(&d, Slot::SetReasoningEffort).is_empty());
    assert_eq!(d.kernel.inputs, sent);
    d.kernel.release_compact();
    d.event(Event::Tick);
    assert_eq!(
        json_calls(&d, Slot::SetReasoningEffort),
        vec![r#"{"reasoning_effort":"high"}"#.to_string()]
    );
    assert_eq!(d.state.effort.as_deref(), Some("high"));
    assert!(d.state.pending_effort.is_none());
    assert_eq!(d.kernel.inputs[..sent.len()], sent[..]);
    assert_eq!(
        d.kernel.inputs[sent.len()..],
        ["after the effort".to_string()]
    );
    assert!(d.state.queued.is_empty());
}

#[test]
fn a_model_chosen_during_compaction_is_committed_when_it_ends() {
    let mut d = held_compaction();
    d.kernel.offers = Some(OFFERS.into());
    d.kernel.offer_in_use = Some("o1".into());
    d.state.offer_in_use = Some("o1".into());
    send(&mut d, "/model");
    assert!(d.state.picker.is_some());
    d.event(Event::Paste("deep".into()));
    d.event(key(KeyCode::Enter));
    assert!(d.state.picker.is_none());
    assert!(d.state.is_compacting());
    assert!(d.kernel.selections.is_empty());
    assert_eq!(last_text(&d), "→ DeepSeek V4 once this reply finishes");
    d.kernel.release_compact();
    d.event(Event::Tick);
    assert_eq!(d.kernel.selections.len(), 1);
    assert_eq!(d.kernel.selections[0].offer_id, "o2");
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o2"));
}

#[test]
fn skill_changes_made_during_compaction_are_saved_when_it_ends() {
    let mut d = held_compaction();
    d.kernel
        .json
        .insert(Slot::SkillCatalog, Ok(SKILL_LIST.into()));
    d.kernel.json.insert(
        Slot::SkillOverrides,
        Ok(r#"{"settings_path":"/work/project/.claude/settings.local.json","states":[{"name":"tidy","state":"on"},{"name":"release","state":"on"}]}"#.into()),
    );
    send(&mut d, "/skills");
    assert!(d.state.skills_dialog.is_some());
    d.event(key(KeyCode::Enter));
    d.event(key(KeyCode::Esc));
    assert!(d.state.skills_dialog.is_none());
    assert!(d.state.is_compacting());
    assert!(override_writes(&d).is_empty());
    assert_eq!(last_text(&d), "→ 1 skill override once this reply finishes");
    d.kernel.release_compact();
    d.event(Event::Tick);
    assert_eq!(
        override_writes(&d),
        vec![serde_json::json!([{"name":"tidy","state":"name-only"}])]
    );
    assert!(d.state.pending_skill_changes.is_empty());
}

#[test]
fn permission_rules_left_unsent_are_sent_when_compaction_ends() {
    let mut d = held_compaction();
    d.state.session_rules.allow.push("Bash".into());
    d.state.rules_dirty = true;
    let before = d.kernel.rule_updates.len();
    d.event(Event::Tick);
    assert_eq!(d.kernel.rule_updates.len(), before);
    d.kernel.release_compact();
    d.event(Event::Tick);
    let rules = d.kernel.rule_updates.last().expect("rules sent");
    assert!(rules.allow.contains(&"Bash".to_string()), "{rules:?}");
    assert!(!d.state.rules_dirty);
}

#[test]
fn a_held_command_after_a_queued_effort_goes_alone_when_compaction_ends() {
    let mut d = held_compaction();
    d.kernel
        .json
        .insert(Slot::SetReasoningEffort, Ok("{}".into()));
    let sent = d.kernel.inputs.clone();
    send(&mut d, "/effort high");
    send(&mut d, "!echo held");
    send(&mut d, "after the shell");
    assert_eq!(queued(&d), vec!["!echo held", "after the shell"]);
    d.kernel.release_compact();
    d.event(Event::Tick);
    assert_eq!(d.state.effort.as_deref(), Some("high"));
    assert_eq!(d.kernel.shell, vec!["echo held".to_string()]);
    assert_eq!(d.kernel.inputs, sent);
    assert_eq!(queued(&d), vec!["after the shell"]);
    d.event(Event::Tick);
    assert_eq!(
        d.kernel.inputs[sent.len()..],
        ["after the shell".to_string()]
    );
    assert!(d.state.queued.is_empty());
}
