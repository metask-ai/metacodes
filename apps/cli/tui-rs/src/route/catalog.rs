use serde_json::Value;
use serde_json::json;

use super::OpenAiProtocol;
use super::Route;
use super::credentials::Found;
use super::credentials::dotenv::AllowKey;
use super::credentials::dotenv::Allowlist;

pub trait Catalog {
    fn providers(&mut self) -> Result<String, String>;
    fn offers(&mut self, request: &str) -> Result<String, String>;
    fn offers_within(
        &mut self,
        request: &str,
        _timeout: std::time::Duration,
    ) -> Result<Option<String>, String> {
        self.offers(request).map(Some)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ChannelEntry {
    pub id: String,
    pub base_url: String,
    pub routes: Vec<(String, Option<String>)>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProviderEntry {
    pub id: String,
    pub display_name: String,
    pub aliases: Vec<String>,
    pub auth_scheme: String,
    pub channels: Vec<ChannelEntry>,
    pub models: Vec<(String, Option<String>)>,
    pub key_env: Vec<String>,
    pub sign_in: bool,
}

impl ProviderEntry {
    pub fn named(&self, name: &str) -> bool {
        self.id.eq_ignore_ascii_case(name)
            || self.aliases.iter().any(|a| a.eq_ignore_ascii_case(name))
    }

    pub fn default_channel(&self) -> Option<&str> {
        self.channels.first().map(|c| c.id.as_str())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StoredDefault {
    Resolved {
        provider: String,
        channel: Option<String>,
        model: String,
        effort: Option<String>,
    },
    Unresolved,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Providers {
    pub list: Vec<ProviderEntry>,
    pub default: Option<StoredDefault>,
    pub config_warning: Option<String>,
}

fn text(v: &Value, key: &str) -> Option<String> {
    v.get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn auth_scheme(v: &Value) -> String {
    let scheme = v.get("scheme").and_then(Value::as_str).unwrap_or("bearer");
    match scheme {
        "header" => match (text(v, "header"), text(v, "prefix")) {
            (Some(header), Some(prefix)) => format!("header:{header}:{prefix}"),
            (Some(header), None) => format!("header:{header}"),
            (None, _) => "bearer".to_string(),
        },
        "signed" => match text(v, "adapter") {
            Some(adapter) => format!("signed:{adapter}"),
            None => "bearer".to_string(),
        },
        _ => "bearer".to_string(),
    }
}

impl Providers {
    pub fn well_formed(json: &str) -> bool {
        serde_json::from_str::<Value>(json).is_ok_and(|v| v["providers"].is_array())
    }

    pub fn parse(json: &str) -> Self {
        let v: Value = serde_json::from_str(json).unwrap_or(Value::Null);
        let list = v["providers"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|p| {
                Some(ProviderEntry {
                    id: text(p, "id")?,
                    display_name: text(p, "display_name").unwrap_or_default(),
                    aliases: p["aliases"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .map(str::to_string)
                        .collect(),
                    auth_scheme: auth_scheme(&p["auth"]),
                    channels: p["channels"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|c| {
                            Some(ChannelEntry {
                                id: text(c, "id")?,
                                base_url: text(c, "base_url").unwrap_or_default(),
                                routes: c["routes"]
                                    .as_array()
                                    .into_iter()
                                    .flatten()
                                    .filter_map(|r| {
                                        Some((text(r, "protocol")?, text(r, "dialect")))
                                    })
                                    .collect(),
                            })
                        })
                        .collect(),
                    models: p["models"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|m| Some((text(m, "id")?, text(m, "dialect"))))
                        .collect(),
                    key_env: p["key"]["env"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|e| text(e, "name"))
                        .collect(),
                    sign_in: p["credential_kinds"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .any(|k| k.ends_with("oauth")),
                })
            })
            .collect();
        let default = v["default"].as_object().map(|d| {
            let resolved = d.get("resolved").and_then(Value::as_bool) == Some(true);
            match (
                d.get("provider").and_then(Value::as_str),
                d.get("model").and_then(Value::as_str),
            ) {
                (Some(provider), Some(model)) if resolved => StoredDefault::Resolved {
                    provider: provider.to_string(),
                    channel: d
                        .get("channel")
                        .and_then(Value::as_str)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string),
                    model: model.to_string(),
                    effort: d.get("effort").and_then(Value::as_str).map(str::to_string),
                },
                _ => StoredDefault::Unresolved,
            }
        });
        Providers {
            list,
            default,
            config_warning: text(&v, "config_warning"),
        }
    }

    pub fn find(&self, name: &str) -> Option<&ProviderEntry> {
        self.list
            .iter()
            .find(|p| p.id.eq_ignore_ascii_case(name))
            .or_else(|| self.list.iter().find(|p| p.named(name)))
    }

    pub fn display_name(&self, id: &str) -> String {
        self.find(id)
            .map(|p| p.display_name.clone())
            .filter(|n| !n.is_empty())
            .unwrap_or_else(|| id.to_string())
    }

    pub fn allowlist(&self, others: Vec<String>) -> Allowlist {
        Allowlist {
            keys: self
                .list
                .iter()
                .flat_map(|p| {
                    p.key_env.iter().map(|name| AllowKey {
                        name: name.clone(),
                        provider: p.id.clone(),
                    })
                })
                .collect(),
            others,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OfferRef {
    pub offer_id: String,
    pub provider: String,
    pub channel: String,
    pub model: String,
    pub canonical: Option<String>,
    pub upstream: Option<String>,
    pub protocol: String,
    pub endpoint: String,
}

impl OfferRef {
    pub fn matches(&self, name: &str) -> bool {
        self.model == name
            || self.offer_id == name
            || self.canonical.as_deref() == Some(name)
            || self.upstream.as_deref() == Some(name)
            || format!("{}/{}", self.provider, self.model) == name
    }
}

pub fn parse_offers(json: &str) -> Vec<OfferRef> {
    let v: Value = serde_json::from_str(json).unwrap_or(Value::Null);
    v["offers"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|o| {
            Some(OfferRef {
                offer_id: text(o, "offer_id")?,
                provider: text(o, "provider")?,
                channel: text(o, "channel").unwrap_or_default(),
                model: text(o, "model")?,
                canonical: text(o, "canonical_model"),
                upstream: text(o, "upstream_model"),
                protocol: text(o, "protocol").unwrap_or_default(),
                endpoint: text(o, "endpoint").unwrap_or_default(),
            })
        })
        .collect()
}

pub fn chat_completions_offer(
    provider: &str,
    protocol: &str,
    model: &str,
    offers: &[OfferRef],
) -> Option<String> {
    if provider != super::start::METASK || protocol != "anthropic_messages" {
        return None;
    }
    let listed: Vec<&OfferRef> = offers
        .iter()
        .filter(|o| o.provider == provider && o.model == model)
        .collect();
    match listed.as_slice() {
        [only] if only.protocol == "openai_chat" => Some(only.offer_id.clone()),
        _ => None,
    }
}

#[derive(Debug, Clone, Default)]
pub struct Want<'a> {
    pub provider: Option<&'a str>,
    pub channel: Option<&'a str>,
    pub offer_id: Option<&'a str>,
    pub model: Option<&'a str>,
    pub protocol: Option<OpenAiProtocol>,
    pub route_named: bool,
    pub require_listed_model: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Picked {
    pub offer: OfferRef,
    pub model: String,
    pub moved_from: Option<&'static str>,
}

impl Picked {
    fn of(offer: OfferRef, model: String) -> Self {
        Picked {
            offer,
            model,
            moved_from: None,
        }
    }
}

pub fn pick(
    catalog: &mut dyn Catalog,
    providers: &Providers,
    want: &Want<'_>,
) -> Result<Picked, String> {
    let provider_name = match (want.provider, want.offer_id) {
        (Some(name), _) => name.to_string(),
        (None, Some(id)) => {
            let all = parse_offers(&catalog.offers("{}")?);
            let owner = all
                .iter()
                .find(|o| o.offer_id == id)
                .ok_or_else(|| format!("offer '{id}' is not in the current catalog"))?;
            owner.provider.clone()
        }
        (None, None) => return Err("the selected provider exposes no usable route".to_string()),
    };
    let entry = providers.find(&provider_name).ok_or_else(|| {
        format!("unknown provider '{provider_name}'; run with a registered provider id or alias")
    })?;
    if let Some(channel) = want.channel
        && !entry.channels.iter().any(|c| c.id == channel)
    {
        return Err(format!(
            "unknown channel '{channel}' for the selected provider"
        ));
    }
    let offers = parse_offers(&catalog.offers(&json!({ "provider": entry.id }).to_string())?);
    let as_listed = match want.offer_id {
        Some(id) => pinned(&offers, id, want.channel),
        None => pick_among(entry, offers.clone(), want),
    };
    let Some(protocol) = want.protocol else {
        return as_listed;
    };
    let on_metask = entry.id == super::start::METASK;
    if want.route_named {
        let picked = as_listed?;
        if !on_metask && !is_openai_wire(&picked.offer.protocol) {
            return Err(refuse_named(entry, &picked.offer.protocol, protocol));
        }
        return Ok(onto_wire(picked, protocol, on_metask));
    }
    let model = match (&as_listed, want.offer_id) {
        (Ok(listed), Some(_)) => Some(listed.model.as_str()),
        _ => want.model,
    };
    let preferred = pick_among(
        entry,
        on_wire(offers, protocol),
        &Want {
            offer_id: None,
            channel: None,
            model,
            ..want.clone()
        },
    )?;
    if on_metask || is_openai_wire(&preferred.offer.protocol) {
        let mut picked = onto_wire(preferred, protocol, on_metask);
        if !on_metask
            && let Ok(listed) = &as_listed
            && !is_openai_wire(&listed.offer.protocol)
        {
            picked.moved_from = Some(wire_name(&listed.offer.protocol));
        }
        return Ok(picked);
    }
    onto_openai_channel(entry, preferred, protocol)
}

const NO_OPENAI_ROUTE: &str = "the OpenAI protocol ";
const NAMED_OTHER_ROUTE: &str = "--channel or --offer chose the ";

pub fn refused_for_protocol(why: &str) -> bool {
    why.starts_with(NO_OPENAI_ROUTE) || why.starts_with(NAMED_OTHER_ROUTE)
}

fn is_openai_wire(protocol: &str) -> bool {
    matches!(protocol, "openai_chat" | "openai_responses")
}

pub fn wire_name(protocol: &str) -> &'static str {
    match protocol {
        "anthropic_messages" => "Anthropic Messages",
        "gemini_generate_content" => "Gemini",
        "bedrock_converse" => "Bedrock Converse",
        _ => "OpenAI",
    }
}

fn display_name(entry: &ProviderEntry) -> &str {
    if entry.display_name.is_empty() {
        &entry.id
    } else {
        &entry.display_name
    }
}

fn openai_channel(
    entry: &ProviderEntry,
    protocol: OpenAiProtocol,
) -> Option<(&ChannelEntry, &str)> {
    let wanted = protocol.wire();
    let mut any = None;
    for channel in &entry.channels {
        for (wire, _) in &channel.routes {
            if wire == wanted {
                return Some((channel, wanted));
            }
            if is_openai_wire(wire) && any.is_none() {
                any = Some((channel, wire.as_str()));
            }
        }
    }
    any
}

fn refuse_named(entry: &ProviderEntry, spoken: &str, protocol: OpenAiProtocol) -> String {
    let display = display_name(entry);
    let spoken = wire_name(spoken);
    let name = protocol.name();
    match openai_channel(entry, protocol) {
        None => refuse_without_route(display, spoken, name),
        Some((channel, _)) => format!(
            "{NAMED_OTHER_ROUTE}{spoken} route of {display}, and the OpenAI protocol {name} (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route. Drop one of them, or choose its OpenAI route: --channel {}",
            channel.id
        ),
    }
}

fn refuse_without_route(display: &str, spoken: &str, name: &str) -> String {
    format!(
        "{NO_OPENAI_ROUTE}{name} (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route, and {display} has none: its route speaks {spoken}. Drop the protocol, or choose a provider with an OpenAI route."
    )
}

fn onto_openai_channel(
    entry: &ProviderEntry,
    listed: Picked,
    protocol: OpenAiProtocol,
) -> Result<Picked, String> {
    let spoken = wire_name(&listed.offer.protocol);
    let Some((channel, wire)) = openai_channel(entry, protocol) else {
        return Err(refuse_without_route(
            display_name(entry),
            spoken,
            protocol.name(),
        ));
    };
    let path = if wire == "openai_responses" {
        "/responses"
    } else {
        "/chat/completions"
    };
    let offer = OfferRef {
        offer_id: String::new(),
        provider: entry.id.clone(),
        channel: channel.id.clone(),
        model: listed.model.clone(),
        canonical: None,
        upstream: None,
        protocol: wire.to_string(),
        endpoint: format!("{}{path}", channel.base_url.trim_end_matches('/')),
    };
    let mut picked = onto_wire(Picked::of(offer, listed.model), protocol, false);
    picked.moved_from = Some(spoken);
    Ok(picked)
}

fn on_wire(offers: Vec<OfferRef>, protocol: OpenAiProtocol) -> Vec<OfferRef> {
    let wire = protocol.wire();
    if offers.iter().any(|o| o.protocol == wire) {
        return offers.into_iter().filter(|o| o.protocol == wire).collect();
    }
    if offers.iter().any(|o| is_openai_wire(&o.protocol)) {
        return offers
            .into_iter()
            .filter(|o| is_openai_wire(&o.protocol))
            .collect();
    }
    offers
}

fn onto_wire(mut picked: Picked, protocol: OpenAiProtocol, on_metask: bool) -> Picked {
    let wire = protocol.wire();
    let offer = &mut picked.offer;
    let openai_wire = matches!(offer.protocol.as_str(), "openai_chat" | "openai_responses");
    if offer.protocol == wire
        || !(openai_wire || on_metask)
        || (on_metask && protocol == OpenAiProtocol::Responses)
    {
        return picked;
    }
    offer.endpoint = wire_endpoint(&offer.endpoint, protocol, on_metask);
    offer.protocol = wire.to_string();
    offer.offer_id.clear();
    picked
}

pub fn wire_endpoint(endpoint: &str, protocol: OpenAiProtocol, on_metask: bool) -> String {
    let url = endpoint.trim_end_matches('/');
    if url.is_empty() {
        return endpoint.to_string();
    }
    if on_metask {
        return format!("{}/v1/chat/completions", origin_of(url).0);
    }
    let path = match protocol {
        OpenAiProtocol::ChatCompletions => "/chat/completions",
        OpenAiProtocol::Responses => "/responses",
    };
    ["/chat/completions", "/responses"]
        .into_iter()
        .find_map(|old| url.strip_suffix(old))
        .map(|base| format!("{base}{path}"))
        .unwrap_or_else(|| endpoint.to_string())
}

fn pinned(offers: &[OfferRef], id: &str, channel: Option<&str>) -> Result<Picked, String> {
    let found = offers
        .iter()
        .find(|o| o.offer_id == id)
        .ok_or_else(|| format!("offer '{id}' is not in the current catalog"))?;
    if let Some(wanted) = channel
        && found.channel != wanted
    {
        return Err(format!(
            "--offer names a route on channel '{}' but --channel says '{wanted}'; drop one",
            found.channel
        ));
    }
    Ok(Picked::of(found.clone(), found.model.clone()))
}

fn pick_among(
    entry: &ProviderEntry,
    offers: Vec<OfferRef>,
    want: &Want<'_>,
) -> Result<Picked, String> {
    let on_channel = |o: &&OfferRef| want.channel.is_none_or(|c| o.channel == c);
    let default_channel = want.channel.or(entry.default_channel());
    let default_offer = || {
        offers
            .iter()
            .find(|o| Some(o.channel.as_str()) == default_channel)
            .or_else(|| offers.iter().find(on_channel))
            .cloned()
            .ok_or_else(|| "the selected provider exposes no usable route".to_string())
    };
    let Some(model) = want.model else {
        let offer = default_offer()?;
        let model = offer.model.clone();
        return Ok(Picked::of(offer, model));
    };
    let matches: Vec<&OfferRef> = offers
        .iter()
        .filter(on_channel)
        .filter(|o| o.matches(model))
        .collect();
    match matches.as_slice() {
        [only] => Ok(Picked::of((*only).clone(), only.model.clone())),
        [] if want.require_listed_model => Err(match want.channel {
            Some(ch) if !ch.is_empty() && ch != "default" => {
                format!("model '{model}' is not available on {}/{ch}", entry.id)
            }
            _ => format!("model '{model}' is not available on {}", entry.id),
        }),
        [] => Ok(Picked::of(default_offer()?, model.to_string())),
        several => {
            let on_default: Vec<&&OfferRef> = several
                .iter()
                .filter(|o| Some(o.channel.as_str()) == entry.default_channel())
                .collect();
            if want.channel.is_none()
                && let [chosen] = on_default.as_slice()
            {
                return Ok(Picked::of((**chosen).clone(), chosen.model.clone()));
            }
            let on_messages: Vec<&&OfferRef> = several
                .iter()
                .filter(|o| o.protocol == "anthropic_messages")
                .collect();
            if entry.id == super::start::METASK
                && let [chosen] = on_messages.as_slice()
            {
                return Ok(Picked::of((**chosen).clone(), chosen.model.clone()));
            }
            let mut out =
                String::from("model matches several routes; select one with --channel or --offer:");
            for o in several.iter().take(4) {
                out.push_str(&format!(
                    "\n  {}/{} [{}] {}",
                    o.provider, o.channel, o.protocol, o.offer_id
                ));
            }
            Err(out)
        }
    }
}

pub fn build(
    providers: &Providers,
    picked: &Picked,
    found: Found,
    base_url_override: Option<&str>,
    gateway: Option<&str>,
) -> Result<Route, String> {
    let offer = &picked.offer;
    let entry = providers
        .find(&offer.provider)
        .ok_or_else(|| format!("unknown provider '{}'", offer.provider))?;
    let channel = entry.channels.iter().find(|c| c.id == offer.channel);
    let route_dialect = channel.and_then(|c| {
        c.routes
            .iter()
            .find(|(protocol, _)| protocol == &offer.protocol)
            .and_then(|(_, d)| d.clone())
    });
    let model_dialect = entry
        .models
        .iter()
        .find(|(id, _)| id == &picked.model)
        .and_then(|(_, d)| d.clone());
    let dialect = (route_dialect.is_some() || model_dialect.is_some()).then(|| {
        json!({
            "route": route_dialect,
            "model": model_dialect,
            "request_profile": Value::Null,
        })
    });
    let channel_base = channel.map(|c| c.base_url.clone()).unwrap_or_default();
    let whole_base = matches!(
        offer.protocol.as_str(),
        "gemini_generate_content" | "bedrock_converse"
    ) || offer.endpoint.is_empty();
    let mut base_url = if whole_base {
        channel_base.clone()
    } else {
        offer.endpoint.clone()
    };
    if let Some(gateway) = gateway {
        base_url = moved_to(&base_url, gateway);
    }
    if let Some(url) = base_url_override {
        base_url = if whole_base {
            url.to_string()
        } else {
            overridden(&offer.endpoint, &channel_base, url)
        };
    }
    Ok(Route {
        provider: entry.id.clone(),
        provider_name: if entry.display_name.is_empty() {
            entry.id.clone()
        } else {
            entry.display_name.clone()
        },
        channel: offer.channel.clone(),
        offer_id: (picked.model == offer.model && !offer.offer_id.is_empty())
            .then(|| offer.offer_id.clone()),
        protocol: offer.protocol.clone(),
        base_url,
        model: picked.model.clone(),
        auth_scheme: entry.auth_scheme.clone(),
        dialect,
        key: found.key,
        origin: found.origin,
        effort: None,
    })
}

const MESSAGES_PATH: &str = "/v1/messages";

pub fn overridden(endpoint: &str, channel_base: &str, url: &str) -> String {
    let url = url.trim_end_matches('/');
    if endpoint.trim_end_matches('/').ends_with(MESSAGES_PATH) {
        if url.ends_with(MESSAGES_PATH) {
            return url.to_string();
        }
        let root = url.strip_suffix("/v1").unwrap_or(url);
        return format!("{root}{MESSAGES_PATH}");
    }
    let base = channel_base.trim_end_matches('/');
    let suffix = match endpoint.strip_prefix(base) {
        Some(rest) if !base.is_empty() => rest,
        _ => origin_of(endpoint).1,
    };
    if suffix.is_empty() || url.ends_with(suffix) {
        url.to_string()
    } else {
        format!("{url}{suffix}")
    }
}

fn origin_of(url: &str) -> (&str, &str) {
    let start = url.find("://").map(|i| i + 3).unwrap_or(0);
    match url[start..].find('/') {
        Some(slash) => url.split_at(start + slash),
        None => (url, ""),
    }
}

pub fn moved_to(endpoint: &str, gateway: &str) -> String {
    let (_, path) = origin_of(endpoint);
    let (origin, _) = origin_of(gateway.trim_end_matches('/'));
    format!("{origin}{path}")
}
