mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::AgentJob;
use metacodes_tui::app::Event;
use metacodes_tui::app::HELD_COMMAND_NOTE;
use metacodes_tui::app::INTERRUPTED;
use metacodes_tui::app::during_reply;
use metacodes_tui::app::reports;
use metacodes_tui::app::skills::adopt_bound;
use metacodes_tui::commands::DuringReply;
use metacodes_tui::commands::REGISTRY;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CompactOutcome;
use metacodes_tui::kernel::CompactReport;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::view;

const REPLY: &str = "user q\nassistant a\nstream b\nend\n";

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ctrl(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

fn replying(script: &str) -> Driver {
    let mut d = Driver::new(script, 100, 30, Path::new("/work/project"));
    d.advance(2);
    assert!(d.state.is_generating());
    d
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

fn typed(d: &mut Driver, text: &str) {
    for ch in text.chars() {
        d.event(key(KeyCode::Char(ch)));
        d.state.clock += std::time::Duration::from_millis(40);
        d.event(Event::Tick);
    }
}

fn texts(d: &Driver, kind: CellKind) -> Vec<String> {
    d.state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == kind)
        .map(|c| c.text.clone())
        .collect()
}

fn all_text(d: &Driver) -> String {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

fn queued(d: &Driver) -> Vec<&str> {
    d.state.queued.iter().map(|q| q.text.as_str()).collect()
}

fn slots(d: &Driver) -> Vec<Slot> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(slot, _) => Some(*slot),
            _ => None,
        })
        .collect()
}

fn session_calls(d: &Driver) -> Vec<Call> {
    d.kernel
        .calls
        .iter()
        .filter(|c| !c.overlaps_run() && !matches!(c, Call::Json(Slot::Describe, _)))
        .cloned()
        .collect()
}

fn held_note(command: &str) -> String {
    format!("{command} {HELD_COMMAND_NOTE}")
}

const OFFERS: &str = r#"{"offers":[
{"offer_id":"o1","offer_revision":3,"provider":"openrouter","channel":"main","model":"google/gemini-3","display_name":"Gemini 3","protocol":"openai_chat","region":"main","limits":{"context_window":200000},"controls":[]},
{"offer_id":"o2","offer_revision":3,"provider":"openrouter","channel":"main","model":"deepseek/v4","display_name":"DeepSeek V4","protocol":"openai_chat","region":"main","limits":{"context_window":200000},"controls":[]}]}"#;

const SKILLS: &str = r#"{"schema":"metask.skill-catalog/v1","catalog_revision":"a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1","health":"healthy","skills":[
{"invocation_name":"deploy","skill_id":"d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0","description":"Deploys","argument_hint":"<env>","user_invocable":true,"argument_schema":{"names":[]}}],"issues":[]}"#;

