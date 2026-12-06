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

#[derive(Debug, Clone, Default)]
pub struct ColorEnv {
    pub no_color: Option<String>,
    pub force_color: Option<String>,
    pub term: Option<String>,
    pub colorterm: Option<String>,
    pub sty: bool,
    pub tmux: bool,
    pub tty: bool,
}

impl ColorEnv {
    pub fn from_process(tty: bool) -> Self {
        let var = |k: &str| std::env::var(k).ok();
        Self {
            no_color: var("NO_COLOR"),
            force_color: var("FORCE_COLOR"),
            term: var("TERM"),
            colorterm: var("COLORTERM"),
            sty: std::env::var_os("STY").is_some(),
            tmux: std::env::var_os("TMUX").is_some(),
            tty,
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
    ColorCapability::None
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

pub fn syntax_for(cap: ColorCapability) -> Syntax {
    let base = Syntax {
        keyword: fg(Color::Magenta),
        string: fg(Color::Green),
        number: fg(Color::Yellow),
        comment: None,
        heading: fg(Color::Cyan),
        link: fg(Color::Blue),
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
