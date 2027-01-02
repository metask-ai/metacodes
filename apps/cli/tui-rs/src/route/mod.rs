pub mod auth_store;
pub mod catalog;
pub mod config_store;
pub mod credentials;
pub mod model_family;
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
    DefaultModelIncompatible {
        model: String,
        route: Option<String>,
        pin: Option<String>,
        why: String,
        from_env: bool,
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
const CLEAR_MODEL_ENV_CMD: &str = if cfg!(windows) {
    "Remove-Item Env:METACODES_MODEL"
} else {
    "unset METACODES_MODEL"
};

pub fn reminder(reason: &Unbound, r: &ReminderContext) -> String {
    let mut w = String::new();
    let template = if r.template {
        crate::l10n::route_env_template()
    } else {
        ""
    };
    match reason {
        Unbound::NothingConfigured => w.push_str(crate::l10n::route_nothing()),
        Unbound::MetaskLoginIncomplete => w.push_str(crate::l10n::route_metask_incomplete()),
        Unbound::MetaskModelUnchosen => {
            w.push_str(crate::l10n::route_metask_unchosen());
            w.push_str(crate::l10n::route_choose_model());
            append_other_routes(&mut w, r, template);
            return w;
        }
        Unbound::SignedOut => w.push_str(crate::l10n::route_signed_out()),
        Unbound::MissingCredential {
            display_name,
            variables,
            login_id,
            metask,
        } => {
            if *metask || variables.is_empty() {
                w.push_str(&crate::l10n::route_missing_signin(&display_name));
                if *metask {
                    w.push_str(crate::l10n::route_login_metask_explicit());
                }
            } else {
                w.push_str(&crate::l10n::route_missing_key(&display_name));
                let vars = variables.join(" or ");
                match &r.env_path {
                    Some(path) => {
                        w.push_str(&crate::l10n::route_put_vars_env(&vars, &path, &template))
                    }
                    None => w.push_str(&crate::l10n::route_put_vars_shell(&vars)),
                }
            }
            if let Some(id) = login_id {
                w.push_str(&crate::l10n::route_store_key(&id));
            }
            w.push_str(crate::l10n::route_choose_other());
            w.push_str(&crate::l10n::route_how_to(&GUIDE_URL));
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
                w.push_str(&crate::l10n::route_dir_unreadable(&config_path, &why));
                w.push_str(crate::l10n::route_choose_session());
                w.push_str(&crate::l10n::route_how_to(&GUIDE_URL));
                return w;
            }
            w.push_str(crate::l10n::route_dir_missing());
            w.push_str(crate::l10n::route_choose_session());
            w.push_str(crate::l10n::route_dir_preset_cmd());
            if !presets.is_empty() {
                w.push_str(&crate::l10n::route_dir_presets(&presets.join(", ")));
            }
            w.push('\n');
            if !directory.is_empty() {
                w.push_str(&crate::l10n::route_dir_remember(
                    &Value::String(directory.clone()),
                    &config_path,
                ));
            }
            w.push_str(&crate::l10n::route_how_to(&GUIDE_URL));
            return w;
        }
        Unbound::PresetUnavailable {
            name,
            config_path,
            why,
        } => {
            w.push_str(&crate::l10n::route_preset_unavailable(&name, &why));
            w.push_str(crate::l10n::route_choose_session());
            let cfg = if config_path.is_empty() {
                "config.json"
            } else {
                config_path
            };
            w.push_str(&crate::l10n::route_preset_edit(&cfg));
            w.push_str(&crate::l10n::route_how_to(&GUIDE_URL));
            return w;
        }
        Unbound::DefaultModelIncompatible {
            model,
            route,
            pin,
            why,
            from_env,
        } => {
            if let Some(route) = route {
                if *from_env {
                    w.push_str(&crate::l10n::route_default_model_env_incompatible(
                        model, route, why,
                    ));
                } else {
                    w.push_str(&crate::l10n::route_default_model_incompatible(
                        model, route, why,
                    ));
                }
            } else {
                let pin_label = pin.as_deref().unwrap_or("global_selection");
                if *from_env {
                    w.push_str(&crate::l10n::route_default_model_env_unavailable(
                        model, &pin_label, why,
                    ));
                } else {
                    w.push_str(&crate::l10n::route_default_model_unavailable(
                        model, &pin_label, why,
                    ));
                }
            }
            w.push_str(crate::l10n::route_choose_session());
            if *from_env {
                w.push_str(&crate::l10n::route_default_model_unset_env(
                    &CLEAR_MODEL_ENV_CMD,
                ));
                if route.is_some() {
                    w.push_str(crate::l10n::route_default_model_override_cmd());
                }
            }
            w.push_str(&crate::l10n::route_default_provider_cmd(model));
            w.push_str(&crate::l10n::route_how_to(&GUIDE_URL));
            return w;
        }
    }
    w.push_str(crate::l10n::route_login_metask());
    append_other_routes(&mut w, r, template);
    w
}

