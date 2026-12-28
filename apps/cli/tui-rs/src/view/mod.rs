pub mod agents;
pub mod color;
pub mod dialog;
pub mod help;
pub mod hyperlink;
pub mod login;
pub mod metask;
pub mod model_picker;
pub mod pane;
pub mod panel;
pub mod readonly;
pub mod sessions;
pub mod skills;
pub mod splash;
pub mod teamwork;
pub mod theme;
pub mod viewer;

use ratatui::Frame;
use ratatui::buffer::Buffer;
use ratatui::layout::Position;
use ratatui::layout::Rect;
use ratatui::style::Color;
use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;
use std::ops::Range;

use ratatui::buffer::CellWidth;
use unicode_segmentation::UnicodeSegmentation;
use unicode_width::UnicodeWidthStr;

use crate::app::NoticeTone;
use crate::app::Phase;
use crate::app::UiState;
use crate::app::WaitStatus;
use crate::app::format_short_duration;
use crate::app::stopping;
use crate::composer::complete;
use crate::kernel::event::WaitNoticeKind;
use crate::term::newline::Fallback;
use crate::term::newline::Newline;
use crate::term::newline::Reason;
use crate::text::truncate_to_width;
use crate::transcript::tool_card;

pub const PROMPT: &str = "❯ ";
pub const PLACEHOLDER: &str = "Try \"fix typecheck errors\"";
pub const SHELL_PROMPT: &str = "! ";
pub const SHELL_PLACEHOLDER: &str = "Try \"fix lint errors\"";
pub const NEW_CONTENT_HINT: &str = "↓ new content below";
pub const SPINNER_FRAMES: [&str; 6] = ["✻", "✦", "✶", "✺", "✷", "✸"];
pub const SPINNER_FRAMES_ASCII: [&str; 4] = ["|", "/", "-", "\\"];
pub const SHOW_TOKENS_AFTER_MS: u128 = 2_000;
pub const THINKING_ROWS: usize = 3;
pub const QUEUE_PREVIEW_ROWS: usize = 3;
const MAX_INPUT_ROWS: u16 = 8;

pub struct Areas {
    pub transcript: Rect,
    pub activity: Rect,
    pub notice: Rect,
    pub top_rule: Rect,
    pub input: Rect,
    pub bottom_rule: Rect,
    pub menu: Rect,
    pub status: Rect,
    pub dialog: Rect,
}

pub fn overlay_lines(state: &UiState, width: u16) -> Option<Vec<Line<'static>>> {
    if state.dialog.is_some() {
        return Some(dialog::lines(state, width));
    }
    if let Some(help) = &state.help_dialog {
        return Some(help::lines(
            help,
            state.newline.current(),
            width,
            state.height,
        ));
    }
    if let Some(dialog) = &state.login_dialog {
        return Some(login::lines(dialog, width));
    }
    if let Some(kept) = &state.metask_kept {
        return Some(metask::kept_lines(kept, width));
    }
    if let Some(dialog) = &state.metask_dialog {
        return Some(metask::lines_for(dialog, width, state.theme.unicode()));
    }
    if let Some(dialog) = &state.skills_dialog {
        return Some(skills::lines(dialog, width, state.height));
    }
    if let Some(picker) = &state.resume_picker {
        return Some(sessions::lines_for(
            picker,
            &state.share.list.seen,
            &state.start,
            width,
            state.height,
        ));
    }
    if let Some(p) = state.teamwork.as_ref().filter(|p| p.shows_dialog()) {
        return Some(teamwork::dialog_lines(p, width));
    }
    if let Some(picker) = &state.picker {
        return Some(model_picker::lines_for(
            picker,
            width,
            state.is_generating(),
            state.theme.unicode(),
        ));
    }
    readonly::lines(state, width)
}

pub fn overlay_cursor(state: &UiState, width: u16) -> Option<(u16, u16)> {
    if state.dialog.is_some()
        || state.help_dialog.is_some()
        || state.login_dialog.is_some()
        || state.metask_kept.is_some()
    {
        return None;
    }
    if let Some(dialog) = &state.metask_dialog {
        return metask::cursor_pos_for(dialog, width, state.theme.unicode());
    }
    if state.skills_dialog.is_some()
        || state.resume_picker.is_some()
        || state.teamwork.as_ref().is_some_and(|p| p.shows_dialog())
    {
        return None;
    }
    state
        .picker
        .as_ref()
        .and_then(|picker| model_picker::cursor_pos_for(picker, width, state.theme.unicode()))
}

pub fn layout(state: &UiState) -> Areas {
    let width = state.width;
    let height = state.height;
    if let Some(overlay) = overlay_lines(state, width) {
        let lines = overlay.len() as u16;
        let dialog_h = lines.min(height.saturating_sub(1));
        let avail = height - dialog_h;
        let gap = u16::from(avail > 1 && state.transcript.content_rows(width) > 0);
        let transcript_h = transcript_rows(state, avail - gap);
        let dialog_y = transcript_h + if transcript_h > 0 { gap } else { 0 };
        let empty = Rect::new(0, dialog_y, width, 0);
        return Areas {
            transcript: Rect::new(0, 0, width, transcript_h),
            activity: empty,
            notice: empty,
            top_rule: empty,
            input: empty,
            bottom_rule: empty,
            menu: empty,
            status: empty,
            dialog: Rect::new(0, dialog_y, width, dialog_h),
        };
    }
    let Stack {
        input_width,
        input_rows,
        footer_rows,
        menu_rows,
        below,
        activity_wanted,
        activity_room,
    } = stack(state);
    let held = match &state.phase {
        Phase::Generating(g) => g
            .activity_reach
            .saturating_sub(state.transcript.display_lines(width)),
        Phase::Input => 0,
    };
    let held = u16::try_from(held).unwrap_or(u16::MAX);
    let activity_rows = activity_wanted.max(held).min(activity_room);
    let notice_h = NOTICE_ROWS.min(activity_rows);
    let activity_h = activity_rows - notice_h;
    let transcript_h = transcript_rows(state, height.saturating_sub(below + activity_rows));
    let mut y = 0;
    let transcript = Rect::new(0, y, width, transcript_h);
    y += transcript_h;
    let activity = Rect::new(0, y, width, activity_h);
    y += activity.height;
    let notice = Rect::new(0, y, width, notice_h);
    y += notice.height;
    let top_rule = Rect::new(0, y, width, 1);
    y += 1;
    let input = Rect::new(2.min(width), y, input_width.min(width), input_rows);
    y += input_rows;
    let bottom_rule = Rect::new(0, y, width, 1);
    y += 1;
    let menu = Rect::new(0, y, width, menu_rows);
    y += menu_rows;
    let status = Rect::new(0, y, width, footer_rows);
    Areas {
        transcript,
        activity,
        notice,
        top_rule,
        input,
        bottom_rule,
        menu,
        status,
        dialog: Rect::new(0, height, width, 0),
    }
}

