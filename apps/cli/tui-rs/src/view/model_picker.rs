use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;
use unicode_width::UnicodeWidthChar;
use unicode_width::UnicodeWidthStr;

use super::theme;
use crate::app::model_picker::Control;
use crate::app::model_picker::Offer;
use crate::app::model_picker::Picker;
use crate::app::model_picker::Row;
use crate::app::model_picker::Scope;
use crate::app::model_picker::Status;
use crate::app::model_picker::control_slot_index;
use crate::app::model_picker::control_slots;
use crate::app::model_picker::declared_default;
use crate::app::model_picker::first_enumeration;
use crate::app::model_picker::level_description;
use crate::app::model_picker::vendor_of;
use crate::text::truncate_to_width;

const TITLE: &str = "Model";
const SEARCH_PREFIX: &str = "Search: ";
const SEARCH_UNDERLINE: usize = 24;
const NEXT_TURN: &str = "a change takes effect on the next turn";
const GUTTER: usize = 12;
const WINDOW: usize = 6;

fn cols_of(width: u16) -> usize {
    if width > 4 { width as usize } else { 80 }
}

fn clip(text: &str, width: usize) -> String {
    truncate_to_width(text, width).to_string()
}

fn tail_clip(text: &str, max_width: usize, unicode: bool) -> String {
    if text.width() <= max_width {
        return text.to_string();
    }
    if max_width == 0 {
        return String::new();
    }
    let prefix = if unicode {
        "…"
    } else if max_width >= 4 {
        "..."
    } else {
        "."
    };
    let budget = max_width.saturating_sub(prefix.width());
    let mut tail: Vec<char> = Vec::new();
    let mut w = 0;
    for c in text.chars().rev() {
        let cw = c.width().unwrap_or(0);
        if w + cw > budget {
            break;
        }
        w += cw;
        tail.push(c);
    }
    let kept: String = tail.into_iter().rev().collect();
    format!("{prefix}{kept}")
}

fn status_text(picker: &Picker) -> &'static str {
    match picker.status {
        Status::Loading => " (loading)",
        Status::Failed => " (catalog unavailable)",
        Status::Ready => "",
    }
}

fn shows_search(picker: &Picker) -> bool {
    picker.status != Status::Failed
        && !(picker.status == Status::Ready && picker.filter.is_empty() && picker.none_configured())
}

fn scope_spans(active: Scope, wide: bool) -> Vec<Span<'static>> {
    let dim = theme::dim();
    let accent = theme::accent();
    if wide {
        let mut out = vec![Span::styled("apply to".to_string(), dim)];
        for scope in [Scope::Session, Scope::Global, Scope::Once] {
            out.push(Span::raw("  "));
            if scope == active {
                out.push(Span::styled(format!("[{}]", scope.label()), accent));
            } else {
                out.push(Span::styled(scope.label().to_string(), dim));
            }
        }
        out
    } else {
        vec![
            Span::styled("apply to ".to_string(), dim),
            Span::styled(format!("[{}]", active.label()), accent),
        ]
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Options<'a> {
    pub title: &'a str,
    pub show_scope: bool,
    pub allow_refresh: bool,
    pub replying: bool,
    pub unicode: bool,
}

impl Options<'static> {
    pub fn standard(replying: bool, unicode: bool) -> Self {
        Self {
            title: TITLE,
            show_scope: true,
            allow_refresh: true,
            replying,
            unicode,
        }
    }

    pub fn login(title: &'static str, unicode: bool) -> Self {
        Self {
            title,
            show_scope: false,
            allow_refresh: false,
            replying: false,
            unicode,
        }
    }
}

fn header(picker: &Picker, cols: usize, options: Options<'_>) -> Line<'static> {
    let dim = theme::dim();
    let accent = theme::accent();
    let limit = cols.saturating_sub(1);
    let title = clip(options.title, limit.saturating_sub(2));
    let mut used = 2 + title.width();
    let mut spans = vec![Span::raw("  "), Span::styled(title, accent)];
    let status = clip(status_text(picker), limit.saturating_sub(used));
    if !status.is_empty() {
        let style = if picker.status == Status::Failed {
            theme::danger()
        } else {
            dim
        };
        used += status.width();
        spans.push(Span::styled(status, style));
    }
    if options.show_scope
        && picker.status == Status::Ready
        && !picker.none_configured()
        && cols >= 36
    {
        let right = scope_spans(picker.scope, cols >= 68);
        let right_w: usize = right.iter().map(|s| s.content.width()).sum();
        if used + 2 + right_w <= limit {
            spans.push(Span::raw(" ".repeat(limit - used - right_w)));
            spans.extend(right);
        }
    }
    Line::from(spans)
}

fn rule_line(cols: usize) -> Line<'static> {
    let len = cols.saturating_sub(1).saturating_sub(2);
    Line::from(vec![
        Span::raw("  "),
        Span::styled("─".repeat(len), theme::dim()),
    ])
}

