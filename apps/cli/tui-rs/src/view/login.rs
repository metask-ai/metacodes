use ratatui::style::Style;
use ratatui::text::Line;
use unicode_width::UnicodeWidthStr;

use super::pane::INDENT;
use super::pane::Pane;
use super::theme;
use crate::app::login::Choice;
use crate::app::login::HOW_WAYS;
use crate::app::login::LoginDialog;
use crate::app::login::Method;
use crate::app::login::Stage;
use crate::app::login::failure_advice;
use crate::app::login::how_label;
use crate::app::login::key_grant_failure_line;
use crate::app::login::mask;
use crate::app::login::paste_refusal_text;

pub const NONE_CONFIGURED: &str = "No configured provider supports signing in here. Providers that use an API key read it from the environment or from <state root>/config.json.";
pub const INTRO: &str =
    "Sign in to a provider; the login is stored on this machine and used by new sessions.";
pub const PASTE_ADDRESS: &str = "Browser on another computer? Once you sign in there, it ends on a page that does not load: paste that page's address here and press Enter.";

fn way_of(choice: &Choice) -> String {
    if choice.provider.unofficial {
        crate::l10n::login_method_unofficial(&choice.method.text())
    } else {
        choice.method.text().to_string()
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Form {
    Ids,
    Names,
    Flowing,
}

pub fn lines(d: &LoginDialog, cols: u16) -> Vec<Line<'static>> {
    lines_with_focus(d, cols).0
}

pub fn lines_within(d: &LoginDialog, cols: u16, rows: u16) -> Vec<Line<'static>> {
    let limit = (rows as usize).saturating_sub(1).max(1);
    let (lines, focus, foot_len) = lines_with_focus(d, cols);
    if d.stage == Stage::CodeEntry && lines.len() > limit {
        let (compact, compact_focus, compact_foot) = compact_code_entry(d, cols);
        return super::pane::fit_with_footer(compact, 2, compact_focus, compact_foot, rows);
    }
    super::pane::fit_with_footer(lines, 2, focus, foot_len, rows)
}

fn compact_code_entry(
    d: &LoginDialog,
    cols: u16,
) -> (Vec<Line<'static>>, Option<(usize, usize)>, usize) {
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title(crate::l10n::login_title());
    p.blank();
    let start = p.lines.len();
    p.url(&d.verification_uri);
    p.text(&secret_line(
        crate::l10n::login_label_code(),
        d.secret.len(),
    ));
    let focus = Some((start, p.lines.len()));
    p.blank();
    p.footer(crate::l10n::login_footer_finish());
    (p.lines, focus, p.foot_len)
}

fn lines_with_focus(
    d: &LoginDialog,
    cols: u16,
) -> (Vec<Line<'static>>, Option<(usize, usize)>, usize) {
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title(crate::l10n::login_title());
    p.blank();
    let mut focus = None;
    match d.stage {
        Stage::Choose => focus = choose(&mut p, d),
        Stage::How => {
            let label = &d.current().provider.label;
            p.text(&crate::l10n::login_how_title(&label));
            p.blank();
            p.paragraph(Style::default(), &crate::l10n::login_how_billing(&label));
            p.blank();
            let start = p.lines.len();
            for (i, way) in HOW_WAYS.iter().enumerate() {
                p.option(Some(i + 1), i == d.how_sel, how_label(*way), "");
            }
            if !HOW_WAYS.is_empty() {
                let sel_row = start + d.how_sel.min(HOW_WAYS.len() - 1);
                focus = Some((sel_row, sel_row + 1));
            }
            if d.how_ssh {
                p.blank();
                p.paragraph(theme::dim(), crate::l10n::login_ssh_hint());
            }
            p.blank();
            p.footer(crate::l10n::login_footer_continue());
        }
        Stage::Starting => {
            let start = p.lines.len();
            signing_in(&mut p, d);
            let end = p.lines.len().saturating_sub(p.foot_len + 1);
            if end > start {
                focus = Some((start, end));
            }
        }
        Stage::CodeEntry => {
            let label = &d.current().provider.label;
            p.text(&crate::l10n::login_code_title(&label));
            p.blank();
            p.text(crate::l10n::login_code_step1());
            let start = p.lines.len();
            p.url(&d.verification_uri);
            p.text(&crate::l10n::login_code_step2(&label));
            p.text(crate::l10n::login_code_step3());
            p.blank();
            p.text(&secret_line(
                crate::l10n::login_label_code(),
                d.secret.len(),
            ));
            let end = p.lines.len();
            if end > start {
                focus = Some((start, end));
            }
            p.blank();
            p.footer(crate::l10n::login_footer_finish());
        }
        Stage::KeyPage => {
            let provider = &d.current().provider;
            p.text(&crate::l10n::login_create_key_title(&provider.label));
            p.blank();
            if let Some(note) = &provider.note {
                p.paragraph(theme::warn(), note);
                p.blank();
            }
            p.text(crate::l10n::login_plan_prompt());
            p.blank();
            for (i, page) in d.key_pages().iter().enumerate() {
                p.option(Some(i + 1), i == d.key_page, &page.label, "");
            }
            p.blank();
            p.footer(crate::l10n::login_footer_continue());
        }
        Stage::KeyEntry => {
            match d
                .key_pages()
                .get(d.key_page)
                .and_then(|page| page.url.clone())
            {
                Some(url) => {
                    p.text(crate::l10n::login_key_create_on_page());
                    p.blank();
                    p.url(&url);
                }
                None => p.text(&crate::l10n::login_key_paste(&d.current().provider.label)),
            }
            p.blank();
            p.text(&secret_line(crate::l10n::login_label_key(), d.secret.len()));
            p.blank();
            p.footer(crate::l10n::login_footer_store());
        }
        Stage::SigningIn => {
            let start = p.lines.len();
            signing_in(&mut p, d);
            let end = p.lines.len().saturating_sub(p.foot_len + 1);
            if end > start {
                focus = Some((start, end));
            }
        }
        Stage::Failed => failed(&mut p, d),
    }
    (p.lines, focus, p.foot_len)
}

