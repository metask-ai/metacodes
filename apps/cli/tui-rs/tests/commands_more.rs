mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::reports;
use metacodes_tui::commands::macros;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::transcript::CellKind;

fn driver(script: &str) -> Driver {
    Driver::new(script, 100, 30, Path::new("/work/project"))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

fn texts(d: &Driver) -> Vec<String> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect()
}

fn json_calls(d: &Driver) -> Vec<(Slot, serde_json::Value)> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(slot, request) => {
                Some((*slot, serde_json::from_str(request).unwrap_or_default()))
            }
            _ => None,
        })
        .collect()
}

#[test]
fn macro_commands_run_their_prompt_and_replay_as_the_command() {
    for (line, prompt) in [
        ("/commit", macros::COMMIT_PROMPT),
        ("/review", macros::REVIEW_PROMPT),
        ("/init", macros::INIT_PROMPT),
    ] {
        let mut d = driver("assistant done\nend\n");
        send(&mut d, line);
        assert!(d.state.is_generating(), "{line}");
        assert_eq!(d.kernel.inputs, vec![prompt.to_string()]);
        let user: Vec<String> = d
            .state
            .transcript
            .cells()
            .iter()
            .filter(|c| c.kind == CellKind::User)
            .map(|c| c.text.clone())
            .collect();
        assert_eq!(user, vec![line.to_string()]);
        assert_eq!(macros::command_for(prompt), Some(line));
    }
    assert!(macros::COMMIT_PROMPT.starts_with(
        "Please help create a git commit for the current working tree.\n\nSteps you should follow:\n"
    ));
    assert!(
        macros::INIT_PROMPT
            .contains("     This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.\n")
    );

    let mut d = driver("");
    let saved = vec![SavedMessage {
        index: 0,
        role: "user".into(),
        origin: "participant".into(),
        blocks: vec![SavedBlock {
            kind: "text".into(),
            text: macros::REVIEW_PROMPT.into(),
            ..SavedBlock::default()
        }],
    }];
    metacodes_tui::app::replay(&mut d.state, &saved);
    assert_eq!(last(&d), (CellKind::User, "/review".into()));
}

#[test]
fn macro_commands_take_no_arguments() {
    let mut d = driver("");
    send(&mut d, "/commit now");
    assert_eq!(last(&d).1, "/commit takes no arguments");
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn loop_reports_starts_and_stops_continuation() {
    let mut d = driver("assistant step\nend\nawait-input\nassistant two\nend\n");
    send(&mut d, "/loop");
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Loop continuation: off\nNo goal set.".into()
        )
    );
    send(&mut d, "/loop on 2");
    assert_eq!(last(&d).1, "Set a goal first: /goal set <objective>");
    send(&mut d, "/loop sometimes");
    assert_eq!(
        last(&d).1,
        "usage: /loop [status|on [max-continuations]|off]"
    );
    send(&mut d, "/goal set Ship it");
    send(&mut d, "/loop on 2");
    assert!(d.state.is_generating());
    assert!(
        texts(&d).contains(&"Loop continuation: on (2 remaining)\nGoal status: active".to_string()),
        "{:?}",
        texts(&d)
    );
    let mut d = driver("");
    d.state.loop_remaining = Some(4);
    send(&mut d, "/loop off");
    assert_eq!(last(&d).1, "Loop continuation stopped.");
    assert_eq!(d.state.loop_remaining, None);
}

