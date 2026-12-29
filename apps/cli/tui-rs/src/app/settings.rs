use std::collections::HashSet;
use std::fmt;
use std::fs;
use std::io;
use std::path::Path;
use std::path::PathBuf;

use serde::Deserialize;
use serde::de::MapAccess;
use serde::de::Visitor;
use serde_json::value::RawValue;

pub use crate::kernel::PermissionRules as Rules;
use crate::transcript::tool_card::printable_text;

pub const MAX_RULES: usize = 1024;
pub const MAX_RULE_BYTES: usize = 64 * 1024;
pub const MAX_TOTAL_BYTES: usize = 1024 * 1024;

const RULE_PREVIEW_COLS: usize = 48;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Startup {
    pub mode: &'static str,
    pub notices: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PermissionPlaces {
    pub managed: Option<PathBuf>,
    pub home: Option<PathBuf>,
    pub project_root: Option<PathBuf>,
    pub cli: CliPermissions,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CliPermissions {
    pub settings: Option<PathBuf>,
    pub allow: Vec<String>,
    pub deny: Vec<String>,
}

impl CliPermissions {
    pub fn add_allowed(&mut self, csv: &str) {
        push_csv(&mut self.allow, csv);
    }

    pub fn add_disallowed(&mut self, csv: &str) {
        push_csv(&mut self.deny, csv);
    }
}

fn push_csv(into: &mut Vec<String>, csv: &str) {
    for rule in csv.split(',') {
        let rule = rule.trim_matches([' ', '\t']);
        if !rule.is_empty() && !into.iter().any(|r| r == rule) {
            into.push(rule.to_string());
        }
    }
}

pub fn managed_settings_path() -> Option<PathBuf> {
    if cfg!(target_os = "macos") {
        Some(PathBuf::from(
            "/Library/Application Support/ClaudeCode/managed-settings.json",
        ))
    } else if cfg!(target_os = "linux") {
        Some(PathBuf::from("/etc/claude-code/managed-settings.json"))
    } else {
        None
    }
}

impl PermissionPlaces {
    pub fn discover(cwd: &Path, home: Option<PathBuf>) -> Self {
        Self {
            managed: managed_settings_path(),
            home: home.filter(|h| !h.as_os_str().is_empty()),
            project_root: project_root(cwd),
            cli: CliPermissions::default(),
        }
    }

    pub fn with_cli(mut self, cli: CliPermissions) -> Self {
        self.cli = cli;
        self
    }

    pub fn always_comes_back(&self) -> bool {
        self.home.is_some() && self.project_root.is_some()
    }

    pub fn files(&self) -> Vec<PathBuf> {
        let mut out = Vec::new();
        if let Some(path) = &self.managed {
            out.push(path.clone());
        }
        if let Some(path) = &self.cli.settings {
            out.push(path.clone());
        }
        if let Some(root) = &self.project_root {
            out.push(root.join(".claude").join("settings.local.json"));
            out.push(root.join(".claude").join("settings.json"));
        }
        if let Some(home) = &self.home {
            out.push(home.join(".claude").join("settings.json"));
        }
        out
    }

    pub fn write_target(&self) -> Option<PathBuf> {
        match (&self.project_root, &self.home) {
            (Some(root), _) => Some(root.join(".claude").join("settings.local.json")),
            (None, Some(home)) => Some(home.join(".claude").join("settings.json")),
            (None, None) => None,
        }
    }

    pub fn load(&self) -> Rules {
        let mut rules = Rules::default();
        for rule in &self.cli.allow {
            if !rules.allow.contains(rule) {
                rules.allow.push(rule.clone());
            }
        }
        for rule in &self.cli.deny {
            if !rules.deny.contains(rule) {
                rules.deny.push(rule.clone());
            }
        }
        for path in self.files() {
            if let Ok(text) = fs::read_to_string(&path) {
                merge_layer(&mut rules, &text);
            }
        }
        rules
    }

    pub fn load_checked(&self) -> Result<Rules, String> {
        let mut checked = CheckedRules::default();
        for (idx, rule) in self.cli.allow.iter().enumerate() {
            let location = format!("--allowedTools rule #{}", idx + 1);
            checked.push(RuleList::Allow, &location, rule)?;
        }
        for (idx, rule) in self.cli.deny.iter().enumerate() {
            let location = format!("--disallowedTools rule #{}", idx + 1);
            checked.push(RuleList::Deny, &location, rule)?;
        }
        for path in self.files() {
            let Ok(text) = fs::read_to_string(&path) else {
                continue;
            };
            let Ok(layer) = serde_json::from_str::<Layer>(&text) else {
                continue;
            };
            let Some(p) = layer.permissions else {
                continue;
            };
            let source = single_line_printable(&path.display().to_string());
            for (list, values) in [
                (RuleList::Allow, p.allow),
                (RuleList::Ask, p.ask),
                (RuleList::Deny, p.deny),
            ] {
                for (idx, v) in values.into_iter().enumerate() {
                    if let Some(s) = v.as_str()
                        && !s.is_empty()
                    {
                        let location =
                            format!("{source}: permissions.{} rule #{}", list.name(), idx + 1);
                        checked.push(list, &location, s)?;
                    }
                }
            }
        }
        Ok(checked.rules)
    }
}

#[derive(Clone, Copy)]
enum RuleList {
    Allow,
    Ask,
    Deny,
}

impl RuleList {
    fn name(self) -> &'static str {
        match self {
            Self::Allow => "allow",
            Self::Ask => "ask",
            Self::Deny => "deny",
        }
    }
}

#[derive(Default)]
struct CheckedRules {
    rules: Rules,
    count: usize,
    total_bytes: usize,
}

impl CheckedRules {
    fn push(&mut self, list: RuleList, location: &str, rule: &str) -> Result<(), String> {
        let target = match list {
            RuleList::Allow => &mut self.rules.allow,
            RuleList::Ask => &mut self.rules.ask,
            RuleList::Deny => &mut self.rules.deny,
        };
        if target.iter().any(|existing| existing == rule) {
            return Ok(());
        }
        if rule.is_empty() {
            return Err(format!("{location} is empty"));
        }
        if rule.len() > MAX_RULE_BYTES {
            return Err(format!(
                "{location} (\"{}\") is {} bytes, exceeding the {MAX_RULE_BYTES}-byte limit",
                rule_preview(rule),
                rule.len()
            ));
        }
        let next_count = self.count + 1;
        if next_count > MAX_RULES {
            return Err(format!(
                "{location} (\"{}\") exceeds the {MAX_RULES}-rule limit",
                rule_preview(rule)
            ));
        }
        let next_bytes = self.total_bytes.saturating_add(rule.len());
        if next_bytes > MAX_TOTAL_BYTES {
            return Err(format!(
                "{location} (\"{}\") brings total permission rules to {next_bytes} bytes, exceeding the {MAX_TOTAL_BYTES}-byte limit",
                rule_preview(rule)
            ));
        }
        target.push(rule.to_string());
        self.count = next_count;
        self.total_bytes = next_bytes;
        Ok(())
    }
}

fn single_line_printable(text: &str) -> String {
    printable_text(text).replace(['\n', '\t'], "\u{FFFD}")
}

fn rule_preview(rule: &str) -> String {
    let mut prefix = String::new();
    let mut clipped = false;
    for (idx, ch) in rule.chars().enumerate() {
        if idx >= RULE_PREVIEW_COLS * 2 {
            clipped = true;
            break;
        }
        prefix.push(ch);
    }
    let clean = single_line_printable(&prefix);
    let shown = crate::text::truncate_to_width(&clean, RULE_PREVIEW_COLS);
    if clipped || shown.len() < clean.len() {
        format!("{shown}…")
    } else {
        shown.to_string()
    }
}

pub fn project_root(cwd: &Path) -> Option<PathBuf> {
    let mut dir = Some(cwd);
    while let Some(d) = dir {
        if d.join(".git").exists() {
            return Some(d.to_path_buf());
        }
        dir = d.parent();
    }
    None
}

#[derive(Deserialize, Default)]
struct Layer {
    #[serde(default)]
    permissions: Option<LayerPermissions>,
}

#[derive(Deserialize, Default)]
struct LayerPermissions {
    #[serde(default)]
    allow: Vec<serde_json::Value>,
    #[serde(default)]
    ask: Vec<serde_json::Value>,
    #[serde(default)]
    deny: Vec<serde_json::Value>,
}

fn merge_layer(rules: &mut Rules, text: &str) {
    let Ok(layer) = serde_json::from_str::<Layer>(text) else {
        return;
    };
    let Some(p) = layer.permissions else {
        return;
    };
    let take = |list: Vec<serde_json::Value>, into: &mut Vec<String>| {
        for v in list {
            if let Some(s) = v.as_str()
                && !s.is_empty()
                && !into.iter().any(|r| r == s)
            {
                into.push(s.to_string());
            }
        }
    };
    take(p.allow, &mut rules.allow);
    take(p.ask, &mut rules.ask);
    take(p.deny, &mut rules.deny);
}

struct Ordered(Vec<(String, Box<RawValue>)>);

impl<'de> Deserialize<'de> for Ordered {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct V;
        impl<'de> Visitor<'de> for V {
            type Value = Ordered;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a JSON object")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Ordered, A::Error> {
                let mut out = Vec::new();
                while let Some((k, v)) = map.next_entry::<String, Box<RawValue>>()? {
                    out.push((k, v));
                }
                Ok(Ordered(out))
            }
        }
        d.deserialize_map(V)
    }
}