#[test]
fn every_command_says_what_it_does_while_a_reply_is_being_generated() {
    use DuringReply::AfterReply;
    use DuringReply::NextTurn;
    use DuringReply::Now;
    let table: &[(&str, &[(&str, DuringReply)])] = &[
        ("add-dir", &[("", Now), ("../lib", AfterReply)]),
        ("agents", &[("", Now)]),
        ("bug", &[("", AfterReply), ("it broke", AfterReply)]),
        ("clear", &[("", AfterReply)]),
        ("commit", &[("", AfterReply)]),
        ("compact", &[("", AfterReply)]),
        ("effort", &[("", Now), ("high", NextTurn)]),
        ("exit", &[("", AfterReply)]),
        ("feedback", &[("", AfterReply)]),
        (
            "goal",
            &[
                ("", AfterReply),
                ("help", Now),
                ("stop", Now),
                ("ship it", Now),
                ("set ship it", AfterReply),
                ("pause", AfterReply),
                ("run 3", AfterReply),
                ("clear", AfterReply),
            ],
        ),
        ("help", &[("", Now)]),
        ("hooks", &[("", Now)]),
        ("init", &[("", AfterReply)]),
        ("language", &[("", Now), ("zh", Now), ("en", Now)]),
        ("login", &[("", AfterReply), ("openrouter", AfterReply)]),
        ("logout", &[("", AfterReply)]),
        (
            "mcp",
            &[
                ("", Now),
                ("reconnect", NextTurn),
                ("reconnect files", NextTurn),
            ],
        ),
        ("memory", &[("", Now), ("edit project", AfterReply)]),
        ("mode", &[("", Now), ("acceptEdits", Now)]),
        (
            "model",
            &[
                ("", NextTurn),
                ("deep", NextTurn),
                ("use deepseek-flash", NextTurn),
                ("deepseek-flash", NextTurn),
            ],
        ),
        ("permissions", &[("", Now)]),
        ("release", &[("", Now)]),
        ("resume", &[("", Now), ("fix the build", Now)]),
        ("retry", &[("", AfterReply)]),
        ("review", &[("", AfterReply)]),
        ("rewind", &[("", AfterReply)]),
        ("skills", &[("", Now)]),
        ("status", &[("", Now)]),
        (
            "teamwork",
            &[
                ("", Now),
                ("status", Now),
                ("status run-1", Now),
                ("build it", AfterReply),
            ],
        ),
        ("terminal-setup", &[("", Now), ("status", Now)]),
        ("transcript", &[("", Now)]),
    ];
    let listed: Vec<&str> = table.iter().map(|(name, _)| *name).collect();
    let registered: Vec<&str> = REGISTRY.iter().map(|c| c.name).collect();
    assert_eq!(listed, registered);
    let d = Driver::new("", 100, 30, Path::new("/work/project"));
    for (name, cases) in table {
        for (args, expected) in *cases {
            let line = format!("/{name} {args}");
            assert_eq!(during_reply(&d.state, &line), Some(*expected), "{line}");
        }
    }
    assert_eq!(during_reply(&d.state, "exit"), Some(AfterReply));
    assert_eq!(during_reply(&d.state, "?"), Some(Now));
    assert_eq!(during_reply(&d.state, "/nosuchcommand"), None);
    assert_eq!(during_reply(&d.state, "/status extra"), Some(Now));
    assert_eq!(during_reply(&d.state, "fix the tests"), None);
    assert_eq!(during_reply(&d.state, "!ls"), None);
    assert_eq!(during_reply(&d.state, "/usr/local/bin is missing"), None);
}

#[test]
fn only_calls_that_read_beside_a_run_pass_while_one_is_active() {
    for slot in [
        Slot::Agents,
        Slot::ReloadHooks,
        Slot::McpDescribe,
        Slot::McpConfiguration,
        Slot::McpConnect,
        Slot::KgStatus,
        Slot::KgPlan,
        Slot::SkillCatalog,
        Slot::SkillOverrides,
        Slot::TeamworkSnapshot,
        Slot::Offers,
    ] {
        assert!(Call::Json(slot, "{}".into()).overlaps_run(), "{slot:?}");
    }
    for slot in [
        Slot::Describe,
        Slot::SetReasoningEffort,
        Slot::SetAdditionalDirectories,
        Slot::AuthStatus,
        Slot::AuthLogout,
        Slot::Providers,
        Slot::KgSync,
        Slot::SkillBind,
        Slot::TeamworkPrepare,
        Slot::TeamworkInterview,
        Slot::TeamworkStart,
        Slot::ProviderDescribe,
        Slot::ProviderSetDefault,
        Slot::LoginBegin,
        Slot::LoginPoll,
        Slot::LoginSubmit,
        Slot::LoginComplete,
        Slot::LoginCancel,
    ] {
        assert!(!Call::Json(slot, "{}".into()).overlaps_run(), "{slot:?}");
    }
    assert!(Call::Conversation.overlaps_run());
    assert!(Call::ListSessions.overlaps_run());
    let reads = r#"{"workspace_root":"/w","changes":[],"names":["tidy"]}"#;
    let writes =
        r#"{"workspace_root":"/w","changes":[{"name":"tidy","state":"off"}],"names":["tidy"]}"#;
    assert!(Call::Json(Slot::SkillOverrides, reads.into()).overlaps_run());
    assert!(!Call::Json(Slot::SkillOverrides, writes.into()).overlaps_run());
    assert!(!Call::Json(Slot::SkillOverrides, "not json".into()).overlaps_run());
    for call in [
        Call::Compact,
        Call::Retry,
        Call::Rewind(1),
        Call::Resume("s".into()),
        Call::GoalContinue,
        Call::Goal(metacodes_tui::kernel::GoalCall::Get),
        Call::TeamworkInterview("r".into()),
    ] {
        assert!(!call.overlaps_run(), "{call:?}");
    }
}

