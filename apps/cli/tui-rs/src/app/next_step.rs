use serde::Deserialize;
use serde::Serialize;

pub const METASK_SITE_URL: &str = "https://www.metask-ai.com";

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Route {
    pub metask: bool,
    pub name: String,
    pub key_variable: Option<String>,
    pub sign_in: Option<String>,
    pub key_grant: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Situation {
    CredentialRejected,
    BalanceExhausted,
    AccountSuspended,
    UsageLimit,
    PlanExcludes,
}

const BALANCE_CODES: &[&str] = &[
    "insufficient_balance",
    "insufficient_quota",
    "key_quota_exhausted",
];

pub fn situation(category: &str, code: Option<&str>) -> Option<Situation> {
    if let Some(code) = code {
        if code == "account_suspended" {
            return Some(Situation::AccountSuspended);
        }
        if BALANCE_CODES.contains(&code) {
            return Some(Situation::BalanceExhausted);
        }
        if code == "usage_limit_reached" {
            return Some(Situation::UsageLimit);
        }
        if code == "usage_not_included" {
            return Some(Situation::PlanExcludes);
        }
    }
    match category {
        "payment_required" => Some(Situation::BalanceExhausted),
        "authentication" | "permission" => Some(Situation::CredentialRejected),
        _ => None,
    }
}

pub fn wait_text(seconds: u64) -> String {
    if seconds < 60 {
        return "in under a minute".to_string();
    }
    let minutes = seconds / 60 + u64::from(!seconds.is_multiple_of(60));
    if minutes < 60 {
        return format!("in about {minutes} min");
    }
    let hours = minutes / 60;
    let rest = minutes % 60;
    if rest == 0 {
        format!("in about {hours} h")
    } else {
        format!("in about {hours} h {rest} min")
    }
}

pub fn route_of(provider: &str, providers_json: &str, status_json: &str) -> Option<Route> {
    if provider.eq_ignore_ascii_case("metask") {
        return Some(Route {
            metask: true,
            ..Route::default()
        });
    }
    let providers: serde_json::Value = serde_json::from_str(providers_json).ok()?;
    let profile = providers["providers"]
        .as_array()?
        .iter()
        .find(|p| p["id"].as_str() == Some(provider))?;
    let env = profile["key"]["env"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    let key_variable = profile["credential_kinds"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(serde_json::Value::as_str)
        .find_map(|kind| {
            env.iter()
                .find(|e| e["kind"].as_str() == Some(kind))
                .and_then(|e| e["name"].as_str())
        })
        .map(str::to_string);
    let status: serde_json::Value = serde_json::from_str(status_json).unwrap_or_default();
    let signed = status["providers"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|p| p["id"].as_str() == Some(provider));
    let key_grant = signed.is_some_and(|p| !p["key_grant"].is_null());
    let interactive = signed.is_some_and(|p| {
        p["methods"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|m| m == "browser" || m == "device_code")
    });
    Some(Route {
        metask: false,
        name: profile["display_name"]
            .as_str()
            .unwrap_or(provider)
            .to_string(),
        sign_in: (key_grant || (key_variable.is_none() && interactive))
            .then(|| provider.to_string()),
        key_variable,
        key_grant,
    })
}

fn route_name(route: &Route) -> &str {
    if route.metask { "Metask" } else { &route.name }
}

fn key_rejected(route: &Route, env_path: &str) -> String {
    let name = &route.name;
    match &route.key_variable {
        None => {
            format!("{name} rejected the API key. Check the key configured for it, then restart.")
        }
        Some(variable) if env_path.is_empty() => {
            format!("{name} rejected the API key. Check {variable} in your shell, then restart.")
        }
        Some(variable) => format!(
            "{name} rejected the API key. Check {variable} in {env_path} or your shell, then restart."
        ),
    }
}

pub fn render(
    category: &str,
    code: Option<&str>,
    route: &Route,
    env_path: &str,
    retry_after_ms: Option<u64>,
) -> Option<String> {
    let which = situation(category, code)?;
    let switch_provider = "/model";
    match which {
        Situation::CredentialRejected => {
            if route.metask {
                return Some(
                    "Your Metask sign-in is no longer valid. Sign in again: /login".to_string(),
                );
            }
            let Some(id) = &route.sign_in else {
                return Some(key_rejected(route, env_path));
            };
            if route.key_grant {
                if category == "permission" {
                    return None;
                }
                return Some(format!(
                    "{} no longer accepts this key. Sign in again: /login {id}",
                    route.name
                ));
            }
            Some(format!(
                "Your {} sign-in is no longer valid. Sign in again: /login {id}",
                route.name
            ))
        }
        Situation::UsageLimit => {
            let name = route_name(route);
            Some(match retry_after_ms {
                None => format!(
                    "{name} reports the plan's usage limit is reached. Wait for it to reset, or switch provider: {switch_provider}"
                ),
                Some(ms) => format!(
                    "{name} reports the plan's usage limit is reached; it resets {}. Wait until then, or switch provider: {switch_provider}",
                    wait_text(ms / 1000)
                ),
            })
        }
        Situation::PlanExcludes => Some(format!(
            "{} reports that the plan does not include it. Switch provider: {switch_provider}",
            route_name(route)
        )),
        Situation::BalanceExhausted => Some(if route.metask {
            format!(
                "Your Metask balance has run out. Top up your Metask account, or switch provider: {switch_provider}"
            )
        } else {
            format!(
                "{0} reports no balance or quota left. Top up with {0}, or switch provider: {switch_provider}",
                route.name
            )
        }),
        Situation::AccountSuspended => Some(if route.metask {
            format!(
                "Your Metask account is suspended. See to it at {METASK_SITE_URL}, or switch provider: {switch_provider}"
            )
        } else {
            format!(
                "{0} reports the account is suspended. See to it with {0}, or switch provider: {switch_provider}",
                route.name
            )
        }),
    }
}
