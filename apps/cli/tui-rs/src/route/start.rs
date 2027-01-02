use std::path::Path;
use std::path::PathBuf;

use serde_json::Value;
use serde_json::json;

use crate::path_style::PathStyle;

use super::OpenAiProtocol;
use super::ReminderContext;
use super::Route;
use super::Unbound;
use super::catalog::Catalog;
use super::catalog::Picked;
use super::catalog::ProviderEntry;
use super::catalog::Providers;
use super::catalog::StoredDefault as ListedDefault;
use super::catalog::Want;
use super::catalog::parse_offers;
use super::catalog::pick;
use super::credentials::AuthPrecedence;
use super::credentials::Credentials;
use super::credentials::Env;
use super::credentials::Found;
use super::credentials::Origin;
use super::credentials::Secret;
use super::credentials::dotenv;
use super::order::Decision;
use super::order::Facts;
use super::order::LocalChoice;
use super::order::Preset;
use super::order::StoredChoice;
use super::order::StoredDefault;
use super::order::decide;
use super::order::unknown_presets;

pub const METASK: &str = "metask";
pub const BASE_URL_ENV: &str = "METACODES_BASE_URL";
pub const METASK_API_BASE_URL_ENV: &str = "METASK_API_BASE_URL";
pub const METASK_API_BASE_URL_NOTICE: &str = "METASK_API_BASE_URL only identifies a Metask API address for request formatting and does not change where requests or credentials are sent. To route requests to another endpoint, set --base-url or METACODES_BASE_URL.";
pub const METASK_RESPONSES_REFUSED: &str =
    "Metask exposes the OpenAI chat/completions route, not Responses API";

pub(crate) fn gateway_origin(url: &str) -> &str {
    let mut trimmed = url.trim_end_matches('/');
    for suffix in ["/v1/messages", "/v1/chat/completions"] {
        if let Some(root) = trimmed.strip_suffix(suffix) {
            trimmed = root.trim_end_matches('/');
            break;
        }
    }
    trimmed
}

#[derive(Debug, Clone, Default)]
pub struct Flags {
    pub provider: Option<String>,
    pub offer: Option<String>,
    pub model: Option<String>,
    pub channel: Option<String>,
    pub preset: Option<String>,
    pub base_url: Option<String>,
    pub api_key: Option<Secret>,
    pub reasoning_effort: Option<String>,
    pub openai_protocol: Option<OpenAiProtocol>,
    pub auth_precedence: Option<AuthPrecedence>,
}

impl Flags {
    pub fn session_wide(&self) -> Flags {
        Flags {
            openai_protocol: self.openai_protocol,
            auth_precedence: self.auth_precedence,
            ..Flags::default()
        }
    }
}

#[derive(Debug, Clone)]
pub struct StartInput {
    pub state_root: PathBuf,
    pub cwd: PathBuf,
    pub flags: Flags,
    pub env: Env,
    pub now: i64,
}

pub fn now_seconds() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StartModelSource {
    StoredGlobal {
        model: String,
        effort: Option<String>,
        offer_id: Option<String>,
    },
    StoredAuth {
        model: String,
        effort: Option<String>,
        auth_path: PathBuf,
    },
    StoredKept {
        model: String,
    },
    Explicit {
        model: String,
    },
}

#[derive(Debug)]
pub struct Chosen {
    pub route: Option<Route>,
    pub decision: Decision,
    pub unbound: Option<Unbound>,
    pub reminder: ReminderContext,
    pub notices: Vec<String>,
    pub warnings: Vec<String>,
    pub credentials: Credentials,
    pub file_key_counts: bool,
    pub metask_key_requested: bool,
    pub endpoint_override: Option<(String, String)>,
    pub preset: Option<String>,
    pub start_model_source: Option<StartModelSource>,
}

impl Chosen {
    pub fn reminder_text(&self) -> Option<String> {
        self.unbound
            .as_ref()
            .map(|reason| super::reminder(reason, &self.reminder))
    }
}

#[derive(Debug, Clone, Default)]
pub struct ConfigFacts {
    pub path: PathBuf,
    pub unreadable: Option<String>,
    pub presets: Vec<(String, Value)>,
    pub directory_presets: Vec<(String, String)>,
    pub global_default: bool,
    pub stored_pin: Option<String>,
    pub stored_offer_id: Option<String>,
    pub stored_policy_channel: Option<String>,
    pub other_env: Vec<String>,
}

impl ConfigFacts {
    fn preset(&self, name: &str) -> Option<&Value> {
        self.presets.iter().find(|(n, _)| n == name).map(|(_, v)| v)
    }

    fn defined(&self) -> Vec<String> {
        self.presets.iter().map(|(n, _)| n.clone()).collect()
    }

    fn judge(&self, name: Option<String>) -> Preset {
        match name {
            None => Preset::None,
            Some(name) if self.unreadable.is_none() && self.preset(&name).is_some() => {
                Preset::Found(name)
            }
            Some(name) => Preset::Unknown(name),
        }
    }

