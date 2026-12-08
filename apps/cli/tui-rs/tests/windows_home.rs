#![cfg(windows)]

use std::path::PathBuf;

use metacodes_tui::kernel::real_path;

fn verbatim(path: &std::path::Path) -> PathBuf {
    PathBuf::from(format!(r"\\?\{}", path.display()))
}

#[test]
fn a_verbatim_home_and_codex_home_reach_the_kernel_plain() {
    let base = tempfile::tempdir().unwrap();
    let base = real_path(base.path()).unwrap();
    let (home, codex, work) = (base.join("home"), base.join("codex"), base.join("work"));
    for dir in [codex.join("skills"), work.clone()] {
        std::fs::create_dir_all(dir).unwrap();
    }
    unsafe {
        std::env::set_var("HOME", verbatim(&home));
        std::env::set_var("USERPROFILE", verbatim(&home));
        std::env::set_var("CODEX_HOME", verbatim(&codex));
    }

    assert_eq!(metacodes_tui::kernel::home_dir(), Some(home.clone()));

    let request = metacodes_tui::app::skills::catalog_request(
        &work.display().to_string(),
        metacodes_tui::kernel::home_dir().as_deref(),
        None,
    )
    .unwrap();
    let v: serde_json::Value = serde_json::from_str(&request).unwrap();
    assert_eq!(v["workspace_home"], home.display().to_string());
    assert_eq!(
        v["sources"][0]["root"],
        codex.join("skills").display().to_string(),
        "{request}"
    );

    #[cfg(feature = "kernel")]
    {
        let config = metacodes_tui::kernel::real::RealConfig::new(
            base.join("state"),
            work.clone(),
            String::new(),
            String::new(),
        );
        assert_eq!(config.workspace_home, Some(home.clone()));
        assert_eq!(config.home_text(), home.display().to_string());
    }
}
