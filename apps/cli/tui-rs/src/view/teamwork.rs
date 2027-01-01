use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;
use serde_json::Value;
use unicode_width::UnicodeWidthStr;

use super::pane::Pane;
use super::theme;
use crate::app::teamwork::APPROVE_PROMPT;
use crate::app::teamwork::Board;
use crate::app::teamwork::EDIT_PROMPT;
use crate::app::teamwork::Pending;
use crate::app::teamwork::Stage;
use crate::text::truncate_to_width;

pub fn dialog_lines(p: &Pending, cols: u16) -> Vec<Line<'static>> {
    dialog_lines_and_cursor(p, cols).0
}

pub fn dialog_lines_and_cursor(p: &Pending, cols: u16) -> (Vec<Line<'static>>, Option<(u16, u16)>) {
    let mut pane = Pane::new(cols as usize);
    pane.rule();
    pane.blank();
    pane.text(APPROVE_PROMPT.trim_end());
    let mut cursor = None;
    if p.stage == Stage::Editing {
        pane.text(EDIT_PROMPT);
        pane.paragraph(Style::default(), &format!("{}▏", p.edit));
        if let Some(last) = pane.lines.last() {
            let y = pane.lines.len() - 1;
            let line_w: usize = last.spans.iter().map(|s| s.content.width()).sum();
            let x = line_w
                .saturating_sub("▏".width())
                .min(pane.cols.saturating_sub(1));
            cursor = Some((x as u16, y as u16));
        }
    }
    pane.blank();
    (pane.lines, cursor)
}

pub struct Row {
    pub head: String,
    pub status: String,
}

pub struct Shape {
    pub goal: String,
    pub summary: String,
    pub seats: Vec<Row>,
}

fn harness_label(harness: &str) -> &str {
    match harness {
        "claude_code" => "Claude Code",
        other => other,
    }
}

fn status_style(status: &str) -> Style {
    match status {
        "working" => theme::accent(),
        "needs_you" => theme::warn(),
        "done" => theme::success(),
        "failed" | "damaged" => theme::danger(),
        _ => theme::dim(),
    }
}

pub fn shape(board: &Board) -> Shape {
    let empty = Value::Null;
    let snapshot = board.snapshot.as_ref().unwrap_or(&empty);
    let seats: Vec<Row> = snapshot["seats"]
        .as_array()
        .map(|seats| {
            seats
                .iter()
                .map(|seat| Row {
                    head: format!(
                        "{} · {}",
                        seat["id"].as_str().unwrap_or(""),
                        harness_label(seat["harness"].as_str().unwrap_or("metacodes"))
                    ),
                    status: seat["status"].as_str().unwrap_or("").to_string(),
                })
                .collect()
        })
        .unwrap_or_default();
    let done = seats.iter().filter(|s| s.status == "done").count();
    let phase = if board.interviewing {
        "interviewing"
    } else {
        snapshot["state"].as_str().unwrap_or("")
    };
    let spent = snapshot["budget"]["spent_usd"].as_f64().unwrap_or(0.0);
    let cap = snapshot["budget"]["cap_usd"].as_f64().unwrap_or(0.0);
    Shape {
        goal: board.goal.lines().next().unwrap_or("").to_string(),
        summary: format!(
            "{done}/{} done · ${spent:.2} / ${cap:.2} · {phase}",
            seats.len()
        ),
        seats,
    }
}

pub fn board_lines(board: &Board, width: u16) -> Vec<Line<'static>> {
    let s = shape(board);
    let title = " Teamwork";
    let mut head = vec![
        Span::styled("⏺", theme::accent()),
        Span::raw(title.to_string()),
    ];
    if !s.goal.is_empty() {
        let used = 1 + title.len() + 3;
        let room = (width as usize).saturating_sub(used);
        head.push(Span::raw(format!(
            " · {}",
            truncate_to_width(&s.goal, room)
        )));
    }
    let mut out = vec![
        Line::from(head),
        Line::from(vec![
            Span::raw("   "),
            Span::styled(s.summary, theme::dim()),
        ]),
    ];
    let n = s.seats.len();
    for (idx, seat) in s.seats.into_iter().enumerate() {
        out.push(Line::from(vec![
            Span::raw("   "),
            Span::styled(if idx + 1 == n { "└" } else { "├" }, theme::dim()),
            Span::raw(format!(" {} · ", seat.head)),
            Span::styled(seat.status.clone(), status_style(&seat.status)),
        ]));
    }
    out
}

pub fn board_text(board: &Board) -> String {
    let s = shape(board);
    let mut out = String::from("⏺ Teamwork");
    if !s.goal.is_empty() {
        out.push_str(&format!(" · {}", s.goal));
    }
    out.push_str(&format!("\n   {}", s.summary));
    let n = s.seats.len();
    for (idx, seat) in s.seats.iter().enumerate() {
        let branch = if idx + 1 == n { "└" } else { "├" };
        out.push_str(&format!("\n   {branch} {} · {}", seat.head, seat.status));
    }
    out
}
