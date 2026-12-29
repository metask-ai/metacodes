use std::fs;
use std::path::Path;
use std::path::PathBuf;

use metacodes_tui::app::settings::CliPermissions;
use metacodes_tui::app::settings::PermissionPlaces;
use tempfile::TempDir;

struct Tree {
    _root: TempDir,
    home: PathBuf,
    project: PathBuf,
}

fn tree() -> Tree {
    let root = tempfile::tempdir().unwrap();
    let home = root.path().join("home");
    let project = root.path().join("project");
    fs::create_dir_all(home.join(".claude")).unwrap();
    fs::create_dir_all(project.join(".git")).unwrap();
    fs::create_dir_all(project.join(".claude")).unwrap();
    Tree {
        _root: root,
        home,
        project,
    }
}

fn places(tree: &Tree) -> PermissionPlaces {
    PermissionPlaces {
        managed: None,
        home: Some(tree.home.clone()),
        project_root: Some(tree.project.clone()),
        cli: CliPermissions::default(),
    }
}

fn write(path: &Path, text: &str) {
    fs::write(path, text).unwrap();
}

fn user(tree: &Tree, text: &str) {
    write(&tree.home.join(".claude").join("settings.json"), text);
}

fn shared(tree: &Tree, text: &str) {
    write(&tree.project.join(".claude").join("settings.json"), text);
}

fn local(tree: &Tree, text: &str) {
    write(
        &tree.project.join(".claude").join("settings.local.json"),
        text,
    );
}

#[test]
fn with_no_settings_the_product_default_is_bypass_permissions() {
    let tree = tree();
    let places = places(&tree);
    assert_eq!(places.startup_mode(), "bypassPermissions");
    assert!(!places.bypass_disabled());
}

