use std::env::VarError;

pub const LINK_ENV: &str = "METASK_AGENTCORE_LINK";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkMode {
    Static,
    External,
}

pub fn parse_link_mode(value: Result<String, VarError>) -> Result<LinkMode, String> {
    match value {
        Err(VarError::NotPresent) => Ok(LinkMode::Static),
        Ok(value) if value.is_empty() || value == "static" => Ok(LinkMode::Static),
        Ok(value) if value == "external" => Ok(LinkMode::External),
        Ok(value) => Err(format!(
            "invalid {LINK_ENV} value '{value}'; expected 'static' or 'external'"
        )),
        Err(VarError::NotUnicode(_)) => Err(format!(
            "invalid non-UTF-8 {LINK_ENV} value; expected 'static' or 'external'"
        )),
    }
}
