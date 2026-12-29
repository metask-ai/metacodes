mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::skills::adopt_bound;
use metacodes_tui::app::skills::parse_values;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::SkillRun;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;

const REVISION: &str = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1";
const DEPLOY_ID: &str = "d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0";

fn catalog() -> String {
    format!(
        r#"{{"schema":"metask.skill-catalog/v1","catalog_revision":"{REVISION}","health":"healthy","skills":[
{{"invocation_name":"deploy","skill_id":"{DEPLOY_ID}","description":"Deploys the\n  service","argument_hint":"<env>","user_invocable":true,"argument_schema":{{"names":[]}}}},
{{"invocation_name":"tidy","skill_id":"b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0","description":"Tidies","argument_hint":"","user_invocable":true,"argument_schema":{{"names":[]}}}},
{{"invocation_name":"background-only","skill_id":"c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0","description":"Model only","argument_hint":"","user_invocable":false}},
{{"invocation_name":"help","skill_id":"e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0e0","description":"Shadowed","argument_hint":"","user_invocable":true}}],"issues":[]}}"#
    )
}

fn key(d: &mut Driver, code: KeyCode) {
    d.event(Event::Key(KeyEvent::new(code, KeyModifiers::NONE)));
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    key(d, KeyCode::Enter);
}

fn runs(d: &Driver) -> Vec<SkillRun> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::RunSkill(run) => Some(run.clone()),
            _ => None,
        })
        .collect()
}

#[test]
fn skill_rows_join_the_menu_and_run_with_their_arguments() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    adopt_bound(&mut d.state, &catalog());
    d.event(Event::Paste("/de".into()));
    let menu = d.state.slash_menu();
    let deploy = menu
        .iter()
        .find(|c| c.name == "/deploy")
        .expect("deploy row");
    assert_eq!(deploy.desc.english(), "Deploys the service");
    assert_eq!(deploy.hint, "<env>");
    assert!(deploy.takes_args());
    for _ in 0..3 {
        key(&mut d, KeyCode::Backspace);
    }
    d.event(Event::Paste("/".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert!(names.contains(&"/tidy"), "{names:?}");
    assert!(!names.contains(&"/background-only"), "{names:?}");
    assert_eq!(names.iter().filter(|n| **n == "/help").count(), 1);
    key(&mut d, KeyCode::Backspace);

    send(&mut d, r#"/deploy prod "two words""#);
    assert_eq!(
        runs(&d),
        vec![SkillRun {
            skill_id: DEPLOY_ID.into(),
            catalog_revision: REVISION.into(),
            values: vec!["prod".into(), "two words".into()],
        }]
    );
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.kind == CellKind::User && c.text.contains("/deploy prod"))
    );
    assert_eq!(
        d.kernel.inputs.last().map(String::as_str),
        Some(format!("<skill {DEPLOY_ID}>").as_str())
    );
}

#[test]
fn a_bad_argument_list_or_a_model_only_skill_does_not_run() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    adopt_bound(&mut d.state, &catalog());
    send(&mut d, r#"/deploy "unterminated"#);
    let last = d.state.transcript.cells().last().unwrap();
    assert_eq!(
        (last.kind, last.text.as_str()),
        (
            CellKind::ResultDanger,
            "/deploy: invalid Skill arguments: InvalidArguments"
        )
    );
    send(&mut d, "/background-only");
    let last = d.state.transcript.cells().last().unwrap();
    assert_eq!(
        (last.kind, last.text.as_str()),
        (
            CellKind::WarnMark,
            "/background-only is not a registered command or skill, so it was sent as a message."
        )
    );
    assert!(runs(&d).is_empty());
    assert_eq!(d.kernel.inputs, vec!["/background-only".to_string()]);
    assert!(!d.state.is_generating());
}

#[test]
fn skill_values_split_on_blanks_and_keep_quoted_words() {
    assert_eq!(parse_values("").unwrap(), Vec::<String>::new());
    assert_eq!(
        parse_values(" a\t\"b c\"  d ").unwrap(),
        vec!["a".to_string(), "b c".into(), "d".into()]
    );
    assert_eq!(parse_values("\"open"), Err("InvalidArguments"));
    let many = vec!["x"; 65].join(" ");
    assert_eq!(parse_values(&many), Err("InvalidArguments"));
    assert_eq!(
        parse_values(&"y".repeat(1024 * 1024 + 1)),
        Err("ResourceLimit")
    );
}