    fn defined_words(&self) -> String {
        let path = self.path.display();
        if let Some(why) = &self.unreadable {
            return format!("{path} cannot be read ({why}), so no preset can be looked up.");
        }
        if self.presets.is_empty() {
            return format!(
                "{path} defines no presets. How to: {}#presets",
                dotenv::GUIDE_URL
            );
        }
        format!(
            "{path} defines no such preset (presets: {}).",
            self.defined().join(", ")
        )
    }
}

pub fn read_config(state_root: &Path) -> ConfigFacts {
    let path = state_root.join("config.json");
    let mut facts = ConfigFacts {
        path: path.clone(),
        global_default: true,
        ..ConfigFacts::default()
    };
    let text = match std::fs::read_to_string(&path) {
        Ok(text) => text,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return facts,
        Err(err) => {
            facts.unreadable = Some(format!("{:?}", err.kind()));
            return facts;
        }
    };
    let root: Value = match serde_json::from_str(&text) {
        Ok(Value::Object(map)) => Value::Object(map),
        Ok(_) | Err(_) => {
            facts.unreadable = Some("InvalidDocument".to_string());
            return facts;
        }
    };
    if let Some(map) = root.get("presets").and_then(Value::as_object) {
        facts.presets = map.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
    }
    if let Some(map) = root.get("directory_presets").and_then(Value::as_object) {
        facts.directory_presets = map
            .iter()
            .filter_map(|(k, v)| Some((k.clone(), v.as_str()?.to_string())))
            .collect();
    }
    if let Some(on) = root.get("global_default").and_then(Value::as_bool) {
        facts.global_default = on;
    }
    facts.stored_pin = stored_pin(&root["global_selection"]["target"]);
    facts.stored_offer_id = (root["global_selection"]["target"]["kind"].as_str()
        == Some("pinned_offer"))
    .then(|| {
        root["global_selection"]["target"]["offer_id"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    })
    .flatten();
    facts.stored_policy_channel = (root["global_selection"]["target"]["kind"].as_str()
        == Some("auto_route"))
    .then(|| {
        root["global_selection"]["target"]["policy"]["only_channels"]
            .as_array()
            .filter(|channels| channels.len() == 1)
            .and_then(|channels| channels.first())
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    })
    .flatten();
    if let Some(map) = root.get("providers").and_then(Value::as_object) {
        for entry in map.values() {
            for pooled in entry["credentials"].as_array().into_iter().flatten() {
                if let Some(name) = pooled["env"].as_str() {
                    facts.other_env.push(name.to_string());
                }
            }
        }
    }
    if let Some(map) = root.get("provider_catalogs").and_then(Value::as_object) {
        for entry in map.values() {
            if let Some(name) = entry["credential_env"].as_str().filter(|s| !s.is_empty()) {
                facts.other_env.push(name.to_string());
            }
        }
    }
    facts
}

fn stored_pin(target: &Value) -> Option<String> {
    match target["kind"].as_str()? {
        "pinned_offer" => Some(format!("offer {}", target["offer_id"].as_str()?)),
        "auto_route" => Some(format!("'{}'", target["selector"].as_str()?)),
        _ => None,
    }
}

fn trim_separators(path: &str) -> &str {
    PathStyle::HOST.trim_trailing(path)
}

pub fn directory_key(cwd: &Path) -> String {
    let mut dir = Some(cwd);
    while let Some(here) = dir {
        if here.join(".git").exists() {
            return trim_separators(&here.display().to_string()).to_string();
        }
        dir = here.parent();
    }
    trim_separators(&cwd.display().to_string()).to_string()
}

fn remembered_for(config: &ConfigFacts, key: &str) -> Option<String> {
    if let Some((_, name)) = config
        .directory_presets
        .iter()
        .find(|(path, _)| trim_separators(path) == key)
    {
        return Some(name.clone());
    }
    config.directory_presets.iter().find_map(|(path, name)| {
        let resolved = crate::kernel::real_path(Path::new(path)).ok()?;
        (trim_separators(&resolved.display().to_string()) == key).then(|| name.clone())
    })
}

struct Target {
    provider: Option<String>,
    offer: Option<String>,
    model: Option<String>,
    channel: Option<String>,
    effort: Option<String>,
}

fn selection_target(selection: &Value, catalog: &mut dyn Catalog) -> Target {
    let target = &selection["target"];
    let effort = selection["controls"]["reasoning_effort"]["text"]
        .as_str()
        .map(str::to_string);
    let mut out = Target {
        provider: None,
        offer: None,
        model: None,
        channel: None,
        effort,
    };
    match target["kind"].as_str() {
        Some("pinned_offer") => out.offer = target["offer_id"].as_str().map(str::to_string),
        Some("auto_route") => {
            let selector = target["selector"].as_str().unwrap_or_default();
            if let Some((provider, model)) = selector.split_once('/')
                && let Ok(json) = catalog.offers(&json!({ "provider": provider }).to_string())
                && !parse_offers(&json).is_empty()
            {
                out.provider = Some(provider.to_string());
                out.model = Some(model.to_string());
            } else if let Ok(json) = catalog.offers("{}")
                && let Some(found) = parse_offers(&json)
                    .into_iter()
                    .find(|o| o.matches(selector))
            {
                out.provider = Some(found.provider);
                out.model = Some(found.model);
            } else {
                out.model = Some(selector.to_string());
            }
        }
        _ => {}
    }
    out
}

fn preset_provider(config: &ConfigFacts, name: &str, catalog: &mut dyn Catalog) -> Option<String> {
    let target = selection_target(config.preset(name)?, catalog);
    if let Some(provider) = target.provider {
        return Some(provider);
    }
    offer_provider(catalog, &target.offer?)
}

fn offer_provider(catalog: &mut dyn Catalog, id: &str) -> Option<String> {
    let json = catalog.offers("{}").ok()?;
    parse_offers(&json)
        .into_iter()
        .find(|o| o.offer_id == id)
        .map(|o| o.provider)
}

fn offer_channel(catalog: &mut dyn Catalog, provider: &str, id: &str) -> Option<String> {
    let json = catalog
        .offers(&json!({ "provider": provider }).to_string())
        .ok()?;
    parse_offers(&json)
        .into_iter()
        .find(|o| o.offer_id == id && !o.channel.is_empty())
        .map(|o| o.channel)
}

fn offer_channel_for_model(
    catalog: &mut dyn Catalog,
    provider: &str,
    model: &str,
) -> Option<String> {
    let json = catalog
        .offers(&json!({ "provider": provider }).to_string())
        .ok()?;
    let mut found: Option<String> = None;
    for offer in parse_offers(&json) {
        if !offer.matches(model) || offer.channel.is_empty() {
            continue;
        }
        match &found {
            None => found = Some(offer.channel),
            Some(existing) if existing == &offer.channel => {}
            Some(_) => return None,
        }
    }
    found
}

fn is_metask(providers: &Providers, name: &str) -> bool {
    providers.find(name).is_some_and(|p| p.id == METASK)
}

fn keeps_stored_effort(
    override_model: Option<&str>,
    stored_model: Option<&str>,
    picked_model: &str,
) -> bool {
    let Some(explicit) = override_model else {
        return true;
    };
    let Some(stored) = stored_model else {
        return false;
    };
    explicit == stored || picked_model == stored
}

pub struct Binder<'a> {
    pub credentials: &'a Credentials,
    pub providers: &'a Providers,
    pub now: i64,
    pub file_key_counts: bool,
    pub metask_key_requested: bool,
}

