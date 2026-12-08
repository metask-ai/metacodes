mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::dispatch;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::event::AgentLifecycle;
use metacodes_tui::kernel::event::TasksChanged;
use metacodes_tui::view;
use ratatui::Terminal;
use ratatui::backend::TestBackend;

const AGENTS: &str = r#"event {"agent_lifecycle":{"spawned":{"id":"a1","agent_type":"Explore","desc":"Find the config","foreground":true}}}
event {"agent_lifecycle":{"spawned":{"id":"a2","agent_type":"Explore","desc":"Read the docs","foreground":true}}}
event {"agent_lifecycle":{"status":{"id":"a1","state":"running","turns":1,"tool_calls":2}}}
event {"agent_lifecycle":{"done":{"id":"a2","state":"done","turns":2,"tool_calls":3,"tokens":17300}}}
"#;

const TASKS: &str = r#"tasks {"tasks":[{"id":"1","subject":"Write tests","active_form":"Writing tests","status":"in_progress","claim_seq":1},{"id":"2","subject":"Ship it","status":"pending"},{"id":"3","subject":"Plan","status":"completed"},{"id":"4","subject":"Gone","status":"deleted"}]}
"#;

fn driver(script: &str, steps: usize) -> Driver {
    let mut d = Driver::new(script, 80, 24, Path::new("/work/project"));
    d.advance(steps);
    d
}

fn activity(d: &Driver) -> Vec<String> {
    view::activity_lines(&d.state, d.state.width)
        .iter()
        .map(|l| l.to_string())
        .collect()
}

fn tick(d: &mut Driver, after: Duration) {
    let now = d.state.clock + after;
    dispatch(&mut d.state, Event::Tick, now);
}

