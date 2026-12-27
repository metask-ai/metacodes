use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

use super::SPINNER_FRAMES;
use super::SPINNER_FRAMES_ASCII;
use super::pane::clipped;
use super::pane::wrap_point;
use super::theme;
use crate::app::UiState;
use crate::app::attach::Came;
use crate::app::attach::Fail;
use crate::app::attach::ForkedCopy;
use crate::app::attach::Remote;
use crate::app::attach::Takeover;
use crate::app::attach::Viewer;
use crate::app::share_text as text;
use crate::kernel::share::BusyReason;
use crate::kernel::share::HandoffSupport;
use crate::kernel::share::Holder;
use crate::kernel::share::HolderPhase;
use crate::kernel::share::Refusal;

const LEAD: &str = "   ";

const CONTINUE: (&str, &str) = ("c", "continue here");
const FORK: (&str, &str) = ("f", "fork");
const REFRESH: (&str, &str) = ("r", "refresh");
const RETRY: (&str, &str) = ("r", "retry");
const BACK: (&str, &str) = ("esc", "back");
const CANCEL: (&str, &str) = ("esc", "cancel");
const COPY_AGAIN: (&str, &str) = ("r", "copy again");
const OPEN_COPY: (&str, &str) = ("enter", "open copy");
const EXIT: (&str, &str) = ("⌃c", "exit");

#[derive(Clone, Copy, PartialEq, Eq)]
enum Dot {
    Busy,
    Quiet,
    Working,
    Plain,
}

struct Card {
    dot: Dot,
    title: String,
    right: Option<(&'static str, &'static str)>,
    body: Vec<(Style, String)>,
    keys: Vec<(&'static str, &'static str)>,
}

impl Card {
    fn new(dot: Dot, title: impl Into<String>) -> Self {
        Self {
            dot,
            title: title.into(),
            right: None,
            body: Vec::new(),
            keys: vec![REFRESH, BACK, EXIT],
        }
    }

    fn dim(mut self, line: impl Into<String>) -> Self {
        self.body.push((theme::dim(), line.into()));
        self
    }

    fn warn(mut self, line: impl Into<String>) -> Self {
        self.body.push((theme::warn(), line.into()));
        self
    }

    fn keys(mut self, keys: Vec<(&'static str, &'static str)>) -> Self {
        self.keys = keys;
        self
    }
}

pub fn lines(state: &UiState, width: u16) -> Option<Vec<Line<'static>>> {
    if !state.share.shows_card() {
        return None;
    }
    let tick = state.share.spinner(state.clock);
    if state.share.syncing().is_some() {
        let card = Card::new(Dot::Working, text::SYNCING_TITLE)
            .dim(text::SYNCING)
            .keys(vec![EXIT]);
        return Some(draw(state, card, None, tick, width));
    }
    let viewer = state.share.viewer()?;
    let card = if state.share.opening() {
        let title = match state.share.copying() {
            Some(progress) => text::copying(progress),
            None => text::OPENING.to_string(),
        };
        Card::new(Dot::Working, title).keys(vec![CANCEL, EXIT])
    } else {
        card_of(state, viewer)
    };
    Some(draw(state, card, Some(viewer), tick, width))
}

fn copy_card(copy: &ForkedCopy) -> Card {
    let missing = (copy.missing() > 0).then(|| text::copy_missing(copy.missing()));
    let failed = (copy.failed() > 0).then(|| text::copy_incomplete(copy.failed()));
    let mut keys = vec![OPEN_COPY, BACK];
    if failed.is_some() {
        keys.insert(0, COPY_AGAIN);
    }
    let mut told = failed.into_iter().chain(missing);
    let mut card = Card::new(Dot::Quiet, told.next().unwrap_or_default()).keys(keys);
    for line in told {
        card = card.warn(line);
    }
    card
}

fn card_of(state: &UiState, viewer: &Viewer) -> Card {
    if let Some(copy) = viewer.copy() {
        return copy_card(copy);
    }
    if let Some(why) = viewer.load_failure() {
        let mut card = Card::new(Dot::Quiet, text::LOAD_FAILED_TITLE)
            .warn(text::load_failed(why))
            .keys(vec![RETRY, FORK, BACK, EXIT]);
        card.right = Some(RETRY);
        return card;
    }
    let app = viewer.app();
    if matches!(viewer.takeover(), Takeover::Requesting { .. }) {
        return Card::new(Dot::Working, text::asking(app)).keys(vec![CANCEL, EXIT]);
    }
    let holder = match viewer.remote() {
        Remote::Gone => {
            return Card::new(Dot::Quiet, text::DELETED_TITLE).dim(text::DELETED);
        }
        Remote::Unavailable(why) => {
            return Card::new(Dot::Quiet, text::UNAVAILABLE_TITLE)
                .warn(why)
                .dim(text::CHECK_AGAIN);
        }
        Remote::HandingOver(to) if viewer.came() == Came::HandedOver => {
            return Card::new(Dot::Quiet, text::handing_over(to));
        }
        Remote::HandingOver(to) => {
            return Card::new(Dot::Quiet, text::HANDING_TITLE).dim(text::being_handed(to));
        }
        Remote::Held(holder) => holder,
        Remote::Free => return Card::new(Dot::Quiet, text::CHECKING_TITLE),
    };
    if matches!(viewer.takeover(), Takeover::Confirming) {
        let [first, second] = text::confirm_loop(app);
        return Card::new(Dot::Plain, first)
            .dim(second)
            .keys(vec![("enter", "continue here"), CANCEL]);
    }
    if viewer.stale(state.clock, state.share.focused) {
        return Card::new(Dot::Quiet, text::CHECKING_TITLE)
            .dim(text::CHECKING)
            .keys(vec![FORK, REFRESH, BACK, EXIT]);
    }
    held_card(state, viewer, holder)
}