fn search_lines(
    picker: &Picker,
    cols: usize,
    unicode: bool,
) -> (Vec<Line<'static>>, Option<(u16, u16)>) {
    if !shows_search(picker) {
        return (Vec::new(), None);
    }
    let limit = cols.saturating_sub(1);
    let prefix_w = 2 + SEARCH_PREFIX.width();
    let after_prefix = limit.saturating_sub(prefix_w);
    let badge = if picker.status == Status::Ready && !picker.filter.is_empty() && after_prefix >= 16
    {
        let count = picker.match_count();
        let text = if count == 1 {
            "1 match".to_string()
        } else {
            format!("{count} matches")
        };
        (after_prefix >= text.width() + 4).then_some(text)
    } else {
        None
    };
    let avail = match &badge {
        Some(b) => after_prefix.saturating_sub(b.width() + 2),
        None => after_prefix,
    };
    let mut spans = vec![Span::raw("  "), Span::raw(SEARCH_PREFIX.to_string())];
    let (used, cursor_x) = if picker.filter.is_empty() {
        (prefix_w, prefix_w)
    } else {
        let text_room = avail.saturating_sub(1);
        let shown = tail_clip(&picker.filter, text_room, unicode);
        let u = prefix_w + shown.width();
        spans.push(Span::raw(shown));
        (u, u)
    };
    if let Some(b) = badge {
        let pad = limit.saturating_sub(used + b.width());
        spans.push(Span::raw(" ".repeat(pad)));
        spans.push(Span::styled(b, theme::dim()));
    }
    let cursor = (cursor_x < limit).then_some((cursor_x as u16, 1));
    let underline = Line::from(vec![
        Span::raw(" ".repeat(prefix_w.min(limit))),
        Span::styled(
            (if unicode { "─" } else { "-" }).repeat(SEARCH_UNDERLINE.min(after_prefix)),
            theme::dim(),
        ),
    ]);
    (vec![Line::from(spans), underline], cursor)
}

pub fn cursor_pos(picker: &Picker, width: u16) -> Option<(u16, u16)> {
    cursor_pos_for(picker, width, true)
}

pub fn cursor_pos_for(picker: &Picker, width: u16, unicode: bool) -> Option<(u16, u16)> {
    search_lines(picker, cols_of(width), unicode).1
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
        let longest = rows
            .iter()
            .filter_map(|row| match row {
                Row::Model { offer, .. } => Some(offers[*offer].display_name.width()),
                _ => None,
            })
            .fold(12, usize::max);
        let room = cols.saturating_sub(1).saturating_sub(5 + WINDOW);
        Self {
            cols,
            name_width: (longest + 2).min(room),
        }
    }
}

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

fn gutter_label(spec: &Control) -> String {
    if spec.label.eq_ignore_ascii_case("Thinking") {
        "  Thinking  ".to_string()
    } else if spec.id == "reasoning_effort" {
        "  Effort    ".to_string()
    } else {
        let clipped = clip(&spec.label, 9);
        let pad = 10usize.saturating_sub(clipped.width());
        format!("  {clipped}{}", " ".repeat(pad))
    }
}

fn not_adjustable_line(gutter: &str, cols: usize) -> Line<'static> {
    let dim = theme::dim();
    let limit = cols.saturating_sub(1);
    let label = clip(gutter, limit);
    let rest = clip("not adjustable", limit.saturating_sub(label.width()));
    Line::from(vec![Span::styled(label, dim), Span::styled(rest, dim)])
}

fn push_styled(spans: &mut Vec<Span<'static>>, text: &str, style: Style) {
    if text.is_empty() {
        return;
    }
    if let Some(last) = spans.last_mut()
        && last.style == style
    {
        last.content.to_mut().push_str(text);
        return;
    }
    spans.push(Span::styled(text.to_string(), style));
}

