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
use unicode_width::UnicodeWidthStr;

use crate::app::Phase;
use crate::app::UiState;
use crate::composer::complete;
use crate::text::truncate_to_width;
use crate::transcript::tool_card;

pub const PROMPT: &str = "❯ ";
pub const PLACEHOLDER: &str = "Try \"fix typecheck errors\"";
pub const SHELL_PROMPT: &str = "! ";
pub const SHELL_PLACEHOLDER: &str = "Try \"fix lint errors\"";
pub const NEW_CONTENT_HINT: &str = "↓ new content below (Ctrl+End to jump)";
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
        return Some(help::lines(help, width, state.height));
    }
    if let Some(dialog) = &state.login_dialog {
        return Some(login::lines(dialog, width));
    }
    if let Some(kept) = &state.metask_kept {
        return Some(metask::kept_lines(kept, width));
    }
    if let Some(dialog) = &state.metask_dialog {
        return Some(metask::lines(dialog, width, state.height));
    }
    if let Some(dialog) = &state.skills_dialog {
        return Some(skills::lines(dialog, width, state.height));
    }
    if let Some(p) = state.teamwork.as_ref().filter(|p| p.shows_dialog()) {
        return Some(teamwork::dialog_lines(p, width));
    }
    state
        .picker
        .as_ref()
        .map(|picker| model_picker::lines(picker, width, state.is_generating()))
}

