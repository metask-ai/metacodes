pub mod catalog;
pub mod config_store;
pub mod credentials;
pub mod openrouter_listing;
pub mod order;
pub mod start;

use serde_json::Value;
use serde_json::json;

pub use credentials::Origin;
pub use credentials::Secret;

pub const PROVIDER_ANTHROPIC: u32 = 1;
pub const PROVIDER_OPENAI: u32 = 2;
pub const PROVIDER_GEMINI: u32 = 3;
pub const PROVIDER_BEDROCK: u32 = 4;
pub const PROTOCOL_DEFAULT: u32 = 0;
pub const OPENAI_PROTOCOL_RESPONSES: u32 = 1;
pub const OPENAI_PROTOCOL_ENV: &str = "METACODES_OPENAI_PROTOCOL";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OpenAiProtocol {
    ChatCompletions,
    Responses,
}

impl OpenAiProtocol {
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "responses" => Some(OpenAiProtocol::Responses),
            "chat" | "chat_completions" => Some(OpenAiProtocol::ChatCompletions),
            _ => None,
        }
    }

    pub fn of_wire(wire: &str) -> Option<Self> {
        match wire {
            "openai_chat" => Some(OpenAiProtocol::ChatCompletions),
            "openai_responses" => Some(OpenAiProtocol::Responses),
            _ => None,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            OpenAiProtocol::ChatCompletions => "chat_completions",
            OpenAiProtocol::Responses => "responses",
        }
    }

    pub fn wire(self) -> &'static str {
        match self {
            OpenAiProtocol::ChatCompletions => "openai_chat",
            OpenAiProtocol::Responses => "openai_responses",
        }
    }

    pub fn from_env(env: &credentials::Env) -> Result<Option<Self>, String> {
        match env.value(OPENAI_PROTOCOL_ENV) {
            None => Ok(None),
            Some(text) => OpenAiProtocol::parse(text)
                .map(Some)
                .ok_or_else(|| format!("invalid {OPENAI_PROTOCOL_ENV} '{text}'")),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Route {
    pub provider: String,
    pub provider_name: String,
    pub channel: String,
    pub offer_id: Option<String>,
    pub protocol: String,
    pub base_url: String,
    pub model: String,
    pub auth_scheme: String,
    pub dialect: Option<Value>,
    pub key: Secret,
    pub origin: Origin,
    pub effort: Option<String>,
}

impl Route {
    pub fn provider_kind_code(&self) -> u32 {
        match self.protocol.as_str() {
            "openai_chat" | "openai_responses" => PROVIDER_OPENAI,
            "gemini_generate_content" => PROVIDER_GEMINI,
            "bedrock_converse" => PROVIDER_BEDROCK,
            _ => PROVIDER_ANTHROPIC,
        }
    }

    pub fn protocol_kind_code(&self) -> u32 {
        if self.protocol == "openai_responses" {
            OPENAI_PROTOCOL_RESPONSES
        } else {
            PROTOCOL_DEFAULT
        }
    }

    pub fn set_route_request(&self) -> Secret {
        let mut request = json!({
            "provider_kind_code": self.provider_kind_code(),
            "protocol_kind_code": self.protocol_kind_code(),
            "base_url": self.base_url,
            "api_key": self.key.expose(),
            "model": self.model,
            "auth_scheme": self.auth_scheme,
        });
        if let Some(dialect) = &self.dialect {
            request["dialect"] = dialect.clone();
        }
        let text = Secret::new(request.to_string());
        if let Some(Value::String(key)) = request.get_mut("api_key") {
            drop(Secret::new(std::mem::take(key)));
        }
        text
    }

    pub fn label(&self) -> String {
        format!("{} · {}", self.provider_name, self.model)
    }

    pub fn model_line(&self) -> String {
        format!("{} · {}", self.model, self.origin.label())
    }

    pub fn summary(&self) -> RouteSummary {
        RouteSummary {
            provider: self.provider.clone(),
            provider_name: self.provider_name.clone(),
            channel: self.channel.clone(),
            offer_id: self.offer_id.clone(),
            model: self.model.clone(),
            endpoint: self.base_url.clone(),
            origin: self.origin,
            effort: self.effort.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RouteSummary {
    pub provider: String,
    pub provider_name: String,
    pub channel: String,
    pub offer_id: Option<String>,
    pub model: String,
    pub endpoint: String,
    pub origin: Origin,
    pub effort: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unbound {
    NothingConfigured,
    MetaskLoginIncomplete,
    MetaskModelUnchosen,
    MissingCredential {
        display_name: String,
        variables: Vec<String>,
        login_id: Option<String>,
        metask: bool,
    },
    SignedOut,
    DirectoryUnchosen {
        directory: String,
        config_path: String,
        presets: Vec<String>,
        unreadable: Option<String>,
    },
    PresetUnavailable {
        name: String,
        config_path: String,
        why: String,
    },
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ReminderContext {
    pub env_path: Option<String>,
    pub template: bool,
    pub environment_keys: Vec<String>,
    pub unchosen_local: Vec<String>,
}

pub const GUIDE_URL: &str = credentials::dotenv::GUIDE_URL;

pub fn reminder(reason: &Unbound, r: &ReminderContext) -> String {
    let mut w = String::new();
    let template = if r.template {
        " (template: .env.example)"
    } else {
        ""
    };
    match reason {
        Unbound::NothingConfigured => w.push_str("No model is set up.\n"),
        Unbound::MetaskLoginIncomplete => w.push_str(
            "No model is set up: the Metask sign-in has no API key and model chosen yet.\n",
        ),
        Unbound::MetaskModelUnchosen => {
            w.push_str(
                "No model is set up: the Metask sign-in has no model chosen yet; /model chooses one.\n",
            );
            w.push_str("  Choose a model:               /model\n");
            append_other_routes(&mut w, r, template);
            return w;
        }
        Unbound::SignedOut => w.push_str("No model is set up: you signed out of Metask.\n"),
        Unbound::MissingCredential {
            display_name,
            variables,
            login_id,
            metask,
        } => {
            if *metask || variables.is_empty() {
                w.push_str(&format!(
                    "No model is set up: {display_name} has no sign-in.\n"
                ));
                if *metask {
                    w.push_str("  Sign in to Metask:            /login metask\n");
                }
            } else {
                w.push_str(&format!("No model is set up: {display_name} has no key.\n"));
                w.push_str(&format!("  Put {}", variables.join(" or ")));
                match &r.env_path {
                    Some(path) => w.push_str(&format!(
                        " in your shell, or in {path}{template}, then restart\n"
                    )),
                    None => w.push_str(" in your shell, then restart\n"),
                }
            }
            if let Some(id) = login_id {
                w.push_str(&format!("  Or store a key for it:        /login {id}\n"));
            }
            w.push_str("  Or choose another model:      /model\n");
            w.push_str(&format!("  How to: {GUIDE_URL}\n"));
            return w;
        }
        Unbound::DirectoryUnchosen {
            directory,
            config_path,
            presets,
            unreadable,
        } => {
            let config_path = if config_path.is_empty() {
                "config.json"
            } else {
                config_path
            };
            if let Some(why) = unreadable {
                w.push_str(&format!("No model is chosen for this directory: {config_path} cannot be read ({why}), so no preset can be looked up, and global_default is off.\n"));
                w.push_str("  Choose one for this session:  /model\n");
                w.push_str(&format!("  How to: {GUIDE_URL}\n"));
                return w;
            }
            w.push_str("No model is chosen for this directory: it remembers no preset, and global_default is off.\n");
            w.push_str("  Choose one for this session:  /model\n");
            w.push_str("  Or start with a preset:       metacodes --preset <name>");
            if !presets.is_empty() {
                w.push_str(&format!(" (presets: {})", presets.join(", ")));
            }
            w.push('\n');
            if !directory.is_empty() {
                w.push_str(&format!(
                    "  Or remember one here:         {}: \"<name>\" under directory_presets in {config_path}\n",
                    Value::String(directory.clone())
                ));
            }
            w.push_str(&format!("  How to: {GUIDE_URL}\n"));
            return w;
        }
        Unbound::PresetUnavailable {
            name,
            config_path,
            why,
        } => {
            w.push_str(&format!(
                "No model is set up: the preset {name} cannot be used ({why}).\n"
            ));
            w.push_str("  Choose one for this session:  /model\n");
            w.push_str(&format!(
                "  Or edit the preset in {}, then restart\n",
                if config_path.is_empty() {
                    "config.json"
                } else {
                    config_path
                }
            ));
            w.push_str(&format!("  How to: {GUIDE_URL}\n"));
            return w;
        }
    }
    w.push_str("  Sign in to Metask:            /login\n");
    append_other_routes(&mut w, r, template);
    w
}

fn append_other_routes(w: &mut String, r: &ReminderContext, template: &str) {
    if !r.unchosen_local.is_empty() && r.env_path.is_some() {
        w.push_str(&format!(
            "  Or use a key in .env:         /model ({})\n",
            r.unchosen_local.join(", ")
        ));
    } else if let Some(path) = &r.env_path {
        w.push_str(&format!(
            "  Or use your own provider key: edit {path}{template}, then restart\n"
        ));
    }
    if !r.environment_keys.is_empty() {
        w.push_str(&format!(
            "  Or use a key in your shell:   /model ({})\n",
            r.environment_keys.join(", ")
        ));
    }
    w.push_str(&format!("  How to: {GUIDE_URL}\n"));
}

pub fn unchosen_local_notice(names: &[String]) -> String {
    let mut out = String::from(".env has keys for ");
    for (index, name) in names.iter().enumerate() {
        if index > 0 {
            out.push_str(if index + 1 == names.len() {
                " and "
            } else {
                ", "
            });
        }
        out.push_str(name);
    }
    out.push_str(". Choose one with /model; press Tab there for \"from now on\" to keep it.");
    out
}

pub fn skipped_default_notice(label: &str, instead: Option<&Route>) -> String {
    match instead {
        None => format!(
            "The default model, {label}, has no key or sign-in, and nothing else is set up."
        ),
        Some(route) => format!(
            "The default model, {label}, has no key or sign-in; this session uses {}.",
            route.model_line()
        ),
    }
}

pub fn unavailable_default_notice(
    pin: &str,
    why: &str,
    config_path: &str,
    instead: Option<&Route>,
) -> String {
    let instead = match instead {
        Some(route) => format!("this session uses {}", route.model_line()),
        None => "nothing else is set up".to_string(),
    };
    format!(
        "The default model stored with /model ({pin}) is unavailable for now: {why}; {instead}. It stays the default in {config_path} and is used again once a model list has it; /model chooses another."
    )
}

pub fn short_reason(reason: &Unbound) -> String {
    let text = reminder(reason, &ReminderContext::default());
    let first = text.lines().next().unwrap_or_default();
    first
        .strip_prefix("No model is set up: ")
        .unwrap_or(first)
        .trim_end_matches('.')
        .to_string()
}

#[cfg(test)]
mod tests;