#[test]
fn the_slash_menu_and_completion_work_while_a_reply_streams() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("Cargo.toml"), "").unwrap();
    let mut d = Driver::new(REPLY, 80, 24, dir.path());
    d.advance(2);
    assert!(d.state.is_generating());
    typed(&mut d, "/co");
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(names, vec!["/commit", "/compact"]);
    let rows = d.rows().join("\n");
    assert!(rows.contains("  /compact"), "{rows}");
    assert!(rows.contains("esc to interrupt"), "{rows}");
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.menu_sel, 1);
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "/compact");
    d.state.composer.set_text("");
    typed(&mut d, "/pe");
    d.event(key(KeyCode::Up));
    d.event(key(KeyCode::Enter));
    assert_eq!(texts(&d, CellKind::User).last().unwrap(), "/permissions");
    assert!(d.state.composer.is_empty());
    assert!(d.state.queued.is_empty());
    typed(&mut d, "see @Car");
    assert_eq!(d.state.at_menu(), vec!["Cargo.toml".to_string()]);
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "see @Cargo.toml");
    assert!(d.state.is_generating());
}

#[test]
fn status_typed_during_a_reply_prints_at_once_and_the_reply_goes_on() {
    let mut d = replying(REPLY);
    d.state.offer_in_use = Some("a".into());
    reports::adopt_offers(
        &mut d.state,
        r#"{"offers":[{"offer_id":"a","provider":"metask","channel":"default","model":"claude-x","protocol":"anthropic_messages","limits":{"context_window":200000}}]}"#,
    );
    d.state.context_tokens = 50_000;
    d.kernel.json.insert(
        Slot::Describe,
        Ok(r#"{"model":"other","mcp":{"tools":[{"server":"files"}]}}"#.into()),
    );
    send(&mut d, "/status");
    assert!(d.state.is_generating());
    assert!(d.state.queued.is_empty());
    assert!(d.kernel.submitted.is_empty());
    assert_eq!(texts(&d, CellKind::User), vec!["q", "/status"]);
    let status = d.state.transcript.cells().last().unwrap().text.clone();
    assert!(
        status.starts_with(
            "Status\n  Model:       fake-model\n  Provider:    metask\n  Route:       default · anthropic_messages\n  Credential:  unknown\n  Context:     about 50.0K of 200.0K tokens (25%)\n  Permissions: default\n  Skills:      0\n  MCP servers: see /mcp\n"
        ),
        "{status}"
    );
    assert_eq!(d.state.history.last().unwrap(), "/status");
    d.advance(2);
    assert!(!d.state.is_generating());
    assert_eq!(d.kernel.inputs, vec!["q".to_string()]);
    assert_eq!(texts(&d, CellKind::User), vec!["q", "/status"]);
    assert_eq!(texts(&d, CellKind::Assistant), vec!["a", "b"]);
}

#[test]
fn view_commands_read_the_runtime_beside_the_running_reply() {
    let mut d = replying(REPLY);
    d.kernel.json.insert(
        Slot::McpConfiguration,
        Ok(r#"{"servers":[],"disabled":[],"problems":[]}"#.into()),
    );
    d.kernel
        .json
        .insert(Slot::McpDescribe, Ok(r#"{"servers":[]}"#.into()));
    send(&mut d, "/mcp");
    assert_eq!(slots(&d), vec![Slot::McpConfiguration, Slot::McpDescribe]);
    assert!(
        d.state
            .transcript
            .cells()
            .last()
            .unwrap()
            .text
            .starts_with("MCP servers: (none configured)"),
        "{}",
        all_text(&d)
    );
    d.kernel.json.insert(Slot::McpConnect, Ok("{}".into()));
    send(&mut d, "/mcp reconnect files");
    assert_eq!(slots(&d).last(), Some(&Slot::McpConnect));
    let cells = d.state.transcript.cells();
    assert_eq!(
        cells[cells.len() - 2].text,
        "Reconnecting files… (see /mcp)"
    );
    assert_eq!(cells[cells.len() - 1].text, reports::MCP_NEXT_TURN);
    send(&mut d, "/mode acceptEdits");
    assert_eq!(d.kernel.modes, vec!["acceptEdits".to_string()]);
    assert_eq!(d.state.info.permission_mode, "accept_edits");
    send(&mut d, "/help");
    assert!(d.state.help_dialog.is_some());
    assert!(d.state.is_generating());
    assert!(d.state.queued.is_empty());
    assert!(d.kernel.submitted.is_empty());
}

#[test]
fn model_during_a_reply_opens_the_picker_and_the_choice_applies_when_the_reply_ends() {
    let mut d = replying(REPLY);
    d.kernel.offers = Some(OFFERS.into());
    d.kernel.offer_in_use = Some("o1".into());
    d.state.offer_in_use = Some("o1".into());
    send(&mut d, "/model");
    assert!(d.state.picker.is_some());
    assert!(d.state.queued.is_empty());
    let screen = d.rows().join("\n");
    assert!(
        screen.contains("a change takes effect on the next turn"),
        "{screen}"
    );
    d.kernel.refuse_selection = Some("Busy".into());
    d.event(Event::Paste("deep".into()));
    d.event(key(KeyCode::Enter));
    d.kernel.refuse_selection = None;
    assert!(d.state.picker.is_none());
    assert!(d.state.is_generating());
    assert!(d.kernel.selections.is_empty());
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o1"));
    assert_eq!(
        texts(&d, CellKind::Notice).last().unwrap(),
        "→ DeepSeek V4 once this reply finishes"
    );
    d.advance(2);
    assert!(!d.state.is_generating());
    assert_eq!(d.kernel.selections.len(), 1);
    assert_eq!(d.kernel.selections[0].offer_id, "o2");
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o2"));
    assert_eq!(
        d.state.transcript.cells().last().unwrap().text,
        "switched to DeepSeek V4 for this session"
    );
    assert_eq!(d.kernel.inputs, vec!["q".to_string()]);
}

#[test]
fn effort_during_a_reply_is_kept_and_set_when_the_reply_ends() {
    let mut d = replying(REPLY);
    d.kernel
        .json
        .insert(Slot::SetReasoningEffort, Ok("{}".into()));
    send(&mut d, "/effort high");
    assert!(slots(&d).is_empty());
    assert_eq!(d.state.effort, None);
    assert_eq!(
        texts(&d, CellKind::Notice).last().unwrap(),
        "→ reasoning effort high once this reply finishes"
    );
    assert!(d.state.queued.is_empty());
    send(&mut d, "/effort");
    assert!(
        d.state
            .transcript
            .cells()
            .last()
            .unwrap()
            .text
            .starts_with("Current reasoning effort: not set"),
        "{}",
        all_text(&d)
    );
    d.advance(2);
    assert!(!d.state.is_generating());
    assert_eq!(
        session_calls(&d),
        vec![Call::Json(
            Slot::SetReasoningEffort,
            r#"{"reasoning_effort":"high"}"#.into()
        )]
    );
    assert_eq!(d.state.effort.as_deref(), Some("high"));
    assert_eq!(
        d.state.transcript.cells().last().unwrap().text,
        "reasoning effort set to high"
    );
}

#[test]
fn compact_during_a_reply_waits_with_a_note_and_runs_when_the_reply_ends() {
    let mut d = replying(REPLY);
    d.kernel.compact_report = Some(CompactReport {
        outcome: CompactOutcome::Compacted,
        before_tokens: 900,
        after_tokens: 300,
        ..CompactReport::default()
    });
    send(&mut d, "/compact");
    assert_eq!(queued(&d), vec!["/compact"]);
    assert_eq!(session_calls(&d), Vec::<Call>::new());
    assert!(d.kernel.submitted.is_empty());
    assert_eq!(
        texts(&d, CellKind::Notice).last().unwrap(),
        &held_note("/compact")
    );
    assert_eq!(texts(&d, CellKind::User), vec!["q"]);
    let lines: Vec<String> = view::activity_lines(&d.state, 100)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert!(lines.contains(&" ⏳ /compact".to_string()), "{lines:#?}");
    d.advance(2);
    assert!(!d.state.is_generating());
    assert!(d.state.queued.is_empty());
    assert_eq!(session_calls(&d), vec![Call::Compact]);
    assert_eq!(texts(&d, CellKind::User), vec!["q", "/compact"]);
    assert_eq!(
        d.state.transcript.cells().last().unwrap().text,
        "Compacted the conversation: 900 → 300 context tokens."
    );
    assert_eq!(d.kernel.inputs, vec!["q".to_string()]);
}

#[test]
fn commands_that_start_or_replace_the_turn_wait_for_the_reply() {
    let mut d = replying(REPLY);
    adopt_bound(&mut d.state, SKILLS);
    for line in [
        "/clear",
        "/retry",
        "/deploy prod",
        "exit",
        "/login",
        "/goal set ship it",
    ] {
        send(&mut d, line);
        assert_eq!(
            texts(&d, CellKind::Notice).last().unwrap(),
            &held_note(line),
            "{line}"
        );
    }
    assert_eq!(
        queued(&d),
        vec![
            "/clear",
            "/retry",
            "/deploy prod",
            "exit",
            "/login",
            "/goal set ship it"
        ]
    );
    assert_eq!(session_calls(&d), Vec::<Call>::new());
    assert!(d.kernel.submitted.is_empty());
    assert!(!d.quit);
    assert!(d.state.is_generating());
}

#[test]
fn an_unregistered_command_typed_during_a_reply_is_handed_to_the_run_like_text() {
    let mut d = replying(REPLY);
    send(&mut d, "/clera");
    assert!(texts(&d, CellKind::WarnMark).is_empty());
    assert_eq!(queued(&d), vec!["/clera"]);
    assert!(d.kernel.submitted.is_empty());
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.kernel.submitted, vec![(1, "/clera".to_string())]);
    send(&mut d, "/status now");
    assert_eq!(
        d.state.transcript.cells().last().unwrap().text,
        "/status takes no arguments"
    );
    assert_eq!(queued(&d), vec!["/clera"]);
    assert!(d.state.is_generating());
}

#[test]
fn a_slash_command_is_never_sent_to_the_model() {
    let mut d = replying(REPLY);
    d.kernel.compact_report = Some(CompactReport::default());
    send(&mut d, "look at the tests");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::CONTROL,
    )));
    send(&mut d, "/compact");
    send(&mut d, "then tidy up");
    send(&mut d, "/permissions");
    assert_eq!(
        d.kernel.submitted,
        vec![(1, "look at the tests".to_string())]
    );
    assert_eq!(
        queued(&d),
        vec!["look at the tests", "/compact", "then tidy up"]
    );
    assert_eq!(texts(&d, CellKind::User), vec!["q", "/permissions"]);
    d.advance(2);
    assert_eq!(session_calls(&d), vec![Call::Compact]);
    assert!(d.state.queued.is_empty());
    assert_eq!(
        d.kernel.inputs,
        vec![
            "q".to_string(),
            "look at the tests".to_string(),
            "then tidy up".to_string()
        ]
    );
    assert_eq!(
        texts(&d, CellKind::User),
        vec![
            "q",
            "/permissions",
            "look at the tests",
            "/compact",
            "then tidy up"
        ]
    );
    for sent in d
        .kernel
        .inputs
        .iter()
        .chain(d.kernel.submitted.iter().map(|(_, t)| t))
    {
        assert!(!sent.contains('/'), "{sent}");
    }
}