fn secret_line(what: &str, len: usize) -> String {
    if len == 0 {
        crate::l10n::login_secret_empty(&what)
    } else {
        crate::l10n::login_secret_masked(&what, &mask(len), &len)
    }
}

fn choose(p: &mut Pane, d: &LoginDialog) -> Option<(usize, usize)> {
    if d.choices.is_empty() {
        p.paragraph(Style::default(), crate::l10n::login_none_configured());
        p.blank();
        p.footer(crate::l10n::login_footer_close());
        return None;
    }
    p.paragraph(Style::default(), crate::l10n::login_intro());
    p.blank();
    p.text(crate::l10n::login_choose_provider());
    p.blank();
    let window = d.listed_len();
    let top = d.top.min(d.choices.len().saturating_sub(window));
    if top > 0 {
        p.dim(&crate::l10n::login_more_above(&top));
    }
    let number_w = d.choices.len().to_string().len();
    let id_w = d
        .choices
        .iter()
        .map(|c| c.provider.id.width())
        .max()
        .unwrap_or(0);
    let name_w = d
        .choices
        .iter()
        .map(|c| c.provider.label.width())
        .max()
        .unwrap_or(0);
    let way_w = d
        .choices
        .iter()
        .map(|c| way_of(c).width())
        .max()
        .unwrap_or(0);
    let room = p.cols.saturating_sub(INDENT.len() + 1);
    let lead = 2 + number_w + 2;
    let form = if lead + id_w + 2 + name_w + 2 + way_w <= room {
        Form::Ids
    } else if lead + name_w + 2 + way_w <= room {
        Form::Names
    } else {
        Form::Flowing
    };
    let mut focus = None;
    for (i, choice) in d.choices.iter().enumerate().skip(top).take(window) {
        let number = i + 1;
        let mut row = " ".repeat(number_w - number.to_string().len());
        row.push_str(&format!("{number}. "));
        let pad = |text: &str, width: usize| format!("{text}{}", " ".repeat(width - text.width()));
        match form {
            Form::Ids => {
                row.push_str(&pad(&choice.provider.id, id_w + 2));
                row.push_str(&pad(&choice.provider.label, name_w + 2));
            }
            Form::Names => row.push_str(&pad(&choice.provider.label, name_w + 2)),
            Form::Flowing => row.push_str(&choice.provider.label),
        }
        let way = way_of(choice);
        let after = if form == Form::Flowing {
            format!(" · {way}")
        } else {
            way
        };
        let selected = i == d.sel;
        let style = if selected {
            theme::accent()
        } else {
            Style::default()
        };
        if selected {
            let row_idx = p.lines.len();
            focus = Some((row_idx, row_idx + 1));
        }
        p.spans(&[
            (style, if selected { "❯ " } else { "  " }),
            (style, &row),
            (theme::dim(), &after),
        ]);
    }
    if top + window < d.choices.len() {
        p.dim(&crate::l10n::login_more_below(
            &(d.choices.len() - top - window),
        ));
    }
    p.blank();
    p.footer(crate::l10n::login_footer_choose());
    focus
}

fn signing_in(p: &mut Pane, d: &LoginDialog) {
    p.text(&crate::l10n::login_signing_in(&d.current().provider.label));
    p.blank();
    if d.transcript.trim_matches([' ', '\r', '\n']).is_empty() {
        p.dim(crate::l10n::login_waiting());
    } else {
        let mut blank_pending = false;
        for raw in d.transcript.split('\n') {
            let line = raw.trim_matches([' ', '\r']);
            if line.is_empty() {
                blank_pending = true;
                continue;
            }
            if blank_pending {
                p.blank();
            }
            blank_pending = false;
            p.linked_text(Style::default(), line);
        }
    }
    p.blank();
    if d.takes_paste() {
        pasted(p, &d.address, &d.refusal);
    }
    p.footer(crate::l10n::login_footer_cancel());
}

pub fn pasted(p: &mut Pane, address: &str, refusal: &str) {
    p.paragraph(Style::default(), crate::l10n::login_paste_address());
    if address.is_empty() {
        p.text(crate::l10n::login_address_empty());
    } else {
        let cut = address.find(['?', '#']).unwrap_or(address.len());
        let head = crate::text::truncate_to_width(&address[..cut], 60);
        let n = address.chars().count();
        p.text(&crate::l10n::login_address_entered(n as u64, &head));
    }
    if !refusal.is_empty() {
        p.paragraph(theme::warn(), &paste_refusal_text(refusal));
    }
    p.blank();
}

fn failed(p: &mut Pane, d: &LoginDialog) {
    let provider = &d.current().provider;
    if !d.pasting && d.current().method == Method::KeyGrant {
        let retry = format!("/login {}", provider.id);
        p.paragraph(
            theme::danger(),
            &key_grant_failure_line(&d.failure, &provider.label, &retry),
        );
        p.blank();
        p.footer(crate::l10n::login_footer_retry());
        return;
    }
    if d.keyed() {
        p.paragraph(
            theme::danger(),
            &crate::l10n::login_key_not_stored(&provider.label, &d.failure),
        );
        p.blank();
        p.paragraph(Style::default(), &failure_advice(&d.failure, &provider.id));
    } else {
        p.paragraph(
            theme::danger(),
            &crate::l10n::login_failed(&provider.label, &d.failure),
        );
    }
    p.blank();
    p.footer(crate::l10n::login_footer_retry());
}
