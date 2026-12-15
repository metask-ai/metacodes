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