fn wrap_styled(parts: &[(String, Style)], indent: usize, cols: usize) -> Vec<Line<'static>> {
    let limit = cols.saturating_sub(1);
    let room = limit.saturating_sub(indent).max(1);
    let mut out: Vec<Line<'static>> = Vec::new();
    let mut current: Vec<Span<'static>> = Vec::new();
    let mut used = 0;

    let flush =
        |out: &mut Vec<Line<'static>>, current: &mut Vec<Span<'static>>, used: &mut usize| {
            if current.is_empty() {
                return;
            }
            let mut line = Vec::with_capacity(current.len() + 1);
            if indent > 0 {
                line.push(Span::raw(" ".repeat(indent)));
            }
            line.append(current);
            out.push(Line::from(line));
            *used = 0;
        };

    for (text, style) in parts {
        for (i, word) in text.split(' ').enumerate() {
            let leading_space = i > 0 || text.starts_with(' ');
            if word.is_empty() {
                continue;
            }
            let sep_w = usize::from(used > 0 && leading_space);
            if used > 0 && used + sep_w + word.width() > room {
                flush(&mut out, &mut current, &mut used);
            }
            if used > 0 && leading_space {
                push_styled(&mut current, " ", *style);
                used += 1;
            }
            let mut rest = word;
            while used + rest.width() > room {
                let avail = room.saturating_sub(used);
                let cut = crate::view::pane::wrap_point(rest, avail);
                let cut = if cut == 0 {
                    rest.chars().next().map_or(0, char::len_utf8)
                } else {
                    cut
                };
                if cut == 0 {
                    break;
                }
                push_styled(&mut current, &rest[..cut], *style);
                flush(&mut out, &mut current, &mut used);
                rest = &rest[cut..];
            }
            if !rest.is_empty() {
                push_styled(&mut current, rest, *style);
                used += rest.width();
            }
        }
    }
    flush(&mut out, &mut current, &mut used);
    out
}

fn node_span(i: usize, idx: usize) -> Span<'static> {
    if i < idx {
        Span::styled("●".to_string(), theme::accent())
    } else if i == idx {
        Span::styled(
            "◉".to_string(),
            theme::accent().add_modifier(Modifier::BOLD),
        )
    } else {
        Span::styled("○".to_string(), theme::dim())
    }
}

struct SliderState {
    idx: usize,
    model_default: bool,
    fallback: Option<String>,
}

impl SliderState {
    fn settled(idx: usize) -> Self {
        Self {
            idx,
            model_default: false,
            fallback: None,
        }
    }
}

fn slider_lines(picker: &Picker, offer: &Offer, spec: &Control, cols: usize) -> Vec<Line<'static>> {
    let state = SliderState {
        idx: picker.slot_index(offer, spec),
        model_default: picker.is_untouched_default(offer, spec),
        fallback: picker.route_fallback_note(offer, spec),
    };
    slider_lines_at(spec, &state, cols)
}