const NOTICE_ROWS: u16 = 1;

struct Stack {
    input_width: u16,
    input_rows: u16,
    footer_rows: u16,
    menu_rows: u16,
    below: u16,
    activity_wanted: u16,
    activity_room: u16,
}

fn stack(state: &UiState) -> Stack {
    let width = state.width;
    let height = state.height;
    let input_width = input_width(width);
    let wanted = state
        .composer
        .desired_height(input_width)
        .clamp(1, MAX_INPUT_ROWS);
    let footer_rows = if state.help_open {
        shortcut_lines(state.newline.current(), width).len() as u16
    } else {
        1 + agents::switcher_lines(state, width).len() as u16
    };
    let fixed = 2 + footer_rows;
    let input_rows = wanted.min(height.saturating_sub(fixed).max(1));
    let menu_rows =
        (menu_lines(state, width).len() as u16).min(height.saturating_sub(fixed + input_rows + 1));
    let below = input_rows + fixed + menu_rows;
    let raw_activity = activity_lines(state, width).len() as u16;
    let activity_gap = u16::from(raw_activity > 0 && state.transcript.content_rows(width) > 0);
    Stack {
        input_width,
        input_rows,
        footer_rows,
        menu_rows,
        below,
        activity_wanted: raw_activity + activity_gap + NOTICE_ROWS,
        activity_room: height.saturating_sub(below + 1),
    }
}

pub fn activity_room(state: &UiState) -> u16 {
    stack(state).activity_room
}

pub fn activity_rows(state: &UiState) -> u16 {
    let stack = stack(state);
    stack.activity_wanted.min(stack.activity_room)
}

pub fn input_width(width: u16) -> u16 {
    width.saturating_sub(2).max(1)
}

fn transcript_rows(state: &UiState, available: u16) -> u16 {
    let wanted = state.transcript.content_rows(state.width);
    available.min(u16::try_from(wanted).unwrap_or(u16::MAX))
}

pub fn render(state: &UiState, frame: &mut Frame) {
    hyperlink::reset_scoped();
    render_body(state, frame);
    let area = frame.area();
    theme::apply(frame.buffer_mut(), area, state.theme.look);
    hyperlink::apply(frame.buffer_mut(), state.hyperlinks);
    if let Some(sel) = state
        .selection
        .as_ref()
        .map(crate::app::terminal::SelectionState::selection)
    {
        let buf = frame.buffer_mut();
        for row in area.top()..area.bottom() {
            for col in area.left()..area.right() {
                if sel.contains(col, row) {
                    let cell = &mut buf[(col, row)];
                    cell.modifier.insert(ratatui::style::Modifier::REVERSED);
                }
            }
        }
    }
}

pub fn soft_wraps(state: &UiState) -> Vec<crate::app::terminal::Joint> {
    if state.viewer.is_some() {
        return Vec::new();
    }
    let mut joints = transcript_wraps(state);
    joints.extend(link_wraps(state));
    joints.extend(composer_tabs(state));
    joints
}

fn composer_tabs(state: &UiState) -> Vec<crate::app::terminal::Joint> {
    let area = layout(state)
        .input
        .intersection(Rect::new(0, 0, state.width, state.height));
    if area.is_empty() || state.composer.is_empty() {
        return Vec::new();
    }
    state
        .composer
        .tab_cells(area)
        .into_iter()
        .map(|(col, row)| crate::app::terminal::Joint::Tab {
            row,
            col,
            width: (crate::composer::TAB_COLUMNS as u16).min(area.right() - col),
        })
        .collect()
}

pub fn overlay_link(state: &UiState) -> Option<String> {
    overlay_lines(state, state.width)?
        .iter()
        .find_map(|line| link_of(line).and_then(hyperlink::url_of))
}

fn link_of(line: &Line<'_>) -> Option<Color> {
    match line.spans.as_slice() {
        [span] => span
            .style
            .underline_color
            .filter(|&c| hyperlink::url_of(c).is_some()),
        _ => None,
    }
}

fn link_wraps(state: &UiState) -> Vec<crate::app::terminal::Joint> {
    let Some(lines) = overlay_lines(state, state.width) else {
        return Vec::new();
    };
    let area = layout(state).dialog;
    let shown = lines.len().min(area.height as usize);
    (1..shown)
        .filter(|&i| {
            let (prev, line) = (&lines[i - 1], &lines[i]);
            link_of(prev).is_some() && link_of(prev) == link_of(line)
        })
        .map(|i| crate::app::terminal::Joint::Wrap {
            row: area.y + i as u16,
            skip: 0,
            gap: String::new(),
        })
        .collect()
}

fn transcript_wraps(state: &UiState) -> Vec<crate::app::terminal::Joint> {
    let area = layout(state)
        .transcript
        .intersection(Rect::new(0, 0, state.width, state.height));
    if area.height == 0 || area.width == 0 {
        return Vec::new();
    }
    let viewport = state.transcript.viewport(area.width, area.height);
    let mut joints = Vec::new();
    for (row, pair) in viewport.lines.windows(2).enumerate() {
        let (prev, line) = (&pair[0], &pair[1]);
        if line.start == 0 || line.cell != prev.cell || line.line != prev.line {
            continue;
        }
        let prev_end = prev.start + prev.text.len();
        joints.push(crate::app::terminal::Joint::Wrap {
            row: area.y + row as u16 + 1,
            skip: line.prefix.width() as u16,
            gap: " ".repeat(line.start.saturating_sub(prev_end)),
        });
    }
    joints
}

pub fn complex_emoji(symbol: &str) -> bool {
    symbol.chars().count() > 1
        && symbol
            .chars()
            .any(|c| matches!(c as u32, 0x200D | 0xFE0F | 0x1F3FB..=0x1F3FF | 0x1F1E6..=0x1F1FF))
}

pub fn complex_rows(buf: &ratatui::buffer::Buffer) -> Vec<(u16, String)> {
    let area = buf.area;
    let mut rows = Vec::new();
    for row in area.top()..area.bottom() {
        let mut text = String::new();
        let mut complex = false;
        for col in area.left()..area.right() {
            let symbol = buf[(col, row)].symbol();
            complex |= complex_emoji(symbol);
            text.push_str(symbol);
        }
        if complex {
            rows.push((row, text));
        }
    }
    rows
}

