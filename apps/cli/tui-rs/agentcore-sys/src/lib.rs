#![allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all
)]

include!(concat!(env!("OUT_DIR"), "/agentcore_sdk.rs"));

pub const SUPPORTS_SESSIONS_DIR: bool = cfg!(agentcore_has_sessions_dir);
pub const SUPPORTS_METASK_LIST_ROUTE: bool = raw::METASK_AGENTCORE_ABI_REVISION >= 32;
pub const ABI_REVISION: u32 = raw::METASK_AGENTCORE_ABI_REVISION;
pub const BUNDLE_VERSION: &str = env!("METASK_AGENTCORE_BUNDLE_VERSION");

#[cfg(agentcore_has_sessions_dir)]
pub fn set_runtime_settings_sessions_dir(
    settings: &mut raw::metask_agentcore_runtime_settings_v1,
    sessions_dir: raw::metask_agentcore_bytes_view_v1,
) -> bool {
    settings.sessions_dir = sessions_dir;
    true
}

#[cfg(not(agentcore_has_sessions_dir))]
pub fn set_runtime_settings_sessions_dir(
    _settings: &mut raw::metask_agentcore_runtime_settings_v1,
    _sessions_dir: raw::metask_agentcore_bytes_view_v1,
) -> bool {
    false
}