#[test]
fn lifecycle_and_task_events_decode_from_the_wire_shape() {
    assert_eq!(
        CoreEvent::decode(r#"{"tasks_changed":{"invalidated":{}}}"#).unwrap(),
        CoreEvent::TasksChanged(TasksChanged::Invalidated)
    );
    assert_eq!(
        CoreEvent::decode(
            r#"{"tasks_changed":{"task":{"id":"7","state":"completed","claimed_by":""}}}"#
        )
        .unwrap(),
        CoreEvent::TasksChanged(TasksChanged::Task {
            id: "7".into(),
            state: "completed".into()
        })
    );
    assert!(matches!(
        CoreEvent::decode(r#"{"agent_lifecycle":{"done":{"id":"a","state":"failed","turns":1,"tool_calls":0,"tokens":5}}}"#)
            .unwrap(),
        CoreEvent::AgentLifecycle(AgentLifecycle::Done { tokens: 5, .. })
    ));
}

#[test]
fn agent_tree_follows_the_zig_layout() {
    let script = format!("user q\n{AGENTS}end\n");
    let mut d = driver(&script, 5);
    assert_eq!(
        activity(&d)[1..],
        [
            "⏺ Running 1 Explore agent…",
            "   ├ Find the config · 2 tool uses",
            "   │  ⎿ Initializing…",
            "   └ Read the docs · 3 tool uses · 17.3k tokens",
            "      ⎿ Done",
        ]
    );
    tick(&mut d, Duration::from_secs(3));
    d.state.in_tmux = true;
    assert!(
        activity(&d).iter().all(|line| !line.contains("ctrl+b")),
        "{:?}",
        activity(&d)
    );
}

#[test]
fn the_shortcut_sheet_does_not_offer_ctrl_b_which_has_no_handler() {
    for line in metacodes_tui::view::SHORTCUTS {
        assert!(!line.contains("ctrl + b"), "{line}");
        assert!(!line.contains("background"), "{line}");
    }
}

#[test]
fn finished_agents_stay_until_the_next_message() {
    let script = format!(
        "user q\n{AGENTS}event {{\"agent_lifecycle\":{{\"done\":{{\"id\":\"a1\",\"state\":\"failed\",\"turns\":1,\"tool_calls\":1}}}}}}\nend\nuser again\nend\n"
    );
    let mut d = driver(&script, 7);
    assert_eq!(activity(&d)[0], "⏺ 2 subagents finished");
    d.advance(1);
    assert!(d.state.agents.is_empty());
}

#[test]
fn task_list_shows_icons_ages_out_completed_rows_and_toggles() {
    let script = format!("user q\n{TASKS}end\n");
    let mut d = driver(&script, 3);
    assert_eq!(
        activity(&d),
        ["  ◼ Writing tests", "  ◻ Ship it", "  ✓ Plan"]
    );
    tick(&mut d, Duration::from_secs(31));
    assert_eq!(activity(&d), ["  ◼ Writing tests", "  ◻ Ship it"]);
    let now = d.state.clock;
    dispatch(
        &mut d.state,
        Event::Key(KeyEvent::new(KeyCode::Char('t'), KeyModifiers::CONTROL)),
        now,
    );
    assert!(activity(&d).is_empty());
}

#[test]
fn task_list_keeps_current_work_when_it_overflows() {
    let mut rows: Vec<String> = (1..=20)
        .map(|i| format!(r#"{{"id":"{i}","subject":"task {i}","status":"pending"}}"#))
        .collect();
    rows.push(r#"{"id":"old","subject":"old work","status":"in_progress","claim_seq":1}"#.into());
    rows.push(r#"{"id":"new","subject":"new work","status":"in_progress","claim_seq":5}"#.into());
    let script = format!("user q\ntasks {{\"tasks\":[{}]}}\nend\n", rows.join(","));
    let d = driver(&script, 3);
    let lines = activity(&d);
    assert_eq!(lines.len(), 12);
    assert!(lines.contains(&"  ◼ new work".to_string()), "{lines:#?}");
    assert!(lines.contains(&"  ◼ old work".to_string()), "{lines:#?}");
    assert_eq!(lines.last().unwrap(), "  … +11 more");
    assert_eq!(view::panel::budget(24), 12);
    assert_eq!(view::panel::budget(10), 2);
    assert_eq!(view::panel::budget(8), 0);
}

#[test]
fn panel_80x24() {
    let script = format!("user q\n{AGENTS}{TASKS}end\n");
    let d = driver(&script, 6);
    let mut term = Terminal::new(TestBackend::new(80, 24)).unwrap();
    term.draw(|f| view::render(&d.state, f)).unwrap();
    insta::assert_snapshot!(format!("{}", term.backend()));
}

fn msg(
    role: &str,
    origin: &str,
    blocks: Vec<metacodes_tui::kernel::event::SavedBlock>,
) -> metacodes_tui::kernel::event::SavedMessage {
    metacodes_tui::kernel::event::SavedMessage {
        role: role.into(),
        origin: origin.into(),
        blocks,
        ..Default::default()
    }
}

fn block(kind: &str) -> metacodes_tui::kernel::event::SavedBlock {
    metacodes_tui::kernel::event::SavedBlock {
        kind: kind.into(),
        ..Default::default()
    }
}

#[test]
fn resumed_sessions_replay_prompts_answers_and_tool_cards() {
    use metacodes_tui::app::replay;
    let text = |t: &str| metacodes_tui::kernel::event::SavedBlock {
        text: t.into(),
        ..block("text")
    };
    let messages = vec![
        msg(
            "user",
            "participant",
            vec![
                metacodes_tui::kernel::event::SavedBlock {
                    host_injected: true,
                    ..text("<system-reminder>x</system-reminder>")
                },
                text(
                    "<system-reminder>\nThe host application provided the following context for this request:\n# currentDate\nToday.\n</system-reminder>\nlook at src",
                ),
                block("image"),
            ],
        ),
        msg(
            "assistant",
            "participant",
            vec![
                text("Sure."),
                metacodes_tui::kernel::event::SavedBlock {
                    id: "t1".into(),
                    name: "Bash".into(),
                    input: r#"{"command":"ls"}"#.into(),
                    ..block("tool_use")
                },
            ],
        ),
        msg(
            "user",
            "participant",
            vec![metacodes_tui::kernel::event::SavedBlock {
                tool_use_id: "t1".into(),
                content: "a\nb".into(),
                ..block("tool_result")
            }],
        ),
        msg("user", "host", vec![text("host reminder")]),
        msg(
            "user",
            "participant",
            vec![metacodes_tui::kernel::event::SavedBlock {
                host_injected: true,
                ..text("injected")
            }],
        ),
        msg("assistant", "participant", vec![text("Done.")]),
    ];
    let mut d = driver("", 0);
    replay(&mut d.state, &messages);
    let lines: Vec<String> = d
        .state
        .transcript
        .plain_lines(80)
        .into_iter()
        .filter(|l| !l.trim().is_empty())
        .skip(4)
        .collect();
    assert_eq!(
        lines,
        [
            "❯ look at src [image]",
            "⏺ Sure.",
            "⏺ Ran 1 shell command",
            "  ⎿  $ ls",
            "⏺ Done.",
        ]
    );
    assert!(d.state.live_cards.is_empty());

    let many: Vec<_> = (0..250)
        .map(|i| {
            if i % 2 == 0 {
                msg("user", "participant", vec![text(&format!("q{i}"))])
            } else {
                msg("assistant", "participant", vec![text(&format!("a{i}"))])
            }
        })
        .collect();
    let mut d = driver("", 0);
    replay(&mut d.state, &many);
    let lines = d.state.transcript.plain_lines(80);
    assert!(
        lines.contains(
            &"… 50 earlier messages · ctrl+x ctrl+o shows the whole conversation".to_string()
        ),
        "{lines:#?}"
    );
    assert!(lines.contains(&"❯ q50".to_string()));
    assert!(!lines.contains(&"❯ q48".to_string()));
}