fn render_body(state: &UiState, frame: &mut Frame) {
    let area = frame.area();
    let areas = layout(state);
    let buf = frame.buffer_mut();
    if let Some(v) = &state.viewer {
        viewer::render(v, area, buf);
        return;
    }
    render_transcript(state, areas.transcript.intersection(area), buf);
    if let Some(lines) = overlay_lines(state, state.width) {
        let dialog = areas.dialog.intersection(area);
        draw_lines(buf, dialog, &lines);
        if let Some((cx, cy)) = overlay_cursor(state, state.width)
            && cx < dialog.width
            && cy < dialog.height
        {
            frame.set_cursor_position(Position::new(dialog.x + cx, dialog.y + cy));
        }
        return;
    }
    let activity = activity_lines(state, state.width);
    if !activity.is_empty() {
        let mut rect = areas.activity.intersection(area);
        if areas.transcript.height > 0 && rect.height > 1 {
            rect.y += 1;
            rect.height -= 1;
        }
        draw_lines(buf, rect, &activity);
    }
    if let Some(notice) = state.above_box_notice() {
        let rect = areas.notice.intersection(area);
        if rect.height > 0 {
            let w = notice.text.width() as u16;
            let x = rect.width.saturating_sub(w);
            let style = match notice.tone {
                NoticeTone::Dim => theme::dim(),
                NoticeTone::Accent => theme::accent(),
                NoticeTone::Warn => theme::warn(),
            };
            buf.set_stringn(x, rect.y, &notice.text, rect.width as usize, style);
        }
    }
    let rule_width = rule_width(state.width);
    draw_rule(buf, areas.top_rule, rule_width, area);
    draw_rule(buf, areas.bottom_rule, rule_width, area);
    if areas.input.y < area.bottom() {
        let (prompt, style) = if state.shell_mode {
            (SHELL_PROMPT, theme::warn())
        } else {
            (PROMPT, theme::accent())
        };
        buf.set_stringn(0, areas.input.y, prompt, area.width as usize, style);
    }
    let input = areas.input.intersection(area);
    if state.composer.is_empty() {
        if input.height > 0 {
            buf.set_stringn(
                input.x,
                input.y,
                if state.shell_mode {
                    SHELL_PLACEHOLDER
                } else if state.share.entering_command() {
                    crate::app::share_text::COMMAND_PLACEHOLDER
                } else {
                    PLACEHOLDER
                },
                input.width as usize,
                theme::dim(),
            );
        }
        if input.height > 0 && input.width > 0 {
            frame.set_cursor_position(Position::new(input.x, input.y));
        }
    } else {
        state.composer.render(input, buf);
        if let Some((x, y)) = state.composer.cursor_pos(input) {
            frame.set_cursor_position(Position::new(x, y));
        }
    }
    if state.share.yielding().is_some() {
        frame.buffer_mut().set_style(input, theme::dim());
    }
    let menu = menu_lines(state, state.width);
    draw_lines(frame.buffer_mut(), areas.menu.intersection(area), &menu);
    let status = areas.status.intersection(area);
    if state.help_open {
        let lines: Vec<Line<'static>> = shortcut_lines(state.newline.current(), state.width)
            .into_iter()
            .map(|l| Line::styled(l, theme::dim()))
            .collect();
        draw_lines(frame.buffer_mut(), status, &lines);
        return;
    }
    if let Some(search) = &state.search {
        let text = truncate_to_width(&search.line(), status.width as usize).to_string();
        draw_lines(frame.buffer_mut(), status, &[Line::raw(text)]);
        return;
    }
    let mut lines = vec![footer_line(state)];
    lines.extend(agents::switcher_lines(state, state.width));
    draw_lines(frame.buffer_mut(), status, &lines);
}

pub type Shortcuts = [&'static str; 13];

const fn shortcut_list(newline: &'static str) -> Shortcuts {
    [
        "! for shell mode",
        "/ for commands",
        "@ for file paths",
        "double tap esc to clear input",
        "shift + tab to cycle modes",
        "ctrl + o to choose a model",
        "ctrl + t to toggle tasks",
        newline,
        "ctrl + _ to undo",
        "ctrl + r to search history",
        "ctrl + g to edit in $EDITOR",
        "/transcript for full transcript",
        "pgup / pgdn to scroll conversation",
    ]
}

pub const SHORTCUTS: Shortcuts = shortcut_list("\\ + return for newline");

pub fn shortcuts(newline: Newline) -> Shortcuts {
    match newline {
        Newline::ShiftEnter => shortcut_list("shift + ⏎ or \\ + ⏎ for newline"),
        Newline::Fallback(Fallback::CtrlJ, _) => shortcut_list("ctrl + j or \\ + ⏎ for newline"),
        Newline::Fallback(Fallback::Backslash, _) => SHORTCUTS,
    }
}

const SHORTCUT_GAP: usize = 2;

fn shortcut_rows(ncol: usize) -> usize {
    SHORTCUTS.len().div_ceil(ncol)
}

fn shortcut_column_width(list: &Shortcuts, ncol: usize, col: usize) -> usize {
    let rows = shortcut_rows(ncol);
    (0..rows)
        .filter_map(|r| list.get(col * rows + r))
        .map(|s| s.width())
        .max()
        .unwrap_or(0)
}

pub fn shortcut_columns(newline: Newline, cols: usize) -> usize {
    let list = shortcuts(newline);
    (2..=3)
        .rev()
        .find(|&n| {
            2 + (0..n)
                .map(|c| {
                    shortcut_column_width(&list, n, c) + if c + 1 < n { SHORTCUT_GAP } else { 0 }
                })
                .sum::<usize>()
                <= cols
        })
        .unwrap_or(1)
}

pub fn shortcut_lines(newline: Newline, cols: u16) -> Vec<String> {
    let list = shortcuts(newline);
    let ncol = shortcut_columns(newline, cols as usize);
    let rows = shortcut_rows(ncol);
    (0..rows)
        .map(|r| {
            let mut line = String::from("  ");
            for c in 0..ncol {
                let entry = list.get(c * rows + r).copied().unwrap_or("");
                line.push_str(entry);
                if c + 1 < ncol && (c + 1) * rows + r < list.len() {
                    let pad = shortcut_column_width(&list, ncol, c) + SHORTCUT_GAP - entry.width();
                    line.push_str(&" ".repeat(pad));
                }
            }
            line
        })
        .collect()
}

fn clip(text: &str, max: usize) -> String {
    if max == 0 {
        return String::new();
    }
    if text.width() <= max {
        return text.to_string();
    }
    format!("{}…", truncate_to_width(text, max - 1))
}

pub fn menu_lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    let slash = state.slash_menu();
    if !slash.is_empty() {
        let rows: Vec<&complete::SlashCmd> = slash.iter().collect();
        let window = state
            .menu_frame
            .window(complete::MenuKind::Slash, rows.len(), state.menu_sel);
        return padded(
            slash_menu_lines(&rows, state.menu_sel, window, width),
            window,
        );
    }
    let at = state.at_menu();
    if at.is_empty() {
        return Vec::new();
    }
    let selected = state.menu_sel.min(at.len() - 1);
    let window = state
        .menu_frame
        .window(complete::MenuKind::At, at.len(), selected);
    let lines = at[window.top..window.end]
        .iter()
        .enumerate()
        .map(|(offset, cand)| {
            let style = if window.top + offset == selected {
                theme::accent()
            } else {
                theme::dim()
            };
            Line::from(vec![
                Span::raw("  "),
                Span::styled(format!("+ {cand}"), style),
            ])
        })
        .collect();
    padded(lines, window)
}

