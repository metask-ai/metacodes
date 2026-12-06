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
        format!("{} · unofficial", choice.method.text())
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
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title("Login");
    p.blank();
    match d.stage {
        Stage::Choose => choose(&mut p, d),
        Stage::How => {
            let label = &d.current().provider.label;
            p.text(&format!("Sign in to {label}"));
            p.blank();
            p.paragraph(
                Style::default(),
                &format!(
                    "{label} creates an API key on your account; what you use is billed to your {label} credits."
                ),
            );
            p.blank();
            for (i, way) in HOW_WAYS.iter().enumerate() {
                p.option(Some(i + 1), i == d.how_sel, how_label(*way), "");
            }
            if d.how_ssh {
                p.blank();
                p.paragraph(
                    theme::dim(),
                    "This looks like an SSH session: sign in on another device instead.",
                );
            }
            p.blank();
            p.footer("↑/↓ to select · Enter to continue · Esc to go back");
        }
        Stage::Starting => signing_in(&mut p, d),
        Stage::CodeEntry => {
            let label = &d.current().provider.label;
            p.text(&format!("Sign in to {label} on another device"));
            p.blank();
            p.text("1. Open this URL on any device:");
            p.raw(&d.verification_uri);
            p.text(&format!(
                "2. Approve the new API key. {label} then shows a code."
            ));
            p.text("3. Paste the code here (it works once, for 10 minutes):");
            p.blank();
            p.text(&secret_line("Code", d.secret.len()));
            p.blank();
            p.footer("Enter to finish · Esc to go back");
        }
        Stage::KeyPage => {
            let provider = &d.current().provider;
            p.text(&format!("Create an API key for {}", provider.label));
            p.blank();
            if let Some(note) = &provider.note {
                p.paragraph(theme::warn(), note);
                p.blank();
            }
            p.text("Which plan is the key for?");
            p.blank();
            for (i, page) in d.key_pages().iter().enumerate() {
                p.option(Some(i + 1), i == d.key_page, &page.label, "");
            }
            p.blank();
            p.footer("↑/↓ to select · Enter to continue · Esc to go back");
        }
        Stage::KeyEntry => {
            match d
                .key_pages()
                .get(d.key_page)
                .and_then(|page| page.url.clone())
            {
                Some(url) => {
                    p.text("Create a key on this page, then paste it here:");
                    p.blank();
                    p.raw(&url);
                }
                None => p.text(&format!(
                    "Paste the API key for {}:",
                    d.current().provider.label
                )),
            }
            p.blank();
            p.text(&secret_line("Key", d.secret.len()));
            p.blank();
            p.footer("Enter to check and store · Esc to go back");
        }
        Stage::SigningIn => signing_in(&mut p, d),
        Stage::Failed => failed(&mut p, d),
    }
    p.lines
}

fn secret_line(what: &str, len: usize) -> String {
    if len == 0 {
        format!("{what}: (paste it; it is not shown)")
    } else {
        format!("{what}: {}  ({len} characters)", mask(len))
    }
}

fn choose(p: &mut Pane, d: &LoginDialog) {
    if d.choices.is_empty() {
        p.paragraph(Style::default(), NONE_CONFIGURED);
        p.blank();
        p.footer("Esc to close");
        return;
    }
    p.paragraph(Style::default(), INTRO);
    p.blank();
    p.text("Select a provider:");
    p.blank();
    let window = d.listed_len();
    let top = d.top.min(d.choices.len().saturating_sub(window));
    if top > 0 {
        p.dim(&format!("  ↑ {top} more"));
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
        p.spans(&[
            (style, if selected { "❯ " } else { "  " }),
            (style, &row),
            (theme::dim(), &after),
        ]);
    }
    if top + window < d.choices.len() {
        p.dim(&format!("  ↓ {} more", d.choices.len() - top - window));
    }
    p.blank();
    p.footer("↑/↓ to select · Enter to sign in · Esc to cancel");
}

fn signing_in(p: &mut Pane, d: &LoginDialog) {
    p.text(&format!("Signing in to {}…", d.current().provider.label));
    p.blank();
    if d.transcript.trim_matches([' ', '\r', '\n']).is_empty() {
        p.dim("Waiting for the provider…");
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
            if line.starts_with("http://") || line.starts_with("https://") {
                p.raw(line);
            } else {
                p.paragraph(Style::default(), line);
            }
        }
    }
    p.blank();
    if d.takes_paste() {
        pasted(p, &d.address, &d.refusal);
    }
    p.footer("Esc to cancel");
}

pub fn pasted(p: &mut Pane, address: &str, refusal: &str) {
    p.paragraph(Style::default(), PASTE_ADDRESS);
    if address.is_empty() {
        p.text("Address: (paste it here)");
    } else {
        let head_end = address.find('?').unwrap_or(address.len()).min(80);
        let head: String = address.chars().take(head_end).collect();
        let n = address.len();
        p.text(&format!(
            "Address: {head}… ({n} {}) · Enter to use it",
            if n == 1 { "character" } else { "characters" }
        ));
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
        p.line(
            theme::danger(),
            &key_grant_failure_line(&d.failure, &provider.label, &retry),
        );
        p.blank();
        p.footer("Enter to retry · Esc to cancel");
        return;
    }
    if d.keyed() {
        p.line(
            theme::danger(),
            &format!(
                "The key for {} was not stored: {}",
                provider.label, d.failure
            ),
        );
        p.blank();
        p.paragraph(Style::default(), &failure_advice(&d.failure, &provider.id));
    } else {
        p.line(
            theme::danger(),
            &format!("Sign-in to {} failed: {}", provider.label, d.failure),
        );
    }
    p.blank();
    p.footer("Enter to retry · Esc to cancel");
}
