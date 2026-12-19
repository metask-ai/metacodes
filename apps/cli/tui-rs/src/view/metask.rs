use ratatui::style::Style;
use ratatui::text::Line;

use super::login::pasted;
use super::model_picker;
use super::pane::Pane;
use super::theme;
use crate::app::metask::KeptBox;
use crate::app::metask::MetaskDialog;
use crate::app::metask::Stage;
use crate::app::metask::Standing;

pub fn kept_lines(k: &KeptBox, cols: u16) -> Vec<Line<'static>> {
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title("Sign in to Metask");
    p.blank();
    match &k.standing {
        Standing::Refused => p.line(
            theme::warn(),
            "Metask no longer accepts the stored sign-in.",
        ),
        Standing::ModelUnchosen => {
            p.line(theme::warn(), "Signed in to Metask · no model chosen yet.")
        }
        Standing::SignedIn => p.text("Signed in to Metask"),
        Standing::OnModel(model_and_level) => {
            p.text(&format!("Signed in to Metask · {model_and_level}"))
        }
    }
    p.blank();
    for (i, label) in k.labels().iter().enumerate() {
        p.option(Some(i + 1), k.sel == i, label, "");
    }
    p.blank();
    p.paragraph(
        theme::dim(),
        "Signing in again ends this sign-in at Metask, moves other metacodes windows on this machine to the new one, and forgets the /model default.",
    );
    p.blank();
    p.footer(if k.standing == Standing::ModelUnchosen {
        "↑/↓ to select · Enter to choose · Esc to close"
    } else {
        "↑/↓ to select · Enter to choose · Esc to keep"
    });
    p.lines
}

const TITLE: &str = "Sign in to Metask";

pub fn lines(d: &MetaskDialog, cols: u16) -> Vec<Line<'static>> {
    lines_for(d, cols, true)
}

pub fn lines_for(d: &MetaskDialog, cols: u16, unicode: bool) -> Vec<Line<'static>> {
    if d.stage == Stage::ChooseModel {
        return model_picker::lines_with(
            &d.picker,
            cols,
            model_picker::Options::login(TITLE, unicode),
        );
    }
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title(TITLE);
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
            if d.takes_paste() {
                pasted(&mut p, &d.address, &d.refusal);
            }
            if !d.device_code {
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
        Stage::ChooseModel => {}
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

pub fn cursor_pos_for(d: &MetaskDialog, cols: u16, unicode: bool) -> Option<(u16, u16)> {
    if d.stage == Stage::ChooseModel {
        return model_picker::cursor_pos_for(&d.picker, cols, unicode);
    }
    None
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
        p.linked_text(Style::default(), line);
    }
}
