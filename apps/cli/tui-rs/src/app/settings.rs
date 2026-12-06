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

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PermissionPlaces {
    pub home: Option<PathBuf>,
    pub project_root: Option<PathBuf>,
}

impl PermissionPlaces {
    pub fn discover(cwd: &Path, home: Option<PathBuf>) -> Self {
        Self {
            home: home.filter(|h| !h.as_os_str().is_empty()),
            project_root: project_root(cwd),
        }
    }

    pub fn always_comes_back(&self) -> bool {
        self.home.is_some() && self.project_root.is_some()
    }

    pub fn files(&self) -> Vec<PathBuf> {
        let mut out = Vec::new();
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
        for path in self.files() {
            if let Ok(text) = fs::read_to_string(&path) {
                merge_layer(&mut rules, &text);
            }
        }
        rules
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
