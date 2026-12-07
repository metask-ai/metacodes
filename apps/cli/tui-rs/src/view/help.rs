use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Line;

use super::pane::Pane;
use super::theme;
use crate::app::help::HelpDialog;
use crate::app::help::Tab;
use crate::composer::complete::TABLE;

pub const INTRO: &str = "metacodes understands your codebase, makes edits with your permission, and runs commands, right from your terminal.";
pub const FOOTER: &str = "←/→ or tab to switch · ↑/↓ to scroll · Esc to close";
pub const NO_CUSTOM: &str = "No custom commands. Add a Skill at .claude/skills/<name>/SKILL.md.";
pub const DISMISSED: &str = "Help dialog dismissed";

pub fn lines(help: &HelpDialog, cols: u16, rows: u16) -> Vec<Line<'static>> {
    let mut p = Pane::new(cols as usize);
    p.rule();
    tabs(&mut p, help.tab);
    p.blank();
    match help.tab {
        Tab::General => {
            p.paragraph(Style::default(), INTRO);
            p.blank();
            p.title("Shortcuts");
            let grid_cols = (p.cols.saturating_sub(1)).min(u16::MAX as usize) as u16;
            for line in super::shortcut_lines(grid_cols) {
                if line.is_empty() {
                    continue;
                }
                p.text(line.trim_start_matches(' '));
            }
        }
        Tab::Commands => list(&mut p, help, rows as usize, "Browse default commands"),
        Tab::Custom => p.dim(NO_CUSTOM),
    }
    p.blank();
    p.footer(FOOTER);
    p.lines
}

fn tabs(p: &mut Pane, active: Tab) {
    let names = [
        (Tab::General, "General"),
        (Tab::Commands, "Commands"),
        (Tab::Custom, "Custom commands"),
    ];
    let on = Style::default().add_modifier(Modifier::REVERSED);
    let mut parts: Vec<(Style, &str)> =
        vec![(Style::default().add_modifier(Modifier::BOLD), "Help")];
    for (tab, name) in names {
        parts.push((Style::default(), "  "));
        parts.push((if tab == active { on } else { theme::dim() }, name));
    }
    p.spans(&parts);
}

fn list(p: &mut Pane, help: &HelpDialog, rows: usize, heading: &str) {
    let entries: Vec<_> = TABLE.iter().filter(|c| !c.hidden).collect();
    let total = entries.len();
    p.text(heading);
    p.blank();
    let visible = HelpDialog::visible_entries(rows);
    let top = help.top.min(total.saturating_sub(visible));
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
        p.dim(&format!("    {}", cmd.desc));
    }
}
