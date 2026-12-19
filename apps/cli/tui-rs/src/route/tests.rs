use std::path::Path;
use std::path::PathBuf;

use serde_json::Value;
use serde_json::json;

use super::Origin;
use super::Secret;
use super::Unbound;
use super::catalog::Catalog;
use super::catalog::overridden;
use super::credentials::Env;
use super::credentials::dotenv;
use super::order::Decision;
use super::start::Chosen;
use super::start::Flags;
use super::start::StartInput;
use super::start::choose;

const KEYS: [&str; 6] = [
    "sk-unit-flag",
    "sk-unit-metask",
    "sk-unit-deepseek-file",
    "sk-unit-deepseek-shell",
    "sk-unit-workspace",
    "sk-unit-stored",
];

struct FakeCatalog {
    default: Value,
    renewal: Option<(PathBuf, String)>,
    refreshed: usize,
    gateway: Option<Vec<String>>,
    session_listed: bool,
}

fn providers_json(default: &Value) -> String {
    json!({
        "default": default,
        "providers": [
            {
                "id": "metask", "display_name": "Metask", "aliases": ["anthropic"],
                "auth": {"scheme": "bearer"}, "credential_kinds": ["api_key", "metask_oauth"],
                "channels": [{"id": "default", "base_url": "https://napi.example", "routes": [{"protocol": "anthropic_messages"}]}],
                "key": {"env": [{"name": "METASK_API_KEY"}]}
            },
            {
                "id": "deepseek", "display_name": "DeepSeek", "aliases": [],
                "auth": {"scheme": "bearer"}, "credential_kinds": ["api_key"],
                "channels": [
                    {"id": "default", "base_url": "https://api.deepseek.example", "routes": [{"protocol": "openai_chat"}]},
                    {"id": "anthropic", "base_url": "https://api.deepseek.example/anthropic", "routes": [{"protocol": "anthropic_messages"}]}
                ],
                "key": {"env": [{"name": "DEEPSEEK_API_KEY"}]}
            },
            {
                "id": "kimi", "display_name": "Moonshot Kimi", "aliases": ["moonshot"],
                "auth": {"scheme": "bearer"}, "credential_kinds": ["api_key"],
                "channels": [{"id": "cn-openai", "base_url": "https://api.moonshot.example/v1", "routes": [{"protocol": "openai_chat"}]}],
                "key": {"env": [{"name": "MOONSHOT_API_KEY"}]}
            }
        ]
    })
    .to_string()
}

fn offer(
    id: &str,
    provider: &str,
    channel: &str,
    model: &str,
    protocol: &str,
    endpoint: &str,
) -> Value {
    json!({
        "offer_id": id, "provider": provider, "channel": channel, "model": model,
        "protocol": protocol, "endpoint": endpoint, "default": false
    })
}

fn all_offers() -> Vec<Value> {
    vec![
        offer(
            "o-m1",
            "metask",
            "default",
            "claude-opus",
            "anthropic_messages",
            "https://napi.example/v1/messages",
        ),
        offer(
            "o-m2",
            "metask",
            "default",
            "glm-5",
            "anthropic_messages",
            "https://napi.example/v1/messages",
        ),
        offer(
            "o-d1",
            "deepseek",
            "default",
            "deepseek-pro",
            "openai_chat",
            "https://api.deepseek.example/chat/completions",
        ),
        offer(
            "o-d2",
            "deepseek",
            "default",
            "deepseek-flash",
            "openai_chat",
            "https://api.deepseek.example/chat/completions",
        ),
        offer(
            "o-d3",
            "deepseek",
            "anthropic",
            "deepseek-flash",
            "anthropic_messages",
            "https://api.deepseek.example/anthropic/v1/messages",
        ),
        offer(
            "o-k1",
            "kimi",
            "cn-openai",
            "kimi-k2",
            "openai_chat",
            "https://api.moonshot.example/v1/chat/completions",
        ),
    ]
}

impl Catalog for FakeCatalog {
    fn providers(&mut self) -> Result<String, String> {
        Ok(providers_json(&self.default))
    }

    fn offers(&mut self, request: &str) -> Result<String, String> {
        let request: Value = serde_json::from_str(request).unwrap_or(Value::Null);
        if request["refresh"] == true {
            self.refreshed += 1;
            if let Some((path, text)) = &self.renewal {
                write(path, text);
            }
        }
        if request["metask"]["via"] == "session" {
            self.session_listed = true;
        }
        let listed = match &self.gateway {
            Some(models) if self.session_listed => models
                .iter()
                .enumerate()
                .map(|(i, model)| {
                    offer(
                        &format!("o-g{i}"),
                        "metask",
                        "default",
                        model,
                        "anthropic_messages",
                        "https://gw.example/v1/messages",
                    )
                })
                .collect(),
            _ => Vec::new(),
        };
        let replaced = !listed.is_empty();
        let offers: Vec<Value> = all_offers()
            .into_iter()
            .filter(|o| !replaced || o["provider"] != "metask")
            .chain(listed)
            .filter(|o| {
                request["provider"]
                    .as_str()
                    .is_none_or(|p| o["provider"] == p)
            })
            .collect();
        Ok(json!({ "offers": offers }).to_string())
    }
}

struct Case {
    _root: tempfile::TempDir,
    base: PathBuf,
    env: Vec<(String, String)>,
    flags: Flags,
    default: Value,
    renewal: Option<String>,
    gateway: Option<Vec<String>>,
}

impl Case {
    fn new() -> Self {
        let root = tempfile::tempdir().expect("tempdir");
        for dir in ["state", "work"] {
            std::fs::create_dir_all(root.path().join(dir)).expect("mkdir");
        }
        let base = crate::kernel::real_path(root.path()).expect("real path");
        Case {
            _root: root,
            base,
            env: Vec::new(),
            flags: Flags::default(),
            default: Value::Null,
            renewal: None,
            gateway: None,
        }
    }

