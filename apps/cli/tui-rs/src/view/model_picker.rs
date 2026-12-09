use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

use super::theme;
use crate::app::model_picker::Offer;
use crate::app::model_picker::Picker;
use crate::app::model_picker::Row;
use crate::app::model_picker::Status;
use crate::app::model_picker::declared_default;
use crate::app::model_picker::first_enumeration;
use crate::app::model_picker::vendor_of;
use crate::text::truncate_to_width;

const TITLE: &str = "Model";
const PLACEHOLDER: &str = "/ type to filter";
const NEXT_TURN: &str = "a change takes effect on the next turn";
const NO_LEVEL: &str = "Reasoning effort   —";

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
    } else if picker.status == Status::Ready && used + 2 + PLACEHOLDER.len() <= room {
        spans.push(Span::raw("  "));
        spans.push(Span::styled(PLACEHOLDER.to_string(), dim));
        used += 2 + PLACEHOLDER.len();
    }
    let status = clip(status_text(picker), room.saturating_sub(used));
    if !status.is_empty() {
        let style = if picker.status == Status::Failed {
            theme::danger()
        } else {
            dim
        };
        spans.push(Span::styled(status, style));
    }
    Line::from(spans)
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
}

impl Layout {
    fn of(offers: &[Offer], rows: &[Row], cols: usize) -> Self {
        let mut longest = 12;
        for row in rows {
            if let Row::Model { offer, .. } = row {
                longest = longest.max(offers[*offer].display_name.width());
            }
        }
        let room = cols.saturating_sub(1).saturating_sub(5 + WINDOW);
        Self {
            cols,
            name_width: (longest + 2).min(room),
        }
    }
}

const WINDOW: usize = 6;

fn site(offer: &Offer) -> &str {
    offer.region.as_deref().unwrap_or(&offer.channel)
}