fn slider_lines_at(spec: &Control, state: &SliderState, cols: usize) -> Vec<Line<'static>> {
    let gutter = gutter_label(spec);
    let slots = control_slots(spec);
    if slots.len() <= 1 {
        return vec![not_adjustable_line(&gutter, cols)];
    }
    let k = slots.len();
    let idx = state.idx.min(k - 1);
    let limit = cols.saturating_sub(1);
    let avail = limit.saturating_sub(GUTTER);
    let box_w: Vec<usize> = slots.iter().map(|s| s.label.width() + 2).collect();
    let sum_boxes: usize = box_w.iter().sum();
    let min_w = 4 + sum_boxes + (k - 1);
    let active_label = &slots[idx].label;
    let dim = theme::dim();
    let accent = theme::accent();
    let thumb = accent.add_modifier(Modifier::BOLD);
    let left_style = if idx == 0 { dim } else { Style::default() };
    let right_style = if idx + 1 == k { dim } else { Style::default() };

    let mut out = Vec::new();
    let medium_min = (2 * k + 14).max(2 * k + 7 + active_label.width());

    let desc_indent = if avail >= min_w {
        let max_gap = match k {
            2 => 10,
            3 | 4 => 6,
            _ => 4,
        };
        let gap = ((avail - 4 - sum_boxes) / (k - 1)).clamp(1, max_gap);
        let mut box_start = Vec::with_capacity(k);
        let mut cur = 0;
        for &w in &box_w {
            box_start.push(cur);
            cur += w + gap;
        }
        let end_of_boxes = box_start[k - 1] + box_w[k - 1];
        let center: Vec<usize> = (0..k).map(|i| box_start[i] + box_w[i] / 2).collect();

        let mut track = vec![
            Span::raw(gutter),
            Span::styled("◀ ".to_string(), left_style),
        ];
        if center[0] > 0 {
            track.push(Span::raw(" ".repeat(center[0])));
        }
        for i in 0..k {
            track.push(node_span(i, idx));
            if i + 1 < k {
                let seg = center[i + 1].saturating_sub(center[i] + 1);
                if seg > 0 {
                    if i < idx {
                        track.push(Span::styled("━".repeat(seg), accent));
                    } else {
                        track.push(Span::styled("─".repeat(seg), dim));
                    }
                }
            }
        }
        let right_pad = end_of_boxes.saturating_sub(center[k - 1] + 1);
        if right_pad > 0 {
            track.push(Span::raw(" ".repeat(right_pad)));
        }
        track.push(Span::styled(" ▶".to_string(), right_style));
        out.push(Line::from(track));

        let mut labels = vec![Span::raw(" ".repeat(GUTTER + 2))];
        for (i, slot) in slots.iter().enumerate() {
            if i > 0 {
                labels.push(Span::raw(" ".repeat(gap)));
            }
            if i == idx {
                labels.push(Span::styled(format!("[{}]", slot.label), thumb));
            } else {
                labels.push(Span::styled(format!(" {} ", slot.label), dim));
            }
        }
        out.push(Line::from(labels));
        GUTTER
    } else if avail >= medium_min {
        let mut track = vec![
            Span::raw(gutter),
            Span::styled("◀ ".to_string(), left_style),
        ];
        for i in 0..k {
            track.push(node_span(i, idx));
            if i + 1 < k {
                if i < idx {
                    track.push(Span::styled("━".to_string(), accent));
                } else {
                    track.push(Span::styled("─".to_string(), dim));
                }
            }
        }
        track.push(Span::styled(" ▶".to_string(), right_style));
        track.push(Span::raw("  "));
        track.push(Span::styled(format!("[{active_label}]"), thumb));
        out.push(Line::from(track));
        if cols >= 44 { GUTTER } else { 2 }
    } else {
        let mini_w = 2 + k + 3 + active_label.width() + 2;
        let mut track = Vec::new();
        if GUTTER + mini_w <= limit {
            track.push(Span::raw(gutter));
            track.push(Span::styled("◀ ".to_string(), left_style));
            for i in 0..k {
                track.push(node_span(i, idx));
            }
            track.push(Span::styled(" ▶".to_string(), right_style));
            track.push(Span::raw(" "));
            track.push(Span::styled(format!("[{active_label}]"), thumb));
        } else if 2 + mini_w <= limit {
            track.push(Span::raw("  "));
            track.push(Span::styled("◀ ".to_string(), left_style));
            for i in 0..k {
                track.push(node_span(i, idx));
            }
            track.push(Span::styled(" ▶".to_string(), right_style));
            track.push(Span::raw(" "));
            track.push(Span::styled(format!("[{active_label}]"), thumb));
        } else {
            track.push(Span::raw("  "));
            track.push(Span::styled(
                clip(&format!("[{active_label}]"), limit.saturating_sub(2)),
                thumb,
            ));
        }
        out.push(Line::from(track));
        2
    };

    let mut desc_parts: Vec<(String, Style)> = Vec::new();
    if let Some(desc) = level_description(spec, &slots[idx]) {
        desc_parts.push((desc.to_string(), dim));
    }
    if state.model_default {
        let piece = if desc_parts.is_empty() {
            "model default".to_string()
        } else {
            " · model default".to_string()
        };
        desc_parts.push((piece, dim));
    }
    if let Some(note) = &state.fallback {
        let piece = if desc_parts.is_empty() {
            note.clone()
        } else {
            format!(" · {note}")
        };
        desc_parts.push((piece, dim));
    }
    if let Some(warning) = &spec.warning {
        let piece = if desc_parts.is_empty() {
            warning.clone()
        } else {
            format!(" · {warning}")
        };
        desc_parts.push((piece, theme::warn()));
    }
    if !desc_parts.is_empty() {
        out.extend(wrap_styled(&desc_parts, desc_indent, cols));
    }
    out
}