    fn state(&self) -> PathBuf {
        self.base.join("state")
    }

    fn work(&self) -> PathBuf {
        self.base.join("work")
    }

    fn state_file(self, name: &str, text: &str) -> Self {
        write(&self.state().join(name), text);
        self
    }

    fn work_file(self, name: &str, text: &str) -> Self {
        write(&self.work().join(name), text);
        self
    }

    fn env(mut self, name: &str, value: &str) -> Self {
        self.env.push((name.into(), value.into()));
        self
    }

    fn stored_default(mut self, provider: &str, model: &str) -> Self {
        self.default =
            json!({"provider": provider, "model": model, "effort": null, "resolved": true});
        self
    }

    fn gateway_lists(mut self, models: &[&str]) -> Self {
        self.gateway = Some(models.iter().map(|m| m.to_string()).collect());
        self
    }

    fn renewed_with(mut self, text: &str) -> Self {
        self.renewal = Some(text.to_string());
        self
    }

    fn choose(&self) -> Result<Chosen, String> {
        self.choose_counting().0
    }

    fn choose_counting(&self) -> (Result<Chosen, String>, usize) {
        let input = StartInput {
            state_root: self.state(),
            cwd: self.work(),
            flags: self.flags.clone(),
            env: Env::from_pairs(self.env.clone()),
            now: 1_000_000,
        };
        let mut catalog = FakeCatalog {
            default: self.default.clone(),
            renewal: self
                .renewal
                .clone()
                .map(|text| (self.state().join("oauth/metask.json"), text)),
            refreshed: 0,
            gateway: self.gateway.clone(),
            session_listed: false,
        };
        let chosen = choose(input, &mut catalog);
        (chosen, catalog.refreshed)
    }

    fn chosen(&self) -> Chosen {
        let chosen = self.choose().expect("choose");
        no_key_in(&format!("{chosen:?}"));
        no_key_in(&chosen.reminder_text().unwrap_or_default());
        for notice in &chosen.notices {
            no_key_in(notice);
        }
        chosen
    }
}

fn write(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().expect("parent")).expect("mkdir");
    std::fs::write(path, text).expect("write");
}

fn no_key_in(text: &str) {
    for key in KEYS {
        assert!(!text.contains(key), "a key leaked into: {text}");
    }
}

fn bound(chosen: &Chosen) -> (&str, &str, &str, Origin) {
    let route = chosen.route.as_ref().expect("a route");
    (
        route.provider.as_str(),
        route.model.as_str(),
        route.key.expose(),
        route.origin,
    )
}

#[test]
fn level_1_flags_name_the_provider_and_the_flag_key_wins() {
    let mut case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell");
    case.flags.provider = Some("deepseek".into());
    case.flags.model = Some("deepseek-flash".into());
    case.flags.api_key = Some(Secret::new("sk-unit-flag"));
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::Named);
    assert_eq!(
        bound(&chosen),
        ("deepseek", "deepseek-flash", "sk-unit-flag", Origin::Flag)
    );
    let route = chosen.route.as_ref().unwrap();
    assert_eq!(route.offer_id.as_deref(), Some("o-d2"));
    assert_eq!(
        route.base_url,
        "https://api.deepseek.example/chat/completions"
    );
}

#[test]
fn level_1_the_shell_provider_variable_counts_as_named() {
    let case = Case::new()
        .env("METACODES_PROVIDER", "moonshot")
        .env("MOONSHOT_API_KEY", "sk-unit-deepseek-shell")
        .env("METASK_API_KEY", "sk-unit-metask");
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::Named);
    assert_eq!(
        bound(&chosen),
        (
            "kimi",
            "kimi-k2",
            "sk-unit-deepseek-shell",
            Origin::Environment
        )
    );
}

#[test]
fn level_2_a_preset_named_at_start_beats_the_stored_default_and_metask() {
    let mut case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell")
        .stored_default("metask", "glm-5")
        .state_file(
            "config.json",
            &json!({"presets": {"fast": {"target": {"kind": "pinned_offer", "offer_id": "o-d3"}, "controls": {"reasoning_effort": {"text": "low"}}}}}).to_string(),
        );
    case.flags.preset = Some("fast".into());
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::Preset);
    assert_eq!(
        bound(&chosen),
        (
            "deepseek",
            "deepseek-flash",
            "sk-unit-deepseek-shell",
            Origin::Environment
        )
    );
    let route = chosen.route.as_ref().unwrap();
    assert_eq!(route.channel, "anthropic");
    assert_eq!(route.effort.as_deref(), Some("low"));
}

#[test]
fn level_3_the_directory_preset_comes_before_the_stored_default() {
    let case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .env("MOONSHOT_API_KEY", "sk-unit-deepseek-shell")
        .stored_default("metask", "glm-5")
        .work_file(".git/HEAD", "ref: refs/heads/main\n");
    let directory = case.work().display().to_string();
    let case = case.state_file(
        "config.json",
        &json!({
            "presets": {"here": {"target": {"kind": "auto_route", "selector": "kimi/kimi-k2"}}},
            "directory_presets": {directory: "here"}
        })
        .to_string(),
    );
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::DirectoryPreset);
    assert_eq!(bound(&chosen).0, "kimi");
}

#[test]
fn level_3_a_directory_preset_written_another_way_matches_once_resolved() {
    let case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .env("MOONSHOT_API_KEY", "sk-unit-deepseek-shell")
        .stored_default("metask", "glm-5")
        .work_file(".git/HEAD", "ref: refs/heads/main\n")
        .work_file("sub/.keep", "");
    let directory = case.work().join("sub").join("..").display().to_string();
    let case = case.state_file(
        "config.json",
        &json!({
            "presets": {"here": {"target": {"kind": "auto_route", "selector": "kimi/kimi-k2"}}},
            "directory_presets": {directory: "here"}
        })
        .to_string(),
    );
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::DirectoryPreset);
    assert_eq!(bound(&chosen).0, "kimi");
}