#[test]
fn a_waiting_message_stays_put_while_a_dialog_is_open() {
    let mut d = replying(REPLY);
    send(&mut d, "/help");
    d.event(key(KeyCode::Esc));
    assert!(d.state.help_dialog.is_none());
    assert!(d.state.is_generating());
    d.kernel.compact_report = Some(CompactReport::default());
    d.kernel.compact_held = true;
    send(&mut d, "/compact");
    send(&mut d, "and again");
    d.advance(2);
    assert_eq!(session_calls(&d), vec![Call::Compact]);
    assert!(d.state.is_compacting());
    assert_eq!(queued(&d), vec!["and again"]);
    d.state.help_dialog = Some(metacodes_tui::app::help::HelpDialog::new(0));
    d.kernel.release_compact();
    d.event(Event::Tick);
    assert!(!d.state.is_compacting());
    assert_eq!(queued(&d), vec!["and again"]);
    d.event(Event::Tick);
    assert_eq!(queued(&d), vec!["and again"]);
    d.state.help_dialog = None;
    d.event(Event::Tick);
    assert!(d.state.queued.is_empty());
    assert_eq!(d.kernel.inputs.last().unwrap(), "and again");
}

#[test]
fn esc_still_interrupts_the_reply_and_cancels_a_waiting_command() {
    let mut d = replying(REPLY);
    d.kernel.compact_report = Some(CompactReport::default());
    send(&mut d, "/compact");
    send(&mut d, "do this instead");
    typed(&mut d, "/st");
    assert!(!d.state.slash_menu().is_empty());
    d.event(key(KeyCode::Esc));
    assert!(!d.state.is_generating());
    assert_eq!(session_calls(&d), Vec::<Call>::new());
    let notices = texts(&d, CellKind::Notice);
    assert!(notices.contains(&INTERRUPTED.to_string()), "{notices:#?}");
    assert!(
        notices.contains(&"/compact was cancelled".to_string()),
        "{notices:#?}"
    );
    assert!(d.state.history.contains(&"/compact".to_string()));
    assert_eq!(d.kernel.inputs.last().unwrap(), "do this instead");
    assert_eq!(d.state.composer.text(), "/st");
    assert!(d.state.queued.is_empty());
}

