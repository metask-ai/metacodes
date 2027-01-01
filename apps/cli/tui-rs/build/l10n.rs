use std::collections::BTreeMap;
use std::collections::BTreeSet;
use std::fmt::Write;

use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq)]
enum Message {
    Text(String),
    Counted { one: String, other: String },
}

type Messages = BTreeMap<String, Message>;

const COUNT: &str = "n";

pub fn generate(english: &str, chinese: &str) -> Result<String, String> {
    let english = parse("en", english)?;
    let chinese = parse("zh-CN", chinese)?;
    if let Some(key) = chinese.keys().find(|key| !english.contains_key(*key)) {
        return Err(format!("zh-CN: {key} is not in en"));
    }
    let mut names = BTreeSet::new();
    let mut functions = String::new();
    let mut constants = String::new();
    let mut en = Texts::default();
    let mut zh = Texts::default();
    for (key, message) in &english {
        let name = function_name(key)?;
        if !names.insert(name.clone()) {
            return Err(format!("en: {key} and another key both become {name}"));
        }
        let translated = chinese.get(key).unwrap_or(message);
        let values = values_of(key, message)?;
        let counted = matches!(message, Message::Counted { .. });
        for (language, form) in [("en", message), ("zh-CN", translated)] {
            for text in forms(form) {
                for used in placeholders(text).map_err(|why| format!("{language}: {key}: {why}"))? {
                    if used != COUNT && !values.contains(&used) || used == COUNT && !counted {
                        return Err(format!("{language}: {key} has no value named {used}"));
                    }
                }
            }
        }
        let at = en.len();
        let plain = values.is_empty() && !counted;
        for (texts, form) in [(&mut en, message), (&mut zh, translated)] {
            match (counted, form) {
                (false, Message::Text(text)) if plain => texts.push(&unescaped(text)),
                (false, Message::Text(text)) => texts.push(text),
                (true, Message::Text(text)) => {
                    texts.push(text);
                    texts.push(text);
                }
                (true, Message::Counted { one, other }) => {
                    texts.push(one);
                    texts.push(other);
                }
                (false, Message::Counted { .. }) => {
                    return Err(format!("zh-CN: {key} is counted and en is not"));
                }
            }
        }
        if plain && let Message::Text(text) = message {
            let name = name.to_uppercase();
            writeln!(constants, "pub const {name}: &str = {:?};", unescaped(text))
                .expect("a string grows");
        }
        write_function(&mut functions, &name, at, &values, counted);
    }
    let mut out = String::new();
    en.write(&mut out, "EN");
    zh.write(&mut out, "ZH_CN");
    out.push_str(&functions);
    writeln!(out, "pub mod english {{\n{constants}}}").expect("a string grows");
    Ok(out)
}

fn parse(language: &str, text: &str) -> Result<Messages, String> {
    let root: BTreeMap<String, Value> =
        serde_json::from_str(text).map_err(|e| format!("{language}: {e}"))?;
    root.into_iter()
        .map(|(key, value)| {
            let message = match &value {
                Value::String(text) => Some(Message::Text(text.clone())),
                Value::Object(forms) if forms.len() == 2 => forms
                    .get("one")
                    .and_then(Value::as_str)
                    .zip(forms.get("other").and_then(Value::as_str))
                    .map(|(one, other)| Message::Counted {
                        one: one.into(),
                        other: other.into(),
                    }),
                _ => None,
            };
            message
                .map(|message| (key.clone(), message))
                .ok_or_else(|| {
                    format!("{language}: {key} is neither a text nor a pair of one and other")
                })
        })
        .collect()
}

fn forms(message: &Message) -> Vec<&str> {
    match message {
        Message::Text(text) => vec![text],
        Message::Counted { one, other } => vec![one, other],
    }
}

fn function_name(key: &str) -> Result<String, String> {
    let word = |part: &str| {
        part.starts_with(|c: char| c.is_ascii_lowercase())
            && part
                .chars()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
    };
    let parts: Vec<&str> = key.split('.').collect();
    if parts.len() < 2 || !parts.iter().all(|part| word(part)) {
        return Err(format!("en: {key} is not of the form screen.message"));
    }
    Ok(parts.join("_"))
}

fn values_of(key: &str, message: &Message) -> Result<Vec<String>, String> {
    let mut values = Vec::new();
    for text in forms(message) {
        for name in placeholders(text).map_err(|why| format!("en: {key}: {why}"))? {
            if name != COUNT && !values.contains(&name) {
                values.push(name);
            }
        }
    }
    Ok(values)
}

fn placeholders(text: &str) -> Result<Vec<String>, String> {
    let mut found = Vec::new();
    let mut rest = text;
    while let Some(at) = rest.find(['{', '}']) {
        let mark = &rest[at..=at];
        let after = &rest[at + 1..];
        if let Some(escaped) = after.strip_prefix(mark) {
            rest = escaped;
            continue;
        }
        let name = after
            .find('}')
            .filter(|_| mark == "{")
            .map(|end| &after[..end])
            .filter(|name| {
                name.starts_with(|c: char| c.is_ascii_lowercase())
                    && name.chars().all(|c| c.is_ascii_lowercase() || c == '_')
            })
            .ok_or_else(|| format!("unmatched {mark} in {text:?}"))?;
        found.push(name.to_string());
        rest = &after[name.len() + 1..];
    }
    Ok(found)
}

fn unescaped(text: &str) -> String {
    text.replace("{{", "{").replace("}}", "}")
}

fn write_function(out: &mut String, name: &str, at: usize, values: &[String], counted: bool) {
    let mut parameters = Vec::new();
    let mut given = Vec::new();
    if counted {
        parameters.push(format!("{COUNT}: u64"));
        given.push(format!("({COUNT:?}, &{COUNT})"));
    }
    for value in values {
        parameters.push(format!("{value}: &dyn std::fmt::Display"));
        given.push(format!("({value:?}, {value})"));
    }
    let parameters = parameters.join(", ");
    let text = if counted && at == 0 {
        format!("pick(usize::from({COUNT} != 1))")
    } else if counted {
        format!("pick(usize::from({COUNT} != 1) + {at})")
    } else {
        format!("pick({at})")
    };
    let (kind, body) = if given.is_empty() {
        ("&'static str", text)
    } else {
        ("String", format!("fill({text}, &[{}])", given.join(", ")))
    };
    writeln!(out, "pub fn {name}({parameters}) -> {kind} {{ {body} }}").expect("a string grows");
}

#[derive(Default)]
struct Texts {
    text: String,
    ends: Vec<usize>,
}

impl Texts {
    fn len(&self) -> usize {
        self.ends.len()
    }

    fn push(&mut self, text: &str) {
        self.text.push_str(text);
        self.ends.push(self.text.len());
    }

    fn write(&self, out: &mut String, name: &str) {
        writeln!(
            out,
            "static {name}: Texts = Texts {{ text: {:?}, ends: &{:?} }};",
            self.text, self.ends
        )
        .expect("a string grows");
    }
}