fn row_line(picker: &Picker, layout: &Layout, row: &Row, selected: bool) -> Line<'static> {
    let dim = theme::dim();
    match row {
        Row::Heading { offer } => {
            let name = &picker.offers[*offer].provider;
            Line::from(vec![
                Span::raw("  "),
                Span::styled(clip(name, layout.cols.saturating_sub(3)), theme::accent()),
            ])
        }
        Row::Model { offer, current, .. } => {
            let o = &picker.offers[*offer];
            let name = clip(&o.display_name, layout.name_width.saturating_sub(1));
            let pad = layout.name_width.saturating_sub(name.width());
            let window = o
                .context_window
                .map(compact_tokens)
                .unwrap_or_else(|| "?".into());
            let tail = format!(
                "{}{window}",
                " ".repeat(WINDOW.saturating_sub(window.len()))
            );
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
            last,
            ..
        } => {
            let room = layout.cols.saturating_sub(1).saturating_sub(9);
            Line::from(vec![
                marker(selected, *current),
                Span::styled(
                    format!(
                        "  {} {}",
                        if *last { "└" } else { "├" },
                        clip(site(&picker.offers[*offer]), room)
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
        let mut rest = word;
        while current.width() + rest.width() > limit {
            let cut = crate::view::pane::wrap_point(rest, limit - current.width());
            current.push_str(&rest[..cut]);
            out.push(Line::styled(format!("  {current}"), theme::dim()));
            current.clear();
            rest = &rest[cut..];
        }
        current.push_str(rest);
    }
    if !current.is_empty() {
        out.push(Line::styled(format!("  {current}"), theme::dim()));
    }
    out
}

fn footer(
    picker: &Picker,
    applies: bool,
    cols: usize,
    position: Option<(usize, usize)>,
    replying: bool,
) -> Vec<Line<'static>> {
    let dim = theme::dim();
    let mut keys: Vec<Vec<Span<'static>>> = Vec::new();
    if applies {
        keys.push(vec![
            Span::styled("enter apply to ".to_string(), dim),
            Span::styled(format!("[{}]", picker.scope.label()), theme::accent()),
        ]);
        keys.push(vec![Span::styled("tab scope".to_string(), dim)]);
    }
    if picker.status == Status::Failed {
        keys.push(vec![Span::styled("ctrl+r retry".to_string(), dim)]);
    }
    keys.push(vec![Span::styled(
        if picker.filter.is_empty() {
            "esc cancel"
        } else {
            "esc clear filter"
        }
        .to_string(),
        dim,
    )]);
    let limit = cols.saturating_sub(1);
    let mut out: Vec<Vec<Span<'static>>> = Vec::new();
    let mut line: Vec<Span<'static>> = vec![Span::raw("  ")];
    let mut at = 2;
    for (index, key) in keys.into_iter().enumerate() {
        let width: usize = key.iter().map(|s| s.content.width()).sum();
        if index > 0 && at + 3 + width <= limit {
            line.push(Span::styled(" · ".to_string(), dim));
            at += 3;
        } else if index > 0 {
            out.push(std::mem::replace(
                &mut line,
                vec![Span::styled("  · ".to_string(), dim)],
            ));
            at = 4;
        }
        line.extend(key);
        at += width;
    }
    if let Some((at_row, total)) = position {
        let place = format!("{at_row}/{total}");
        if at + 2 + place.len() <= limit {
            line.push(Span::raw(" ".repeat(limit - at - place.len())));
            line.push(Span::styled(place, dim));
        }
    }
    out.push(line);
    let mut out: Vec<Line<'static>> = out.into_iter().map(Line::from).collect();
    if replying {
        out.extend(wrapped(NEXT_TURN, cols));
    }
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

pub fn lines(picker: &Picker, width: u16, replying: bool) -> Vec<Line<'static>> {
    let cols = if width > 4 { width as usize } else { 80 };
    let mut out = vec![header(picker, cols)];
    if let Some(notice) = &picker.notice {
        out.extend(
            wrapped(notice, cols)
                .into_iter()
                .map(|l| l.style(theme::warn())),
        );
    }
    match picker.shown_list_note() {
        Some(note @ crate::app::openrouter::ListNote::Downloading) => out.extend(
            wrapped(&note.text(), cols)
                .into_iter()
                .map(|l| l.style(theme::dim())),
        ),
        Some(note) => out.extend(
            wrapped(&note.text(), cols)
                .into_iter()
                .map(|l| l.style(theme::warn())),
        ),
        None => {}
    }
    if let Some(note) = picker
        .gateway
        .note()
        .filter(|_| picker.status == Status::Ready)
    {
        let style = if picker.gateway.asked() {
            theme::dim()
        } else {
            theme::warn()
        };
        out.extend(wrapped(&note, cols).into_iter().map(|l| l.style(style)));
    }
    let visible = picker.rows();
    if visible.is_empty() {
        let empty = match picker.status {
            Status::Loading => "loading models…".to_string(),
            Status::Failed => "the model list could not be read".to_string(),
            Status::Ready if picker.filter.is_empty() && picker.none_configured() => format!(
                "no providers configured — /login, or configure {}",
                picker.local_config.as_deref().unwrap_or(".env")
            ),
            Status::Ready if picker.filter.is_empty() => "no models configured".to_string(),
            Status::Ready
                if picker.shown_list_note()
                    == Some(crate::app::openrouter::ListNote::Downloading) =>
            {
                crate::app::openrouter::still_downloading_text()
            }
            Status::Ready if picker.gateway.asked() => {
                crate::app::gateway_list::still_asking_text()
            }
            Status::Ready => "no model matches the filter".to_string(),
        };
        out.extend(wrapped(&empty, cols));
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
        out.extend(footer(picker, false, cols, None, replying));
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
    let mut position = None;
    {
        let mut at_row = 0;
        let mut total = 0;
        for (index, row) in visible.iter().enumerate() {
            if !row.focusable() {
                continue;
            }
            total += 1;
            if index <= picker.cursor {
                at_row = total;
            }
        }
        if total > 0 {
            position = Some((at_row, total));
        }
    }
    out.extend(control_lines(picker, cols));
    out.extend(footer(picker, true, cols, position, replying));
    out
}
