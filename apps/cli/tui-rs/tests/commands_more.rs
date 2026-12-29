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
#[cfg(unix)]
use metacodes_tui::term::newline::Fallback;
#[cfg(unix)]
use metacodes_tui::term::newline::Newline;
#[cfg(unix)]
use metacodes_tui::term::newline::Reason;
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
    assert!(macros::INIT_PROMPT.contains(
        "     This file provides guidance to metacodes when working with code in this repository.\n"
    ));
    assert!(
        macros::INIT_PROMPT
            .contains("create a CLAUDE.md file in the repository root, which will be\nprovided to future metacodes sessions as project memory.\n")
    );
    for other in ["Claude Code", "claude.ai"] {
        assert!(!macros::INIT_PROMPT.contains(other), "{other}");
    }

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
fn mode_shows_and_sets_the_permission_mode() {
    let mut d = driver("");
    send(&mut d, "/mode");
    assert_eq!(
        last(&d),
        (CellKind::CommandResult, "permission mode: default".into())
    );
    send(&mut d, "/mode accept-edits");
    assert_eq!(last(&d).1, "permission mode → accept edits");
    assert_eq!(d.kernel.modes, vec!["acceptEdits".to_string()]);
    assert_eq!(d.state.info.permission_mode, "accept_edits");
    send(&mut d, "/mode");
    assert_eq!(last(&d).1, "permission mode: accept edits");
    send(&mut d, "/mode yolo");
    assert_eq!(
        last(&d).1,
        "unknown mode (try: default, accept edits, full access, auto, allow rules only)"
    );
    d.kernel.json.insert(
        Slot::Describe,
        Ok(r#"{"permission_mode":"dont_ask"}"#.into()),
    );
    send(&mut d, "/mode");
    assert_eq!(last(&d).1, "permission mode: allow rules only");
}

#[test]
fn effort_shows_sets_and_refuses() {
    let mut d = driver("");
    send(&mut d, "/effort");
    assert_eq!(
        last(&d).1,
        "Current reasoning effort: not set (the route's default)\nUsage: /effort <off|minimal|low|medium|high|xhigh|max>"
    );
    send(&mut d, "/effort turbo");
    let t = texts(&d);
    assert_eq!(t[t.len() - 2], "invalid effort 'turbo'");
    assert_eq!(
        t[t.len() - 1],
        "Usage: /effort <off|minimal|low|medium|high|xhigh|max>"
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
fn effort_uses_user_facing_labels_and_accepts_aliases() {
    let mut d = driver("");
    let offers = r#"{"offers":[
        {"offer_id":"multi","provider":"metask","channel":"default","model":"hy4-flash","protocol":"anthropic_messages","default":true,"limits":{"context_window":200000},"controls":[{"id":"reasoning_effort","label":"Reasoning effort","values":["none","low","medium","high"]}]},
        {"offer_id":"think","provider":"metask","channel":"default","model":"glm-5.3-flash","protocol":"anthropic_messages","limits":{"context_window":200000},"controls":[{"id":"reasoning_effort","label":"Thinking","values":["none","medium"],"default":"medium"}]}
    ]}"#;
    d.state.offer_in_use = Some("multi".into());
    reports::adopt_offers(&mut d.state, offers);

    send(&mut d, "/effort");
    assert_eq!(
        last(&d).1,
        "Current reasoning effort: not set (the route's default)\nUsage: /effort <off|low|medium|high>"
    );

    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"none"}"#.into()),
    );
    send(&mut d, "/effort off");
    assert_eq!(last(&d).1, "reasoning effort set to off");
    assert_eq!(d.state.effort.as_deref(), Some("none"));
    assert_eq!(
        json_calls(&d).last().unwrap(),
        &(
            Slot::SetReasoningEffort,
            serde_json::json!({"reasoning_effort": "none"})
        )
    );
    send(&mut d, "/effort");
    assert_eq!(
        last(&d).1,
        "Current reasoning effort: off\nUsage: /effort <off|low|medium|high>"
    );

    send(&mut d, "/effort none");
    assert_eq!(last(&d).1, "reasoning effort set to off");
    assert_eq!(d.state.effort.as_deref(), Some("none"));

    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"medium"}"#.into()),
    );
    send(&mut d, "/effort medium");
    assert_eq!(last(&d).1, "reasoning effort set to medium");
    assert_eq!(d.state.effort.as_deref(), Some("medium"));

    d.state.effort = None;
    d.state.offer_in_use = Some("think".into());
    reports::adopt_offers(&mut d.state, offers);

    send(&mut d, "/effort");
    assert_eq!(
        last(&d).1,
        "Current reasoning effort: not set (the route's default)\nUsage: /effort <default|off|on>"
    );

    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"medium"}"#.into()),
    );
    send(&mut d, "/effort on");
    assert_eq!(last(&d).1, "reasoning effort set to on");
    assert_eq!(d.state.effort.as_deref(), Some("medium"));
    assert_eq!(
        json_calls(&d).last().unwrap(),
        &(
            Slot::SetReasoningEffort,
            serde_json::json!({"reasoning_effort": "medium"})
        )
    );
    send(&mut d, "/effort");
    assert_eq!(
        last(&d).1,
        "Current reasoning effort: on\nUsage: /effort <default|off|on>"
    );

    d.kernel.json.insert(
        Slot::Describe,
        Ok(r#"{"model":"glm-5.3-flash","permission_mode":"default"}"#.into()),
    );
    send(&mut d, "/status");
    assert!(
        last(&d).1.contains("\n  Reasoning:   on\n"),
        "{}",
        last(&d).1
    );
    assert!(
        !last(&d).1.contains("\n  Reasoning:   medium\n"),
        "{}",
        last(&d).1
    );

    send(&mut d, "/effort medium");
    assert_eq!(last(&d).1, "reasoning effort set to on");
    assert_eq!(d.state.effort.as_deref(), Some("medium"));

    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"none"}"#.into()),
    );
    send(&mut d, "/effort off");
    assert_eq!(last(&d).1, "reasoning effort set to off");
    assert_eq!(d.state.effort.as_deref(), Some("none"));
    send(&mut d, "/effort");
    assert_eq!(
        last(&d).1,
        "Current reasoning effort: off\nUsage: /effort <default|off|on>"
    );

    send(&mut d, "/effort none");
    assert_eq!(last(&d).1, "reasoning effort set to off");
    assert_eq!(d.state.effort.as_deref(), Some("none"));

    d.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":null}"#.into()),
    );
    send(&mut d, "/effort default");
    assert_eq!(last(&d).1, "reasoning effort reset to model default");
    assert_eq!(d.state.effort, None);

    let mut d_no_offer = driver("");
    d_no_offer.kernel.json.insert(
        Slot::SetReasoningEffort,
        Ok(r#"{"reasoning_effort":"none"}"#.into()),
    );
    send(&mut d_no_offer, "/effort off");
    assert_eq!(last(&d_no_offer).1, "reasoning effort set to off");
    send(&mut d_no_offer, "/effort");
    assert_eq!(
        last(&d_no_offer).1,
        "Current reasoning effort: off\nUsage: /effort <off|minimal|low|medium|high|xhigh|max>"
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
        Ok(
            serde_json::json!({"directories": [metacodes_tui::kernel::real_path(&extra).unwrap()]})
                .to_string(),
        ),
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
        metacodes_tui::kernel::real_path(&extra)
            .unwrap()
            .display()
            .to_string()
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
        "Status\n  Model:       claude-x\n  Provider:    metask\n  Route:       default · anthropic_messages\n  Credential:  unknown\n  Context:     about 50.0K of 200.0K tokens (25%)\n  Permissions: accept edits\n  Skills:      0\n  MCP servers: 2\n  Config file: {} (not created yet)",
        dir.path().join("config.json").display()
    );
    assert_eq!(last(&d).1, expected);
    d.state.info.preset = Some("work (from --preset)".into());
    send(&mut d, "/status");
    assert!(
        last(&d).1.starts_with(
            "Status\n  Model:       claude-x\n  Preset:      work (from --preset)\n  Provider:    metask\n"
        ),
        "{}",
        last(&d).1
    );
    d.kernel.json.insert(
        Slot::Describe,
        Ok(r#"{"model":"claude-x","permission_mode":"accept_edits","context":{"estimated_tokens":36200,"window_tokens":128000,"manual_compact_threshold":64000}}"#.into()),
    );
    send(&mut d, "/status");
    assert!(
        last(&d)
            .1
            .contains("\n  Context:     about 36.2K of 128.0K tokens (28%)\n"),
        "the kernel's reading wins: {}",
        last(&d).1
    );
    d.state.info.preset = None;
    std::fs::write(dir.path().join("config.json"), "{}").unwrap();
    d.state.effort = Some("high".into());
    send(&mut d, "/status");
    assert!(last(&d).1.contains("\n  Reasoning:   high\n"));
    d.state.effort = Some("NONE".into());
    send(&mut d, "/status");
    assert!(!last(&d).1.contains("Reasoning:"), "{}", last(&d).1);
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
    let config_json = Path::new("/st").join("config.json").display().to_string();
    send(&mut d, "/mcp");
    assert!(
        last(&d)
            .1
            .starts_with(&format!("MCP servers: (none configured)\n\nmetacodes reads, highest precedence first:\n  {config_json}  {{\"mcpServers\"")),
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
        format!(
            "MCP servers (2):\n  ● files  3 tools as mcp__files__*  (metacodes config)\n      /st/config.json\n  ✗ web  spawn failed  (Claude Code user)\n      /h/.claude.json\n  ○ proj  awaiting approval (project /p/.mcp.json); add \"proj\" to \"enabledMcpjsonServers\" in {config_json}\n  ○ old  disabled\n  ! /h/.claude.json / x: bad url"
        )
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

fn mcp_progress(settled: u32, failed: u32, needs_auth: u32) -> Result<String, String> {
    Ok(format!(
        r#"{{"configured":{{"state":"connecting","total":3,"settled":{settled},"failed":{failed},"needs_auth":{needs_auth},"servers":[]}}}}"#
    ))
}

fn footer(d: &Driver) -> String {
    let raw = metacodes_tui::view::footer_line(&d.state).to_string();
    raw.split("  ").next().unwrap_or(&raw).to_string()
}

fn describe_calls(d: &Driver) -> usize {
    json_calls(d)
        .iter()
        .filter(|(slot, _)| *slot == Slot::McpDescribe)
        .count()
}

#[test]
fn the_footer_names_failed_mcp_servers_until_mcp_like_the_zig_repl() {
    use metacodes_tui::app::mcp::MCP_POLL;
    let mut d = driver("");
    d.kernel
        .json
        .insert(Slot::McpDescribe, mcp_progress(1, 0, 0));
    d.event(Event::Tick);
    assert_eq!(
        footer(&d),
        " ? for shortcuts · connecting to MCP servers (1/3)"
    );
    d.kernel
        .json
        .insert(Slot::McpDescribe, mcp_progress(3, 2, 1));
    d.event(Event::Tick);
    assert_eq!(describe_calls(&d), 1);
    d.state.clock += MCP_POLL;
    d.event(Event::Tick);
    assert_eq!(
        footer(&d),
        " ? for shortcuts · 1 MCP server failed, 1 MCP server needs auth · /mcp"
    );
    let line = metacodes_tui::view::footer_line(&d.state);
    assert_eq!(
        line.spans
            .iter()
            .find(|s| s.content.contains("MCP server"))
            .unwrap()
            .style,
        metacodes_tui::view::theme::danger()
    );
    d.state.clock += MCP_POLL;
    d.event(Event::Tick);
    assert_eq!(describe_calls(&d), 2);
    d.event(Event::Paste("draft".into()));
    assert_eq!(
        footer(&d),
        " 1 MCP server failed, 1 MCP server needs auth · /mcp"
    );
    d.state.set_draft("");
    d.kernel.json.insert(
        Slot::McpConfiguration,
        Ok(r#"{"servers":[],"pending":[],"disabled":[],"problems":[]}"#.into()),
    );
    send(&mut d, "/mcp");
    assert_eq!(footer(&d), " ? for shortcuts");
    d.kernel
        .json
        .insert(Slot::McpConnect, Ok(r#"{"state":"connecting"}"#.into()));
    d.kernel
        .json
        .insert(Slot::McpDescribe, mcp_progress(3, 1, 1));
    send(&mut d, "/mcp reconnect");
    d.state.clock += MCP_POLL;
    d.event(Event::Tick);
    assert_eq!(
        footer(&d),
        " ? for shortcuts · 1 MCP server needs auth · /mcp"
    );
    assert_eq!(
        metacodes_tui::view::footer_line(&d.state)
            .spans
            .iter()
            .find(|s| s.content.contains("MCP server"))
            .unwrap()
            .style,
        metacodes_tui::view::theme::warn()
    );
}

#[test]
fn a_turn_puts_the_mcp_failure_notice_away_but_not_while_servers_connect() {
    use metacodes_tui::app::mcp::MCP_POLL;
    let mut d = driver("user q\nassistant a\nend\nuser r\nassistant b\nend\n");
    d.kernel
        .json
        .insert(Slot::McpDescribe, mcp_progress(2, 0, 0));
    d.event(Event::Tick);
    d.advance(1);
    assert!(d.state.is_generating());
    d.advance(2);
    assert!(!d.state.is_generating());
    d.kernel
        .json
        .insert(Slot::McpDescribe, mcp_progress(3, 2, 0));
    d.state.clock += MCP_POLL;
    d.event(Event::Tick);
    assert_eq!(footer(&d), " ? for shortcuts · 2 MCP servers failed · /mcp");
    d.advance(1);
    assert!(d.state.is_generating());
    assert_eq!(footer(&d), " esc to interrupt");
    d.advance(2);
    assert!(!d.state.is_generating());
    assert_eq!(footer(&d), " ? for shortcuts");
}

#[test]
fn no_configured_mcp_servers_stops_the_footer_from_asking() {
    use metacodes_tui::app::mcp::MCP_POLL;
    let mut d = driver("");
    d.kernel
        .json
        .insert(Slot::McpDescribe, Ok(r#"{"tools":[]}"#.into()));
    d.event(Event::Tick);
    d.state.clock += MCP_POLL;
    d.event(Event::Tick);
    assert_eq!(describe_calls(&d), 1);
    assert_eq!(footer(&d), " ? for shortcuts");
}

#[test]
fn mcp_names_why_a_reconnect_target_is_refused_and_shows_unloaded_servers() {
    let mut d = driver("");
    let home = tempfile::tempdir().unwrap();
    let logs = home.path().join("logs").join("mcp");
    std::fs::create_dir_all(&logs).unwrap();
    std::fs::write(logs.join("files.log"), "started\n").unwrap();
    let log = logs.join("files.log").display().to_string();
    let config_json = home.path().join("config.json").display().to_string();
    d.state.state_root = Some(home.path().to_path_buf());
    d.kernel.json.insert(
        Slot::McpConfiguration,
        Ok(r#"{"servers":[{"name":"files","origin":"config","origin_label":"metacodes config","origin_path":"/st/config.json"}],"pending":[{"name":"proj","origin_path":"/p/.mcp.json","reason":"needs_approval"},{"name":"bad","origin_path":"/p/.mcp.json","reason":"rejected"}],"disabled":["old"],"problems":[]}"#.into()),
    );
    d.kernel.json.insert(
        Slot::McpDescribe,
        Ok(r#"{"configured":{"state":"ready","servers":[{"name":"files","state":"not_loaded","detail":"","tool_count":0}]}}"#.into()),
    );
    send(&mut d, "/mcp");
    let text = last(&d).1;
    assert!(
        text.contains(&format!("  ○ files  not connected (/mcp reconnect)  (metacodes config)\n      /st/config.json  log: {log}\n")),
        "{text}"
    );
    d.kernel.json.insert(
        Slot::McpConnect,
        Err(r#"InvalidArgument: unknown server"#.into()),
    );
    for (name, said) in [
        (
            "nope",
            "No MCP server named 'nope' is configured (see /mcp; `metacodes mcp add` adds one)."
                .to_string(),
        ),
        (
            "proj",
            format!(
                "'proj' is a project server awaiting approval; add \"proj\" to \"enabledMcpjsonServers\" in {config_json}, then reconnect."
            ),
        ),
        (
            "bad",
            "'bad' is rejected by disabledMcpjsonServers.".to_string(),
        ),
        (
            "old",
            "'old' is disabled in the MCP configuration.".to_string(),
        ),
    ] {
        send(&mut d, &format!("/mcp reconnect {name}"));
        assert_eq!(last(&d).1, said);
    }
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
    let listing = memory_slots::listing(Some(&home), None, &cwd.display().to_string())
        .text()
        .to_string();
    let head = format!(
        "Memory files (edit with: /memory edit <slot>):\n  user     (new)  {}\n    your global instructions for all projects\n",
        home.join(".claude").join("CLAUDE.md").display()
    );
    let tail = format!(
        "\n  project         {}\n    project instructions, checked into the repo\n  local    (new)  {}\n    private project instructions, gitignored",
        cwd.join("CLAUDE.md").display(),
        cwd.join("CLAUDE.local.md").display()
    );
    assert!(listing.starts_with(&head), "{listing}");
    assert!(listing.ends_with(&tail), "{listing}");
    assert_eq!(
        memory_slots::edit_target(Some(&home), None, "/c", "local").unwrap(),
        Path::new("/c").join("CLAUDE.local.md")
    );
    assert_eq!(
        memory_slots::edit_target(None, None, "/c", "user").unwrap_err(),
        "HOME not set"
    );
    let mut d = driver("");
    send(&mut d, "/memory edit nothing");
    assert_eq!(last(&d).1, "usage: /memory edit <user|project|local>");
    send(&mut d, "/memory edit auto");
    assert_eq!(last(&d).1, "usage: /memory edit <user|project|local>");
    send(&mut d, "/memory foo");
    assert_eq!(last(&d).1, "Usage: /memory [edit <user|project|local>]");
    send(&mut d, "/memory add bar");
    assert_eq!(last(&d).1, "Usage: /memory [edit <user|project|local>]");
}

struct MemoryTree {
    dir: tempfile::TempDir,
}

impl MemoryTree {
    fn new() -> Self {
        let tree = MemoryTree {
            dir: tempfile::tempdir().unwrap(),
        };
        for sub in [
            "home/.claude",
            "state",
            "outer/proj/.claude",
            "outer/proj/.metacodes",
        ] {
            std::fs::create_dir_all(tree.dir.path().join(sub)).unwrap();
        }
        tree
    }

    fn path(&self, rel: &str) -> std::path::PathBuf {
        self.dir.path().join(rel)
    }

    fn write(&self, rel: &str, body: &str) {
        std::fs::write(self.path(rel), body).unwrap();
    }

    fn cwd(&self) -> String {
        self.path("outer/proj").display().to_string()
    }

    fn rows(&self) -> Vec<(Option<&'static str>, String, bool)> {
        use metacodes_tui::commands::memory as memory_slots;
        let home = self.path("home");
        let state = self.path("state");
        memory_slots::rows(Some(&home), Some(&state), &self.cwd())
            .into_iter()
            .filter_map(|r| {
                let rel = r.path.strip_prefix(self.dir.path()).ok()?;
                Some((
                    r.slot,
                    rel.display().to_string().replace('\\', "/"),
                    r.exists,
                ))
            })
            .collect()
    }

    fn target(&self, slot: &str) -> String {
        use metacodes_tui::commands::memory as memory_slots;
        let home = self.path("home");
        let state = self.path("state");
        memory_slots::edit_target(Some(&home), Some(&state), &self.cwd(), slot)
            .unwrap()
            .strip_prefix(self.dir.path())
            .unwrap()
            .display()
            .to_string()
            .replace('\\', "/")
    }
}

fn row(
    slot: Option<&'static str>,
    rel: &str,
    exists: bool,
) -> (Option<&'static str>, String, bool) {
    (slot, rel.to_string(), exists)
}

#[test]
fn memory_lists_only_agents_md_without_a_new_claude_md() {
    let t = MemoryTree::new();
    t.write("outer/proj/AGENTS.md", "agents");
    assert_eq!(
        t.rows(),
        vec![
            row(Some("user"), "home/.claude/CLAUDE.md", false),
            row(Some("project"), "outer/proj/AGENTS.md", true),
            row(Some("local"), "outer/proj/CLAUDE.local.md", false),
        ]
    );
    assert_eq!(t.target("project"), "outer/proj/AGENTS.md");
}

#[test]
fn memory_lists_only_claude_md() {
    let t = MemoryTree::new();
    t.write("outer/proj/CLAUDE.md", "claude");
    assert_eq!(
        t.rows(),
        vec![
            row(Some("user"), "home/.claude/CLAUDE.md", false),
            row(Some("project"), "outer/proj/CLAUDE.md", true),
            row(Some("local"), "outer/proj/CLAUDE.local.md", false),
        ]
    );
    assert_eq!(t.target("project"), "outer/proj/CLAUDE.md");
}

#[test]
fn memory_lists_every_project_file_in_load_order() {
    let t = MemoryTree::new();
    t.write("outer/proj/AGENTS.md", "agents");
    t.write("outer/proj/CLAUDE.md", "claude");
    t.write("outer/proj/.claude/CLAUDE.md", "dot claude");
    t.write("outer/proj/.metacodes/AGENTS.md", "native");
    t.write("outer/AGENTS.md", "outer agents");
    t.write("outer/CLAUDE.local.md", "outer local");
    t.write("outer/proj/CLAUDE.local.md", "local");
    assert_eq!(
        t.rows(),
        vec![
            row(Some("user"), "home/.claude/CLAUDE.md", false),
            row(None, "outer/AGENTS.md", true),
            row(Some("project"), "outer/proj/CLAUDE.md", true),
            row(None, "outer/proj/.claude/CLAUDE.md", true),
            row(None, "outer/proj/AGENTS.md", true),
            row(None, "outer/proj/.metacodes/AGENTS.md", true),
            row(None, "outer/CLAUDE.local.md", true),
            row(Some("local"), "outer/proj/CLAUDE.local.md", true),
        ]
    );
    let home = t.path("home");
    let state = t.path("state");
    let listing = metacodes_tui::commands::memory::listing(Some(&home), Some(&state), &t.cwd())
        .text()
        .to_string();
    let unlabeled = format!(
        "\n                  {}\n    project instructions, checked into the repo\n",
        t.path("outer").join("AGENTS.md").display()
    );
    assert!(listing.contains(&unlabeled), "{listing}");
}

#[test]
fn memory_lists_the_native_project_and_user_files() {
    let t = MemoryTree::new();
    t.write("outer/proj/.metacodes/AGENTS.md", "native");
    t.write("state/AGENTS.md", "state agents");
    assert_eq!(
        t.rows(),
        vec![
            row(Some("user"), "state/AGENTS.md", true),
            row(Some("project"), "outer/proj/.metacodes/AGENTS.md", true),
            row(Some("local"), "outer/proj/CLAUDE.local.md", false),
        ]
    );
    assert_eq!(t.target("user"), "state/AGENTS.md");
    assert_eq!(t.target("project"), "outer/proj/.metacodes/AGENTS.md");

    t.write("home/.claude/CLAUDE.md", "home claude");
    assert_eq!(
        t.rows()[..2],
        [
            row(Some("user"), "home/.claude/CLAUDE.md", true),
            row(None, "state/AGENTS.md", true),
        ]
    );
}

#[test]
fn memory_leaves_out_files_the_loader_skips() {
    let t = MemoryTree::new();
    t.write("outer/proj/AGENTS.md", " \n\t\r\n");
    t.write("outer/proj/.claude/CLAUDE.md", "dot claude");
    t.write("outer/CLAUDE.md", "\n");
    assert_eq!(
        t.rows(),
        vec![
            row(Some("user"), "home/.claude/CLAUDE.md", false),
            row(Some("project"), "outer/proj/.claude/CLAUDE.md", true),
            row(Some("local"), "outer/proj/CLAUDE.local.md", false),
        ]
    );

    let t = MemoryTree::new();
    t.write("outer/proj/AGENTS.md", "\n");
    assert_eq!(
        t.rows()[1],
        row(Some("project"), "outer/proj/AGENTS.md", true)
    );
}

#[cfg(unix)]
#[test]
fn memory_lists_a_claude_md_linked_to_agents_md_once() {
    let t = MemoryTree::new();
    t.write("outer/proj/AGENTS.md", "agents");
    std::os::unix::fs::symlink("AGENTS.md", t.path("outer/proj/CLAUDE.md")).unwrap();
    assert_eq!(
        t.rows(),
        vec![
            row(Some("user"), "home/.claude/CLAUDE.md", false),
            row(Some("project"), "outer/proj/AGENTS.md", true),
            row(Some("local"), "outer/proj/CLAUDE.local.md", false),
        ]
    );
}

#[cfg(unix)]
#[test]
fn terminal_setup_runs_the_cli_subcommand() {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("fake-metacodes");
    common::runnable::script(
        &script,
        "[ \"$2\" = \"--newline-state\" ] && { cat \"$0.newline\"; exit 0; }\necho \"args: $*\"\necho \"home: $METACODES_HOME\"\n[ \"$2\" = \"--restore\" ] && { echo nothing to restore >&2; exit 1; }\nexit 0\n",
    );
    let answer = dir.path().join("fake-metacodes.newline");
    std::fs::write(&answer, "ctrl-j:restart-terminal\n").unwrap();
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
    assert_eq!(
        d.state.newline.handed,
        Some(Newline::Fallback(
            Fallback::CtrlJ,
            Some(Reason::RestartTerminal)
        ))
    );
    std::fs::write(&answer, "shift-enter\n").unwrap();
    send(&mut d, "/terminal-setup");
    assert!(last(&d).1.starts_with("args: terminal-setup\n"));
    assert_eq!(d.state.newline.handed, Some(Newline::ShiftEnter));
    std::fs::write(&answer, "ctrl-j:setup-available\n").unwrap();
    send(&mut d, "/terminal-setup restore");
    assert_eq!(last(&d).0, CellKind::ResultDanger);
    assert!(last(&d).1.ends_with("nothing to restore"));
    assert_eq!(
        d.state.newline.handed,
        Some(Newline::ShiftEnter),
        "a run that failed changed nothing to ask about"
    );
    std::fs::write(&answer, "usage: metacodes terminal-setup\n").unwrap();
    send(&mut d, "/terminal-setup status");
    assert_eq!(
        d.state.newline.handed,
        Some(Newline::ShiftEnter),
        "an answer that is not a state is not taken"
    );
    send(&mut d, "/terminal-setup now");
    assert_eq!(last(&d).1, "Usage: /terminal-setup [restore | status]");
    let missing = dir.path().join("no-such-metacodes");
    unsafe { std::env::set_var(metacodes_tui::kernel::CLI_BIN_ENV, &missing) };
    send(&mut d, "/terminal-setup status");
    assert_eq!(last(&d).0, CellKind::ResultDanger);
    assert!(
        last(&d).1.starts_with(&format!("{}: ", missing.display())),
        "{}",
        last(&d).1
    );
    assert!(matches!(d.state.phase, metacodes_tui::app::Phase::Input));
}

#[test]
fn vim_and_test_hooks_are_unknown_commands() {
    let mut d = driver("");
    send(&mut d, "/vim");
    send(&mut d, "/md-test");
    let hints: Vec<String> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::WarnMark)
        .map(|c| c.text.clone())
        .collect();
    assert_eq!(
        hints,
        vec![
            "/vim is not a registered command or skill, so it was sent as a message.".to_string(),
            "/md-test is not a registered command or skill, so it was sent as a message."
                .to_string(),
        ]
    );
    assert_eq!(
        d.kernel.inputs,
        vec!["/vim".to_string(), "/md-test".to_string()]
    );
}

fn key(d: &mut Driver, code: KeyCode) {
    d.event(Event::Key(KeyEvent::new(code, KeyModifiers::NONE)));
}

const SKILL_CATALOG: &str = r#"{"schema":"metask.skill-catalog/v1","health":"healthy","skills":[{"invocation_name":"tidy","description":"Tidies files","source":{"source_scope":"workspace"},"user_invocable":true},{"invocation_name":"release","description":"Cuts a release after checking the changelog, bumping every version file and tagging the commit","source":{"source_scope":"user"},"user_invocable":true}],"issues":[{"kind":"invalid"}]}"#;

#[test]
fn skills_dialog_cycles_searches_and_saves_overrides() {
    let mut d = driver("");
    d.kernel
        .json
        .insert(Slot::SkillCatalog, Ok(SKILL_CATALOG.into()));
    d.kernel.json.insert(
        Slot::SkillOverrides,
        Ok(r#"{"settings_path":"/work/project/.claude/settings.local.json","states":[{"name":"tidy","state":"on"},{"name":"release","state":"user-invocable-only"}]}"#.into()),
    );
    send(&mut d, "/skills");
    let calls = json_calls(&d);
    let (slot, catalog) = &calls[0];
    assert_eq!(*slot, Slot::SkillCatalog);
    assert_eq!(catalog["workspace_root"], "/work/project");
    assert_eq!(catalog["user_priority"], 3);
    assert_eq!(catalog["workspace_priority"], 3);
    assert_eq!(calls[1].0, Slot::SkillOverrides);
    assert_eq!(calls[1].1["names"], serde_json::json!(["tidy", "release"]));
    assert_eq!(d.state.skill_count, Some(2));
    let rows = d.rows().join("\n");
    assert!(rows.contains("  Skills\n"), "{rows}");
    assert!(
        rows.contains("2 skills · enter/space to cycle, / to search, Esc to close"),
        "{rows}"
    );
    assert!(rows.contains("  Search:\n"), "{rows}");
    assert!(
        rows.contains("❯ ✔ on         tidy · project · < 20 tok"),
        "{rows}"
    );
    assert!(
        rows.contains("  ◯ user-only  release · user · ~27 tok"),
        "{rows}"
    );
    assert!(
        rows.contains("1 skill did not load · metacodes doctor"),
        "{rows}"
    );

    key(&mut d, KeyCode::Enter);
    key(&mut d, KeyCode::Down);
    key(&mut d, KeyCode::Char(' '));
    let rows = d.rows().join("\n");
    assert!(rows.contains("  ● name-only  tidy"), "{rows}");
    assert!(rows.contains("❯ ✘ off        release"), "{rows}");

    key(&mut d, KeyCode::Char('/'));
    for c in "tid".chars() {
        key(&mut d, KeyCode::Char(c));
    }
    let rows = d.rows().join("\n");
    assert!(
        rows.contains("1/2 skills · type to filter · ↓/enter to select · esc to clear"),
        "{rows}"
    );
    assert!(!rows.contains("release"), "{rows}");
    key(&mut d, KeyCode::Char('x'));
    assert!(d.rows().join("\n").contains("No skills match \"tidx\""));
    key(&mut d, KeyCode::Esc);
    key(&mut d, KeyCode::Esc);
    assert!(d.state.skills_dialog.is_some());
    key(&mut d, KeyCode::Esc);
    assert!(d.state.skills_dialog.is_none());
    let (slot, saved) = json_calls(&d).pop().unwrap();
    assert_eq!(slot, Slot::SkillOverrides);
    assert_eq!(
        saved["changes"],
        serde_json::json!([{"name":"tidy","state":"name-only"},{"name":"release","state":"off"}])
    );
    assert_eq!(
        last(&d),
        (CellKind::ResultDim, "Updated 2 skill overrides".into())
    );

    send(&mut d, "/skills");
    key(&mut d, KeyCode::Esc);
    assert_eq!(last(&d), (CellKind::ResultDim, "No changes".into()));

    d.kernel.json.insert(
        Slot::SkillCatalog,
        Ok(r#"{"skills":[],"issues":[]}"#.into()),
    );
    send(&mut d, "/skills");
    let rows = d.rows().join("\n");
    assert!(
        rows.contains("No skills installed. Add one at .claude/skills/<name>/SKILL.md"),
        "{rows}"
    );
    assert!(
        rows.contains(
            "(also read: ~/.claude/skills, .agents/skills, .codex/skills, .metacodes/skills)"
        ),
        "{rows}"
    );
    key(&mut d, KeyCode::Esc);

    d.kernel
        .json
        .insert(Slot::SkillCatalog, Err("SkillCatalogIncomplete".into()));
    send(&mut d, "/skills");
    assert!(
        d.rows()
            .join("\n")
            .contains("The skill catalog did not load; run with METACODES_LOG=warn to see why.")
    );
}

#[test]
fn skill_sources_keep_existing_directories_by_priority() {
    let dir = tempfile::tempdir().unwrap();
    let root = metacodes_tui::kernel::real_path(dir.path()).unwrap();
    let work = root.join("work");
    let home = root.join("home");
    let state = root.join("state");
    for p in [
        work.join(".metacodes/skills"),
        work.join(".codex/skills"),
        home.join(".claude/skills"),
        state.join("skills"),
    ] {
        std::fs::create_dir_all(p).unwrap();
    }
    let request = metacodes_tui::app::skills::catalog_request(
        &work.display().to_string(),
        Some(&home),
        Some(&state),
    )
    .unwrap();
    let v: serde_json::Value = serde_json::from_str(&request).unwrap();
    let sources: Vec<(String, bool, i64)> = v["sources"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| {
            (
                s["id"].as_str().unwrap().to_string(),
                s["workspace"].as_bool().unwrap(),
                s["priority"].as_i64().unwrap(),
            )
        })
        .collect();
    assert_eq!(
        sources,
        vec![
            ("metacodes.workspace".into(), true, 4),
            ("codex.workspace".into(), true, 1),
            ("metacodes.user".into(), false, 4),
            ("claude.user".into(), false, 2),
        ]
    );
    assert_eq!(v["workspace_home"], home.display().to_string());
    assert!(metacodes_tui::app::skills::catalog_request("/w", None, None).is_none());
}

#[test]
fn logout_signs_out_of_metask_or_a_provider() {
    let mut d = driver("");
    d.kernel.json.insert(
        Slot::AuthLogout,
        Ok(r#"{"provider":"metask","known":true,"removed":{"session":true,"auth_file":false,"key":true},"revocation":"failed","default_cleared":true,"api_key_env":true,"config_warning":null,"shadowed_notice":null}"#.into()),
    );
    send(&mut d, "/logout");
    assert_eq!(
        json_calls(&d)[0].1,
        serde_json::json!({"provider":"metask"})
    );
    assert_eq!(
        last(&d).1,
        "Signed out of Metask: removed the sign-in.\nMetask could not revoke it; it stays valid there until it expires.\nRemoved the stored key for Metask.\nForgot the default model, which was a Metask one.\nMETASK_API_KEY is still set in your shell: the next start signs in with it."
    );
    d.kernel.json.insert(
        Slot::AuthLogout,
        Ok(r#"{"provider":"metask","known":true,"removed":{"session":false,"auth_file":false,"key":false},"revocation":"none","default_cleared":false,"api_key_env":false}"#.into()),
    );
    send(&mut d, "/logout");
    assert_eq!(last(&d).1, "No Metask sign-in was stored.");

    send(&mut d, "/logout a b");
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Usage: /logout [<provider>]".into()
        )
    );
    send(&mut d, "/logout -x");
    assert_eq!(last(&d).1, "Usage: /logout [<provider>]");

    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"providers":[{"id":"metask","aliases":["anthropic"]},{"id":"openrouter","aliases":[]},{"id":"kimi","aliases":["moonshot"]}]}"#.into()),
    );
    send(&mut d, "/logout nope");
    assert_eq!(
        last(&d),
        (CellKind::ResultDanger, "Unknown provider 'nope'".into())
    );
    d.kernel.json.insert(
        Slot::AuthLogout,
        Ok(r#"{"provider":"openrouter","known":true,"label":"OpenRouter","key_grant":true,"accepts":{"key":true,"sign_in":false},"removed":{"key":true,"sign_in":false},"revocation":"none","key_manage_url":"https://openrouter.ai/keys"}"#.into()),
    );
    send(&mut d, "/logout openrouter");
    assert_eq!(
        json_calls(&d)
            .into_iter()
            .rfind(|(s, _)| *s == Slot::AuthLogout)
            .unwrap()
            .1,
        serde_json::json!({"provider":"openrouter"})
    );
    assert_eq!(
        last(&d).1,
        "Removed the OpenRouter key stored on this machine.\nIt still works on OpenRouter until you delete it there: https://openrouter.ai/keys"
    );
    d.kernel.json.insert(
        Slot::AuthLogout,
        Ok(r#"{"provider":"kimi","known":true,"label":"Moonshot Kimi","key_grant":false,"accepts":{"key":true,"sign_in":false},"removed":{"key":false,"sign_in":false},"revocation":"none","key_manage_url":null}"#.into()),
    );
    send(&mut d, "/logout moonshot");
    assert_eq!(
        json_calls(&d)
            .into_iter()
            .rfind(|(s, _)| *s == Slot::AuthLogout)
            .unwrap()
            .1,
        serde_json::json!({"provider":"kimi"})
    );
    assert_eq!(last(&d).1, "No key is stored for Moonshot Kimi.");
    d.kernel.json.insert(Slot::AuthLogout, Err("Busy".into()));
    send(&mut d, "/logout kimi");
    assert_eq!(
        last(&d),
        (CellKind::ResultDanger, "Logout failed: Busy".into())
    );
}

#[test]
fn logout_names_the_key_variables_and_unbinds_a_session_left_without_a_key() {
    let mut d = driver("");
    let home = tempfile::tempdir().unwrap();
    std::fs::write(
        home.path().join(".env"),
        "KIMI_LOCAL_ONLY_6F19=sk-test\nMETASK_API_KEY=mk-test\n",
    )
    .unwrap();
    d.state.state_root = Some(home.path().to_path_buf());
    let env_path = home.path().join(".env").display().to_string();
    d.kernel.json.insert(
        Slot::AuthLogout,
        Ok(r#"{"provider":"metask","known":true,"removed":{"session":true,"auth_file":false,"key":false},"revocation":"none","default_cleared":false,"api_key_env":false}"#.into()),
    );
    send(&mut d, "/logout");
    assert_eq!(
        last(&d).1,
        format!(
            "Signed out of Metask: removed the sign-in.\nMETASK_API_KEY is still set in {env_path}; remove it there to stay signed out."
        )
    );
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"providers":[{"id":"kimi","aliases":[]}]}"#.into()),
    );
    d.kernel.json.insert(
        Slot::Providers,
        Ok(r#"{"providers":[{"id":"kimi","key":{"env":[{"name":"PATH"},{"name":"KIMI_LOCAL_ONLY_6F19"}]}}]}"#.into()),
    );
    d.kernel.json.insert(
        Slot::AuthLogout,
        Ok(r#"{"provider":"kimi","known":true,"label":"Moonshot Kimi","key_grant":false,"accepts":{"key":true,"sign_in":false},"removed":{"key":true,"sign_in":false},"revocation":"none","key_manage_url":null}"#.into()),
    );
    d.state.current_offer = Some(metacodes_tui::app::model_picker::Offer {
        offer_id: "o-kimi".into(),
        provider: "kimi".into(),
        model: "kimi-k3".into(),
        ..Default::default()
    });
    d.kernel.refuse_adopt = Some("no key for kimi".into());
    send(&mut d, "/logout kimi");
    let texts: Vec<String> = d
        .state
        .transcript
        .cells()
        .iter()
        .rev()
        .take(3)
        .map(|c| c.text.clone())
        .collect();
    assert_eq!(
        texts.into_iter().rev().collect::<Vec<_>>(),
        vec![
            "Removed the stored key for Moonshot Kimi.".to_string(),
            "This session was using it: no model is set up now (/model, or /login kimi)."
                .to_string(),
            format!(
                "KIMI_LOCAL_ONLY_6F19 is set in {env_path}; remove it there to stop using that key.\nPATH is set in your shell; unset it to stop using that key."
            ),
        ]
    );
    assert!(d.state.info.unbound.is_some());
    assert_eq!(
        d.kernel.unbound_marks,
        vec![
            "This session was using it: no model is set up now (/model, or /login kimi)."
                .to_string()
        ]
    );
    send(&mut d, "hello");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "This session was using it: no model is set up now (/model, or /login kimi).".into()
        )
    );
}

#[test]
fn logout_when_not_signed_in_does_not_rebind_or_clear_the_active_route() {
    use metacodes_tui::app::Effect;
    use metacodes_tui::app::calls::Ask;
    use metacodes_tui::app::reports::Purpose;
    use metacodes_tui::kernel::Reply;

    let is_metask_rebind = |fx: &[Effect]| {
        fx.iter().any(|e| {
            matches!(
                e,
                Effect::Kernel(Ask::Rebind {
                    purpose: Purpose::MetaskSignedOut,
                    ..
                })
            )
        })
    };

    let mut d = driver("");
    d.state.current_offer = Some(metacodes_tui::app::model_picker::Offer {
        offer_id: "o-metask".into(),
        provider: "metask".into(),
        model: "test-model".into(),
        ..Default::default()
    });
    d.state.credential_label = Some("--api-key".into());
    let fx = reports::reply(
        &mut d.state,
        Purpose::Logout,
        Ok(Reply::Json(
            r#"{"provider":"metask","known":true,"removed":{"session":false,"auth_file":false,"key":false},"revocation":"none","default_cleared":false,"api_key_env":false}"#.into(),
        )),
    );
    assert!(!is_metask_rebind(&fx), "{fx:?}");
    assert_eq!(last(&d).1, "No Metask sign-in was stored.");
    assert_eq!(d.state.info.unbound, None);
    assert_eq!(
        d.state.current_offer.as_ref().map(|o| o.model.as_str()),
        Some("test-model")
    );
    let fx_removed = reports::reply(
        &mut d.state,
        Purpose::Logout,
        Ok(Reply::Json(
            r#"{"provider":"metask","known":true,"removed":{"session":true,"auth_file":false,"key":false},"revocation":"none","default_cleared":false,"api_key_env":false}"#.into(),
        )),
    );
    assert!(is_metask_rebind(&fx_removed), "{fx_removed:?}");
    let fx_default = reports::reply(
        &mut d.state,
        Purpose::Logout,
        Ok(Reply::Json(
            r#"{"provider":"metask","known":true,"removed":{"session":false,"auth_file":false,"key":false},"revocation":"none","default_cleared":true,"api_key_env":false}"#.into(),
        )),
    );
    assert!(is_metask_rebind(&fx_default), "{fx_default:?}");
}

#[test]
fn commands_this_interface_does_not_list_go_to_the_model_with_a_hint() {
    for line in [
        "/btw what is this file for",
        "/recap",
        "/tools",
        "/models",
        "/config",
        "/config path",
        "/loop",
        "/loop on 2",
        "/doctor",
        "/alias",
        "/alias pin work",
        "/providers",
        "/providers refresh",
    ] {
        let mut d = driver("");
        send(&mut d, line);
        let head = line.split_whitespace().next().unwrap();
        assert_eq!(d.kernel.inputs, vec![line.to_string()], "{line}");
        let hints: Vec<String> = d
            .state
            .transcript
            .cells()
            .iter()
            .filter(|c| c.kind == CellKind::WarnMark)
            .map(|c| c.text.clone())
            .collect();
        assert_eq!(hints.len(), 1, "{line}: {:?}", texts(&d));
        assert!(
            hints[0].starts_with(&format!(
                "{head} is not a registered command or skill, so it was sent as a message."
            )),
            "{line}: {}",
            hints[0]
        );
    }
}

#[test]
fn resume_lists_at_most_fifty_sessions_without_a_terminal() {
    let mut d = driver("");
    let sessions: Vec<serde_json::Value> = (1..=55)
        .map(|i| {
            serde_json::json!({
                "session_id": format!("aaaa000000000000000000{i:02}"),
                "display_label": format!("session-title-{i:02}"),
                "title": format!("session-title-{i:02}"),
                "creator_product": "metacodes",
                "message_count": i,
            })
        })
        .collect();
    let json = serde_json::json!({ "sessions": sessions }).to_string();
    metacodes_tui::app::sessions::listed(&mut d.state, "", &json);
    let picker = d.state.resume_picker.as_ref().expect("picker");
    assert_eq!(picker.sessions.len(), 55);
    let text = metacodes_tui::app::sessions::report(picker);
    assert!(text.contains("session-title-01"), "{text}");
    assert!(text.contains("session-title-50"), "{text}");
    assert!(!text.contains("session-title-51"), "{text}");
    assert!(text.contains("and 5 more (55 total)"), "{text}");
    assert!(!text.contains("1) "), "{text}");
    assert!(!text.contains("10) "), "{text}");
    assert!(!text.contains("aaaa00000000000000000001"), "{text}");
    assert!(!text.contains("<id>"), "{text}");
    assert!(!text.contains("<N>"), "{text}");
}

#[test]
fn a_skill_steps_from_name_only_to_user_only() {
    use metacodes_tui::app::skills::SkillState;
    let mut state = SkillState::On;
    let mut seen = Vec::new();
    for _ in 0..4 {
        state = state.next();
        seen.push(state.label());
    }
    assert_eq!(seen, ["name-only", "user-only", "off", "on"]);
}

#[test]
fn add_dir_expands_a_home_relative_path() {
    let home = std::env::var("HOME").expect("HOME");
    let want = metacodes_tui::kernel::real_path(std::path::Path::new(&home))
        .unwrap()
        .display()
        .to_string();
    assert_eq!(
        metacodes_tui::commands::add_dir::resolve("/nowhere", "~/"),
        want
    );
    assert_eq!(
        metacodes_tui::commands::add_dir::resolve("/nowhere", "~/."),
        want
    );
}

#[test]
fn terminal_setup_reads_like_the_in_session_command() {
    use metacodes_tui::commands::terminal_setup::adapt;
    let other = "Terminal: WezTerm. metacodes has no setup for it.\nTo get a newline from Shift+Enter, bind it.\nUntil then, end a line with \\ and press Enter for a newline.\n";
    assert_eq!(
        adapt(other, true),
        "Terminal: WezTerm. metacodes turns its keyboard protocol on for this terminal, so Shift+Enter already inserts a newline. Nothing to set up.\n"
    );
    assert_eq!(adapt(other, false), other);
    assert_eq!(
        adapt(
            "Terminal: not recognized (TERM_PROGRAM is not set). metacodes has no setup for it.\n",
            true
        ),
        "Terminal: not named (TERM_PROGRAM is not set). metacodes turns its keyboard protocol on for this terminal, so Shift+Enter already inserts a newline. Nothing to set up.\n"
    );
    assert_eq!(
        adapt(
            "Mapped Shift+Enter. Undo with metacodes terminal-setup --restore.\n",
            true
        ),
        "Mapped Shift+Enter. Undo with /terminal-setup restore (or metacodes terminal-setup --restore).\n"
    );
}

#[test]
fn the_ctrl_x_prefix_names_the_key_that_completes_it() {
    let mut d = driver("");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('x'),
        KeyModifiers::CONTROL,
    )));
    let footer = d.rows().last().unwrap().clone();
    assert!(
        footer.starts_with(" ctrl+k to stop all background tasks"),
        "{footer:?}"
    );
}

#[test]
fn ctrl_x_ctrl_k_kills_the_background_tasks_and_says_how_many() {
    let mut d = driver("");
    d.kernel.background_shells = 2;
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('x'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('k'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(
        last(&d),
        (CellKind::ResultWarn, "[killed 2 background task(s)]".into())
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('x'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('k'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(last(&d).1, "[killed 0 background task(s)]");
}

#[test]
fn a_due_cron_prompt_runs_as_a_turn_while_idle() {
    let mut d = driver("");
    d.state.cron_poll = true;
    d.kernel.due = vec!["check the build".into(), "tidy the logs".into()];
    d.event(Event::Tick);
    assert!(
        texts(&d)
            .iter()
            .any(|t| t == "[cron fired] check the build"),
        "{:?}",
        texts(&d)
    );
    assert_eq!(d.kernel.inputs, vec!["check the build".to_string()]);
    d.event(Event::Tick);
    assert!(!texts(&d).iter().any(|t| t.contains("tidy the logs")));
    assert_eq!(d.kernel.due, vec!["tidy the logs".to_string()]);
    d.state.clock += std::time::Duration::from_secs(1);
    d.event(Event::Tick);
    assert!(texts(&d).iter().any(|t| t == "[cron fired] tidy the logs"));
    assert!(d.kernel.due.is_empty());
}

#[test]
fn a_session_without_a_model_does_not_fire_cron_prompts() {
    let mut d = driver("");
    d.state.cron_poll = true;
    d.state.info.unbound = Some("no model".into());
    d.kernel.due = vec!["check the build".into()];
    d.event(Event::Tick);
    assert!(d.kernel.inputs.is_empty());
    assert_eq!(d.kernel.due, vec!["check the build".to_string()]);
    d.state.info.unbound = None;
    d.state.clock += std::time::Duration::from_secs(1);
    d.event(Event::Tick);
    assert_eq!(d.kernel.inputs, vec!["check the build".to_string()]);
}

#[test]
fn a_cron_prompt_taken_while_a_reply_streams_runs_after_it() {
    let mut d = driver("user q\nassistant 一半\nassistant 完\nend\n");
    d.state.cron_poll = true;
    d.advance(2);
    assert!(d.state.is_generating());
    d.event(Event::CronDue(Ok(vec!["check the build".into()])));
    assert!(!texts(&d).iter().any(|t| t.contains("check the build")));
    d.event(Event::Tick);
    assert!(!texts(&d).iter().any(|t| t.contains("check the build")));
    d.advance(2);
    assert!(!d.state.is_generating());
    d.event(Event::Tick);
    assert!(
        texts(&d)
            .iter()
            .any(|t| t == "[cron fired] check the build"),
        "{:?}",
        texts(&d)
    );
    assert_eq!(
        d.kernel.inputs.last().map(String::as_str),
        Some("check the build")
    );
    assert!(d.state.pending_cron.is_empty());
}

#[cfg(unix)]
#[test]
fn the_cli_beside_the_installed_program_comes_before_the_path() {
    use metacodes_tui::kernel::cli_program_in;
    use metacodes_tui::kernel::install_dir_of;
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().canonicalize().unwrap().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let tui = bin.join("metacodes-tui");
    std::fs::write(&tui, "").unwrap();
    assert_eq!(install_dir_of(&tui), None);
    std::fs::write(bin.join("metacodes"), "").unwrap();
    assert_eq!(install_dir_of(&tui), Some(bin.clone()));
    let link = dir.path().join("linked-tui");
    std::os::unix::fs::symlink(&tui, &link).unwrap();
    assert_eq!(install_dir_of(&link), Some(bin.clone()));
    assert_eq!(cli_program_in(None, None), "metacodes");
    assert_eq!(
        cli_program_in(None, Some(&bin)),
        bin.join("metacodes").into_os_string()
    );
    assert_eq!(
        cli_program_in(Some("/opt/other".into()), Some(&bin)),
        "/opt/other"
    );
}

#[test]
fn an_unbound_session_never_asks_the_kernel_to_continue_a_goal_or_compact() {
    use metacodes_tui::app::Effect;
    use metacodes_tui::app::calls::Ask;
    let mut d = driver("");
    d.state.info.unbound = Some("no model".into());
    let mut asked = Vec::new();
    for line in ["/goal set tidy the tree", "/goal run 2", "/compact"] {
        let fx = metacodes_tui::commands::dispatch(&mut d.state, line).expect("a command");
        asked.extend(fx.into_iter().filter(|e| {
            matches!(
                e,
                Effect::Kernel(Ask::GoalContinue) | Effect::Kernel(Ask::Compact)
            )
        }));
    }
    assert_eq!(asked.len(), 0);
    assert_eq!(d.state.loop_remaining, None);
    d.state.goal_status = Some("active".into());
    d.state.loop_remaining = Some(2);
    let fx = metacodes_tui::app::goal::after_run(&mut d.state, false);
    assert!(
        !fx.iter()
            .any(|e| matches!(e, Effect::Kernel(Ask::GoalContinue)))
    );
    assert_eq!(d.state.loop_remaining, None);
}

#[test]
fn signing_out_while_the_model_list_downloads_waits_for_it_first() {
    use metacodes_tui::app::Effect;
    use metacodes_tui::app::WAITING_FOR_OFFERS;
    use metacodes_tui::app::calls::Ask;
    use metacodes_tui::kernel::KernelMsg;
    let mut d = driver("");
    let now = d.state.clock;
    let ctrl_o = Event::Key(KeyEvent::new(KeyCode::Char('o'), KeyModifiers::CONTROL));
    let fx = metacodes_tui::app::dispatch(&mut d.state, ctrl_o, now);
    assert!(fx.iter().any(|e| matches!(e, Effect::RefreshOffers)));
    let ask = metacodes_tui::kernel::OffersAsk(1);
    metacodes_tui::app::dispatch(&mut d.state, Event::OffersAsked(Ok(ask)), now);
    let esc = Event::Key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE));
    metacodes_tui::app::dispatch(&mut d.state, esc, now);
    let logout = |d: &mut Driver| {
        metacodes_tui::app::dispatch(&mut d.state, Event::Paste("/logout".into()), now);
        let enter = Event::Key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
        metacodes_tui::app::dispatch(&mut d.state, enter, now)
    };
    let is_logout = |e: &Effect| {
        matches!(
            e,
            Effect::Kernel(Ask::Slot {
                slot: Slot::AuthLogout,
                ..
            })
        )
    };
    let fx = logout(&mut d);
    assert!(!fx.iter().any(is_logout), "{fx:?}");
    assert!(
        fx.iter()
            .any(|e| matches!(e, Effect::AfterFrame(inner) if is_logout(inner))),
        "{fx:?}"
    );
    assert_eq!(
        texts(&d)
            .iter()
            .filter(|t| t.as_str() == WAITING_FOR_OFFERS)
            .count(),
        1
    );
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::Kernel(KernelMsg::OffersRefreshed {
            ask,
            listed: Ok(r#"{"offers":[]}"#.into()),
        }),
        now,
    );
    assert!(!fx.iter().any(|e| matches!(e, Effect::AfterFrame(_))));
    let fx = logout(&mut d);
    assert!(fx.iter().any(is_logout), "{fx:?}");
}

#[test]
fn a_session_left_unbound_has_no_offer_in_use() {
    use metacodes_tui::app::calls::Ask;
    use metacodes_tui::app::reports::Purpose;
    use metacodes_tui::kernel::Reply;
    let offers = r#"{"offers":[{"offer_id":"o-d","offer_revision":1,"provider":"deepseek","channel":"default","model":"deepseek-flash","display_name":"DeepSeek Flash","protocol":"openai_chat"}]}"#;
    let left_unbound_by = |purpose: Purpose, provider: &str, result: Result<Reply, String>| {
        let mut d = driver("");
        d.kernel.json.insert(Slot::Offers, Ok(offers.into()));
        d.state.offer_in_use = Some("o-d".into());
        reports::adopt_offers(&mut d.state, offers);
        assert_eq!(d.state.offer_in_use.as_deref(), Some("o-d"));
        d.event(Event::KernelReply {
            ask: Ask::Rebind {
                purpose,
                provider: provider.into(),
                model: None,
                effort: None,
            },
            result,
        });
        assert!(d.state.info.unbound.is_some(), "{:?}", texts(&d));
        assert_eq!(d.state.offer_in_use, None);
        assert_eq!(d.state.current_offer, None);
    };
    left_unbound_by(
        Purpose::MetaskSignedOut,
        "metask",
        Ok(Reply::Json(
            r#"{"unbound":"Signed out of Metask: no model is set up now."}"#.into(),
        )),
    );
    left_unbound_by(
        Purpose::LoggedOut("deepseek".into()),
        "deepseek",
        Err("MissingCredential".into()),
    );
}