fn padded(mut lines: Vec<Line<'static>>, window: complete::MenuWindow) -> Vec<Line<'static>> {
    lines.resize(window.rows.max(lines.len()), Line::default());
    lines
}

fn slash_menu_lines(
    matches: &[&complete::SlashCmd],
    selected: usize,
    window: complete::MenuWindow,
    width: u16,
) -> Vec<Line<'static>> {
    let total = matches.len();
    let selected = selected.min(total - 1);
    let (first, last) = (window.top, window.end);
    let cols = if width > 4 { width as usize } else { 80 };
    let mut name_col = 14;
    for cmd in matches {
        let hint = if cmd.hint.is_empty() {
            0
        } else {
            1 + cmd.hint.width()
        };
        name_col = name_col.max((cmd.name.width() + hint + 2).min(32));
    }
    let desc_col = 2 + name_col;
    let mut out = Vec::new();
    for (index, cmd) in matches.iter().enumerate().take(last).skip(first) {
        let name_style = if index == selected {
            theme::accent()
        } else {
            theme::dim()
        };
        let mut spans = vec![Span::raw("  ")];
        let name = clip(cmd.name, 30);
        let mut used = 2 + name.width();
        spans.push(Span::styled(name, name_style));
        if !cmd.hint.is_empty() && used + 2 < desc_col {
            let hint = clip(cmd.hint, desc_col - used - 2);
            used += 1 + hint.width();
            spans.push(Span::raw(" "));
            spans.push(Span::styled(hint, theme::dim()));
        }
        if used >= desc_col {
            spans.push(Span::raw(" "));
            used += 1;
        }
        if used < desc_col {
            spans.push(Span::raw(" ".repeat(desc_col - used)));
            used = desc_col;
        }
        if cols > used + 4 {
            spans.push(Span::styled(clip(cmd.desc, cols - used - 2), theme::dim()));
        }
        out.push(Line::from(spans));
    }
    out
}

pub fn rule_width(cols: u16) -> u16 {
    if cols > 4 { cols - 1 } else { cols }
}

fn draw_rule(buf: &mut Buffer, rule: Rect, width: u16, area: Rect) {
    if rule.y >= area.bottom() || rule.height == 0 {
        return;
    }
    let line = "─".repeat(width as usize);
    buf.set_stringn(rule.x, rule.y, line, width as usize, theme::accent());
}

