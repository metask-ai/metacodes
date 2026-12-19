mod common;

use common::*;

const SCRIPT: &str = "await-input\nassistant ok\nend\n";
const IGNORED: &str = "permission_mode is ignored; set the start mode with --permission or permissions.defaultMode in .claude/settings.json";

fn start_with_config(config: Option<&str>) -> Session {
    let (mut spec, dir) = Spawn::demo(SCRIPT, 300, 30);
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    if let Some(text) = config {
        std::fs::write(state.join("config.json"), text).unwrap();
    }
    spec.args
        .extend(["--state-dir".to_string(), state.display().to_string()]);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s
}

fn shown(s: &Session) -> usize {
    s.lines().iter().filter(|l| l.contains(IGNORED)).count()
}

#[test]
fn a_top_level_permission_mode_in_config_json_is_named_once_and_sets_no_mode() {
    let mut s = start_with_config(Some(r#"{"model":"m","permission_mode":"dontAsk"}"#));
    let config = s.dir.path().join("state").join("config.json");
    let notice = format!("{}: {IGNORED}", config.display());
    s.wait_to_show("the whole notice", 1, |s| {
        s.lines().iter().filter(|l| l.ends_with(&notice)).count()
    });
    assert_eq!(shown(&s), 1, "{}", s.dump());
    assert!(
        s.lines()
            .iter()
            .any(|l| l.contains(&format!("{}: {IGNORED}", config.display()))),
        "{}",
        s.dump()
    );
    assert!(!s.footer().contains("allow rules only"), "{}", s.dump());
}

#[test]
fn a_nested_permission_mode_or_none_at_all_is_not_named() {
    for config in [
        Some(r#"{"model":"m","presets":{"x":{"permission_mode":"dontAsk"}}}"#),
        Some(r#"{"model":"m"}"#),
        Some("not json"),
        None,
    ] {
        let s = start_with_config(config);
        assert_eq!(shown(&s), 0, "{config:?}\n{}", s.dump());
    }
}
