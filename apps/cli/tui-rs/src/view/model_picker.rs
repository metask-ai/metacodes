use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

use super::theme;
use crate::app::model_picker::Offer;
use crate::app::model_picker::Picker;
use crate::app::model_picker::Row;
use crate::app::model_picker::Scope;
use crate::app::model_picker::Status;
use crate::app::model_picker::declared_default;
use crate::app::model_picker::first_enumeration;
use crate::app::model_picker::vendor_of;
use crate::text::truncate_to_width;

const TITLE: &str = "Model";
const NEXT_TURN: &str = "a change during a reply takes effect on the next turn";
const NO_LEVEL: &str = "Reasoning effort   — this model takes no level to choose";

fn clip(text: &str, width: usize) -> String {
    truncate_to_width(text, width).to_string()
}

fn status_text(picker: &Picker) -> &'static str {
    match picker.status {
        Status::Loading => " (loading)",
        Status::Failed => " (catalog unavailable)",
        Status::Ready => "",
    }
}

fn header(picker: &Picker, cols: usize) -> Line<'static> {
    let dim = theme::dim();
    let accent = theme::accent();
    let mut spans = vec![Span::raw("  "), Span::styled(TITLE.to_string(), accent)];
    let mut used = 2 + TITLE.len();
    let room = cols.saturating_sub(1);
    if !picker.filter.is_empty() {
        let before = used + 3 + status_text(picker).width();
        let space = room.saturating_sub(before);
        let shown = if picker.filter.width() <= space {
            picker.filter.clone()
        } else if space == 0 {
            String::new()
        } else {
            let mut tail: Vec<char> = Vec::new();
            let mut w = 0;
            for c in picker.filter.chars().rev() {
                let cw = unicode_width::UnicodeWidthChar::width(c).unwrap_or(0);
                if w + cw > space - 1 {
                    break;
                }
                w += cw;
                tail.push(c);
            }
            let text: String = tail.into_iter().rev().collect();
            format!("…{text}")
        };
        spans.push(Span::raw("  "));
        spans.push(Span::styled(format!("/{shown}"), dim));
        used += 3 + shown.width();
    }
    let status = clip(status_text(picker), room.saturating_sub(used));
    if !status.is_empty() {
        let style = if picker.status == Status::Failed {
            theme::danger()
        } else {
            dim
        };
        used += status.width();
        spans.push(Span::styled(status, style));
    }
    spans.extend(scopes(picker.scope, cols, used));
    Line::from(spans)
}

fn scopes(scope: Scope, cols: usize, used: usize) -> Vec<Span<'static>> {
    let dim = theme::dim();
    let accent = theme::accent();
    let order = [Scope::Session, Scope::Global, Scope::Once];
    let mut full = "apply to".len() + "   tab".len() + 2;
    for s in order {
        full += 2 + s.label().len();
    }
    let room = cols.saturating_sub(1);
    let mut out = Vec::new();
    if used + 2 + full <= room {
        out.push(Span::raw(" ".repeat(room - used - full)));
        out.push(Span::styled("apply to".to_string(), dim));
        for s in order {
            out.push(Span::raw("  "));
            if s == scope {
                out.push(Span::styled(format!("[{}]", s.label()), accent));
            } else {
                out.push(Span::styled(s.label().to_string(), dim));
            }
        }
        out.push(Span::styled("   tab".to_string(), dim));
        return out;
    }
    let short = 2 + scope.label().len() + " · tab".len();
    if used + 2 + short > room {
        return out;
    }
    out.push(Span::raw(" ".repeat(room - used - short)));
    out.push(Span::styled(format!("[{}]", scope.label()), accent));
    out.push(Span::styled(" · tab".to_string(), dim));
    out
}

pub fn compact_tokens(tokens: u64) -> String {
    if tokens >= 1_000_000 {
        let tenths = (tokens + 50_000) / 100_000;
        if tenths.is_multiple_of(10) {
            return format!("{}M", tenths / 10);
        }
        return format!("{}.{}M", tenths / 10, tenths % 10);
    }
    if tokens >= 1_000 {
        return format!("{}K", (tokens + 500) / 1_000);
    }
    tokens.to_string()
}

fn protocol_name(protocol: &str) -> &str {
    match protocol {
        "anthropic_messages" => "Anthropic Messages API",
        "openai_chat" => "OpenAI Chat API",
        "openai_responses" => "OpenAI Responses API",
        "gemini_generate" => "Gemini API",
        other => other,
    }
}