fn held_card(state: &UiState, viewer: &Viewer, holder: &Holder) -> Card {
    let app = viewer.app();
    let waiting = vec![FORK, REFRESH, BACK, EXIT];
    let title = text::in_use(app);
    if holder.phase == HolderPhase::Busy(BusyReason::Migrating) {
        return Card::new(Dot::Busy, title)
            .dim(text::busy(app, BusyReason::Migrating))
            .keys(waiting);
    }
    if holder.phase == HolderPhase::Syncing {
        return Card::new(Dot::Busy, title)
            .dim(text::CHECKING)
            .keys(waiting);
    }
    if holder.handoff == HandoffSupport::Unsupported || holder.phase == HolderPhase::Unknown {
        return Card::new(Dot::Quiet, title)
            .dim(text::cannot_hand_over(app, holder))
            .keys(waiting);
    }
    let started =
        *viewer.takeover() == Takeover::Failed(Fail::Refused(Refusal::Busy(BusyReason::Run)));
    match holder.phase {
        HolderPhase::Busy(BusyReason::Run) => {
            let seconds = viewer
                .running_for(state.clock)
                .map_or(0, |ran| ran.as_secs());
            let note = if started {
                text::started_run(app)
            } else {
                text::RUNNING_NOTE.to_string()
            };
            return Card::new(Dot::Busy, text::running(app, seconds))
                .dim(note)
                .keys(waiting);
        }
        HolderPhase::Busy(BusyReason::AwaitingUser) => {
            return Card::new(Dot::Busy, title)
                .warn(text::busy(app, BusyReason::AwaitingUser))
                .keys(waiting);
        }
        HolderPhase::Busy(reason) => {
            return Card::new(Dot::Busy, title)
                .dim(text::busy(app, reason))
                .keys(waiting);
        }
        HolderPhase::Yielding => {
            return Card::new(Dot::Busy, title)
                .dim(text::CHECKING)
                .keys(waiting);
        }
        HolderPhase::Idle | HolderPhase::Syncing | HolderPhase::Unknown => {}
    }
    let title = match viewer.came() {
        Came::Opened => title,
        Came::HandedOver => text::continued(app),
    };
    let mut card = Card::new(Dot::Quiet, title);
    card = match viewer.takeover() {
        Takeover::Failed(Fail::Refused(refusal)) => card.warn(text::refused(app, *refusal)),
        Takeover::Failed(Fail::NoResponse) => card.warn(text::no_response(app, holder)),
        Takeover::Failed(Fail::Other(why)) => card.warn(crate::app::load_failure::in_words(why)),
        _ => match viewer.came() {
            Came::Opened => card.dim(text::takeover_note(app)),
            Came::HandedOver => card.dim(text::continued_note(state.share.draft().is_some())),
        },
    };
    card.right = Some(CONTINUE);
    card.keys(vec![CONTINUE, FORK, REFRESH, BACK, EXIT])
}

fn key_lines(keys: &[(&'static str, &'static str)], cols: usize) -> Vec<Line<'static>> {
    let mut rows = Vec::new();
    let mut spans = vec![Span::raw(" ")];
    let mut used = 1;
    for (key, what) in keys {
        let width = key.width() + 1 + what.width();
        if used > 1 && used + 3 + width >= cols {
            rows.push(Line::from(std::mem::replace(
                &mut spans,
                vec![Span::raw(" ")],
            )));
            used = 1;
        }
        if used > 1 {
            spans.push(Span::styled(" · ", theme::dim()));
            used += 3;
        }
        spans.push(Span::styled(*key, theme::accent()));
        spans.push(Span::raw(format!(" {what}")));
        used += width;
    }
    rows.push(Line::from(spans));
    rows
}

pub(super) fn wrapped(value: &str, width: usize) -> Vec<String> {
    let mut rest = value.trim();
    let mut out = Vec::new();
    while !rest.is_empty() {
        let cut = wrap_point(rest, width.max(1));
        out.push(rest[..cut].trim_end().to_string());
        rest = rest[cut..].trim_start();
    }
    out
}