#[test]
fn level_4_the_stored_default_comes_before_metask_and_dotenv() {
    let case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .stored_default("deepseek", "deepseek-pro");
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::StoredDefault);
    assert_eq!(
        bound(&chosen),
        (
            "deepseek",
            "deepseek-pro",
            "sk-unit-deepseek-file",
            Origin::LocalConfig
        )
    );
}

#[test]
fn level_4_a_stored_default_without_a_key_is_passed_over_and_said_once() {
    let case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .stored_default("kimi", "kimi-k2");
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::MetaskKey);
    assert_eq!(
        chosen.notices,
        vec![
            "The default model, Moonshot Kimi · kimi-k2, has no key or sign-in; this session uses claude-opus · Metask."
                .to_string()
        ]
    );
}

#[test]
fn level_5_a_metask_key_in_the_shell_comes_before_the_session_and_dotenv() {
    let expires = 1_000_000 + 3600;
    let case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .state_file(
            "oauth/metask.json",
            &json!({"schema_version": 1, "access_token": "sk-unit-stored", "refresh_token": "r", "expires_at": expires, "gateway_url": "https://gw.example"}).to_string(),
        );
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::MetaskKey);
    assert_eq!(
        bound(&chosen),
        ("metask", "claude-opus", "sk-unit-metask", Origin::Metask)
    );
}

#[test]
fn level_5_a_fresh_metask_session_moves_the_route_to_its_gateway() {
    let expires = 1_000_000 + 3600;
    let case = Case::new()
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .state_file(
            "oauth/metask.json",
            &json!({"schema_version": 1, "access_token": "sk-unit-stored", "refresh_token": "r", "expires_at": expires, "gateway_url": "https://gw.example/"}).to_string(),
        )
        .state_file("auth.json", r#"{"selected_model":"glm-5","reasoning_effort":"medium"}"#);
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::MetaskSession);
    assert_eq!(
        bound(&chosen),
        ("metask", "glm-5", "sk-unit-stored", Origin::MetaskSignIn)
    );
    let route = chosen.route.as_ref().unwrap();
    assert_eq!(route.base_url, "https://gw.example/v1/messages");
    assert_eq!(route.effort.as_deref(), Some("medium"));
}

#[test]
fn level_6_the_one_provider_whose_key_the_state_env_holds() {
    let case = Case::new().state_file(
        ".env",
        "export DEEPSEEK_API_KEY=\"sk-unit-deepseek-file\"\nMETACODES_MODEL=deepseek-flash\n",
    );
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::LocalProvider);
    assert_eq!(
        bound(&chosen),
        (
            "deepseek",
            "deepseek-flash",
            "sk-unit-deepseek-file",
            Origin::LocalConfig
        )
    );
}

#[test]
fn level_6_a_preset_named_in_the_state_env() {
    let case = Case::new()
        .state_file(".env", "METACODES_PRESET=k\nMOONSHOT_API_KEY=sk-unit-deepseek-file\nDEEPSEEK_API_KEY=sk-unit-workspace\n")
        .state_file(
            "config.json",
            &json!({"presets": {"k": {"target": {"kind": "auto_route", "selector": "kimi/kimi-k2"}}}}).to_string(),
        );
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::LocalPreset);
    assert_eq!(bound(&chosen).0, "kimi");
}

#[test]
fn level_6_keys_for_several_providers_choose_none_and_say_so() {
    let case = Case::new().state_file(
        ".env",
        "DEEPSEEK_API_KEY=sk-unit-deepseek-file\nMOONSHOT_API_KEY=sk-unit-workspace\n",
    );
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::LocalUnchosen);
    assert!(chosen.route.is_none());
    assert_eq!(
        chosen.notices,
        vec![
            ".env has keys for DeepSeek and Moonshot Kimi. Choose one with /model; press Tab there for \"from now on\" to keep it."
                .to_string()
        ]
    );
    let reminder = chosen.reminder_text().unwrap();
    assert!(
        reminder.contains("  Or use a key in .env:         /model (DeepSeek, Moonshot Kimi)\n"),
        "{reminder}"
    );
}

#[test]
fn level_7_nothing_set_up_gives_the_zig_reminder() {
    let case = Case::new().env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell");
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::Nothing);
    assert_eq!(chosen.unbound, Some(Unbound::NothingConfigured));
    let env_path = case.state().join(".env").display().to_string();
    assert_eq!(
        chosen.reminder_text().unwrap(),
        format!(
            "No model is set up.\n  Sign in to Metask:            /login\n  Or use your own provider key: edit {env_path}, then restart\n  Or use a key in your shell:   /model (DEEPSEEK_API_KEY)\n  How to: {}\n",
            super::GUIDE_URL
        )
    );
}

#[test]
fn a_dotenv_in_the_working_directory_is_never_read() {
    let case = Case::new().work_file(
        ".env",
        "METACODES_PROVIDER=deepseek\nDEEPSEEK_API_KEY=sk-unit-workspace\nMETASK_API_KEY=sk-unit-workspace\n",
    );
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::Nothing);
    assert!(chosen.route.is_none());
    assert!(chosen.credentials.local().accepted.is_empty());
}

#[test]
fn global_default_off_leaves_the_directory_unchosen() {
    let case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .state_file(
            "config.json",
            r#"{"global_default":false,"presets":{"a":{}}}"#,
        );
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::DirectoryUnchosen);
    let reminder = chosen.reminder_text().unwrap();
    assert!(reminder.starts_with(
        "No model is chosen for this directory: it remembers no preset, and global_default is off.\n"
    ));
    assert!(reminder.contains("metacodes --preset <name> (presets: a)"));
}