#[test]
fn ctrl_c_still_clears_the_draft_and_interrupts_the_reply() {
    let mut d = replying(REPLY);
    send(&mut d, "/clear");
    typed(&mut d, "/mo");
    d.event(ctrl('c'));
    assert!(!d.state.is_generating());
    assert!(d.state.composer.is_empty());
    assert!(!d.quit);
    assert!(d.state.queued.is_empty());
    assert!(d.kernel.inputs == vec!["q".to_string()]);
    let notices = texts(&d, CellKind::Notice);
    assert!(notices.contains(&INTERRUPTED.to_string()), "{notices:#?}");
    assert!(
        notices.contains(&"/clear was cancelled".to_string()),
        "{notices:#?}"
    );
    assert_eq!(texts(&d, CellKind::User), vec!["q"]);
}

#[test]
fn down_moves_the_menu_before_it_opens_the_agent_list() {
    let mut d = replying(REPLY);
    d.state.agents.push(AgentJob {
        id: "a1".into(),
        agent_type: "general".into(),
        desc: "look around".into(),
        state: "running".into(),
        tool_calls: 0,
        tokens: 0,
        started: d.state.clock,
        ended: None,
    });
    typed(&mut d, "/co");
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.menu_sel, 1);
    assert_eq!(
        d.state.switcher.view,
        metacodes_tui::app::agents::AgentView::Closed
    );
    d.state.composer.set_text("");
    d.event(key(KeyCode::Down));
    assert_eq!(
        d.state.switcher.view,
        metacodes_tui::app::agents::AgentView::List
    );
}

