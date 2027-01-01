pub mod dotenv;

use std::collections::BTreeMap;
use std::path::Path;
use std::path::PathBuf;

use serde_json::Value;

pub const METASK_API_KEY_ENV: &str = "METASK_API_KEY";
pub const AUTH_FILE_ENV: &str = "METACODES_AUTH_FILE";
pub const AUTH_PRECEDENCE_ENV: &str = "METACODES_AUTH_PRECEDENCE";
pub const REFRESH_MARGIN_SECONDS: i64 = 120;
pub const MAX_CREDENTIAL_FILE_BYTES: u64 = 256 * 1024;
const METASK_PROVIDER: &str = "metask";

#[derive(Clone, PartialEq, Eq, Default)]
pub struct Secret(String);

impl Secret {
    pub fn new(value: impl Into<String>) -> Self {
        Secret(value.into())
    }

    pub fn expose(&self) -> &str {
        &self.0
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn trimmed(&self) -> Secret {
        Secret::new(self.0.trim_matches([' ', '\t', '\r', '\n']))
    }
}

impl std::fmt::Debug for Secret {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Secret(<redacted>)")
    }
}

impl Drop for Secret {
    fn drop(&mut self) {
        wipe_bytes(unsafe { self.0.as_bytes_mut() });
    }
}

pub fn wipe_bytes(bytes: &mut [u8]) {
    for byte in bytes.iter_mut() {
        unsafe { std::ptr::write_volatile(byte, 0) };
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
}

pub const KEY_BUFFER_LEN: usize = 512;

pub struct KeyBuffer {
    bytes: Box<[u8; KEY_BUFFER_LEN]>,
    len: usize,
}

impl KeyBuffer {
    pub fn new() -> Self {
        KeyBuffer {
            bytes: Box::new([0; KEY_BUFFER_LEN]),
            len: 0,
        }
    }

    pub fn push(&mut self, c: char) -> bool {
        let width = c.len_utf8();
        if self.len + width > KEY_BUFFER_LEN {
            return false;
        }
        c.encode_utf8(&mut self.bytes[self.len..self.len + width]);
        self.len += width;
        true
    }

    pub fn pop(&mut self) -> bool {
        let Some(last) = self.as_str().chars().next_back() else {
            return false;
        };
        let start = self.len - last.len_utf8();
        wipe_bytes(&mut self.bytes[start..self.len]);
        self.len = start;
        true
    }

    pub fn clear(&mut self) {
        wipe_bytes(&mut self.bytes[..self.len]);
        self.len = 0;
    }

    pub fn as_str(&self) -> &str {
        std::str::from_utf8(&self.bytes[..self.len]).unwrap_or_default()
    }

    pub fn len(&self) -> usize {
        self.len
    }

    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    pub fn take_secret(&mut self) -> Secret {
        let mut kept = String::with_capacity(self.len);
        kept.push_str(self.as_str());
        self.clear();
        Secret(kept)
    }

    pub fn raw(&self) -> &[u8] {
        &self.bytes[..]
    }
}

impl Default for KeyBuffer {
    fn default() -> Self {
        KeyBuffer::new()
    }
}

impl Clone for KeyBuffer {
    fn clone(&self) -> Self {
        let mut copy = KeyBuffer::new();
        copy.bytes[..self.len].copy_from_slice(&self.bytes[..self.len]);
        copy.len = self.len;
        copy
    }
}

impl PartialEq for KeyBuffer {
    fn eq(&self, other: &Self) -> bool {
        self.as_str() == other.as_str()
    }
}

impl Eq for KeyBuffer {}

impl std::fmt::Debug for KeyBuffer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("KeyBuffer(<redacted>)")
    }
}

impl Drop for KeyBuffer {
    fn drop(&mut self) {
        wipe_bytes(&mut self.bytes[..]);
    }
}

#[derive(Clone)]
pub struct Env {
    vars: BTreeMap<String, Secret>,
    fold_keys: bool,
}

impl Default for Env {
    fn default() -> Self {
        Env::from_pairs(std::iter::empty::<(String, String)>())
    }
}

impl std::fmt::Debug for Env {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_list().entries(self.vars.keys()).finish()
    }
}

impl Env {
    pub fn process() -> Self {
        Env::from_pairs(
            std::env::vars_os()
                .filter_map(|(k, v)| Some((k.into_string().ok()?, v.into_string().ok()?))),
        )
    }

    pub fn from_pairs<I, K, V>(pairs: I) -> Self
    where
        I: IntoIterator<Item = (K, V)>,
        K: Into<String>,
        V: Into<String>,
    {
        Env::from_pairs_in(pairs, cfg!(windows))
    }