#[test]
fn mode_shows_and_sets_the_permission_mode() {
    let mut d = driver("");
    send(&mut d, "/mode");
    assert_eq!(
        last(&d),
        (CellKind::CommandResult, "permission mode: default".into())
    );
    send(&mut d, "/mode accept-edits");
    assert_eq!(last(&d).1, "permission mode → acceptEdits");
    assert_eq!(d.kernel.modes, vec!["acceptEdits".to_string()]);
    assert_eq!(d.state.info.permission_mode, "accept_edits");
    send(&mut d, "/mode");
    assert_eq!(last(&d).1, "permission mode: acceptEdits");
    send(&mut d, "/mode yolo");
    assert_eq!(
        last(&d).1,
        "unknown mode (try: default, acceptEdits, auto, dontAsk, bypassPermissions)"
    );
    d.kernel.json.insert(
        Slot::Describe,
        Ok(r#"{"permission_mode":"dont_ask"}"#.into()),
    );
    send(&mut d, "/mode");
    assert_eq!(last(&d).1, "permission mode: dontAsk");
}

#[test]
fn effort_shows_sets_and_refuses() {
    let mut d = driver("");
    send(&mut d, "/effort");
    assert_eq!(
        last(&d).1,
        "Current reasoning effort: not set (the route's default)\nUsage: /effort <none|minimal|low|medium|high|xhigh|max>"
    );
    send(&mut d, "/effort turbo");
    let t = texts(&d);
    assert_eq!(t[t.len() - 2], "invalid effort 'turbo'");
    assert_eq!(
        t[t.len() - 1],
        "Usage: /effort <none|minimal|low|medium|high|xhigh|max>"
    );
    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"high"}"#.into()),
    );
    send(&mut d, "/effort HIGH");
    assert_eq!(last(&d).1, "reasoning effort set to high");
    assert_eq!(d.state.effort.as_deref(), Some("high"));
    assert_eq!(
        json_calls(&d).last().unwrap(),
        &(
            Slot::SetReasoningEffort,
            serde_json::json!({"reasoning_effort": "high"})
        )
    );
    send(&mut d, "/effort");
    assert!(last(&d).1.starts_with("Current reasoning effort: high\n"));

    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Err("InvalidArgument: effort_unsupported".into()),
    );
    send(&mut d, "/effort low");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "/effort failed: the current model takes no reasoning level to choose".into()
        )
    );

    d.state.effort_levels = Some(vec!["low".into(), "high".into()]);
    send(&mut d, "/effort");
    assert!(last(&d).1.ends_with("\nUsage: /effort <low|high>"));
    d.state.effort_levels = Some(Vec::new());
    send(&mut d, "/effort");
    assert!(
        last(&d)
            .1
            .ends_with("\nThe current model takes no reasoning level to choose.")
    );
}

#[test]
fn offers_give_the_current_route_and_its_effort_levels() {
    let mut d = driver("");
    let offers = r#"{"offers":[{"offer_id":"a","provider":"metask","channel":"default","model":"m1","protocol":"anthropic_messages","default":true,"limits":{"context_window":200000},"controls":[{"id":"reasoning_effort","kind":"enumeration","values":["low","medium","high"]}]}]}"#;
    reports::adopt_offers(&mut d.state, offers);
    let offer = d.state.current_offer.clone().expect("offer");
    assert_eq!(offer.model, "m1");
    assert_eq!(
        d.state.effort_levels,
        Some(vec!["low".into(), "medium".into(), "high".into()])
    );
}

#[test]
fn add_dir_sends_the_absolute_directory_list() {
    let dir = tempfile::tempdir().unwrap();
    let extra = dir.path().join("extra");
    std::fs::create_dir_all(&extra).unwrap();
    let mut d = Driver::new("", 100, 30, dir.path());
    send(&mut d, "/add-dir ");
    assert_eq!(last(&d).1, "Usage: /add-dir <path>");
    d.kernel.json.insert(
        Slot::SetAdditionalDirectories,
        Ok(serde_json::json!({"directories": [extra.canonicalize().unwrap()]}).to_string()),
    );
    send(&mut d, "/add-dir extra");
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Added working directory extra".into()
        )
    );
    let (slot, request) = json_calls(&d).pop().unwrap();
    assert_eq!(slot, Slot::SetAdditionalDirectories);
    assert_eq!(
        request["directories"][0].as_str().unwrap(),
        extra.canonicalize().unwrap().display().to_string()
    );
    assert_eq!(d.state.additional_dirs.len(), 1);

    d.kernel.json.insert(
        Slot::SetAdditionalDirectories,
        Err("InvalidArgument: invalid_directory".into()),
    );
    send(&mut d, "/add-dir nowhere");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "Could not add nowhere: InvalidDirectory".into()
        )
    );
}

