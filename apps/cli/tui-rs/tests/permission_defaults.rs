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
