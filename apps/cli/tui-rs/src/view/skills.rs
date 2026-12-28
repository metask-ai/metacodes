use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Line;

use super::pane::Pane;
use super::search_bar;
use super::sessions::padded;
use super::theme;
use crate::app::skills::Mode;
use crate::app::skills::SkillState;
use crate::app::skills::SkillsDialog;
use crate::app::skills::list_rows;
use crate::app::skills::token_estimate;
use crate::app::skills::unbound_notice;

pub const PLACEHOLDER: &str = "Search skills…";
pub const NOT_LOADED: &str =
    "The skill catalog did not load; run with METACODES_LOG=warn to see why.";
pub const EMPTY: &str = "No skills installed. Add one at .claude/skills/<name>/SKILL.md";
pub const EMPTY_ALSO: &str =
    "(also read: ~/.claude/skills, .agents/skills, .codex/skills, .metacodes/skills)";
pub const LIST_HINT: &str = "enter/space to cycle, / to search, Esc to close";
pub const SEARCH_HINT: &str = "type to filter · ↓/enter to select · esc to clear";

pub fn lines(dialog: &SkillsDialog, cols: u16, rows: u16) -> Vec<Line<'static>> {
    lines_for(dialog, cols, rows, true)
}

pub fn lines_for(dialog: &SkillsDialog, cols: u16, rows: u16, unicode: bool) -> Vec<Line<'static>> {
    render(dialog, cols, rows, unicode).0
}

pub fn cursor_pos_for(
    dialog: &SkillsDialog,
    cols: u16,
    rows: u16,
    unicode: bool,
) -> Option<(u16, u16)> {
    render(dialog, cols, rows, unicode).1
}

fn render(
    dialog: &SkillsDialog,
    cols: u16,
    rows: u16,
    unicode: bool,
) -> (Vec<Line<'static>>, Option<(u16, u16)>) {
    let mut d = dialog.clone();
    let visible = list_rows(rows as usize);
    d.scroll_into_view(visible);
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title("Skills");
    let total = d.records().len();
    let matched = d.matched();
    let count = if d.query.is_empty() {
        format!("{total} skill{}", if total == 1 { "" } else { "s" })
    } else {
        format!("{}/{total} skills", matched.len())
    };
    let hint = match d.mode {
        Mode::List => LIST_HINT,
        Mode::Search => SEARCH_HINT,
    };
    p.dim(&format!("{count} · {hint}"));
    p.blank();
    let (search_lines, search_cursor) =
        search_bar::render(&d.query, p.lines.len(), p.cols, unicode);
    p.lines.extend(search_lines);
    let cursor = (d.mode == Mode::Search).then_some(search_cursor).flatten();
    if let Some(why) = &d.unbound {
        p.line(theme::warn(), &unbound_notice(why));
        p.blank();
    }
    let Some(catalog) = &d.catalog else {
        p.text(NOT_LOADED);
        return (p.lines, cursor);
    };
    if total == 0 {
        p.text(EMPTY);
        p.dim(EMPTY_ALSO);
    } else if matched.is_empty() {
        p.dim(&format!("No skills match \"{}\"", d.query));
    } else {
        for (i, &index) in matched.iter().enumerate().skip(d.top).take(visible) {
            row(&mut p, &d, index, d.mode == Mode::List && i == d.sel);
        }
        if d.top + visible < matched.len() {
            p.dim(&format!("  ↓ {} more", matched.len() - d.top - visible));
        }
    }
    if catalog.issue_count != 0 {
        p.blank();
        let n = catalog.issue_count;
        p.line(
            theme::warn(),
            &format!(
                "{n} skill{} did not load · metacodes doctor",
                if n == 1 { "" } else { "s" }
            ),
        );
    }
    (p.lines, cursor)
}

fn row(p: &mut Pane, d: &SkillsDialog, index: usize, selected: bool) {
    let record = &d.records()[index];
    let state = d.current[index];
    let (glyph, color) = match state {
        SkillState::On => ("✔", theme::success()),
        SkillState::NameOnly => ("●", Style::default()),
        SkillState::UserOnly => ("◯", theme::warn()),
        SkillState::Off => ("✘", theme::danger()),
    };
    let emphasis = if selected {
        Style::default().add_modifier(Modifier::BOLD)
    } else {
        Style::default()
    };
    let label = padded(state.label(), 11);
    let detail = format!(" · {} · {}", record.scope, token_estimate(record));
    let pointer = if selected { "❯ " } else { "  " };
    p.spans(&[
        (
            if selected {
                theme::accent()
            } else {
                Style::default()
            },
            pointer,
        ),
        (color, glyph),
        (Style::default(), " "),
        (emphasis, &label),
        (emphasis, &record.name),
        (theme::dim(), &detail),
    ]);
}

#[cfg(test)]
mod tests {
    use super::padded;

    #[test]
    fn a_wide_state_label_keeps_the_name_column() {
        assert_eq!(padded("on", 11), format!("{:<11}", "on"));
        assert_eq!(padded("仅限用户", 11), "仅限用户   ");
    }
}