fn quoted(text: &str) -> String {
    serde_json::to_string(text).unwrap_or_else(|_| "\"\"".to_string())
}

fn with_rule(allow: Option<&RawValue>, rule: &str) -> String {
    let existing: Vec<Box<RawValue>> = allow
        .and_then(|raw| serde_json::from_str(raw.get()).ok())
        .unwrap_or_default();
    let present = existing
        .iter()
        .any(|v| serde_json::from_str::<String>(v.get()).ok().as_deref() == Some(rule));
    let mut items: Vec<String> = existing.iter().map(|v| v.get().to_string()).collect();
    if !present {
        items.push(quoted(rule));
    }
    format!("[{}]", items.join(","))
}

fn permissions_with_rule(perms: &RawValue, rule: &str) -> String {
    let Ok(Ordered(entries)) = serde_json::from_str::<Ordered>(perms.get()) else {
        return format!("{{\"allow\":[{}]}}", quoted(rule));
    };
    let mut parts = Vec::new();
    let mut saw_allow = false;
    for (k, v) in &entries {
        let value = if k == "allow" {
            saw_allow = true;
            with_rule(Some(v), rule)
        } else {
            v.get().to_string()
        };
        parts.push(format!("{}:{}", quoted(k), value));
    }
    if !saw_allow {
        parts.push(format!("\"allow\":{}", with_rule(None, rule)));
    }
    format!("{{{}}}", parts.join(","))
}