fn control_lines(picker: &Picker, cols: usize) -> Vec<Line<'static>> {
    let Some(offer) = picker.focused_offer() else {
        return Vec::new();
    };
    if offer.controls.is_empty() {
        return vec![not_adjustable_line("  Effort    ", cols)];
    }
    let mut out = Vec::new();
    for spec in &offer.controls {
        out.extend(slider_lines(picker, offer, spec, cols));
    }
    out
}

fn reachable_states(picker: &Picker, offer: &Offer, spec: &Control) -> Vec<SliderState> {
    let mut states: Vec<SliderState> = (0..control_slots(spec).len().max(1))
        .map(SliderState::settled)
        .collect();
    if declared_default(spec).is_some() {
        states.push(SliderState {
            idx: control_slot_index(spec, None),
            model_default: true,
            fallback: None,
        });
    }
    if let Some(note) = picker.route_fallback_note(offer, spec) {
        states.push(SliderState {
            idx: picker.slot_index(offer, spec),
            model_default: false,
            fallback: Some(note),
        });
    }
    states
}

fn offer_control_rows(picker: &Picker, offer: &Offer, cols: usize) -> usize {
    if offer.controls.is_empty() {
        return 1;
    }
    offer
        .controls
        .iter()
        .map(|spec| {
            reachable_states(picker, offer, spec)
                .iter()
                .map(|state| slider_lines_at(spec, state, cols).len())
                .max()
                .unwrap_or(1)
        })
        .sum()
}

fn control_rows(picker: &Picker, cols: usize) -> usize {
    let mut known: Vec<(&[Control], usize)> = Vec::new();
    let mut most = 0;
    for offer in &picker.offers {
        let shared = !offer
            .controls
            .iter()
            .any(|spec| picker.route_fallback_note(offer, spec).is_some());
        let rows = match known
            .iter()
            .find(|(controls, _)| shared && *controls == offer.controls.as_slice())
        {
            Some(&(_, rows)) => rows,
            None => {
                let rows = offer_control_rows(picker, offer, cols);
                if shared {
                    known.push((&offer.controls, rows));
                }
                rows
            }
        };
        most = most.max(rows);
    }
    most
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

const ESC_CLEAR: &str = "esc clear";
const ESC_FOLD: &str = "esc fold";
const ESC_CANCEL: &str = "esc cancel";

fn esc_label(picker: &Picker) -> &'static str {
    if !picker.filter.is_empty() {
        ESC_CLEAR
    } else if picker.has_open_more() {
        ESC_FOLD
    } else {
        ESC_CANCEL
    }
}

#[derive(Debug, Clone, Copy)]
enum FooterKeys {
    Empty,
    More { open: bool },
    Offer { slider: bool },
}

fn has_slider(offer: &Offer) -> bool {
    first_enumeration(&offer.controls).is_some_and(|spec| control_slots(spec).len() >= 2)
}

fn footer_keys(
    picker: &Picker,
    shown: FooterKeys,
    esc: &str,
    cols: usize,
    options: Options<'_>,
) -> Vec<Vec<Span<'static>>> {
    let dim = theme::dim();
    let retryable = picker.shown_list_note().is_some_and(|n| n.retryable());
    let mut keys: Vec<Vec<Span<'static>>> = Vec::new();
    match shown {
        FooterKeys::More { open } => {
            keys.push(vec![Span::styled("↑/↓ navigate".to_string(), dim)]);
            keys.push(vec![Span::styled(
                if open { "enter hide" } else { "enter show all" }.to_string(),
                dim,
            )]);
            if options.allow_refresh && retryable {
                keys.push(vec![Span::styled("ctrl+r retry".to_string(), dim)]);
            }
            keys.push(vec![Span::styled(esc.to_string(), dim)]);
        }
        FooterKeys::Offer { slider } => {
            keys.push(vec![Span::styled("↑/↓ navigate".to_string(), dim)]);
            if slider {
                keys.push(vec![Span::styled("←/→ effort".to_string(), dim)]);
            }
            if !options.show_scope || cols >= 36 {
                keys.push(vec![Span::styled("enter select".to_string(), dim)]);
            } else {
                keys.push(vec![
                    Span::styled("enter ".to_string(), dim),
                    Span::styled(format!("[{}]", picker.scope.label()), theme::accent()),
                ]);
            }
            if options.show_scope {
                keys.push(vec![Span::styled("tab scope".to_string(), dim)]);
            }
            if options.allow_refresh && retryable {
                keys.push(vec![Span::styled("ctrl+r retry".to_string(), dim)]);
            }
            keys.push(vec![Span::styled(esc.to_string(), dim)]);
        }
        FooterKeys::Empty => {
            if options.allow_refresh {
                if picker.status == Status::Failed {
                    keys.push(vec![Span::styled("ctrl+r retry".to_string(), dim)]);
                } else if picker.status == Status::Ready && !picker.filter.is_empty() {
                    keys.push(vec![Span::styled(
                        if retryable {
                            "ctrl+r retry"
                        } else {
                            "ctrl+r refresh"
                        }
                        .to_string(),
                        dim,
                    )]);
                }
            }
            keys.push(vec![Span::styled(esc.to_string(), dim)]);
        }
    }
    keys
}

