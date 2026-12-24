#![allow(
    non_camel_case_types,
    non_snake_case,
    non_upper_case_globals,
    dead_code,
    clippy::all
)]

include!(concat!(env!("OUT_DIR"), "/agentcore_sdk.rs"));

pub const SUPPORTS_SESSIONS_DIR: bool = cfg!(agentcore_has_sessions_dir);
pub const SUPPORTS_AUTO_TITLE: bool = cfg!(agentcore_has_auto_title);
pub const SUPPORTS_RENAME_SESSION: bool = cfg!(agentcore_has_rename_session);
pub const SUPPORTS_SHARED_SESSIONS: bool = cfg!(agentcore_has_shared_sessions);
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

#[cfg(agentcore_has_auto_title)]
pub fn request_auto_title(create: &mut raw::metask_agentcore_session_create_config_v1) -> bool {
    create.auto_title_code = raw::METASK_AGENTCORE_AUTO_TITLE_ON;
    true
}

#[cfg(not(agentcore_has_auto_title))]
pub fn request_auto_title(_create: &mut raw::metask_agentcore_session_create_config_v1) -> bool {
    false
}

#[cfg(agentcore_has_rename_session)]
pub fn session_control_rename(
    api: SessionControlApi,
) -> raw::metask_agentcore_session_json_request_fn_v1 {
    api.rename_session()
}

#[cfg(not(agentcore_has_rename_session))]
pub fn session_control_rename(
    _api: SessionControlApi,
) -> raw::metask_agentcore_session_json_request_fn_v1 {
    None
}

#[cfg(agentcore_has_rename_session)]
pub fn transcript_rename(api: TranscriptApi) -> raw::metask_agentcore_json_request_fn_v1 {
    api.rename_session()
}

#[cfg(not(agentcore_has_rename_session))]
pub fn transcript_rename(_api: TranscriptApi) -> raw::metask_agentcore_json_request_fn_v1 {
    None
}

#[cfg(agentcore_has_shared_sessions)]
pub fn session_occupancy(api: TranscriptApi) -> raw::metask_agentcore_json_request_fn_v1 {
    api.session_occupancy()
}

#[cfg(not(agentcore_has_shared_sessions))]
pub fn session_occupancy(_api: TranscriptApi) -> raw::metask_agentcore_json_request_fn_v1 {
    None
}

#[cfg(agentcore_has_shared_sessions)]
pub fn request_handoff(api: TranscriptApi) -> raw::metask_agentcore_json_request_fn_v1 {
    api.request_handoff()
}

#[cfg(not(agentcore_has_shared_sessions))]
pub fn request_handoff(_api: TranscriptApi) -> raw::metask_agentcore_json_request_fn_v1 {
    None
}

#[cfg(agentcore_has_shared_sessions)]
pub fn session_handoff(api: SessionControlApi) -> raw::metask_agentcore_session_json_request_fn_v1 {
    api.handoff()
}

#[cfg(not(agentcore_has_shared_sessions))]
pub fn session_handoff(
    _api: SessionControlApi,
) -> raw::metask_agentcore_session_json_request_fn_v1 {
    None
}

#[cfg(agentcore_has_import_progress)]
pub fn import_progress(api: TranscriptApi) -> raw::metask_agentcore_json_request_fn_v1 {
    api.import_progress()
}

#[cfg(not(agentcore_has_import_progress))]
pub fn import_progress(_api: TranscriptApi) -> raw::metask_agentcore_json_request_fn_v1 {
    None
}

#[cfg(agentcore_has_shared_sessions)]
pub fn shut_sync_gate(create: &mut raw::metask_agentcore_session_create_config_v1) -> bool {
    create.sync_gate_code = 1;
    true
}

#[cfg(not(agentcore_has_shared_sessions))]
pub fn shut_sync_gate(_create: &mut raw::metask_agentcore_session_create_config_v1) -> bool {
    false
}