fn draw_lines(buf: &mut Buffer, area: Rect, lines: &[Line<'_>]) {
    for (row, line) in lines.iter().take(area.height as usize).enumerate() {
        buf.set_line(area.x, area.y + row as u16, line, area.width);
    }
}

fn render_transcript(state: &UiState, area: Rect, buf: &mut Buffer) {
    if area.height == 0 || area.width == 0 {
        return;
    }
    let viewport = state.transcript.viewport(area.width, area.height);
    for (row, line) in viewport.lines.iter().enumerate() {
        let y = area.y + row as u16;
        let (x, _) = buf.set_stringn(
            area.x,
            y,
            &line.prefix,
            area.width as usize,
            line.prefix_style,
        );
        let used = (x - area.x) as usize;
        let rest = Line::from(line.spans.clone());
        buf.set_line(
            x,
            y,
            &rest,
            (area.width as usize).saturating_sub(used) as u16,
        );
    }
    if viewport.show_new_content_hint {
        let y = area.bottom() - 1;
        let unseen = readonly::unseen(state);
        buf.set_stringn(
            area.x,
            y,
            unseen.as_deref().unwrap_or(NEW_CONTENT_HINT),
            area.width as usize,
            Style::default()
                .fg(Color::Black)
                .bg(Color::Yellow)
                .add_modifier(Modifier::BOLD),
        );
    }
}

pub fn format_tokens(n: u64) -> String {
    if n < 1000 {
        n.to_string()
    } else if n < 1_000_000 {
        format!("{:.1}K", n as f64 / 1000.0)
    } else {
        format!("{:.2}M", n as f64 / 1_000_000.0)
    }
}

fn wait_status_body(ws: &WaitStatus, frame_width: usize, width: u16) -> String {
    let mut candidates: Vec<String> = Vec::with_capacity(3);
    match ws.kind {
        WaitNoticeKind::WaitingHead => {
            let elapsed = format_short_duration(ws.elapsed_ms);
            candidates.push(format!(
                "Still waiting for a response · {elapsed} · esc to stop"
            ));
            candidates.push("Still waiting for a response · esc to stop".to_string());
        }
        WaitNoticeKind::RetryingHeadTimeout => {
            let elapsed = format_short_duration(ws.elapsed_ms);
            let trying = if ws.max > 0 {
                format!("trying again ({} of {})", ws.attempt, ws.max)
            } else {
                "trying again".to_string()
            };
            candidates.push(format!(
                "No response after {elapsed} · {trying} · esc to stop"
            ));
            candidates.push(format!("No response · {trying} · esc to stop"));
            candidates.push("No response · esc to stop".to_string());
        }
        WaitNoticeKind::WaitingBody => {
            let elapsed = format_short_duration(ws.elapsed_ms);
            candidates.push(format!("No new content for {elapsed} · esc to stop"));
            candidates.push("No new content · esc to stop".to_string());
        }
        WaitNoticeKind::Unreachable => {
            let outage = format_short_duration(ws.outage_elapsed_ms);
            let rem_secs = ws.remaining_delay_ms.div_ceil(1000);
            if rem_secs > 0 {
                candidates.push(format!(
                    "Can't reach the model service · offline {outage} · next try in {rem_secs}s · esc to stop"
                ));
            }
            candidates.push(format!(
                "Can't reach the model service · offline {outage} · esc to stop"
            ));
            candidates.push("Can't reach the model service · esc to stop".to_string());
        }
        WaitNoticeKind::ConnectionDropped => {
            let rem_secs = ws.remaining_delay_ms.div_ceil(1000);
            if rem_secs > 0 {
                candidates.push(format!(
                    "Connection dropped · next try in {rem_secs}s · esc to stop"
                ));
            }
            candidates.push("Connection dropped · esc to stop".to_string());
        }
        WaitNoticeKind::ServiceBusy => {
            let rem_secs = ws.remaining_delay_ms.div_ceil(1000);
            let count = if ws.max > 0 {
                format!(" ({} of {})", ws.attempt, ws.max)
            } else {
                String::new()
            };
            if rem_secs > 0 {
                candidates.push(format!(
                    "The service is busy · next try in {rem_secs}s{count} · esc to stop"
                ));
            }
            if ws.max > 0 {
                candidates.push(format!("The service is busy{count} · esc to stop"));
            }
            candidates.push("The service is busy · esc to stop".to_string());
        }
    }
    if width == 0 {
        return candidates.into_iter().next().unwrap_or_default();
    }
    let avail = (width as usize).saturating_sub(frame_width + 1);
    for candidate in &candidates {
        if cells(candidate) <= avail {
            return candidate.clone();
        }
    }
    let shortest = candidates.pop().unwrap_or_default();
    fit_narrow_wait_body(&shortest, avail)
}

fn truncate_to_cells(text: &str, max: usize) -> &str {
    let mut used = 0;
    for (idx, g) in text.grapheme_indices(true) {
        let w = usize::from(g.cell_width());
        if used + w > max {
            return &text[..idx];
        }
        used += w;
    }
    text
}

fn fit_narrow_wait_body(shortest: &str, avail: usize) -> String {
    const SUFFIX: &str = " · esc to stop";
    const ESC_ONLY: &str = "esc to stop";
    const ELLIPSIS: &str = "…";
    let suffix_w = cells(SUFFIX);
    let ellipsis_w = cells(ELLIPSIS);
    if let Some(reason) = shortest.strip_suffix(SUFFIX)
        && avail > suffix_w + ellipsis_w
    {
        let head = truncate_to_cells(reason, avail - suffix_w - ellipsis_w).trim_end();
        if !head.is_empty() {
            return format!("{head}{ELLIPSIS}{SUFFIX}");
        }
    }
    if avail >= suffix_w {
        return SUFFIX.to_string();
    }
    if avail >= cells(ESC_ONLY) {
        return ESC_ONLY.to_string();
    }
    truncate_to_cells(ESC_ONLY, avail).to_string()
}

pub fn spinner_line(state: &UiState) -> Option<Line<'static>> {
    spinner_line_for_width(state, state.width)
}

fn spinner_line_for_width(state: &UiState, width: u16) -> Option<Line<'static>> {
    let Phase::Generating(g) = &state.phase else {
        return None;
    };
    let elapsed = state.clock.saturating_duration_since(g.started).as_millis();
    let tick = (elapsed / 100) as usize;
    let frame = if state.theme.unicode() {
        SPINNER_FRAMES[tick % SPINNER_FRAMES.len()]
    } else {
        SPINNER_FRAMES_ASCII[tick % SPINNER_FRAMES_ASCII.len()]
    };
    if let Some(ws) = state.wait_status.as_ref()
        && stopping::current(state).is_none()
    {
        let body = wait_status_body(ws, cells(frame), width);
        return Some(Line::from(vec![
            Span::styled(frame.to_string(), theme::accent()),
            Span::raw(format!(" {body}")),
        ]));
    }
    let verb = g.waiting.unwrap_or(g.verb);
    let label = match &g.current_tool {
        Some(tool) => format!("{verb} · {tool}"),
        None => verb.to_string(),
    };
    let mut spans = vec![
        Span::styled(frame.to_string(), theme::accent()),
        Span::raw(format!(" {label}…")),
    ];
    if elapsed >= SHOW_TOKENS_AFTER_MS {
        let secs = (elapsed as f64 / 1000.0).round() as u64;
        let out = state.usage.output_tokens;
        let meta = if out > 0 {
            let arrow = if state.theme.unicode() { "↓" } else { "v" };
            format!(" ({secs}s · {arrow} {} tokens)", format_tokens(out))
        } else {
            format!(" ({secs}s)")
        };
        spans.push(Span::styled(meta, theme::dim()));
    }
    Some(Line::from(spans))
}

pub fn activity_lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    let mut out = generating_lines(state, width);
    out.extend(readonly::notice_lines(state, width));
    if state.switcher.view == crate::app::agents::AgentView::Viewing {
        out.extend(agents::viewing_lines(state, width));
    } else {
        out.extend(panel::lines(state, width));
    }
    if let Some(board) = state.teamwork_board.as_ref().filter(|b| !b.finished())
        && panel::budget(state.height) > 0
    {
        out.extend(teamwork::board_lines(board, width));
    }
    out
}

fn generating_lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    let mut out = Vec::new();
    let Phase::Generating(g) = &state.phase else {
        return out;
    };
    if let Some(thinking) = &g.thinking
        && width >= 12
    {
        for (k, row) in thinking_rows(&thinking.text, width as usize - 4)
            .into_iter()
            .enumerate()
        {
            let lead = if k == 0 { "✻ " } else { "  " };
            out.push(Line::styled(format!("{lead}{row}"), theme::dim()));
        }
    }
    if let Some(line) = spinner_line_for_width(state, width) {
        out.push(line);
    }
    for card in &state.live_cards {
        for spans in
            tool_card::live_card_lines(&card.name, &card.input, card.progress.as_deref(), width)
        {
            out.push(Line::from(spans));
        }
    }
    let shown = state.queued.len().min(QUEUE_PREVIEW_ROWS);
    let mut blocked = false;
    let mut send_hint_shown = false;
    for q in &state.queued[..shown] {
        let first = q.text.lines().next().unwrap_or("");
        let room = (width as usize).saturating_sub(3);
        if !state.is_steerable(&q.text) {
            blocked = true;
            out.push(Line::styled(
                format!(" ⏳ {}", truncate_to_width(first, room)),
                theme::dim(),
            ));
            continue;
        }
        out.push(Line::from(vec![
            Span::styled(" ❯ ", theme::accent()),
            Span::raw(truncate_to_width(first, room).to_string()),
        ]));
        let status = if q.sent {
            "   └ Sending next turn…"
        } else if !blocked && !send_hint_shown {
            send_hint_shown = true;
            if state.ctrl_enter_works {
                "   └ Queued · ctrl+enter to send now"
            } else {
                "   └ Queued · tab to send now"
            }
        } else {
            "   └ Queued"
        };
        out.push(Line::styled(
            truncate_to_width(status, width as usize).to_string(),
            theme::dim(),
        ));
    }
    if state.queued.len() > QUEUE_PREVIEW_ROWS {
        out.push(Line::styled(
            format!("    +{} more", state.queued.len() - QUEUE_PREVIEW_ROWS),
            theme::dim(),
        ));
    }
    out
}

