use std::io::Read;
use std::path::Path;
use std::path::PathBuf;

use super::Secret;

pub const FILE_NAME: &str = ".env";
pub const EXAMPLE_FILE_NAME: &str = ".env.example";
pub const PROVIDER_VARIABLE: &str = "METACODES_PROVIDER";
pub const MODEL_VARIABLE: &str = "METACODES_MODEL";
pub const PRESET_VARIABLE: &str = "METACODES_PRESET";
pub const GUIDE_URL: &str = "https://github.com/metask-ai/metacodes/blob/main/doc/LOCAL_CONFIG.md";
pub const MAX_FILE_BYTES: u64 = 64 * 1024;

pub const REQUEST_ADDRESS_VARIABLES: [&str; 5] = [
    "METACODES_BASE_URL",
    "METASK_GATEWAY_URL",
    "METASK_SITE_URL",
    "METACODES_KEY_CHECK_URL",
    "METACODES_KG_URL",
];

pub struct Assignment {
    pub name: String,
    pub value: Secret,
    pub line: u32,
}

impl std::fmt::Debug for Assignment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Assignment")
            .field("name", &self.name)
            .field("line", &self.line)
            .finish_non_exhaustive()
    }
}

#[derive(Debug, Default)]
pub struct Parsed {
    pub assignments: Vec<Assignment>,
    pub malformed: Vec<u32>,
}

pub fn parse(text: &str) -> Parsed {
    let body = text.strip_prefix('\u{feff}').unwrap_or(text);
    let mut out = Parsed::default();
    for (index, raw) in body.split('\n').enumerate() {
        let number = (index + 1) as u32;
        let line = raw.trim_end_matches('\r');
        match parse_line(line) {
            Ok(None) => {}
            Ok(Some((name, value))) => {
                if let Some(existing) = out.assignments.iter_mut().find(|a| a.name == name) {
                    existing.value = value;
                    existing.line = number;
                } else {
                    out.assignments.push(Assignment {
                        name,
                        value,
                        line: number,
                    });
                }
            }
            Err(()) => out.malformed.push(number),
        }
    }
    out
}

fn is_blank(c: char) -> bool {
    c == ' ' || c == '\t'
}

