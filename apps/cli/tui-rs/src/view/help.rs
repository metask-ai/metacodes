use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Line;

use super::pane::Pane;
use super::theme;
use crate::app::help::HelpDialog;
use crate::app::help::Tab;

pub const INTRO: &str = "metacodes understands your codebase, makes edits with your permission, and runs commands, right from your terminal.";
pub const FOOTER: &str = "←/→ or tab to switch · ↑/↓ to scroll · Esc to close";
pub const DISMISSED: &str = "Help dialog dismissed";

pub fn lines(
    help: &HelpDialog,
    newline: crate::term::newline::Newline,
    cols: u16,
    rows: u16,
) -> Vec<Line<'static>> {
    let mut p = Pane::new(cols as usize);
    p.rule();
    tabs(&mut p, help.tab);
    p.blank();
    let focus = match help.tab {
        Tab::General => {
            p.paragraph(Style::default(), crate::l10n::help_intro());
            p.blank();
            let start = p.lines.len();
            p.title(crate::l10n::help_shortcuts());
            let grid_cols = (p.cols.saturating_sub(1)).min(u16::MAX as usize) as u16;
            for line in super::shortcut_lines(newline, grid_cols) {
                if line.is_empty() {
                    continue;
                }
                p.text(line.trim_start_matches(' '));
            }
            let end = p.lines.len().min(start + 2);
            (end > start).then_some((start, end))
        }
        Tab::Commands => list(
            &mut p,
            help,
            rows as usize,
            cols as usize,
            crate::l10n::help_browse_commands(),
        ),
    };
    p.blank();
    p.footer(crate::l10n::help_footer());
    if cols < 80 {
        super::pane::fit_with_footer(p.lines, 2, focus, p.foot_len, rows)
    } else {
        p.lines
    }
}

fn tabs(p: &mut Pane, active: Tab) {
    let names = [
        (Tab::General, crate::l10n::help_tab_general()),
        (Tab::Commands, crate::l10n::help_tab_commands()),
    ];
    let on = Style::default().add_modifier(Modifier::REVERSED);
    let mut parts: Vec<(Style, &str)> = vec![(
        Style::default().add_modifier(Modifier::BOLD),
        crate::l10n::help_title(),
    )];
    for (tab, name) in names {
        parts.push((Style::default(), "  "));
        parts.push((if tab == active { on } else { theme::dim() }, name));
    }
    p.spans(&parts);
}

fn list(
    p: &mut Pane,
    help: &HelpDialog,
    rows: usize,
    cols: usize,
    heading: &str,
) -> Option<(usize, usize)> {
    let entries: Vec<_> = help.commands().collect();
    let total = entries.len();
    p.text(heading);
    p.blank();
    let visible = if cols < 80 {
        rows.min(total).max(1)
    } else {
        HelpDialog::visible_entries(rows)
    };
    let top = if cols < 80 {
        help.top.min(total.saturating_sub(1))
    } else {
        help.top.min(total.saturating_sub(visible))
    };
    let focus_start = p.lines.len();
    for (shown, cmd) in entries.iter().skip(top).take(visible).enumerate() {
        let shown = shown + 1;
        let more_below = shown == visible && top + visible < total;
        let more_above = shown == 1 && top > 0;
        let marker = if more_below {
            "↓ "
        } else if more_above {
            "↑ "
        } else {
            "  "
        };
        let sep = if cmd.hint.is_empty() { "" } else { " " };
        p.text(&format!("{marker}{}{sep}{}", cmd.name, cmd.hint));
        p.dim(&format!("    {}", cmd.desc.shown()));
    }
    let focus_end = p.lines.len().min(focus_start + 1);
    (focus_end > focus_start).then_some((focus_start, focus_end))
}
