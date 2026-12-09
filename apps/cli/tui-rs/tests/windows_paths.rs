use std::ffi::OsString;
use std::path::PathBuf;

use metacodes_tui::app::terminal::web_url;
use metacodes_tui::kernel::home_from;
use metacodes_tui::kernel::without_verbatim;

fn some(s: &str) -> Option<OsString> {
    Some(s.into())
}

#[test]
fn home_prefers_home_then_the_windows_profile() {
    assert_eq!(
        home_from(some("/h"), some(r"C:\Users\p")),
        Some(PathBuf::from("/h"))
    );
    assert_eq!(
        home_from(some(""), some(r"C:\Users\p")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
    assert_eq!(
        home_from(None, some(r"C:\Users\p")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
    assert_eq!(home_from(None, some("")), None);
    assert_eq!(home_from(None, None), None);
}

#[test]
fn a_verbatim_home_or_codex_home_loses_its_prefix_at_the_source() {
    use metacodes_tui::app::skills::codex_home;
    use metacodes_tui::kernel::env_path;
    assert_eq!(
        home_from(some(r"\\?\C:\Users\p"), some(r"C:\Users\q")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
    assert_eq!(
        home_from(some(""), some(r"\\?\UNC\server\home\p")),
        Some(PathBuf::from(r"\\server\home\p"))
    );
    assert_eq!(env_path(some("")), None);
    assert_eq!(env_path(None), None);
    assert_eq!(
        codex_home(some(r"\\?\D:\codex"), std::path::Path::new("/h")),
        PathBuf::from(r"D:\codex")
    );
    assert_eq!(
        codex_home(some(""), std::path::Path::new("/h")),
        PathBuf::from("/h/.codex")
    );
}

#[test]
fn verbatim_drive_and_share_paths_lose_their_prefix() {
    assert_eq!(
        without_verbatim(PathBuf::from(r"\\?\C:\work\repo")),
        PathBuf::from(r"C:\work\repo")
    );
    assert_eq!(
        without_verbatim(PathBuf::from(r"\\?\UNC\server\share\repo")),
        PathBuf::from(r"\\server\share\repo")
    );
}

#[test]
fn a_verbatim_install_path_loses_only_its_prefix() {
    for (verbatim, plain) in [
        (
            r"\\?\C:\Users\someone\AppData\Local\Programs\metacodes\state",
            r"C:\Users\someone\AppData\Local\Programs\metacodes\state",
        ),
        (r"\\?\c:\work", r"c:\work"),
        (r"\\?\D:\", r"D:\"),
        (r"\\?\UNC\server\share", r"\\server\share"),
    ] {
        assert_eq!(
            without_verbatim(PathBuf::from(verbatim)),
            PathBuf::from(plain)
        );
    }
}

#[test]
fn other_paths_stay_as_they_are() {
    for path in [
        "/Users/someone/work",
        r"C:\work",
        r"\\server\share",
        r"\\?\Volume{1234}\work",
        r"\\.\C:\work",
        r"\\?\GLOBALROOT\Device\HarddiskVolume1",
        r"C:\\?\work",
        "",
    ] {
        assert_eq!(without_verbatim(PathBuf::from(path)), PathBuf::from(path));
    }
}

#[test]
fn only_plain_web_addresses_are_handed_to_the_browser() {
    assert!(web_url("https://example.com/login?a=1&b=2"));
    assert!(web_url("HTTP://example.com"));
    assert!(!web_url(r"C:\Windows\System32\calc.exe"));
    assert!(!web_url("file:///C:/Windows/System32/calc.exe"));
    assert!(!web_url("https://example.com/a b"));
    assert!(!web_url("https://example.com/\"x"));
    assert!(!web_url("https://example.com/\nx"));
    assert!(!web_url("javascript:alert(1)"));
}

#[test]
fn the_rescue_sequence_still_ends_every_mode_it_started() {
    let all = metacodes_tui::term::undo::sequence(true, true);
    for part in [
        metacodes_tui::term::undo::SYNC_END,
        metacodes_tui::term::undo::PASTE_OFF,
        metacodes_tui::term::MOUSE_DISABLE,
        metacodes_tui::term::undo::KITTY_POP,
        metacodes_tui::term::undo::MODIFY_OTHER_KEYS_OFF,
        metacodes_tui::term::AUTOWRAP_ON,
        metacodes_tui::term::undo::LEAVE_ALT,
        metacodes_tui::term::undo::SHOW_CURSOR,
    ] {
        assert!(all.contains(part), "{part:?} missing");
    }
    let plain = metacodes_tui::term::undo::sequence(false, false);
    assert!(!plain.contains(metacodes_tui::term::MOUSE_DISABLE));
    assert!(!plain.contains(metacodes_tui::term::undo::KITTY_POP));
    assert!(!plain.contains(metacodes_tui::term::undo::MODIFY_OTHER_KEYS_OFF));
}

#[cfg(windows)]
mod windows {
    use std::path::Path;
    use std::path::PathBuf;

    use metacodes_tui::commands::add_dir;
    use metacodes_tui::kernel::real_path;
    use metacodes_tui::kernel::resolve_state_root;

    fn verbatim(path: &Path) -> PathBuf {
        PathBuf::from(format!(r"\\?\{}", path.display()))
    }

    fn plain(path: &Path) -> bool {
        !path.to_string_lossy().starts_with(r"\\?\")
    }

    #[test]
    fn a_relative_install_state_root_joins_onto_a_plain_path_from_a_verbatim_exe() {
        let prefix = tempfile::tempdir().unwrap();
        let prefix = real_path(prefix.path()).unwrap();
        let manifest = prefix.join(r"etc\metacodes\install.json");
        std::fs::create_dir_all(manifest.parent().unwrap()).unwrap();
        std::fs::write(
            &manifest,
            r#"{"schema_version":"metacodes-install-v1","state_root":"state"}"#,
        )
        .unwrap();
        let exe = verbatim(&prefix.join(r"bin\metacodes-tui.exe"));
        let root = resolve_state_root(None, None, Some(&exe), None).unwrap();
        assert_eq!(root, prefix.join("state"));
        assert!(plain(&root), "{}", root.display());
    }

    #[test]
    fn a_verbatim_state_dir_home_or_install_root_reaches_the_kernel_plain() {
        let some = |s: &str| Some(std::ffi::OsString::from(s));
        assert_eq!(
            resolve_state_root(Some(Path::new(r"\\?\C:\state\")), None, None, None),
            Ok(PathBuf::from(r"C:\state"))
        );
        assert_eq!(
            resolve_state_root(None, some(r"\\?\D:\shared\.metacodes"), None, None),
            Ok(PathBuf::from(r"D:\shared\.metacodes"))
        );
        assert_eq!(
            resolve_state_root(None, None, None, some(r"\\?\C:\Users\someone")),
            Ok(PathBuf::from(r"C:\Users\someone\.metacodes"))
        );
        let prefix = tempfile::tempdir().unwrap();
        let prefix = real_path(prefix.path()).unwrap();
        let manifest = prefix.join(r"etc\metacodes\install.json");
        std::fs::create_dir_all(manifest.parent().unwrap()).unwrap();
        std::fs::write(
            &manifest,
            r#"{"schema_version":"metacodes-install-v1","state_root":"\\\\?\\C:\\shared\\state"}"#,
        )
        .unwrap();
        let exe = prefix.join(r"bin\metacodes-tui.exe");
        assert_eq!(
            resolve_state_root(None, None, Some(&exe), None),
            Ok(PathBuf::from(r"C:\shared\state"))
        );
    }

    #[test]
    fn a_verbatim_home_and_state_root_reach_the_skill_catalog_plain() {
        let base = tempfile::tempdir().unwrap();
        let base = real_path(base.path()).unwrap();
        let (work, home, state) = (base.join("work"), base.join("home"), base.join("state"));
        for dir in [
            work.join(r".metacodes\skills"),
            home.join(r".claude\skills"),
            state.join("skills"),
        ] {
            std::fs::create_dir_all(dir).unwrap();
        }
        let request = metacodes_tui::app::skills::catalog_request(
            &verbatim(&work).display().to_string(),
            Some(&verbatim(&home)),
            Some(&verbatim(&state)),
        )
        .unwrap();
        let v: serde_json::Value = serde_json::from_str(&request).unwrap();
        assert_eq!(v["workspace_root"], work.display().to_string());
        assert_eq!(v["workspace_home"], home.display().to_string());
        let roots: Vec<&str> = v["sources"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| s["root"].as_str().unwrap())
            .collect();
        let want = [
            work.join(".metacodes/skills"),
            state.join("skills"),
            home.join(".claude/skills"),
        ];
        assert_eq!(roots.len(), want.len(), "{request}");
        for (root, want) in roots.iter().zip(want) {
            assert_eq!(*root, want.display().to_string());
            assert!(!root.starts_with(r"\\?\"), "{root}");
        }
    }

    #[test]
    fn the_running_exe_resolves_to_a_plain_path() {
        let exe = real_path(&std::env::current_exe().unwrap()).unwrap();
        assert!(plain(&exe), "{}", exe.display());
    }

    #[test]
    fn add_dir_hands_the_kernel_a_plain_path() {
        let work = tempfile::tempdir().unwrap();
        std::fs::create_dir(work.path().join("extra")).unwrap();
        let cwd = work.path().display().to_string();
        let extra = real_path(&work.path().join("extra")).unwrap();
        assert!(plain(&extra), "{}", extra.display());
        assert_eq!(add_dir::resolve(&cwd, "extra"), extra.display().to_string());
        let absolute = verbatim(&extra);
        assert_eq!(
            add_dir::resolve(&cwd, &absolute.display().to_string()),
            extra.display().to_string()
        );
        let missing = verbatim(&extra.join("missing"));
        assert_eq!(
            add_dir::resolve(&cwd, &missing.display().to_string()),
            extra.join("missing").display().to_string()
        );
    }
}