fn append_other_routes(w: &mut String, r: &ReminderContext, template: &str) {
    if !r.unchosen_local.is_empty() && r.env_path.is_some() {
        w.push_str(&crate::l10n::route_use_env_key(
            &r.unchosen_local.join(", "),
        ));
    } else if let Some(path) = &r.env_path {
        w.push_str(&crate::l10n::route_edit_env(&path, &template));
    }
    if !r.environment_keys.is_empty() {
        w.push_str(&crate::l10n::route_use_shell_key(
            &r.environment_keys.join(", "),
        ));
    }
    w.push_str(&crate::l10n::route_how_to(&GUIDE_URL));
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

pub fn reason_summary(reason: &Unbound) -> String {
    match reason {
        Unbound::NothingConfigured => crate::l10n::route_nothing_short().to_string(),
        Unbound::MetaskLoginIncomplete => crate::l10n::route_metask_incomplete_short().to_string(),
        Unbound::MetaskModelUnchosen => crate::l10n::route_metask_unchosen_short().to_string(),
        Unbound::SignedOut => crate::l10n::route_signed_out_short().to_string(),
        Unbound::MissingCredential {
            display_name,
            variables,
            metask,
            ..
        } if *metask || variables.is_empty() => {
            crate::l10n::route_missing_signin_short(&display_name)
        }
        Unbound::MissingCredential { display_name, .. } => {
            crate::l10n::route_missing_key_short(&display_name)
        }
        Unbound::DirectoryUnchosen {
            config_path,
            unreadable: Some(why),
            ..
        } => {
            let cfg = if config_path.is_empty() {
                "config.json"
            } else {
                config_path
            };
            crate::l10n::route_dir_unreadable_short(&cfg, &why)
        }
        Unbound::DirectoryUnchosen { .. } => crate::l10n::route_dir_missing_short().to_string(),
        Unbound::PresetUnavailable { name, why, .. } => {
            crate::l10n::route_preset_unavailable_short(&name, &why)
        }
        Unbound::DefaultModelIncompatible {
            model,
            route,
            pin,
            why,
            from_env,
        } => {
            if let Some(route) = route {
                if *from_env {
                    crate::l10n::route_default_model_env_incompatible_short(model, route, why)
                } else {
                    crate::l10n::route_default_model_incompatible_short(model, route, why)
                }
            } else {
                let pin_label = pin.as_deref().unwrap_or("global_selection");
                if *from_env {
                    crate::l10n::route_default_model_env_unavailable_short(model, &pin_label, why)
                } else {
                    crate::l10n::route_default_model_unavailable_short(model, &pin_label, why)
                }
            }
        }
    }
}

pub fn unavailable_default_notice(
    pin: &str,
    why: &str,
    config_path: &str,
    instead: Option<&Route>,
) -> String {
    let instead = match instead {
        Some(route) => crate::l10n::route_default_instead_route(&route.model_line()),
        None => crate::l10n::route_default_instead_none().to_string(),
    };
    crate::l10n::route_default_unavailable(&pin, &why, &instead, &config_path)
}

pub fn short_reason(reason: &Unbound) -> String {
    reason_summary(reason)
}

#[cfg(test)]
mod tests;