#[test]
fn status_and_config_show_the_session_status() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = driver("");
    d.state.state_root = Some(dir.path().to_path_buf());
    d.state.offer_in_use = Some("a".into());
    reports::adopt_offers(
        &mut d.state,
        r#"{"offers":[{"offer_id":"a","provider":"metask","channel":"default","model":"claude-x","protocol":"anthropic_messages","limits":{"context_window":200000}}]}"#,
    );
    d.state.context_tokens = 50_000;
    d.kernel.json.insert(
        Slot::Describe,
        Ok(r#"{"model":"claude-x","permission_mode":"accept_edits","mcp":{"tools":[{"server":"files"},{"server":"files"},{"server":"web"}]}}"#.into()),
    );
    send(&mut d, "/status");
    let expected = format!(
        "Status\n  Model:       claude-x\n  Provider:    metask\n  Route:       default · anthropic_messages\n  Credential:  unknown\n  Context:     about 50.0K of 200.0K tokens (25%)\n  Permissions: acceptEdits\n  Skills:      0\n  MCP servers: 2\n  Config file: {} (not created yet)",
        dir.path().join("config.json").display()
    );
    assert_eq!(last(&d).1, expected);
    std::fs::write(dir.path().join("config.json"), "{}").unwrap();
    send(&mut d, "/config");
    assert!(
        last(&d)
            .1
            .ends_with(&format!("{}", dir.path().join("config.json").display()))
    );
    send(&mut d, "/config show");
    assert!(last(&d).1.starts_with("Status\n"));
    d.state.effort = Some("high".into());
    send(&mut d, "/status");
    assert!(last(&d).1.contains("\n  Reasoning:   high\n"));
}