    fn from_pairs_in<I, K, V>(pairs: I, fold_keys: bool) -> Self
    where
        I: IntoIterator<Item = (K, V)>,
        K: Into<String>,
        V: Into<String>,
    {
        let mut env = Env {
            vars: BTreeMap::new(),
            fold_keys,
        };
        for (k, v) in pairs {
            env.vars.insert(env.key(&k.into()), Secret::new(v));
        }
        env
    }

    fn key(&self, name: &str) -> String {
        if self.fold_keys {
            name.to_ascii_uppercase()
        } else {
            name.to_string()
        }
    }

    pub fn without(mut self, name: &str) -> Self {
        self.vars.remove(&self.key(name));
        self
    }

    pub fn is_set(&self, name: &str) -> bool {
        self.vars.contains_key(&self.key(name))
    }

    pub fn value(&self, name: &str) -> Option<&str> {
        self.vars.get(&self.key(name)).map(Secret::expose)
    }

    pub fn non_empty(&self, name: &str) -> Option<&str> {
        self.vars
            .get(&self.key(name))
            .map(Secret::expose)
            .filter(|v| !v.is_empty())
    }
}

#[cfg(test)]
mod tests {
    use super::Env;

    #[test]
    fn a_mixed_case_windows_key_is_found_by_its_upper_case_name() {
        let env = Env::from_pairs_in([("metask_api_key", "sk-test")], true);
        assert_eq!(env.non_empty("METASK_API_KEY"), Some("sk-test"));
        assert!(env.is_set("Metask_Api_Key"));
        assert!(
            env.clone()
                .without("metask_API_key")
                .non_empty("METASK_API_KEY")
                .is_none()
        );
    }

    #[test]
    fn posix_keys_stay_case_sensitive() {
        let env = Env::from_pairs_in([("metask_api_key", "sk-test")], false);
        assert_eq!(env.non_empty("metask_api_key"), Some("sk-test"));
        assert_eq!(env.non_empty("METASK_API_KEY"), None);
    }

    #[cfg(windows)]
    #[test]
    fn the_process_environment_is_folded_on_windows() {
        unsafe {
            std::env::set_var("metacodes_fold_probe", "1");
        }
        assert!(Env::process().is_set("METACODES_FOLD_PROBE"));
    }