#[test]
fn a_shared_project_default_mode_is_the_startup_mode() {
    let tree = tree();
    shared(&tree, r#"{"permissions":{"defaultMode":"acceptEdits"}}"#);
    assert_eq!(places(&tree).startup_mode(), "acceptEdits");
}

#[test]
fn a_local_layer_outranks_the_shared_project_and_the_user_layer() {
    let tree = tree();
    user(&tree, r#"{"permissions":{"defaultMode":"dontAsk"}}"#);
    shared(&tree, r#"{"permissions":{"defaultMode":"auto"}}"#);
    local(&tree, r#"{"permissions":{"defaultMode":"default"}}"#);
    assert_eq!(places(&tree).startup_mode(), "default");
}

#[test]
fn the_cli_settings_file_outranks_the_project_layers() {
    let tree = tree();
    shared(&tree, r#"{"permissions":{"defaultMode":"acceptEdits"}}"#);
    let cli = tree.project.join("cli-settings.json");
    write(&cli, r#"{"permissions":{"defaultMode":"dontAsk"}}"#);
    let mut places = places(&tree);
    places.cli.settings = Some(cli);
    assert_eq!(places.startup_mode(), "dontAsk");
}

#[test]
fn the_user_layer_alone_sets_the_startup_mode() {
    let tree = tree();
    user(&tree, r#"{"permissions":{"defaultMode":"auto"}}"#);
    assert_eq!(places(&tree).startup_mode(), "auto");
}

#[test]
fn an_unknown_default_mode_is_fail_closed_to_default_not_bypass() {
    let tree = tree();
    user(&tree, r#"{"permissions":{"defaultMode":"bypas"}}"#);
    assert_eq!(places(&tree).startup_mode(), "default");
}

#[test]
fn disable_bypass_in_any_layer_falls_back_to_default_at_startup() {
    let tree = tree();
    user(
        &tree,
        r#"{"permissions":{"disableBypassPermissionsMode":true}}"#,
    );
    let places = places(&tree);
    assert!(places.bypass_disabled());
    assert_eq!(places.startup_mode(), "default");
}

#[test]
fn disable_bypass_clamps_an_explicit_bypass_default_mode() {
    let tree = tree();
    shared(
        &tree,
        r#"{"permissions":{"defaultMode":"bypassPermissions"}}"#,
    );
    local(
        &tree,
        r#"{"permissions":{"disableBypassPermissionsMode":true}}"#,
    );
    assert_eq!(places(&tree).startup_mode(), "default");
}

#[test]
fn disable_auto_does_not_change_a_bypass_startup() {
    let tree = tree();
    user(&tree, r#"{"permissions":{"disableAutoMode":true}}"#);
    let places = places(&tree);
    assert!(!places.bypass_disabled());
    assert_eq!(places.startup_mode(), "bypassPermissions");
}

#[test]
fn a_user_settings_file_that_does_not_parse_starts_in_default_and_bypass_is_refused() {
    let tree = tree();
    user(
        &tree,
        r#"{"permissions":{"defaultMode":"bypassPermissions""#,
    );
    let places = places(&tree);
    assert_eq!(places.startup_mode(), "default");
    assert!(places.bypass_disabled());
    assert_eq!(
        places.broken_settings_files(),
        vec![tree.home.join(".claude").join("settings.json")]
    );
}

#[test]
fn a_settings_path_that_cannot_be_read_starts_in_default_and_bypass_is_refused() {
    let tree = tree();
    fs::create_dir_all(tree.home.join(".claude").join("settings.json")).unwrap();
    let places = places(&tree);
    assert_eq!(places.startup_mode(), "default");
    assert!(places.bypass_disabled());
}

#[test]
fn a_missing_settings_file_is_not_broken() {
    let tree = tree();
    let places = places(&tree);
    assert!(places.broken_settings_files().is_empty());
    assert_eq!(places.startup_mode(), "bypassPermissions");
}

#[test]
fn a_present_default_mode_that_is_not_a_string_is_default_and_outranks_a_lower_layer() {
    let tree = tree();
    user(&tree, r#"{"permissions":{"defaultMode":"dontAsk"}}"#);
    for value in ["null", "1", "{}"] {
        shared(
            &tree,
            &format!(r#"{{"permissions":{{"defaultMode":{value}}}}}"#),
        );
        assert_eq!(places(&tree).startup_mode(), "default", "{value}");
    }
}

#[test]
fn a_managed_layer_outranks_every_other_layer() {
    let tree = tree();
    let managed = tree.project.join("managed-settings.json");
    write(&managed, r#"{"permissions":{"defaultMode":"dontAsk"}}"#);
    shared(&tree, r#"{"permissions":{"defaultMode":"acceptEdits"}}"#);
    let mut places = places(&tree);
    places.managed = Some(managed);
    assert_eq!(places.startup_mode(), "dontAsk");
}

#[test]
fn a_managed_disable_bypass_applies_to_the_whole_session() {
    let tree = tree();
    let managed = tree.project.join("managed-settings.json");
    write(
        &managed,
        r#"{"permissions":{"disableBypassPermissionsMode":true}}"#,
    );
    user(
        &tree,
        r#"{"permissions":{"defaultMode":"bypassPermissions"}}"#,
    );
    let mut places = places(&tree);
    places.managed = Some(managed);
    assert!(places.bypass_disabled());
    assert_eq!(places.startup_mode(), "default");
}

#[test]
fn the_documented_managed_path_is_the_one_discovered_on_macos_and_linux() {
    let places = PermissionPlaces::discover(Path::new("/nonexistent-project"), None);
    let expected = if cfg!(target_os = "macos") {
        Some(PathBuf::from(
            "/Library/Application Support/ClaudeCode/managed-settings.json",
        ))
    } else if cfg!(target_os = "linux") {
        Some(PathBuf::from("/etc/claude-code/managed-settings.json"))
    } else {
        None
    };
    assert_eq!(places.managed, expected);
}

#[test]
fn a_disable_flag_present_but_not_a_boolean_disables_the_mode() {
    for value in [r#""true""#, "1", "null"] {
        let tree = tree();
        user(
            &tree,
            &format!(
                r#"{{"permissions":{{"disableBypassPermissionsMode":{value},"disableAutoMode":{value}}}}}"#
            ),
        );
        let places = places(&tree);
        assert!(places.bypass_disabled(), "{value}");
        assert!(places.auto_disabled(), "{value}");
        assert_eq!(places.startup_mode(), "default", "{value}");
    }
}

#[test]
fn a_disable_flag_that_is_false_disables_nothing() {
    let tree = tree();
    user(
        &tree,
        r#"{"permissions":{"disableBypassPermissionsMode":false,"disableAutoMode":false}}"#,
    );
    let places = places(&tree);
    assert!(!places.bypass_disabled());
    assert!(!places.auto_disabled());
    assert_eq!(places.startup_mode(), "bypassPermissions");
}

#[test]
fn an_explicit_bypass_or_auto_flag_is_clamped_to_default_when_settings_disable_it() {
    let tree = tree();
    user(
        &tree,
        r#"{"permissions":{"disableBypassPermissionsMode":true}}"#,
    );
    let bypass_places = places(&tree);
    let startup = bypass_places.startup(Some("bypassPermissions"));
    assert_eq!(startup.mode, "default");
    assert_eq!(
        startup.notices,
        vec!["full access is disabled by settings: starting in default".to_string()]
    );

    let auto_tree = tree_with_auto_off();
    let auto_places = places(&auto_tree);
    let startup = auto_places.startup(Some("auto"));
    assert_eq!(startup.mode, "default");
    assert_eq!(
        startup.notices,
        vec!["auto is disabled by settings: starting in default".to_string()]
    );
}

#[test]
fn an_explicit_flag_the_settings_allow_is_kept_without_a_notice() {
    let tree = tree();
    let places = places(&tree);
    let startup = places.startup(Some("bypassPermissions"));
    assert_eq!(startup.mode, "bypassPermissions");
    assert!(startup.notices.is_empty());
    assert_eq!(places.startup(None).mode, "bypassPermissions");
}

#[test]
fn a_settings_file_named_by_settings_that_is_missing_is_broken() {
    let tree = tree();
    let missing = tree.project.join("no-such-settings.json");
    let mut built = places(&tree);
    built.cli.settings = Some(missing.clone());
    let places = built;
    assert_eq!(places.broken_settings_files(), vec![missing.clone()]);
    assert_eq!(places.startup_mode(), "default");
    assert!(places.bypass_disabled());
    let startup = places.startup(None);
    assert_eq!(
        startup.notices,
        vec![format!(
            "settings file {} cannot be read or parsed: starting in default, and full access and auto are off",
            missing.display()
        )]
    );
}

fn tree_with_auto_off() -> Tree {
    let tree = tree();
    user(&tree, r#"{"permissions":{"disableAutoMode":true}}"#);
    tree
}

#[test]
fn full_access_and_full_access_with_a_hyphen_are_settings_names_for_bypass_permissions() {
    for name in ["full_access", "full-access"] {
        let tree = tree();
        user(
            &tree,
            &format!(r#"{{"permissions":{{"defaultMode":"{name}"}}}}"#),
        );
        assert_eq!(places(&tree).startup_mode(), "bypassPermissions", "{name}");
    }
}

#[test]
fn a_full_access_default_mode_under_disable_bypass_starts_in_default_not_auto() {
    let tree = tree();
    user(
        &tree,
        r#"{"permissions":{"defaultMode":"full_access","disableBypassPermissionsMode":true}}"#,
    );
    let places = places(&tree);
    assert_eq!(places.startup_mode(), "default");
    assert!(places.bypass_disabled());
    assert!(places.auto_disabled());
}

#[test]
fn the_other_mode_display_names_do_not_widen_the_settings_vocabulary() {
    for name in [
        "full access",
        "fullaccess",
        "allow rules only",
        "Accept Edits",
    ] {
        let tree = tree();
        user(
            &tree,
            &format!(r#"{{"permissions":{{"defaultMode":"{name}"}}}}"#),
        );
        assert_eq!(places(&tree).startup_mode(), "default", "{name}");
    }
}

#[test]
fn a_settings_file_that_does_not_parse_refuses_auto_and_clamps_an_explicit_auto() {
    let tree = tree();
    user(&tree, r#"{"permissions":{"defaultMode":"auto""#);
    let places = places(&tree);
    assert!(places.auto_disabled());
    assert_eq!(places.startup_mode(), "default");
    let startup = places.startup(Some("auto"));
    assert_eq!(startup.mode, "default");
    assert_eq!(
        startup.notices.last(),
        Some(&"auto is disabled by settings: starting in default".to_string())
    );
}

#[test]
fn disable_bypass_alone_refuses_auto_and_clamps_an_explicit_auto() {
    let tree = tree();
    user(
        &tree,
        r#"{"permissions":{"defaultMode":"auto","disableBypassPermissionsMode":true}}"#,
    );
    let places = places(&tree);
    assert!(places.auto_disabled());
    assert_eq!(places.startup_mode(), "default");
    let startup = places.startup(Some("auto"));
    assert_eq!(startup.mode, "default");
    assert_eq!(
        startup.notices,
        vec!["auto is disabled by settings: starting in default".to_string()]
    );
}

#[test]
fn with_neither_disable_auto_stays_available() {
    let tree = tree();
    user(&tree, r#"{"permissions":{"defaultMode":"auto"}}"#);
    let places = places(&tree);
    assert!(!places.auto_disabled());
    assert_eq!(places.startup_mode(), "auto");
    let startup = places.startup(Some("auto"));
    assert_eq!(startup.mode, "auto");
    assert!(startup.notices.is_empty());
}

#[test]
fn an_explicit_full_access_flag_starts_in_bypass_permissions_unless_settings_disable_it() {
    let tree = tree();
    for name in ["full_access", "full-access"] {
        let startup = places(&tree).startup(Some(name));
        assert_eq!(startup.mode, "bypassPermissions", "{name}");
        assert!(startup.notices.is_empty(), "{name}");
    }
    user(
        &tree,
        r#"{"permissions":{"disableBypassPermissionsMode":true}}"#,
    );
    let startup = places(&tree).startup(Some("full_access"));
    assert_eq!(startup.mode, "default");
    assert_eq!(
        startup.notices,
        vec!["full access is disabled by settings: starting in default".to_string()]
    );
}

#[test]
fn load_checked_names_the_offending_rule_when_over_64_kib() {
    let tree = tree();
    let big = format!("Bash(echo {})", "a".repeat(64 * 1024));
    shared(
        &tree,
        &serde_json::json!({
            "permissions": {
                "allow": ["Read", big]
            }
        })
        .to_string(),
    );
    let err = places(&tree).load_checked().unwrap_err();
    let path = tree.project.join(".claude").join("settings.json");
    assert!(err.contains(&path.display().to_string()), "{err}");
    assert!(err.contains("permissions.allow rule #2"), "{err}");
    assert!(err.contains("Bash(echo aaaa"), "{err}");
    assert!(err.contains("65547 bytes"), "{err}");
    assert!(err.contains("65536"), "{err}");
}

#[test]
fn load_checked_names_the_1025th_rule_across_layers() {
    let tree = tree();
    let project_rules: Vec<String> = (1..=600).map(|i| format!("Bash(proj-{i})")).collect();
    let user_rules: Vec<String> = (1..=425).map(|i| format!("Bash(user-{i})")).collect();
    shared(
        &tree,
        &serde_json::json!({
            "permissions": {
                "allow": project_rules
            }
        })
        .to_string(),
    );
    user(
        &tree,
        &serde_json::json!({
            "permissions": {
                "deny": user_rules
            }
        })
        .to_string(),
    );
    let err = places(&tree).load_checked().unwrap_err();
    let user_path = tree.home.join(".claude").join("settings.json");
    assert!(err.contains(&user_path.display().to_string()), "{err}");
    assert!(err.contains("permissions.deny rule #425"), "{err}");
    assert!(err.contains("Bash(user-425)"), "{err}");
    assert!(err.contains("1024"), "{err}");
}

#[test]
fn load_checked_names_the_rule_that_exceeds_total_bytes_or_cli_limit() {
    let root_tree = tree();
    let chunk: Vec<String> = (1..=17)
        .map(|i| {
            let prefix = format!("Bash(r{i:02}-");
            let pad = 64 * 1024 - prefix.len() - 1;
            format!("{prefix}{})", "x".repeat(pad))
        })
        .collect();
    shared(
        &root_tree,
        &serde_json::json!({
            "permissions": {
                "ask": chunk
            }
        })
        .to_string(),
    );
    let err = places(&root_tree).load_checked().unwrap_err();
    let path = root_tree.project.join(".claude").join("settings.json");
    assert!(err.contains(&path.display().to_string()), "{err}");
    assert!(err.contains("permissions.ask rule #17"), "{err}");
    assert!(err.contains("Bash(r17-"), "{err}");
    assert!(err.contains("1048576"), "{err}");

    let cli_tree = tree();
    let mut cli_places = places(&cli_tree);
    cli_places
        .cli
        .add_allowed(&format!("Read,Bash({})", "z".repeat(64 * 1024)));
    let cli_err = cli_places.load_checked().unwrap_err();
    assert!(cli_err.contains("--allowedTools rule #2"), "{cli_err}");
    assert!(cli_err.contains("Bash(zzzz"), "{cli_err}");
    assert!(cli_err.contains("65536"), "{cli_err}");
}

#[test]
fn load_checked_accepts_rules_at_exact_limits_and_deduplicates() {
    let tree = tree();
    let rules: Vec<String> = (1..=1024).map(|i| format!("Bash(ok-{i})")).collect();
    shared(
        &tree,
        &serde_json::json!({
            "permissions": {
                "allow": rules
            }
        })
        .to_string(),
    );
    user(
        &tree,
        &serde_json::json!({
            "permissions": {
                "allow": ["Bash(ok-1)"]
            }
        })
        .to_string(),
    );
    let loaded = places(&tree).load_checked().expect("exact limit fits");
    assert_eq!(loaded.allow.len(), 1024);
}
