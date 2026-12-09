use std::io::Read;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::process::Child;
use std::process::Command;
use std::process::ExitStatus;
use std::process::Stdio;
use std::time::Duration;

use serde_json::Value;

pub const PROVIDER: &str = "openrouter";
pub const DISPLAY_NAME: &str = "OpenRouter";
pub const ORIGIN_ENV: &str = "METACODES_OPENROUTER_URL";
pub const DEFAULT_ORIGIN: &str = "https://openrouter.ai";
pub const LISTING_PATH: &str = "/api/v1/models/user";
pub const DEFAULT_KEY_ENV: &str = "OPENROUTER_API_KEY";
pub const STALE_SECONDS: i64 = 24 * 60 * 60;
pub const SCHEMA_VERSION: u64 = 1;
pub const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_DOCUMENT_BYTES: usize = 8 * 1024 * 1024;
pub const STALL_SECONDS: u64 = 60;
pub const RETRY_PAUSE: Duration = Duration::from_secs(2);
const CACHE_NAME: &str = "openrouter-listing";
const CHAT_COMPLETIONS: &str = "/api/v1/chat/completions";
const STATUS_TAIL: usize = 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Failure {
    Connection,
    Interrupted,
    Refused,
    Busy,
    ServerError,
    NotAList,
    TooLarge,
    Stalled,
    Other,
}

impl Failure {
    pub fn text(self) -> &'static str {
        match self {
            Failure::Connection => "no connection",
            Failure::Interrupted => "answer cut off",
            Failure::Refused => "key refused",
            Failure::Busy => "rate limited",
            Failure::ServerError => "server error",
            Failure::NotAList => "not a model list",
            Failure::TooLarge => "list too large",
            Failure::Stalled => "no data for 60 s",
            Failure::Other => "unexpected error",
        }
    }

    pub fn transient(self) -> bool {
        matches!(self, Failure::Connection | Failure::Interrupted)
    }

    pub fn retryable(self) -> bool {
        self != Failure::Refused
    }

    pub fn of_status(status: u16) -> Option<Failure> {
        match status {
            200..=299 => None,
            401 | 403 => Some(Failure::Refused),
            429 => Some(Failure::Busy),
            _ => Some(Failure::ServerError),
        }
    }

    pub fn of_curl_exit(code: i32) -> Failure {
        match code {
            28 => Failure::Stalled,
            16 | 18 | 52 | 56 | 92 => Failure::Interrupted,
            63 => Failure::TooLarge,
            5 | 6 | 7 | 35 | 51 | 53 | 54 | 55 | 58 | 59 | 60 | 77 | 83 | 90 | 91 => {
                Failure::Connection
            }
            _ => Failure::Other,
        }
    }
}

#[derive(Debug)]
pub enum Fault {
    Spawn(std::io::Error),
    Config(std::io::Error),
    Read(std::io::Error),
    Wait(std::io::Error),
    Exit(ExitStatus),
    TooLarge,
    Answer(Failure),
}

