use ratatui::style::Style;
use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

use super::suggestion;
use super::tool_card;
use crate::text::markdown;
use crate::text::markdown::Spans;
use crate::text::truncate_to_width;
use crate::view::color;
use crate::view::theme;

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
    Warning,
    WarnMark,
    ResultWarn,
    ResultDim,
    ResultDanger,
    Lines,
    Suggestion,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolOutcome {
    pub content: String,
    pub is_error: bool,
    pub elapsed_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolCell {
    pub id: String,
    pub name: String,
    pub input: String,
    pub outcome: Option<ToolOutcome>,
    pub unanswered: bool,
}

#[derive(Debug, Clone)]
pub struct Cell {
    pub kind: CellKind,
    pub text: String,
    pub title: String,
    pub tool: Option<ToolCell>,
    pub open: bool,
    pub verbose: bool,
    pub lines: Vec<Logical>,
    pub(super) version: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Wrap {
    Word,
    Char,
    None,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Logical {
    pub first_prefix: String,
    pub rest_prefix: String,
    pub prefix_style: Style,
    pub spans: Spans,
    pub wrap: Wrap,
}

impl Logical {
    pub fn spans(first: &str, rest: &str, prefix_style: Style, spans: Spans, wrap: Wrap) -> Self {
        Self {
            first_prefix: first.to_string(),
            rest_prefix: rest.to_string(),
            prefix_style,
            spans,
            wrap,
        }
    }

    fn new(first: &str, rest: &str, prefix_style: Style, text: &str, style: Style) -> Self {
        Self::spans(
            first,
            rest,
            prefix_style,
            vec![Span::styled(text.to_string(), style)],
            Wrap::Word,
        )
    }

    fn fixed(text: String, style: Style) -> Self {
        Self::spans(
            "",
            "",
            Style::default(),
            vec![Span::styled(text, style)],
            Wrap::None,
        )
    }

    pub fn text(&self) -> String {
        markdown::plain(&self.spans)
    }
}

impl Cell {
    pub fn new(kind: CellKind, text: &str) -> Self {
        Self {
            kind,
            text: text.to_string(),
            title: String::new(),
            tool: None,
            open: false,
            verbose: false,
            lines: Vec::new(),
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
            outcome: None,
            unanswered: false,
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
            CellKind::Assistant => self.assistant_lines(width),
            CellKind::Thinking | CellKind::Notice => plain_lines(&self.text, theme::dim()),
            CellKind::Error => plain_lines(&self.text, theme::danger()),
            CellKind::Warning => plain_lines(&self.text, theme::warn()),
            CellKind::WarnMark => hanging(&self.text, "⏺ ", theme::warn(), Style::default()),
            CellKind::CommandResult => gutter(&self.text, Style::default()),
            CellKind::ResultWarn => gutter(&self.text, theme::warn()),
            CellKind::ResultDim => gutter(&self.text, theme::dim()),
            CellKind::ResultDanger => gutter(&self.text, theme::danger()),
            CellKind::Lines => self.lines.clone(),
            CellKind::Suggestion => suggestion::lines(&self.text, width),
            CellKind::Tool => self.tool_lines(width),
            CellKind::Banner => self.banner_lines(width),
        }
    }

    pub fn lines(lines: Vec<Logical>) -> Self {
        let mut cell = Self::new(CellKind::Lines, "");
        cell.lines = lines;
        cell
    }

    pub fn assistant_lines(&self, width: u16) -> Vec<Logical> {
        if self.text.is_empty() {
            return Vec::new();
        }
        let cols = width as usize;
        let avail = cols.saturating_sub(2);
        let syn = color::syntax();
        let md = markdown::render_assistant(&self.text, avail, self.open, &syn);
        let wrap = if cols > 6 { Wrap::Word } else { Wrap::None };
        md.into_iter()
            .enumerate()
            .map(|(i, line)| {
                let lead = if i == 0 { "⏺ " } else { "  " };
                Logical::spans(
                    lead,
                    "  ",
                    theme::accent(),
                    line.spans,
                    if line.wrap { wrap } else { Wrap::None },
                )
            })
            .collect()
    }

    fn tool_lines(&self, width: u16) -> Vec<Logical> {
        let Some(tool) = &self.tool else {
            return Vec::new();
        };
        let opts = tool_card::Opts {
            cols: width,
            verbose: self.verbose,
            transcript: false,
        };
        let name = tool.name.as_str();
        if tool.unanswered {
            let mut out = tool_card::start_lines(name, &tool.input);
            out.extend(gutter(crate::app::share_text::NO_RESULT, theme::dim()));
            return out;
        }
        if tool_card::uses_live_card(name) {
            return match &tool.outcome {
                Some(o) => tool_card::live_done_lines(
                    name,
                    &tool.input,
                    &o.content,
                    o.is_error,
                    o.elapsed_ms,
                    opts,
                ),
                None => Vec::new(),
            };
        }
        let mut out = Vec::new();
        if tool_card::show_start_card(name) {
            out.extend(tool_card::start_lines(name, &tool.input));
        }
        if let Some(o) = &tool.outcome {
            out.extend(tool_card::result_lines(
                name,
                &tool.input,
                &o.content,
                o.is_error,
                o.elapsed_ms,
                opts,
            ));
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
            out.push(Logical::spans(
                "│",
                "│",
                style,
                vec![Span::raw(format!("  {shown}{}│", " ".repeat(pad)))],
                Wrap::None,
            ));
        }
        out.push(Logical::fixed(format!("╰{}╯", "─".repeat(inner)), style));
        out
    }
}

fn plain_lines(text: &str, style: Style) -> Vec<Logical> {
    text.split('\n')
        .map(|l| Logical::new("", "", Style::default(), l, style))
        .collect()
}

pub fn hanging(text: &str, first: &str, prefix_style: Style, style: Style) -> Vec<Logical> {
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
