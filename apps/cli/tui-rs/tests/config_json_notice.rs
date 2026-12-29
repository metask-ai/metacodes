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

const THEME_IGNORED: &str = "theme is ignored; the colors follow the terminal background";
const MONO_IGNORED: &str =
    "theme is ignored; to turn the colors off, start with --no-theme or set NO_COLOR=1";

fn start(config: Option<&str>, args: &[&str], env: &[(&str, &str)]) -> Session {
    let (mut spec, dir) = Spawn::demo(SCRIPT, 300, 30);
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    if let Some(text) = config {
        std::fs::write(state.join("config.json"), text).unwrap();
    }
    spec.args
        .extend(["--state-dir".to_string(), state.display().to_string()]);
    spec.args.extend(args.iter().map(|a| a.to_string()));
    spec.env
        .extend(env.iter().map(|(k, v)| (k.to_string(), v.to_string())));
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s
}

fn ending_with(s: &Session, text: &str) -> usize {
    s.lines().iter().filter(|l| l.ends_with(text)).count()
}

fn count(s: &Session, text: &str) -> usize {
    s.lines().iter().filter(|l| l.contains(text)).count()
}

fn draws_unicode_rules(s: &Session) -> bool {
    s.lines().iter().any(|l| l.contains("────"))
}

fn draws_ascii_rules(s: &Session) -> bool {
    s.lines().iter().any(|l| l.starts_with("----"))
}

fn writes_colors(s: &Session) -> bool {
    s.raw.windows(5).any(|w| w == b"\x1b[38;")
}

#[test]
fn a_saved_theme_is_named_once_and_the_colors_follow_the_terminal() {
    for value in ["light", "dark", "auto", "sepia"] {
        let mut s = start(
            Some(&format!(r#"{{"model":"m","theme":"{value}"}}"#)),
            &[],
            &[],
        );
        s.wait_to_show("box-drawing rules", true, draws_unicode_rules);
        assert_eq!(count(&s, "theme is ignored"), 0, "{value}\n{}", s.dump());
        assert_eq!(count(&s, MONO_IGNORED), 0, "{value}\n{}", s.dump());
        assert!(draws_unicode_rules(&s), "{value}\n{}", s.dump());
        assert!(writes_colors(&s), "{value}");
    }
}

#[test]
fn a_saved_mono_theme_is_named_once_with_the_ways_to_turn_colors_off() {
    for value in ["mono", "monochrome"] {
        let mut s = start(
            Some(&format!(r#"{{"model":"m","theme":"{value}"}}"#)),
            &[],
            &[],
        );
        s.wait_to_show("the whole notice", 1, |s| ending_with(s, MONO_IGNORED));
        assert_eq!(count(&s, MONO_IGNORED), 1, "{value}\n{}", s.dump());
        assert_eq!(count(&s, THEME_IGNORED), 0, "{value}\n{}", s.dump());
        assert!(draws_unicode_rules(&s), "{value}\n{}", s.dump());
        assert!(!draws_ascii_rules(&s), "{value}\n{}", s.dump());
    }
}

#[test]
fn a_saved_theme_and_permission_mode_are_each_named_once() {
    let mut s = start(
        Some(r#"{"model":"m","theme":"mono","permission_mode":"dontAsk"}"#),
        &[],
        &[],
    );
    s.wait_to_show("both whole notices", (1, 1), |s| {
        (ending_with(s, MONO_IGNORED), ending_with(s, IGNORED))
    });
    assert_eq!(count(&s, MONO_IGNORED), 1, "{}", s.dump());
    assert_eq!(count(&s, IGNORED), 1, "{}", s.dump());
}

#[test]
fn a_saved_light_theme_with_permission_mode_only_names_permission_mode() {
    let mut s = start(
        Some(r#"{"model":"m","theme":"light","permission_mode":"dontAsk"}"#),
        &[],
        &[],
    );
    s.wait_to_show("the permission_mode notice", 1, |s| ending_with(s, IGNORED));
    assert_eq!(count(&s, IGNORED), 1, "{}", s.dump());
    assert_eq!(count(&s, "theme is ignored"), 0, "{}", s.dump());
}

#[test]
fn a_nested_theme_or_none_at_all_is_not_named() {
    for config in [
        Some(r#"{"model":"m","presets":{"x":{"theme":"mono"}}}"#),
        Some(r#"{"model":"m"}"#),
        Some("not json"),
        None,
    ] {
        let s = start(config, &[], &[]);
        assert_eq!(count(&s, THEME_IGNORED), 0, "{config:?}\n{}", s.dump());
        assert_eq!(count(&s, MONO_IGNORED), 0, "{config:?}\n{}", s.dump());
    }
}

#[test]
fn no_theme_and_no_color_still_turn_the_colors_off_with_a_saved_theme() {
    let mut s = start(
        Some(r#"{"model":"m","theme":"light"}"#),
        &["--no-theme"],
        &[],
    );
    s.wait_to_show("ASCII rules", true, draws_ascii_rules);
    assert!(!writes_colors(&s), "{}", s.dump());
    let mut s = start(
        Some(r#"{"model":"m","theme":"light"}"#),
        &[],
        &[("NO_COLOR", "1")],
    );
    s.wait_to_show("box-drawing rules", true, draws_unicode_rules);
    assert!(!writes_colors(&s), "{}", s.dump());
    let mut s = start(None, &[], &[]);
    s.wait_to_show("box-drawing rules", true, draws_unicode_rules);
    assert!(writes_colors(&s), "{}", s.dump());
}