fn draw(
    state: &UiState,
    card: Card,
    viewer: Option<&Viewer>,
    tick: usize,
    width: u16,
) -> Vec<Line<'static>> {
    let cols = usize::from(width);
    let room = cols.saturating_sub(LEAD.len() + 1).max(1);
    let mut out = Vec::new();
    for line in state
        .share
        .unreleased()
        .map(|note| wrapped(note, room))
        .unwrap_or_default()
    {
        out.push(Line::styled(format!("{LEAD}{line}"), theme::warn()));
    }
    if let Some(viewer) = viewer {
        if viewer.read_failed() {
            out.push(body_line(theme::warn(), text::READ_FAILED, room));
        } else if let Some(note) = viewer.note() {
            out.extend(
                wrapped(note, room)
                    .iter()
                    .map(|line| body_line(theme::dim(), line, room)),
            );
        }
    }
    out.push(Line::styled(
        "─".repeat(usize::from(super::rule_width(width))),
        theme::accent(),
    ));
    let (dot, dot_style) = match card.dot {
        Dot::Busy => ("●", theme::accent()),
        Dot::Quiet => ("○", theme::dim()),
        Dot::Plain => ("", theme::dim()),
        Dot::Working if state.theme.unicode() => {
            (SPINNER_FRAMES[tick % SPINNER_FRAMES.len()], theme::accent())
        }
        Dot::Working => (
            SPINNER_FRAMES_ASCII[tick % SPINNER_FRAMES_ASCII.len()],
            theme::accent(),
        ),
    };
    let lead = if dot.is_empty() {
        String::from(" ")
    } else {
        format!(" {dot} ")
    };
    let right = card
        .right
        .map(|(key, what)| (key, format!(" {what}")))
        .filter(|(key, what)| {
            lead.width() + card.title.width() + key.width() + what.width() + 3 <= cols
        });
    let bold = Style::default().add_modifier(Modifier::BOLD);
    let mut titles = wrapped(&card.title, cols.saturating_sub(lead.width() + 1)).into_iter();
    let title = titles.next().unwrap_or_default();
    let used = title.width();
    let mut row = vec![
        Span::styled(lead.clone(), dot_style),
        Span::styled(title, bold),
    ];
    if let Some((key, what)) = right {
        let gap = cols - 1 - lead.width() - used - key.width() - what.width();
        row.push(Span::raw(" ".repeat(gap)));
        row.push(Span::styled(key, theme::accent()));
        row.push(Span::raw(what));
    }
    out.push(Line::from(row));
    out.extend(titles.map(|rest| {
        Line::from(vec![
            Span::raw(" ".repeat(lead.width())),
            Span::styled(rest, bold),
        ])
    }));
    for (style, line) in &card.body {
        for piece in wrapped(line, room) {
            out.push(Line::from(vec![
                Span::raw(LEAD),
                Span::styled(piece, *style),
            ]));
        }
    }
    if let Some(viewer) = viewer {
        if let Some(draft) = state.share.draft() {
            let (shown, _) = clipped(&format!("Draft kept: {}", text::draft_line(draft)), room);
            out.push(Line::from(vec![
                Span::raw(LEAD),
                Span::styled(shown, theme::dim()),
            ]));
        }
        if viewer.flashing(state.clock) {
            out.push(body_line(
                theme::warn(),
                &text::read_only(viewer.app()),
                room,
            ));
        }
    }
    out.push(Line::raw(""));
    match state.exit_hint() {
        Some(hint) => out.push(Line::styled(format!(" {hint}"), theme::dim())),
        None => out.extend(key_lines(&card.keys, cols)),
    }
    out
}

fn body_line(style: Style, value: &str, room: usize) -> Line<'static> {
    let (shown, _) = clipped(value, room);
    Line::from(vec![Span::raw(LEAD), Span::styled(shown, style)])
}

pub fn unseen(state: &UiState) -> Option<String> {
    let count = state.share.viewer()?.unseen();
    (count > 0).then(|| text::unseen(count))
}

pub fn notice_lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    let room = usize::from(width).saturating_sub(LEAD.len()).max(1);
    let unread = state
        .share
        .viewer()
        .filter(|viewer| viewer.read_failed() && !state.share.shows_card())
        .map(|_| text::READ_FAILED);
    let note = if state.share.opening() {
        state.share.notice.as_deref().or(Some(text::OPENING))
    } else {
        state
            .share
            .notice
            .as_deref()
            .filter(|note| unread.is_none() || *note != text::SYNCING_TITLE)
    };
    [
        (state.share.unreleased(), theme::warn()),
        (unread, theme::warn()),
        (note, theme::dim()),
    ]
    .into_iter()
    .flat_map(|(note, style)| {
        note.map(|note| wrapped(note, room))
            .unwrap_or_default()
            .into_iter()
            .map(move |line| Line::styled(format!("  {line}"), style))
    })
    .collect()
}

pub fn footer(state: &UiState) -> Option<String> {
    if state.share.entering_command() {
        return Some("esc back".to_string());
    }
    if state.share.opening() {
        return Some("esc cancel".to_string());
    }
    state
        .share
        .yielding()
        .map(|yielding| yielding.app().map(text::handing_over).unwrap_or_default())
}
