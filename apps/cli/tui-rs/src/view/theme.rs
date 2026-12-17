use std::path::Path;

use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::style::Color;
use ratatui::style::Modifier;
use ratatui::style::Style;

use super::color::ColorCapability;
use super::color::accent_color;
use super::color::accept_edits_color;
use super::color::capability;

pub fn accent() -> Style {
    Style::default().fg(accent_color(capability()))
}

pub fn dim() -> Style {
    Style::default().fg(Color::DarkGray)
}

pub fn danger() -> Style {
    Style::default().fg(Color::Red)
}

pub fn warn() -> Style {
    Style::default().fg(Color::Yellow)
}

pub fn bold() -> Style {
    Style::default().add_modifier(Modifier::BOLD)
}

pub fn mode(mode: &str) -> Style {
    mode_for(mode, capability())
}

pub fn mode_for(mode: &str, cap: ColorCapability) -> Style {
    match mode {
        "accept_edits" => Style::default().fg(accept_edits_color(cap)),
        "full_access" | "dont_ask" | "auto" => Style::default().fg(accent_color(cap)),
        _ => dim(),
    }
}

pub fn success() -> Style {
    Style::default().fg(Color::Green)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Variant {
    #[default]
    Auto,
    Dark,
    Light,
    Monochrome,
}

impl Variant {
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "auto" => Some(Self::Auto),
            "dark" => Some(Self::Dark),
            "light" => Some(Self::Light),
            "mono" | "monochrome" => Some(Self::Monochrome),
            _ => None,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Dark => "dark",
            Self::Light => "light",
            Self::Monochrome => "monochrome",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Look {
    #[default]
    Dark,
    Light,
    Monochrome,
    NoColor,
}

impl Look {
    pub fn select(variant: Variant, cap: ColorCapability) -> Self {
        if cap == ColorCapability::None {
            return if variant == Variant::Monochrome {
                Self::Monochrome
            } else {
                Self::NoColor
            };
        }
        match variant {
            Variant::Auto | Variant::Dark => Self::Dark,
            Variant::Light => Self::Light,
            Variant::Monochrome => Self::Monochrome,
        }
    }

    pub fn unicode(self) -> bool {
        self != Self::Monochrome
    }

    pub fn colored(self) -> bool {
        matches!(self, Self::Dark | Self::Light)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Theme {
    pub variant: Variant,
    pub look: Look,
}

impl Theme {
    pub fn new(variant: Variant, cap: ColorCapability) -> Self {
        Self {
            variant,
            look: Look::select(variant, cap),
        }
    }

    pub fn unicode(self) -> bool {
        self.look.unicode()
    }
}

pub fn ascii_glyph(c: char) -> Option<char> {
    Some(match c {
        '━' => '=',
        '─' | '╌' => '-',
        '│' | '┃' | '╎' => '|',
        '╭' | '╮' | '╰' | '╯' | '┌' | '┐' | '┘' | '├' | '┤' | '┬' | '┴' | '┼' => {
            '+'
        }
        '└' | '⎿' => '\\',
        '⚙' | '⏺' | '●' => '*',
        '◉' => '@',
        '✓' | '✔' => '+',
        '✗' => 'X',
        '✘' => 'x',
        '•' => '-',
        '·' => '|',
        '✻' => '~',
        '↑' => '^',
        '↓' => 'v',
        '○' | '◯' => 'o',
        '←' | '◀' => '<',
        '→' | '▶' => '>',
        '…' => '.',
        _ => return None,
    })
}

pub fn fold_ascii(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '→' => out.push_str("->"),
            '←' => out.push_str("<-"),
            '…' => out.push_str("..."),
            '☐' => out.push_str("[ ]"),
            '☒' => out.push_str("[x]"),
            other => out.push(ascii_glyph(other).unwrap_or(other)),
        }
    }
    out
}

fn light_color(color: Color) -> Color {
    match color {
        Color::Rgb(168, 148, 246) => Color::Rgb(91, 70, 184),
        Color::Rgb(245, 178, 107) => Color::Rgb(176, 94, 26),
        Color::Indexed(141) => Color::Indexed(61),
        Color::Indexed(215) => Color::Indexed(130),
        Color::Rgb(197, 134, 192) => Color::Rgb(175, 0, 219),
        Color::Rgb(206, 145, 120) => Color::Rgb(163, 21, 21),
        Color::Rgb(181, 206, 168) => Color::Rgb(9, 134, 88),
        Color::Rgb(106, 153, 85) => Color::Rgb(0, 128, 0),
        Color::Rgb(33, 58, 43) => Color::Rgb(218, 251, 225),
        Color::Rgb(74, 34, 29) => Color::Rgb(255, 235, 233),
        Color::Indexed(176) => Color::Indexed(127),
        Color::Indexed(173) => Color::Indexed(124),
        Color::Indexed(151) => Color::Indexed(28),
        Color::Indexed(65) => Color::Indexed(102),
        Color::Indexed(22) => Color::Indexed(194),
        Color::Indexed(52) => Color::Indexed(224),
        other => other,
    }
}

pub fn apply(buf: &mut Buffer, area: Rect, look: Look) {
    if look == Look::Dark {
        return;
    }
    let area = area.intersection(buf.area);
    for y in area.top()..area.bottom() {
        for x in area.left()..area.right() {
            let Some(cell) = buf.cell_mut((x, y)) else {
                continue;
            };
            match look {
                Look::Dark => {}
                Look::Light => {
                    cell.fg = light_color(cell.fg);
                    cell.bg = light_color(cell.bg);
                }
                Look::Monochrome | Look::NoColor => {
                    cell.fg = Color::Reset;
                    cell.bg = Color::Reset;
                    cell.modifier.remove(Modifier::DIM);
                    if look == Look::Monochrome {
                        let mut chars = cell.symbol().chars();
                        if let (Some(c), None) = (chars.next(), chars.next())
                            && let Some(a) = ascii_glyph(c)
                        {
                            cell.set_char(a);
                        }
                    }
                }
            }
        }
    }
}

pub fn persisted_variant(state_root: &Path) -> Option<Variant> {
    let text = std::fs::read_to_string(state_root.join("config.json")).ok()?;
    let value: serde_json::Value = serde_json::from_str(&text).ok()?;
    Variant::parse(value.get("theme")?.as_str()?)
}

pub fn persisted_startup_animation(state_root: &Path) -> Option<bool> {
    let text = std::fs::read_to_string(state_root.join("config.json")).ok()?;
    let value: serde_json::Value = serde_json::from_str(&text).ok()?;
    value.get("startupAnimation")?.as_bool()
}

pub fn persisted_mouse(state_root: &Path) -> Option<bool> {
    let text = std::fs::read_to_string(state_root.join("config.json")).ok()?;
    let value: serde_json::Value = serde_json::from_str(&text).ok()?;
    value.get("mouse")?.as_bool()
}

pub fn save_variant(state_root: &Path, variant: Variant) -> std::io::Result<()> {
    std::fs::create_dir_all(state_root)?;
    let path = state_root.join("config.json");
    let mut value = std::fs::read_to_string(&path)
        .ok()
        .and_then(|t| serde_json::from_str::<serde_json::Value>(&t).ok())
        .filter(serde_json::Value::is_object)
        .unwrap_or_else(|| serde_json::json!({}));
    let name = match variant {
        Variant::Monochrome => "mono",
        other => other.name(),
    };
    value["theme"] = serde_json::Value::String(name.to_string());
    let text = serde_json::to_string_pretty(&value).map_err(std::io::Error::other)?;
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, format!("{text}\n"))?;
    std::fs::rename(&tmp, &path)
}

pub fn is_light(r: u8, g: u8, b: u8) -> bool {
    0.299 * f32::from(r) + 0.587 * f32::from(g) + 0.114 * f32::from(b) > 128.0
}

pub fn parse_osc11(resp: &[u8]) -> Option<(u8, u8, u8)> {
    let text = String::from_utf8_lossy(resp);
    let idx = text.find("rgb:")?;
    let rest = &text[idx + 4..];
    let mut parts = rest.splitn(3, '/');
    let mut out = [0u8; 3];
    for (n, slot) in out.iter_mut().enumerate() {
        let seg = parts.next()?;
        let seg = if n == 2 {
            let end = seg
                .find(|c: char| !c.is_ascii_hexdigit())
                .unwrap_or(seg.len());
            &seg[..end]
        } else {
            seg
        };
        if seg.is_empty() || seg.len() > 4 || !seg.chars().all(|c| c.is_ascii_hexdigit()) {
            return None;
        }
        let v = u16::from_str_radix(seg, 16).ok()?;
        *slot = match seg.len() {
            1 => ((v << 4) | v) as u8,
            2 => (v & 0xff) as u8,
            3 => (v >> 4) as u8,
            _ => (v >> 8) as u8,
        };
    }
    Some((out[0], out[1], out[2]))
}
