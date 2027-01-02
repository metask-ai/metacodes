use std::net::Ipv4Addr;
use std::net::Ipv6Addr;

use super::UiState;
use crate::transcript::CellKind;

const MAX_PROXY_CREDENTIAL_BYTES: usize = 4096;
const MAX_SAFE_SCHEME_BYTES: usize = 32;

const HTTP_PROXY_VARS: [&str; 4] = ["http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY"];
const HTTPS_PROXY_VARS: [&str; 4] = ["https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"];
const NO_PROXY_VARS: [&str; 2] = ["no_proxy", "NO_PROXY"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Protocol {
    Plain,
    Tls,
}

impl Protocol {
    fn default_port(self) -> u16 {
        match self {
            Self::Plain => 80,
            Self::Tls => 443,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UnsupportedProxy {
    Scheme(String),
    Generic,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum IpLiteral {
    V4([u8; 4]),
    V6([u8; 16]),
}

enum ProxySpecOutcome {
    SupportedHttp,
    Unsupported(Option<String>),
    Invalid,
}

pub fn note_outbound_url(state: &mut UiState, url: &str) {
    if state.unsupported_proxy_noticed {
        return;
    }
    let found = detect_unsupported_direct(url, |name| state.proxy_env_var(name));
    let Some(unsupported) = found else {
        return;
    };
    state.unsupported_proxy_noticed = true;
    let message = notice_message(&unsupported);
    state.transcript.push(CellKind::Warning, &message);
    state.transcript.scroll_to_bottom();
}

pub fn notice_message(unsupported: &UnsupportedProxy) -> String {
    match unsupported {
        UnsupportedProxy::Scheme(scheme) => crate::l10n::proxy_unsupported_direct(scheme),
        UnsupportedProxy::Generic => crate::l10n::proxy_unsupported_config_direct().to_string(),
    }
}

pub fn detect_unsupported_direct<F>(url: &str, mut read_env: F) -> Option<UnsupportedProxy>
where
    F: FnMut(&str) -> Option<String>,
{
    let (protocol, target_host, target_port) = parse_target_url(url)?;
    if is_direct_host(&target_host) {
        return None;
    }
    for name in NO_PROXY_VARS {
        if let Some(raw) = non_empty_env(&mut read_env, name)
            && should_bypass_no_proxy(&target_host, target_port, &raw)
        {
            return None;
        }
    }

    let env_names = match protocol {
        Protocol::Plain => &HTTP_PROXY_VARS,
        Protocol::Tls => &HTTPS_PROXY_VARS,
    };
    let mut first_invalid = false;
    let mut first_unsupported: Option<UnsupportedProxy> = None;
    for name in env_names {
        let Some(raw) = non_empty_env(&mut read_env, name) else {
            continue;
        };
        match classify_proxy_spec(&raw) {
            ProxySpecOutcome::SupportedHttp => return None,
            ProxySpecOutcome::Unsupported(scheme) => {
                if first_unsupported.is_none() {
                    first_unsupported = Some(match scheme {
                        Some(s) => UnsupportedProxy::Scheme(s),
                        None => UnsupportedProxy::Generic,
                    });
                }
            }
            ProxySpecOutcome::Invalid => {
                first_invalid = true;
            }
        }
    }
    if first_invalid {
        return None;
    }
    first_unsupported
}

fn non_empty_env<F>(read_env: &mut F, name: &str) -> Option<String>
where
    F: FnMut(&str) -> Option<String>,
{
    let value = read_env(name)?;
    (!value.trim_matches([' ', '\t', '\r', '\n']).is_empty()).then_some(value)
}

fn parse_target_url(raw: &str) -> Option<(Protocol, String, u16)> {
    let trimmed = raw.trim_matches([' ', '\t', '\r', '\n']);
    let scheme_end = trimmed.find("://")?;
    let scheme = &trimmed[..scheme_end];
    let protocol = if scheme.eq_ignore_ascii_case("http") {
        Protocol::Plain
    } else if scheme.eq_ignore_ascii_case("https") {
        Protocol::Tls
    } else {
        return None;
    };
    let rest = &trimmed[scheme_end + 3..];
    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    let host_port = match authority.rfind('@') {
        Some(at) => &authority[at + 1..],
        None => authority,
    };
    let (host, port) = parse_authority_host_port(host_port)?;
    if host.is_empty() {
        return None;
    }
    Some((
        protocol,
        host,
        port.unwrap_or_else(|| protocol.default_port()),
    ))
}

fn parse_authority_host_port(host_port: &str) -> Option<(String, Option<u16>)> {
    if host_port.is_empty() {
        return None;
    }
    if let Some(after_open) = host_port.strip_prefix('[') {
        let close = after_open.find(']')?;
        let host = &after_open[..close];
        if host.is_empty() {
            return None;
        }
        let tail = &after_open[close + 1..];
        if tail.is_empty() {
            return Some((host.to_string(), None));
        }
        let port_str = tail.strip_prefix(':')?;
        let port = if port_str.is_empty() {
            None
        } else {
            Some(port_str.parse::<u16>().ok()?)
        };
        return Some((host.to_string(), port));
    }
    if let Some(colon) = host_port.find(':') {
        if host_port[colon + 1..].contains(':') {
            return None;
        }
        let host = &host_port[..colon];
        let port_str = &host_port[colon + 1..];
        let port = if port_str.is_empty() {
            None
        } else {
            Some(port_str.parse::<u16>().ok()?)
        };
        return Some((decode_percent(host).ok()?, port));
    }
    Some((decode_percent(host_port).ok()?, None))
}

pub fn extract_safe_unsupported_scheme(raw: &str) -> Option<String> {
    let trimmed = raw.trim_matches([' ', '\t', '\r', '\n']);
    let scheme_end = trimmed.find("://")?;
    let prefix = &trimmed[..scheme_end];
    if prefix.is_empty() || prefix.len() > MAX_SAFE_SCHEME_BYTES {
        return None;
    }
    let bytes = prefix.as_bytes();
    if !bytes[0].is_ascii_alphabetic() {
        return None;
    }
    if !bytes[1..]
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
    {
        return None;
    }
    if prefix.eq_ignore_ascii_case("http") {
        return None;
    }
    Some(prefix.to_ascii_lowercase())
}

fn classify_proxy_spec(raw: &str) -> ProxySpecOutcome {
    let trimmed = raw.trim_matches([' ', '\t', '\r', '\n']);
    if trimmed.is_empty() {
        return ProxySpecOutcome::Invalid;
    }
    if let Some(scheme_end) = trimmed.find("://") {
        if scheme_end == 0 {
            return ProxySpecOutcome::Invalid;
        }
        let prefix = &trimmed[..scheme_end];
        if !prefix.eq_ignore_ascii_case("http") {
            return ProxySpecOutcome::Unsupported(extract_safe_unsupported_scheme(trimmed));
        }
    }
    let owned;
    let uri_text = if trimmed.contains("://") {
        trimmed
    } else {
        owned = format!("http://{trimmed}");
        owned.as_str()
    };
    let Some(scheme_end) = uri_text.find("://") else {
        return ProxySpecOutcome::Invalid;
    };
    if !uri_text[..scheme_end].eq_ignore_ascii_case("http") {
        return ProxySpecOutcome::Unsupported(extract_safe_unsupported_scheme(uri_text));
    }
    let rest = &uri_text[scheme_end + 3..];
    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() || authority.bytes().any(|b| b <= b' ' || b >= 0x7f) {
        return ProxySpecOutcome::Invalid;
    }
    let (userinfo, host_port) = match authority.rfind('@') {
        Some(at) => (Some(&authority[..at]), &authority[at + 1..]),
        None => (None, authority),
    };
    let Some((host, _)) = parse_authority_host_port(host_port) else {
        return ProxySpecOutcome::Invalid;
    };
    if host.is_empty() {
        return ProxySpecOutcome::Invalid;
    }
    if let Some(creds) = userinfo {
        let (raw_user, raw_pass) = match creds.find(':') {
            Some(colon) => (&creds[..colon], &creds[colon + 1..]),
            None => (creds, ""),
        };
        let Ok(user) = decode_percent_bytes(raw_user) else {
            return ProxySpecOutcome::Invalid;
        };
        let Ok(password) = decode_percent_bytes(raw_pass) else {
            return ProxySpecOutcome::Invalid;
        };
        if user.iter().any(|b| matches!(b, b':' | b'\r' | b'\n'))
            || password.iter().any(|b| matches!(b, b'\r' | b'\n'))
        {
            return ProxySpecOutcome::Invalid;
        }
        if user.len() > MAX_PROXY_CREDENTIAL_BYTES
            || password.len() > MAX_PROXY_CREDENTIAL_BYTES
            || user.len() + 1 + password.len() > MAX_PROXY_CREDENTIAL_BYTES
        {
            return ProxySpecOutcome::Invalid;
        }
    }
    ProxySpecOutcome::SupportedHttp
}

fn decode_percent_bytes(input: &str) -> Result<Vec<u8>, ()> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err(());
            }
            let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).map_err(|_| ())?;
            let val = u8::from_str_radix(hex, 16).map_err(|_| ())?;
            out.push(val);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    Ok(out)
}

fn decode_percent(input: &str) -> Result<String, ()> {
    if !input.contains('%') {
        return Ok(input.to_string());
    }
    String::from_utf8(decode_percent_bytes(input)?).map_err(|_| ())
}

fn strip_ipv6_brackets(host: &str) -> &str {
    if host.len() >= 2 && host.starts_with('[') && host.ends_with(']') {
        &host[1..host.len() - 1]
    } else {
        host
    }
}

fn normalize_host(raw: &str) -> &str {
    let mut host = raw.trim_matches([' ', '\t', '\r', '\n']);
    host = strip_ipv6_brackets(host);
    if let Some(stripped) = host.strip_suffix('.') {
        host = stripped;
    }
    host
}

fn parse_ip_literal(text: &str) -> Option<IpLiteral> {
    if !text.contains(':')
        && let Ok(v4) = text.parse::<Ipv4Addr>()
    {
        return Some(IpLiteral::V4(v4.octets()));
    }
    if text.contains(':')
        && !text.contains('%')
        && let Ok(v6) = text.parse::<Ipv6Addr>()
    {
        return Some(normalize_ip(IpLiteral::V6(v6.octets())));
    }
    None
}

fn normalize_ip(ip: IpLiteral) -> IpLiteral {
    match ip {
        IpLiteral::V4(_) => ip,
        IpLiteral::V6(b) => {
            if b[..10].iter().all(|&x| x == 0) && b[10] == 0xff && b[11] == 0xff {
                IpLiteral::V4([b[12], b[13], b[14], b[15]])
            } else {
                ip
            }
        }
    }
}

fn is_direct_v4(b: [u8; 4]) -> bool {
    b[0] == 127
        || b[0] == 10
        || (b[0] == 172 && (16..=31).contains(&b[1]))
        || (b[0] == 192 && b[1] == 168)
        || (b[0] == 169 && b[1] == 254)
        || b == [0, 0, 0, 0]
}

fn is_direct_address(ip: IpLiteral) -> bool {
    match normalize_ip(ip) {
        IpLiteral::V4(b) => is_direct_v4(b),
        IpLiteral::V6(b) => {
            b == [0; 16]
                || (b[..15].iter().all(|&x| x == 0) && b[15] == 1)
                || (b[0] & 0xfe) == 0xfc
                || (b[0] == 0xfe && (b[1] & 0xc0) == 0x80)
        }
    }
}

pub fn is_direct_host(host_raw: &str) -> bool {
    let host = normalize_host(host_raw);
    if host.is_empty() {
        return false;
    }
    if host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    if host.len() > ".localhost".len()
        && host[host.len() - ".localhost".len()..].eq_ignore_ascii_case(".localhost")
    {
        return true;
    }
    parse_ip_literal(host).is_some_and(is_direct_address)
}

pub fn should_bypass_no_proxy(host_raw: &str, port: u16, no_proxy: &str) -> bool {
    let host = normalize_host(host_raw);
    if host.is_empty() {
        return false;
    }
    let host_ip = parse_ip_literal(host).map(normalize_ip);
    for item_raw in no_proxy.split(',') {
        let item = item_raw.trim_matches([' ', '\t', '\r', '\n']);
        if item.is_empty() {
            continue;
        }
        if item == "*" {
            return true;
        }
        if let Some((addr_text, bits_text)) = item.split_once('/') {
            if let (Some((network, bits)), Some(ip)) = (parse_cidr(addr_text, bits_text), host_ip)
                && cidr_contains(network, bits, ip)
            {
                return true;
            }
            continue;
        }
        let Some((entry_host, entry_port)) = split_no_proxy_host_port(item) else {
            continue;
        };
        if let Some(wanted_port) = entry_port
            && wanted_port != port
        {
            continue;
        }
        let entry = normalize_host(entry_host);
        if entry.is_empty() {
            continue;
        }
        if let Some(entry_ip) = parse_ip_literal(entry) {
            if let Some(ip) = host_ip
                && normalize_ip(entry_ip) == ip
            {
                return true;
            }
            continue;
        }
        let mut pattern = entry;
        if let Some(rest) = pattern.strip_prefix("*.") {
            pattern = &entry[1..];
            let _ = rest;
        }
        if pattern.is_empty() {
            continue;
        }
        if let Some(suffix) = pattern.strip_prefix('.') {
            if suffix.is_empty() {
                continue;
            }
            if host.eq_ignore_ascii_case(suffix) {
                return true;
            }
            if host.len() > pattern.len()
                && host[host.len() - pattern.len()..].eq_ignore_ascii_case(pattern)
            {
                return true;
            }
            continue;
        }
        if host.eq_ignore_ascii_case(pattern) {
            return true;
        }
        if host.len() > pattern.len() + 1
            && host.as_bytes()[host.len() - pattern.len() - 1] == b'.'
            && host[host.len() - pattern.len()..].eq_ignore_ascii_case(pattern)
        {
            return true;
        }
    }
    false
}

fn parse_cidr(addr_text: &str, bits_text: &str) -> Option<(IpLiteral, u8)> {
    let network = parse_ip_literal(normalize_host(addr_text))?;
    let max_bits: u8 = match network {
        IpLiteral::V4(_) => 32,
        IpLiteral::V6(_) => 128,
    };
    if bits_text.is_empty() || bits_text.len() > 3 {
        return None;
    }
    let bits = bits_text.parse::<u8>().ok()?;
    (bits <= max_bits).then_some((network, bits))
}

fn cidr_contains(network: IpLiteral, bits: u8, ip: IpLiteral) -> bool {
    match (network, ip) {
        (IpLiteral::V4(net), IpLiteral::V4(addr)) => prefix_matches(&net, &addr, bits),
        (IpLiteral::V6(net), IpLiteral::V6(addr)) => prefix_matches(&net, &addr, bits),
        _ => false,
    }
}

fn prefix_matches(net: &[u8], addr: &[u8], bits: u8) -> bool {
    let mut remaining = usize::from(bits);
    for (&n, &i) in net.iter().zip(addr) {
        if remaining == 0 {
            return true;
        }
        let take = remaining.min(8) as u8;
        let mask = ((0xffu16) << (8 - take)) as u8;
        if (n & mask) != (i & mask) {
            return false;
        }
        remaining -= usize::from(take);
    }
    true
}

fn split_no_proxy_host_port(raw: &str) -> Option<(&str, Option<u16>)> {
    if raw.is_empty() {
        return None;
    }
    if let Some(after_open) = raw.strip_prefix('[') {
        let close = after_open.find(']')?;
        let host = &after_open[..close];
        if host.is_empty() {
            return None;
        }
        let rest = &after_open[close + 1..];
        if rest.is_empty() {
            return Some((host, None));
        }
        let port_str = rest.strip_prefix(':')?;
        let port = port_str.parse::<u16>().ok()?;
        return Some((host, Some(port)));
    }
    if raw.matches(':').count() == 1 {
        let (host, port_str) = raw.split_once(':')?;
        if host.is_empty() {
            return None;
        }
        let port = port_str.parse::<u16>().ok()?;
        return Some((host, Some(port)));
    }
    Some((raw, None))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extract_safe_scheme_normalizes_and_rejects_tainted_prefixes() {
        assert_eq!(
            extract_safe_unsupported_scheme(" SOCKS5://user:secret@proxy.example.com:1080 "),
            Some("socks5".to_string())
        );
        assert_eq!(
            extract_safe_unsupported_scheme("Socks5h://proxy.example.com:1080"),
            Some("socks5h".to_string())
        );
        assert_eq!(
            extract_safe_unsupported_scheme("user:secret@proxy.example.com://1080"),
            None
        );
        assert_eq!(
            extract_safe_unsupported_scheme("http://user:secret@proxy.example.com:1080"),
            None
        );
    }
}