pub fn rewrite_with_allow(existing: Option<&str>, rule: &str) -> Result<String, String> {
    let Some(text) = existing else {
        return Ok(format!(
            "{{\"permissions\":{{\"allow\":[{}]}}}}\n",
            quoted(rule)
        ));
    };
    let Ordered(entries) =
        serde_json::from_str::<Ordered>(text).map_err(|_| "MalformedSettings".to_string())?;
    let mut parts = Vec::new();
    let mut saw = false;
    for (k, v) in &entries {
        let value = if k == "permissions" {
            saw = true;
            permissions_with_rule(v, rule)
        } else {
            v.get().to_string()
        };
        parts.push(format!("{}:{}", quoted(k), value));
    }
    if !saw {
        parts.push(format!("\"permissions\":{{\"allow\":[{}]}}", quoted(rule)));
    }
    Ok(format!("{{{}}}\n", parts.join(",")))
}

pub fn add_allow_rule(places: &PermissionPlaces, rule: &str) -> io::Result<PathBuf> {
    let path = places
        .write_target()
        .ok_or_else(|| io::Error::other("NoTargetPath"))?;
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let old = match fs::read_to_string(&path) {
        Ok(text) => Some(text),
        Err(err) if err.kind() == io::ErrorKind::NotFound => None,
        Err(err) => return Err(err),
    };
    let new = rewrite_with_allow(old.as_deref(), rule).map_err(io::Error::other)?;
    fs::write(&path, new)?;
    Ok(path)
}