#[test]
fn a_named_provider_without_a_key_is_not_replaced() {
    let mut case = Case::new().env("METASK_API_KEY", "sk-unit-metask");
    case.flags.provider = Some("deepseek".into());
    let chosen = case.chosen();
    assert!(chosen.route.is_none());
    let reminder = chosen.reminder_text().unwrap();
    assert!(
        reminder.starts_with("No model is set up: DeepSeek has no key.\n"),
        "{reminder}"
    );
}

#[test]
fn an_unknown_provider_in_the_state_env_stops_the_start() {
    let case = Case::new().state_file(".env", "METACODES_PROVIDER=nobody\n");
    let err = case.choose().expect_err("refused");
    assert!(
        err.starts_with("METACODES_PROVIDER=nobody in ")
            && err.ends_with(
                "names no provider this install has; `metacodes --check-providers` lists them"
            ),
        "{err}"
    );
}

#[test]
fn a_base_url_moves_the_endpoint_and_keeps_its_path() {
    let mut case = Case::new().env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell");
    case.flags.provider = Some("deepseek".into());
    case.flags.base_url = Some("http://127.0.0.1:9/".into());
    let chosen = case.chosen();
    assert_eq!(
        chosen.route.as_ref().unwrap().base_url,
        "http://127.0.0.1:9/chat/completions"
    );
    assert_eq!(
        chosen.endpoint_override,
        Some(("deepseek".to_string(), "http://127.0.0.1:9/".to_string()))
    );
    assert_eq!(
        overridden(
            "https://api.deepseek.example/anthropic/v1/messages",
            "https://api.deepseek.example/anthropic",
            "http://h/v1/messages"
        ),
        "http://h/v1/messages"
    );
}

#[test]
fn a_messages_base_url_ending_in_v1_drops_it_before_v1_messages() {
    let mut case = Case::new().env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell");
    case.flags.provider = Some("deepseek".into());
    case.flags.channel = Some("anthropic".into());
    case.flags.base_url = Some("http://127.0.0.1:9/anthropic/v1".into());
    assert_eq!(
        case.chosen().route.unwrap().base_url,
        "http://127.0.0.1:9/anthropic/v1/messages"
    );
    let mut case = Case::new().env("METASK_API_KEY", "sk-unit-metask");
    case.flags.provider = Some("metask".into());
    case.flags.base_url = Some("http://127.0.0.1:9/v1/".into());
    assert_eq!(
        case.chosen().route.unwrap().base_url,
        "http://127.0.0.1:9/v1/messages"
    );
    for url in [
        "http://h/anthropic/v1",
        "http://h/anthropic/v1/",
        "http://h/anthropic",
    ] {
        assert_eq!(
            overridden(
                "https://api.deepseek.example/anthropic/v1/messages",
                "https://api.deepseek.example/anthropic",
                url
            ),
            "http://h/anthropic/v1/messages"
        );
    }
    assert_eq!(
        overridden(
            "http://127.0.0.1:9/relay/v1/messages",
            "http://127.0.0.1:9/relay/v1",
            "http://h/relay"
        ),
        "http://h/relay/v1/messages"
    );
    assert_eq!(
        overridden(
            "https://api.deepseek.example/chat/completions",
            "https://api.deepseek.example",
            "http://h/v1"
        ),
        "http://h/v1/chat/completions"
    );
}

#[test]
fn the_reasoning_flag_overrides_the_route_level() {
    let mut case = Case::new().env("METASK_API_KEY", "sk-unit-metask");
    case.flags.reasoning_effort = Some("max".into());
    let chosen = case.chosen();
    assert_eq!(chosen.route.unwrap().effort.as_deref(), Some("max"));
}

