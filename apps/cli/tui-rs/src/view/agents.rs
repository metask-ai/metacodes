use ratatui::text::Line;
use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

use super::theme;
use crate::app::UiState;
use crate::app::agents::AgentView;
use crate::text::truncate_to_width;

pub const MAIN_HINT: &str = "↑/↓ to select · Enter to view";
pub const AGENT_HINT: &str =
    "Enter to view · x to stop · ctrl+x ctrl+k to stop all background tasks";
pub const NO_OUTPUT: &str = "(no output yet)";

fn cols(width: u16) -> usize {
    if width > 4 { width as usize } else { 80 }
}

pub fn switcher_lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    let ag = &state.switcher;
    if ag.view == AgentView::Closed {
        return Vec::new();
    }
    let cols = cols(width);
    let dim = theme::dim();
    let accent = theme::accent();
    let viewing = ag.view == AgentView::Viewing;
    let mut out = vec![Line::default()];
    let main_selected = ag.selection_active && ag.sel == 0;
    let mut spans = Vec::new();
    if main_selected {
        spans.push(Span::styled("❯ ".to_string(), accent));
    } else {
        spans.push(Span::raw("  "));
    }
    spans.push(Span::styled(
        if viewing { "◯" } else { "⏺" }.to_string(),
        if viewing { dim } else { accent },
    ));
    spans.push(Span::raw(" main"));
    let hint = if ag.selection_active && ag.sel > 0 {
        AGENT_HINT
    } else {
        MAIN_HINT
    };
    let left_w = if main_selected { 4 } else { 2 } + 1 + 5;
    let hint_w = hint.width();
    let pad = if cols > left_w + hint_w + 1 {
        cols - left_w - hint_w
    } else {
        1
    };
    spans.push(Span::raw(" ".repeat(pad)));
    spans.push(Span::styled(hint.to_string(), dim));
    out.push(Line::from(spans));
    for (idx, job) in state.agents.iter().enumerate() {
        let selected = ag.selection_active && ag.sel == idx + 1;
        let viewed = viewing && ag.viewing_id.as_deref() == Some(job.id.as_str());
        let mut spans = Vec::new();
        if selected {
            spans.push(Span::styled("❯ ".to_string(), accent));
        } else {
            spans.push(Span::raw("  "));
        }
        spans.push(Span::styled(
            if viewed { "⏺" } else { "◯" }.to_string(),
            dim,
        ));
        spans.push(Span::raw(" "));
        spans.push(Span::styled(job.agent_type.clone(), accent));
        spans.push(Span::raw(format!("  {}", job.desc)));
        let end = job.ended.unwrap_or(state.clock);
        let secs = end.saturating_duration_since(job.started).as_secs();
        let es = format!("{secs}s");
        let left_w = 2 + 2 + job.agent_type.width() + 2 + job.desc.width();
        let pad = if cols > left_w + es.width() + 1 {
            cols - left_w - es.width()
        } else {
            1
        };
        spans.push(Span::raw(" ".repeat(pad)));
        spans.push(Span::styled(es, dim));
        out.push(Line::from(spans));
    }
    out
}

pub fn view_rows(state: &UiState) -> usize {
    let switcher_rows = 2 + state.agents.len().min(200);
    let fixed_below = 3 + 1 + switcher_rows + 1 + 1;
    (state.height as usize)
        .saturating_sub(fixed_below)
        .saturating_sub(1)
}

pub fn output_total(text: &str) -> usize {
    text.split('\n').count()
}

pub fn viewing_lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    let ag = &state.switcher;
    if ag.view != AgentView::Viewing {
        return Vec::new();
    }
    let Some(id) = ag.viewing_id.as_deref() else {
        return Vec::new();
    };
    let Some(job) = state.agents.iter().find(|j| j.id == id) else {
        return Vec::new();
    };
    let cols = cols(width);
    let dim = theme::dim();
    let dw = job.desc.width();
    let pad = if cols > dw + 4 { cols - dw - 4 } else { 0 };
    let mut out = vec![Line::styled(
        format!("{} {} ──", "─".repeat(pad), job.desc),
        dim,
    )];
    let rows = view_rows(state);
    if rows == 0 {
        return out;
    }
    let Some(text) = ag.output_for(id) else {
        out.push(Line::from(vec![
            Span::raw("  "),
            Span::styled(NO_OUTPUT.to_string(), dim),
        ]));
        return out;
    };
    let total = output_total(text);
    let top = ag.top(total, rows);
    let max_w = if cols > 2 { cols - 1 } else { 40 };
    for line in text.split('\n').skip(top).take(rows) {
        out.push(Line::styled(
            truncate_to_width(line, max_w).to_string(),
            dim,
        ));
    }
    out
}