fn marker(selected: bool, current: bool) -> Span<'static> {
    let style = if selected {
        theme::accent()
    } else if current {
        theme::success()
    } else {
        Style::default()
    };
    Span::styled(
        format!(
            "  {}{} ",
            if selected { ">" } else { " " },
            if current { "*" } else { " " }
        ),
        style,
    )
}

struct Layout {
    cols: usize,
    name_width: usize,
    channel_width: usize,
}

impl Layout {
    fn of(offers: &[Offer], rows: &[Row], cols: usize) -> Self {
        let mut longest = 12;
        let mut channel = 0;
        let mut after = 6;
        for row in rows {
            match row {
                Row::Model { offer, count, .. } => {
                    longest = longest.max(offers[*offer].display_name.width());
                    if *count > 1 {
                        after = after.max(6 + format!("   {count} routes").len());
                    }
                }
                Row::Route { offer, .. } => channel = channel.max(offers[*offer].channel.width()),
                _ => {}
            }
        }
        let room = cols.saturating_sub(1).saturating_sub(5 + after);
        Self {
            cols,
            name_width: (longest + 2).min(room),
            channel_width: channel.min(24) + 2,
        }
    }
}

fn route_tail(offer: &Offer, preferred: bool, width: usize) -> String {
    let variants = [(true, true), (true, false), (false, false)];
    let mut text = String::new();
    for (region, plan) in variants {
        let mut parts = vec![protocol_name(&offer.protocol).to_string()];
        if region && let Some(r) = &offer.region {
            parts.push(r.clone());
        }
        if plan && let Some(p) = &offer.plan {
            parts.push(p.clone());
        }
        text = parts.join(" · ");
        if preferred {
            text.push_str("   preferred");
        }
        if text.width() <= width {
            return text;
        }
    }
    clip(&text, width)
}

fn row_line(picker: &Picker, layout: &Layout, row: &Row, selected: bool) -> Line<'static> {
    let dim = theme::dim();
    match row {
        Row::Heading { offer } => {
            let name = picker.offers[*offer].provider.clone();
            let room = layout.cols.saturating_sub(3);
            let shown = clip(&name, room);
            let tail = clip(
                &format!(" · billed to your {name} account"),
                room.saturating_sub(shown.width()),
            );
            Line::from(vec![
                Span::raw("  "),
                Span::styled(shown, theme::accent()),
                Span::styled(tail, dim),
            ])
        }
        Row::Model {
            offer,
            count,
            current,
        } => {
            let o = &picker.offers[*offer];
            let name = clip(&o.display_name, layout.name_width.saturating_sub(1));
            let pad = layout.name_width.saturating_sub(name.width());
            let window = o
                .context_window
                .map(compact_tokens)
                .unwrap_or_else(|| "?".into());
            let mut tail = format!(
                "{}{window}",
                " ".repeat(6usize.saturating_sub(window.len()))
            );
            if *count > 1 {
                tail.push_str(&format!("   {count} routes"));
            }
            let style = if selected {
                theme::accent()
            } else {
                Style::default()
            };
            Line::from(vec![
                marker(selected, *current),
                Span::styled(format!("{name}{}", " ".repeat(pad)), style),
                Span::styled(tail, dim),
            ])
        }
        Row::Route {
            offer,
            current,
            preferred,
            last,
        } => {
            let o = &picker.offers[*offer];
            let room = layout.cols.saturating_sub(1).saturating_sub(9);
            let cw = layout.channel_width.min(room);
            let channel = clip(&o.channel, cw.saturating_sub(2));
            let pad = cw.saturating_sub(channel.width());
            Line::from(vec![
                marker(selected, *current),
                Span::styled(
                    format!(
                        "  {} {channel}{}{}",
                        if *last { "└" } else { "├" },
                        " ".repeat(pad),
                        route_tail(o, *preferred, room.saturating_sub(cw))
                    ),
                    dim,
                ),
            ])
        }
        Row::More { hidden, open, .. } => {
            let room = layout.cols.saturating_sub(1).saturating_sub(5);
            let label = clip("All models", room);
            let tail = format!(
                " · {hidden} more · enter to {}",
                if *open { "hide" } else { "show" }
            );
            let tail = clip(&tail, room.saturating_sub(label.width()));
            Line::from(vec![
                marker(selected, false),
                Span::raw(label),
                Span::styled(tail, dim),
            ])
        }
        Row::Vendor { offer } => Line::from(vec![
            Span::raw("    "),
            Span::styled(
                clip(
                    &vendor_name(&picker.offers[*offer]),
                    layout.cols.saturating_sub(5),
                ),
                dim,
            ),
        ]),
    }
}