#[test]
fn hooks_report_lists_commands_and_problems() {
    let dir = tempfile::tempdir().unwrap();
    let settings = dir.path().join("settings.json");
    std::fs::write(
        &settings,
        r#"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"check.sh","timeout":5}]},{"matcher":"Edit","hooks":[]}],"Stop":[{"hooks":[{"type":"command","command":"notify"}]}]}}"#,
    )
    .unwrap();
    let report = reports::hooks_report(
        r#"{"pre_tool_use":2,"post_tool_use":0,"stop":1,"pre_compact":0,"post_compact":0,"problems":[{"kind":"local","source":".claude/settings.local.json","location":"hooks","message":"never run"}]}"#,
        &[settings],
    );
    assert_eq!(
        report.text(),
        "Hooks (from <project>/.claude/settings.json and ~/.claude/settings.json):\n  PreToolUse\n    [Bash] check.sh (timeout 5 s)\n    [Edit] (no commands)\n  Stop\n    notify\nProblems (1):\n  ! .claude/settings.local.json hooks: never run"
    );

    let mut d = driver("");
    d.kernel.json.insert(
        Slot::ReloadHooks,
        Ok(r#"{"pre_tool_use":0,"post_tool_use":0,"stop":0,"pre_compact":0,"post_compact":0,"problems":[]}"#.into()),
    );
    send(&mut d, "/hooks");
    assert_eq!(
        last(&d).1,
        "No hooks configured. metacodes reads \"hooks\" from <project>/.claude/settings.json and ~/.claude/settings.json.\nEvents: PreToolUse, PostToolUse, Stop, PreCompact, PostCompact"
    );
}

#[test]
fn agents_lists_subagents_by_origin() {
    let mut d = driver("");
    d.kernel.json.insert(
        Slot::Agents,
        Ok(r#"{"agents":[{"name":"general-purpose","description":"Does things","origin":"builtin","tools":[],"disallowed_tools":[],"model":"inherit","permission_mode":null,"source_path":"","missing_description":false},{"name":"tidy","description":"","origin":"project","tools":["Read","Edit"],"disallowed_tools":["Bash"],"model":"haiku","permission_mode":"acceptEdits","source_path":"/p/.claude/agents/tidy.md","missing_description":true}],"load_failures":[{"path":"/p/.claude/agents/bad.md","reason":"no front matter"}]}"#.into()),
    );
    send(&mut d, "/agents");
    assert_eq!(
        last(&d).1,
        "Available subagents (2)\n\nBuilt-in:\n  general-purpose — Does things\n    (inherits parent tools)\n\nProject:\n  tidy — \n    tools: Read, Edit\n    disallowed: Bash\n    model: haiku\n    permissionMode: acceptEdits\n    source: /p/.claude/agents/tidy.md\n\nNo description (1):\n  tidy: no `description` in /p/.claude/agents/tidy.md; the model cannot tell when to delegate to it\n\nNot loaded (1):\n  /p/.claude/agents/bad.md: no front matter\n\nThe model calls these agents through its `Task` tool."
    );
    let (_, request) = json_calls(&d).pop().unwrap();
    assert_eq!(request["workspace_root"], "/work/project");

    d.kernel.json.insert(
        Slot::Agents,
        Ok(r#"{"agents":[],"load_failures":[]}"#.into()),
    );
    send(&mut d, "/agents");
    assert_eq!(last(&d).1, "(no subagents loaded)");
}

#[test]
fn mcp_lists_configured_servers_with_their_state() {
    let mut d = driver("");
    d.state.state_root = Some("/st".into());
    d.kernel.json.insert(
        Slot::McpConfiguration,
        Ok(r#"{"servers":[],"pending":[],"disabled":[],"problems":[]}"#.into()),
    );
    send(&mut d, "/mcp");
    assert!(
        last(&d)
            .1
            .starts_with("MCP servers: (none configured)\n\nmetacodes reads, highest precedence first:\n  /st/config.json  {\"mcpServers\""),
        "{}",
        last(&d).1
    );
    d.kernel.json.insert(
        Slot::McpConfiguration,
        Ok(r#"{"servers":[{"name":"files","origin":"config","origin_label":"metacodes config","origin_path":"/st/config.json"},{"name":"web","origin":"claude_user","origin_label":"Claude Code user","origin_path":"/h/.claude.json"}],"pending":[{"name":"proj","origin_path":"/p/.mcp.json","reason":"needs_approval"}],"disabled":["old"],"problems":[{"origin_path":"/h/.claude.json","server":"x","message":"bad url"}]}"#.into()),
    );
    d.kernel.json.insert(
        Slot::McpDescribe,
        Ok(r#"{"configured":{"state":"ready","servers":[{"name":"files","state":"connected","detail":"","tool_count":3},{"name":"web","state":"failed","detail":"spawn failed","tool_count":0}]}}"#.into()),
    );
    send(&mut d, "/mcp");
    assert_eq!(
        last(&d).1,
        "MCP servers (2):\n  ● files  3 tools as mcp__files__*  (metacodes config)\n      /st/config.json\n  ✗ web  spawn failed  (Claude Code user)\n      /h/.claude.json\n  ○ proj  awaiting approval (project /p/.mcp.json); add \"proj\" to \"enabledMcpjsonServers\" in /st/config.json\n  ○ old  disabled\n  ! /h/.claude.json / x: bad url"
    );
    send(&mut d, "/mcp reconnect a b");
    assert_eq!(last(&d).1, "usage: /mcp [reconnect [<server>]]");
    d.kernel
        .json
        .insert(Slot::McpConnect, Ok(r#"{"state":"connecting"}"#.into()));
    send(&mut d, "/mcp reconnect web");
    assert_eq!(last(&d).1, "Reconnecting web… (see /mcp)");
    let (slot, request) = json_calls(&d).pop().unwrap();
    assert_eq!(slot, Slot::McpConnect);
    assert_eq!(request["server"], "web");
    assert_eq!(request["workspace_root"], "/work/project");
}

#[test]
fn doctor_reports_the_local_setup() {
    let mut d = driver("");
    d.state.transcript_on = true;
    send(&mut d, "/doctor");
    let text = last(&d).1;
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines[0], "Transcript:       on");
    assert_eq!(lines[1], "Background jobs:  on");
    assert_eq!(lines[2], "Permission rules: 0");
    assert_eq!(lines[3], "Config problems:  none");
    assert!(lines[4].starts_with("Keyboard:         "));
    assert_eq!(lines[6], "Working dir:      /work/project");
    assert_eq!(
        lines[7],
        "Run `metacodes doctor` in a shell for the full installation check."
    );
}

#[test]
fn kg_shows_status_plan_and_sync() {
    let mut d = driver("");
    d.kernel.json.insert(
        Slot::KgStatus,
        Ok(r#"{"domain":"work-1","transport":"unconfigured","ready":false,"plan_root_id":null,"degraded":{"kind":"unconfigured","message":"not configured","hint":"metacodes kg install"}}"#.into()),
    );
    send(&mut d, "/kg");
    assert_eq!(
        last(&d).1,
        "KG unavailable: unconfigured\nReason: not configured\nFix: metacodes kg install"
    );
    d.kernel.json.insert(
        Slot::KgStatus,
        Ok(r#"{"domain":"work-1","transport":"daemon","ready":true,"plan_root_id":7,"degraded":null}"#.into()),
    );
    send(&mut d, "/kg");
    assert_eq!(last(&d).1, "KG store: daemon\ndomain:   work-1");
    d.kernel.json.insert(
        Slot::KgPlan,
        Ok(r##"{"root_id":7,"markdown":"# Plan\n- [ ] step\n"}"##.into()),
    );
    send(&mut d, "/kg plan");
    assert_eq!(last(&d).1, "# Plan\n- [ ] step");
    let (slot, request) = json_calls(&d).pop().unwrap();
    assert_eq!(slot, Slot::KgPlan);
    assert_eq!(request["root_id"], 7);
    d.kernel.json.insert(
        Slot::KgSync,
        Ok(r#"{"memory_dir":"/m","synced":2,"failed":0,"skipped":1}"#.into()),
    );
    send(&mut d, "/kg sync");
    assert_eq!(
        last(&d).1,
        "Memory sync done: 2 imported, 0 failed, 1 skipped (index or invalid path)."
    );
    send(&mut d, "/kg mem");
    assert_eq!(last(&d).1, "/kg mem is not available in this build yet");
}

#[test]
fn memory_lists_slots_and_resolves_edit_targets() {
    use metacodes_tui::commands::memory as memory_slots;
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("home");
    let cwd = dir.path().join("proj");
    std::fs::create_dir_all(home.join(".claude")).unwrap();
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::write(cwd.join("CLAUDE.md"), "x").unwrap();
    let listing = memory_slots::listing(Some(&home), &cwd.display().to_string());
    assert_eq!(
        listing.text(),
        format!(
            "Memory files (edit with: /memory edit <slot>):\n  user     (new)  {}\n    your global instructions for all projects\n  project         {}\n    project instructions, checked into the repo\n  local    (new)  {}\n    private project instructions, gitignored",
            home.join(".claude/CLAUDE.md").display(),
            cwd.join("CLAUDE.md").display(),
            cwd.join("CLAUDE.local.md").display()
        )
    );
    assert_eq!(
        memory_slots::edit_target(Some(&home), "/c", "local").unwrap(),
        Path::new("/c/CLAUDE.local.md")
    );
    assert_eq!(
        memory_slots::edit_target(None, "/c", "user").unwrap_err(),
        "HOME not set"
    );
    let mut d = driver("");
    send(&mut d, "/memory edit nothing");
    assert_eq!(last(&d).1, "usage: /memory edit <user|project|local|auto>");
}

#[test]
fn terminal_setup_runs_the_cli_subcommand() {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("fake-metacodes");
    std::fs::write(
        &script,
        "#!/bin/sh\necho \"args: $*\"\necho \"home: $METACODES_HOME\"\n[ \"$2\" = \"--restore\" ] && { echo nothing to restore >&2; exit 1; }\nexit 0\n",
    )
    .unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    unsafe { std::env::set_var(metacodes_tui::kernel::CLI_BIN_ENV, &script) };
    let mut d = driver("");
    d.kernel.state_root = Some(dir.path().join("state"));
    send(&mut d, "/terminal-setup status");
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            format!(
                "args: terminal-setup --dry-run\nhome: {}",
                dir.path().join("state").display()
            )
        )
    );
    send(&mut d, "/terminal-setup");
    assert!(last(&d).1.starts_with("args: terminal-setup\n"));
    send(&mut d, "/terminal-setup restore");
    assert_eq!(last(&d).0, CellKind::ResultDanger);
    assert!(last(&d).1.ends_with("nothing to restore"));
    send(&mut d, "/terminal-setup now");
    assert_eq!(last(&d).1, "Usage: /terminal-setup [restore | status]");
}

#[test]
fn vim_and_test_hooks_are_unknown_commands() {
    let mut d = driver("");
    send(&mut d, "/vim");
    assert_eq!(
        last(&d),
        (CellKind::WarnMark, "Unknown command: /vim".into())
    );
    send(&mut d, "/md-test");
    assert_eq!(last(&d).0, CellKind::WarnMark);
}
