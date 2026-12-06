use ratatui::style::Style;
use unicode_width::UnicodeWidthStr;

use crate::text::truncate_to_width;
use crate::view::theme;

pub const MAX_TOOL_OUTPUT_LINES: usize = 10;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CellKind {
    User,
    Assistant,
    Thinking,
    Tool,
    CommandResult,
    Banner,
    Error,
    Notice,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolCell {
    pub id: String,
    pub name: String,
    pub input: String,
    pub result: Option<(String, bool)>,
}

#[derive(Debug, Clone)]
pub struct Cell {
    pub kind: CellKind,
    pub text: String,
    pub title: String,
    pub tool: Option<ToolCell>,
    pub(super) version: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Logical {
    pub first_prefix: String,
    pub rest_prefix: String,
    pub prefix_style: Style,
    pub text: String,
    pub style: Style,
    pub wrap: bool,
}

impl Logical {
    fn new(first: &str, rest: &str, prefix_style: Style, text: &str, style: Style) -> Self {
        Self {
            first_prefix: first.to_string(),
            rest_prefix: rest.to_string(),
            prefix_style,
            text: text.to_string(),
            style,
            wrap: true,
        }
    }

    fn fixed(text: String, style: Style) -> Self {
        Self {
            first_prefix: String::new(),
            rest_prefix: String::new(),
            prefix_style: Style::default(),
            text,
            style,
            wrap: false,
        }
    }
}

impl Cell {
    pub fn new(kind: CellKind, text: &str) -> Self {
        Self {
            kind,
            text: text.to_string(),
            title: String::new(),
            tool: None,
            version: 0,
        }
    }

    pub fn banner(title: &str, lines: &[String]) -> Self {
        let mut cell = Self::new(CellKind::Banner, &lines.join("\n"));
        cell.title = title.to_string();
        cell
    }

    pub fn tool(id: &str, name: &str, input: &str) -> Self {
        let mut cell = Self::new(CellKind::Tool, "");
        cell.tool = Some(ToolCell {
            id: id.to_string(),
            name: name.to_string(),
            input: input.to_string(),
            result: None,
        });
        cell
    }

    pub fn logical_lines(&self, width: u16) -> Vec<Logical> {
        match self.kind {
            CellKind::User => hanging(
                self.text
                    .trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n')),
                "❯ ",
                theme::accent(),
                Style::default(),
            ),
            CellKind::Assistant => {
                if self.text.is_empty() {
                    return Vec::new();
                }
                hanging(&self.text, "⏺ ", theme::accent(), Style::default())
            }
            CellKind::Thinking | CellKind::Notice => self
                .text
                .split('\n')
                .map(|l| Logical::new("", "", Style::default(), l, theme::dim()))
                .collect(),
            CellKind::Error => self
                .text
                .split('\n')
                .map(|l| Logical::new("", "", Style::default(), l, theme::danger()))
                .collect(),
            CellKind::CommandResult => gutter(&self.text, Style::default()),
            CellKind::Tool => self.tool_lines(),
            CellKind::Banner => self.banner_lines(width),
        }
    }

    fn tool_lines(&self) -> Vec<Logical> {
        let Some(tool) = &self.tool else {
            return Vec::new();
        };
        let mut out = vec![Logical::new(
            "⏺ ",
            "  ",
            theme::accent(),
            &tool.name,
            theme::bold(),
        )];
        if let Some((content, is_error)) = &tool.result {
            let style = if *is_error {
                theme::danger()
            } else {
                Style::default()
            };
            let lines: Vec<&str> = content.trim_end_matches('\n').split('\n').collect();
            let shown = lines.len().min(MAX_TOOL_OUTPUT_LINES);
            out.extend(gutter(&lines[..shown].join("\n"), style));
            if lines.len() > MAX_TOOL_OUTPUT_LINES {
                out.push(Logical::new(
                    "     ",
                    "     ",
                    Style::default(),
                    &format!("… +{} lines", lines.len() - MAX_TOOL_OUTPUT_LINES),
                    theme::dim(),
                ));
            }
        }
        out
    }

    fn banner_lines(&self, width: u16) -> Vec<Logical> {
        let cols = width as usize;
        let inner = if cols > 3 { cols - 3 } else { 60 };
        let style = theme::accent();
        let mut top = format!("╭─{}", self.title);
        let mut filled = 1 + self.title.width();
        while filled < inner {
            top.push('─');
            filled += 1;
        }
        top.push('╮');
        let mut out = vec![Logical::fixed(top, style)];
        for line in self.text.split('\n') {
            let avail = inner.saturating_sub(2);
            let shown = truncate_to_width(line, avail);
            let pad = inner.saturating_sub(2 + shown.width());
            out.push(Logical {
                first_prefix: "│".into(),
                rest_prefix: "│".into(),
                prefix_style: style,
                text: format!("  {shown}{}│", " ".repeat(pad)),
                style: Style::default(),
                wrap: false,
            });
        }
        out.push(Logical::fixed(format!("╰{}╯", "─".repeat(inner)), style));
        out
    }
}

fn hanging(text: &str, first: &str, prefix_style: Style, style: Style) -> Vec<Logical> {
    text.split('\n')
        .enumerate()
        .map(|(i, l)| {
            let lead = if i == 0 { first } else { "  " };
            Logical::new(lead, "  ", prefix_style, l, style)
        })
        .collect()
}

fn gutter(text: &str, style: Style) -> Vec<Logical> {
    text.split('\n')
        .enumerate()
        .map(|(i, l)| {
            let lead = if i == 0 { "  ⎿  " } else { "     " };
            Logical::new(lead, "     ", theme::dim(), l, style)
        })
        .collect()
}
