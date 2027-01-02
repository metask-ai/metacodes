use metacodes_tui::kernel::lean_wait::HashStyle;
use metacodes_tui::kernel::lean_wait::RulesFound;
use metacodes_tui::kernel::lean_wait::RulesLookup;
use metacodes_tui::kernel::lean_wait::RulesPlace;
use metacodes_tui::kernel::lean_wait::canonical_session_cwd;
use metacodes_tui::kernel::lean_wait::cwd_hash_hex;
use metacodes_tui::kernel::lean_wait::has_active_project_rules;
use metacodes_tui::kernel::lean_wait::lookup_active_rules;
use metacodes_tui::kernel::lean_wait::native_separators;
use serde_json::Value;

struct Paths {
    base: String,
    style: HashStyle,
}

impl Paths {
    fn expand(&self, raw: &str) -> String {
        match raw.strip_prefix('@') {
            Some(rest) => format!(
                "{}{}",
                self.base,
                rest.replace('/', std::path::MAIN_SEPARATOR_STR)
            ),
            None => raw.to_string(),
        }
    }

    fn optional(&self, value: &Value) -> Option<String> {
        value.as_str().map(|text| self.expand(text))
    }

    fn hash_of(&self, object: &Value) -> String {
        if let Some(raw) = object["raw_hash_input"].as_str() {
            return cwd_hash_hex(&self.expand(raw));
        }
        let input = self.expand(object["hash_input"].as_str().expect("hash_input"));
        if self.style != HashStyle::Host {
            return cwd_hash_hex(&input);
        }
        cwd_hash_hex(&canonical_session_cwd(&input).unwrap_or(input))
    }

    fn hashed_dir(&self, object: &Value, leaf: &str) -> String {
        let root = self.expand(object["root"].as_str().expect("root"));
        format!("{root}/projects/{}/{leaf}", self.hash_of(object))
    }

    fn session_dir(&self, value: &Value) -> String {
        if let Some(exact) = value["exact"].as_str() {
            return self.expand(exact);
        }
        self.hashed_dir(value, value["sid"].as_str().expect("sid"))
    }

    fn location(&self, value: &Value, session_dir: &str) -> String {
        if value.get("beside_session").is_some() {
            let parent = std::path::Path::new(session_dir)
                .parent()
                .and_then(std::path::Path::to_str)
                .expect("session parent");
            return format!("{parent}/project-rules");
        }
        self.hashed_dir(value, "project-rules")
    }
}