pub fn thinking_rows(text: &str, width: usize) -> Vec<String> {
    let lines: Vec<String> = text
        .split('\n')
        .map(|logical| {
            let visible: String = logical.chars().filter(|c| !c.is_control()).collect();
            let drawable: String = visible
                .graphemes(true)
                .filter(|g| cells(g) <= width)
                .collect();
            drawable.trim().to_string()
        })
        .filter(|logical| !logical.is_empty())
        .collect();
    let mut kept: Vec<String> = Vec::new();
    for line in lines.iter().rev() {
        let room = THINKING_ROWS - kept.len();
        let rows = wrap_words(line, width, width);
        if rows.len() <= room {
            kept.extend(rows.into_iter().rev().map(|r| line[r].to_string()));
            if kept.len() == THINKING_ROWS {
                break;
            }
            continue;
        }
        let start = rows[rows.len() - room].start;
        let mut cut = cut_rows(line, start, width, room);
        cut.extend(kept.into_iter().rev());
        return cut;
    }
    kept.reverse();
    kept
}

const CUT_MARK: &str = "…";

fn cells(text: &str) -> usize {
    text.graphemes(true)
        .map(|g| usize::from(g.cell_width()))
        .sum()
}

fn cut_rows(line: &str, mut start: usize, width: usize, room: usize) -> Vec<String> {
    let mark = cells(CUT_MARK);
    let first = width.saturating_sub(mark);
    loop {
        let rest = &line[start..];
        let rows = wrap_words(rest, first, width);
        if rows.len() > room {
            start += rows[rows.len() - room].start;
            continue;
        }
        let mut out: Vec<String> = rows.into_iter().map(|r| rest[r].to_string()).collect();
        if let Some(head) = out.first_mut()
            && cells(head) + mark <= width
        {
            head.insert_str(0, CUT_MARK);
        }
        return out;
    }
}

struct Word {
    span: Range<usize>,
    width: usize,
    gap: usize,
}

fn split_words(line: &str) -> Vec<Word> {
    let mut words: Vec<Word> = Vec::new();
    let mut open = false;
    let mut gap = 0;
    for (at, cluster) in line.grapheme_indices(true) {
        let end = at + cluster.len();
        let w = cells(cluster);
        if cluster == " " {
            open = false;
            gap += w;
            continue;
        }
        match words.last_mut() {
            Some(word) if open && w < 2 => {
                word.span.end = end;
                word.width += w;
            }
            _ => {
                words.push(Word {
                    span: at..end,
                    width: w,
                    gap,
                });
                gap = 0;
                open = w < 2;
            }
        }
    }
    words
}

fn wrap_words(line: &str, first: usize, rest: usize) -> Vec<Range<usize>> {
    let mut rows: Vec<Range<usize>> = Vec::new();
    let mut row: Option<(Range<usize>, usize)> = None;
    for word in split_words(line) {
        let limit = if rows.is_empty() { first } else { rest };
        if let Some((span, used)) = row.as_mut()
            && *used + word.gap + word.width <= limit
        {
            span.end = word.span.end;
            *used += word.gap + word.width;
            continue;
        }
        rows.extend(row.take().map(|(span, _)| span));
        let limit = if rows.is_empty() { first } else { rest };
        if word.width <= limit {
            row = Some((word.span, word.width));
            continue;
        }
        let mut start = word.span.start;
        let mut used = 0;
        for (at, cluster) in line[word.span.clone()].grapheme_indices(true) {
            let at = word.span.start + at;
            let w = cells(cluster);
            let limit = if rows.is_empty() { first } else { rest };
            if used > 0 && used + w > limit {
                rows.push(start..at);
                start = at;
                used = 0;
            }
            used += w;
        }
        row = Some((start..word.span.end, used));
    }
    rows.extend(row.map(|(span, _)| span));
    rows
}

fn mode_title(mode: &str) -> &str {
    match crate::permission_mode::find(mode) {
        Some(found) if found.canonical != "default" => found.title(),
        _ => "",
    }
}

fn fallback_keys(key: Fallback) -> &'static str {
    match key {
        Fallback::CtrlJ => "ctrl + j",
        Fallback::Backslash => "\\ + ⏎",
    }
}

pub fn newline_keys(newline: Newline) -> &'static str {
    match newline {
        Newline::ShiftEnter => "shift + ⏎",
        Newline::Fallback(key, _) => fallback_keys(key),
    }
}

fn newline_reason(reason: Reason) -> &'static str {
    match reason {
        Reason::SetupAvailable => "/terminal-setup makes shift + ⏎ work here",
        Reason::RestartTerminal => "shift + ⏎ works after you quit Terminal (⌘Q) and reopen it",
        Reason::VscodeRemote => {
            "shift + ⏎ needs a key binding on your local machine: /terminal-setup"
        }
        Reason::Tmux => "shift + ⏎ needs \"set -s extended-keys on\" in tmux",
    }
}

fn newline_reason_within_80_columns(reason: Reason) -> Option<&'static str> {
    match reason {
        Reason::RestartTerminal => Some("quit Terminal (⌘Q) and reopen it for shift + ⏎"),
        Reason::VscodeRemote => Some("shift + ⏎ needs a local key binding: /terminal-setup"),
        Reason::SetupAvailable | Reason::Tmux => None,
    }
}

pub fn newline_hint(state: &UiState) -> String {
    format!("{} for newline", newline_keys(state.newline.current()))
}

pub fn newline_notice(key: Fallback, reason: Option<Reason>) -> Vec<String> {
    let plain = format!("{} for newline", fallback_keys(key));
    let mut forms = Vec::new();
    if let Some(reason) = reason {
        forms.push(format!("{plain} · {}", newline_reason(reason)));
        if let Some(shorter) = newline_reason_within_80_columns(reason) {
            forms.push(format!("{plain} · {shorter}"));
        }
    }
    forms.push(plain);
    forms
}

