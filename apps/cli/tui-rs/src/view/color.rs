use std::sync::OnceLock;

use ratatui::style::Color;
use ratatui::style::Modifier;
use ratatui::style::Style;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum ColorCapability {
    None,
    Basic16,
    Extended256,
    Truecolor,
}

pub const TRUECOLOR_CONHOST_BUILD: u32 = 15063;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WindowsConsole {
    pub vt: bool,
    pub build: Option<u32>,
}

#[derive(Debug, Clone, Default)]
pub struct ColorEnv {
    pub no_color: Option<String>,
    pub force_color: Option<String>,
    pub term: Option<String>,
    pub colorterm: Option<String>,
    pub sty: bool,
    pub tmux: bool,
    pub tty: bool,
    pub wt_session: bool,
    pub term_program: Option<String>,
    pub conemu_ansi: Option<String>,
    pub console: Option<WindowsConsole>,
}

impl ColorEnv {
    pub fn from_process(tty: bool) -> Self {
        Self::from_lookup(tty, |k| std::env::var(k).ok(), process_console())
    }

    pub fn from_lookup(
        tty: bool,
        var: impl Fn(&str) -> Option<String>,
        console: Option<WindowsConsole>,
    ) -> Self {
        Self {
            no_color: var("NO_COLOR"),
            force_color: var("FORCE_COLOR"),
            term: var("TERM"),
            colorterm: var("COLORTERM"),
            sty: var("STY").is_some(),
            tmux: var("TMUX").is_some(),
            tty,
            wt_session: var("WT_SESSION").is_some_and(|v| !v.is_empty()),
            term_program: var("TERM_PROGRAM"),
            conemu_ansi: var("ConEmuANSI"),
            console,
        }
    }

    fn wrapped_by_gnu_screen(&self) -> bool {
        if self.sty {
            return true;
        }
        match &self.term {
            Some(term) => !self.tmux && term.starts_with("screen"),
            None => false,
        }
    }
}

pub fn detect(env: &ColorEnv) -> ColorCapability {
    if let Some(level) = env.force_color.as_deref().filter(|s| !s.is_empty()) {
        return match level.parse::<u8>() {
            Ok(0) => ColorCapability::None,
            Ok(2) => ColorCapability::Extended256,
            Ok(3) => ColorCapability::Truecolor,
            _ => ColorCapability::Basic16,
        };
    }
    if env.no_color.as_deref().is_some_and(|s| !s.is_empty()) {
        return ColorCapability::None;
    }
    if !env.tty {
        return ColorCapability::None;
    }
    let term = env.term.as_deref();
    if term == Some("dumb") {
        return ColorCapability::None;
    }
    let colorterm = if env.wrapped_by_gnu_screen() {
        None
    } else {
        env.colorterm.as_deref()
    };
    if matches!(colorterm, Some("truecolor" | "24bit")) {
        return ColorCapability::Truecolor;
    }
    if let Some(t) = term {
        if t.contains("256color") {
            return ColorCapability::Extended256;
        }
        if t.starts_with("xterm")
            || t.starts_with("screen")
            || t.starts_with("tmux")
            || t.starts_with("rxvt")
            || t == "linux"
            || t == "ansi"
        {
            return ColorCapability::Basic16;
        }
    }
    env.console.map_or(ColorCapability::None, |console| {
        windows_console(env, console)
    })
}

fn windows_console(env: &ColorEnv, console: WindowsConsole) -> ColorCapability {
    if !console.vt {
        return ColorCapability::None;
    }
    if env.wt_session || env.term_program.as_deref() == Some("vscode") {
        return ColorCapability::Truecolor;
    }
    if env
        .conemu_ansi
        .as_deref()
        .is_some_and(|v| v.eq_ignore_ascii_case("on"))
    {
        return ColorCapability::Extended256;
    }
    match console.build {
        Some(build) if build >= TRUECOLOR_CONHOST_BUILD => ColorCapability::Truecolor,
        _ => ColorCapability::Basic16,
    }
}

#[cfg(windows)]
fn process_console() -> Option<WindowsConsole> {
    Some(WindowsConsole {
        vt: crate::term::console::vt(),
        build: crate::term::console::build(),
    })
}

#[cfg(not(windows))]
fn process_console() -> Option<WindowsConsole> {
    None
}

static CAPABILITY: OnceLock<ColorCapability> = OnceLock::new();

pub fn set_capability(cap: ColorCapability) {
    let _ = CAPABILITY.set(cap);
}

pub fn capability() -> ColorCapability {
    *CAPABILITY.get().unwrap_or(&ColorCapability::Basic16)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Syntax {
    pub keyword: Style,
    pub string: Style,
    pub number: Style,
    pub comment: Option<Style>,
    pub heading: Style,
    pub link: Style,
    pub code: Style,
}

fn fg(c: Color) -> Style {
    Style::default().fg(c)
}

pub const DIM: Style = Style::new().add_modifier(Modifier::DIM);

pub fn accent_color(cap: ColorCapability) -> Color {
    match cap {
        ColorCapability::Truecolor => Color::Rgb(168, 148, 246),
        ColorCapability::Extended256 => Color::Indexed(141),
        ColorCapability::Basic16 | ColorCapability::None => Color::Magenta,
    }
}

pub fn accept_edits_color(cap: ColorCapability) -> Color {
    match cap {
        ColorCapability::Truecolor => Color::Rgb(245, 178, 107),
        ColorCapability::Extended256 => Color::Indexed(215),
        ColorCapability::Basic16 | ColorCapability::None => Color::Green,
    }
}

pub fn syntax_for(cap: ColorCapability) -> Syntax {
    let base = Syntax {
        keyword: fg(Color::Magenta),
        string: fg(Color::Green),
        number: fg(Color::Yellow),
        comment: None,
        heading: fg(accent_color(cap)),
        link: fg(accent_color(cap)).add_modifier(Modifier::UNDERLINED),
        code: fg(Color::DarkGray),
    };
    match cap {
        ColorCapability::Truecolor => Syntax {
            keyword: fg(Color::Rgb(197, 134, 192)),
            string: fg(Color::Rgb(206, 145, 120)),
            number: fg(Color::Rgb(181, 206, 168)),
            comment: Some(fg(Color::Rgb(106, 153, 85))),
            ..base
        },
        ColorCapability::Extended256 => Syntax {
            keyword: fg(Color::Indexed(176)),
            string: fg(Color::Indexed(173)),
            number: fg(Color::Indexed(151)),
            comment: Some(fg(Color::Indexed(65))),
            ..base
        },
        ColorCapability::Basic16 | ColorCapability::None => base,
    }
}

pub fn syntax() -> Syntax {
    syntax_for(capability())
}

pub fn diff_add_bg(cap: ColorCapability) -> Option<Color> {
    match cap {
        ColorCapability::Truecolor => Some(Color::Rgb(33, 58, 43)),
        ColorCapability::Extended256 => Some(Color::Indexed(22)),
        _ => None,
    }
}

pub fn diff_del_bg(cap: ColorCapability) -> Option<Color> {
    match cap {
        ColorCapability::Truecolor => Some(Color::Rgb(74, 34, 29)),
        ColorCapability::Extended256 => Some(Color::Indexed(52)),
        _ => None,
    }
}
