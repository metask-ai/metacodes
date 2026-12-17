use super::Effect;
use super::UiState;
use crate::route::openrouter_listing::DISPLAY_NAME;
use crate::route::openrouter_listing::Failure;
use crate::route::openrouter_listing::PROVIDER;
use crate::route::openrouter_listing::When;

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
                "ctrl+r retries · {DISPLAY_NAME}'s model list did not download ({})",
                failure.text()
            ),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Trigger {
    SignIn,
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

pub fn still_downloading_text() -> String {
    format!("nothing matches yet — {DISPLAY_NAME}'s models are still downloading")
}

pub fn sync(state: &mut UiState) {
    let note = state.listing;
    if let Some(picker) = &mut state.picker {
        picker.list_note = note;
    }
}

pub fn at_start<K: crate::kernel::Kernel + ?Sized>(state: &mut UiState, kernel: &mut K) {
    let started = kernel.refresh_openrouter(Trigger::Startup.when());
    let _ = self::started(state, started);
}

pub fn started(state: &mut UiState, result: Result<bool, String>) -> Vec<Effect> {
    match result {
        Ok(true) => {
            state.listing = Some(ListNote::Downloading);
            sync(state);
            vec![Effect::Redraw]
        }
        Ok(false) => Vec::new(),
        Err(_) => listed(state, Err(Failure::Other)),
    }
}

pub fn listed(state: &mut UiState, result: Result<usize, Failure>) -> Vec<Effect> {
    let mut fx = Vec::new();
    match result {
        Ok(_) => {
            state.listing = None;
            fx.push(Effect::LoadOffers);
        }
        Err(failure) => {
            state.listing = Some(ListNote::Failed(failure));
        }
    }
    sync(state);
    fx.push(Effect::Redraw);
    fx
}
