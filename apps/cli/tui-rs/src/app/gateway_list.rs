use serde_json::Value;

use crate::kernel::MetaskCredential;
use crate::kernel::ReadinessCheck;
use crate::route::start::METASK;

pub const DISPLAY_NAME: &str = "Metask";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fallback {
    Nothing,
    LastList,
    KeyList,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum Shown {
    #[default]
    AsListed,
    Asked,
    Unread {
        reason: String,
        fallback: Fallback,
    },
}

impl Shown {
    pub fn withholds(&self, provider: &str) -> bool {
        provider.eq_ignore_ascii_case(METASK)
            && matches!(
                self,
                Shown::Asked
                    | Shown::Unread {
                        fallback: Fallback::Nothing,
                        ..
                    }
            )
    }

    pub fn asked(&self) -> bool {
        matches!(self, Shown::Asked)
    }

    pub fn unread_reason(&self) -> Option<&str> {
        match self {
            Shown::Unread { reason, .. } => Some(reason),
            _ => None,
        }
    }

    pub fn note(&self) -> Option<String> {
        match self {
            Shown::AsListed => None,
            Shown::Asked => Some(asking_text()),
            Shown::Unread { reason, fallback } => Some(match fallback {
                Fallback::Nothing => unread_text(reason),
                Fallback::LastList => format!(
                    "{DISPLAY_NAME}'s model list did not refresh ({reason}); the last one is shown · ctrl+r retries"
                ),
                Fallback::KeyList => format!(
                    "{DISPLAY_NAME}'s model list could not be read ({reason}); the built-in one is shown · ctrl+r retries"
                ),
            }),
        }
    }
}

pub fn asking_text() -> String {
    format!("Asking {DISPLAY_NAME} for the models your account can use…")
}

pub fn unread_text(reason: &str) -> String {
    format!("{DISPLAY_NAME}'s model list could not be read ({reason}) · ctrl+r retries")
}

pub fn unlisted_text(reason: &str) -> String {
    format!("{DISPLAY_NAME} did not list its models: {reason}")
}

pub fn still_asking_text() -> String {
    format!("nothing matches yet — {DISPLAY_NAME}'s models are still loading")
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct GatewayList {
    held: bool,
    failure: Option<String>,
}

impl GatewayList {
    pub fn answered(&mut self, listed: &Result<String, String>) -> bool {
        let json = match listed {
            Ok(json) => json,
            Err(err) => {
                self.failure = Some(err.clone());
                return false;
            }
        };
        let refresh = serde_json::from_str::<Value>(json)
            .map(|v| v["refresh"].clone())
            .unwrap_or(Value::Null);
        match refresh["outcome"].as_str() {
            Some("listed") => {
                self.held = true;
                self.failure = None;
                true
            }
            Some("failed") => {
                self.failure = Some(refresh["reason"].as_str().unwrap_or("failed").to_string());
                false
            }
            _ => {
                self.failure = None;
                false
            }
        }
    }

    pub fn sign_in_changed(&mut self) {
        *self = Self::default();
    }

    pub fn listed_by_sign_in(&mut self) {
        self.held = true;
        self.failure = None;
    }

    pub fn shown(&self, readiness: &ReadinessCheck, asking: bool) -> Shown {
        let ReadinessCheck::Judged(ready) = readiness else {
            return Shown::AsListed;
        };
        let MetaskCredential { sign_in, key } = ready.metask;
        if !sign_in {
            return Shown::AsListed;
        }
        if asking {
            return if self.held {
                Shown::AsListed
            } else {
                Shown::Asked
            };
        }
        let Some(reason) = self.failure.clone() else {
            return Shown::AsListed;
        };
        let fallback = if self.held {
            Fallback::LastList
        } else if key {
            Fallback::KeyList
        } else {
            Fallback::Nothing
        };
        Shown::Unread { reason, fallback }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::model_picker::Picker;
    use crate::app::model_picker::Status;
    use crate::app::model_picker::parse_offers;
    use crate::kernel::Readiness;

    const BUILT_IN: &str = r#"{"offers":[
        {"offer_id":"b1","provider":"metask","model":"claude-opus-4-6","display_name":"Claude Opus 4.6"},
        {"offer_id":"d1","provider":"deepseek","model":"deepseek-flash","display_name":"DeepSeek Flash"}]}"#;

    fn ready(sign_in: bool, key: bool) -> ReadinessCheck {
        ReadinessCheck::Judged(Readiness {
            providers: vec!["metask".into(), "deepseek".into()],
            local_config: None,
            metask: MetaskCredential { sign_in, key },
        })
    }

    fn refreshed(outcome: &str, reason: &str) -> Result<String, String> {
        Ok(format!(
            r#"{{"refresh":{{"provider":"metask","outcome":"{outcome}","reason":"{reason}"}},"offers":[]}}"#
        ))
    }

    fn providers(shown: Shown) -> Vec<String> {
        let mut picker = Picker::open(None, None);
        picker.gateway = shown;
        picker.adopt(Ok(parse_offers(BUILT_IN)));
        picker.offers.into_iter().map(|o| o.provider).collect()
    }

    #[test]
    fn a_sign_in_withholds_metask_until_the_gateway_has_answered_in_this_run() {
        let mut list = GatewayList::default();
        assert_eq!(list.shown(&ready(true, false), true), Shown::Asked);
        assert_eq!(providers(Shown::Asked), vec!["deepseek"]);
        assert!(list.answered(&refreshed("listed", "")));
        assert_eq!(list.shown(&ready(true, false), false), Shown::AsListed);
        assert_eq!(list.shown(&ready(true, false), true), Shown::AsListed);
        assert_eq!(providers(Shown::AsListed), vec!["metask", "deepseek"]);
        list.sign_in_changed();
        assert_eq!(list.shown(&ready(true, false), true), Shown::Asked);
        list.listed_by_sign_in();
        assert_eq!(list.shown(&ready(true, false), true), Shown::AsListed);
    }

    #[test]
    fn a_failed_listing_names_its_reason_and_what_is_shown_instead() {
        let mut list = GatewayList::default();
        assert!(!list.answered(&refreshed("failed", "no connection")));
        let unread = |fallback| Shown::Unread {
            reason: "no connection".into(),
            fallback,
        };
        assert_eq!(
            list.shown(&ready(true, false), false),
            unread(Fallback::Nothing)
        );
        assert_eq!(providers(unread(Fallback::Nothing)), vec!["deepseek"]);
        assert_eq!(
            list.shown(&ready(true, true), false),
            unread(Fallback::KeyList)
        );
        assert_eq!(
            providers(unread(Fallback::KeyList)),
            vec!["metask", "deepseek"]
        );
        assert!(!list.answered(&Err("CoreError".into())));
        assert_eq!(
            list.shown(&ready(true, false), false),
            Shown::Unread {
                reason: "CoreError".into(),
                fallback: Fallback::Nothing
            }
        );
        list.listed_by_sign_in();
        assert!(!list.answered(&refreshed("failed", "rate limited")));
        assert_eq!(
            list.shown(&ready(true, false), false),
            Shown::Unread {
                reason: "rate limited".into(),
                fallback: Fallback::LastList
            }
        );
    }

    #[test]
    fn without_a_sign_in_metask_is_listed_as_the_kernel_lists_it() {
        let mut list = GatewayList::default();
        assert_eq!(list.shown(&ready(false, true), true), Shown::AsListed);
        assert!(!list.answered(&refreshed("not_signed_in", "")));
        assert_eq!(list.shown(&ready(false, true), false), Shown::AsListed);
        assert_eq!(
            list.shown(&ReadinessCheck::Unsupported, true),
            Shown::AsListed
        );
    }

    #[test]
    fn with_only_metask_the_picker_is_loading_and_then_failed_not_empty() {
        let only_metask =
            r#"{"offers":[{"offer_id":"b1","provider":"metask","model":"claude-opus-4-6"}]}"#;
        let mut picker = Picker::open(None, None);
        picker.gateway = Shown::Asked;
        picker.adopt(Ok(parse_offers(only_metask)));
        assert_eq!(picker.status, Status::Loading);
        assert!(picker.offers.is_empty());
        picker.gateway = Shown::Unread {
            reason: "no answer in time".into(),
            fallback: Fallback::Nothing,
        };
        picker.adopt(Ok(parse_offers(only_metask)));
        assert_eq!(picker.status, Status::Failed);
        assert_eq!(
            picker.failure.as_deref(),
            Some("Metask did not list its models: no answer in time")
        );
        picker.gateway_asked_again();
        assert_eq!(picker.status, Status::Loading);
    }
}