fn key_lines(
    keys: Vec<Vec<Span<'static>>>,
    cols: usize,
    position: Option<(usize, usize)>,
) -> Vec<Line<'static>> {
    let dim = theme::dim();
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
            out.push(line);
        } else {
            out.push(line);
            let pad = limit.saturating_sub(place.len());
            out.push(vec![Span::raw(" ".repeat(pad)), Span::styled(place, dim)]);
        }
    } else {
        out.push(line);
    }
    out.into_iter().map(Line::from).collect()
}

fn footer(
    picker: &Picker,
    shown: FooterKeys,
    cols: usize,
    position: Option<(usize, usize)>,
    options: Options<'_>,
) -> Vec<Line<'static>> {
    let keys = footer_keys(picker, shown, esc_label(picker), cols, options);
    let mut out = key_lines(keys, cols, position);
    if options.replying {
        out.extend(wrapped(NEXT_TURN, cols));
    }
    out
}

fn key_rows(picker: &Picker, cols: usize, total: usize, options: Options<'_>) -> usize {
    let widest = total.max(picker.offers.len());
    let mut shown = vec![FooterKeys::More { open: false }];
    if picker.offers.iter().any(has_slider) {
        shown.push(FooterKeys::Offer { slider: true });
    }
    if !picker.offers.iter().all(has_slider) {
        shown.push(FooterKeys::Offer { slider: false });
    }
    shown
        .into_iter()
        .flat_map(|keys| [ESC_CLEAR, ESC_FOLD, ESC_CANCEL].map(|esc| (keys, esc)))
        .map(|(keys, esc)| {
            let keys = footer_keys(picker, keys, esc, cols, options);
            key_lines(keys, cols, Some((widest, widest))).len()
        })
        .max()
        .unwrap_or(1)
}

fn blank_lines(count: usize) -> impl Iterator<Item = Line<'static>> {
    (0..count).map(|_| Line::default())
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
    let mut spans = vec![Span::raw("  "), Span::styled(shown, theme::accent())];
    if !name.is_empty() {
        spans.push(Span::styled(" · ".to_string(), theme::dim()));
        spans.push(Span::raw(name));
    }
    Line::from(spans)
}

pub fn page_rows(height: u16) -> usize {
    (height as usize).saturating_sub(14).clamp(3, 18)
}

pub fn lines(picker: &Picker, width: u16, replying: bool) -> Vec<Line<'static>> {
    lines_with(picker, width, Options::standard(replying, true))
}

pub fn lines_for(picker: &Picker, width: u16, replying: bool, unicode: bool) -> Vec<Line<'static>> {
    lines_with(picker, width, Options::standard(replying, unicode))
}