pub fn merged(places: &PermissionPlaces, session: &Rules) -> Rules {
    let mut rules = places.load();
    for (from, into) in [
        (&session.allow, &mut rules.allow),
        (&session.ask, &mut rules.ask),
        (&session.deny, &mut rules.deny),
    ] {
        for rule in from {
            if !into.iter().any(|r| r == rule) {
                into.push(rule.clone());
            }
        }
    }
    rules
}

#[derive(Debug, Default, Deserialize)]
struct ReportPermissions {
    #[serde(default)]
    allow: Vec<serde_json::Value>,
    #[serde(default)]
    ask: Vec<serde_json::Value>,
    #[serde(default)]
    deny: Vec<serde_json::Value>,
    #[serde(default, rename = "additionalDirectories")]
    additional_directories: Vec<serde_json::Value>,
    #[serde(
        default,
        rename = "disableBypassPermissionsMode",
        deserialize_with = "present_value"
    )]
    disable_bypass: Option<serde_json::Value>,
    #[serde(
        default,
        rename = "disableAutoMode",
        deserialize_with = "present_value"
    )]
    disable_auto: Option<serde_json::Value>,
    #[serde(default, rename = "defaultMode", deserialize_with = "present_value")]
    default_mode: Option<serde_json::Value>,
}

fn present_value<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<serde_json::Value>, D::Error> {
    serde_json::Value::deserialize(deserializer).map(Some)
}

enum LayerRead {
    Missing,
    Broken,
    Parsed(ReportPermissions),
}

fn read_layer(path: &Path) -> LayerRead {
    let text = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return LayerRead::Missing,
        Err(_) => return LayerRead::Broken,
    };
    match serde_json::from_str::<ReportLayer>(&text) {
        Ok(layer) => LayerRead::Parsed(layer.permissions.unwrap_or_default()),
        Err(_) => LayerRead::Broken,
    }
}

fn broken_layer() -> ReportPermissions {
    ReportPermissions {
        default_mode: Some(serde_json::Value::String("default".into())),
        disable_bypass: Some(serde_json::Value::Bool(true)),
        disable_auto: Some(serde_json::Value::Bool(true)),
        ..Default::default()
    }
}

#[derive(Debug, Default, Deserialize)]
struct ReportLayer {
    #[serde(default)]
    permissions: Option<ReportPermissions>,
}

fn strings(values: &[serde_json::Value]) -> Vec<&str> {
    values.iter().filter_map(|v| v.as_str()).collect()
}

fn disables(value: Option<&serde_json::Value>) -> bool {
    value.is_some_and(|v| v.as_bool() != Some(false))
}

fn read_source(source: &str, path: &Path) -> LayerRead {
    match read_layer(path) {
        LayerRead::Missing if source == "cli" => LayerRead::Broken,
        read => read,
    }
}

impl PermissionPlaces {
    fn report_layers(&self) -> Vec<ReportPermissions> {
        self.layer_files()
            .into_iter()
            .filter_map(|(source, path)| match read_source(source, &path) {
                LayerRead::Missing => None,
                LayerRead::Broken => Some(broken_layer()),
                LayerRead::Parsed(permissions) => Some(permissions),
            })
            .collect()
    }

    pub fn broken_settings_files(&self) -> Vec<PathBuf> {
        self.layer_files()
            .into_iter()
            .filter(|(source, path)| matches!(read_source(source, path), LayerRead::Broken))
            .map(|(_, path)| path)
            .collect()
    }

    fn any_layer(&self, flag: fn(&ReportPermissions) -> Option<&serde_json::Value>) -> bool {
        self.report_layers().iter().any(|p| disables(flag(p)))
    }

    pub fn bypass_disabled(&self) -> bool {
        self.any_layer(|p| p.disable_bypass.as_ref())
    }

    pub fn auto_disabled(&self) -> bool {
        self.any_layer(|p| p.disable_auto.as_ref()) || self.bypass_disabled()
    }

