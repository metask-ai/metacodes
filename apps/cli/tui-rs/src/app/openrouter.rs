use super::Effect;
use super::UiState;
use crate::route::openrouter_listing::DISPLAY_NAME;
use crate::route::openrouter_listing::Failure;
use crate::route::openrouter_listing::PROVIDER;
use crate::route::openrouter_listing::When;
use crate::transcript::CellKind;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ListNote {
    Downloading,
    Failed(Failure),
}

impl ListNote {
    pub fn retryable(self) -> bool {
        match self {
            ListNote::Downloading => false,
            ListNote::Failed(failure) => failure.retryable(),
        }
    }

    pub fn text(self) -> String {
        match self {
            ListNote::Downloading => {
                format!("Downloading the models your {DISPLAY_NAME} account can use…")
            }
            ListNote::Failed(Failure::Refused) => {
                format!("{DISPLAY_NAME} refused the key · /login {PROVIDER}")
            }
            ListNote::Failed(failure) => format!(
                "{DISPLAY_NAME}'s model list did not download ({}) · ctrl+r retries",
                failure.text()
            ),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Trigger {
    SignIn,
    Providers,
    Startup,
    Retry,
}

impl Trigger {
    pub fn when(self) -> When {
        match self {
            Trigger::Startup => When::MissingOrStale,
            _ => When::Always,
        }
    }
}

pub const PROVIDERS_DOWNLOADING: &str = "Downloading OpenRouter's model list…";

pub fn still_downloading_text() -> String {
    format!("nothing matches yet — {DISPLAY_NAME}'s models are still downloading")
}

pub fn listed_text(count: usize) -> String {
    format!("{count} {DISPLAY_NAME} models take tools; /model lists them.")
}

pub fn not_refreshed_text(failure: Failure) -> String {
    format!(
        "{DISPLAY_NAME}'s model list did not refresh ({}); /providers refresh retries",
        failure.text()
    )
}

pub fn sync(state: &mut UiState) {
    let note = state.listing;
    if let Some(picker) = &mut state.picker {
        picker.list_note = note;
    }
}

pub fn at_start<K: crate::kernel::Kernel + ?Sized>(state: &mut UiState, kernel: &mut K) {
    let trigger = Trigger::Startup;
    let started = kernel.refresh_openrouter(trigger.when());
    let _ = self::started(state, trigger, started);
}

pub fn started(state: &mut UiState, trigger: Trigger, result: Result<bool, String>) -> Vec<Effect> {
    match result {
        Ok(true) => {
            state.listing = Some(ListNote::Downloading);
            state.listing_trigger = Some(trigger);
            if trigger == Trigger::Providers {
                state
                    .transcript
                    .push(CellKind::ResultDim, PROVIDERS_DOWNLOADING);
                state.transcript.scroll_to_bottom();
            }
            sync(state);
            vec![Effect::Redraw]
        }
        Ok(false) => Vec::new(),
        Err(_) => {
            state.listing_trigger = Some(trigger);
            listed(state, Err(Failure::Other))
        }
    }
}

pub fn listed(state: &mut UiState, result: Result<usize, Failure>) -> Vec<Effect> {
    let trigger = state.listing_trigger.take();
    let mut fx = Vec::new();
    match result {
        Ok(count) => {
            state.listing = None;
            if trigger == Some(Trigger::Providers) {
                state
                    .transcript
                    .push(CellKind::CommandResult, &listed_text(count));
                state.transcript.scroll_to_bottom();
            }
            fx.push(Effect::LoadOffers);
        }
        Err(failure) => {
            state.listing = Some(ListNote::Failed(failure));
            if trigger == Some(Trigger::Providers) {
                state
                    .transcript
                    .push(CellKind::ResultWarn, &not_refreshed_text(failure));
                state.transcript.scroll_to_bottom();
            }
        }
    }
    sync(state);
    fx.push(Effect::Redraw);
    fx
}
