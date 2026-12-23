use std::path::Path;

use serde_json::Value;

pub const FEATURES: [(&str, u64); 7] = [
    ("execute_code", 1),
    ("teamwork", 2),
    ("comment_guard", 4),
    ("background_watchdog", 8),
    ("monitor_events", 16),
    ("task_evidence", 32),
    ("task_verification", 64),
];

pub const ALL: u64 = 127;
pub const TEAMWORK: u64 = 2;
pub const EXECUTE_CODE: u64 = 1;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Setting {
    pub chosen: u64,
    pub value: u64,
}

pub fn feature(name: &str) -> Option<u64> {
    FEATURES
        .iter()
        .find(|(n, _)| *n == name)
        .map(|(_, bit)| *bit)
}

impl Setting {
    fn set(&mut self, bit: u64, on: bool) {
        self.chosen |= bit;
        if on {
            self.value |= bit;
        } else {
            self.value &= !bit;
        }
    }

    fn set_list(&mut self, list: &str, on: bool) -> Result<(), ()> {
        let mut next = *self;
        for name in list.split(',') {
            next.set(feature(name).ok_or(())?, on);
        }
        *self = next;
        Ok(())
    }

    pub fn apply_arg(&mut self, arg: &str) -> Result<bool, String> {
        let unknown = || format!("unknown preview feature in '{arg}'");
        if arg == "--preview" {
            *self = Setting {
                chosen: ALL,
                value: ALL,
            };
        } else if arg == "--no-preview" {
            *self = Setting {
                chosen: ALL,
                value: 0,
            };
        } else if let Some(list) = arg.strip_prefix("--preview=") {
            self.set_list(list, true).map_err(|()| unknown())?;
        } else if let Some(list) = arg.strip_prefix("--no-preview=") {
            self.set_list(list, false).map_err(|()| unknown())?;
        } else {
            return Ok(false);
        }
        Ok(true)
    }

    pub fn resolve(self, persisted: Option<u64>) -> u64 {
        let saved = persisted.unwrap_or(0);
        ((saved & !self.chosen) | (self.value & self.chosen)) & ALL
    }
}

pub fn persisted(state_root: &Path) -> Option<u64> {
    let text = std::fs::read_to_string(state_root.join("config.json")).ok()?;
    let v: Value = serde_json::from_str(&text).ok()?;
    match &v["preview"] {
        Value::Bool(on) => Some(if *on { ALL } else { 0 }),
        Value::Object(map) => {
            let mut bits = 0;
            for (name, on) in map {
                if let (Some(bit), Some(on)) = (feature(name), on.as_bool()) {
                    if on {
                        bits |= bit;
                    } else {
                        bits &= !bit;
                    }
                }
            }
            Some(bits)
        }
        _ => None,
    }
}

pub fn resolve(setting: Setting, state_root: Option<&Path>) -> u64 {
    if setting.chosen & ALL == ALL {
        return setting.value & ALL;
    }
    setting.resolve(state_root.and_then(persisted))
}
