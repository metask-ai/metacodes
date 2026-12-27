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
    p.title(crate::l10n::metask_title());
    p.blank();
    match &k.standing {
        Standing::Refused => p.paragraph(theme::warn(), crate::l10n::metask_kept_refused()),
        Standing::ModelUnchosen => p.paragraph(theme::warn(), crate::l10n::metask_kept_unchosen()),
        Standing::SignedIn => p.text(crate::l10n::metask_kept_signed_in()),
        Standing::OnModel(model_and_level) => {
            p.text(&crate::l10n::metask_kept_on_model(&model_and_level))
        }
    }
    p.blank();
    for (i, label) in k.shown_labels().iter().enumerate() {
        p.option(Some(i + 1), k.sel == i, label, "");
    }
    p.blank();
    p.paragraph(theme::dim(), crate::l10n::metask_relogin_consequence());
    p.blank();
    p.footer(if k.standing == Standing::ModelUnchosen {
        crate::l10n::metask_footer_close()
    } else {
        crate::l10n::metask_footer_keep()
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
    p.title(crate::l10n::metask_title());
    p.blank();
    match d.stage {
        Stage::ChooseWay => {
            p.option(
                Some(1),
                d.way_sel == 0,
                crate::l10n::metask_choose_browser(),
                "",
            );
            p.option(
                Some(2),
                d.way_sel == 1,
                crate::l10n::metask_choose_device(),
                "",
            );
            p.blank();
            p.paragraph(theme::dim(), crate::l10n::login_ssh_hint());
            p.blank();
            p.footer(crate::l10n::login_footer_continue());
        }
        Stage::SigningIn => {
            p.paragraph(
                Style::default(),
                if d.device_code {
                    crate::l10n::metask_device_hint()
                } else {
                    crate::l10n::metask_browser_hint()
                },
            );
            p.blank();
            transcript(&mut p, &d.transcript);
            p.blank();
            if d.takes_paste() {
                pasted(&mut p, &d.address, &d.refusal);
            }
            if !d.device_code {
                p.paragraph(theme::dim(), crate::l10n::metask_no_browser_hint());
                p.blank();
            }
            if !d.others.is_empty() {
                p.paragraph(theme::dim(), &crate::l10n::metask_other_provider(&d.others));
                p.blank();
            }
            p.footer(crate::l10n::login_footer_cancel());
        }
        Stage::ChooseModel => {}
        Stage::Failed => {
            p.paragraph(theme::danger(), &crate::l10n::metask_failed(&d.failure));
            p.blank();
            p.paragraph(Style::default(), crate::l10n::metask_nothing_stored());
            p.blank();
            p.footer(crate::l10n::metask_footer_retry());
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
        p.dim(crate::l10n::metask_starting());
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