pub fn compact_tokens(tokens: u64) -> String {
    if tokens < 1_000 {
        return tokens.to_string();
    }
    if tokens < 10_000 {
        let tenths = (tokens + 50) / 100;
        if tenths.is_multiple_of(10) {
            return format!("{}K", tenths / 10);
        }
        return format!("{}.{}K", tenths / 10, tenths % 10);
    }
    if tokens < 999_500 {
        return format!("{}K", (tokens + 500) / 1_000);
    }
    let tenths = (u128::from(tokens) + 50_000) / 100_000;
    if tenths.is_multiple_of(10) {
        format!("{}M", tenths / 10)
    } else {
        format!("{}.{}M", tenths / 10, tenths % 10)
    }
}

fn footer_model(state: &UiState) -> Option<&str> {
    if state.info.unbound.is_some() {
        return None;
    }
    if let Some(offer) = state.current_offer.as_ref() {
        if !offer.display_name.is_empty() {
            return Some(offer.display_name.as_str());
        }
        if !offer.model.is_empty() {
            return Some(offer.model.as_str());
        }
    }
    if !state.info.model.is_empty() {
        return Some(state.info.model.as_str());
    }
    state
        .route_model
        .as_ref()
        .map(|k| k.model.as_str())
        .filter(|m| !m.is_empty())
}

fn footer_effort(state: &UiState) -> Option<&str> {
    let effort = state.effort.as_deref().filter(|e| !e.is_empty())?;
    Some(crate::app::reports::effort_label(state, effort))
}

fn footer_status_group(state: &UiState, available: usize) -> Option<(String, Style)> {
    if available == 0 {
        return None;
    }
    let model = footer_model(state)?;
    let effort = footer_effort(state);
    let used = state.context_tokens;
    let (pct_text, detail, style, compact_hint) = match state.context_window() {
        Some(window) => {
            let pct = ((u128::from(used) * 100) / u128::from(window)).min(100) as u64;
            let tone = if pct >= 90 {
                theme::danger()
            } else if pct >= 70 {
                theme::warn()
            } else {
                theme::dim()
            };
            let detail = format!("({}/{})", compact_tokens(used), compact_tokens(window));
            (format!("{pct}%"), Some(detail), tone, pct >= 90)
        }
        None => (compact_tokens(used), None, theme::dim(), false),
    };
    let suffix = if compact_hint { " · /compact" } else { "" };
    let mut candidates = Vec::with_capacity(6);
    if let Some(detail) = detail {
        let full = match effort {
            Some(e) => format!("{model} · {e} · {pct_text} {detail}{suffix}"),
            None => format!("{model} · {pct_text} {detail}{suffix}"),
        };
        candidates.push(full);
    }
    if let Some(e) = effort {
        candidates.push(format!("{model} · {e} · {pct_text}{suffix}"));
    }
    candidates.push(format!("{model} · {pct_text}{suffix}"));
    let ellipsis = if state.theme.unicode() { "…" } else { "..." };
    if model.width() > 12 + ellipsis.width() {
        let head = truncate_to_width(model, 12).trim_end();
        if !head.is_empty() {
            candidates.push(format!("{head}{ellipsis} · {pct_text}{suffix}"));
        }
    }
    candidates.push(format!("{pct_text}{suffix}"));
    if compact_hint {
        candidates.push(pct_text);
    }
    candidates
        .into_iter()
        .find(|text| text.width() <= available)
        .map(|text| (text, style))
}

pub fn footer_line(state: &UiState) -> Line<'static> {
    let room = (state.width as usize).saturating_sub(1);
    if let Some(text) = state.exit_hint() {
        let shown = truncate_to_width(text, room.saturating_sub(1));
        return Line::styled(format!(" {shown}"), theme::dim());
    }
    if let Some(text) = crate::app::stopping::hint(state) {
        let shown = truncate_to_width(&text, room.saturating_sub(1));
        return Line::styled(format!(" {shown}"), theme::dim());
    }
    if let Some(text) = readonly::footer(state) {
        let shown = truncate_to_width(&text, room.saturating_sub(1));
        return Line::styled(format!(" {shown}"), theme::dim());
    }
    if state.ctrl_x {
        return Line::styled(" ctrl+k to stop all background tasks", theme::dim());
    }
    let mode = state.info.permission_mode.as_str();
    let title = mode_title(mode);
    let draft_text = state.draft_text();
    let draft = draft_text.as_str();
    let pending = state.pending_mode.as_deref();
    let show_mode = !title.is_empty() || pending.is_some();
    let any_agents = !state.agents.is_empty();
    let running_agents = state.agents.iter().any(|a| a.running());
    let hint = if state.is_generating() {
        let base = if show_mode {
            " · esc to interrupt"
        } else {
            " esc to interrupt"
        };
        if running_agents {
            format!("{base} · ↓ to manage")
        } else {
            base.to_string()
        }
    } else if draft.contains('\n') {
        format!("  {}", newline_hint(state))
    } else if !draft.is_empty() {
        String::new()
    } else {
        let base = if show_mode { "" } else { " ? for shortcuts" };
        if any_agents {
            format!("{base} · ← for agents")
        } else {
            base.to_string()
        }
    };
    let mode_plain = match pending {
        _ if !show_mode => String::new(),
        Some(next) => {
            let symbol = if title.is_empty() { "" } else { "⏵⏵ " };
            format!(
                " {symbol}{} → {} once this turn ends",
                crate::permission_mode::title(mode),
                crate::permission_mode::title(next)
            )
        }
        None => {
            let full = format!(" ⏵⏵ {title} on (shift+tab to cycle)");
            if full.width() + hint.width() > room {
                format!(" ⏵⏵ {title} on")
            } else {
                full
            }
        }
    };
    let mode_shown = truncate_to_width(&mode_plain, room).to_string();
    let left = room.saturating_sub(mode_shown.width());
    let hint_shown = truncate_to_width(&hint, left).to_string();
    let mut used = mode_shown.width() + hint_shown.width();
    let mut spans = Vec::new();
    if show_mode {
        spans.push(Span::styled(mode_shown, theme::mode(mode)));
    }
    spans.push(Span::styled(hint_shown, theme::dim()));
    if let Some(notice) = state.mcp.notice() {
        let lead = if used == 0 { " " } else { " · " };
        let notice_w = lead.width() + notice.text.width();
        if used + notice_w < state.width as usize {
            let style = match notice.tone {
                crate::app::mcp::Tone::Progress => theme::dim(),
                crate::app::mcp::Tone::Warning => theme::warn(),
                crate::app::mcp::Tone::Failure => theme::danger(),
            };
            spans.push(Span::styled(lead, theme::dim()));
            spans.push(Span::styled(notice.text, style));
            used += notice_w;
        }
    }
    let available = if used == 0 {
        room.saturating_sub(1)
    } else {
        room.saturating_sub(used + 2)
    };
    if let Some((right, style)) = footer_status_group(state, available) {
        let pad = room.saturating_sub(used + right.width());
        spans.push(Span::raw(" ".repeat(pad)));
        spans.push(Span::styled(right, style));
    }
    Line::from(spans)
}