#[test]
fn idle_commands_run_at_once_without_a_note() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.kernel.compact_report = Some(CompactReport::default());
    d.kernel
        .json
        .insert(Slot::SetReasoningEffort, Ok("{}".into()));
    send(&mut d, "/compact");
    send(&mut d, "/effort high");
    assert_eq!(
        d.kernel.calls,
        vec![
            Call::Compact,
            Call::Json(
                Slot::SetReasoningEffort,
                r#"{"reasoning_effort":"high"}"#.into()
            )
        ]
    );
    assert!(d.state.queued.is_empty());
    assert!(d.state.pending_effort.is_none());
    assert!(texts(&d, CellKind::Notice).is_empty());
    assert_eq!(d.state.effort.as_deref(), Some("high"));
}

fn kinds_and_texts(d: &Driver) -> Vec<(CellKind, String)> {
    d.state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind != CellKind::Banner)
        .map(|c| (c.kind, c.text.clone()))
        .collect()
}

#[test]
fn the_reply_goes_on_below_what_a_command_printed() {
    let mut d = replying(REPLY);
    send(&mut d, "/permissions");
    let shown = d.state.transcript.cells().last().unwrap().text.clone();
    assert!(shown.starts_with("Permission mode: "), "{shown}");
    d.advance(1);
    assert_eq!(
        kinds_and_texts(&d),
        vec![
            (CellKind::User, "q".to_string()),
            (CellKind::Assistant, "a".to_string()),
            (CellKind::User, "/permissions".to_string()),
            (CellKind::CommandResult, shown),
            (CellKind::Assistant, "b".to_string()),
        ]
    );
}

