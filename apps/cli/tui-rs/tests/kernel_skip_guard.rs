#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::SkipKind;

fn tests_dir() -> std::path::PathBuf {
    let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
    std::path::PathBuf::from(dir).join("tests")
}

fn test_sources() -> Vec<(String, String)> {
    let mut sources: Vec<(String, String)> = std::fs::read_dir(tests_dir())
        .expect("read tests")
        .map(|entry| entry.expect("tests entry").path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "rs"))
        .map(|path| {
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            let text = std::fs::read_to_string(&path).expect("read test source");
            (name, text)
        })
        .collect();
    sources.sort();
    sources
}

fn calls<'a>(text: &'a str, prefix: &str) -> Vec<&'a str> {
    text.match_indices(prefix)
        .map(|(at, _)| {
            let rest = &text[at + prefix.len()..];
            let end = rest.find(')').expect("closing parenthesis");
            &rest[..end]
        })
        .collect()
}

fn tree_version() -> (u32, u32, u32) {
    let raw = include_str!("../../../../sdk/VERSION").trim();
    let core = raw.split(['-', '+']).next().unwrap_or(raw);
    let parts: Vec<u32> = core
        .split('.')
        .map(|p| p.parse().expect("version part"))
        .collect();
    match parts.as_slice() {
        [major, minor, patch] => (*major, *minor, *patch),
        _ => panic!("sdk/VERSION {raw}"),
    }
}

#[test]
fn a_kernel_older_than_the_test_needs_skips_and_one_new_enough_runs() {
    assert_eq!(kernel_support::skips_for_abi_revision(36, 34, 37), Ok(true));
    assert_eq!(kernel_support::skips_for_abi_revision(37, 34, 37), Ok(true));
    assert_eq!(
        kernel_support::skips_for_abi_revision(36, 36, 37),
        Ok(false)
    );
    assert_eq!(
        kernel_support::skips_for_abi_revision(36, 38, 37),
        Ok(false)
    );
}

#[test]
fn this_trees_kernel_runs_every_revision_this_tree_has() {
    for tree in [34, 37, 38] {
        for needed in 0..=tree {
            assert_eq!(
                kernel_support::skips_for_abi_revision(needed, tree, tree),
                Ok(false),
                "needed {needed} on tree {tree}"
            );
        }
    }
}

#[test]
fn a_revision_newer_than_this_tree_is_refused_instead_of_skipping_everywhere() {
    for linked in [34, 37, 38] {
        let refused = kernel_support::skips_for_abi_revision(39, linked, 38)
            .expect_err("a revision this tree does not have");
        assert!(
            refused.contains("39") && refused.contains("38"),
            "{refused}"
        );
    }
}

#[test]
fn the_tree_revision_comes_from_the_bindings_constant() {
    let raw = "pub const OTHER: u32 = 1;\npub const METASK_AGENTCORE_ABI_REVISION: u32 = 41;\n";
    assert_eq!(kernel_support::abi_revision_from_bindings(raw), 41);
    assert!(kernel_support::tree_abi_revision() >= 37);
}

#[test]
fn the_linked_kernel_skips_no_revision_test_when_it_is_this_trees() {
    let linked = metacodes_tui::kernel::real::ABI_REVISION;
    let tree = kernel_support::tree_abi_revision();
    if linked < tree {
        return;
    }
    for needed in 0..=tree {
        assert!(!kernel_support::skip_below_abi_revision(needed), "{needed}");
    }
}

#[test]
fn every_revision_a_test_asks_for_exists_in_this_tree() {
    let tree = kernel_support::tree_abi_revision();
    let mut seen = 0;
    for (name, text) in test_sources() {
        for arg in calls(&text, "skip_below_abi_revision(") {
            let Ok(needed) = arg.trim().parse::<u32>() else {
                continue;
            };
            seen += 1;
            assert!(
                needed <= tree,
                "{name} asks for ABI revision {needed}, this tree has {tree}"
            );
        }
    }
    assert!(seen > 0, "no skip_below_abi_revision call found");
}

#[test]
fn every_version_a_test_asks_for_is_at_most_this_trees() {
    let tree = tree_version();
    let mut seen = 0;
    for (name, text) in test_sources() {
        for arg in calls(&text, "skip_below_kernel_version(") {
            let arg = arg.trim().trim_start_matches('(');
            let parts: Vec<u32> = arg
                .split(',')
                .filter_map(|p| p.trim().parse().ok())
                .collect();
            let [major, minor, patch] = parts.as_slice() else {
                continue;
            };
            seen += 1;
            assert!(
                (*major, *minor, *patch) <= tree,
                "{name} asks for AgentCore {major}.{minor}.{patch}, this tree is {tree:?}"
            );
        }
    }
    assert!(seen > 0, "no skip_below_kernel_version call found");
}

#[test]
fn a_skip_log_line_has_three_tab_separated_fields() {
    assert_eq!(
        kernel_support::skip_log_line(SkipKind::Revision, "mod::a_test", "needs 37"),
        "revision\tmod::a_test\tneeds 37\n"
    );
    assert_eq!(
        kernel_support::skip_log_line(SkipKind::Environment, "t\tx", "a\nb\rc"),
        "environment\tt x\ta b c\n"
    );
    assert_eq!(SkipKind::Version.label(), "version");
}

#[test]
fn a_recorded_skip_is_appended_to_the_skip_log() {
    let dir = tempfile::tempdir().expect("tempdir");
    let log = dir.path().join("skips.log");
    unsafe {
        std::env::set_var(kernel_support::SKIP_LOG_ENV, &log);
    }
    kernel_support::record_skip(SkipKind::Version, "first");
    kernel_support::record_skip(SkipKind::Environment, "second");
    unsafe {
        std::env::remove_var(kernel_support::SKIP_LOG_ENV);
    }
    let written = std::fs::read_to_string(&log).expect("skip log");
    let lines: Vec<&str> = written.lines().collect();
    assert_eq!(lines.len(), 2, "{written}");
    assert!(
        lines[0].starts_with("version\t") && lines[0].ends_with("\tfirst"),
        "{written}"
    );
    assert!(
        lines[0].contains("a_recorded_skip_is_appended_to_the_skip_log"),
        "{written}"
    );
    assert!(
        lines[1].starts_with("environment\t") && lines[1].ends_with("\tsecond"),
        "{written}"
    );
}