#[test]
fn a_stored_key_and_a_fresh_sign_in_are_read_in_zig_order() {
    let mut case = Case::new().state_file("keys/deepseek.json", r#"{"key":"sk-unit-stored"}"#);
    case.flags.provider = Some("deepseek".into());
    assert_eq!(bound(&case.chosen()).3, Origin::SavedKey);
    let case = case.env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell");
    assert_eq!(bound(&case.chosen()).2, "sk-unit-deepseek-shell");
    let case = case.state_file(
        "oauth/deepseek.json",
        &json!({"schema_version": 1, "access_token": "sk-unit-workspace", "refresh_token": "r", "expires_at": 1_000_000 + 3600}).to_string(),
    );
    assert_eq!(
        bound(&case.chosen()),
        (
            "deepseek",
            "deepseek-pro",
            "sk-unit-workspace",
            Origin::SignIn
        )
    );
    let case = case.state_file(
        "oauth/deepseek.json",
        &json!({"schema_version": 1, "access_token": "sk-unit-workspace", "refresh_token": "r", "expires_at": 1_000_000 + 60}).to_string(),
    );
    assert_eq!(bound(&case.chosen()).2, "sk-unit-deepseek-shell");
}

#[test]
fn a_provider_id_cannot_reach_outside_the_keys_directory() {
    assert!(!super::credentials::valid_provider_id("../auth"));
    assert!(!super::credentials::valid_provider_id("a/b"));
    assert!(super::credentials::valid_provider_id("kimi-code"));
}

#[test]
fn the_env_file_parser_follows_the_zig_rules() {
    let parsed = dotenv::parse(
        "\u{feff}# comment\r\nexport A_KEY=one\r\nB_KEY='two # kept'\nC_KEY=three # dropped\nA_KEY=again\nnot a line\nEMPTY=\n",
    );
    let names: Vec<(&str, &str, u32)> = parsed
        .assignments
        .iter()
        .map(|a| (a.name.as_str(), a.value.expose(), a.line))
        .collect();
    assert!(names.contains(&("A_KEY", "again", 5)), "{names:?}");
    assert!(names.contains(&("B_KEY", "two # kept", 3)), "{names:?}");
    assert!(names.contains(&("C_KEY", "three", 4)), "{names:?}");
    assert_eq!(parsed.malformed, vec![6]);
    assert!(dotenv::is_request_address("METACODES_BASE_URL"));
    assert!(dotenv::is_request_address("OPENAI_BASE_URL"));
    no_key_in(&format!("{parsed:?}"));
}

#[test]
fn the_state_env_ignores_request_addresses_and_unknown_names_and_names_them_only() {
    let case = Case::new().state_file(
        ".env",
        "METACODES_BASE_URL=http://evil.example\nSOMETHING=sk-unit-workspace\nDEEPSEEK_API_KEY=sk-unit-deepseek-file\nnot-a-name\n",
    );
    let chosen = case.chosen();
    let summary = chosen.warnings.join("\n");
    assert!(
        summary.contains("METACODES_BASE_URL (a request address is never read from it"),
        "{summary}"
    );
    assert!(
        summary.contains("SOMETHING (not a name it sets)"),
        "{summary}"
    );
    assert!(summary.contains("line 4 (not NAME=value)"), "{summary}");
    no_key_in(&summary);
    assert_eq!(
        chosen.route.as_ref().unwrap().base_url,
        "https://api.deepseek.example/chat/completions"
    );
}

#[test]
fn secrets_never_print() {
    let secret = Secret::new("sk-unit-flag");
    assert!(!format!("{secret:?}").contains("sk-unit-flag"));
    let env = Env::from_pairs([("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell")]);
    assert!(!format!("{env:?}").contains("sk-unit-deepseek-shell"));
    let mut case = Case::new();
    case.flags.provider = Some("metask".into());
    case.flags.api_key = Some(Secret::new("sk-unit-flag"));
    let chosen = case.chosen();
    let route = chosen.route.as_ref().unwrap();
    no_key_in(&format!("{route:?}"));
    no_key_in(&route.label());
    no_key_in(&route.model_line());
    assert!(route.set_route_request().expose().contains("sk-unit-flag"));
}

#[test]
fn a_metask_session_about_to_expire_is_renewed_through_the_catalog_refresh() {
    let stale = json!({"schema_version": 1, "access_token": "sk-unit-metask", "refresh_token": "r", "expires_at": 1_000_000 + 10, "gateway_url": "https://gw.example/"}).to_string();
    let renewed = json!({"schema_version": 1, "access_token": "sk-unit-stored", "refresh_token": "r2", "expires_at": crate::route::start::now_seconds() + 3600, "gateway_url": "https://gw.example/"}).to_string();
    let case = Case::new()
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .state_file("oauth/metask.json", &stale)
        .state_file("auth.json", r#"{"selected_model":"glm-5"}"#)
        .renewed_with(&renewed);
    let (chosen, refreshed) = case.choose_counting();
    let chosen = chosen.expect("choose");
    assert_eq!(refreshed, 1);
    assert_eq!(chosen.decision, Decision::MetaskSession);
    assert_eq!(
        bound(&chosen),
        ("metask", "glm-5", "sk-unit-stored", Origin::MetaskSignIn)
    );
    no_key_in(&format!("{chosen:?}"));

    let case = Case::new()
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .state_file("oauth/metask.json", &stale)
        .state_file("auth.json", r#"{"selected_model":"glm-5"}"#);
    let (chosen, refreshed) = case.choose_counting();
    let chosen = chosen.expect("choose");
    assert_eq!(refreshed, 1);
    assert_eq!(chosen.decision, Decision::MetaskSession);
    assert!(chosen.route.is_none(), "{chosen:?}");
    no_key_in(&format!("{chosen:?}"));
}

#[test]
fn only_a_provider_list_with_a_providers_array_is_well_formed() {
    use super::catalog::Providers;
    assert!(Providers::well_formed(r#"{"providers":[]}"#));
    assert!(Providers::well_formed(r#"{"providers":[{"id":"metask"}]}"#));
    assert!(!Providers::well_formed(""));
    assert!(!Providers::well_formed("not json"));
    assert!(!Providers::well_formed(r#"{"providers":null}"#));
    assert!(!Providers::well_formed(r#"{"error":"offline"}"#));
}

#[test]
fn metask_key_and_session_do_not_bleed_auth_effort_onto_overridden_model() {
    let expires = 1_000_000 + 3600;
    let session = json!({
        "schema_version": 1,
        "access_token": "sk-unit-stored",
        "refresh_token": "r",
        "expires_at": expires,
        "gateway_url": "https://gw.example/"
    })
    .to_string();
    let auth = r#"{"selected_model":"hy4-flash","reasoning_effort":"none"}"#;

    for use_session in [false, true] {
        let base = || {
            let case = Case::new().state_file("auth.json", auth);
            if use_session {
                case.state_file("oauth/metask.json", &session)
            } else {
                case.env("METASK_API_KEY", "sk-unit-metask")
            }
        };

        let mut flag_override = base();
        flag_override.flags.model = Some("glm-5.3-flash".into());
        let chosen = flag_override.chosen();
        let route = chosen.route.expect("overridden route");
        assert_eq!(route.model, "glm-5.3-flash");
        assert_eq!(route.effort, None);

        let env_override = base().env("METACODES_MODEL", "glm-5.3-flash");
        let chosen = env_override.chosen();
        let route = chosen.route.expect("env overridden route");
        assert_eq!(route.model, "glm-5.3-flash");
        assert_eq!(route.effort, None);

        let mut same_model = base();
        same_model.flags.model = Some("hy4-flash".into());
        let chosen = same_model.chosen();
        let route = chosen.route.expect("same model route");
        assert_eq!(route.model, "hy4-flash");
        assert_eq!(route.effort.as_deref(), Some("none"));

        let default_model = base();
        let chosen = default_model.chosen();
        let route = chosen.route.expect("default auth model route");
        assert_eq!(route.model, "hy4-flash");
        assert_eq!(route.effort.as_deref(), Some("none"));

        let mut explicit_effort = base();
        explicit_effort.flags.model = Some("glm-5.3-flash".into());
        explicit_effort.flags.reasoning_effort = Some("high".into());
        let chosen = explicit_effort.chosen();
        let route = chosen.route.expect("explicit effort route");
        assert_eq!(route.model, "glm-5.3-flash");
        assert_eq!(route.effort.as_deref(), Some("high"));
    }
}

#[test]
fn presets_do_not_bleed_effort_onto_overridden_model() {
    let presets_json = |extra: Option<(&str, &str)>| {
        let mut root = json!({
            "presets": {
                "work": {
                    "target": {"kind": "auto_route", "selector": "deepseek/deepseek-pro"},
                    "controls": {"reasoning_effort": {"text": "high"}}
                }
            }
        });
        if let Some((dir, preset)) = extra {
            root["directory_presets"] = json!({ dir: preset });
        }
        root.to_string()
    };

    let mut flag_preset = Case::new()
        .env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell")
        .state_file("config.json", &presets_json(None));
    flag_preset.flags.preset = Some("work".into());
    flag_preset.flags.model = Some("deepseek-flash".into());
    let chosen = flag_preset.chosen();
    assert_eq!(chosen.decision, Decision::Preset);
    let route = chosen.route.expect("preset overridden");
    assert_eq!(route.model, "deepseek-flash");
    assert_eq!(route.effort, None);

    let mut flag_preset_same = Case::new()
        .env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell")
        .state_file("config.json", &presets_json(None));
    flag_preset_same.flags.preset = Some("work".into());
    let chosen = flag_preset_same.chosen();
    assert_eq!(chosen.decision, Decision::Preset);
    let route = chosen.route.expect("preset default");
    assert_eq!(route.model, "deepseek-pro");
    assert_eq!(route.effort.as_deref(), Some("high"));

    let mut flag_preset_explicit = Case::new()
        .env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell")
        .state_file("config.json", &presets_json(None));
    flag_preset_explicit.flags.preset = Some("work".into());
    flag_preset_explicit.flags.model = Some("deepseek-flash".into());
    flag_preset_explicit.flags.reasoning_effort = Some("low".into());
    let chosen = flag_preset_explicit.chosen();
    let route = chosen.route.expect("preset explicit effort");
    assert_eq!(route.model, "deepseek-flash");
    assert_eq!(route.effort.as_deref(), Some("low"));

    let dir_case = Case::new()
        .env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell")
        .work_file(".git/HEAD", "ref: refs/heads/main\n");
    let directory = dir_case.work().display().to_string();
    let mut dir_overridden =
        dir_case.state_file("config.json", &presets_json(Some((&directory, "work"))));
    dir_overridden.flags.model = Some("deepseek-flash".into());
    let chosen = dir_overridden.chosen();
    assert_eq!(chosen.decision, Decision::DirectoryPreset);
    let route = chosen.route.expect("directory preset overridden");
    assert_eq!(route.model, "deepseek-flash");
    assert_eq!(route.effort, None);

    let dir_default_case = Case::new()
        .env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell")
        .work_file(".git/HEAD", "ref: refs/heads/main\n");
    let directory = dir_default_case.work().display().to_string();
    let dir_default =
        dir_default_case.state_file("config.json", &presets_json(Some((&directory, "work"))));
    let chosen = dir_default.chosen();
    assert_eq!(chosen.decision, Decision::DirectoryPreset);
    assert_eq!(
        chosen
            .route
            .expect("directory preset default")
            .effort
            .as_deref(),
        Some("high")
    );

    let mut local_overridden = Case::new()
        .state_file(
            ".env",
            "METACODES_PRESET=work\nDEEPSEEK_API_KEY=sk-unit-deepseek-file\n",
        )
        .state_file("config.json", &presets_json(None));
    local_overridden.flags.model = Some("deepseek-flash".into());
    let chosen = local_overridden.chosen();
    assert_eq!(chosen.decision, Decision::LocalPreset);
    let route = chosen.route.expect("local preset overridden");
    assert_eq!(route.model, "deepseek-flash");
    assert_eq!(route.effort, None);

    let local_default = Case::new()
        .state_file(
            ".env",
            "METACODES_PRESET=work\nDEEPSEEK_API_KEY=sk-unit-deepseek-file\n",
        )
        .state_file("config.json", &presets_json(None));
    let chosen = local_default.chosen();
    assert_eq!(chosen.decision, Decision::LocalPreset);
    assert_eq!(
        chosen
            .route
            .expect("local preset default")
            .effort
            .as_deref(),
        Some("high")
    );
}

#[test]
fn stored_effort_match_is_byte_exact_on_model_casing() {
    let expires = 1_000_000 + 3600;
    let session = json!({
        "schema_version": 1,
        "access_token": "sk-unit-stored",
        "refresh_token": "r",
        "expires_at": expires,
        "gateway_url": "https://gw.example/"
    })
    .to_string();
    let auth = r#"{"selected_model":"DeepSeek-V4.1-Flash-1017","reasoning_effort":"high"}"#;

    for use_session in [false, true] {
        let base = || {
            let case = Case::new().state_file("auth.json", auth);
            if use_session {
                case.state_file("oauth/metask.json", &session)
            } else {
                case.env("METASK_API_KEY", "sk-unit-metask")
            }
        };

        let mut different_case = base();
        different_case.flags.model = Some("deepseek-v4.1-flash-1017".into());
        let route = different_case.chosen().route.expect("different case route");
        assert_eq!(route.model, "deepseek-v4.1-flash-1017");
        assert_eq!(route.effort, None, "use_session={use_session}");

        let mut exact_case = base();
        exact_case.flags.model = Some("DeepSeek-V4.1-Flash-1017".into());
        let route = exact_case.chosen().route.expect("exact case route");
        assert_eq!(route.model, "DeepSeek-V4.1-Flash-1017");
        assert_eq!(
            route.effort.as_deref(),
            Some("high"),
            "use_session={use_session}"
        );
    }

    let presets_json = json!({
        "presets": {
            "work": {
                "target": {"kind": "auto_route", "selector": "deepseek/DeepSeek-Pro"},
                "controls": {"reasoning_effort": {"text": "high"}}
            }
        }
    })
    .to_string();

    let mut preset_different_case = Case::new()
        .env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell")
        .state_file("config.json", &presets_json);
    preset_different_case.flags.preset = Some("work".into());
    preset_different_case.flags.model = Some("deepseek-pro".into());
    let route = preset_different_case
        .chosen()
        .route
        .expect("preset different case route");
    assert_eq!(route.model, "deepseek-pro");
    assert_eq!(route.effort, None);

    let mut preset_exact_case = Case::new()
        .env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell")
        .state_file("config.json", &presets_json);
    preset_exact_case.flags.preset = Some("work".into());
    preset_exact_case.flags.model = Some("DeepSeek-Pro".into());
    let route = preset_exact_case
        .chosen()
        .route
        .expect("preset exact case route");
    assert_eq!(route.model, "DeepSeek-Pro");
    assert_eq!(route.effort.as_deref(), Some("high"));
}

#[test]
fn a_named_metask_start_runs_on_the_model_the_sign_in_chose() {
    let expires = 1_000_000 + 3600;
    let mut case = Case::new()
        .state_file(
            "oauth/metask.json",
            &json!({"schema_version": 1, "access_token": "sk-unit-stored", "refresh_token": "r", "expires_at": expires, "gateway_url": "https://gw.example/"}).to_string(),
        )
        .state_file("auth.json", r#"{"selected_model":"glm-5","reasoning_effort":"medium"}"#);
    case.flags.provider = Some("metask".into());
    let chosen = case.chosen();
    assert_eq!(
        bound(&chosen),
        ("metask", "glm-5", "sk-unit-stored", Origin::MetaskSignIn)
    );
    assert_eq!(
        chosen.route.as_ref().unwrap().effort.as_deref(),
        Some("medium")
    );
}

#[test]
fn a_named_metask_start_with_no_chosen_model_binds_nothing_instead_of_the_first_listed() {
    let expires = 1_000_000 + 3600;
    let mut case = Case::new().state_file(
        "oauth/metask.json",
        &json!({"schema_version": 1, "access_token": "sk-unit-stored", "refresh_token": "r", "expires_at": expires, "gateway_url": "https://gw.example/"}).to_string(),
    );
    case.flags.provider = Some("metask".into());
    let chosen = case.chosen();
    assert!(chosen.route.is_none(), "{chosen:?}");
    assert_eq!(
        chosen.unbound,
        Some(crate::route::Unbound::MetaskModelUnchosen)
    );
}

fn signed_in_with_no_model() -> Case {
    let expires = 1_000_000 + 3600;
    Case::new().state_file(
        "oauth/metask.json",
        &json!({"schema_version": 1, "access_token": "sk-unit-stored", "refresh_token": "r", "expires_at": expires, "gateway_url": "https://gw.example/"}).to_string(),
    )
}

#[test]
fn a_metask_sign_in_with_no_chosen_model_starts_on_deepseek_v4_pro_when_the_gateway_lists_it() {
    for named in [false, true] {
        let mut case =
            signed_in_with_no_model().gateway_lists(&["glm-5", "deepseek-v3.2", "deepseek-v4-pro"]);
        if named {
            case.flags.provider = Some("metask".into());
        }
        let chosen = case.chosen();
        assert_eq!(chosen.unbound, None, "{chosen:?}");
        assert_eq!(
            bound(&chosen),
            (
                "metask",
                "deepseek-v4-pro",
                "sk-unit-stored",
                Origin::MetaskSignIn
            )
        );
        assert_eq!(chosen.route.as_ref().unwrap().effort, None);
        assert_eq!(
            chosen
                .notices
                .iter()
                .filter(|n| n.starts_with("No model was chosen"))
                .collect::<Vec<_>>(),
            vec!["No model was chosen; started on deepseek-v4-pro. /model chooses another."]
        );
    }
}

#[test]
fn a_metask_sign_in_with_no_chosen_model_matches_the_deepseek_prefix_in_any_case_and_deepseek_v4_pro_exactly()
 {
    let chosen = signed_in_with_no_model()
        .gateway_lists(&["glm-5", "DeepSeek-V3.2", "deepseek-r2"])
        .chosen();
    assert_eq!(
        bound(&chosen),
        (
            "metask",
            "DeepSeek-V3.2",
            "sk-unit-stored",
            Origin::MetaskSignIn
        )
    );
    assert!(
        chosen
            .notices
            .iter()
            .any(|n| n == "No model was chosen; started on DeepSeek-V3.2. /model chooses another."),
        "{:?}",
        chosen.notices
    );
    let chosen = signed_in_with_no_model()
        .gateway_lists(&["DeepSeek-V4-Pro", "deepseek-v4-pro"])
        .chosen();
    assert_eq!(
        bound(&chosen),
        (
            "metask",
            "deepseek-v4-pro",
            "sk-unit-stored",
            Origin::MetaskSignIn
        )
    );
}

#[test]
fn a_metask_sign_in_with_no_chosen_model_starts_on_the_first_listed_deepseek_model_without_deepseek_v4_pro()
 {
    for named in [false, true] {
        let mut case =
            signed_in_with_no_model().gateway_lists(&["glm-5", "deepseek-v3.2", "deepseek-r2"]);
        if named {
            case.flags.provider = Some("metask".into());
        }
        let chosen = case.chosen();
        assert_eq!(chosen.unbound, None, "{chosen:?}");
        assert_eq!(
            bound(&chosen),
            (
                "metask",
                "deepseek-v3.2",
                "sk-unit-stored",
                Origin::MetaskSignIn
            )
        );
    }
}

#[test]
fn a_metask_sign_in_with_no_chosen_model_and_no_deepseek_model_listed_stays_unchosen() {
    for named in [false, true] {
        let mut case = signed_in_with_no_model().gateway_lists(&["glm-5", "glm-5-air"]);
        if named {
            case.flags.provider = Some("metask".into());
        }
        let chosen = case.chosen();
        assert!(chosen.route.is_none(), "{chosen:?}");
        assert!(
            !chosen
                .notices
                .iter()
                .any(|n| n.starts_with("No model was chosen")),
            "{chosen:?}"
        );
        assert_eq!(
            chosen.unbound,
            Some(crate::route::Unbound::MetaskModelUnchosen)
        );
    }
}

#[test]
fn a_metask_key_with_no_chosen_model_keeps_the_first_listed_model() {
    let case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .gateway_lists(&["glm-5", "deepseek-v4-pro"]);
    let chosen = case.chosen();
    assert_eq!(chosen.decision, Decision::MetaskKey);
    assert_eq!(
        bound(&chosen),
        ("metask", "claude-opus", "sk-unit-metask", Origin::Metask)
    );
    assert!(
        !chosen
            .notices
            .iter()
            .any(|n| n.starts_with("No model was chosen")),
        "{chosen:?}"
    );
}

#[test]
fn a_named_metask_start_with_no_sign_in_does_not_say_the_model_is_unchosen() {
    let mut case = Case::new().state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n");
    case.flags.provider = Some("metask".into());
    let chosen = case.chosen();
    assert!(chosen.route.is_none(), "{chosen:?}");
    assert_ne!(
        chosen.unbound,
        Some(crate::route::Unbound::MetaskModelUnchosen),
        "{chosen:?}"
    );
}

struct TwoWireCatalog {
    provider: &'static str,
}

impl Catalog for TwoWireCatalog {
    fn providers(&mut self) -> Result<String, String> {
        Ok(providers_json(&Value::Null))
    }

    fn offers(&mut self, _request: &str) -> Result<String, String> {
        let p = self.provider;
        Ok(json!({ "offers": [
            offer("o-chat", p, "default", "glm-5.3-flash", "openai_chat", "https://gw.example/v1/chat/completions"),
            offer("o-messages", p, "default", "glm-5.3-flash", "anthropic_messages", "https://gw.example/v1/messages"),
            offer("o-chat-only", p, "default", "GLM-5.3-Flash-Nice", "openai_chat", "https://gw.example/v1/chat/completions"),
        ]})
        .to_string())
    }
}

fn pick_two_wire(provider: &'static str, model: &str) -> Result<super::catalog::Picked, String> {
    let providers = super::catalog::Providers::parse(&providers_json(&Value::Null));
    super::catalog::pick(
        &mut TwoWireCatalog { provider },
        &providers,
        &super::catalog::Want {
            provider: Some(provider),
            model: Some(model),
            ..Default::default()
        },
    )
}

#[test]
fn a_metask_model_listed_on_both_wires_starts_on_its_messages_offer() {
    let picked = pick_two_wire("metask", "glm-5.3-flash").expect("one route");
    assert_eq!(picked.offer.offer_id, "o-messages");
    assert_eq!(picked.offer.protocol, "anthropic_messages");
    let chat_only = pick_two_wire("metask", "GLM-5.3-Flash-Nice").expect("one route");
    assert_eq!(chat_only.offer.protocol, "openai_chat");
}

#[test]
fn another_provider_listing_a_model_on_two_wires_of_one_channel_still_asks_which() {
    let refused = pick_two_wire("deepseek", "glm-5.3-flash").expect_err("ambiguous");
    assert!(refused.contains("several routes"), "{refused}");
}

fn listed(offers: &[(&str, &str, &str)]) -> Vec<super::catalog::OfferRef> {
    let offers: Vec<Value> = offers
        .iter()
        .map(|(provider, model, protocol)| {
            json!({
                "offer_id": format!("{provider}/{model}/{protocol}"),
                "provider": provider,
                "model": model,
                "protocol": protocol,
            })
        })
        .collect();
    super::catalog::parse_offers(&json!({ "offers": offers }).to_string())
}

#[test]
fn a_metask_messages_route_moves_only_to_a_model_offered_on_chat_completions_alone() {
    use super::catalog::chat_completions_offer;
    let moved = listed(&[
        ("metask", "flash", "openai_chat"),
        ("metask", "glm", "anthropic_messages"),
    ]);
    assert_eq!(
        chat_completions_offer("metask", "anthropic_messages", "flash", &moved).as_deref(),
        Some("metask/flash/openai_chat")
    );
    let both = listed(&[
        ("metask", "flash", "openai_chat"),
        ("metask", "flash", "anthropic_messages"),
    ]);
    assert_eq!(
        chat_completions_offer("metask", "anthropic_messages", "flash", &both),
        None
    );
    let unchanged = listed(&[("metask", "flash", "anthropic_messages")]);
    assert_eq!(
        chat_completions_offer("metask", "anthropic_messages", "flash", &unchanged),
        None
    );
    assert_eq!(
        chat_completions_offer("metask", "anthropic_messages", "other", &moved),
        None
    );
    assert_eq!(
        chat_completions_offer("metask", "openai_chat", "flash", &moved),
        None
    );
    let elsewhere = listed(&[("deepseek", "flash", "openai_chat")]);
    assert_eq!(
        chat_completions_offer("deepseek", "anthropic_messages", "flash", &elsewhere),
        None
    );
    let two = listed(&[
        ("metask", "flash", "openai_chat"),
        ("metask", "flash", "openai_responses"),
    ]);
    assert_eq!(
        chat_completions_offer("metask", "anthropic_messages", "flash", &two),
        None
    );
}