fn is_name(text: &str) -> bool {
    let mut chars = text.chars();
    match chars.next() {
        Some(c) if c.is_ascii_alphabetic() || c == '_' => {}
        _ => return false,
    }
    chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn parse_line(line: &str) -> Result<Option<(String, Secret)>, ()> {
    let mut rest = line.trim_matches(is_blank);
    if rest.is_empty() || rest.starts_with('#') {
        return Ok(None);
    }
    if let Some(after) = rest.strip_prefix("export")
        && after.starts_with(is_blank)
    {
        rest = after.trim_start_matches(is_blank);
    }
    let equals = rest.find('=').ok_or(())?;
    let name = rest[..equals].trim_end_matches(is_blank);
    if !is_name(name) {
        return Err(());
    }
    let after = &rest[equals + 1..];
    let value_start = after.trim_start_matches(is_blank);
    let lead = after.len() > value_start.len();
    let value = if value_start.starts_with('"') {
        double_quoted(value_start)?
    } else if value_start.starts_with('\'') {
        single_quoted(value_start)?
    } else {
        unquoted(value_start, lead).to_string()
    };
    Ok(Some((name.to_string(), Secret::new(value))))
}

fn unquoted(text: &str, after_blank: bool) -> &str {
    let bytes = text.as_bytes();
    for (index, &c) in bytes.iter().enumerate() {
        if c != b'#' {
            continue;
        }
        let blank_before = if index == 0 {
            after_blank
        } else {
            bytes[index - 1] == b' ' || bytes[index - 1] == b'\t'
        };
        if blank_before {
            return text[..index].trim_end_matches(is_blank);
        }
    }
    text.trim_end_matches(is_blank)
}

fn single_quoted(text: &str) -> Result<String, ()> {
    let close = text[1..].find('\'').ok_or(())? + 1;
    expect_trailer(&text[close + 1..])?;
    Ok(text[1..close].to_string())
}

fn double_quoted(text: &str) -> Result<String, ()> {
    let mut out = String::new();
    let mut chars = text[1..].char_indices().peekable();
    while let Some((index, c)) = chars.next() {
        if c == '"' {
            expect_trailer(&text[1 + index + 1..])?;
            return Ok(out);
        }
        if c == '\\'
            && let Some(&(_, next)) = chars.peek()
        {
            let escaped = match next {
                '"' => Some('"'),
                '\\' => Some('\\'),
                'n' => Some('\n'),
                _ => None,
            };
            if let Some(byte) = escaped {
                out.push(byte);
                chars.next();
                continue;
            }
        }
        out.push(c);
    }
    Err(())
}

fn expect_trailer(text: &str) -> Result<(), ()> {
    let trailer = text.trim_start_matches(is_blank);
    if !trailer.is_empty() && !trailer.starts_with('#') {
        return Err(());
    }
    Ok(())
}

pub fn is_request_address(name: &str) -> bool {
    REQUEST_ADDRESS_VARIABLES
        .iter()
        .any(|refused| refused.eq_ignore_ascii_case(name))
        || name.to_ascii_uppercase().ends_with("_URL")
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AllowKey {
    pub name: String,
    pub provider: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Allowlist {
    pub keys: Vec<AllowKey>,
    pub others: Vec<String>,
}

impl Allowlist {
    pub fn accepts(&self, name: &str) -> bool {
        if is_request_address(name) {
            return false;
        }
        if name == PROVIDER_VARIABLE || name == MODEL_VARIABLE || name == PRESET_VARIABLE {
            return true;
        }
        self.keys.iter().any(|k| k.name == name) || self.others.iter().any(|o| o == name)
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Status {
    NoStateRoot,
    #[default]
    Absent,
    Read,
    Unreadable,
    NotAFile,
    TooLarge,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IgnoredReason {
    RequestAddress,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ignored {
    pub name: String,
    pub reason: IgnoredReason,
}

#[derive(Debug, Default)]
pub struct Loaded {
    pub path: PathBuf,
    pub status: Status,
    pub accepted: Vec<Assignment>,
    pub ignored: Vec<Ignored>,
    pub malformed: Vec<u32>,
    pub key_providers: Vec<String>,
    pub permissions: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Choice {
    None,
    Provider { name: String, named: bool },
    Several(Vec<String>),
}

impl Loaded {
    pub fn get(&self, name: &str) -> Option<&str> {
        self.accepted
            .iter()
            .find(|a| a.name == name)
            .map(|a| a.value.expose())
    }

    pub fn choice(&self) -> Choice {
        if let Some(name) = self.get(PROVIDER_VARIABLE) {
            return Choice::Provider {
                name: name.to_string(),
                named: true,
            };
        }
        match self.key_providers.as_slice() {
            [] => Choice::None,
            [only] => Choice::Provider {
                name: only.clone(),
                named: false,
            },
            several => Choice::Several(several.to_vec()),
        }
    }

    pub fn shared_with_others(&self) -> bool {
        self.permissions.is_some_and(|mode| mode & 0o077 != 0)
    }

    pub fn ignored_summary(&self) -> Option<String> {
        if self.ignored.is_empty() && self.malformed.is_empty() {
            return None;
        }
        let mut out = format!("{}: ignored ", self.path.display());
        let mut parts = 0;
        for reason in [IgnoredReason::RequestAddress, IgnoredReason::Unknown] {
            let names: Vec<&str> = self
                .ignored
                .iter()
                .filter(|e| e.reason == reason)
                .map(|e| e.name.as_str())
                .collect();
            if names.is_empty() {
                continue;
            }
            if parts > 0 {
                out.push_str("; ");
            }
            out.push_str(&names.join(", "));
            parts += 1;
            out.push_str(match reason {
                IgnoredReason::RequestAddress => {
                    " (a request address is never read from it: a custom endpoint goes in config.json custom_providers)"
                }
                IgnoredReason::Unknown => " (not a name it sets)",
            });
        }
        if !self.malformed.is_empty() {
            if parts > 0 {
                out.push_str("; ");
            }
            out.push_str(if self.malformed.len() == 1 {
                "line "
            } else {
                "lines "
            });
            let numbers: Vec<String> = self.malformed.iter().map(u32::to_string).collect();
            out.push_str(&numbers.join(", "));
            out.push_str(" (not NAME=value)");
        }
        out.push_str(&format!(". The names it reads: {GUIDE_URL}"));
        Some(out)
    }
}

pub fn path_in(state_root: &Path) -> PathBuf {
    state_root.join(FILE_NAME)
}

pub fn load(state_root: Option<&Path>, allowlist: &Allowlist) -> Loaded {
    let Some(root) = state_root.filter(|r| !r.as_os_str().is_empty()) else {
        return Loaded {
            status: Status::NoStateRoot,
            ..Loaded::default()
        };
    };
    let mut loaded = Loaded {
        path: path_in(root),
        ..Loaded::default()
    };
    let mut bytes = match read_bounded(&loaded.path) {
        Ok((bytes, mode)) => {
            loaded.permissions = mode;
            bytes
        }
        Err(status) => {
            loaded.status = status;
            return loaded;
        }
    };
    loaded.status = Status::Read;
    let text = Secret::new(String::from_utf8_lossy(&bytes).into_owned());
    bytes.fill(0);
    let mut parsed = parse(text.expose());
    loaded.malformed.append(&mut parsed.malformed);
    for entry in parsed.assignments {
        if entry.value.is_empty() {
            continue;
        }
        let reason = if is_request_address(&entry.name) {
            Some(IgnoredReason::RequestAddress)
        } else if !allowlist.accepts(&entry.name) {
            Some(IgnoredReason::Unknown)
        } else {
            None
        };
        if let Some(why) = reason {
            if !reportable_name(&entry.name) {
                loaded.malformed.push(entry.line);
                continue;
            }
            loaded.ignored.push(Ignored {
                name: entry.name,
                reason: why,
            });
            continue;
        }
        for key in &allowlist.keys {
            if key.name == entry.name && !loaded.key_providers.contains(&key.provider) {
                loaded.key_providers.push(key.provider.clone());
            }
        }
        loaded.accepted.push(entry);
    }
    loaded.key_providers.sort();
    loaded.malformed.sort_unstable();
    loaded
}

fn reportable_name(name: &str) -> bool {
    !name.is_empty()
        && name
            .chars()
            .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_')
}

fn read_bounded(path: &Path) -> Result<(Vec<u8>, Option<u32>), Status> {
    let meta = match std::fs::metadata(path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Err(Status::Absent),
        Err(_) => return Err(Status::Unreadable),
    };
    if !meta.is_file() {
        return Err(Status::NotAFile);
    }
    if meta.len() > MAX_FILE_BYTES {
        return Err(Status::TooLarge);
    }
    let mode = permissions_of(&meta);
    let mut file = std::fs::File::open(path).map_err(|_| Status::Unreadable)?;
    let mut bytes = Vec::new();
    file.by_ref()
        .take(MAX_FILE_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| Status::Unreadable)?;
    if bytes.len() as u64 > MAX_FILE_BYTES {
        bytes.fill(0);
        return Err(Status::TooLarge);
    }
    Ok((bytes, mode))
}

#[cfg(unix)]
fn permissions_of(meta: &std::fs::Metadata) -> Option<u32> {
    use std::os::unix::fs::PermissionsExt;
    Some(meta.permissions().mode() & 0o777)
}

#[cfg(not(unix))]
fn permissions_of(_: &std::fs::Metadata) -> Option<u32> {
    None
}
