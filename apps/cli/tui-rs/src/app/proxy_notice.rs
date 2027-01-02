use super::UiState;
use crate::transcript::CellKind;

const MAX_PROXY_CREDENTIAL_BYTES: usize = 4096;
const MAX_SAFE_SCHEME_BYTES: usize = 32;
const MAX_HOST_NAME_BYTES: usize = 255;

const HTTP_PROXY_VARS: [&str; 4] = ["http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY"];
const HTTPS_PROXY_VARS: [&str; 4] = ["https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"];
const NO_PROXY_VARS: [&str; 2] = ["no_proxy", "NO_PROXY"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Protocol {
    Plain,
    Tls,
}

impl Protocol {
    fn from_scheme(scheme: &[u8]) -> Option<Self> {
        if scheme.eq_ignore_ascii_case(b"http") {
            Some(Self::Plain)
        } else if scheme.eq_ignore_ascii_case(b"https") {
            Some(Self::Tls)
        } else {
            None
        }
    }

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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SelectedHttpProxy {
    pub variable: &'static str,
    pub host: String,
    pub port: u16,
    pub has_auth: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProxyDecision {
    Direct,
    DirectWithNotice {
        variable: &'static str,
        unsupported: UnsupportedProxy,
    },
    Invalid {
        variable: &'static str,
    },
    Proxy(SelectedHttpProxy),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum IpLiteral {
    V4([u8; 4]),
    V6([u8; 16]),
}

struct ParsedZigUri<'a> {
    scheme: &'a [u8],
    user: Option<&'a [u8]>,
    password: Option<&'a [u8]>,
    host_percent_encoded: Option<&'a [u8]>,
    port: Option<u16>,
}

enum ProxySpecOutcome {
    SupportedHttp {
        host: Vec<u8>,
        port: u16,
        has_auth: bool,
    },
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

pub fn detect_unsupported_direct<F>(url: &str, read_env: F) -> Option<UnsupportedProxy>
where
    F: FnMut(&str) -> Option<String>,
{
    match decide_proxy_route(url, read_env) {
        ProxyDecision::DirectWithNotice { unsupported, .. } => Some(unsupported),
        ProxyDecision::Direct | ProxyDecision::Invalid { .. } | ProxyDecision::Proxy(_) => None,
    }
}

pub fn decide_proxy_route<F>(url: &str, mut read_env: F) -> ProxyDecision
where
    F: FnMut(&str) -> Option<String>,
{
    let Some((protocol, target_host, target_port)) = parse_target_url(url.as_bytes()) else {
        return ProxyDecision::Direct;
    };
    if is_direct_host_bytes(&target_host) {
        return ProxyDecision::Direct;
    }
    for name in NO_PROXY_VARS {
        if let Some(raw) = non_empty_env(&mut read_env, name)
            && should_bypass_no_proxy_bytes(&target_host, target_port, raw.as_bytes())
        {
            return ProxyDecision::Direct;
        }
    }

    let env_names = match protocol {
        Protocol::Plain => &HTTP_PROXY_VARS,
        Protocol::Tls => &HTTPS_PROXY_VARS,
    };
    let mut first_invalid: Option<&'static str> = None;
    let mut first_unsupported: Option<(&'static str, UnsupportedProxy)> = None;
    for &name in env_names {
        let Some(raw) = non_empty_env(&mut read_env, name) else {
            continue;
        };
        match classify_proxy_spec(&raw) {
            ProxySpecOutcome::SupportedHttp {
                host,
                port,
                has_auth,
            } => {
                return ProxyDecision::Proxy(SelectedHttpProxy {
                    variable: name,
                    host: String::from_utf8_lossy(&host).into_owned(),
                    port,
                    has_auth,
                });
            }
            ProxySpecOutcome::Unsupported(scheme) => {
                if first_unsupported.is_none() {
                    let unsupported = match scheme {
                        Some(s) => UnsupportedProxy::Scheme(s),
                        None => UnsupportedProxy::Generic,
                    };
                    first_unsupported = Some((name, unsupported));
                }
            }
            ProxySpecOutcome::Invalid => {
                if first_invalid.is_none() {
                    first_invalid = Some(name);
                }
            }
        }
    }
    if let Some(variable) = first_invalid {
        return ProxyDecision::Invalid { variable };
    }
    if let Some((variable, unsupported)) = first_unsupported {
        return ProxyDecision::DirectWithNotice {
            variable,
            unsupported,
        };
    }
    ProxyDecision::Direct
}

fn non_empty_env<F>(read_env: &mut F, name: &str) -> Option<String>
where
    F: FnMut(&str) -> Option<String>,
{
    let value = read_env(name)?;
    (!trim_ascii_ws(value.as_bytes()).is_empty()).then_some(value)
}

fn trim_ascii_ws(bytes: &[u8]) -> &[u8] {
    let start = bytes
        .iter()
        .position(|b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
        .unwrap_or(bytes.len());
    let end = bytes
        .iter()
        .rposition(|b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
        .map_or(start, |idx| idx + 1);
    &bytes[start..end]
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() {
        return Some(0);
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn is_valid_scheme(scheme: &[u8]) -> bool {
    if scheme.is_empty() || !scheme[0].is_ascii_alphabetic() {
        return false;
    }
    scheme[1..]
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
}

fn parse_zig_uint(buf: &[u8], base: u32, max_val: u32) -> Option<u32> {
    if buf.is_empty() {
        return None;
    }
    let (negative, digits) = match buf[0] {
        b'+' => (false, &buf[1..]),
        b'-' => (true, &buf[1..]),
        _ => (false, buf),
    };
    if digits.is_empty() || digits[0] == b'_' || digits[digits.len() - 1] == b'_' {
        return None;
    }
    let mut acc: u32 = 0;
    for &b in digits {
        if b == b'_' {
            continue;
        }
        let d: u32 = match b {
            b'0'..=b'9' => u32::from(b - b'0'),
            b'a'..=b'z' => u32::from(b - b'a') + 10,
            b'A'..=b'Z' => u32::from(b - b'A') + 10,
            _ => return None,
        };
        if d >= base {
            return None;
        }
        if negative {
            if d != 0 {
                return None;
            }
        } else {
            acc = acc.checked_mul(base)?.checked_add(d)?;
            if acc > max_val {
                return None;
            }
        }
    }
    Some(acc)
}

fn parse_zig_u16(buf: &[u8], base: u32) -> Option<u16> {
    parse_zig_uint(buf, base, u32::from(u16::MAX)).map(|v| v as u16)
}

fn parse_zig_u8(buf: &[u8], base: u32) -> Option<u8> {
    parse_zig_uint(buf, base, u32::from(u8::MAX)).map(|v| v as u8)
}

fn parse_zig_uri(text: &[u8]) -> Option<ParsedZigUri<'_>> {
    let colon = text.iter().position(|&b| b == b':')?;
    let scheme = &text[..colon];
    if !is_valid_scheme(scheme) {
        return None;
    }
    let rest = &text[colon + 1..];
    let mut user = None;
    let mut password = None;
    let mut host_percent_encoded = None;
    let mut port = None;

    if rest.starts_with(b"//") {
        let authority_end = rest[2..]
            .iter()
            .position(|b| matches!(b, b'/' | b'?' | b'#'))
            .map_or(rest.len(), |idx| idx + 2);
        let authority = &rest[2..authority_end];
        if authority.is_empty() {
            if !rest[2..].starts_with(b"/") {
                return None;
            }
        } else {
            let mut start_of_host = 0usize;
            if let Some(at) = authority.iter().position(|&b| b == b'@') {
                start_of_host = at + 1;
                let user_info = &authority[..at];
                if let Some(cidx) = user_info.iter().position(|&b| b == b':') {
                    user = Some(&user_info[..cidx]);
                    if cidx + 1 < user_info.len() {
                        password = Some(&user_info[cidx + 1..]);
                    }
                } else {
                    user = Some(user_info);
                }
            }

            if start_of_host < authority.len() {
                let mut end_of_host = authority.len();
                if authority[start_of_host] == b']' {
                    return None;
                }
                if authority[start_of_host] == b'[' {
                    let close = authority.iter().rposition(|&b| b == b']')?;
                    if close < start_of_host {
                        return None;
                    }
                    end_of_host = close + 1;
                    if let Some(cidx) = authority.iter().rposition(|&b| b == b':')
                        && cidx >= end_of_host
                    {
                        end_of_host = end_of_host.min(cidx);
                        port = Some(parse_zig_u16(&authority[cidx + 1..], 10)?);
                    }
                } else if let Some(cidx) = authority.iter().rposition(|&b| b == b':')
                    && cidx >= start_of_host
                {
                    end_of_host = end_of_host.min(cidx);
                    port = Some(parse_zig_u16(&authority[cidx + 1..], 10)?);
                }
                if start_of_host >= end_of_host {
                    return None;
                }
                host_percent_encoded = Some(&authority[start_of_host..end_of_host]);
            }
        }
    }

    Some(ParsedZigUri {
        scheme,
        user,
        password,
        host_percent_encoded,
        port,
    })
}

fn uri_get_host_raw(uri: &ParsedZigUri<'_>) -> Option<Vec<u8>> {
    let encoded = uri.host_percent_encoded?;
    if !encoded.contains(&b'%') {
        return Some(encoded.to_vec());
    }
    let mut out = Vec::with_capacity(encoded.len());
    let mut start = 0usize;
    let mut index = 0usize;
    while let Some(rel) = encoded[index..].iter().position(|&b| b == b'%') {
        let percent = index + rel;
        index = percent + 1;
        if encoded.len() - index < 2 {
            continue;
        }
        let Some(decoded) = parse_zig_u8(&encoded[index..index + 2], 16) else {
            continue;
        };
        out.extend_from_slice(&encoded[start..percent]);
        out.push(decoded);
        start = percent + 3;
        index = percent + 3;
    }
    out.extend_from_slice(&encoded[start..]);
    (out.len() <= MAX_HOST_NAME_BYTES).then_some(out)
}

fn parse_target_url(raw: &[u8]) -> Option<(Protocol, Vec<u8>, u16)> {
    let uri = parse_zig_uri(raw)?;
    let protocol = Protocol::from_scheme(uri.scheme)?;
    let host = uri_get_host_raw(&uri)?;
    let port = uri.port.unwrap_or_else(|| protocol.default_port());
    Some((protocol, host, port))
}

pub fn extract_safe_unsupported_scheme(raw: &str) -> Option<String> {
    let trimmed = trim_ascii_ws(raw.as_bytes());
    let scheme_end = find_subslice(trimmed, b"://")?;
    let prefix = &trimmed[..scheme_end];
    if prefix.is_empty() || prefix.len() > MAX_SAFE_SCHEME_BYTES || !is_valid_scheme(prefix) {
        return None;
    }
    if prefix.eq_ignore_ascii_case(b"http") {
        return None;
    }
    Some(
        prefix
            .iter()
            .map(|b| char::from(b.to_ascii_lowercase()))
            .collect(),
    )
}

fn classify_proxy_spec(raw: &str) -> ProxySpecOutcome {
    let trimmed = trim_ascii_ws(raw.as_bytes());
    if trimmed.is_empty() {
        return ProxySpecOutcome::Invalid;
    }
    if let Some(scheme_end) = find_subslice(trimmed, b"://")
        && scheme_end > 0
        && !trimmed[..scheme_end].eq_ignore_ascii_case(b"http")
    {
        return ProxySpecOutcome::Unsupported(extract_safe_unsupported_scheme(raw));
    }
    let owned: Vec<u8>;
    let uri_bytes: &[u8] = if find_subslice(trimmed, b"://").is_some() {
        trimmed
    } else {
        owned = [b"http://".as_slice(), trimmed].concat();
        &owned
    };
    let Some(uri) = parse_zig_uri(uri_bytes) else {
        return ProxySpecOutcome::Invalid;
    };
    if !uri.scheme.eq_ignore_ascii_case(b"http") {
        return ProxySpecOutcome::Unsupported(extract_safe_unsupported_scheme(raw));
    }
    let Some(protocol) = Protocol::from_scheme(uri.scheme) else {
        return ProxySpecOutcome::Unsupported(extract_safe_unsupported_scheme(raw));
    };
    if protocol != Protocol::Plain {
        return ProxySpecOutcome::Unsupported(extract_safe_unsupported_scheme(raw));
    }
    let Some(host) = uri_get_host_raw(&uri) else {
        return ProxySpecOutcome::Invalid;
    };
    if host.is_empty() {
        return ProxySpecOutcome::Invalid;
    }
    let has_auth = uri.user.is_some() || uri.password.is_some();
    if has_auth {
        let Ok(user) = decode_uri_component_strict(uri.user) else {
            return ProxySpecOutcome::Invalid;
        };
        let Ok(password) = decode_uri_component_strict(uri.password) else {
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
    ProxySpecOutcome::SupportedHttp {
        host,
        port: uri.port.unwrap_or_else(|| protocol.default_port()),
        has_auth,
    }
}

fn decode_uri_component_strict(component: Option<&[u8]>) -> Result<Vec<u8>, ()> {
    let Some(encoded) = component else {
        return Ok(Vec::new());
    };
    let mut out = Vec::with_capacity(encoded.len());
    let mut i = 0usize;
    while i < encoded.len() {
        if encoded[i] == b'%' {
            if i + 2 >= encoded.len() {
                return Err(());
            }
            let byte = parse_zig_u8(&encoded[i + 1..i + 3], 16).ok_or(())?;
            out.push(byte);
            i += 3;
        } else {
            out.push(encoded[i]);
            i += 1;
        }
    }
    Ok(out)
}

fn strip_ipv6_brackets(host: &[u8]) -> &[u8] {
    if host.len() >= 2 && host[0] == b'[' && host[host.len() - 1] == b']' {
        &host[1..host.len() - 1]
    } else {
        host
    }
}

fn normalize_host(raw: &[u8]) -> &[u8] {
    let mut host = trim_ascii_ws(raw);
    host = strip_ipv6_brackets(host);
    if let Some(stripped) = host.strip_suffix(b".") {
        host = stripped;
    }
    host
}

fn parse_zig_ipv4(buffer: &[u8]) -> Option<[u8; 4]> {
    let mut bytes = [0u8; 4];
    let mut index = 0usize;
    let mut saw_any_digits = false;
    let mut has_zero_prefix = false;
    for &c in buffer {
        match c {
            b'.' => {
                if !saw_any_digits || index == 3 {
                    return None;
                }
                index += 1;
                saw_any_digits = false;
                has_zero_prefix = false;
            }
            b'0'..=b'9' => {
                if c == b'0' && !saw_any_digits {
                    has_zero_prefix = true;
                } else if has_zero_prefix {
                    return None;
                }
                saw_any_digits = true;
                bytes[index] = bytes[index].checked_mul(10)?.checked_add(c - b'0')?;
            }
            _ => return None,
        }
    }
    (index == 3 && saw_any_digits).then_some(bytes)
}

fn parse_zig_ipv6(text: &[u8]) -> Option<[u8; 16]> {
    if text.len() < 2 || text.len() > usize::from(u8::MAX) {
        return None;
    }
    let ip4_prefix = b"::ffff:";
    if text.len() >= ip4_prefix.len() && text[..ip4_prefix.len()].eq_ignore_ascii_case(ip4_prefix) {
        let b = parse_zig_ipv4(&text[ip4_prefix.len()..])?;
        return Some([
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, b[0], b[1], b[2], b[3],
        ]);
    }
    let mut parts = [0u16; 8];
    let mut parts_i = 0usize;
    let mut text_i = 0usize;
    let mut digit_i = 0usize;
    let mut compress_start: Option<usize> = None;

    while text_i < text.len() {
        let c = text[text_i];
        let hex_digit = match c {
            b'0'..=b'9' => Some(u16::from(c - b'0')),
            b'a'..=b'f' => Some(u16::from(c - b'a') + 10),
            b'A'..=b'F' => Some(u16::from(c - b'A') + 10),
            _ => None,
        };
        if let Some(digit) = hex_digit {
            if digit_i == 4 {
                return None;
            }
            parts[parts_i] = parts[parts_i].checked_mul(16)?.checked_add(digit)?;
            digit_i += 1;
            text_i += 1;
            if text_i == text.len() {
                parts_i += 1;
                break;
            }
            continue;
        }
        match c {
            b':' => {
                if digit_i == 0 {
                    if compress_start.is_some() {
                        return None;
                    }
                    if text_i == 0 {
                        text_i += 1;
                        if text.get(text_i) != Some(&b':') {
                            return None;
                        }
                    }
                    compress_start = Some(parts_i);
                    text_i += 1;
                    if text_i == text.len() {
                        break;
                    }
                } else {
                    parts_i += 1;
                    if parts_i == parts.len() {
                        break;
                    }
                    digit_i = 0;
                    text_i += 1;
                    if text_i == text.len() {
                        return None;
                    }
                }
            }
            b'%' => return None,
            _ => return None,
        }
    }

    if text_i != text.len() {
        return None;
    }
    let total_parts = parts.len();
    let remaining = total_parts - parts_i;
    if let Some(s) = compress_start {
        let dest = total_parts - (parts_i - s);
        parts.copy_within(s..parts_i, dest);
        for slot in &mut parts[s..s + remaining] {
            *slot = 0;
        }
    } else if remaining != 0 {
        return None;
    }

    let mut out = [0u8; 16];
    for (idx, part) in parts.into_iter().enumerate() {
        let be = part.to_be_bytes();
        out[idx * 2] = be[0];
        out[idx * 2 + 1] = be[1];
    }
    Some(out)
}

fn parse_ip_literal(text: &[u8]) -> Option<IpLiteral> {
    if let Some(v4) = parse_zig_ipv4(text) {
        return Some(IpLiteral::V4(v4));
    }
    parse_zig_ipv6(text).map(|v6| normalize_ip(IpLiteral::V6(v6)))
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
    is_direct_host_bytes(host_raw.as_bytes())
}

fn is_direct_host_bytes(host_raw: &[u8]) -> bool {
    let host = normalize_host(host_raw);
    if host.is_empty() {
        return false;
    }
    if host.eq_ignore_ascii_case(b"localhost") {
        return true;
    }
    if host.len() >= b".localhost".len()
        && host[host.len() - b".localhost".len()..].eq_ignore_ascii_case(b".localhost")
    {
        return true;
    }
    parse_ip_literal(host).is_some_and(is_direct_address)
}

pub fn should_bypass_no_proxy(host_raw: &str, port: u16, no_proxy: &str) -> bool {
    should_bypass_no_proxy_bytes(host_raw.as_bytes(), port, no_proxy.as_bytes())
}

fn should_bypass_no_proxy_bytes(host_raw: &[u8], port: u16, no_proxy: &[u8]) -> bool {
    let host = normalize_host(host_raw);
    if host.is_empty() {
        return false;
    }
    let host_ip = parse_ip_literal(host).map(normalize_ip);
    for item_raw in no_proxy.split(|&b| b == b',') {
        let item = trim_ascii_ws(item_raw);
        if item.is_empty() {
            continue;
        }
        if item == b"*" {
            return true;
        }
        if let Some(slash) = item.iter().position(|&b| b == b'/') {
            if let (Some((network, bits)), Some(ip)) =
                (parse_cidr(&item[..slash], &item[slash + 1..]), host_ip)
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
        if pattern.starts_with(b"*.") {
            pattern = &pattern[1..];
        }
        if pattern.is_empty() {
            continue;
        }
        if let Some(suffix) = pattern.strip_prefix(b".") {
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
            && host[host.len() - pattern.len() - 1] == b'.'
            && host[host.len() - pattern.len()..].eq_ignore_ascii_case(pattern)
        {
            return true;
        }
    }
    false
}

fn parse_cidr(addr_text: &[u8], bits_text: &[u8]) -> Option<(IpLiteral, u8)> {
    let network = parse_ip_literal(normalize_host(addr_text))?;
    let max_bits: u8 = match network {
        IpLiteral::V4(_) => 32,
        IpLiteral::V6(_) => 128,
    };
    if bits_text.is_empty() || bits_text.len() > 3 {
        return None;
    }
    let bits = parse_zig_u8(bits_text, 10)?;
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

fn split_no_proxy_host_port(raw: &[u8]) -> Option<(&[u8], Option<u16>)> {
    if raw.is_empty() {
        return None;
    }
    if let Some(after_open) = raw.strip_prefix(b"[") {
        let close = after_open.iter().position(|&b| b == b']')?;
        let host = &after_open[..close];
        if host.is_empty() {
            return None;
        }
        let rest = &after_open[close + 1..];
        if rest.is_empty() {
            return Some((host, None));
        }
        let port_bytes = rest.strip_prefix(b":")?;
        let port = parse_zig_u16(port_bytes, 10)?;
        return Some((host, Some(port)));
    }
    if raw.iter().filter(|&&b| b == b':').count() == 1 {
        let colon = raw.iter().position(|&b| b == b':')?;
        let host = &raw[..colon];
        if host.is_empty() {
            return None;
        }
        let port = parse_zig_u16(&raw[colon + 1..], 10)?;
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