impl Binder<'_> {
    pub fn metask_session_key(&self, catalog: &mut dyn Catalog) -> Option<(Found, Option<String>)> {
        self.metask_session_key_checked(catalog, true, false)
    }

    pub fn metask_session_key_checked(
        &self,
        catalog: &mut dyn Catalog,
        allow_refresh: bool,
        renewal_in_flight: bool,
    ) -> Option<(Found, Option<String>)> {
        let mut session = self.credentials.metask_session()?;
        if !session.fresh(self.now) {
            if !allow_refresh {
                return renewal_in_flight.then_some((
                    Found {
                        key: session.access,
                        origin: Origin::MetaskSignIn,
                    },
                    session.gateway,
                ));
            }
            let _ = catalog.offers(&json!({ "provider": METASK, "refresh": true }).to_string());
            session = self.credentials.metask_session()?;
            if !session.fresh(now_seconds().max(self.now)) {
                return None;
            }
        }
        Some((
            Found {
                key: session.access,
                origin: Origin::MetaskSignIn,
            },
            session.gateway,
        ))
    }

    pub fn credential(
        &self,
        entry: &ProviderEntry,
        catalog: &mut dyn Catalog,
    ) -> Option<(Found, Option<String>)> {
        if entry.id == METASK {
            let key = || {
                self.credentials
                    .metask_key(self.file_key_counts)
                    .map(|found| (found, None))
            };
            if self.metask_key_requested {
                return key();
            }
            return self.metask_session_key(catalog).or_else(key);
        }
        self.credentials
            .provider_key(&entry.id, &entry.key_env, self.now)
            .map(|found| (found, None))
    }

    pub fn has_credential(&self, entry: &ProviderEntry) -> bool {
        if entry.id == METASK {
            return self.credentials.metask_key(self.file_key_counts).is_some()
                || self.credentials.metask_session().is_some();
        }
        self.credentials
            .provider_key(&entry.id, &entry.key_env, self.now)
            .is_some()
            || self.credentials.provider_signed_in(&entry.id)
    }

    pub fn missing(&self, entry: &ProviderEntry) -> Unbound {
        Unbound::MissingCredential {
            display_name: if entry.display_name.is_empty() {
                entry.id.clone()
            } else {
                entry.display_name.clone()
            },
            variables: if entry.id == METASK {
                Vec::new()
            } else {
                entry.key_env.clone()
            },
            login_id: (entry.id != METASK).then(|| entry.id.clone()),
            metask: entry.id == METASK,
        }
    }

    pub fn bind(
        &self,
        catalog: &mut dyn Catalog,
        picked: &Picked,
        base_url: Option<&str>,
        effort: Option<String>,
    ) -> Result<Route, Bind> {
        let entry = self.providers.find(&picked.offer.provider).ok_or_else(|| {
            Bind::Refused(format!("unknown provider '{}'", picked.offer.provider))
        })?;
        let Some((found, gateway)) = self.credential(entry, catalog) else {
            return Err(Bind::Missing(self.missing(entry)));
        };
        let mut route =
            super::catalog::build(self.providers, picked, found, base_url, gateway.as_deref())
                .map_err(Bind::Refused)?;
        route.effort = effort;
        Ok(route)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Bind {
    Refused(String),
    Missing(Unbound),
}

fn environment_keys(providers: &Providers, env: &Env) -> Vec<String> {
    let mut names: Vec<String> = Vec::new();
    for entry in &providers.list {
        if entry.id == METASK {
            continue;
        }
        for name in &entry.key_env {
            if env.non_empty(name).is_some() && !names.contains(name) {
                names.push(name.clone());
            }
        }
    }
    names
}

pub fn choose(input: StartInput, catalog: &mut dyn Catalog) -> Result<Chosen, String> {
    let mut providers = Providers::parse(
        &catalog
            .providers()
            .map_err(|e| format!("cannot read the provider list: {e}"))?,
    );
    let config = read_config(&input.state_root);
    let allowlist = providers.allowlist(config.other_env.clone());
    let flags = input.flags;
    let from_env = OpenAiProtocol::from_env(&input.env)?;
    let protocol = flags.openai_protocol.or(from_env);
    let mut credentials = Credentials::load(
        input.state_root.clone(),
        input.env.clone(),
        &allowlist,
        flags.api_key.clone(),
    );
    credentials.prefer(flags.auth_precedence);
    let mut warnings = Vec::new();
    if let Some(summary) = credentials.local().ignored_summary() {
        warnings.push(summary);
    }
    let env = &input.env;
    let named_provider = flags
        .provider
        .clone()
        .or_else(|| env.non_empty(dotenv::PROVIDER_VARIABLE).map(str::to_string));
    let model_from_env = flags.model.is_none() && env.non_empty(dotenv::MODEL_VARIABLE).is_some();
    let model = flags
        .model
        .clone()
        .or_else(|| env.non_empty(dotenv::MODEL_VARIABLE).map(str::to_string));
    let responses = protocol == Some(OpenAiProtocol::Responses);
    if responses
        && named_provider
            .as_deref()
            .is_some_and(|name| is_metask(&providers, name))
    {
        return Err(METASK_RESPONSES_REFUSED.to_string());
    }
    let named = named_provider.is_some() || flags.offer.is_some();
    let named_origin_flag = flags.preset.is_some();
    let flag_owner = if !named {
        Some(METASK.to_string())
    } else if let Some(name) = named_provider.as_deref() {
        providers.find(name).map(|entry| entry.id.clone())
    } else {
        flags
            .offer
            .as_deref()
            .and_then(|id| offer_provider(catalog, id))
    };
    credentials.own_flag_key(flag_owner);
    let preset_name = flags
        .preset
        .clone()
        .or_else(|| env.non_empty(dotenv::PRESET_VARIABLE).map(str::to_string));
    let directory = directory_key(&input.cwd);
    let preset = config.judge(preset_name);
    let directory_preset = config.judge(remembered_for(&config, &directory));
    let local_preset = config.judge(
        credentials
            .local()
            .get(dotenv::PRESET_VARIABLE)
            .map(str::to_string),
    );
    let local_preset_on_metask = match &local_preset {
        Preset::Found(name) => {
            Some(preset_provider(&config, name, catalog).is_some_and(|p| is_metask(&providers, &p)))
        }
        Preset::Unknown(_) if credentials.local().get(dotenv::PROVIDER_VARIABLE).is_none() => {
            Some(false)
        }
        Preset::Unknown(_) | Preset::None => None,
    };
    let file_key_counts = credentials.local_metask_key_counts(local_preset_on_metask);
    let metask_key_requested = credentials.metask_key_requested(file_key_counts);
    let above_default = named || preset.found().is_some() || directory_preset.found().is_some();
    let consults_default = !above_default && config.global_default && config.unreadable.is_none();
    let mut default_lookup = None;
    if consults_default && providers.default == Some(ListedDefault::Unresolved) {
        let lookup = look_up_stored_default(catalog, &credentials, metask_key_requested);
        if !lookup.timed_out
            && let Ok(json) = catalog.providers()
            && Providers::well_formed(&json)
        {
            providers = Providers::parse(&json);
        }
        default_lookup = Some(lookup);
    }
    let binder = Binder {
        credentials: &credentials,
        providers: &providers,
        now: input.now,
        file_key_counts,
        metask_key_requested,
    };
    let stored_default = if above_default || !config.global_default {
        StoredDefault::None
    } else if config.unreadable.is_some() {
        StoredDefault::Unreadable
    } else {
        match &providers.default {
            None => StoredDefault::None,
            Some(ListedDefault::Unresolved) => StoredDefault::Unavailable {
                pin: config
                    .stored_pin
                    .clone()
                    .unwrap_or_else(|| "global_selection".to_string()),
                why: default_lookup
                    .as_ref()
                    .map(|lookup| lookup.why.clone())
                    .unwrap_or_else(|| crate::l10n::route_default_list_no_local().to_string()),
            },
            Some(ListedDefault::Resolved {
                provider,
                channel,
                model,
                effort,
            }) => {
                let label = format!("{} · {}", providers.display_name(provider), model);
                match providers.find(provider) {
                    Some(entry) if !binder.has_credential(entry) => {
                        StoredDefault::LacksCredential(label)
                    }
                    _ => StoredDefault::Usable(StoredChoice {
                        label,
                        provider: provider.clone(),
                        channel: channel.clone(),
                        model: model.clone(),
                        effort: effort.clone(),
                    }),
                }
            }
        }
    };
    let auth = credentials.auth_file();
    let facts = Facts {
        named,
        preset: preset.clone(),
        directory_preset: directory_preset.clone(),
        stored_default: stored_default.clone(),
        metask_key: credentials.metask_key(file_key_counts).is_some()
            || auth.state == super::credentials::AuthFileState::Unreadable,
        metask_key_requested,
        metask_session: credentials.metask_session().is_some(),
        local_preset: local_preset.clone(),
        local: match credentials.local().choice() {
            dotenv::Choice::None => LocalChoice::None,
            dotenv::Choice::Provider { name, named } => LocalChoice::Provider { name, named },
            dotenv::Choice::Several(ids) => LocalChoice::Several(ids),
        },
        global_default: config.global_default,
        metask_key_handed: flags.api_key.is_some(),
    };
    let decision = decide(&facts);
    let mut notices = Vec::new();
    let moved_from = std::cell::Cell::new(None);
    let pick = |catalog: &mut dyn Catalog, providers: &Providers, want: &Want| {
        let picked = pick(catalog, providers, want)?;
        moved_from.set(picked.moved_from);
        Ok::<_, String>(picked)
    };
    let unknown = unknown_presets(&facts, decision);
    if unknown.any() {
        let where_ = config.defined_words();
        let mut report = Vec::new();
        if let Some(name) = &unknown.named {
            let named_as = if named_origin_flag {
                format!("--preset {name}")
            } else {
                format!("{}={name} (in the shell)", dotenv::PRESET_VARIABLE)
            };
            report.push(format!("{named_as}: {where_}"));
        }
        if let Some(name) = &unknown.directory {
            report.push(format!(
                "The preset {name} remembered for {directory}: {where_}"
            ));
        }
        if let Some(name) = &unknown.local {
            report.push(format!(
                "{}={name} in {}: {where_}",
                dotenv::PRESET_VARIABLE,
                credentials.local().path.display()
            ));
        }
        notices.push(format!("{}\nStarted without it.", report.join("\n")));
    }
    let base_url = flags
        .base_url
        .clone()
        .or_else(|| env.non_empty(BASE_URL_ENV).map(str::to_string));
    if base_url.is_none() && env.non_empty(METASK_API_BASE_URL_ENV).is_some() {
        notices.push(METASK_API_BASE_URL_NOTICE.to_string());
    }
    let preset_line = match decision {
        Decision::Preset => preset.found().map(|name| {
            let from = if named_origin_flag {
                "--preset".to_string()
            } else {
                format!("{} in the shell", dotenv::PRESET_VARIABLE)
            };
            format!("{name} (from {from})")
        }),
        Decision::DirectoryPreset => directory_preset
            .found()
            .map(|name| format!("{name} (from directory_presets for {directory})")),
        Decision::LocalPreset => local_preset.found().map(|name| {
            format!(
                "{name} (from {} in {})",
                dotenv::PRESET_VARIABLE,
                credentials.local().path.display()
            )
        }),
        _ => None,
    };
    let mut unchosen_local = Vec::new();
    let named_session_route = decision == Decision::Named
        && named_provider
            .as_deref()
            .is_some_and(|name| name.eq_ignore_ascii_case(METASK))
        && credentials.metask_key(file_key_counts).is_none()
        && credentials.metask_session().is_some();
    let sign_in_unchosen = (named_session_route || decision == Decision::MetaskSession)
        && model.is_none()
        && auth.selected_model.is_none();
    let listed_default = if sign_in_unchosen {
        match &default_lookup {
            Some(lookup) if lookup.fetched_session => lookup
                .session_offers
                .as_deref()
                .and_then(listed_metask_default_from),
            _ => listed_metask_default(catalog),
        }
    } else {
        None
    };
    let unavailable_for_named_model = match (&stored_default, &model) {
        (StoredDefault::Unavailable { pin, why }, Some(requested)) => {
            Some((requested.clone(), pin.clone(), why.clone()))
        }
        _ => None,
    };
    let bound: Result<Option<Route>, Bind> = if let Some((requested, pin, why)) =
        unavailable_for_named_model.clone()
    {
        Err(Bind::Missing(Unbound::DefaultModelIncompatible {
            model: requested,
            route: None,
            pin: Some(pin),
            why,
            from_env: model_from_env,
        }))
    } else {
        match decision {
            Decision::Named => {
                let session_route = named_session_route;
                let stored_model = if session_route && model.is_none() {
                    auth.selected_model.clone()
                } else {
                    None
                };
                if sign_in_unchosen && listed_default.is_none() {
                    Err(Bind::Missing(Unbound::MetaskModelUnchosen))
                } else {
                    let chosen_model = model
                        .clone()
                        .or(stored_model.clone())
                        .or(listed_default.clone());
                    let want = Want {
                        provider: named_provider.as_deref(),
                        channel: flags.channel.as_deref(),
                        offer_id: flags.offer.as_deref(),
                        model: chosen_model.as_deref(),
                        protocol,
                        route_named: flags.channel.is_some() || flags.offer.is_some(),
                        require_listed_model: false,
                    };
                    let picked = pick(catalog, &providers, &want)?;
                    binder
                        .bind(catalog, &picked, base_url.as_deref(), None)
                        .map(|mut route| {
                            if stored_model.is_some() {
                                route.effort = auth.reasoning_effort.clone();
                            }
                            Some(route)
                        })
                }
            }
            Decision::Preset | Decision::DirectoryPreset | Decision::LocalPreset => {
                let name = match decision {
                    Decision::Preset => preset.found(),
                    Decision::DirectoryPreset => directory_preset.found(),
                    _ => local_preset.found(),
                }
                .unwrap_or_default()
                .to_string();
                let selection = config.preset(&name).cloned().unwrap_or(Value::Null);
                let target = selection_target(&selection, catalog);
                let want = Want {
                    provider: target.provider.as_deref(),
                    channel: flags.channel.as_deref().or(target.channel.as_deref()),
                    offer_id: target.offer.as_deref(),
                    model: model.as_deref().or(target.model.as_deref()),
                    protocol,
                    route_named: flags.channel.is_some(),
                    require_listed_model: false,
                };
                match pick(catalog, &providers, &want) {
                    Ok(picked) => {
                        let effort = if target.offer.is_some()
                            || keeps_stored_effort(
                                model.as_deref(),
                                target.model.as_deref(),
                                &picked.model,
                            ) {
                            target.effort
                        } else {
                            None
                        };
                        binder
                            .bind(catalog, &picked, base_url.as_deref(), effort)
                            .map(Some)
                    }
                    Err(why) if super::catalog::refused_for_protocol(&why) => {
                        Err(Bind::Refused(why))
                    }
                    Err(why) => Err(Bind::Missing(Unbound::PresetUnavailable {
                        name,
                        config_path: config.path.display().to_string(),
                        why,
                    })),
                }
            }
            Decision::StoredDefault => {
                let StoredDefault::Usable(stored) = &stored_default else {
                    return Err("the stored /model default cannot be read".to_string());
                };
                let stored_channel = stored
                    .channel
                    .clone()
                    .or_else(|| {
                        config
                            .stored_offer_id
                            .as_deref()
                            .and_then(|id| offer_channel(catalog, &stored.provider, id))
                    })
                    .or_else(|| config.stored_policy_channel.clone())
                    .or_else(|| offer_channel_for_model(catalog, &stored.provider, &stored.model));
                if let Some(requested_model) = model.as_deref() {
                    let target_channel = flags.channel.as_deref().or(stored_channel.as_deref());
                    if stored.provider == METASK
                        && !metask_key_requested
                        && credentials.metask_session().is_some()
                        && !default_lookup
                            .as_ref()
                            .is_some_and(|lookup| lookup.fetched_session)
                    {
                        let req = json!({
                            "provider": METASK,
                            "refresh": true,
                            "metask": { "via": "session" }
                        });
                        let _ = catalog.offers_within(&req.to_string(), DEFAULT_LOOKUP_TIMEOUT);
                    }
                    let want = Want {
                        provider: Some(&stored.provider),
                        channel: target_channel,
                        offer_id: None,
                        model: Some(requested_model),
                        protocol,
                        route_named: flags.channel.is_some(),
                        require_listed_model: true,
                    };
                    match pick(catalog, &providers, &want) {
                        Ok(picked) => {
                            let effort = if keeps_stored_effort(
                                Some(requested_model),
                                Some(&stored.model),
                                &picked.model,
                            ) {
                                stored.effort.clone()
                            } else {
                                None
                            };
                            binder
                                .bind(catalog, &picked, base_url.as_deref(), effort)
                                .map(Some)
                        }
                        Err(why) if super::catalog::refused_for_protocol(&why) => {
                            Err(Bind::Refused(why))
                        }
                        Err(why) => {
                            let provider_name = providers.display_name(&stored.provider);
                            let route_label = match target_channel {
                                Some(ch) if !ch.is_empty() && ch != "default" => {
                                    format!("{provider_name}/{ch}")
                                }
                                _ => provider_name,
                            };
                            Err(Bind::Missing(Unbound::DefaultModelIncompatible {
                                model: requested_model.to_string(),
                                route: Some(route_label),
                                pin: None,
                                why,
                                from_env: model_from_env,
                            }))
                        }
                    }
                } else {
                    let want = Want {
                        provider: Some(&stored.provider),
                        channel: stored_channel.as_deref(),
                        model: Some(&stored.model),
                        protocol,
                        ..Want::default()
                    };
                    let picked = pick(catalog, &providers, &want)?;
                    binder
                        .bind(catalog, &picked, base_url.as_deref(), stored.effort.clone())
                        .map(Some)
                }
            }
            Decision::MetaskSession if sign_in_unchosen && listed_default.is_none() => {
                Err(Bind::Missing(Unbound::MetaskModelUnchosen))
            }
            Decision::MetaskKey | Decision::MetaskSession => {
                let chosen_model = model
                    .clone()
                    .or(auth.selected_model.clone())
                    .or(listed_default.clone());
                let want = Want {
                    provider: Some(METASK),
                    model: chosen_model.as_deref(),
                    protocol,
                    ..Want::default()
                };
                let picked = pick(catalog, &providers, &want)?;
                let entry = providers
                    .find(METASK)
                    .ok_or_else(|| "unknown provider 'metask'".to_string())?;
                let found = if decision == Decision::MetaskKey {
                    credentials
                        .metask_key(file_key_counts)
                        .map(|found| (found, None))
                } else {
                    let allow_refresh = !default_lookup
                        .as_ref()
                        .is_some_and(|lookup| lookup.fetched_session);
                    let renewal_in_flight = default_lookup
                        .as_ref()
                        .is_some_and(|lookup| lookup.timed_out);
                    binder.metask_session_key_checked(catalog, allow_refresh, renewal_in_flight)
                };
                match found {
                    Some((found, gateway)) => {
                        let mut route = super::catalog::build(
                            &providers,
                            &picked,
                            found,
                            base_url.as_deref(),
                            gateway.as_deref(),
                        )?;
                        if keeps_stored_effort(
                            model.as_deref(),
                            auth.selected_model.as_deref(),
                            &picked.model,
                        ) {
                            route.effort = auth.reasoning_effort.clone();
                        }
                        Ok(Some(route))
                    }
                    None if auth.state == super::credentials::AuthFileState::Stored
                        && auth.api_key.is_none()
                        && auth.oauth_access.is_none()
                        && decision == Decision::MetaskKey =>
                    {
                        Err(Bind::Missing(Unbound::MetaskLoginIncomplete))
                    }
                    None => Err(Bind::Missing(binder.missing(entry))),
                }
            }
            Decision::LocalProvider => {
                let LocalChoice::Provider { name, named } = &facts.local else {
                    return Err("the .env provider cannot be read".to_string());
                };
                if *named && providers.find(name).is_none() {
                    return Err(format!(
                        "{}={name} in {} names no provider this install has; `metacodes --check-providers` lists them",
                        dotenv::PROVIDER_VARIABLE,
                        credentials.local().path.display()
                    ));
                }
                let local_model = model.clone().or_else(|| {
                    credentials
                        .local()
                        .get(dotenv::MODEL_VARIABLE)
                        .map(str::to_string)
                });
                let want = Want {
                    provider: Some(name),
                    model: local_model.as_deref(),
                    protocol,
                    ..Want::default()
                };
                let picked = pick(catalog, &providers, &want)?;
                binder
                    .bind(catalog, &picked, base_url.as_deref(), None)
                    .map(Some)
            }
            Decision::LocalUnchosen => {
                if let LocalChoice::Several(ids) = &facts.local {
                    unchosen_local = ids.iter().map(|id| providers.display_name(id)).collect();
                    notices.push(super::unchosen_local_notice(&unchosen_local));
                }
                Err(Bind::Missing(Unbound::NothingConfigured))
            }
            Decision::Nothing => Err(Bind::Missing(Unbound::NothingConfigured)),
            Decision::DirectoryUnchosen => Err(Bind::Missing(Unbound::DirectoryUnchosen {
                directory: directory.clone(),
                config_path: config.path.display().to_string(),
                presets: config.defined(),
                unreadable: config.unreadable.clone(),
            })),
        }
    };
    let (mut route, unbound) = match bound {
        Ok(route) => (route, None),
        Err(Bind::Missing(reason)) => (None, Some(reason)),
        Err(Bind::Refused(why)) => return Err(why),
    };
    if responses && route.as_ref().is_some_and(|route| route.provider == METASK) {
        return Err(METASK_RESPONSES_REFUSED.to_string());
    }
    if let (Some(from), Some(route), Some(protocol)) = (moved_from.get(), route.as_ref(), protocol)
    {
        notices.push(format!(
            "the OpenAI protocol {} moves {} from its {from} route to its OpenAI route: {}",
            protocol.name(),
            route.provider_name,
            route.base_url
        ));
    }
    let stored_effort = route.as_ref().and_then(|r| r.effort.clone());
    if let (Some(route), Some(effort)) = (route.as_mut(), flags.reasoning_effort.clone()) {
        route.effort = Some(effort);
    }
    if let (Some(route), Some(_)) = (route.as_ref(), listed_default.as_ref()) {
        notices.push(listed_default_notice(&route.model));
    }
    if let StoredDefault::LacksCredential(label) = &stored_default {
        notices.push(super::skipped_default_notice(label, route.as_ref()));
    }
    if unavailable_for_named_model.is_none()
        && let StoredDefault::Unavailable { pin, why } = &stored_default
    {
        notices.push(super::unavailable_default_notice(
            pin,
            why,
            &config.path.display().to_string(),
            route.as_ref(),
        ));
    }
    let endpoint_override = base_url.and_then(|url| {
        let provider = match &route {
            Some(route) => route.provider.clone(),
            None => providers.find(named_provider.as_deref()?)?.id.clone(),
        };
        Some((provider, url))
    });
    let env_path = dotenv::path_in(&input.state_root);
    let reminder = ReminderContext {
        template: input.state_root.join(dotenv::EXAMPLE_FILE_NAME).exists(),
        env_path: Some(env_path.display().to_string()),
        environment_keys: environment_keys(&providers, env),
        unchosen_local,
    };
    let preset = route.as_ref().and(preset_line);
    let session_gateway = credentials
        .metask_session()
        .and_then(|session| session.gateway);
    let start_model_source = route
        .as_ref()
        .filter(|r| {
            r.provider == METASK
                && r.origin == Origin::MetaskSignIn
                && endpoint_override.is_none()
                && session_gateway.as_deref().is_some_and(|gw| {
                    let expected = gateway_origin(gw);
                    !expected.is_empty() && gateway_origin(&r.base_url) == expected
                })
        })
        .and_then(|r| {
            if decision == Decision::StoredDefault && model.is_some() {
                Some(StartModelSource::Explicit {
                    model: r.model.clone(),
                })
            } else if decision == Decision::StoredDefault {
                Some(StartModelSource::StoredGlobal {
                    model: r.model.clone(),
                    effort: stored_effort.clone(),
                    offer_id: config.stored_offer_id.clone(),
                })
            } else if matches!(
                decision,
                Decision::Preset | Decision::DirectoryPreset | Decision::LocalPreset
            ) || model.is_some()
                || flags.offer.is_some()
            {
                Some(StartModelSource::Explicit {
                    model: r.model.clone(),
                })
            } else if matches!(decision, Decision::MetaskSession | Decision::Named)
                && listed_default.is_none()
                && auth.selected_model.as_deref() == Some(r.model.as_str())
            {
                Some(StartModelSource::StoredAuth {
                    model: r.model.clone(),
                    effort: stored_effort.clone(),
                    auth_path: credentials.auth_file_path(),
                })
            } else {
                None
            }
        });
    Ok(Chosen {
        route,
        decision,
        unbound,
        reminder,
        notices,
        warnings,
        credentials,
        file_key_counts,
        metask_key_requested,
        endpoint_override,
        preset,
        start_model_source,
    })
}

pub const METASK_DEFAULT_MODEL: &str = "deepseek-v4-pro";
const METASK_DEFAULT_FAMILY: &str = "deepseek";

pub fn metask_default_model<'a>(listed: impl IntoIterator<Item = &'a str>) -> Option<String> {
    let mut family = None;
    for model in listed {
        if model == METASK_DEFAULT_MODEL {
            return Some(model.to_string());
        }
        if family.is_none()
            && model
                .as_bytes()
                .get(..METASK_DEFAULT_FAMILY.len())
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case(METASK_DEFAULT_FAMILY.as_bytes()))
        {
            family = Some(model.to_string());
        }
    }
    family
}