fn strings(value: &Value) -> Vec<&str> {
    value
        .as_array()
        .map(|items| items.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default()
}

const EXPECTED_UNKNOWN_FORMS: &[&str] = &[
    "no_session_rules_beside_sessions_under_canonical_hash",
    "no_session_rules_beside_sessions_under_legacy_raw_hash",
    "no_session_missing_sessions_root_is_no_rules",
];

const KNOWN_KEYS: &[&str] = &[
    "name",
    "hash_style",
    "posix_only",
    "state_root",
    "legacy_root",
    "project_root",
    "cwd",
    "session_dir",
    "dirs",
    "git_dirs",
    "git_files",
    "symlinks",
    "active",
    "expected",
    "expected_identity",
    "expected_shadowed",
];

fn known_form(vector: &Value) -> bool {
    let Some(object) = vector.as_object() else {
        return false;
    };
    object.keys().all(|key| KNOWN_KEYS.contains(&key.as_str())) && vector["session_dir"].is_object()
}

#[test]
fn project_rules_lookup_matches_the_shared_vectors() {
    let raw = include_str!("../../../../../tests/fixtures/project_rules_lookup_vectors.json");
    let fixture: Value = serde_json::from_str(raw).expect("parse lookup vectors");
    assert_eq!(
        fixture["schema"],
        "metacodes-project-rules-lookup-vectors-v1"
    );
    let vectors = fixture["vectors"].as_array().expect("vectors");
    let mut ran = 0;
    let mut unknown = Vec::new();
    let mut other_platform = 0;
    for vector in vectors {
        let name = vector["name"].as_str().expect("name");
        if !known_form(vector) {
            unknown.push(name);
            continue;
        }
        if vector["posix_only"].as_bool() == Some(true) && cfg!(windows) {
            other_platform += 1;
            continue;
        }
        let style = match vector["hash_style"].as_str() {
            Some("host") => HashStyle::Host,
            Some("posix") => HashStyle::Posix,
            Some("windows") => HashStyle::Windows,
            other => panic!("{name}: unknown hash_style {other:?}"),
        };
        let tmp = tempfile::tempdir().expect("tempdir");
        let base = tmp
            .path()
            .canonicalize()
            .expect("canonical tempdir")
            .to_str()
            .expect("utf-8 tempdir")
            .trim_start_matches(r"\\?\")
            .to_string();
        let paths = Paths { base, style };
        for dir in strings(&vector["dirs"]) {
            std::fs::create_dir_all(paths.expand(dir)).expect("mkdir");
        }
        for dir in strings(&vector["git_dirs"]) {
            std::fs::create_dir_all(format!("{}/.git", paths.expand(dir))).expect("mkdir .git");
        }
        for dir in strings(&vector["git_files"]) {
            let dir = paths.expand(dir);
            std::fs::create_dir_all(&dir).expect("mkdir");
            std::fs::write(format!("{dir}/.git"), "gitdir: elsewhere\n").expect("write .git");
        }
        if let Some(links) = vector["symlinks"].as_array() {
            for link in links {
                let target = paths.expand(link["target"].as_str().expect("target"));
                std::fs::create_dir_all(&target).expect("mkdir target");
                #[cfg(unix)]
                std::os::unix::fs::symlink(
                    &target,
                    paths.expand(link["link"].as_str().expect("link")),
                )
                .expect("symlink");
            }
        }
        let project_root = paths.expand(vector["project_root"].as_str().expect("project_root"));
        let cwd = paths.expand(vector["cwd"].as_str().expect("cwd"));
        if style == HashStyle::Host {
            std::fs::create_dir_all(&project_root).expect("mkdir project_root");
            std::fs::create_dir_all(&cwd).expect("mkdir cwd");
        }
        let session_dir = paths.session_dir(&vector["session_dir"]);
        std::fs::create_dir_all(&session_dir).expect("mkdir session_dir");
        for active in vector["active"].as_array().expect("active") {
            let dir = paths.location(active, &session_dir);
            std::fs::create_dir_all(&dir).expect("mkdir rules");
            std::fs::write(format!("{dir}/active.json"), "{}\n").expect("write active");
        }
        let state_root = paths.optional(&vector["state_root"]);
        let legacy_root = paths.optional(&vector["legacy_root"]);
        let lookup = RulesLookup {
            session_dir: &session_dir,
            state_root: state_root.as_deref(),
            project_root: &project_root,
            cwd: &cwd,
            legacy_root: legacy_root.as_deref(),
        };
        let found = lookup_active_rules(&lookup, style);
        let expected = match &vector["expected"] {
            Value::Null => RulesFound::None,
            value => RulesFound::Found(native_separators(&paths.location(value, &session_dir))),
        };
        assert_eq!(found, expected, "vector {name}");
        ran += 1;
    }
    assert_eq!(
        unknown, EXPECTED_UNKNOWN_FORMS,
        "vectors of a form this test does not read"
    );
    assert!(ran >= 30, "only {ran} vectors ran");
    assert_eq!(ran + unknown.len() + other_platform, vectors.len());
}

#[test]
fn the_wait_hint_sees_rules_beside_a_session_in_a_custom_sessions_dir() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let base = tmp.path().canonicalize().expect("canonical tempdir");
    let state = base.join("state");
    let sessions = base.join("custom-sessions");
    let repo = base.join("repo");
    std::fs::create_dir_all(&state).expect("mkdir state");
    std::fs::create_dir_all(&repo).expect("mkdir repo");
    let place = RulesPlace::for_session(&state, Some(&sessions), &repo, "0123456789abcdef01234604");
    assert!(!has_active_project_rules(&place.lookup()));
    let beside = std::path::Path::new(&place.session_dir)
        .parent()
        .expect("session parent")
        .join("project-rules");
    std::fs::create_dir_all(&beside).expect("mkdir beside");
    std::fs::write(beside.join("active.json"), "{}\n").expect("write active");
    assert!(has_active_project_rules(&place.lookup()));
    assert_eq!(place.legacy_root.as_deref(), state.to_str());
}

#[test]
fn rules_left_in_the_old_state_root_project_rules_directory_do_not_count() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let base = tmp.path().canonicalize().expect("canonical tempdir");
    let state = base.join("state");
    let repo = base.join("repo");
    std::fs::create_dir_all(state.join("project-rules")).expect("mkdir old rules");
    std::fs::create_dir_all(&repo).expect("mkdir repo");
    std::fs::write(state.join("project-rules").join("active.json"), "{}\n").expect("write active");
    let place = RulesPlace::for_session(&state, None, &repo, "0123456789abcdef01234605");
    assert!(!has_active_project_rules(&place.lookup()));
}

#[test]
fn rules_under_an_extended_length_state_root_are_found() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let base = tmp.path().canonicalize().expect("canonical tempdir");
    let state = base.join("state");
    let repo = base.join("repo");
    std::fs::create_dir_all(&state).expect("mkdir state");
    std::fs::create_dir_all(&repo).expect("mkdir repo");
    let extended = if cfg!(windows) && !state.to_str().unwrap().starts_with(r"\\?\") {
        std::path::PathBuf::from(format!(r"\\?\{}", state.display()))
    } else {
        state.clone()
    };
    let place = RulesPlace::for_session(&extended, None, &repo, "0123456789abcdef01234606");
    let rules = std::path::Path::new(&place.state_root)
        .join("projects")
        .join(metacodes_tui::kernel::lean_wait::session_cwd_hash(
            repo.to_str().unwrap(),
        ))
        .join("project-rules");
    std::fs::create_dir_all(&rules).expect("mkdir rules");
    std::fs::write(rules.join("active.json"), "{}\n").expect("write active");
    assert!(has_active_project_rules(&place.lookup()), "{place:?}");
}
