pub const LEVELS: u8 = 7;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Preset {
    #[default]
    None,
    Found(String),
    Unknown(String),
}

impl Preset {
    pub fn found(&self) -> Option<&str> {
        match self {
            Preset::Found(name) => Some(name),
            Preset::None | Preset::Unknown(_) => None,
        }
    }

    fn unknown(&self) -> Option<&str> {
        match self {
            Preset::Unknown(name) => Some(name),
            Preset::None | Preset::Found(_) => None,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum StoredDefault {
    #[default]
    None,
    Unreadable,
    Usable(StoredChoice),
    LacksCredential(String),
    Unresolved(String),
    Unavailable {
        pin: String,
        why: String,
    },
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StoredChoice {
    pub label: String,
    pub provider: String,
    pub channel: Option<String>,
    pub model: String,
    pub effort: Option<String>,
}

impl StoredDefault {
    pub fn consulted(&self) -> bool {
        matches!(
            self,
            StoredDefault::Usable(_) | StoredDefault::Unreadable | StoredDefault::Unresolved(_)
        )
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum LocalChoice {
    #[default]
    None,
    Provider {
        name: String,
        named: bool,
    },
    Several(Vec<String>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Facts {
    pub named: bool,
    pub preset: Preset,
    pub directory_preset: Preset,
    pub stored_default: StoredDefault,
    pub metask_key: bool,
    pub metask_key_requested: bool,
    pub metask_session: bool,
    pub local_preset: Preset,
    pub local: LocalChoice,
    pub global_default: bool,
    pub metask_key_handed: bool,
}

impl Default for Facts {
    fn default() -> Self {
        Facts {
            named: false,
            preset: Preset::None,
            directory_preset: Preset::None,
            stored_default: StoredDefault::None,
            metask_key: false,
            metask_key_requested: false,
            metask_session: false,
            local_preset: Preset::None,
            local: LocalChoice::None,
            global_default: true,
            metask_key_handed: false,
        }
    }
}

impl Facts {
    pub fn decided_above_default(&self) -> bool {
        self.named || self.preset.found().is_some() || self.directory_preset.found().is_some()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    Named,
    Preset,
    DirectoryPreset,
    StoredDefault,
    MetaskKey,
    MetaskSession,
    LocalPreset,
    LocalProvider,
    LocalUnchosen,
    Nothing,
    DirectoryUnchosen,
}

impl Decision {
    pub fn level(self) -> u8 {
        match self {
            Decision::Named => 1,
            Decision::Preset => 2,
            Decision::DirectoryPreset => 3,
            Decision::StoredDefault => 4,
            Decision::MetaskKey | Decision::MetaskSession => 5,
            Decision::LocalPreset | Decision::LocalProvider => 6,
            Decision::LocalUnchosen | Decision::Nothing | Decision::DirectoryUnchosen => LEVELS,
        }
    }

    pub fn by_preset(self) -> bool {
        matches!(
            self,
            Decision::Preset | Decision::DirectoryPreset | Decision::LocalPreset
        )
    }
}

pub fn decide(read: &Facts) -> Decision {
    if read.named {
        return Decision::Named;
    }
    if read.preset.found().is_some() {
        return Decision::Preset;
    }
    if read.directory_preset.found().is_some() {
        return Decision::DirectoryPreset;
    }
    if !read.global_default {
        return if read.metask_key_handed {
            Decision::MetaskKey
        } else {
            Decision::DirectoryUnchosen
        };
    }
    if matches!(
        read.stored_default,
        StoredDefault::Usable(_) | StoredDefault::Unresolved(_)
    ) {
        return Decision::StoredDefault;
    }
    if read.metask_key {
        return Decision::MetaskKey;
    }
    if read.metask_session && !read.metask_key_requested {
        return Decision::MetaskSession;
    }
    if read.local_preset.found().is_some() {
        return Decision::LocalPreset;
    }
    match read.local {
        LocalChoice::Provider { .. } => Decision::LocalProvider,
        LocalChoice::Several(_) => Decision::LocalUnchosen,
        LocalChoice::None => Decision::Nothing,
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Unknown {
    pub named: Option<String>,
    pub directory: Option<String>,
    pub local: Option<String>,
}

impl Unknown {
    pub fn any(&self) -> bool {
        self.named.is_some() || self.directory.is_some() || self.local.is_some()
    }
}

pub fn unknown_presets(read: &Facts, decision: Decision) -> Unknown {
    let mut out = Unknown::default();
    if let Some(name) = read.preset.unknown() {
        out.named = Some(name.to_string());
    }
    if let Some(name) = read.directory_preset.unknown()
        && decision.level() > 3
    {
        out.directory = Some(name.to_string());
    }
    if let Some(name) = read.local_preset.unknown()
        && read.global_default
        && decision.level() >= 6
    {
        out.local = Some(name.to_string());
    }
    out
}