    #[test]
    fn whitespace_only_metask_api_key_is_treated_as_unset() {
        use std::path::PathBuf;

        use super::Credentials;
        use super::Secret;
        use super::dotenv;

        let env = Env::from_pairs([("METASK_API_KEY", "   \t \n ")]);
        let mut local = dotenv::Loaded::default();
        local.accepted.push(dotenv::Assignment {
            name: "METASK_API_KEY".to_string(),
            value: Secret::new("  \t "),
            line: 1,
        });
        let creds = Credentials::new(PathBuf::from("test-state"), env, local, None);
        assert!(!creds.local_metask_key_counts(None));
        assert_eq!(creds.metask_env_key(true), None);
        assert!(creds.metask_key(true).is_none());
        assert!(!creds.metask_key_requested(true));
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Origin {
    Metask,
    MetaskSignIn,
    LocalConfig,
    Environment,
    SavedKey,
    SignIn,
    Flag,
}

impl Origin {
    pub fn label(self) -> &'static str {
        match self {
            Origin::Metask | Origin::MetaskSignIn => "Metask",
            Origin::LocalConfig => "from .env",
            Origin::Environment => "from shell",
            Origin::SavedKey => "saved key",
            Origin::SignIn => "signed in",
            Origin::Flag => "--api-key",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Found {
    pub key: Secret,
    pub origin: Origin,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AuthFileState {
    Absent,
    Stored,
    Unreadable,
}

#[derive(Debug, Clone)]
pub struct AuthFile {
    pub state: AuthFileState,
    pub api_key: Option<Secret>,
    pub oauth_access: Option<Secret>,
    pub selected_model: Option<String>,
    pub reasoning_effort: Option<String>,
}

impl AuthFile {
    fn absent(state: AuthFileState) -> Self {
        AuthFile {
            state,
            api_key: None,
            oauth_access: None,
            selected_model: None,
            reasoning_effort: None,
        }
    }

    pub fn signs_in(&self) -> bool {
        match self.state {
            AuthFileState::Absent => false,
            AuthFileState::Unreadable => true,
            AuthFileState::Stored => self.api_key.is_some() || self.oauth_access.is_some(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct OAuthLogin {
    pub access: Secret,
    pub expires_at: Option<i64>,
    pub gateway: Option<String>,
}

impl OAuthLogin {
    pub fn fresh(&self, now: i64) -> bool {
        self.expires_at
            .is_none_or(|at| now + REFRESH_MARGIN_SECONDS < at)
    }
}

pub struct Credentials {
    state_root: PathBuf,
    env: Env,
    local: dotenv::Loaded,
    flag_key: Option<Secret>,
    flag_owner: Option<String>,
    precedence: Option<AuthPrecedence>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AuthPrecedence {
    ApiKeyFirst,
    OAuthFirst,
}

impl AuthPrecedence {
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "api-key-first" | "api_key_first" => Some(AuthPrecedence::ApiKeyFirst),
            "oauth-first" | "oauth_first" => Some(AuthPrecedence::OAuthFirst),
            _ => None,
        }
    }
}

impl std::fmt::Debug for Credentials {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Credentials")
            .field("state_root", &self.state_root)
            .finish_non_exhaustive()
    }
}

pub fn valid_provider_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_')
        && !id.starts_with('-')
}

fn read_json(path: &Path) -> Result<Option<Value>, ()> {
    let meta = match std::fs::metadata(path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(()),
    };
    if !meta.is_file() || meta.len() > MAX_CREDENTIAL_FILE_BYTES {
        return Err(());
    }
    let text = Secret::new(std::fs::read_to_string(path).map_err(|_| ())?);
    serde_json::from_str(text.expose())
        .map(Some)
        .map_err(|_| ())
}

fn take_string(value: &mut Value, key: &str) -> Option<Secret> {
    match value.get_mut(key)?.take() {
        Value::String(s) if !s.is_empty() => Some(Secret::new(s)),
        Value::String(s) => {
            drop(Secret::new(s));
            None
        }
        _ => None,
    }
}

fn wipe(value: &mut Value) {
    match value {
        Value::String(s) => drop(Secret::new(std::mem::take(s))),
        Value::Array(items) => items.iter_mut().for_each(wipe),
        Value::Object(map) => map.values_mut().for_each(wipe),
        _ => {}
    }
}

impl Credentials {
    pub fn new(
        state_root: PathBuf,
        env: Env,
        local: dotenv::Loaded,
        flag_key: Option<Secret>,
    ) -> Self {
        Credentials {
            state_root,
            env,
            local,
            flag_key: flag_key.filter(|k| !k.is_empty()),
            flag_owner: Some(METASK_PROVIDER.to_string()),
            precedence: None,
        }
    }

    pub fn prefer(&mut self, precedence: Option<AuthPrecedence>) {
        self.precedence = precedence;
    }

    pub fn own_flag_key(&mut self, provider: Option<String>) {
        self.flag_owner = provider;
    }

    fn flag_key_for(&self, provider: &str) -> Option<&Secret> {
        let owner = self.flag_owner.as_deref()?;
        self.flag_key
            .as_ref()
            .filter(|_| owner.eq_ignore_ascii_case(provider))
    }

    pub fn load(
        state_root: PathBuf,
        env: Env,
        allowlist: &dotenv::Allowlist,
        flag_key: Option<Secret>,
    ) -> Self {
        let local = dotenv::load(Some(&state_root), allowlist);
        Credentials::new(state_root, env, local, flag_key)
    }

    pub fn state_root(&self) -> &Path {
        &self.state_root
    }

    pub fn env(&self) -> &Env {
        &self.env
    }

    pub fn local(&self) -> &dotenv::Loaded {
        &self.local
    }

    pub fn flag_key_given(&self) -> bool {
        self.flag_key.is_some()
    }

    pub fn api_key_first(&self) -> bool {
        let precedence = self.precedence.or_else(|| {
            self.env
                .non_empty(AUTH_PRECEDENCE_ENV)
                .and_then(AuthPrecedence::parse)
        });
        precedence != Some(AuthPrecedence::OAuthFirst)
    }

    pub fn setting(&self, name: &str) -> Option<String> {
        self.env
            .non_empty(name)
            .or_else(|| self.local.get(name))
            .map(str::to_string)
    }

    fn variable(&self, name: &str) -> Option<Found> {
        if let Some(value) = self.env.non_empty(name) {
            return Some(Found {
                key: Secret::new(value),
                origin: Origin::Environment,
            });
        }
        self.local.get(name).map(|value| Found {
            key: Secret::new(value),
            origin: Origin::LocalConfig,
        })
    }

    pub fn stored_key(&self, provider: &str) -> Option<Secret> {
        if !valid_provider_id(provider) {
            return None;
        }
        let path = self
            .state_root
            .join("keys")
            .join(format!("{provider}.json"));
        let mut value = read_json(&path).ok().flatten()?;
        let key = take_string(&mut value, "key").map(|k| k.trimmed());
        wipe(&mut value);
        key.filter(|k| !k.is_empty())
    }

    pub fn oauth_login(&self, provider: &str) -> Option<OAuthLogin> {
        if !valid_provider_id(provider) {
            return None;
        }
        let path = self
            .state_root
            .join("oauth")
            .join(format!("{provider}.json"));
        let mut value = read_json(&path).ok().flatten()?;
        let access = take_string(&mut value, "access_token");
        let refresh = take_string(&mut value, "refresh_token");
        let expires_at = value.get("expires_at").and_then(Value::as_i64);
        let gateway = value
            .get("gateway_url")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        wipe(&mut value);
        drop(refresh);
        Some(OAuthLogin {
            access: access?,
            expires_at,
            gateway,
        })
    }

    pub fn auth_file_path(&self) -> PathBuf {
        match self.env.non_empty(AUTH_FILE_ENV) {
            Some(path) => PathBuf::from(path),
            None => self.state_root.join("auth.json"),
        }
    }

    pub fn auth_file(&self) -> AuthFile {
        let mut value = match read_json(&self.auth_file_path()) {
            Ok(None) => return AuthFile::absent(AuthFileState::Absent),
            Err(()) => return AuthFile::absent(AuthFileState::Unreadable),
            Ok(Some(value)) => value,
        };
        if !value.is_object() {
            wipe(&mut value);
            return AuthFile::absent(AuthFileState::Unreadable);
        }
        let api_key = take_string(&mut value, "api_key");
        let oauth_access = value
            .get_mut("oauth")
            .and_then(|o| take_string(o, "access_token"));
        let text = |v: &Value, key: &str| {
            v.get(key)
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        };
        let selected_model = text(&value, "selected_model");
        let reasoning_effort = text(&value, "reasoning_effort");
        wipe(&mut value);
        AuthFile {
            state: AuthFileState::Stored,
            api_key,
            oauth_access,
            selected_model,
            reasoning_effort,
        }
    }

    pub fn metask_session(&self) -> Option<OAuthLogin> {
        self.oauth_login("metask")
    }

    fn trimmed_non_empty(value: &str) -> Option<Secret> {
        let trimmed = value.trim();
        (!trimmed.is_empty()).then(|| Secret::new(trimmed))
    }

    fn local_metask_key(&self) -> Option<Secret> {
        self.local
            .get(METASK_API_KEY_ENV)
            .and_then(Self::trimmed_non_empty)
    }

    pub fn local_metask_key_counts(&self, local_preset_on_metask: Option<bool>) -> bool {
        if self.local_metask_key().is_none() {
            return false;
        }
        if let Some(on_metask) = local_preset_on_metask {
            return on_metask;
        }
        match self.local.get(dotenv::PROVIDER_VARIABLE) {
            None => true,
            Some(named) => named == "metask" || named == "anthropic",
        }
    }

    pub fn metask_env_key(&self, file_key_counts: bool) -> Option<Secret> {
        if let Some(key) = self
            .env
            .non_empty(METASK_API_KEY_ENV)
            .and_then(Self::trimmed_non_empty)
        {
            return Some(key);
        }
        if file_key_counts {
            return self.local_metask_key();
        }
        None
    }

    pub fn metask_key(&self, file_key_counts: bool) -> Option<Found> {
        if let Some(key) = self.flag_key_for(METASK_PROVIDER) {
            return Some(Found {
                key: key.clone(),
                origin: Origin::Flag,
            });
        }
        if !self.api_key_first()
            && let Some(key) = self.auth_file().oauth_access
        {
            return Some(Found {
                key,
                origin: Origin::Metask,
            });
        }
        if let Some(key) = self.metask_env_key(file_key_counts) {
            return Some(Found {
                key,
                origin: Origin::Metask,
            });
        }
        let auth = self.auth_file();
        auth.api_key
            .map(|k| k.trimmed())
            .filter(|k| !k.is_empty())
            .or(auth.oauth_access)
            .map(|key| Found {
                key,
                origin: Origin::Metask,
            })
    }

    pub fn metask_key_requested(&self, file_key_counts: bool) -> bool {
        self.flag_key_for(METASK_PROVIDER).is_some()
            || (self.api_key_first() && self.metask_env_key(file_key_counts).is_some())
    }

    pub fn provider_key(&self, provider: &str, env_names: &[String], now: i64) -> Option<Found> {
        if let Some(key) = self.flag_key_for(provider) {
            return Some(Found {
                key: key.clone(),
                origin: Origin::Flag,
            });
        }
        if let Some(login) = self.oauth_login(provider).filter(|l| l.fresh(now)) {
            return Some(Found {
                key: login.access,
                origin: Origin::SignIn,
            });
        }
        if let Some(found) = env_names.iter().find_map(|name| self.variable(name)) {
            return Some(found);
        }
        self.stored_key(provider).map(|key| Found {
            key,
            origin: Origin::SavedKey,
        })
    }

    pub fn provider_signed_in(&self, provider: &str) -> bool {
        self.oauth_login(provider).is_some()
    }
}