fn vendor_name(offer: &Offer) -> String {
    if let Some((vendor, _)) = offer.display_name.split_once(": ") {
        return vendor.to_string();
    }
    let vendor = vendor_of(offer.key());
    if vendor.is_empty() {
        "Other".into()
    } else {
        vendor.to_string()
    }
}

fn control_lines(picker: &Picker, cols: usize) -> Vec<Line<'static>> {
    let Some(offer) = picker.focused_offer() else {
        return Vec::new();
    };
    let dim = theme::dim();
    if offer.controls.is_empty() {
        return vec![Line::from(vec![
            Span::raw("  "),
            Span::styled(NO_LEVEL.to_string(), dim),
        ])];
    }
    let walked = first_enumeration(&offer.controls).map(|c| c.id.clone());
    let limit = cols.saturating_sub(1);
    let mut out = Vec::new();
    for spec in &offer.controls {
        let indent = 3 + spec.label.width();
        let mut rows: Vec<Vec<Span<'static>>> =
            vec![vec![Span::raw("  "), Span::raw(format!("{} ", spec.label))]];
        let mut at = indent;
        let mut fresh = true;
        let mut place = |rows: &mut Vec<Vec<Span<'static>>>, width: usize, at: &mut usize| {
            let wrap = *at + width > limit && !fresh;
            fresh = false;
            if wrap {
                let margin = if indent + width <= limit { indent } else { 2 };
                rows.push(vec![Span::raw(" ".repeat(margin))]);
                *at = margin;
            }
            wrap
        };
        if spec.values.is_empty() {
            rows[0].push(Span::styled("  (not settable here)".to_string(), dim));
            out.extend(rows.into_iter().map(Line::from));
            continue;
        }
        let shown = picker.effective_value(spec).map(str::to_string);
        let mut choices: Vec<(String, bool)> = Vec::new();
        if declared_default(spec).is_none() {
            choices.push(("default".into(), shown.is_none()));
        }
        for v in &spec.values {
            choices.push((v.clone(), shown.as_deref() == Some(v.as_str())));
        }
        for (word, chosen) in choices {
            let width = word.width() + 3;
            place(&mut rows, width, &mut at);
            let last = rows.last_mut().unwrap();
            if chosen {
                last.push(Span::raw(" "));
                last.push(Span::styled(format!("[{word}]"), theme::accent()));
            } else {
                last.push(Span::raw("  "));
                last.push(Span::styled(word, dim));
                last.push(Span::raw(" "));
            }
            at += width;
        }
        let mut notes: Vec<String> = Vec::new();
        if let Some(wanted) = picker.wanted_instead(spec) {
            notes.push(format!("(nearest to {wanted})"));
        }
        if walked.as_deref() == Some(spec.id.as_str()) {
            notes.push("←/→".into());
        }
        if let Some(warning) = &spec.warning {
            notes.push(warning.clone());
        }
        for note in notes {
            for (n, word) in note.split(' ').enumerate() {
                let wrapped = place(&mut rows, 2 + word.width(), &mut at);
                let gap = if n == 0 || wrapped { 2 } else { 1 };
                let shown = clip(word, limit.saturating_sub(at + gap));
                at += gap + shown.width();
                let last = rows.last_mut().unwrap();
                last.push(Span::raw(" ".repeat(gap)));
                last.push(Span::styled(shown, dim));
            }
        }
        out.extend(rows.into_iter().map(Line::from));
    }
    out
}

fn wrapped(text: &str, cols: usize) -> Vec<Line<'static>> {
    let limit = cols.saturating_sub(3).max(10);
    let mut out = Vec::new();
    let mut current = String::new();
    for word in text.split(' ') {
        if !current.is_empty() && current.width() + 1 + word.width() > limit {
            out.push(Line::styled(format!("  {current}"), theme::dim()));
            current.clear();
        }
        if !current.is_empty() {
            current.push(' ');
        }
        current.push_str(word);
    }
    if !current.is_empty() {
        out.push(Line::styled(format!("  {current}"), theme::dim()));
    }
    out
}