#[cfg(test)]
mod tests {
    use super::thinking_rows;

    #[test]
    fn thinking_rows_wrap_at_spaces() {
        assert_eq!(
            thinking_rows("the same fixer handles", 14),
            vec!["the same fixer", "handles"]
        );
        assert_eq!(thinking_rows("one two three", 8), vec!["one two", "three"]);
    }

    #[test]
    fn thinking_rows_break_a_word_wider_than_the_row() {
        assert_eq!(
            thinking_rows("supercalifragilistic b", 8),
            vec!["supercal", "ifragili", "stic b"]
        );
        assert_eq!(
            thinking_rows("go abcdefghij", 5),
            vec!["go", "abcde", "fghij"]
        );
    }

    #[test]
    fn thinking_rows_break_cjk_between_characters_by_display_width() {
        assert_eq!(
            thinking_rows("你好世界今天", 5),
            vec!["你好", "世界", "今天"]
        );
        assert_eq!(thinking_rows("abc你好", 4), vec!["abc", "你好"]);
        assert_eq!(thinking_rows("see 你好世界", 8), vec!["see 你好", "世界"]);
    }

    #[test]
    fn thinking_rows_mark_a_tail_cut_inside_a_logical_line() {
        assert_eq!(
            thinking_rows("the same fixer handles two", 10),
            vec!["…fixer", "handles", "two"]
        );
        assert_eq!(
            thinking_rows("你好世界今天好", 5),
            vec!["…世界", "今天", "好"]
        );
        let text = "Now I see the same fixer handles two overlapping issues at once";
        let rows = thinking_rows(text, 20);
        assert_eq!(rows.len(), 3);
        assert!(rows[0].starts_with('…'), "{rows:?}");
        let words: Vec<&str> = text.split(' ').collect();
        for row in &rows {
            assert!(
                unicode_width::UnicodeWidthStr::width(row.as_str()) <= 20,
                "{rows:?}"
            );
            for word in row.trim_start_matches('…').split(' ') {
                assert!(words.contains(&word), "{word:?} in {rows:?}");
            }
        }
    }

    #[test]
    fn thinking_rows_leave_a_tail_that_starts_a_logical_line_unmarked() {
        assert_eq!(
            thinking_rows("first line\nsecond\nthird\nfourth", 20),
            vec!["second", "third", "fourth"]
        );
        assert_eq!(
            thinking_rows("dropped\nthe same\nfixer handles", 8),
            vec!["the same", "fixer", "handles"]
        );
    }

    fn clusters(text: &str) -> Vec<&str> {
        unicode_segmentation::UnicodeSegmentation::graphemes(text, true).collect()
    }

    fn assert_rows_fit_and_keep_clusters(text: &str, width: usize) {
        let rows = thinking_rows(text, width);
        let source = clusters(text);
        assert!(
            rows.len() <= super::THINKING_ROWS,
            "{text:?} at {width}: {rows:?}"
        );
        for row in &rows {
            assert!(
                super::cells(row) <= width,
                "{text:?} at {width}: {row:?} is wider than the row"
            );
            for cluster in clusters(row.strip_prefix('…').unwrap_or(row)) {
                assert!(
                    cluster == " " || source.contains(&cluster),
                    "{text:?} at {width}: {cluster:?} is not a cluster of the text, {rows:?}"
                );
            }
        }
    }

    #[test]
    fn thinking_rows_never_split_a_grapheme_cluster() {
        let family = "👨\u{200d}👩\u{200d}👧\u{200d}👦";
        let text = format!("x {family} y");
        assert_eq!(thinking_rows(&text, 8), vec![text.clone()]);
        assert_eq!(
            thinking_rows(&format!("ab{family}{family}"), 3),
            vec!["ab", family, family]
        );
        assert_eq!(thinking_rows("🇯🇵🇺🇸🇫🇷", 4), vec!["🇯🇵🇺🇸", "🇫🇷"]);
        assert_eq!(
            thinking_rows("e\u{301}e\u{301}e\u{301}", 2),
            vec!["e\u{301}e\u{301}", "e\u{301}"]
        );
    }

    #[test]
    fn thinking_rows_never_wider_than_the_row() {
        assert_eq!(thinking_rows("abcdefgh", 1), vec!["f", "g", "h"]);
        assert_eq!(thinking_rows("abcdefgh", 2), vec!["…d", "ef", "gh"]);
        assert_eq!(thinking_rows("你好世界今天好", 2), vec!["今", "天", "好"]);
        assert_eq!(thinking_rows("你好世界今天好", 3), vec!["…今", "天", "好"]);
        assert_eq!(thinking_rows("a你b", 1), vec!["a", "b"]);
        assert!(thinking_rows("你好", 1).is_empty());
        let family = "👨\u{200d}👩\u{200d}👧\u{200d}👦";
        let texts = [
            "abcdefgh".to_string(),
            "the same fixer handles two overlapping issues".to_string(),
            "你好世界今天好，我们继续".to_string(),
            format!("x {family} y {family}{family} z"),
            "🇯🇵🇺🇸🇫🇷 flags 🇩🇪 and e\u{301}t\u{301}e\u{301}".to_string(),
            format!("mixed 中文 words{family}and supercalifragilistic 🇯🇵"),
        ];
        for text in &texts {
            for width in 1..=12 {
                assert_rows_fit_and_keep_clusters(text, width);
            }
        }
    }

    #[test]
    fn thinking_rows_skip_blank_lines_and_control_characters() {
        assert_eq!(thinking_rows("a\n\nb\n  \nc\nd\n", 10), vec!["b", "c", "d"]);
        assert_eq!(thinking_rows("ab\x1bcd\n\x07\n", 4), vec!["abcd"]);
        assert!(thinking_rows("\n \n\t\n", 8).is_empty());
    }
}
