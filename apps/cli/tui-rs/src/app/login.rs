use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use serde_json::Value;
use serde_json::json;

pub const MAX_PROVIDERS: usize = 12;
pub const MAX_KEY_LEN: usize = crate::route::credentials::KEY_BUFFER_LEN;
pub const MAX_ADDRESS_LEN: usize = 4096;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyPage {
    pub id: String,
    pub label: String,
    pub url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Granted {
    pub id: String,
    pub label: String,
    pub origin: String,
    pub previous: Option<String>,
}

pub fn key_description(key: &Value) -> String {
    if key["described"].as_bool() != Some(true) {
        return String::new();
    }
    let mut out = match key["label"].as_str() {
        Some(label) => format!(" · key {label} on your account"),
        None => " · a new key on your account".to_string(),
    };
    match key["limit_usd"].as_f64() {
        Some(limit) => out.push_str(&format!(" · spending limit ${limit:.2}")),
        None => out.push_str(" · no spending limit"),
    }
    match key["expires_at"].as_str() {
        Some(when) => out.push_str(&format!(" · expires {}", when.get(..10).unwrap_or(when))),
        None => out.push_str(" · never expires"),
    }
    out
}

pub fn after_sign_in(
    label: &str,
    origin: &str,
    key: &Value,
    previous: Option<&str>,
    current: Option<&str>,
) -> Vec<String> {
    let mut lines = Vec::new();
    if key["free_tier"].as_bool() == Some(true) {
        lines.push(format!(
            "Your {label} account has no credits yet: only free models (:free) answer until you add some at {origin}/credits"
        ));
    }
    if let Some(old) = previous
        && current != Some(old)
    {
        lines.push(format!(
            "The key from your previous sign-in may still work on {label}; delete it there if you no longer need it: {old}"
        ));
    }
    lines
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Provider {
    pub id: String,
    pub label: String,
    pub aliases: Vec<String>,
    pub methods: Vec<String>,
    pub key_grant: bool,
    pub grant_origin: Option<String>,
    pub manage_url: Option<String>,
    pub oauth: bool,
    pub unofficial: bool,
    pub note: Option<String>,
    pub default_page: Option<String>,
    pub pages: Vec<KeyPage>,
    pub has_key: bool,
}

impl Provider {
    pub fn offers(&self, method: &str) -> bool {
        self.methods.iter().any(|m| m == method)
    }

    pub fn named(&self, name: &str) -> bool {
        self.id == name || self.aliases.iter().any(|a| a == name)
    }

    pub fn is_metask(&self) -> bool {
        self.id == "metask"
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Method {
    Browser,
    DeviceCode,
    KeyGrant,
    ApiKey,
}

impl Method {
    pub fn text(self) -> &'static str {
        match self {
            Self::ApiKey => "API key",
            Self::KeyGrant | Self::Browser => "browser sign-in",
            Self::DeviceCode => "device code",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Choice {
    pub provider: Provider,
    pub method: Method,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stage {
    Choose,
    How,
    Starting,
    CodeEntry,
    KeyPage,
    KeyEntry,
    SigningIn,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Way {
    Browser,
    OtherDevice,
    PasteKey,
}

pub const HOW_WAYS: [Way; 3] = [Way::Browser, Way::OtherDevice, Way::PasteKey];

pub fn how_label(way: Way) -> &'static str {
    match way {
        Way::Browser => "Sign in with the browser on this computer",
        Way::OtherDevice => "Sign in on another device (SSH, no browser here)",
        Way::PasteKey => "Paste an API key you already have",
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    Interrupted,
    SignedIn(String),
    KeyStored(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    None,
    Redraw,
    Close,
    Begin {
        method: &'static str,
        key_page: Option<String>,
        then_submit: Option<crate::route::credentials::Secret>,
    },
    Submit(String),
    OpenPage(String),
    Cancel,
    CancelAndClose,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoginDialog {
    pub choices: Vec<Choice>,
    pub sel: usize,
    pub top: usize,
    pub stage: Stage,
    pub active: bool,
    pub polling: bool,
    pub accepts_paste: bool,
    pub address: String,
    pub refusal: String,
    pub failure: String,
    pub transcript: String,
    pub verification_uri: String,
    pub outcome: Outcome,
    pub open_browser: bool,
    pub client_id: Option<String>,
    pub key_page: usize,
    pub secret: crate::route::credentials::KeyBuffer,
    pub how_sel: usize,
    pub how_ssh: bool,
    pub start_on_other_device: bool,
    pub pasting: bool,
}

pub fn ssh_session() -> bool {
    ["SSH_CONNECTION", "SSH_TTY"]
        .iter()
        .any(|name| std::env::var_os(name).is_some_and(|v| !v.is_empty()))
}

fn strings(v: &Value) -> Vec<String> {
    v.as_array()
        .map(|a| {
            a.iter()
                .filter_map(|x| x.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default()
}

pub fn parse_providers(status: &Value) -> Vec<Provider> {
    let Some(list) = status["providers"].as_array() else {
        return Vec::new();
    };
    list.iter()
        .map(|p| {
            let setup = &p["key_setup"];
            Provider {
                id: p["id"].as_str().unwrap_or("").to_string(),
                label: p["label"].as_str().unwrap_or("").to_string(),
                aliases: strings(&p["aliases"]),
                methods: strings(&p["methods"]),
                key_grant: !p["key_grant"].is_null(),
                grant_origin: p["key_grant"]["origin"].as_str().map(str::to_string),
                manage_url: p["key"]["manage_url"].as_str().map(str::to_string),
                oauth: p["oauth"].as_bool().unwrap_or(false),
                unofficial: p["oauth_support"].as_str() == Some("unofficial"),
                note: setup["note"].as_str().map(str::to_string),
                default_page: setup["default_page"].as_str().map(str::to_string),
                pages: setup["pages"]
                    .as_array()
                    .map(|pages| {
                        pages
                            .iter()
                            .map(|page| KeyPage {
                                id: page["id"].as_str().unwrap_or("").to_string(),
                                label: page["label"].as_str().unwrap_or("").to_string(),
                                url: page["url"].as_str().map(str::to_string),
                            })
                            .collect()
                    })
                    .unwrap_or_default(),
                has_key: !p["key"].is_null(),
            }
        })
        .collect()
}

pub fn method_for(provider: &Provider, device_code: bool, client_id: bool) -> Option<Method> {
    let own_client = provider.key_grant || provider.is_metask();
    if provider.key_grant && !client_id {
        return Some(Method::KeyGrant);
    }
    if !own_client || !client_id {
        let (method, name) = if device_code {
            (Method::DeviceCode, "device_code")
        } else {
            (Method::Browser, "browser")
        };
        if provider.offers(name) || (client_id && provider.oauth) {
            return Some(method);
        }
    }
    provider.offers("api_key").then_some(Method::ApiKey)
}

pub fn failure_advice(name: &str, provider_id: &str) -> String {
    if name.starts_with("KeyRefused") {
        return "The provider refused this key. Check that it was copied whole and that it is a key for the plan you chose.".to_string();
    }
    if name.starts_with("KeyCheckFailed") {
        return format!(
            "The key could not be checked (network or provider error); nothing was stored. Retry, or store it unchecked with `metacodes login --provider {provider_id} --api-key-stdin --no-check`."
        );
    }
    "Nothing was stored.".to_string()
}

pub fn key_grant_failure_line(failure: &str, label: &str, retry: &str) -> String {
    if failure.starts_with("KeyGrantDeclined") {
        format!("{label} did not create a key: the request was declined. Nothing was stored.")
    } else if failure.starts_with("KeyGrantCodeExpired") {
        format!("That code expired (codes last 10 minutes). Run {retry} again.")
    } else if failure.starts_with("KeyGrantCodeRefused") {
        format!(
            "{label} refused the code. Copy it whole from the page that showed it, or start over with {retry}."
        )
    } else if failure.starts_with("KeyGrantExchangeFailed") {
        format!("{label} answered without a key. Nothing was stored; run {retry} again.")
    } else {
        format!("Could not reach {label} ({failure}). Nothing was stored.")
    }
}

pub fn paste_refusal_text(why: &str) -> String {
    match why {
        "not_an_address" => "That is not an address. Paste the whole address the browser ended on (it starts with http://localhost).",
        "other_page" => "That is not this sign-in's page. Paste the address the browser ended on after you signed in.",
        "other_sign_in" => "That address is from another sign-in. Paste the address from this sign-in's page.",
        "no_code" => "That address carries no code. Paste the address the browser ended on after you signed in.",
        "refused" => "The sign-in was refused on that page. Sign in again in the browser, then paste the new address.",
        other => other,
    }
    .to_string()
}

pub fn mask(count: usize) -> String {
    "\u{2022}".repeat(count.min(24))
}

impl LoginDialog {
    pub fn new(choices: Vec<Choice>, open_browser: bool, client_id: Option<String>) -> Self {
        Self {
            choices,
            sel: 0,
            top: 0,
            stage: Stage::Choose,
            active: false,
            polling: false,
            accepts_paste: false,
            address: String::new(),
            refusal: String::new(),
            failure: String::new(),
            transcript: String::new(),
            verification_uri: String::new(),
            outcome: Outcome::Interrupted,
            open_browser,
            client_id,
            key_page: 0,
            secret: crate::route::credentials::KeyBuffer::new(),
            how_sel: 0,
            how_ssh: false,
            start_on_other_device: false,
            pasting: false,
        }
    }

    pub fn current(&self) -> &Choice {
        &self.choices[self.sel.min(self.choices.len().saturating_sub(1))]
    }

    pub fn listed_len(&self) -> usize {
        self.choices.len().min(MAX_PROVIDERS)
    }

    pub fn scroll_to_sel(&mut self) {
        let window = self.listed_len();
        if self.sel < self.top {
            self.top = self.sel;
        }
        if window > 0 && self.sel >= self.top + window {
            self.top = self.sel + 1 - window;
        }
    }

    pub fn key_pages(&self) -> &[KeyPage] {
        &self.current().provider.pages
    }

    fn pageless(&self) -> bool {
        let pages = self.key_pages();
        pages.len() == 1 && pages[0].url.is_none()
    }

    fn is_key_grant(&self) -> bool {
        self.current().method == Method::KeyGrant
    }

    pub fn keyed(&self) -> bool {
        self.current().method == Method::ApiKey || self.pasting
    }

    pub fn takes_paste(&self) -> bool {
        self.active && self.accepts_paste
    }

    pub fn start_at(&mut self, index: usize) -> Action {
        if index >= self.choices.len() {
            return Action::None;
        }
        self.sel = index;
        self.begin()
    }

    fn back_to_list(&mut self) {
        if self.sel >= self.choices.len() {
            self.sel = 0;
        }
        self.scroll_to_sel();
        self.stage = Stage::Choose;
    }

    fn stop(&mut self) -> Action {
        self.accepts_paste = false;
        self.verification_uri.clear();
        if self.active {
            self.active = false;
            return Action::Cancel;
        }
        Action::Redraw
    }

    fn start(&mut self, method: &'static str, key_page: Option<String>) -> Action {
        self.transcript.clear();
        self.failure.clear();
        self.address.clear();
        self.refusal.clear();
        self.active = true;
        self.stage = Stage::SigningIn;
        Action::Begin {
            method,
            key_page,
            then_submit: None,
        }
    }

    fn begin(&mut self) -> Action {
        match self.current().method {
            Method::Browser => self.start("browser", None),
            Method::DeviceCode => self.start("device_code", None),
            Method::KeyGrant => self.enter_how(),
            Method::ApiKey => {
                let provider = &self.current().provider;
                self.key_page = provider
                    .default_page
                    .as_ref()
                    .and_then(|d| provider.pages.iter().position(|p| &p.id == d))
                    .unwrap_or(0);
                self.secret.clear();
                self.failure.clear();
                self.stage = if self.pageless() {
                    Stage::KeyEntry
                } else {
                    Stage::KeyPage
                };
                Action::Redraw
            }
        }
    }

    fn enter_how(&mut self) -> Action {
        let stop = self.stop();
        self.secret.clear();
        self.failure.clear();
        self.pasting = false;
        if self.start_on_other_device {
            self.start_on_other_device = false;
            return self.choose_how(Way::OtherDevice);
        }
        self.how_sel = usize::from(self.how_ssh);
        self.stage = Stage::How;
        if stop == Action::Cancel {
            return stop;
        }
        Action::Redraw
    }

    fn choose_how(&mut self, way: Way) -> Action {
        match way {
            Way::Browser => self.start("browser", None),
            Way::OtherDevice => {
                self.secret.clear();
                let action = self.start("device_code", None);
                self.stage = Stage::Starting;
                action
            }
            Way::PasteKey => {
                self.pasting = true;
                self.key_page = 0;
                self.secret.clear();
                self.stage = if self.key_pages().len() > 1 {
                    Stage::KeyPage
                } else {
                    Stage::KeyEntry
                };
                Action::Redraw
            }
        }
    }

    fn submit_key(&mut self) -> Action {
        let Some(page) = self.key_pages().get(self.key_page) else {
            return Action::None;
        };
        let page = page.id.clone();
        let key = self.secret.take_secret();
        self.transcript.clear();
        self.failure.clear();
        self.address.clear();
        self.active = true;
        self.stage = Stage::SigningIn;
        Action::Begin {
            method: "api_key",
            key_page: Some(page),
            then_submit: Some(key),
        }
    }

    fn submit_code(&mut self) -> Action {
        if !self.active {
            return Action::None;
        }
        let code = self.secret.as_str().trim_matches([' ', '\t']).to_string();
        self.secret.clear();
        self.verification_uri.clear();
        self.transcript.clear();
        self.stage = Stage::SigningIn;
        Action::Submit(code)
    }

    pub fn set_failure(&mut self, why: &str) {
        self.failure = why.chars().take(96).collect();
        self.stage = Stage::Failed;
    }

    pub fn failed(&mut self, why: &str) {
        self.active = false;
        self.accepts_paste = false;
        self.set_failure(why);
    }

    fn type_secret(&mut self, c: char) -> Action {
        if c <= ' ' || c == '\u{7f}' || self.secret.len() >= MAX_KEY_LEN {
            return Action::None;
        }
        if !self.secret.push(c) {
            return Action::None;
        }
        Action::Redraw
    }

    pub fn paste(&mut self, text: &str) -> Action {
        match self.stage {
            Stage::KeyEntry | Stage::CodeEntry => {
                for c in text.chars() {
                    self.type_secret(c);
                }
                Action::Redraw
            }
            Stage::SigningIn if self.takes_paste() => {
                for c in text.chars() {
                    if c >= ' ' && c != '\u{7f}' && self.address.len() < MAX_ADDRESS_LEN {
                        self.address.push(c);
                    }
                }
                Action::Redraw
            }
            _ => Action::None,
        }
    }

    fn pick(&mut self, code: KeyCode, len: usize, sel: usize) -> Option<usize> {
        if len == 0 {
            return None;
        }
        match code {
            KeyCode::Up => Some(if sel == 0 { len - 1 } else { sel - 1 }),
            KeyCode::Down => Some((sel + 1) % len),
            _ => None,
        }
    }

    pub fn key(&mut self, key: KeyEvent) -> Action {
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        let code = key.code;
        if ctrl && code == KeyCode::Char('c') {
            self.secret.clear();
            let stop = self.stop();
            self.outcome = Outcome::Interrupted;
            return if stop == Action::Cancel {
                Action::CancelAndClose
            } else {
                Action::Close
            };
        }
        let digit = match code {
            KeyCode::Char(c @ '1'..='9') if !ctrl => Some(c as usize - '1' as usize),
            _ => None,
        };
        match self.stage {
            Stage::Choose => match code {
                KeyCode::Esc => Action::Close,
                KeyCode::Up | KeyCode::Down => {
                    if let Some(next) = self.pick(code, self.choices.len(), self.sel) {
                        self.sel = next;
                        self.scroll_to_sel();
                        return Action::Redraw;
                    }
                    Action::None
                }
                KeyCode::Enter => {
                    if self.choices.is_empty() {
                        return Action::Close;
                    }
                    self.begin()
                }
                _ => match digit {
                    Some(i) if i < self.choices.len() => {
                        self.sel = i;
                        self.begin()
                    }
                    _ => Action::None,
                },
            },
            Stage::How => match code {
                KeyCode::Esc => {
                    self.back_to_list();
                    Action::Redraw
                }
                KeyCode::Up | KeyCode::Down => {
                    self.how_sel = self.pick(code, HOW_WAYS.len(), self.how_sel).unwrap();
                    Action::Redraw
                }
                KeyCode::Enter => self.choose_how(HOW_WAYS[self.how_sel]),
                _ => match digit {
                    Some(i) if i < HOW_WAYS.len() => {
                        self.how_sel = i;
                        self.choose_how(HOW_WAYS[i])
                    }
                    _ => Action::None,
                },
            },
            Stage::Starting => match code {
                KeyCode::Esc => {
                    let stop = self.stop();
                    self.stage = Stage::How;
                    stop
                }
                _ => Action::None,
            },
            Stage::CodeEntry => match code {
                KeyCode::Esc => {
                    self.secret.clear();
                    let stop = self.stop();
                    self.stage = Stage::How;
                    stop
                }
                KeyCode::Backspace => {
                    if self.secret.pop() {
                        Action::Redraw
                    } else {
                        Action::None
                    }
                }
                KeyCode::Char('u') if ctrl => {
                    self.secret.clear();
                    Action::Redraw
                }
                KeyCode::Enter => {
                    if self.secret.as_str().trim_matches([' ', '\t']).is_empty() {
                        return Action::None;
                    }
                    self.submit_code()
                }
                KeyCode::Char(c) if !ctrl => self.type_secret(c),
                _ => Action::None,
            },
            Stage::KeyPage => match code {
                KeyCode::Esc => {
                    if self.pasting {
                        self.pasting = false;
                        self.stage = Stage::How;
                    } else {
                        self.back_to_list();
                    }
                    Action::Redraw
                }
                KeyCode::Up | KeyCode::Down => {
                    match self.pick(code, self.key_pages().len(), self.key_page) {
                        Some(next) => {
                            self.key_page = next;
                            Action::Redraw
                        }
                        None => Action::None,
                    }
                }
                KeyCode::Enter => {
                    let Some(page) = self.key_pages().get(self.key_page) else {
                        return Action::None;
                    };
                    let url = page.url.clone().filter(|_| self.open_browser);
                    self.stage = Stage::KeyEntry;
                    url.map_or(Action::Redraw, Action::OpenPage)
                }
                _ => match digit {
                    Some(i) if i < self.key_pages().len() => {
                        self.key_page = i;
                        Action::Redraw
                    }
                    _ => Action::None,
                },
            },
            Stage::KeyEntry => match code {
                KeyCode::Esc => {
                    self.secret.clear();
                    if self.pasting && self.key_pages().len() <= 1 {
                        self.pasting = false;
                        self.stage = Stage::How;
                    } else if self.pageless() {
                        self.back_to_list();
                    } else {
                        self.stage = Stage::KeyPage;
                    }
                    Action::Redraw
                }
                KeyCode::Backspace => {
                    if self.secret.pop() {
                        Action::Redraw
                    } else {
                        Action::None
                    }
                }
                KeyCode::Char('u') if ctrl => {
                    self.secret.clear();
                    Action::Redraw
                }
                KeyCode::Enter => {
                    if self.secret.as_str().trim_matches([' ', '\t']).is_empty() {
                        return Action::None;
                    }
                    self.submit_key()
                }
                KeyCode::Char(c) if !ctrl => self.type_secret(c),
                _ => Action::None,
            },
            Stage::SigningIn => match code {
                KeyCode::Esc => {
                    let stop = self.stop();
                    self.outcome = Outcome::Interrupted;
                    if stop == Action::Cancel {
                        Action::CancelAndClose
                    } else {
                        Action::Close
                    }
                }
                _ if self.takes_paste() => match code {
                    KeyCode::Backspace => {
                        if self.address.pop().is_some() {
                            Action::Redraw
                        } else {
                            Action::None
                        }
                    }
                    KeyCode::Char('u') if ctrl => {
                        self.address.clear();
                        Action::Redraw
                    }
                    KeyCode::Enter => {
                        if self.address.trim_matches([' ', '\t']).is_empty() {
                            return Action::None;
                        }
                        let address = std::mem::take(&mut self.address);
                        self.refusal.clear();
                        Action::Submit(address)
                    }
                    KeyCode::Char(c) if !ctrl => {
                        if self.address.len() >= MAX_ADDRESS_LEN {
                            return Action::None;
                        }
                        self.address.push(c);
                        Action::Redraw
                    }
                    _ => Action::None,
                },
                _ => Action::None,
            },
            Stage::Failed => match code {
                KeyCode::Esc => {
                    self.outcome = Outcome::Interrupted;
                    Action::Close
                }
                KeyCode::Enter => {
                    if self.pasting {
                        self.secret.clear();
                        self.stage = Stage::KeyEntry;
                        Action::Redraw
                    } else if self.is_key_grant() {
                        self.enter_how()
                    } else if self.current().method == Method::ApiKey {
                        self.secret.clear();
                        self.stage = Stage::KeyEntry;
                        Action::Redraw
                    } else {
                        self.begin()
                    }
                }
                _ => Action::None,
            },
        }
    }

    pub fn polled(&mut self, state: &Value) -> Action {
        self.polling = false;
        if !self.active {
            return Action::None;
        }
        let transcript = state["transcript"].as_str().unwrap_or("").to_string();
        let changed = transcript != self.transcript;
        self.transcript = transcript;
        self.accepts_paste = state["accepts_pasted_address"].as_bool().unwrap_or(false);
        let phase = state["state"].as_str().unwrap_or("");
        let label = self.current().provider.label.clone();
        match phase {
            "succeeded" => {
                self.active = false;
                self.outcome = if self.keyed() {
                    Outcome::KeyStored(label)
                } else {
                    Outcome::SignedIn(label)
                };
                return Action::Close;
            }
            "cancelled" => {
                self.active = false;
                self.outcome = Outcome::Interrupted;
                return Action::Close;
            }
            "failed" => {
                let name = state["failure"].as_str().unwrap_or("failed");
                let why = match state["failure_cause"].as_str() {
                    Some(cause) => format!("{name} ({cause})"),
                    None => name.to_string(),
                };
                self.failed(&why);
                return Action::Cancel;
            }
            _ => {}
        }
        if self.stage == Stage::Starting {
            let uri = state["verification_uri"].as_str().unwrap_or("");
            if !uri.is_empty() {
                self.verification_uri = uri.to_string();
                self.stage = Stage::CodeEntry;
                return Action::Redraw;
            }
        }
        let refusal = state["paste_refusal"].as_str().unwrap_or("").to_string();
        let refused = self.takes_paste() && refusal != self.refusal;
        if refused {
            self.refusal = refusal;
        }
        if changed || refused {
            Action::Redraw
        } else {
            Action::None
        }
    }

    pub fn wants_poll(&self) -> bool {
        self.active && !self.polling && matches!(self.stage, Stage::SigningIn | Stage::Starting)
    }

    pub fn begin_request(&self, method: &str, key_page: Option<&str>) -> String {
        let choice = self.current();
        let client_id = match choice.method {
            Method::Browser | Method::DeviceCode => self.client_id.clone(),
            _ => None,
        };
        json!({
            "provider": choice.provider.id,
            "method": method,
            "open_browser": self.open_browser,
            "client_id": client_id,
            "key_page": key_page,
            "paste_prompt": false,
            "check": true,
            "progress": true,
            "list_models": true,
        })
        .to_string()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoginArgs {
    pub provider: Option<String>,
    pub device_code: bool,
    pub open_browser: bool,
    pub client_id: Option<String>,
    pub reauth: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LoginParse {
    Usage,
    Unknown(String),
    Ok(LoginArgs),
}

pub fn parse_args(rest: &str) -> LoginParse {
    let mut args = LoginArgs {
        provider: None,
        device_code: false,
        open_browser: true,
        client_id: None,
        reauth: false,
    };
    let mut parts = rest
        .split(crate::commands::NAME_END)
        .filter(|p| !p.is_empty());
    while let Some(arg) = parts.next() {
        match arg {
            "--device-code" => args.device_code = true,
            "--reauth" => args.reauth = true,
            "--no-browser" => args.open_browser = false,
            "--client-id" => match parts.next() {
                Some(id) => args.client_id = Some(id.to_string()),
                None => return LoginParse::Usage,
            },
            _ if arg.starts_with('-') || args.provider.is_some() => {
                return LoginParse::Unknown(arg.to_string());
            }
            _ => args.provider = Some(arg.to_string()),
        }
    }
    LoginParse::Ok(args)
}

pub const USAGE: &str = "Usage: /login [--no-browser] [--reauth]
       /login <provider> [--device-code] [--no-browser] [--client-id <id>]
With no provider, sign in to Metask in the browser, as `metacodes login`
does, and choose a model and a reasoning level; the session and new
sessions use it. /login metask does the same with a code confirmed on
any device; in an SSH session /login asks which way, the code first
(--no-browser keeps the browser there). Signed in to Metask already,
/login and /login metask say so and keep the sign-in unless you choose
to sign in again (--reauth goes straight there): that ends the current
sign-in at Metask. A browser on another computer
ends on a page that does not load: paste that page's address into the
pane to finish the sign-in here. With another provider, sign in to that provider; the login
is stored where `metacodes login --provider <id>` stores it. A provider
whose site creates the key (OpenRouter) asks which way: the browser here,
or another device (--device-code), whose page shows a code to paste back.
/logout signs out of Metask; /logout <provider> forgets that provider's key.";

pub fn intern(text: String) -> &'static str {
    use std::collections::HashSet;
    use std::sync::Mutex;
    use std::sync::OnceLock;
    static SEEN: OnceLock<Mutex<HashSet<&'static str>>> = OnceLock::new();
    let mut seen = SEEN
        .get_or_init(|| Mutex::new(HashSet::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if let Some(found) = seen.get(text.as_str()) {
        return found;
    }
    let leaked: &'static str = Box::leak(text.into_boxed_str());
    seen.insert(leaked);
    leaked
}

pub const FORGET_PARENT: &str = "/logout";

fn row(name: String, desc: String, arg_of: &'static str) -> crate::composer::complete::SlashCmd {
    crate::composer::complete::SlashCmd {
        name: intern(name),
        desc: crate::composer::complete::Desc::Raw(intern(desc)),
        hint: "",
        args: crate::composer::complete::Args::None,
        hidden: false,
        arg_of,
        needs_preview: 0,
    }
}

pub fn menu_rows(status: &Value) -> Vec<crate::composer::complete::SlashCmd> {
    let providers = parse_providers(status);
    let mut out = Vec::new();
    for site_sign_in in [true, false] {
        for p in providers
            .iter()
            .filter(|p| !p.is_metask() && p.key_grant == site_sign_in)
        {
            let desc = if p.key_grant {
                format!(
                    "Sign in to {}: in the browser, on another device, or with a key",
                    p.label
                )
            } else if p.offers("browser") {
                format!("Sign in to {}", p.label)
            } else if p.offers("api_key") {
                format!("Store a {} API key", p.label)
            } else {
                continue;
            };
            out.push(row(format!("/login {}", p.id), desc, "/login"));
        }
    }
    for p in providers.iter().filter(|p| !p.is_metask() && p.has_key) {
        out.push(row(
            format!("/logout {}", p.id),
            format!("Forget the {} key stored here", p.label),
            FORGET_PARENT,
        ));
    }
    out
}