fn footer(picker: &Picker, applies: bool, cols: usize) -> Vec<Line<'static>> {
    let mut keys: Vec<&str> = Vec::new();
    if applies {
        let reasoning = picker
            .focused_offer()
            .is_some_and(|o| first_enumeration(&o.controls).is_some());
        keys.push("enter apply");
        if reasoning {
            keys.push("←/→ reasoning");
        }
        keys.push("tab scope");
        if picker.filter.is_empty() {
            keys.push("type to filter");
        }
    }
    keys.push(if picker.filter.is_empty() {
        "esc cancel"
    } else {
        "esc clear filter"
    });
    let limit = cols.saturating_sub(1);
    let mut out = Vec::new();
    let mut line = String::from("  ");
    let mut at = 2;
    for (index, key) in keys.iter().enumerate() {
        let width = key.width();
        if index > 0 && at + 3 + width <= limit {
            line.push_str(" · ");
            at += 3;
        } else if index > 0 {
            out.push(Line::styled(std::mem::take(&mut line), theme::dim()));
            line.push_str("  · ");
            at = 4;
        }
        line.push_str(key);
        at += width;
    }
    out.push(Line::styled(line, theme::dim()));
    out.extend(wrapped(NEXT_TURN, cols));
    out
}

fn sticky_heading(visible: &[Row], top: usize) -> Option<&Row> {
    if top >= visible.len() || matches!(visible[top], Row::Heading { .. }) {
        return None;
    }
    visible[..top]
        .iter()
        .rev()
        .find(|row| matches!(row, Row::Heading { .. }))
}

fn sticky_line(picker: &Picker, layout: &Layout, heading: &Row, window: &[Row]) -> Line<'static> {
    let covers_routes =
        matches!(window[0], Row::Model { .. }) && matches!(window.get(1), Some(Row::Route { .. }));
    let (Row::Heading { offer }, true, Row::Model { offer: model, .. }) =
        (heading, covers_routes, &window[0])
    else {
        return row_line(picker, layout, heading, false);
    };
    let room = layout.cols.saturating_sub(3);
    let shown = clip(&picker.offers[*offer].provider, room);
    let name = clip(
        &picker.offers[*model].display_name,
        room.saturating_sub(shown.width()).saturating_sub(3),
    );
    Line::from(vec![
        Span::raw("  "),
        Span::styled(shown, theme::accent()),
        Span::styled(" · ".to_string(), theme::dim()),
        Span::raw(name),
    ])
}

pub fn page_rows(height: u16) -> usize {
    (height as usize).saturating_sub(12).clamp(3, 20)
}

pub fn lines(picker: &Picker, width: u16) -> Vec<Line<'static>> {
    let cols = if width > 4 { width as usize } else { 80 };
    let mut out = vec![header(picker, cols)];
    if let Some(notice) = &picker.notice {
        out.extend(
            wrapped(notice, cols)
                .into_iter()
                .map(|l| l.style(theme::warn())),
        );
    }
    let visible = picker.rows();
    if visible.is_empty() {
        let empty = match picker.status {
            Status::Loading => "loading models…",
            Status::Failed => "the model list could not be read",
            Status::Ready if picker.filter.is_empty() => "no models configured",
            Status::Ready => "no model matches the filter",
        };
        out.extend(wrapped(empty, cols));
        if let Some(reason) = picker
            .failure
            .as_ref()
            .filter(|_| picker.status == Status::Failed)
        {
            out.extend(
                wrapped(reason, cols)
                    .into_iter()
                    .map(|l| l.style(theme::danger())),
            );
        }
        out.extend(footer(picker, false, cols));
        return out;
    }
    let window = picker.page_rows.max(1);
    let top = picker.window_top.min(visible.len() - 1);
    let end = (top + window).min(visible.len());
    let sticky = if picker.cursor == top {
        None
    } else {
        sticky_heading(&visible, top)
    };
    let first = if sticky.is_some() { top + 1 } else { top };
    let layout = Layout::of(&picker.offers, &visible[first..end], cols);
    if let Some(heading) = sticky {
        out.push(sticky_line(picker, &layout, heading, &visible[top..end]));
    }
    for (index, row) in visible[first..end].iter().enumerate() {
        out.push(row_line(
            picker,
            &layout,
            row,
            first + index == picker.cursor,
        ));
    }
    if end < visible.len() || top > 0 {
        let mut position = 0;
        let mut total = 0;
        for (index, row) in visible.iter().enumerate() {
            if !row.focusable() {
                continue;
            }
            total += 1;
            if index <= picker.cursor {
                position = total;
            }
        }
        out.push(Line::styled(
            format!(
                "  [{position}/{total}]{}",
                if picker.filter.is_empty() {
                    " · type to filter"
                } else {
                    ""
                }
            ),
            theme::dim(),
        ));
    }
    out.extend(control_lines(picker, cols));
    out.extend(footer(picker, true, cols));
    out
}
