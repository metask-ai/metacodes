use ratatui::style::Style;
use ratatui::text::Line;

use super::login::pasted;
use super::pane::Columns;
use super::pane::Pane;
use super::pane::Row;
use super::theme;
use crate::app::metask::KEPT_LABELS;
use crate::app::metask::KeptBox;
use crate::app::metask::MetaskDialog;
use crate::app::metask::Stage;
use crate::app::metask::effort_label;

pub fn kept_lines(k: &KeptBox, cols: u16) -> Vec<Line<'static>> {
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title("Sign in to Metask");
    p.blank();
    if k.refused {
        p.line(
            theme::warn(),
            "Metask no longer accepts the stored sign-in.",
        );
    } else if k.model_and_level.is_empty() {
        p.text("Signed in to Metask");
    } else {
        p.text(&format!("Signed in to Metask · {}", k.model_and_level));
    }
    p.blank();
    for (i, label) in KEPT_LABELS.iter().enumerate() {
        p.option(Some(i + 1), k.sel == i, label, "");
    }
    p.blank();
    p.paragraph(
        theme::dim(),
        "Signing in again ends this sign-in at Metask, moves other metacodes windows on this machine to the new one, and forgets the /model default.",
    );
    p.blank();
    p.footer("↑/↓ to select · Enter to choose · Esc to keep");
    p.lines
}

pub fn lines(d: &MetaskDialog, cols: u16, rows: u16) -> Vec<Line<'static>> {
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title("Sign in to Metask");
    p.blank();
    match d.stage {
        Stage::ChooseWay => {
            p.option(
                Some(1),
                d.way_sel == 0,
                "Sign in with the browser on this computer",
                "",
            );
            p.option(
                Some(2),
                d.way_sel == 1,
                "Sign in with a code on another device (SSH, no browser here)",
                "",
            );
            p.blank();
            p.paragraph(
                theme::dim(),
                "This looks like an SSH session: sign in on another device instead.",
            );
            p.blank();
            p.footer("↑/↓ to select · Enter to continue · Esc to cancel");
        }
        Stage::SigningIn => {
            p.paragraph(
                Style::default(),
                if d.device_code {
                    "Confirm the code below in a browser on any device; then choose a model and a reasoning level here."
                } else {
                    "Sign in in your browser; you come back here to choose a model and a reasoning level."
                },
            );
            p.blank();
            transcript(&mut p, &d.transcript);
            p.blank();
            if !d.device_code {
                pasted(&mut p, &d.address, &d.refusal);
                p.paragraph(
                    theme::dim(),
                    "No browser on this machine? /login metask signs in with a short code instead.",
                );
                p.blank();
            }
            if !d.others.is_empty() {
                p.paragraph(
                    theme::dim(),
                    &format!("Another provider instead: /login <provider> ({})", d.others),
                );
                p.blank();
            }
            p.footer("Esc to cancel");
        }
        Stage::ChooseModel | Stage::ChooseEffort => choices(&mut p, d, rows),
        Stage::Failed => {
            p.line(theme::danger(), &format!("Sign-in failed: {}", d.failure));
            p.blank();
            p.paragraph(Style::default(), "Nothing was stored.");
            p.blank();
            p.footer("Enter to retry · Esc to close");
        }
    }
    p.lines
}

fn transcript(p: &mut Pane, text: &str) {
    if text.trim_matches([' ', '\r', '\n']).is_empty() {
        p.dim("Starting the sign-in…");
        return;
    }
    for raw in text.split('\n') {
        let line = raw.trim_matches([' ', '\r']);
        if line.is_empty() {
            continue;
        }
        if line.starts_with("http://") || line.starts_with("https://") {
            p.url(line);
        } else {
            p.paragraph(Style::default(), line);
        }
    }
}

fn choices(p: &mut Pane, d: &MetaskDialog, rows: u16) {
    let count = d.choice_count();
    p.text(if d.stage == Stage::ChooseModel {
        "Select a model:"
    } else {
        "Select a reasoning level:"
    });
    p.blank();
    let window = (rows as usize).saturating_sub(10).max(3);
    let first = if d.sel >= window {
        d.sel + 1 - window
    } else {
        0
    };
    let last = count.min(first + window);
    if first > 0 {
        p.dim(&format!("  ↑ {first} more"));
    }
    let vocabulary = d
        .chosen_model()
        .map(|m| m.vocabulary.as_str())
        .unwrap_or("neutral");
    let rows: Vec<Row> = (0..count)
        .map(|i| {
            let (label, detail) = if d.stage == Stage::ChooseModel {
                let model = &d.models[i];
                let detail = model
                    .max_input_tokens
                    .map(super::model_picker::compact_tokens)
                    .unwrap_or_default();
                (model.id.clone(), detail)
            } else {
                (effort_label(vocabulary, &d.efforts()[i]), String::new())
            };
            Row {
                number: i + 1,
                selected: i == d.sel,
                label,
                detail,
            }
        })
        .collect();
    let columns = Columns::of(&rows);
    for row in &rows[first..last] {
        p.row(row, &columns);
    }
    if last < count {
        p.dim(&format!("  ↓ {} more", count - last));
    }
    p.blank();
    p.footer(if count > 9 {
        "↑/↓ or type its number to select · Enter to choose · Esc to cancel"
    } else {
        "↑/↓ to select · Enter to choose · Esc to cancel"
    });
}