pub fn lines_with(picker: &Picker, width: u16, options: Options<'_>) -> Vec<Line<'static>> {
    let cols = cols_of(width);
    let mut out = vec![header(picker, cols, options)];
    let (search, _) = search_lines(picker, cols, options.unicode);
    let has_chrome = !search.is_empty();
    out.extend(search);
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
            Status::Loading => if options.unicode {
                "loading models…"
            } else {
                "loading models..."
            }
            .to_string(),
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
        if has_chrome {
            out.push(rule_line(cols));
        }
        out.extend(footer(picker, FooterKeys::Empty, cols, None, options));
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
    let layout = Layout::of(&picker.offers, &visible, cols);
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
    let position = (total > 0).then_some((at_row, total));
    if has_chrome {
        out.push(rule_line(cols));
    }
    let controls = control_lines(picker, cols);
    let control_pad = control_rows(picker, cols).saturating_sub(controls.len());
    out.extend(controls);
    out.extend(blank_lines(control_pad));
    let shown = match &visible[picker.cursor.min(visible.len() - 1)] {
        Row::More { open, .. } => FooterKeys::More { open: *open },
        _ => FooterKeys::Offer {
            slider: picker.focused_offer().is_some_and(has_slider),
        },
    };
    let keys = key_lines(
        footer_keys(picker, shown, esc_label(picker), cols, options),
        cols,
        position,
    );
    let key_pad = key_rows(picker, cols, total, options).saturating_sub(keys.len());
    out.extend(keys);
    out.extend(blank_lines(key_pad));
    if options.replying {
        out.extend(wrapped(NEXT_TURN, cols));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::model_picker::Key;

    fn effort(values: &[&str], default: Option<&str>, warning: Option<&str>) -> Vec<Control> {
        vec![Control {
            id: "reasoning_effort".into(),
            label: "Reasoning effort".into(),
            values: values.iter().map(|v| v.to_string()).collect(),
            default: default.map(str::to_string),
            warning: warning.map(str::to_string),
        }]
    }

    fn offer(id: &str, provider: &str, name: &str, controls: Vec<Control>) -> Offer {
        Offer {
            offer_id: id.into(),
            revision: 1,
            provider: provider.into(),
            channel: "default".into(),
            model: name.to_ascii_lowercase().replace(' ', "-"),
            display_name: name.into(),
            protocol: "openai_chat".into(),
            context_window: Some(200_000),
            controls,
            ..Offer::default()
        }
    }

    fn mixed_picker() -> Picker {
        let four = || effort(&["low", "medium", "high", "max"], Some("high"), None);
        let offers = vec![
            offer("g1", "glm", "GLM Flash Nice", Vec::new()),
            offer("g2", "glm", "GLM Flash Plain", Vec::new()),
            offer("o1", "openai", "GPT Astra", four()),
            offer(
                "o2",
                "openai",
                "GPT Astra Warned",
                effort(
                    &["none", "low", "high", "max"],
                    None,
                    Some(
                        "the highest levels bill reasoning tokens at the output rate and can take minutes per turn",
                    ),
                ),
            ),
            offer("o3", "openai", "GPT Astra Mini", four()),
            offer(
                "o4",
                "openai",
                "GPT Single",
                effort(&["high"], Some("high"), None),
            ),
            offer("g3", "glm", "GLM Flash Last", Vec::new()),
        ];
        let mut picker = Picker::open(None, None);
        picker.adopt(Ok(offers));
        picker.set_page_rows(3);
        picker
    }

    fn heights_while_walking(picker: &mut Picker, width: u16) -> Vec<(String, usize)> {
        let focusable = picker.rows().iter().filter(|r| r.focusable()).count();
        picker.on_key(Key::Home);
        let mut seen = Vec::new();
        for _ in 0..focusable {
            let name = picker
                .focused_offer()
                .map_or_else(|| "-".to_string(), |o| o.display_name.clone());
            let height = lines_with(picker, width, Options::standard(false, true)).len();
            seen.push((name, height));
            picker.on_key(Key::Down);
        }
        seen
    }

    fn assert_steady(seen: &[(String, usize)], width: u16) {
        let first = seen[0].1;
        assert!(
            seen.iter().all(|(_, h)| *h == first),
            "picker height changed while moving the cursor at {width} columns: {seen:?}"
        );
    }

    #[test]
    fn moving_the_cursor_keeps_the_picker_height() {
        for width in [120, 80, 60, 44, 32] {
            let mut picker = mixed_picker();
            let seen = heights_while_walking(&mut picker, width);
            assert!(seen.len() >= 6, "{seen:?}");
            assert_steady(&seen, width);
        }
    }

    #[test]
    fn filtering_the_list_keeps_the_picker_height() {
        for width in [120, 80, 44] {
            let mut picker = mixed_picker();
            let unfiltered = lines_with(&picker, width, Options::standard(false, true)).len();
            for c in "glm".chars() {
                picker.on_key(Key::Char(c));
            }
            let glm = heights_while_walking(&mut picker, width);
            picker.on_key(Key::ClearFilter);
            for c in "gpt".chars() {
                picker.on_key(Key::Char(c));
            }
            let gpt = heights_while_walking(&mut picker, width);
            let mut all = vec![("unfiltered".to_string(), unfiltered)];
            all.extend(glm);
            all.extend(gpt);
            assert_steady(&all, width);
        }
    }
}
