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
use crate::l10n;
use crate::text::truncate_to_width;

const SEARCH_UNDERLINE: usize = 24;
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
        Status::Loading => l10n::picker_loading_title(),
        Status::Failed => l10n::picker_unavailable_title(),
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
        let mut out = vec![Span::styled(l10n::picker_applies_to(), dim)];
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
            Span::styled(format!("{} ", l10n::picker_applies_to()), dim),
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
            title: l10n::picker_title(),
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
    let prefix_w = 2 + l10n::picker_search().width();
    let after_prefix = limit.saturating_sub(prefix_w);
    let badge =
        if picker.status == Status::Ready && !picker.filter.trim().is_empty() && after_prefix >= 16
        {
            let count = picker.match_count();
            let text = l10n::picker_matches(count as u64);
            (after_prefix >= text.width() + 4).then_some(text)
        } else {
            None
        };
    let avail = match &badge {
        Some(b) => after_prefix.saturating_sub(b.width() + 2),
        None => after_prefix,
    };
    let mut spans = vec![Span::raw("  "), Span::raw(l10n::picker_search())];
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
            let label = clip(l10n::picker_all_models(), room);
            let tail = if *open {
                l10n::picker_hide_more(hidden)
            } else {
                l10n::picker_show_more(hidden)
            };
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
        l10n::picker_other_vendor().into()
    } else {
        vendor.to_string()
    }
}

fn gutter_label(spec: &Control) -> String {
    if spec.label.eq_ignore_ascii_case("Thinking") {
        in_gutter(l10n::picker_thinking())
    } else if spec.id == "reasoning_effort" {
        in_gutter(l10n::picker_effort())
    } else {
        in_gutter(&spec.label)
    }
}

fn in_gutter(label: &str) -> String {
    let clipped = clip(label, GUTTER - 3);
    let pad = (GUTTER - 2).saturating_sub(clipped.width());
    format!("  {clipped}{}", " ".repeat(pad))
}