pub fn layout(state: &UiState) -> Areas {
    let width = state.width;
    let height = state.height;
    if let Some(overlay) = overlay_lines(state, width) {
        let lines = overlay.len() as u16;
        let dialog_h = lines.min(height.saturating_sub(1));
        let transcript_h = height - dialog_h;
        let empty = Rect::new(0, transcript_h, width, 0);
        return Areas {
            transcript: Rect::new(0, 0, width, transcript_h),
            activity: empty,
            notice: empty,
            top_rule: empty,
            input: empty,
            bottom_rule: empty,
            menu: empty,
            status: empty,
            dialog: Rect::new(0, transcript_h, width, dialog_h),
        };
    }
    let input_width = width.saturating_sub(2).max(1);
    let wanted = state
        .composer
        .desired_height(input_width)
        .clamp(1, MAX_INPUT_ROWS);
    let footer_rows = if state.help_open {
        shortcut_lines(width).len() as u16
    } else {
        1 + agents::switcher_lines(state, width).len() as u16
    };
    let fixed = 2 + footer_rows;
    let input_rows = wanted.min(height.saturating_sub(fixed).max(1));
    let menu_rows =
        (menu_lines(state, width).len() as u16).min(height.saturating_sub(fixed + input_rows + 1));
    let notice_rows = u16::from(state.above_box_notice().is_some());
    let below = input_rows + fixed + menu_rows;
    let activity_wanted = activity_lines(state, width).len() as u16 + notice_rows;
    let activity_rows = activity_wanted.min(height.saturating_sub(below + 1));
    let transcript_h = height.saturating_sub(below + activity_rows);
    let mut y = 0;
    let transcript = Rect::new(0, y, width, transcript_h);
    y += transcript_h;
    let activity = Rect::new(0, y, width, activity_rows.saturating_sub(notice_rows));
    y += activity.height;
    let notice = Rect::new(0, y, width, activity_rows - activity.height);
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

pub fn render(state: &UiState, frame: &mut Frame) {
    hyperlink::reset_scoped();
    render_body(state, frame);
    let area = frame.area();
    theme::apply(frame.buffer_mut(), area, state.theme.look);
    hyperlink::apply(frame.buffer_mut(), state.hyperlinks);
    if let Some(sel) = &state.selection {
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
    joints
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
        .map(|i| crate::app::terminal::Joint {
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
        joints.push(crate::app::terminal::Joint {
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
        draw_lines(buf, areas.dialog.intersection(area), &lines);
        return;
    }
    let activity = activity_lines(state, state.width);
    draw_lines(buf, areas.activity.intersection(area), &activity);
    if let Some(notice) = state.above_box_notice() {
        let rect = areas.notice.intersection(area);
        if rect.height > 0 {
            let w = notice.width() as u16;
            let x = rect.width.saturating_sub(w);
            buf.set_stringn(x, rect.y, notice, rect.width as usize, theme::dim());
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
    let menu = menu_lines(state, state.width);
    draw_lines(frame.buffer_mut(), areas.menu.intersection(area), &menu);
    let status = areas.status.intersection(area);
    if state.help_open {
        let lines: Vec<Line<'static>> = shortcut_lines(state.width)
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

pub const SHORTCUTS: [&str; 15] = [
    "! for shell mode",
    "/ for commands",
    "@ for file paths",
    "/btw for side question",
    "double tap esc to clear input",
    "shift + tab to cycle modes",
    "ctrl + o to choose a model",
    "ctrl + t to toggle tasks",
    "\\ + return for newline",
    "ctrl + _ to undo",
    "ctrl + r to search history",
    "ctrl + g to edit in $EDITOR",
    "ctrl + x ctrl + o for transcript",
    "ctrl + b to run a reply in background",
    "pgup / pgdn, home / end in lists",
];
const SHORTCUT_GAP: usize = 2;

fn shortcut_rows(ncol: usize) -> usize {
    SHORTCUTS.len().div_ceil(ncol)
}

fn shortcut_column_width(ncol: usize, col: usize) -> usize {
    let rows = shortcut_rows(ncol);
    (0..rows)
        .filter_map(|r| SHORTCUTS.get(col * rows + r))
        .map(|s| s.width())
        .max()
        .unwrap_or(0)
}

pub fn shortcut_columns(cols: usize) -> usize {
    (2..=3)
        .rev()
        .find(|&n| {
            2 + (0..n)
                .map(|c| shortcut_column_width(n, c) + if c + 1 < n { SHORTCUT_GAP } else { 0 })
                .sum::<usize>()
                <= cols
        })
        .unwrap_or(1)
}

pub fn shortcut_lines(cols: u16) -> Vec<String> {
    let ncol = shortcut_columns(cols as usize);
    let rows = shortcut_rows(ncol);
    (0..rows)
        .map(|r| {
            let mut line = String::from("  ");
            for c in 0..ncol {
                let entry = SHORTCUTS.get(c * rows + r).copied().unwrap_or("");
                line.push_str(entry);
                if c + 1 < ncol && (c + 1) * rows + r < SHORTCUTS.len() {
                    let pad = shortcut_column_width(ncol, c) + SHORTCUT_GAP - entry.width();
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
        return slash_menu_lines(&rows, state.menu_sel, width);
    }
    let at = state.at_menu();
    at.iter()
        .take(complete::AT_MENU_MAX_ROWS)
        .enumerate()
        .map(|(i, cand)| {
            let style = if i == state.menu_sel {
                theme::accent()
            } else {
                theme::dim()
            };
            Line::from(vec![
                Span::raw("  "),
                Span::styled(format!("+ {cand}"), style),
            ])
        })
        .collect()
}

fn slash_menu_lines(
    matches: &[&complete::SlashCmd],
    selected: usize,
    width: u16,
) -> Vec<Line<'static>> {
    let total = matches.len();
    let selected = selected.min(total - 1);
    let (first, last) = complete::menu_window(total, selected, complete::SLASH_MENU_MAX_ROWS);
    let cols = if width > 4 { width as usize } else { 80 };
    let mut name_col = 14;
    for cmd in &matches[first..last] {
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

pub fn format_tokens(n: u64) -> String {
    if n < 1000 {
        n.to_string()
    } else if n < 1_000_000 {
        format!("{:.1}K", n as f64 / 1000.0)
    } else {
        format!("{:.2}M", n as f64 / 1_000_000.0)
    }
}

pub fn spinner_line(state: &UiState) -> Option<Line<'static>> {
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
    if let Some(line) = spinner_line(state) {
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
    for q in &state.queued[..shown] {
        let first = q.text.lines().next().unwrap_or("");
        let room = (width as usize).saturating_sub(3);
        out.push(Line::styled(
            format!(" ⏳ {}", truncate_to_width(first, room)),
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
    let mut rows = Vec::new();
    for logical in text.split('\n') {
        let trimmed = logical.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut current = String::new();
        let mut used = 0;
        for ch in trimmed.chars() {
            if ch.is_control() {
                continue;
            }
            let w = unicode_width::UnicodeWidthChar::width(ch).unwrap_or(0);
            if used > 0 && used + w > width {
                rows.push(std::mem::take(&mut current));
                used = 0;
                if ch == ' ' {
                    continue;
                }
            }
            current.push(ch);
            used += w;
        }
        if !current.is_empty() {
            rows.push(current);
        }
    }
    let skip = rows.len().saturating_sub(THINKING_ROWS);
    rows.split_off(skip)
}

fn mode_title(mode: &str) -> &'static str {
    match mode {
        "accept_edits" => "accept edits",
        "full_access" => "bypass permissions",
        "dont_ask" => "don't ask",
        "auto" => "auto mode",
        _ => "",
    }
}

pub fn newline_hint(state: &UiState) -> &'static str {
    if state.shift_newline {
        "shift + ⏎ for newline"
    } else {
        "\\ + ⏎ for newline"
    }
}

pub fn footer_line(state: &UiState) -> Line<'static> {
    let room = (state.width as usize).saturating_sub(1);
    if let Some(text) = state.exit_hint() {
        let shown = truncate_to_width(text, room.saturating_sub(1));
        return Line::styled(format!(" {shown}"), theme::dim());
    }
    let mode = state.info.permission_mode.as_str();
    let title = mode_title(mode);
    let draft_text = state.draft_text();
    let draft = draft_text.as_str();
    let paste_placeholder =
        !state.is_generating() && draft.contains(crate::composer::paste::MARKER);
    let show_mode = !title.is_empty() && !paste_placeholder;
    let mode_plain = if show_mode {
        format!(" ⏵⏵ {title} on (shift+tab to cycle)")
    } else {
        String::new()
    };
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
    } else if paste_placeholder {
        " paste again to expand".to_string()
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
    let mode_shown = truncate_to_width(&mode_plain, room).to_string();
    let left = room.saturating_sub(mode_shown.width());
    let hint_shown = truncate_to_width(&hint, left).to_string();
    let mut spans = Vec::new();
    if show_mode {
        spans.push(Span::styled(mode_shown, theme::mode(mode)));
    }
    spans.push(Span::styled(hint_shown, theme::dim()));
    Line::from(spans)
}