    pub fn startup(&self, explicit: Option<&str>) -> Startup {
        let mut notices: Vec<String> = self
            .broken_settings_files()
            .iter()
            .map(|path| {
                format!(
                    "settings file {} cannot be read or parsed: starting in default, and {} and {} are off",
                    path.display(),
                    crate::permission_mode::title("bypassPermissions"),
                    crate::permission_mode::title("auto")
                )
            })
            .collect();
        let mode = match explicit {
            Some(name) => match super::reports::parse_mode(name).unwrap_or("default") {
                mode @ "bypassPermissions" if self.bypass_disabled() => {
                    notices.push(disabled_at_startup(mode));
                    "default"
                }
                mode @ "auto" if self.auto_disabled() => {
                    notices.push(disabled_at_startup(mode));
                    "default"
                }
                mode => mode,
            },
            None => self.startup_mode(),
        };
        Startup { mode, notices }
    }

    pub fn startup_mode(&self) -> &'static str {
        let requested = self
            .report_layers()
            .iter()
            .find_map(|p| {
                p.default_mode.as_ref().map(|v| {
                    v.as_str()
                        .and_then(super::reports::parse_mode)
                        .unwrap_or("default")
                })
            })
            .unwrap_or("bypassPermissions");
        let disabled = match requested {
            "bypassPermissions" => self.bypass_disabled(),
            "auto" => self.auto_disabled(),
            _ => false,
        };
        if disabled { "default" } else { requested }
    }

    pub fn layer_files(&self) -> Vec<(&'static str, PathBuf)> {
        let mut out = Vec::new();
        if let Some(path) = &self.managed {
            out.push(("managed", path.clone()));
        }
        if let Some(path) = &self.cli.settings {
            out.push(("cli", path.clone()));
        }
        if let Some(root) = &self.project_root {
            out.push((
                "local_project",
                root.join(".claude").join("settings.local.json"),
            ));
            out.push(("shared_project", root.join(".claude").join("settings.json")));
        }
        if let Some(home) = &self.home {
            out.push(("user", home.join(".claude").join("settings.json")));
        }
        out
    }
}

const LEGACY_RULES_ANCHOR: &str = "permission_rules-in-configjson";

struct LegacyRule {
    restricts: bool,
    line: String,
}

fn repeats_a_key(raw: &RawValue) -> bool {
    if let Ok(Ordered(entries)) = serde_json::from_str::<Ordered>(raw.get()) {
        let mut seen = HashSet::new();
        entries
            .iter()
            .any(|(key, value)| !seen.insert(key.as_str()) || repeats_a_key(value))
    } else {
        serde_json::from_str::<Vec<Box<RawValue>>>(raw.get())
            .is_ok_and(|items| items.iter().any(|item| repeats_a_key(item)))
    }
}

fn legacy_rules(state_root: &Path) -> Option<Vec<LegacyRule>> {
    let text = fs::read_to_string(state_root.join("config.json")).ok()?;
    let root: serde_json::Value = serde_json::from_str(&text).ok()?;
    let rules = root.as_object()?.get("permission_rules")?.as_array()?;
    if repeats_a_key(&serde_json::from_str::<Box<RawValue>>(&text).ok()?) {
        return None;
    }
    let mut out = Vec::new();
    for rule in rules {
        let Some(rule) = rule.as_object() else {
            continue;
        };
        let (Some(matcher), Some(decision)) = (
            rule.get("match").and_then(|m| m.as_object()),
            rule.get("decision").and_then(|d| d.as_str()),
        ) else {
            continue;
        };
        let Some(tool) = matcher.get("tool").and_then(|t| t.as_str()) else {
            continue;
        };
        if !matches!(decision, "allow" | "deny" | "ask") {
            continue;
        }
        let mut line = format!("  [{decision}] tool={tool}");
        if let Some(prefix) = matcher.get("command_prefix").and_then(|v| v.as_str()) {
            line.push_str(&format!(" command_prefix=\"{prefix}\""));
        }
        if let Some(glob) = matcher.get("path_glob").and_then(|v| v.as_str()) {
            line.push_str(&format!(" path_glob=\"{glob}\""));
        }
        out.push(LegacyRule {
            restricts: decision != "allow",
            line,
        });
    }
    Some(out)
}

pub fn legacy_rule_lines(state_root: &Path) -> Option<Vec<String>> {
    let rules = legacy_rules(state_root)?;
    Some(
        rules
            .into_iter()
            .map(|rule| format!("{} · not enforced here", rule.line))
            .collect(),
    )
}

