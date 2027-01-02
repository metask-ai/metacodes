use serde_json::Value;

use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::l10n;
use crate::l10n::Lang;
use crate::route::config_store;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "language",
    description: "Language / 语言",
    takes_args: true,
    run,
    during_reply: super::now,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    let trimmed = args.trim();
    if trimmed.is_empty() {
        let current = l10n::current().display_name();
        state.push_result(&l10n::language_list(&current));
        return vec![Effect::Redraw];
    }
    let Some(lang) = Lang::parse(trimmed) else {
        let shown = format!("\"{trimmed}\"");
        state
            .transcript
            .push(CellKind::ResultDanger, &l10n::language_usage(&shown));
        return vec![Effect::Redraw];
    };
    let name = lang.display_name();
    let Some(root) = state.state_root.clone() else {
        l10n::set(lang);
        state.push_result(&l10n::language_no_state_root(&name));
        return vec![Effect::Redraw];
    };
    let tag = lang.tag();
    match config_store::commit(&root, |doc| {
        doc.insert(l10n::LANGUAGE_KEY.into(), Value::String(tag.into()));
        Ok(())
    }) {
        Ok(_) => {
            l10n::set(lang);
            state.push_result(&l10n::language_switched(&name));
        }
        Err(err) => {
            state
                .transcript
                .push(CellKind::ResultDanger, &l10n::language_save_failed(&err));
        }
    }
    vec![Effect::Redraw]
}