fn listed_default_notice(model: &str) -> String {
    crate::l10n::start_model_not_chosen(&crate::transcript::tool_card::printable_text(model))
}

const DEFAULT_LOOKUP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(3);

struct DefaultLookup {
    why: String,
    session_offers: Option<String>,
    fetched_session: bool,
    timed_out: bool,
}

fn look_up_stored_default(
    catalog: &mut dyn Catalog,
    credentials: &Credentials,
    metask_key_requested: bool,
) -> DefaultLookup {
    if metask_key_requested || credentials.metask_session().is_none() {
        return DefaultLookup {
            why: crate::l10n::route_default_list_no_local().to_string(),
            session_offers: None,
            fetched_session: false,
            timed_out: false,
        };
    }
    let request = json!({ "provider": METASK, "refresh": true, "metask": { "via": "session" } });
    let listed = match catalog.offers_within(&request.to_string(), DEFAULT_LOOKUP_TIMEOUT) {
        Ok(Some(listed)) => listed,
        Ok(None) => {
            return DefaultLookup {
                why: crate::l10n::route_default_list_timeout().to_string(),
                session_offers: None,
                fetched_session: true,
                timed_out: true,
            };
        }
        Err(why) => {
            return DefaultLookup {
                why: crate::l10n::route_default_list_fetch_failed(&why),
                session_offers: None,
                fetched_session: true,
                timed_out: false,
            };
        }
    };
    let refresh = serde_json::from_str::<Value>(&listed).unwrap_or_default()["refresh"].clone();
    let (why, session_offers) = match refresh["outcome"].as_str() {
        Some("failed") => (
            crate::l10n::route_default_list_fetch_failed(
                &refresh["reason"].as_str().unwrap_or("no answer"),
            ),
            None,
        ),
        Some("not_signed_in") => (crate::l10n::route_default_list_no_local().to_string(), None),
        _ => (
            crate::l10n::route_default_list_missing_it().to_string(),
            Some(listed),
        ),
    };
    DefaultLookup {
        why,
        session_offers,
        fetched_session: true,
        timed_out: false,
    }
}

fn listed_metask_default_from(listed: &str) -> Option<String> {
    let offers = parse_offers(listed);
    metask_default_model(
        offers
            .iter()
            .filter(|offer| offer.provider == METASK)
            .map(|offer| offer.model.as_str()),
    )
}

fn listed_metask_default(catalog: &mut dyn Catalog) -> Option<String> {
    let request = json!({ "provider": METASK, "refresh": true, "metask": { "via": "session" } });
    let listed = catalog.offers(&request.to_string()).ok()?;
    listed_metask_default_from(&listed)
}

impl From<String> for Bind {
    fn from(why: String) -> Self {
        Bind::Refused(why)
    }
}
