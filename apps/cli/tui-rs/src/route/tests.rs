use std::path::Path;
use std::path::PathBuf;

use serde_json::Value;
use serde_json::json;

use super::OpenAiProtocol;
use super::Origin;
use super::Secret;
use super::Unbound;
use super::catalog::Catalog;
use super::catalog::overridden;
use super::credentials::AuthPrecedence;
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
    refresh_outcome: Option<Value>,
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
                "id": "openai", "display_name": "OpenAI", "aliases": [],
                "auth": {"scheme": "bearer"}, "credential_kinds": ["api_key"],
                "channels": [{"id": "default", "base_url": "https://api.openai.example/v1", "routes": [{"protocol": "openai_chat"}, {"protocol": "openai_responses"}]}],
                "key": {"env": [{"name": "OPENAI_API_KEY"}]}
            },
            {
                "id": "house", "display_name": "House messages", "aliases": [],
                "auth": {"scheme": "bearer"}, "credential_kinds": ["api_key"],
                "channels": [
                    {"id": "anthropic", "base_url": "https://house.example", "routes": [{"protocol": "anthropic_messages"}]},
                    {"id": "openai", "base_url": "https://house.example/relay/v1", "routes": [{"protocol": "openai_chat"}]}
                ],
                "key": {"env": [{"name": "HOUSE_KEY"}]}
            },
            {
                "id": "split", "display_name": "Split relay", "aliases": [],
                "auth": {"scheme": "bearer"}, "credential_kinds": ["api_key"],
                "channels": [
                    {"id": "anthropic", "base_url": "https://split.example", "routes": [{"protocol": "anthropic_messages"}]},
                    {"id": "openai", "base_url": "https://split.example/v1/", "routes": [{"protocol": "openai_chat"}]}
                ],
                "key": {"env": [{"name": "SPLIT_KEY"}]}
            },
            {
                "id": "mono", "display_name": "Mono messages", "aliases": [],
                "auth": {"scheme": "bearer"}, "credential_kinds": ["api_key"],
                "channels": [{"id": "anthropic", "base_url": "https://mono.example", "routes": [{"protocol": "anthropic_messages"}]}],
                "key": {"env": [{"name": "MONO_KEY"}]}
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
            "o-m3",
            "metask",
            "default",
            "glm-5.3",
            "openai_chat",
            "https://napi.example/v1/chat/completions",
        ),
        offer(
            "o-m4",
            "metask",
            "default",
            "glm-5.3",
            "anthropic_messages",
            "https://napi.example/v1/messages",
        ),
        offer(
            "o-c1",
            "openai",
            "default",
            "gpt-6",
            "openai_chat",
            "https://api.openai.example/v1/chat/completions",
        ),
        offer(
            "o-r1",
            "openai",
            "default",
            "gpt-6",
            "openai_responses",
            "https://api.openai.example/v1/responses",
        ),
        offer(
            "o-h1",
            "house",
            "anthropic",
            "house-model",
            "anthropic_messages",
            "https://house.example/v1/messages",
        ),
        offer(
            "o-h2",
            "house",
            "openai",
            "house-model",
            "openai_chat",
            "https://house.example/relay/v1/chat/completions",
        ),
        offer(
            "o-s1",
            "split",
            "anthropic",
            "split-model",
            "anthropic_messages",
            "https://split.example/v1/messages",
        ),
        offer(
            "o-n1",
            "mono",
            "anthropic",
            "mono-model",
            "anthropic_messages",
            "https://mono.example/v1/messages",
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
        let mut out = json!({ "offers": offers });
        if let Some(refresh) = &self.refresh_outcome {
            out["refresh"] = refresh.clone();
        }
        Ok(out.to_string())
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
            refresh_outcome: None,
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
fn level_3_a_directory_preset_key_with_non_ascii_folder_names_is_resolved_without_a_panic() {
    let case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .env("MOONSHOT_API_KEY", "sk-unit-deepseek-shell")
        .stored_default("metask", "glm-5")
        .work_file(".git/HEAD", "ref: refs/heads/main\n")
        .work_file("sub/.keep", "")
        .state_file("工作/.keep", "")
        .state_file("😀/.keep", "");
    let elsewhere = case.state().join("工作").display().to_string();
    let emoji = case.state().join("😀").display().to_string();
    let directory = case.work().join("sub").join("..").display().to_string();
    let case = case.state_file(
        "config.json",
        &json!({
            "presets": {
                "here": {"target": {"kind": "auto_route", "selector": "kimi/kimi-k2"}},
                "elsewhere": {"target": {"kind": "auto_route", "selector": "deepseek/deepseek-pro"}}
            },
            "directory_presets": {elsewhere: "elsewhere", emoji: "elsewhere", directory: "here"}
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
fn level_4_an_unresolved_default_with_no_selected_model_refreshes_once() {
    let mut case = Case::new()
        .state_file(
            "config.json",
            &json!({
                "global_selection": {
                    "target": {"kind": "pinned_offer", "offer_id": "offer-deadbeef", "offer_revision": 1},
                    "controls": {}
                }
            })
            .to_string(),
        )
        .state_file(
            "oauth/metask.json",
            &json!({
                "access_token": "tok-unit",
                "refresh_token": "ref-unit",
                "expires_at": 9_999_999_999_i64,
                "gateway_url": "https://gw.example"
            })
            .to_string(),
        );
    case.default = json!({"provider": null, "model": null, "effort": null, "resolved": false});
    let mut catalog = FakeCatalog {
        default: case.default.clone(),
        renewal: None,
        refreshed: 0,
        gateway: None,
        session_listed: false,
        refresh_outcome: Some(json!({"outcome": "failed", "reason": "no answer in time"})),
    };
    let chosen = choose(
        StartInput {
            state_root: case.state(),
            cwd: case.work(),
            flags: Flags::default(),
            env: Env::default(),
            now: 1_000,
        },
        &mut catalog,
    )
    .expect("choose");
    assert_eq!(catalog.refreshed, 1, "must not fetch Metask's list twice");
    assert!(
        chosen
            .notices
            .iter()
            .any(|n| n.contains("offer-deadbeef") && n.contains("no answer in time")),
        "{:?}",
        chosen.notices
    );
}

#[test]
fn level_4_an_unresolved_default_with_expired_session_and_selected_model_refreshes_once() {
    let mut case = Case::new()
        .state_file(
            "config.json",
            &json!({
                "global_selection": {
                    "target": {"kind": "pinned_offer", "offer_id": "offer-deadbeef", "offer_revision": 1},
                    "controls": {}
                }
            })
            .to_string(),
        )
        .state_file(
            "oauth/metask.json",
            &json!({
                "access_token": "tok-unit-stale",
                "refresh_token": "ref-unit",
                "expires_at": 500_i64,
                "gateway_url": "https://gw.example"
            })
            .to_string(),
        )
        .state_file(
            "auth.json",
            &json!({"selected_model": "glm-5.3"}).to_string(),
        );
    case.default = json!({"provider": null, "model": null, "effort": null, "resolved": false});
    let mut catalog = FakeCatalog {
        default: case.default.clone(),
        renewal: None,
        refreshed: 0,
        gateway: None,
        session_listed: false,
        refresh_outcome: Some(json!({"outcome": "failed", "reason": "server error"})),
    };
    let chosen = choose(
        StartInput {
            state_root: case.state(),
            cwd: case.work(),
            flags: Flags::default(),
            env: Env::default(),
            now: 1_000,
        },
        &mut catalog,
    )
    .expect("choose");
    assert_eq!(
        catalog.refreshed, 1,
        "must not refresh an expired session twice"
    );
    assert!(
        chosen
            .notices
            .iter()
            .any(|n| n.contains("offer-deadbeef") && n.contains("server error")),
        "{:?}",
        chosen.notices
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

fn on_openai(protocol: Option<OpenAiProtocol>) -> Case {
    let mut case = Case::new().env("OPENAI_API_KEY", "sk-unit-workspace");
    case.flags.provider = Some("openai".into());
    case.flags.model = Some("gpt-6".into());
    case.flags.openai_protocol = protocol;
    case
}

fn wire(chosen: &Chosen) -> (&str, &str, Option<&str>, u32) {
    let route = chosen.route.as_ref().expect("a route");
    (
        route.protocol.as_str(),
        route.base_url.as_str(),
        route.offer_id.as_deref(),
        route.protocol_kind_code(),
    )
}

#[test]
fn the_openai_protocol_flag_takes_the_route_the_provider_lists_on_that_wire() {
    let unchosen = on_openai(None).choose().expect_err("two wires");
    assert!(unchosen.contains("several routes"), "{unchosen}");
    let responses = on_openai(Some(OpenAiProtocol::Responses)).chosen();
    assert_eq!(
        wire(&responses),
        (
            "openai_responses",
            "https://api.openai.example/v1/responses",
            Some("o-r1"),
            super::OPENAI_PROTOCOL_RESPONSES
        )
    );
    let chat = on_openai(Some(OpenAiProtocol::ChatCompletions)).chosen();
    assert_eq!(
        wire(&chat),
        (
            "openai_chat",
            "https://api.openai.example/v1/chat/completions",
            Some("o-c1"),
            super::PROTOCOL_DEFAULT
        )
    );
}

#[test]
fn the_openai_protocol_flag_wins_over_the_variable_and_the_variable_fills_in_without_it() {
    for (flag, value, want) in [
        (
            Some(OpenAiProtocol::ChatCompletions),
            "responses",
            "openai_chat",
        ),
        (Some(OpenAiProtocol::Responses), "chat", "openai_responses"),
        (
            Some(OpenAiProtocol::Responses),
            "chat_completions",
            "openai_responses",
        ),
        (None, "responses", "openai_responses"),
        (None, "chat", "openai_chat"),
    ] {
        let case = on_openai(flag).env("METACODES_OPENAI_PROTOCOL", value);
        assert_eq!(wire(&case.chosen()).0, want, "{flag:?} {value}");
    }
}

#[test]
fn an_openai_protocol_variable_outside_its_words_is_refused() {
    for value in ["", "completions", "Responses"] {
        let refused = on_openai(Some(OpenAiProtocol::Responses))
            .env("METACODES_OPENAI_PROTOCOL", value)
            .choose()
            .expect_err("refused");
        assert_eq!(
            refused,
            format!("invalid METACODES_OPENAI_PROTOCOL '{value}'")
        );
    }
}

#[test]
fn a_route_with_no_offer_on_the_chosen_wire_moves_its_endpoint_to_that_wire() {
    let mut case = Case::new().env("DEEPSEEK_API_KEY", "sk-unit-deepseek-shell");
    case.flags.provider = Some("deepseek".into());
    case.flags.model = Some("deepseek-flash".into());
    case.flags.openai_protocol = Some(OpenAiProtocol::Responses);
    let chosen = case.chosen();
    assert_eq!(
        wire(&chosen),
        (
            "openai_responses",
            "https://api.deepseek.example/responses",
            None,
            super::OPENAI_PROTOCOL_RESPONSES
        )
    );
    case.flags.channel = Some("anthropic".into());
    assert_eq!(
        case.choose().expect_err("named Messages route"),
        "--channel or --offer chose the Anthropic Messages route of DeepSeek, and the OpenAI protocol responses (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route. Drop one of them, or choose its OpenAI route: --channel default"
    );
}

#[test]
fn metask_on_chat_completions_takes_its_chat_route_or_the_gateway_chat_endpoint() {
    let mut case = Case::new().env("METASK_API_KEY", "sk-unit-metask");
    case.flags.openai_protocol = Some(OpenAiProtocol::ChatCompletions);
    case.flags.model = Some("glm-5.3".into());
    let listed = case.chosen();
    assert_eq!(listed.decision, Decision::MetaskKey);
    assert_eq!(
        wire(&listed),
        (
            "openai_chat",
            "https://napi.example/v1/chat/completions",
            Some("o-m3"),
            super::PROTOCOL_DEFAULT
        )
    );
    assert_eq!(
        listed.route.as_ref().unwrap().provider_kind_code(),
        super::PROVIDER_OPENAI
    );
    case.flags.model = Some("claude-opus".into());
    let moved = case.chosen();
    assert_eq!(
        wire(&moved),
        (
            "openai_chat",
            "https://napi.example/v1/chat/completions",
            None,
            super::PROTOCOL_DEFAULT
        )
    );
    let case = case.env("METACODES_BASE_URL", "http://127.0.0.1:9");
    assert_eq!(
        wire(&case.chosen()).1,
        "http://127.0.0.1:9/v1/chat/completions"
    );
}

#[test]
fn metask_on_the_responses_wire_is_refused_like_the_built_in_interface() {
    let mut named = Case::new().env("METASK_API_KEY", "sk-unit-metask");
    named.flags.provider = Some("metask".into());
    named.flags.openai_protocol = Some(OpenAiProtocol::Responses);
    assert_eq!(
        named.choose().expect_err("refused"),
        super::start::METASK_RESPONSES_REFUSED
    );
    let by_key = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .env("METACODES_OPENAI_PROTOCOL", "responses");
    assert_eq!(
        by_key.choose().expect_err("refused"),
        super::start::METASK_RESPONSES_REFUSED
    );
}

fn key_and_sign_in(flag: Option<AuthPrecedence>) -> Case {
    let expires = 1_000_000 + 3600;
    let mut case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .state_file(
            "oauth/metask.json",
            &json!({"schema_version": 1, "access_token": "sk-unit-stored", "refresh_token": "r", "expires_at": expires, "gateway_url": "https://gw.example"}).to_string(),
        );
    case.flags.provider = Some("metask".into());
    case.flags.model = Some("glm-5".into());
    case.flags.auth_precedence = flag;
    case
}

#[test]
fn the_auth_precedence_flag_puts_the_metask_sign_in_before_the_key() {
    let key_first = key_and_sign_in(Some(AuthPrecedence::ApiKeyFirst)).chosen();
    assert_eq!(
        bound(&key_first),
        ("metask", "glm-5", "sk-unit-metask", Origin::Metask)
    );
    assert!(key_first.metask_key_requested);
    let oauth_first = key_and_sign_in(Some(AuthPrecedence::OAuthFirst)).chosen();
    assert_eq!(oauth_first.decision, Decision::Named);
    assert_eq!(
        bound(&oauth_first),
        ("metask", "glm-5", "sk-unit-stored", Origin::MetaskSignIn)
    );
    assert_eq!(
        oauth_first.route.as_ref().unwrap().base_url,
        "https://gw.example/v1/messages"
    );
    assert!(!oauth_first.metask_key_requested);
}

#[test]
fn the_auth_precedence_flag_wins_over_the_variable_and_an_unknown_variable_is_ignored() {
    let key = ("sk-unit-metask", Origin::Metask);
    let sign_in = ("sk-unit-stored", Origin::MetaskSignIn);
    for (flag, value, want) in [
        (Some(AuthPrecedence::OAuthFirst), "api-key-first", sign_in),
        (Some(AuthPrecedence::OAuthFirst), "api_key_first", sign_in),
        (Some(AuthPrecedence::ApiKeyFirst), "oauth-first", key),
        (None, "oauth_first", sign_in),
        (None, "api-key-first", key),
        (Some(AuthPrecedence::OAuthFirst), "token-first", sign_in),
        (Some(AuthPrecedence::OAuthFirst), "", sign_in),
        (None, "token-first", key),
    ] {
        let chosen = key_and_sign_in(flag)
            .env("METACODES_AUTH_PRECEDENCE", value)
            .chosen();
        let (_, _, secret, origin) = bound(&chosen);
        assert_eq!((secret, origin), want, "{flag:?} {value:?}");
    }
}

#[test]
fn oauth_first_puts_the_stored_metask_oauth_token_before_the_shell_key() {
    let auth = r#"{"oauth":{"access_token":"sk-unit-stored","refresh_token":"r","token_type":"Bearer","expires_at":99999999999}}"#;
    let mut case = Case::new()
        .env("METASK_API_KEY", "sk-unit-metask")
        .state_file("auth.json", auth);
    let key_first = case.chosen();
    assert_eq!(key_first.decision, Decision::MetaskKey);
    assert_eq!(bound(&key_first).2, "sk-unit-metask");
    case.flags.auth_precedence = Some(AuthPrecedence::OAuthFirst);
    let oauth_first = case.chosen();
    assert_eq!(oauth_first.decision, Decision::MetaskKey);
    assert_eq!(bound(&oauth_first).2, "sk-unit-stored");
    case.flags.api_key = Some(Secret::new("sk-unit-flag"));
    assert_eq!(bound(&case.chosen()).2, "sk-unit-flag");
}

#[test]
fn a_sign_out_keeps_the_session_wide_flags_and_drops_the_route_flags() {
    let flags = Flags {
        provider: Some("metask".into()),
        model: Some("glm-5".into()),
        api_key: Some(Secret::new("sk-unit-flag")),
        openai_protocol: Some(OpenAiProtocol::ChatCompletions),
        auth_precedence: Some(AuthPrecedence::OAuthFirst),
        ..Flags::default()
    };
    let kept = flags.session_wide();
    assert_eq!(kept.openai_protocol, Some(OpenAiProtocol::ChatCompletions));
    assert_eq!(kept.auth_precedence, Some(AuthPrecedence::OAuthFirst));
    assert!(kept.provider.is_none() && kept.model.is_none() && kept.api_key.is_none());
}

fn on_house(provider: &str, model: &str, protocol: Option<OpenAiProtocol>) -> Case {
    let mut case = Case::new()
        .env("HOUSE_KEY", "sk-unit-workspace")
        .env("SPLIT_KEY", "sk-unit-workspace")
        .env("MONO_KEY", "sk-unit-workspace");
    case.flags.provider = Some(provider.into());
    case.flags.model = Some(model.into());
    case.flags.openai_protocol = protocol;
    case
}

const HOUSE_MOVED: &str = "the OpenAI protocol chat_completions moves House messages from its Anthropic Messages route to its OpenAI route: https://house.example/relay/v1/chat/completions";

#[test]
fn an_openai_protocol_on_a_messages_route_moves_to_the_providers_openai_route_and_says_so() {
    let plain = on_house("house", "house-model", None).chosen();
    assert_eq!(wire(&plain).0, "anthropic_messages");
    assert!(plain.notices.is_empty(), "{:?}", plain.notices);

    let moved = on_house(
        "house",
        "house-model",
        Some(OpenAiProtocol::ChatCompletions),
    )
    .chosen();
    assert_eq!(
        wire(&moved),
        (
            "openai_chat",
            "https://house.example/relay/v1/chat/completions",
            Some("o-h2"),
            super::PROTOCOL_DEFAULT
        )
    );
    assert_eq!(moved.notices, vec![HOUSE_MOVED.to_string()]);

    let by_variable = on_house("house", "house-model", None)
        .env("METACODES_OPENAI_PROTOCOL", "chat")
        .chosen();
    assert_eq!(by_variable.notices, vec![HOUSE_MOVED.to_string()]);

    let responses = on_house("house", "house-model", Some(OpenAiProtocol::Responses)).chosen();
    assert_eq!(
        wire(&responses),
        (
            "openai_responses",
            "https://house.example/relay/v1/responses",
            None,
            super::OPENAI_PROTOCOL_RESPONSES
        )
    );
    assert_eq!(
        responses.notices,
        vec!["the OpenAI protocol responses moves House messages from its Anthropic Messages route to its OpenAI route: https://house.example/relay/v1/responses".to_string()]
    );
}

#[test]
fn an_openai_channel_with_no_listed_offer_still_takes_the_moved_route() {
    let moved = on_house(
        "split",
        "split-model",
        Some(OpenAiProtocol::ChatCompletions),
    )
    .chosen();
    assert_eq!(
        wire(&moved),
        (
            "openai_chat",
            "https://split.example/v1/chat/completions",
            None,
            super::PROTOCOL_DEFAULT
        )
    );
    assert_eq!(
        moved.notices,
        vec!["the OpenAI protocol chat_completions moves Split relay from its Anthropic Messages route to its OpenAI route: https://split.example/v1/chat/completions".to_string()]
    );
}

#[test]
fn an_openai_protocol_on_a_provider_with_only_a_messages_route_is_refused() {
    assert_eq!(
        on_house("mono", "mono-model", Some(OpenAiProtocol::ChatCompletions))
            .choose()
            .expect_err("no OpenAI route"),
        "the OpenAI protocol chat_completions (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route, and Mono messages has none: its route speaks Anthropic Messages. Drop the protocol, or choose a provider with an OpenAI route."
    );
    assert_eq!(
        on_house("mono", "mono-model", None).chosen().notices,
        Vec::<String>::new()
    );
}

#[test]
fn an_openai_protocol_beside_a_channel_or_offer_naming_the_messages_route_is_refused() {
    let want = "--channel or --offer chose the Anthropic Messages route of House messages, and the OpenAI protocol chat_completions (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route. Drop one of them, or choose its OpenAI route: --channel openai";
    let mut channel = on_house(
        "house",
        "house-model",
        Some(OpenAiProtocol::ChatCompletions),
    );
    channel.flags.channel = Some("anthropic".into());
    assert_eq!(channel.choose().expect_err("channel"), want);
    let mut offer = on_house("house", "house-model", None).env("METACODES_OPENAI_PROTOCOL", "chat");
    offer.flags.model = None;
    offer.flags.offer = Some("o-h1".into());
    assert_eq!(offer.choose().expect_err("offer"), want);
}

#[test]
fn a_preset_on_the_messages_route_moves_with_the_protocol_and_its_named_channel_is_refused() {
    let config =
        json!({"presets": {"house": {"target": {"kind": "pinned_offer", "offer_id": "o-h1"}}}})
            .to_string();
    let mut case = Case::new()
        .env("HOUSE_KEY", "sk-unit-workspace")
        .state_file("config.json", &config);
    case.flags.preset = Some("house".into());
    case.flags.openai_protocol = Some(OpenAiProtocol::ChatCompletions);
    let moved = case.chosen();
    assert_eq!(moved.decision, Decision::Preset);
    assert_eq!(
        wire(&moved).1,
        "https://house.example/relay/v1/chat/completions"
    );
    assert_eq!(moved.notices, vec![HOUSE_MOVED.to_string()]);
    case.flags.channel = Some("anthropic".into());
    assert!(
        case.choose().expect_err("named channel").starts_with(
            "--channel or --offer chose the Anthropic Messages route of House messages"
        ),
    );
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

fn retired_default_case() -> Case {
    Case::new()
        .stored_default("metask", "DeepSeek-V4.1-Flash-1017")
        .gateway_lists(&["DeepSeek-V4.1-Flash-1017", "glm-5"])
        .state_file(
            "oauth/metask.json",
            &json!({"schema_version": 1, "access_token": "sk-unit-stored", "refresh_token": "r", "expires_at": 1_000_000 + 3600, "gateway_url": "https://gw.example"}).to_string(),
        )
}

#[test]
fn a_stored_default_may_be_replaced_later_only_when_no_model_was_named() {
    let unnamed = retired_default_case().chosen();
    assert_eq!(unnamed.decision, Decision::StoredDefault);
    assert!(matches!(
        unnamed.start_model_source,
        Some(crate::route::start::StartModelSource::StoredGlobal { .. })
    ));

    let mut by_flag = retired_default_case();
    by_flag.flags.model = Some("glm-5".into());
    let by_shell = retired_default_case().env("METACODES_MODEL", "glm-5");
    for case in [by_flag, by_shell] {
        let named = case.chosen();
        assert_eq!(named.decision, Decision::StoredDefault);
        let route = named.route.as_ref().expect("bound");
        assert_eq!(route.provider, "metask");
        assert_eq!(route.model, "glm-5");
        assert_eq!(
            named.start_model_source,
            Some(crate::route::start::StartModelSource::Explicit {
                model: "glm-5".into()
            })
        );
    }

    let by_file = retired_default_case()
        .state_file(".env", "METACODES_MODEL=glm-5\n")
        .chosen();
    assert_eq!(by_file.start_model_source, unnamed.start_model_source);
}

#[test]
fn named_model_overrides_stored_default_keeping_provider_and_channel_without_inheriting_effort() {
    let mut base = Case::new()
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .env("OPENAI_API_KEY", "sk-unit-workspace");
    base.default = json!({"provider": "deepseek", "model": "deepseek-pro", "effort": "high", "resolved": true});

    let mut by_flag = Case::new()
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .env("METACODES_MODEL", "deepseek-pro");
    by_flag.default = base.default.clone();
    by_flag.flags.model = Some("deepseek-flash".into());
    let chosen_flag = by_flag.chosen();
    assert_eq!(chosen_flag.decision, Decision::StoredDefault);
    let route_flag = chosen_flag.route.as_ref().expect("bound route");
    assert_eq!(route_flag.provider, "deepseek");
    assert_eq!(route_flag.channel, "default");
    assert_eq!(route_flag.model, "deepseek-flash");
    assert_eq!(route_flag.effort, None);
    assert_eq!(route_flag.key.expose(), "sk-unit-deepseek-file");

    let mut by_env = Case::new()
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .env("METACODES_MODEL", "deepseek-flash");
    by_env.default = base.default.clone();
    let chosen_env = by_env.chosen();
    let route_env = chosen_env.route.as_ref().expect("bound route");
    assert_eq!(route_env.provider, "deepseek");
    assert_eq!(route_env.model, "deepseek-flash");
    assert_eq!(route_env.effort, None);

    let mut by_dotenv = Case::new().state_file(
        ".env",
        "DEEPSEEK_API_KEY=sk-unit-deepseek-file\nMETACODES_MODEL=deepseek-flash\n",
    );
    by_dotenv.default = base.default.clone();
    let chosen_dotenv = by_dotenv.chosen();
    let route_dotenv = chosen_dotenv.route.as_ref().expect("bound route");
    assert_eq!(route_dotenv.model, "deepseek-pro");
    assert_eq!(route_dotenv.effort.as_deref(), Some("high"));
}

#[test]
fn named_model_incompatible_with_stored_default_or_unavailable_default_opens_unbound_without_switching_account()
 {
    let mut wrong_provider = Case::new()
        .state_file(
            ".env",
            "DEEPSEEK_API_KEY=sk-unit-deepseek-file\nOPENAI_API_KEY=sk-unit-workspace\n",
        )
        .stored_default("deepseek", "deepseek-pro");
    wrong_provider.flags.model = Some("gpt-6".into());
    let chosen = wrong_provider.chosen();
    assert!(
        chosen.route.is_none(),
        "must not bind Y or switch to openai: {:?}",
        chosen.route
    );
    assert!(chosen.unbound.is_some());
    assert!(
        chosen
            .reminder_text()
            .unwrap_or_default()
            .contains("/model")
    );

    let mut wrong_channel = Case::new()
        .state_file(
            "config.json",
            &json!({
                "global_selection": {
                    "target": {"kind": "pinned_offer", "offer_id": "o-d3", "offer_revision": 1}
                }
            })
            .to_string(),
        )
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .stored_default("deepseek", "deepseek-flash");
    wrong_channel.flags.model = Some("deepseek-pro".into());
    let chosen_channel = wrong_channel.chosen();
    assert!(
        chosen_channel.route.is_none(),
        "must not jump from anthropic channel to default channel: {:?}",
        chosen_channel.route
    );
    assert!(chosen_channel.unbound.is_some());

    let mut dead_default = Case::new()
        .state_file(
            "config.json",
            &json!({
                "global_selection": {
                    "target": {"kind": "pinned_offer", "offer_id": "offer-deadbeef", "offer_revision": 1}
                }
            })
            .to_string(),
        )
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n");
    dead_default.default =
        json!({"provider": null, "model": null, "effort": null, "resolved": false});
    dead_default.flags.model = Some("deepseek-flash".into());
    let chosen_dead = dead_default.chosen();
    assert!(
        chosen_dead.route.is_none(),
        "must not fall through to .env account when default is unavailable: {:?}",
        chosen_dead.route
    );
    assert!(chosen_dead.unbound.is_some());

    let mut global_off = Case::new()
        .state_file(
            "config.json",
            &json!({
                "global_default": false,
                "global_selection": {
                    "target": {"kind": "auto_route", "selector": "deepseek-pro"}
                }
            })
            .to_string(),
        )
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .stored_default("deepseek", "deepseek-pro");
    global_off.flags.model = Some("deepseek-flash".into());
    let chosen_off = global_off.chosen();
    assert_eq!(chosen_off.decision, Decision::DirectoryUnchosen);
    assert!(chosen_off.route.is_none());
    assert!(matches!(
        chosen_off.unbound,
        Some(Unbound::DirectoryUnchosen { .. })
    ));
}

#[test]
fn named_model_from_env_mentions_metacodes_model_and_flag_does_not() {
    use crate::l10n;
    use crate::l10n::Lang;

    let clear_cmd = if cfg!(windows) {
        "Remove-Item Env:METACODES_MODEL"
    } else {
        "unset METACODES_MODEL"
    };

    let env_bad = Case::new()
        .state_file(
            ".env",
            "DEEPSEEK_API_KEY=sk-unit-deepseek-file\nOPENAI_API_KEY=sk-unit-workspace\n",
        )
        .stored_default("deepseek", "deepseek-pro")
        .env("METACODES_MODEL", "gpt-6")
        .chosen();
    assert!(env_bad.route.is_none());
    let env_en = env_bad.reminder_text().unwrap_or_default();
    assert!(env_en.contains("METACODES_MODEL"), "en:\n{env_en}");
    assert!(env_en.contains(clear_cmd), "en:\n{env_en}");
    assert!(env_en.contains("shell startup config"), "en:\n{env_en}");
    assert!(env_en.contains("--model <id>"), "en:\n{env_en}");
    assert!(
        env_en.contains("--provider <id> --model gpt-6"),
        "en:\n{env_en}"
    );
    let env_short_en = crate::route::short_reason(env_bad.unbound.as_ref().expect("unbound"));
    assert!(
        env_short_en.contains("METACODES_MODEL"),
        "short en: {env_short_en}"
    );
    let (env_zh, env_short_zh) = l10n::with(Lang::ZhCn, || {
        (
            env_bad.reminder_text().unwrap_or_default(),
            crate::route::short_reason(env_bad.unbound.as_ref().expect("unbound")),
        )
    });
    assert!(env_zh.contains("METACODES_MODEL"), "zh:\n{env_zh}");
    assert!(env_zh.contains(clear_cmd), "zh:\n{env_zh}");
    assert!(env_zh.contains("启动配置"), "zh:\n{env_zh}");
    assert!(env_zh.contains("--model <id>"), "zh:\n{env_zh}");
    assert!(
        env_zh.contains("--provider <id> --model gpt-6"),
        "zh:\n{env_zh}"
    );
    assert!(
        env_short_zh.contains("METACODES_MODEL"),
        "short zh: {env_short_zh}"
    );

    let mut flag_bad = Case::new()
        .state_file(
            ".env",
            "DEEPSEEK_API_KEY=sk-unit-deepseek-file\nOPENAI_API_KEY=sk-unit-workspace\n",
        )
        .stored_default("deepseek", "deepseek-pro")
        .env("METACODES_MODEL", "deepseek-flash");
    flag_bad.flags.model = Some("gpt-6".into());
    let flag_chosen = flag_bad.chosen();
    assert!(flag_chosen.route.is_none());
    let flag_en = flag_chosen.reminder_text().unwrap_or_default();
    assert!(!flag_en.contains("METACODES_MODEL"), "flag en:\n{flag_en}");
    let flag_short_en = crate::route::short_reason(flag_chosen.unbound.as_ref().expect("unbound"));
    assert!(
        !flag_short_en.contains("METACODES_MODEL"),
        "flag short en: {flag_short_en}"
    );
    let (flag_zh, flag_short_zh) = l10n::with(Lang::ZhCn, || {
        (
            flag_chosen.reminder_text().unwrap_or_default(),
            crate::route::short_reason(flag_chosen.unbound.as_ref().expect("unbound")),
        )
    });
    assert!(!flag_zh.contains("METACODES_MODEL"), "flag zh:\n{flag_zh}");
    assert!(
        !flag_short_zh.contains("METACODES_MODEL"),
        "flag short zh: {flag_short_zh}"
    );

    let mut dead_env = Case::new()
        .state_file(
            "config.json",
            &json!({
                "global_selection": {
                    "target": {"kind": "pinned_offer", "offer_id": "offer-deadbeef", "offer_revision": 1}
                }
            })
            .to_string(),
        )
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .env("METACODES_MODEL", "deepseek-flash");
    dead_env.default = json!({"provider": null, "model": null, "effort": null, "resolved": false});
    let dead_env_chosen = dead_env.chosen();
    assert!(dead_env_chosen.route.is_none());
    let dead_en = dead_env_chosen.reminder_text().unwrap_or_default();
    assert!(dead_en.contains("METACODES_MODEL"), "dead en:\n{dead_en}");
    assert!(dead_en.contains(clear_cmd), "dead en:\n{dead_en}");
    assert!(
        dead_en.contains("shell startup config"),
        "dead en:\n{dead_en}"
    );
    assert!(
        dead_en.contains("--provider <id> --model deepseek-flash"),
        "dead en:\n{dead_en}"
    );
    let dead_zh = l10n::with(Lang::ZhCn, || {
        dead_env_chosen.reminder_text().unwrap_or_default()
    });
    assert!(dead_zh.contains("METACODES_MODEL"), "dead zh:\n{dead_zh}");
    assert!(dead_zh.contains(clear_cmd), "dead zh:\n{dead_zh}");
    assert!(dead_zh.contains("启动配置"), "dead zh:\n{dead_zh}");

    let mut dead_flag = Case::new()
        .state_file(
            "config.json",
            &json!({
                "global_selection": {
                    "target": {"kind": "pinned_offer", "offer_id": "offer-deadbeef", "offer_revision": 1}
                }
            })
            .to_string(),
        )
        .state_file(".env", "DEEPSEEK_API_KEY=sk-unit-deepseek-file\n")
        .env("METACODES_MODEL", "deepseek-pro");
    dead_flag.default = json!({"provider": null, "model": null, "effort": null, "resolved": false});
    dead_flag.flags.model = Some("deepseek-flash".into());
    let dead_flag_chosen = dead_flag.chosen();
    assert!(dead_flag_chosen.route.is_none());
    let dead_flag_en = dead_flag_chosen.reminder_text().unwrap_or_default();
    assert!(
        !dead_flag_en.contains("METACODES_MODEL"),
        "dead flag en:\n{dead_flag_en}"
    );
}

#[test]
fn stored_policy_channel_only_takes_single_channel() {
    let single = tempfile::tempdir().expect("tempdir");
    std::fs::write(
        single.path().join("config.json"),
        json!({
            "global_selection": {
                "target": {
                    "kind": "auto_route",
                    "selector": "deepseek-pro",
                    "policy": { "only_channels": ["cn-openai"] }
                }
            }
        })
        .to_string(),
    )
    .expect("write single");
    assert_eq!(
        crate::route::start::read_config(single.path())
            .stored_policy_channel
            .as_deref(),
        Some("cn-openai")
    );

    let multiple = tempfile::tempdir().expect("tempdir");
    std::fs::write(
        multiple.path().join("config.json"),
        json!({
            "global_selection": {
                "target": {
                    "kind": "auto_route",
                    "selector": "deepseek-pro",
                    "policy": { "only_channels": ["cn-openai", "global-openai"] }
                }
            }
        })
        .to_string(),
    )
    .expect("write multiple");
    assert_eq!(
        crate::route::start::read_config(multiple.path()).stored_policy_channel,
        None
    );
}

#[test]
fn metask_api_base_url_alone_emits_one_notice_without_leaking_url_or_key_and_keeps_destination() {
    let secret_key = "sk-metask-secret-987654";
    let secret_url = "https://private-relay.example.invalid/custom/v1?token=leak-me";
    let baseline = Case::new().env("METASK_API_KEY", secret_key).chosen();
    let with_env = Case::new()
        .env("METASK_API_KEY", secret_key)
        .env("METASK_API_BASE_URL", secret_url)
        .chosen();

    assert_eq!(bound(&with_env), bound(&baseline));
    let matching: Vec<&String> = with_env
        .notices
        .iter()
        .filter(|n| n.contains("METASK_API_BASE_URL"))
        .collect();
    assert_eq!(matching.len(), 1, "notices: {:?}", with_env.notices);
    let notice = matching[0];
    assert!(notice.contains("--base-url"), "{notice}");
    assert!(notice.contains("METACODES_BASE_URL"), "{notice}");
    for forbidden in [
        secret_key,
        secret_url,
        "private-relay.example.invalid",
        "/custom/v1",
        "leak-me",
    ] {
        assert!(!notice.contains(forbidden), "leaked {forbidden}: {notice}");
    }

    let with_base_env = Case::new()
        .env("METASK_API_KEY", secret_key)
        .env("METASK_API_BASE_URL", secret_url)
        .env("METACODES_BASE_URL", "https://explicit.example/v1")
        .chosen();
    assert!(
        !with_base_env
            .notices
            .iter()
            .any(|n| n.contains("METASK_API_BASE_URL")),
        "unexpected notice: {:?}",
        with_base_env.notices
    );

    let mut with_base_flag = Case::new()
        .env("METASK_API_KEY", secret_key)
        .env("METASK_API_BASE_URL", secret_url);
    with_base_flag.flags.base_url = Some("https://explicit.example/v1".into());
    let with_base_flag = with_base_flag.chosen();
    assert!(
        !with_base_flag
            .notices
            .iter()
            .any(|n| n.contains("METASK_API_BASE_URL")),
        "unexpected notice: {:?}",
        with_base_flag.notices
    );
}

#[test]
fn metask_api_base_url_notice_is_shown_only_once_across_restarts_in_same_state_root() {
    let shared = Case::new()
        .env("METASK_API_KEY", "sk-metask-secret-111")
        .env(
            "METASK_API_BASE_URL",
            "https://private-relay.example.invalid/v1",
        );
    let first = shared.chosen();
    assert_eq!(
        first
            .notices
            .iter()
            .filter(|n| n.contains("METASK_API_BASE_URL"))
            .count(),
        1
    );
    let second = shared.chosen();
    assert!(
        !second
            .notices
            .iter()
            .any(|n| n.contains("METASK_API_BASE_URL")),
        "repeated notice on second start: {:?}",
        second.notices
    );

    let zh = crate::l10n::with(crate::l10n::Lang::ZhCn, || {
        Case::new()
            .env("METASK_API_KEY", "sk-metask-secret-222")
            .env("METASK_API_BASE_URL", "https://zh-relay.example.invalid/v1")
            .chosen()
    });
    assert!(
        zh.notices
            .iter()
            .any(|n| n.contains("METASK_API_BASE_URL") && n.contains("不会改变请求和密钥发给谁")),
        "missing Chinese notice: {:?}",
        zh.notices
    );
}
