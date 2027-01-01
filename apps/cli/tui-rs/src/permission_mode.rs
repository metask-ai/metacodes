use crate::composer::complete::Args;
use crate::composer::complete::Desc;
use crate::composer::complete::SlashCmd;
use crate::composer::complete::fold;
use crate::l10n;
use crate::l10n::english;

pub struct Mode {
    pub canonical: &'static str,
    pub row: SlashCmd,
    pub disabled_by: Option<&'static str>,
    spellings: &'static [&'static str],
}

impl Mode {
    pub const fn title(&self) -> &'static str {
        self.row.name.split_at(ROW_PREFIX.len()).1
    }

    pub fn shown_title(&self) -> &'static str {
        match self.canonical {
            "default" => l10n::mode_default_title(),
            "acceptEdits" => l10n::mode_accept_edits_title(),
            "bypassPermissions" => l10n::mode_full_access_title(),
            "auto" => l10n::mode_auto_title(),
            "dontAsk" => l10n::mode_allow_rules_only_title(),
            _ => self.title(),
        }
    }
}

const ROW_PREFIX: &str = "/mode ";

const fn row(name: &'static str, desc: &'static str) -> SlashCmd {
    SlashCmd {
        name,
        desc: Desc::Key(desc),
        hint: "",
        args: Args::None,
        hidden: false,
        arg_of: "/mode",
        needs_preview: 0,
    }
}

pub const MODES: [Mode; 5] = [
    Mode {
        canonical: "default",
        row: row("/mode default", english::MODE_DEFAULT_RULES),
        disabled_by: None,
        spellings: &["default", "prompt"],
    },
    Mode {
        canonical: "acceptEdits",
        row: row("/mode accept edits", english::MODE_ACCEPT_EDITS_RULES),
        disabled_by: None,
        spellings: &["acceptedits"],
    },
    Mode {
        canonical: "bypassPermissions",
        row: row("/mode full access", english::MODE_FULL_ACCESS_RULES),
        disabled_by: Some("disableBypassPermissionsMode"),
        spellings: &["bypasspermissions", "bypass", "fullaccess"],
    },
    Mode {
        canonical: "auto",
        row: row("/mode auto", english::MODE_AUTO_RULES),
        disabled_by: Some("disableAutoMode"),
        spellings: &["auto"],
    },
    Mode {
        canonical: "dontAsk",
        row: row(
            "/mode allow rules only",
            english::MODE_ALLOW_RULES_ONLY_RULES,
        ),
        disabled_by: None,
        spellings: &["dontask", "allowrulesonly"],
    },
];

pub const MODE_ARGS: [SlashCmd; 5] = [
    MODES[0].row,
    MODES[1].row,
    MODES[2].row,
    MODES[3].row,
    MODES[4].row,
];

const INPUT_MAX: usize = 32;

pub fn parse_input(text: &str) -> Option<&'static Mode> {
    if text.len() > INPUT_MAX {
        return None;
    }
    let folded = fold(text);
    MODES
        .iter()
        .find(|mode| mode.spellings.contains(&folded.as_str()))
}

pub fn find(mode: &str) -> Option<&'static Mode> {
    let canonical = crate::app::reports::canonical_mode(mode);
    MODES.iter().find(|m| m.canonical == canonical)
}

pub fn title(mode: &str) -> &str {
    match find(mode) {
        Some(found) => found.title(),
        None => mode,
    }
}

pub fn shown_title(mode: &str) -> &str {
    match find(mode) {
        Some(found) => found.shown_title(),
        None => mode,
    }
}

pub fn unknown() -> String {
    let names: Vec<&str> = MODES.iter().map(Mode::title).collect();
    format!("unknown mode (try: {})", names.join(", "))
}