fn not_adjustable_line(gutter: &str, cols: usize) -> Line<'static> {
    let dim = theme::dim();
    let limit = cols.saturating_sub(1);
    let label = clip(gutter, limit);
    let rest = clip(
        l10n::picker_not_adjustable(),
        limit.saturating_sub(label.width()),
    );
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
            l10n::picker_model_default().to_string()
        } else {
            format!(" · {}", l10n::picker_model_default())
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
        return vec![not_adjustable_line(&in_gutter(l10n::picker_effort()), cols)];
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

fn usual_control_rows(cols: usize) -> usize {
    let usual = Control {
        id: "reasoning_effort".into(),
        label: "Reasoning effort".into(),
        values: ["low", "medium", "high"].map(String::from).to_vec(),
        default: None,
        warning: None,
    };
    (0..control_slots(&usual).len())
        .map(|idx| slider_lines_at(&usual, &SliderState::settled(idx), cols).len())
        .max()
        .unwrap_or(1)
}

fn control_rows(picker: &Picker, cols: usize) -> usize {
    let mut known: Vec<(&[Control], usize)> = Vec::new();
    let mut most = usual_control_rows(cols);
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

fn esc_label(picker: &Picker) -> &'static str {
    if !picker.filter.is_empty() {
        l10n::picker_key_clear()
    } else if picker.has_open_more() {
        l10n::picker_key_fold()
    } else {
        l10n::picker_key_cancel()
    }
}

#[derive(Debug, Clone, Copy)]
enum FooterKeys {
    Empty,
    More { open: bool },
    Offer { slider: bool },
}

const COUNTER_ROOM: usize = 999;

fn has_slider(offer: &Offer) -> bool {
    first_enumeration(&offer.controls).is_some_and(|spec| control_slots(spec).len() >= 2)
}

fn footer_keys(
    picker: &Picker,
    shown: FooterKeys,
    esc: &str,
    scope: Scope,
    cols: usize,
    options: Options<'_>,
) -> Vec<Vec<Span<'static>>> {
    let dim = theme::dim();
    let mut keys: Vec<Vec<Span<'static>>> = Vec::new();
    match shown {
        FooterKeys::More { open } => {
            keys.push(vec![Span::styled(l10n::picker_key_move(), dim)]);
            keys.push(vec![Span::styled(
                if open {
                    l10n::picker_key_hide()
                } else {
                    l10n::picker_key_show_all()
                },
                dim,
            )]);
            keys.push(vec![Span::styled(esc.to_string(), dim)]);
        }
        FooterKeys::Offer { slider } => {
            keys.push(vec![Span::styled(l10n::picker_key_move(), dim)]);
            if !options.show_scope || cols >= 36 {
                keys.push(vec![Span::styled(l10n::picker_key_select(), dim)]);
            } else {
                keys.push(vec![
                    Span::styled("enter ".to_string(), dim),
                    Span::styled(format!("[{}]", scope.label()), theme::accent()),
                ]);
            }
            if options.show_scope {
                keys.push(vec![Span::styled(l10n::picker_key_scope(), dim)]);
            }
            keys.push(vec![Span::styled(esc.to_string(), dim)]);
            if slider {
                keys.push(vec![Span::styled(l10n::picker_key_effort(), dim)]);
            } else {
                keys.push(vec![Span::raw(
                    " ".repeat(l10n::picker_key_effort().width()),
                )]);
            }
        }
        FooterKeys::Empty => {
            if options.allow_refresh {
                if picker.status == Status::Failed {
                    keys.push(vec![Span::styled(l10n::picker_key_retry(), dim)]);
                } else if picker.status == Status::Ready
                    && !picker.filter.is_empty()
                    && !picker.shown_list_note().is_some_and(|n| n.retryable())
                {
                    keys.push(vec![Span::styled(l10n::picker_key_refresh(), dim)]);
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
        let blank = key.iter().all(|s| s.content.trim().is_empty());
        let (joint, lead) = if blank {
            (Span::raw("   "), Span::raw("    "))
        } else {
            (
                Span::styled(" · ".to_string(), dim),
                Span::styled("  · ".to_string(), dim),
            )
        };
        if index > 0 && at + 3 + width <= limit {
            line.push(joint);
            at += 3;
        } else if index > 0 {
            out.push(std::mem::replace(&mut line, vec![lead]));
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
    let keys = footer_keys(
        picker,
        shown,
        esc_label(picker),
        picker.scope,
        cols,
        options,
    );
    key_lines(keys, cols, position)
}

fn key_rows(picker: &Picker, cols: usize, total: usize, options: Options<'_>) -> usize {
    let widest = total.max(picker.offers.len()).max(COUNTER_ROOM);
    let scope = [Scope::Session, Scope::Global, Scope::Once]
        .into_iter()
        .max_by_key(|scope| scope.label().width())
        .unwrap_or_default();
    let mut most = 1;
    for shown in [
        FooterKeys::Empty,
        FooterKeys::More { open: false },
        FooterKeys::Offer { slider: true },
    ] {
        for esc in [
            l10n::picker_key_clear(),
            l10n::picker_key_fold(),
            l10n::picker_key_cancel(),
        ] {
            let keys = footer_keys(picker, shown, esc, scope, cols, options);
            most = most.max(key_lines(keys, cols, Some((widest, widest))).len());
        }
    }
    most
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

const KEPT_ROWS: usize = 6;
const FEWEST_PAGE_ROWS: usize = 3;
const MOST_PAGE_ROWS: usize = 18;

fn fixed_rows(picker: &Picker, cols: usize, options: Options<'_>) -> usize {
    let chrome = if shows_search(picker) { 5 } else { 0 };
    let keys = key_rows(picker, cols, picker.offers.len(), options);
    1 + chrome + control_rows(picker, cols) + keys
}

pub fn page_rows(picker: &Picker, width: u16, height: u16, options: Options<'_>) -> usize {
    let fixed = fixed_rows(picker, cols_of(width), options);
    let height = height as usize;
    let roomy = height.saturating_sub(KEPT_ROWS + fixed);
    let fits = height.saturating_sub(1 + fixed);
    roomy
        .max(FEWEST_PAGE_ROWS)
        .min(fits)
        .clamp(1, MOST_PAGE_ROWS)
}

pub fn lines(picker: &Picker, width: u16, replying: bool) -> Vec<Line<'static>> {
    lines_with(picker, width, Options::standard(replying, true))
}

pub fn lines_for(picker: &Picker, width: u16, replying: bool, unicode: bool) -> Vec<Line<'static>> {
    lines_with(picker, width, Options::standard(replying, unicode))
}

fn note_line(picker: &Picker, cols: usize, options: Options<'_>) -> Option<Line<'static>> {
    let list_note = picker.shown_list_note().map(|note| {
        let style = if note == crate::app::openrouter::ListNote::Downloading {
            theme::dim()
        } else {
            theme::warn()
        };
        (note.text(), style)
    });
    let gateway_note = picker
        .gateway
        .note()
        .filter(|_| picker.status == Status::Ready)
        .map(|note| {
            let style = if picker.gateway.asked() {
                theme::dim()
            } else {
                theme::warn()
            };
            (note, style)
        });
    let note = picker
        .notice
        .clone()
        .map(|notice| (notice, theme::warn()))
        .or(list_note)
        .or(gateway_note)
        .or_else(|| {
            options
                .replying
                .then(|| (l10n::picker_next_turn().to_string(), theme::dim()))
        });
    let (text, style) = note?;
    let room = cols.saturating_sub(3);
    let shown = if text.width() <= room {
        text
    } else {
        let ellipsis = if options.unicode { "…" } else { "..." };
        format!(
            "{}{ellipsis}",
            clip(&text, room.saturating_sub(ellipsis.width()))
        )
    };
    Some(Line::from(vec![Span::raw("  "), Span::raw(shown)]).style(style))
}

fn empty_text(picker: &Picker, unicode: bool) -> String {
    match picker.status {
        Status::Loading => format!(
            "{}{}",
            l10n::picker_loading(),
            if unicode { "…" } else { "..." }
        ),
        Status::Failed => l10n::picker_unreadable().to_string(),
        Status::Ready if picker.filter.is_empty() && picker.none_configured() => {
            l10n::picker_no_providers(&picker.local_config.as_deref().unwrap_or(".env"))
        }
        Status::Ready if picker.filter.trim().is_empty() => l10n::picker_no_models().to_string(),
        Status::Ready
            if picker.shown_list_note() == Some(crate::app::openrouter::ListNote::Downloading) =>
        {
            crate::app::openrouter::still_downloading_text()
        }
        Status::Ready if picker.gateway.asked() => crate::app::gateway_list::still_asking_text(),
        Status::Ready => l10n::picker_no_match().to_string(),
    }
}

fn count_models(rows: &[Row]) -> usize {
    rows.iter()
        .filter(|row| matches!(row, Row::Model { .. }))
        .count()
}

fn count_routes(rows: &[Row]) -> usize {
    rows.iter()
        .filter(|row| matches!(row, Row::Route { .. }))
        .count()
}

fn count_folded(rows: &[Row]) -> usize {
    rows.iter()
        .filter_map(|row| match row {
            Row::More {
                hidden,
                open: false,
                ..
            } => Some(*hidden),
            _ => None,
        })
        .sum()
}

fn list_status_line(visible: &[Row], first: usize, end: usize, cols: usize) -> Line<'static> {
    let above_models = count_models(&visible[..first]);
    let above_routes = count_routes(&visible[..first]);
    let below_models = count_models(&visible[end..]);
    let below_routes = count_routes(&visible[end..]);
    let folded_below = count_folded(&visible[end..]);

    let above_text = if above_models > 0 {
        Some(l10n::picker_list_above(&above_models))
    } else if above_routes > 0 {
        Some(l10n::picker_list_routes_above(above_routes as u64))
    } else {
        None
    };

    let below_text = if below_models > 0 && folded_below > 0 {
        Some(l10n::picker_list_below_folded(&below_models, &folded_below))
    } else if below_models > 0 {
        Some(l10n::picker_list_below(&below_models))
    } else if folded_below > 0 {
        Some(l10n::picker_list_folded_below(&folded_below))
    } else if below_routes > 0 {
        Some(l10n::picker_list_routes_below(below_routes as u64))
    } else {
        None
    };

    let text = match (above_text, below_text) {
        (Some(above), Some(below)) => format!("{above} · {below}"),
        (Some(above), None) => above,
        (None, Some(below)) => below,
        (None, None) => {
            let total = count_models(visible);
            let folded = count_folded(visible);
            if folded > 0 {
                l10n::picker_list_folded(&total, &folded)
            } else if total > 0 {
                l10n::picker_list_all(&total)
            } else {
                return Line::default();
            }
        }
    };
    Line::from(vec![
        Span::raw("  "),
        Span::styled(clip(&text, cols.saturating_sub(3)), theme::dim()),
    ])
}

pub fn lines_with(picker: &Picker, width: u16, options: Options<'_>) -> Vec<Line<'static>> {
    let cols = cols_of(width);
    let mut out = vec![header(picker, cols, options)];
    let (search, _) = search_lines(picker, cols, options.unicode);
    let has_chrome = !search.is_empty();
    out.extend(search);
    match note_line(picker, cols, options) {
        Some(note) => out.push(note),
        None if has_chrome => out.push(Line::default()),
        None => {}
    }
    let window = picker.page_rows.max(1);
    let list_rows = if picker.status == Status::Loading {
        window
    } else {
        window.min(picker.tallest_list().max(1))
    };
    let visible = picker.rows();
    if visible.is_empty() {
        let mut list = wrapped(&empty_text(picker, options.unicode), cols);
        if let Some(reason) = picker
            .failure
            .as_ref()
            .filter(|_| picker.status == Status::Failed)
        {
            list.extend(
                wrapped(reason, cols)
                    .into_iter()
                    .map(|l| l.style(theme::danger())),
            );
        }
        if !has_chrome {
            out.extend(list);
            out.extend(footer(picker, FooterKeys::Empty, cols, None, options));
            return out;
        }
        let list_pad = list_rows.saturating_sub(list.len());
        out.extend(list);
        out.extend(blank_lines(list_pad));
        out.push(Line::default());
        out.push(rule_line(cols));
        out.extend(blank_lines(control_rows(picker, cols)));
        let keys = footer(picker, FooterKeys::Empty, cols, None, options);
        let key_pad = key_rows(picker, cols, 0, options).saturating_sub(keys.len());
        out.extend(keys);
        out.extend(blank_lines(key_pad));
        return out;
    }
    let top = picker.window_top.min(visible.len() - 1);
    let end = (top + window).min(visible.len());
    let sticky = if picker.cursor == top {
        None
    } else {
        sticky_heading(&visible, top)
    };
    let first = if sticky.is_some() { top + 1 } else { top };
    let layout = Layout::of(&picker.offers, &picker.resting_rows(), cols);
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
    out.extend(blank_lines(list_rows.saturating_sub(end - top)));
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
        out.push(list_status_line(&visible, first, end, cols));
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
    let keys = footer(picker, shown, cols, position, options);
    let key_pad = key_rows(picker, cols, total, options).saturating_sub(keys.len());
    out.extend(keys);
    out.extend(blank_lines(key_pad));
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

    fn routed(id: &str, region: &str, name: &str, controls: Vec<Control>) -> Offer {
        Offer {
            channel: region.into(),
            region: Some(region.into()),
            ..offer(id, "kimi-code", name, controls)
        }
    }

    fn catalog() -> Vec<Offer> {
        let three = || effort(&["low", "medium", "high"], None, None);
        let mut offers = vec![
            offer("g1", "glm", "GLM-5.3-Flash-Nice", Vec::new()),
            offer("g2", "glm", "GLM-5.3", Vec::new()),
            offer("a1", "openai", "GPT-6.3 Astra", three()),
            offer(
                "a2",
                "openai",
                "GPT-6.3 Astra Long Context Preview Edition",
                three(),
            ),
            routed("k1", "cn", "Kimi K3.1 Pro", three()),
            routed("k2", "global", "Kimi K3.1 Pro", three()),
        ];
        let mut latest = offer("r0", "router", "Router Latest", Vec::new());
        latest.model = "~router-latest".into();
        offers.push(latest);
        for n in 1..=42 {
            let name = if n == 7 {
                "Folded Vendor: An Extremely Long Folded Model Name That Must Stay Hidden"
                    .to_string()
            } else {
                format!("Folded {n}")
            };
            offers.push(offer(&format!("r{n}"), "router", &name, Vec::new()));
        }
        offers
    }

    fn ready_picker() -> Picker {
        let mut picker = Picker::open(Some("g1".into()), None);
        picker.set_page_rows(8);
        picker.adopt(Ok(catalog()));
        picker
    }

    #[derive(Debug, Clone, PartialEq, Eq)]
    struct Shape {
        height: usize,
        window_ends: Vec<usize>,
        counter_row: Option<usize>,
        select_at: Option<(usize, usize)>,
    }

    fn shape(picker: &Picker, width: u16, replying: bool) -> Shape {
        let rendered: Vec<String> = lines_with(picker, width, Options::standard(replying, true))
            .iter()
            .map(|line| line.spans.iter().map(|s| s.content.as_ref()).collect())
            .collect();
        let mut window_ends: Vec<usize> = rendered
            .iter()
            .filter_map(|line| {
                let line = line.trim_end();
                let mut tail = line.chars().rev();
                let unit = tail.next()?;
                let digit = tail.next()?;
                ((unit == 'K' || unit == 'M') && digit.is_ascii_digit()).then(|| line.width())
            })
            .collect();
        window_ends.sort_unstable();
        window_ends.dedup();
        let counter_row = rendered.iter().position(|line| {
            line.trim_end().rsplit(' ').next().is_some_and(|w| {
                w.contains('/') && w.chars().all(|c| c.is_ascii_digit() || c == '/')
            })
        });
        let select_at = rendered.iter().enumerate().find_map(|(row, line)| {
            line.find("enter select")
                .map(|at| (row, line[..at].width()))
        });
        Shape {
            height: rendered.len(),
            window_ends,
            counter_row,
            select_at,
        }
    }

    fn assert_same<T: std::fmt::Debug + PartialEq>(label: &str, seen: &[(String, T)]) {
        let first = &seen[0].1;
        assert!(
            seen.iter().all(|(_, v)| v == first),
            "{label} changed: {seen:#?}"
        );
    }

    #[test]
    fn the_list_area_keeps_its_height_while_the_filter_narrows_it_to_nothing() {
        for width in [120, 80, 50] {
            let mut picker = ready_picker();
            let mut seen = vec![("".to_string(), shape(&picker, width, false).height)];
            for c in "glm-5.3-flash-nice-zzz".chars() {
                picker.on_key(Key::Char(c));
                seen.push((picker.filter.clone(), shape(&picker, width, false).height));
            }
            assert!(picker.rows().is_empty(), "{:?}", picker.rows());
            while !picker.filter.is_empty() {
                picker.on_key(Key::Backspace);
                seen.push((picker.filter.clone(), shape(&picker, width, false).height));
            }
            assert_same(&format!("height at {width} columns"), &seen);
        }
    }

    #[test]
    fn the_key_hints_stay_in_place_on_models_with_and_without_a_slider() {
        for width in 40..=130u16 {
            let mut picker = ready_picker();
            let mut seen = Vec::new();
            for _ in 0..6 {
                let name = picker
                    .focused_offer()
                    .map_or_else(String::new, |o| o.display_name.clone());
                let s = shape(&picker, width, false);
                seen.push((name, (s.height, s.counter_row, s.select_at)));
                picker.on_key(Key::Down);
            }
            assert_same(&format!("key hints at {width} columns"), &seen);
        }
    }

    #[test]
    fn loading_notes_and_a_running_reply_do_not_change_the_height() {
        use crate::app::openrouter::ListNote;
        for width in [120, 80, 50] {
            let mut picker = Picker::open(Some("g1".into()), None);
            picker.set_page_rows(8);
            let mut seen = vec![("loading".to_string(), shape(&picker, width, false).height)];
            picker.adopt(Ok(catalog()));
            seen.push(("ready".into(), shape(&picker, width, false).height));
            seen.push(("replying".into(), shape(&picker, width, true).height));
            picker.list_note = Some(ListNote::Downloading);
            seen.push(("downloading".into(), shape(&picker, width, false).height));
            picker.notice = Some(
                "switch failed (the gateway closed the connection before it answered); the previous route is still active".into(),
            );
            seen.push(("notice".into(), shape(&picker, width, true).height));
            picker.list_note = None;
            picker.notice = None;
            seen.push(("cleared".into(), shape(&picker, width, false).height));
            assert_same(&format!("height at {width} columns"), &seen);
        }
    }

    #[test]
    fn a_short_catalog_shrinks_once_when_it_loads_and_then_holds_its_height() {
        for width in [120, 80, 50] {
            let mut picker = Picker::open(Some("g1".into()), None);
            picker.set_page_rows(18);
            let loading = shape(&picker, width, false).height;
            picker.adopt(Ok(catalog().into_iter().take(6).collect()));
            let ready = shape(&picker, width, false).height;
            assert!(ready < loading, "{ready} {loading}");
            assert_eq!(loading - ready, 18 - picker.tallest_list());
            let mut seen = vec![("ready".to_string(), ready)];
            picker.on_key(Key::Home);
            for _ in 0..8 {
                let rows = picker.rows();
                seen.push((
                    format!("{:?}", rows[picker.cursor]),
                    shape(&picker, width, false).height,
                ));
                picker.on_key(Key::Down);
            }
            for c in "glmzz".chars() {
                picker.on_key(Key::Char(c));
                seen.push((picker.filter.clone(), shape(&picker, width, false).height));
            }
            picker.on_key(Key::ClearFilter);
            seen.push(("cleared".into(), shape(&picker, width, false).height));
            assert_same(&format!("height at {width} columns"), &seen);
        }
    }

    #[test]
    fn the_all_models_row_and_route_rows_keep_the_height() {
        for width in [120, 80, 50] {
            let mut picker = ready_picker();
            picker.set_page_rows(18);
            picker.on_key(Key::Home);
            let mut seen = Vec::new();
            let mut met_more = false;
            let mut met_route = false;
            for _ in 0..12 {
                let rows = picker.rows();
                let row = &rows[picker.cursor];
                met_more |= matches!(row, Row::More { .. });
                met_route |= rows.iter().any(|r| matches!(r, Row::Route { .. }));
                seen.push((format!("{row:?}"), shape(&picker, width, false).height));
                picker.on_key(Key::Down);
            }
            assert!(met_more && met_route, "{seen:?}");
            assert_same(&format!("height at {width} columns"), &seen);
        }
    }

    #[test]
    fn the_window_column_stays_put_while_filtering_and_unfolding() {
        for width in [120, 80] {
            let mut picker = ready_picker();
            let mut seen = vec![("".to_string(), shape(&picker, width, false).window_ends)];
            for c in "glm".chars() {
                picker.on_key(Key::Char(c));
                seen.push((
                    picker.filter.clone(),
                    shape(&picker, width, false).window_ends,
                ));
            }
            picker.on_key(Key::ClearFilter);
            picker.on_key(Key::End);
            while !matches!(picker.rows()[picker.cursor], Row::More { .. }) {
                picker.on_key(Key::Up);
            }
            picker.on_key(Key::Enter);
            assert!(picker.has_open_more());
            for _ in 0..12 {
                picker.on_key(Key::Down);
                seen.push(("open".into(), shape(&picker, width, false).window_ends));
            }
            assert!(seen.iter().all(|(_, ends)| ends.len() == 1), "{seen:?}");
            assert_same(&format!("window column at {width} columns"), &seen);
        }
    }

    #[test]
    fn cycling_the_scope_keeps_the_height_on_narrow_terminals() {
        for width in 20..=40u16 {
            let mut picker = ready_picker();
            let mut seen = Vec::new();
            for _ in 0..3 {
                seen.push((
                    picker.scope.label().to_string(),
                    shape(&picker, width, false).height,
                ));
                picker.on_key(Key::CycleScope);
            }
            assert_same(&format!("height at {width} columns"), &seen);
        }
    }

    #[test]
    fn the_key_line_leaves_retrying_to_the_note_except_on_a_failed_list() {
        use crate::app::openrouter::ListNote;
        use crate::route::openrouter_listing::Failure;
        let mut picker = ready_picker();
        picker.list_note = Some(ListNote::Failed(Failure::Stalled));
        assert!(picker.shown_list_note().is_some_and(|n| n.retryable()));
        for _ in 0..12 {
            let rendered: Vec<String> = lines_with(&picker, 120, Options::standard(false, true))
                .iter()
                .map(|line| line.spans.iter().map(|s| s.content.as_ref()).collect())
                .collect();
            assert!(
                rendered.iter().any(|l| l.contains("ctrl+r retries")),
                "{rendered:#?}"
            );
            assert!(
                !rendered.iter().any(|l| l.contains("ctrl+r retry ")),
                "{rendered:#?}"
            );
            assert!(
                !rendered.iter().any(|l| l.ends_with("ctrl+r retry")),
                "{rendered:#?}"
            );
            picker.on_key(Key::Down);
        }
        let mut failed = Picker::open(None, None);
        failed.adopt(Err("offline".into()));
        let rendered: Vec<String> = lines_with(&failed, 120, Options::standard(false, true))
            .iter()
            .map(|line| line.spans.iter().map(|s| s.content.as_ref()).collect())
            .collect();
        assert!(
            rendered
                .iter()
                .any(|l| l.contains("ctrl+r retry · esc cancel")),
            "{rendered:#?}"
        );
    }

    #[test]
    fn a_catalog_with_a_long_warning_changes_the_height_once_when_it_loads() {
        for width in [80, 50] {
            let mut offers: Vec<Offer> = catalog().into_iter().take(6).collect();
            offers.push(offer(
                "w1",
                "openai",
                "GPT Warned",
                effort(
                    &["low", "high"],
                    None,
                    Some("high bills every reasoning token at the output rate, can take several minutes per turn and may be throttled during busy hours"),
                ),
            ));
            let mut picker = Picker::open(Some("g1".into()), None);
            picker.set_page_rows(3);
            let loading = shape(&picker, width, false).height;
            picker.adopt(Ok(offers));
            let ready = shape(&picker, width, false).height;
            assert!(ready > loading, "{loading} -> {ready}");
            picker.on_key(Key::Home);
            let mut seen = vec![("ready".to_string(), ready)];
            for _ in 0..8 {
                let name = picker
                    .focused_offer()
                    .map_or_else(String::new, |o| o.display_name.clone());
                seen.push((name, shape(&picker, width, false).height));
                picker.on_key(Key::Down);
            }
            assert_same(&format!("height at {width} columns"), &seen);
        }
    }

    #[test]
    fn a_failed_download_keeps_ctrl_r_on_screen_when_the_note_is_clipped() {
        use crate::app::openrouter::ListNote;
        use crate::route::openrouter_listing::Failure;
        for failure in [Failure::Connection, Failure::Stalled, Failure::ServerError] {
            let mut picker = ready_picker();
            picker.list_note = Some(ListNote::Failed(failure));
            for width in [40, 60, 79] {
                let rendered: Vec<String> =
                    lines_with(&picker, width, Options::standard(false, true))
                        .iter()
                        .map(|line| line.spans.iter().map(|s| s.content.as_ref()).collect())
                        .collect();
                assert!(
                    rendered.iter().any(|l| l.contains("ctrl+r")),
                    "{failure:?} at {width} columns: {rendered:#?}"
                );
            }
        }
    }

    #[test]
    fn an_unread_metask_list_keeps_ctrl_r_on_screen_when_the_note_is_clipped() {
        use crate::app::gateway_list::Fallback;
        use crate::app::gateway_list::Shown;
        for fallback in [Fallback::Nothing, Fallback::LastList, Fallback::KeyList] {
            let mut picker = ready_picker();
            picker.gateway = Shown::Unread {
                reason: "CoreError: the gateway closed the connection".into(),
                fallback,
            };
            for width in [40, 60, 79] {
                let rendered: Vec<String> =
                    lines_with(&picker, width, Options::standard(false, true))
                        .iter()
                        .map(|line| line.spans.iter().map(|s| s.content.as_ref()).collect())
                        .collect();
                assert!(
                    rendered.iter().any(|l| l.contains("ctrl+r")),
                    "{fallback:?} at {width} columns: {rendered:#?}"
                );
            }
        }
    }
}
