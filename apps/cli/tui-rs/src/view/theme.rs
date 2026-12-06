use ratatui::style::Color;
use ratatui::style::Modifier;
use ratatui::style::Style;

pub fn accent() -> Style {
    Style::default().fg(Color::Cyan)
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
    match mode {
        "accept_edits" => Style::default().fg(Color::Magenta),
        "auto" => warn(),
        "full_access" | "dont_ask" => danger(),
        _ => dim(),
    }
}

pub fn success() -> Style {
    Style::default().fg(Color::Green)
}