#[test]
fn the_reply_goes_on_below_the_note_of_a_waiting_command() {
    let mut d = replying(REPLY);
    d.kernel.compact_report = Some(CompactReport::default());
    send(&mut d, "/compact");
    d.advance(1);
    assert_eq!(
        kinds_and_texts(&d),
        vec![
            (CellKind::User, "q".to_string()),
            (CellKind::Assistant, "a".to_string()),
            (CellKind::Notice, held_note("/compact")),
            (CellKind::Assistant, "b".to_string()),
        ]
    );
}

#[test]
fn a_model_choice_that_fails_when_the_reply_ends_says_so() {
    let mut d = replying(REPLY);
    d.kernel.offers = Some(OFFERS.into());
    d.kernel.offer_in_use = Some("o1".into());
    d.state.offer_in_use = Some("o1".into());
    send(&mut d, "/model");
    d.kernel.refuse_selection = Some("Busy".into());
    d.event(Event::Paste("deep".into()));
    d.event(key(KeyCode::Enter));
    assert_eq!(
        texts(&d, CellKind::Notice).last().unwrap(),
        "→ DeepSeek V4 once this reply finishes"
    );
    d.kernel.refuse_selection = Some("NoCredential: openrouter has no key".into());
    d.advance(2);
    assert!(!d.state.is_generating());
    assert!(d.state.picker.is_none());
    assert!(d.state.queued_commit.is_none());
    assert!(d.kernel.selections.is_empty());
    assert_eq!(d.state.offer_in_use.as_deref(), Some("o1"));
    let last = d.state.transcript.cells().last().unwrap();
    assert_eq!(last.kind, CellKind::ResultDanger);
    assert_eq!(
        last.text,
        "switch to DeepSeek V4 failed (NoCredential: openrouter has no key); the previous route is still active"
    );
}

const SKILL_LIST: &str = r#"{"schema":"metask.skill-catalog/v1","health":"healthy","skills":[{"invocation_name":"tidy","description":"Tidies files","source":{"source_scope":"workspace"},"user_invocable":true},{"invocation_name":"release","description":"Cuts a release","source":{"source_scope":"user"},"user_invocable":true}],"issues":[]}"#;

fn override_writes(d: &Driver) -> Vec<serde_json::Value> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(Slot::SkillOverrides, request) => {
                let v: serde_json::Value = serde_json::from_str(request).unwrap();
                v["changes"]
                    .as_array()
                    .is_some_and(|c| !c.is_empty())
                    .then(|| v["changes"].clone())
            }
            _ => None,
        })
        .collect()
}

#[test]
fn skill_changes_made_during_a_reply_are_saved_when_the_reply_ends() {
    use metacodes_tui::kernel::Kernel;
    let mut d = replying(REPLY);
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
    assert!(d.state.is_generating());
    assert_eq!(override_writes(&d), Vec::<serde_json::Value>::new());
    assert_eq!(
        d.state.transcript.cells().last().unwrap().text,
        "→ 1 skill override once this reply finishes"
    );
    let write = Call::Json(
        Slot::SkillOverrides,
        r#"{"workspace_root":"/work/project","changes":[{"name":"tidy","state":"off"}],"names":[]}"#.into(),
    );
    assert_eq!(d.kernel.call(&write), Err("Busy".to_string()));
    d.kernel.calls.pop();
    send(&mut d, "/skills");
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    d.event(key(KeyCode::Esc));
    assert_eq!(
        d.state.transcript.cells().last().unwrap().text,
        "→ 2 skill overrides once this reply finishes"
    );
    assert_eq!(override_writes(&d), Vec::<serde_json::Value>::new());
    d.advance(2);
    assert!(!d.state.is_generating());
    assert_eq!(
        override_writes(&d),
        vec![serde_json::json!([
            {"name":"tidy","state":"name-only"},
            {"name":"release","state":"name-only"}
        ])]
    );
    assert!(d.state.pending_skill_changes.is_empty());
    assert_eq!(
        d.state.transcript.cells().last().unwrap().text,
        "Updated 2 skill overrides"
    );
}