#[test]
fn a_login_refresh_keeps_the_skill_rows() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    adopt_bound(&mut d.state, &catalog());
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[]}"#.into()),
    );
    d.event(Event::Paste("/ti".into()));
    assert!(d.state.slash_menu().iter().any(|c| c.name == "/tidy"));
    for _ in 0..3 {
        key(&mut d, KeyCode::Backspace);
    }
    let fx = metacodes_tui::app::reports::menu_rows_request();
    let metacodes_tui::app::Effect::Kernel(ask) = fx else {
        panic!("menu rows ask");
    };
    let event = metacodes_tui::app::calls::perform(&mut d.kernel, ask);
    d.event(event);
    d.event(Event::Paste("/ti".into()));
    assert!(d.state.slash_menu().iter().any(|c| c.name == "/tidy"));
}

#[test]
fn a_skill_turned_off_leaves_the_menu_and_says_how_to_turn_it_back_on() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    adopt_bound(&mut d.state, &catalog());
    metacodes_tui::app::skills::adopt_states(
        &mut d.state,
        r#"{"states":[{"name":"tidy","state":"off"},{"name":"deploy","state":"name-only"}]}"#,
    );
    d.event(Event::Paste("/".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert!(!names.contains(&"/tidy"), "{names:?}");
    assert!(names.contains(&"/deploy"), "{names:?}");
    key(&mut d, KeyCode::Backspace);
    send(&mut d, "/tidy now");
    let last = d.state.transcript.cells().last().unwrap();
    assert_eq!(
        (last.kind, last.text.as_str()),
        (
            CellKind::ResultWarn,
            "Skill \"tidy\" is disabled via skillOverrides. Re-enable it in /skills or remove the override from your settings to run it."
        )
    );
    assert!(runs(&d).is_empty());
}

#[test]
fn a_skill_with_a_chinese_name_still_runs_as_a_skill() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    let json = format!(
        r#"{{"schema":"metask.skill-catalog/v1","catalog_revision":"{REVISION}","health":"healthy","skills":[
{{"invocation_name":"部署","skill_id":"{DEPLOY_ID}","description":"部署服务","argument_hint":"","user_invocable":true,"argument_schema":{{"names":[]}}}}],"issues":[]}}"#
    );
    adopt_bound(&mut d.state, &json);
    send(&mut d, "/部署 prod");
    assert_eq!(
        runs(&d),
        vec![SkillRun {
            skill_id: DEPLOY_ID.into(),
            catalog_revision: REVISION.into(),
            values: vec!["prod".into()],
        }]
    );
    assert!(d.kernel.inputs.iter().all(|i| !i.contains("/部署")));
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .all(|c| c.kind != CellKind::WarnMark)
    );
}

#[test]
fn skills_bound_to_another_session_replace_the_rows_and_keep_what_is_turned_off() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    let earlier = catalog().replace("\"tidy\"", "\"sweep\"");
    adopt_bound(&mut d.state, &earlier);
    d.kernel.json.insert(
        Slot::SkillOverrides,
        Ok(r#"{"states":[{"name":"deploy","state":"off"}]}"#.into()),
    );
    d.kernel.rebound_skills = Some(Ok(catalog()));
    d.apply_effects(vec![metacodes_tui::app::Effect::Redraw]);
    let names: Vec<&str> = d.state.skill_rows.iter().map(|r| r.name).collect();
    assert!(names.contains(&"/tidy"), "{names:?}");
    assert!(!names.contains(&"/sweep"), "{names:?}");
    assert!(!names.contains(&"/deploy"), "{names:?}");
    assert_eq!(d.state.skills_unbound, None);
}

#[test]
fn skills_that_could_not_be_bound_say_so_in_skills_and_keep_their_rows() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    adopt_bound(&mut d.state, &catalog());
    d.kernel.json.insert(Slot::SkillCatalog, Ok(catalog()));
    d.kernel
        .json
        .insert(Slot::SkillOverrides, Ok(r#"{"states":[]}"#.into()));
    d.kernel.rebound_skills = Some(Err("InvalidState: no session".into()));
    d.apply_effects(vec![metacodes_tui::app::Effect::Redraw]);
    assert!(d.state.skill_rows.iter().any(|r| r.name == "/deploy"));
    send(&mut d, "/skills");
    let screen = d.rows().join("\n");
    let notice = "Skills do not work in this session: InvalidState: no session.";
    assert!(screen.contains(notice), "{screen}");
    let report = metacodes_tui::app::lines::skills_report(
        d.state.skills_dialog.as_ref().expect("dialog"),
        None,
    );
    assert!(report.starts_with(notice), "{report}");
    key(&mut d, KeyCode::Esc);

    d.kernel.rebound_skills = Some(Ok(catalog()));
    d.apply_effects(vec![metacodes_tui::app::Effect::Redraw]);
    send(&mut d, "/skills");
    assert!(!d.rows().join("\n").contains("Skills do not work"));
}
