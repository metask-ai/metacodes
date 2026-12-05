use ratatui::Frame;
use ratatui::buffer::Buffer;
use ratatui::layout::Position;
use ratatui::layout::Rect;
use ratatui::style::Color;
use ratatui::style::Modifier;
use ratatui::style::Style;

use crate::app::UiState;

pub const PROMPT: &str = "❯ ";
pub const NEW_CONTENT_HINT: &str = "↓ new content below (Ctrl+End to jump)";
const MAX_INPUT_ROWS: u16 = 8;

pub struct Areas {
    pub transcript: Rect,
    pub top_rule: Rect,
    pub input: Rect,
    pub bottom_rule: Rect,
    pub status: Rect,
}

pub fn layout(state: &UiState) -> Areas {
    let width = state.width;
    let height = state.height;
    let input_width = width.saturating_sub(2).max(1);
    let wanted = state
        .composer
        .desired_height(input_width)
        .clamp(1, MAX_INPUT_ROWS);
    let fixed = 3u16;
    let input_rows = wanted.min(height.saturating_sub(fixed).max(1));
    let below = input_rows + fixed;
    let transcript_h = height.saturating_sub(below);
    let mut y = 0;
    let transcript = Rect::new(0, y, width, transcript_h);
    y += transcript_h;
    let top_rule = Rect::new(0, y, width, 1);
    y += 1;
    let input = Rect::new(2.min(width), y, input_width.min(width), input_rows);
    y += input_rows;
    let bottom_rule = Rect::new(0, y, width, 1);
    y += 1;
    let status = Rect::new(0, y, width, 1);
    Areas {
        transcript,
        top_rule,
        input,
        bottom_rule,
        status,
    }
}

pub fn render(state: &UiState, frame: &mut Frame) {
    let area = frame.area();
    let areas = layout(state);
    let buf = frame.buffer_mut();
    render_transcript(state, areas.transcript, buf);
    let rule_style = Style::default().fg(Color::DarkGray);
    draw_rule(buf, areas.top_rule, rule_style, area);
    draw_rule(buf, areas.bottom_rule, rule_style, area);
    if areas.input.y < area.bottom() {
        buf.set_stringn(
            0,
            areas.input.y,
            PROMPT,
            area.width as usize,
            Style::default().fg(Color::Cyan),
        );
    }
    let input = areas.input.intersection(area);
    state.composer.render(input, buf);
    render_status(state, areas.status.intersection(area), buf);
    if let Some((x, y)) = state.composer.cursor_pos(input) {
        frame.set_cursor_position(Position::new(x, y));
    }
}

fn draw_rule(buf: &mut Buffer, rule: Rect, style: Style, area: Rect) {
    if rule.y >= area.bottom() {
        return;
    }
    let line = "─".repeat(rule.width as usize);
    buf.set_stringn(rule.x, rule.y, line, rule.width as usize, style);
}

fn render_transcript(state: &UiState, area: Rect, buf: &mut Buffer) {
    if area.height == 0 || area.width == 0 {
        return;
    }
    let viewport = state.transcript.viewport(area.width, area.height);
    for (row, line) in viewport.lines.iter().enumerate() {
        let y = area.y + row as u16;
        let (x, _) = buf.set_stringn(area.x, y, line.prefix, area.width as usize, line.style);
        let used = (x - area.x) as usize;
        buf.set_stringn(
            x,
            y,
            &line.text,
            (area.width as usize).saturating_sub(used),
            line.style,
        );
    }
    if viewport.show_new_content_hint {
        let y = area.bottom() - 1;
        buf.set_stringn(
            area.x,
            y,
            NEW_CONTENT_HINT,
            area.width as usize,
            Style::default()
                .fg(Color::Black)
                .bg(Color::Yellow)
                .add_modifier(Modifier::BOLD),
        );
    }
}

fn render_status(state: &UiState, area: Rect, buf: &mut Buffer) {
    if area.height == 0 {
        return;
    }
    let mode = if state.transcript.is_following() {
        "follow"
    } else {
        "scrolled"
    };
    let text = format!(
        "demo · step {} · {}x{} · {}",
        state.steps_run, state.width, state.height, mode
    );
    buf.set_stringn(
        area.x,
        area.y,
        text,
        area.width as usize,
        Style::default().fg(Color::DarkGray),
    );
}