pub fn unenforced_rules_warning(state_root: &Path) -> Option<String> {
    let count = legacy_rules(state_root)?
        .iter()
        .filter(|rule| rule.restricts)
        .count();
    let (rules, are, them) = match count {
        0 => return None,
        1 => ("rule", "is", "it"),
        _ => ("rules", "are", "them"),
    };
    let path = printable_text(&state_root.join("config.json").display().to_string())
        .replace(['\n', '\t'], "\u{FFFD}");
    Some(format!(
        "{path}: {count} deny or ask {rules} in permission_rules {are} not enforced in the interactive interface; rewrite {them} under permissions in ~/.claude/settings.json. How to: {}#{LEGACY_RULES_ANCHOR}",
        super::startup::GUIDE_URL
    ))
}

pub fn show_unenforced_rules_warning(state: &mut super::UiState) {
    let Some(text) = state
        .state_root
        .as_deref()
        .and_then(unenforced_rules_warning)
    else {
        return;
    };
    state
        .transcript
        .push(crate::transcript::CellKind::ResultWarn, &text);
    if state.resume_picker.is_some() {
        state.warning_after_resume = Some(text);
    }
}

fn disabled_at_startup(mode: &str) -> String {
    format!(
        "{} is disabled by settings: starting in default",
        crate::permission_mode::title(mode)
    )
}

pub fn permissions_report(
    mode: &str,
    places: &PermissionPlaces,
    session: &Rules,
    state_root: Option<&Path>,
) -> String {
    let mut out = format!(
        "Permission mode: {} · Shift+Tab to cycle\n",
        crate::permission_mode::title(mode)
    );
    match state_root.and_then(legacy_rule_lines) {
        None => {
            out.push_str("Rules: none · add permissions.allow/ask/deny to .claude/settings.json")
        }
        Some(rules) if rules.is_empty() => out.push_str("Rules: none"),
        Some(rules) => {
            out.push_str(&format!("Rules ({}):", rules.len()));
            for line in rules {
                out.push('\n');
                out.push_str(&line);
            }
        }
    }
    let mut layers = Vec::new();
    for (source, path) in places.layer_files() {
        let Ok(text) = fs::read_to_string(&path) else {
            continue;
        };
        let Ok(layer) = serde_json::from_str::<ReportLayer>(&text) else {
            continue;
        };
        layers.push((source, layer.permissions.unwrap_or_default()));
    }
    if !layers.is_empty() {
        out.push_str(&format!("\nSettings layers ({}):", layers.len()));
    }
    let mut disable_bypass = false;
    let mut disable_auto = false;
    for (source, p) in &layers {
        let (allow, ask, deny) = (strings(&p.allow), strings(&p.ask), strings(&p.deny));
        out.push_str(&format!(
            "\n  [{source}] allow={} ask={} deny={}",
            allow.len(),
            ask.len(),
            deny.len()
        ));
        for r in allow {
            out.push_str(&format!("\n      allow: {r}"));
        }
        for r in ask {
            out.push_str(&format!("\n      ask:   {r}"));
        }
        for r in deny {
            out.push_str(&format!("\n      deny:  {r}"));
        }
        for d in strings(&p.additional_directories) {
            out.push_str(&format!("\n      +dir:  {d}"));
        }
        disable_bypass |= disables(p.disable_bypass.as_ref());
        disable_auto |= disables(p.disable_auto.as_ref());
    }
    if disable_bypass {
        out.push_str("\n  disableBypassPermissionsMode: true");
    }
    if disable_auto {
        out.push_str("\n  disableAutoMode: true");
    }
    let session_count = session.allow.len() + session.ask.len() + session.deny.len();
    if session_count > 0 {
        out.push_str(&format!("\nSession rules ({session_count}):"));
        for r in &session.allow {
            out.push_str(&format!("\n  allow: {r}"));
        }
        for r in &session.ask {
            out.push_str(&format!("\n  ask:   {r}"));
        }
        for r in &session.deny {
            out.push_str(&format!("\n  deny:  {r}"));
        }
    }
    out
}