impl Fault {
    pub fn failure(&self) -> Failure {
        match self {
            Fault::Spawn(_) | Fault::Config(_) | Fault::Wait(_) => Failure::Other,
            Fault::Read(_) => Failure::Interrupted,
            Fault::Exit(status) => status.code().map_or(Failure::Other, Failure::of_curl_exit),
            Fault::TooLarge => Failure::TooLarge,
            Fault::Answer(failure) => *failure,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kept {
    None,
    Stale,
    Fresh,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum When {
    Always,
    MissingOrStale,
}

pub fn origin_accepted(text: &str) -> bool {
    let (https, rest) = if let Some(rest) = text.strip_prefix("https://") {
        (true, rest)
    } else if let Some(rest) = text.strip_prefix("http://") {
        (false, rest)
    } else {
        return false;
    };
    if rest.is_empty() || rest.contains(['/', '?', '#', '@']) {
        return false;
    }
    if https {
        return true;
    }
    let host = if rest.starts_with("[::1]") {
        &rest[.."[::1]".len()]
    } else {
        &rest[..rest.find(':').unwrap_or(rest.len())]
    };
    if host.len() != rest.len() && rest.as_bytes()[host.len()] != b':' {
        return false;
    }
    matches!(host, "127.0.0.1" | "localhost" | "[::1]")
}

pub fn origin_from(raw: Option<&str>) -> String {
    let Some(raw) = raw else {
        return DEFAULT_ORIGIN.to_string();
    };
    let text = raw.trim_end_matches('/');
    if origin_accepted(text) {
        text.to_string()
    } else {
        DEFAULT_ORIGIN.to_string()
    }
}

pub fn listing_url_from(raw_origin: Option<&str>) -> String {
    format!("{}{LISTING_PATH}", origin_from(raw_origin))
}

pub fn listing_url() -> String {
    let raw = std::env::var(ORIGIN_ENV).ok();
    listing_url_from(raw.as_deref())
}

pub fn cache_path(state_root: &Path, url: &str) -> PathBuf {
    let mut input = Vec::with_capacity(url.len() + CACHE_NAME.len() + 2);
    input.extend_from_slice(url.as_bytes());
    input.push(0);
    input.extend_from_slice(CACHE_NAME.as_bytes());
    input.push(0);
    let digest = sha256(&input);
    let hex: String = digest[..16].iter().map(|b| format!("{b:02x}")).collect();
    state_root
        .join("cache")
        .join("models")
        .join(format!("{hex}.json"))
}

fn kept_body(state_root: &Path, url: &str, now: i64, ttl: i64) -> Option<String> {
    let path = cache_path(state_root, url);
    let file = std::fs::File::open(path).ok()?;
    let mut bytes = Vec::new();
    file.take(MAX_FILE_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() > MAX_FILE_BYTES {
        return None;
    }
    let envelope: Value = serde_json::from_slice(&bytes).ok()?;
    if envelope.get("schema_version").and_then(Value::as_u64) != Some(SCHEMA_VERSION) {
        return None;
    }
    if envelope.get("base_url").and_then(Value::as_str) != Some(url) {
        return None;
    }
    let fetched_at = envelope.get("fetched_at").and_then(Value::as_i64)?;
    let age = now.checked_sub(fetched_at)?;
    if age < 0 || age > ttl {
        return None;
    }
    envelope
        .get("body")
        .and_then(Value::as_str)
        .map(str::to_string)
}

pub fn kept(state_root: &Path, url: &str, now: i64) -> Kept {
    if kept_body(state_root, url, now, i64::from(i32::MAX)).is_none() {
        return Kept::None;
    }
    if kept_body(state_root, url, now, STALE_SECONDS).is_none() {
        return Kept::Stale;
    }
    Kept::Fresh
}

pub fn kept_listing(state_root: &Path, url: &str, now: i64) -> Option<String> {
    kept_body(state_root, url, now, i64::from(i32::MAX))
}

pub fn store(state_root: &Path, url: &str, body: &str, now: i64) -> std::io::Result<()> {
    let bytes = serde_json::to_vec(&serde_json::json!({
        "schema_version": SCHEMA_VERSION,
        "fetched_at": now,
        "base_url": url,
        "body": body,
    }))
    .map_err(std::io::Error::other)?;
    if bytes.len() > MAX_FILE_BYTES {
        return Err(std::io::Error::other("the listing is too large to keep"));
    }
    let path = cache_path(state_root, url);
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let mut tmp_name = path.as_os_str().to_owned();
    tmp_name.push(format!(".{}.tmp", nonce_hex()));
    let tmp = PathBuf::from(tmp_name);
    let written = (|| {
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&tmp)?;
        file.write_all(&bytes)?;
        drop(file);
        std::fs::rename(&tmp, &path)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    written
}

fn nonce_hex() -> String {
    use std::hash::BuildHasher;
    use std::hash::Hasher;
    let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
    hasher.write_u32(std::process::id());
    if let Ok(since) = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH) {
        hasher.write_u128(since.as_nanos());
    }
    format!("{:016x}", hasher.finish())
}

fn lists_string(value: Option<&Value>, wanted: &str) -> bool {
    value
        .and_then(Value::as_array)
        .is_some_and(|list| list.iter().any(|item| item.as_str() == Some(wanted)))
}

fn push_field(out: &mut String, first: &mut bool, name: &str, value: &Value) {
    if !*first {
        out.push(',');
    }
    *first = false;
    out.push_str(&Value::from(name).to_string());
    out.push(':');
    out.push_str(&value.to_string());
}

fn push_nested(out: &mut String, first: &mut bool, outer: &str, inner: &str, value: &Value) {
    if !*first {
        out.push(',');
    }
    *first = false;
    out.push_str(&Value::from(outer).to_string());
    out.push_str(":{");
    out.push_str(&Value::from(inner).to_string());
    out.push(':');
    out.push_str(&value.to_string());
    out.push('}');
}

pub fn trim(body: &[u8]) -> Result<(String, usize), Failure> {
    let root: Value = serde_json::from_slice(body).map_err(|_| Failure::NotAList)?;
    let data = root
        .as_object()
        .and_then(|o| o.get("data"))
        .and_then(Value::as_array)
        .ok_or(Failure::NotAList)?;
    let mut out = String::from("{\"data\":[");
    let mut kept = 0usize;
    for item in data {
        let Some(model) = item.as_object() else {
            continue;
        };
        if !model.get("id").is_some_and(Value::is_string) {
            continue;
        }
        if !lists_string(model.get("supported_parameters"), "tools") {
            continue;
        }
        if let Some(paths) = model.get("endpoints")
            && paths.is_array()
            && !lists_string(Some(paths), CHAT_COMPLETIONS)
        {
            continue;
        }
        if kept > 0 {
            out.push(',');
        }
        kept += 1;
        out.push('{');
        let mut first = true;
        for field in [
            "id",
            "name",
            "context_length",
            "pricing",
            "supported_parameters",
        ] {
            if let Some(value) = model.get(field) {
                push_field(&mut out, &mut first, field, value);
            }
        }
        if let Some(max) = model
            .get("top_provider")
            .and_then(Value::as_object)
            .and_then(|top| top.get("max_completion_tokens"))
        {
            push_nested(
                &mut out,
                &mut first,
                "top_provider",
                "max_completion_tokens",
                max,
            );
        }
        if let Some(modalities) = model
            .get("architecture")
            .and_then(Value::as_object)
            .and_then(|a| a.get("input_modalities"))
        {
            push_nested(
                &mut out,
                &mut first,
                "architecture",
                "input_modalities",
                modalities,
            );
        }
        out.push('}');
    }
    out.push_str("]}");
    if kept == 0 {
        return Err(Failure::NotAList);
    }
    Ok((out, kept))
}

fn curl_quoted(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for c in text.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' | '\r' => {}
            _ => out.push(c),
        }
    }
    out.push('"');
    out
}

pub fn curl_config(url: &str, key: &str) -> String {
    format!(
        "url = {}\nheader = {}\nwrite-out = {}\n",
        curl_quoted(url),
        curl_quoted(&format!("Authorization: Bearer {key}")),
        curl_quoted("\\n%{http_code}"),
    )
}

pub fn read_answer(output: &[u8]) -> Result<&[u8], Failure> {
    let Some(split) = output.iter().rposition(|&b| b == b'\n') else {
        return Err(Failure::Other);
    };
    let tail = &output[split + 1..];
    if tail.is_empty() || tail.len() > STATUS_TAIL {
        return Err(Failure::Other);
    }
    let status: u16 = std::str::from_utf8(tail)
        .ok()
        .and_then(|s| s.parse().ok())
        .ok_or(Failure::Other)?;
    if status == 0 {
        return Err(Failure::Connection);
    }
    if let Some(failure) = Failure::of_status(status) {
        return Err(failure);
    }
    Ok(&output[..split])
}

pub type Spawn = fn(&mut Command) -> std::io::Result<Child>;

pub fn fetch_once(spawn: Spawn, program: &str, url: &str, key: &str) -> Result<Vec<u8>, Fault> {
    let mut command = Command::new(program);
    command
        .args([
            "--silent",
            "--globoff",
            "--proto",
            "=https,http",
            "--connect-timeout",
            "30",
            "--speed-limit",
            "1",
            "--speed-time",
            &STALL_SECONDS.to_string(),
            "--config",
            "-",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut child = spawn(&mut command).map_err(Fault::Spawn)?;
    let config = curl_config(url, key);
    let wrote = match child.stdin.take() {
        Some(mut stdin) => stdin.write_all(config.as_bytes()),
        None => Err(std::io::ErrorKind::BrokenPipe.into()),
    };
    drop(config);
    if let Err(err) = wrote {
        let _ = child.kill();
        let _ = child.wait();
        return Err(Fault::Config(err));
    }
    let mut output = Vec::new();
    let limit = (MAX_DOCUMENT_BYTES + STATUS_TAIL + 1) as u64;
    let read = match child.stdout.take() {
        Some(stdout) => stdout.take(limit + 1).read_to_end(&mut output),
        None => Err(std::io::ErrorKind::BrokenPipe.into()),
    };
    if output.len() as u64 > limit {
        let _ = child.kill();
        let _ = child.wait();
        return Err(Fault::TooLarge);
    }
    let status = child.wait().map_err(Fault::Wait)?;
    read.map_err(Fault::Read)?;
    if !status.success() {
        return Err(Fault::Exit(status));
    }
    read_answer(&output)
        .map(<[u8]>::to_vec)
        .map_err(Fault::Answer)
}

pub fn refresh(
    spawn: Spawn,
    program: &str,
    state_root: &Path,
    url: &str,
    key: &str,
    pause: Duration,
    now: impl Fn() -> i64,
) -> Result<usize, Fault> {
    let body = match fetch_once(spawn, program, url, key) {
        Err(fault) if fault.failure().transient() => {
            std::thread::sleep(pause);
            fetch_once(spawn, program, url, key)?
        }
        other => other?,
    };
    let (trimmed, count) = trim(&body).map_err(Fault::Answer)?;
    let _ = store(state_root, url, &trimmed, now());
    Ok(count)
}

pub const CURL: &str = "curl";

const K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

pub fn sha256(input: &[u8]) -> [u8; 32] {
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let mut message = input.to_vec();
    let bits = (input.len() as u64).wrapping_mul(8);
    message.push(0x80);
    while message.len() % 64 != 56 {
        message.push(0);
    }
    message.extend_from_slice(&bits.to_be_bytes());
    for block in message.as_chunks::<64>().0 {
        let mut w = [0u32; 64];
        for (i, word) in block.as_chunks::<4>().0.iter().enumerate() {
            w[i] = u32::from_be_bytes(*word);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ (!e & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (slot, add) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *slot = slot.wrapping_add(add);
        }
    }
    let mut out = [0u8; 32];
    for (chunk, word) in out.as_chunks_mut::<4>().0.iter_mut().zip(h) {
        chunk.copy_from_slice(&word.to_be_bytes());
    }
    out
}