#[test]
fn skill_changes_made_at_the_idle_prompt_are_saved_at_once() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.kernel
        .json
        .insert(Slot::SkillCatalog, Ok(SKILL_LIST.into()));
    d.kernel.json.insert(
        Slot::SkillOverrides,
        Ok(r#"{"states":[{"name":"tidy","state":"on"},{"name":"release","state":"on"}]}"#.into()),
    );
    send(&mut d, "/skills");
    d.event(key(KeyCode::Enter));
    d.event(key(KeyCode::Esc));
    assert_eq!(
        override_writes(&d),
        vec![serde_json::json!([{"name":"tidy","state":"name-only"}])]
    );
    assert!(d.state.pending_skill_changes.is_empty());
    assert_eq!(
        d.state.transcript.cells().last().unwrap().text,
        "Updated 1 skill override"
    );
}

const MODLE_HINT: &str = "/modle is not a registered command or skill, so it was sent as a message. Did you mean /model?";
const VIMX_HINT: &str = "/vimx is not a registered command or skill, so it was sent as a message.";

#[test]
fn unregistered_slash_lines_queued_behind_a_held_command_each_get_a_hint() {
    let mut d = replying(REPLY);
    d.kernel.compact_report = Some(CompactReport::default());
    send(&mut d, "/compact");
    send(&mut d, "/modle a");
    send(&mut d, "/vimx\nmore");
    assert_eq!(queued(&d), vec!["/compact", "/modle a", "/vimx\nmore"]);
    assert!(d.kernel.submitted.is_empty());
    assert!(texts(&d, CellKind::WarnMark).is_empty());
    d.advance(2);
    assert_eq!(session_calls(&d), vec![Call::Compact]);
    d.event(Event::Tick);
    assert!(d.state.queued.is_empty());
    let joined = "/modle a\n\n/vimx\nmore";
    assert_eq!(d.kernel.inputs.last().unwrap(), joined);
    assert_eq!(texts(&d, CellKind::User).last().unwrap(), joined);
    assert_eq!(texts(&d, CellKind::WarnMark), vec![MODLE_HINT, VIMX_HINT]);
}

#[test]
fn unregistered_slash_lines_queued_behind_an_unsent_line_each_get_a_hint() {
    let mut d = replying(REPLY);
    send(&mut d, "!ls");
    send(&mut d, "/vimx\nmore");
    send(&mut d, "hello");
    send(&mut d, "/modle a");
    assert!(d.state.queued.iter().all(|q| !q.sent));
    assert!(d.kernel.submitted.is_empty());
    d.advance(2);
    assert_eq!(d.kernel.shell, vec!["ls".to_string()]);
    assert!(texts(&d, CellKind::WarnMark).is_empty());
    d.event(Event::Tick);
    assert!(d.state.queued.is_empty());
    let joined = "/vimx\nmore\n\nhello\n\n/modle a";
    assert_eq!(d.kernel.inputs.last().unwrap(), joined);
    let tail: Vec<(CellKind, String)> = d
        .state
        .transcript
        .cells()
        .iter()
        .rev()
        .take(3)
        .rev()
        .map(|c| (c.kind, c.text.clone()))
        .collect();
    assert_eq!(
        tail,
        vec![
            (CellKind::User, joined.to_string()),
            (CellKind::WarnMark, VIMX_HINT.to_string()),
            (CellKind::WarnMark, MODLE_HINT.to_string()),
        ]
    );
}

#[test]
fn status_says_that_a_sandbox_in_the_settings_is_not_used_here() {
    for on in [true, false] {
        let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
        if on {
            d.state
                .info
                .notices
                .push(metacodes_tui::app::startup::SANDBOX_UNUSED.to_string());
        }
        send(&mut d, "/status");
        let status = d.state.transcript.cells().last().unwrap().text.clone();
        assert!(status.starts_with("Status\n"), "{status}");
        assert_eq!(
            status.contains("\n  Sandbox:     on in your settings, not used here; only metacodes -p uses it, on macOS and Linux"),
            on,
            "{status}"
        );
    }
}
