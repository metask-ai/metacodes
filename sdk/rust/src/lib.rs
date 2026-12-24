#![allow(non_camel_case_types, non_snake_case, non_upper_case_globals)]

mod constraints;
pub mod raw;
pub use constraints::{RequestBound, RunConstraints};
pub use raw::*;

use std::ffi::c_void;
use std::marker::PhantomData;
use std::mem::{size_of, ManuallyDrop};
use std::ptr::{self, NonNull};
use std::slice;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AbiError {
    UnsupportedAbi,
    InvalidOwnedBytes,
    LengthOverflow,
    InvalidUtf8,
}

/// Validated root at exactly `METASK_AGENTCORE_ABI_REVISION`, plus its
/// mandatory domain tables. Discovery rejects every other layout; there is no
/// legacy probe or alternate dispatch.
#[derive(Clone, Copy)]
pub struct Api {
    raw: NonNull<raw::metask_agentcore_api_v1>,
}

#[repr(C)]
struct AbiPrefixV1 {
    struct_size: u32,
    abi_version: u32,
}

impl Api {
    pub fn discover() -> Result<Self, AbiError> {
        let mut ptr =
            unsafe { raw::metask_agentcore_get_api(raw::METASK_AGENTCORE_ABI_V1_EXTENSIONS) };
        if ptr.is_null() {
            ptr = unsafe { raw::metask_agentcore_get_api(raw::METASK_AGENTCORE_ABI_V1) };
        }
        unsafe { Self::from_raw(ptr.cast()) }
    }

    /// `ptr` must be a readable table returned by
    /// `metask_agentcore_get_api(METASK_AGENTCORE_ABI_V1)` and remain valid for
    /// the process lifetime.
    pub unsafe fn from_raw(ptr: *const raw::metask_agentcore_api_v1) -> Result<Self, AbiError> {
        if ptr.is_null()
            || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_api_v1>() != 0
        {
            return Err(AbiError::UnsupportedAbi);
        }
        let prefix = unsafe { &*ptr.cast::<AbiPrefixV1>() };
        if prefix.struct_size as usize != size_of::<raw::metask_agentcore_api_v1>()
            || prefix.abi_version != raw::METASK_AGENTCORE_ABI_V1
        {
            return Err(AbiError::UnsupportedAbi);
        }
        let raw = NonNull::new(ptr.cast_mut()).ok_or(AbiError::UnsupportedAbi)?;
        let table = unsafe { raw.as_ref() };
        if table.abi_revision != raw::METASK_AGENTCORE_ABI_REVISION
            || table.reserved0 != 0
            || table.buffer_release.is_none()
            || !unsafe { validate_runtime_api(table.runtime) }
            || !unsafe { validate_session_api(table.session) }
            || !unsafe { validate_session_control_api(table.session_control) }
            || !unsafe { validate_skill_api(table.skill) }
            || !unsafe { validate_mcp_api(table.mcp) }
            || !unsafe { validate_goal_api(table.goal) }
            || !unsafe { validate_team_api(table.team) }
            || !unsafe { validate_auth_api(table.auth) }
            || !unsafe { validate_provider_api(table.provider) }
            || !unsafe { validate_models_api(table.models) }
            || !unsafe { validate_agents_api(table.agents) }
            || !unsafe { validate_transcript_api(table.transcript) }
            || !unsafe { validate_jobs_api(table.jobs) }
            || !unsafe { validate_kg_api(table.kg) }
            || !unsafe { validate_teamwork_api(table.teamwork) }
        {
            return Err(AbiError::UnsupportedAbi);
        }
        Ok(Self { raw })
    }

    pub fn as_raw(self) -> *const raw::metask_agentcore_api_v1 {
        self.raw.as_ptr()
    }

    fn table(self) -> &'static raw::metask_agentcore_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn owned_buffer(self) -> OwnedBuffer {
        OwnedBuffer::new(self)
    }

    pub fn buffer_release(self) -> raw::metask_agentcore_buffer_release_fn_v1 {
        self.table().buffer_release
    }

    pub fn runtime(self) -> RuntimeApi {
        RuntimeApi {
            raw: NonNull::new(self.table().runtime.cast_mut()).expect("validated Runtime API"),
        }
    }

    pub fn session(self) -> SessionApi {
        SessionApi {
            raw: NonNull::new(self.table().session.cast_mut()).expect("validated Session API"),
        }
    }

    pub fn session_control(self) -> SessionControlApi {
        SessionControlApi {
            raw: NonNull::new(self.table().session_control.cast_mut())
                .expect("validated Session Control API"),
        }
    }

    pub fn skill(self) -> SkillApi {
        SkillApi {
            raw: NonNull::new(self.table().skill.cast_mut()).expect("validated Skill API"),
        }
    }

    pub fn mcp(self) -> McpApi {
        McpApi {
            raw: NonNull::new(self.table().mcp.cast_mut()).expect("validated MCP API"),
        }
    }

    /// Revision 23: the Session's goal.
    pub fn goal(self) -> GoalApi {
        GoalApi {
            raw: NonNull::new(self.table().goal.cast_mut()).expect("validated Goal API"),
        }
    }

    /// Revision 24: the Session's host-scheduled team (issue #277).
    pub fn team(self) -> TeamApi {
        TeamApi {
            raw: NonNull::new(self.table().team.cast_mut()).expect("validated Team API"),
        }
    }

    pub fn auth(self) -> AuthApi {
        AuthApi {
            raw: NonNull::new(self.table().auth.cast_mut()).expect("validated Auth API"),
        }
    }

    pub fn provider(self) -> ProviderApi {
        ProviderApi {
            raw: NonNull::new(self.table().provider.cast_mut()).expect("validated Provider API"),
        }
    }

    pub fn models(self) -> ModelsApi {
        ModelsApi {
            raw: NonNull::new(self.table().models.cast_mut()).expect("validated Models API"),
        }
    }

    pub fn agents(self) -> AgentsApi {
        AgentsApi {
            raw: NonNull::new(self.table().agents.cast_mut()).expect("validated Agents API"),
        }
    }

    pub fn transcript(self) -> TranscriptApi {
        TranscriptApi {
            raw: NonNull::new(self.table().transcript.cast_mut())
                .expect("validated Transcript API"),
        }
    }

    pub fn jobs(self) -> JobsApi {
        JobsApi {
            raw: NonNull::new(self.table().jobs.cast_mut()).expect("validated Jobs API"),
        }
    }

    pub fn kg(self) -> KgApi {
        KgApi {
            raw: NonNull::new(self.table().kg.cast_mut()).expect("validated Kg API"),
        }
    }

    pub fn teamwork(self) -> TeamworkApi {
        TeamworkApi {
            raw: NonNull::new(self.table().teamwork.cast_mut()).expect("validated Teamwork API"),
        }
    }
}

#[derive(Clone, Copy)]
pub struct RuntimeApi {
    raw: NonNull<raw::metask_agentcore_runtime_api_v1>,
}

impl RuntimeApi {
    fn table(self) -> &'static raw::metask_agentcore_runtime_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn create(self) -> raw::metask_agentcore_runtime_create_fn_v1 {
        self.table().create
    }

    pub fn destroy(self) -> raw::metask_agentcore_runtime_destroy_fn_v1 {
        self.table().destroy
    }

    pub fn lock_process_spawn(self) -> raw::metask_agentcore_lock_process_spawn_fn_v1 {
        self.table().lock_process_spawn
    }

    pub fn unlock_process_spawn(self) -> raw::metask_agentcore_unlock_process_spawn_fn_v1 {
        self.table().unlock_process_spawn
    }

    pub fn describe_directories(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().describe_directories
    }
}

#[repr(C)]
struct SessionPrefixV1 {
    pub struct_size: u32,
    pub reserved0: u32,
    pub create: metask_agentcore_session_create_fn_v1,
    pub destroy: metask_agentcore_session_destroy_fn_v1,
    pub run_input: metask_agentcore_session_run_input_fn_v1,
    pub abort: metask_agentcore_session_abort_fn_v1,
    pub submit_input: metask_agentcore_session_submit_input_fn_v1,
    pub update_credential: metask_agentcore_session_update_credential_fn_v1,
    pub run_shell: metask_agentcore_session_json_request_fn_v1,
    pub request_background: metask_agentcore_session_request_background_fn_v1,
}

macro_rules! covers_slot {
    ($table:expr, $slot:ident) => {{
        let table = $table;
        let start = table as usize;
        let slot = unsafe { ptr::addr_of!((*table).$slot) } as usize;
        let size = unsafe { ptr::addr_of!((*table).struct_size).read() } as usize;
        size >= slot - start + size_of::<usize>()
    }};
}

macro_rules! optional_slot {
    ($table:expr, $slot:ident) => {{
        let table = $table;
        if covers_slot!(table, $slot) {
            unsafe { ptr::addr_of!((*table).$slot).read() }
        } else {
            None
        }
    }};
}

#[derive(Clone, Copy)]
pub struct SessionApi {
    raw: NonNull<raw::metask_agentcore_session_api_v1>,
}

impl SessionApi {
    fn table(self) -> &'static SessionPrefixV1 {
        unsafe { &*self.raw.as_ptr().cast::<SessionPrefixV1>() }
    }

    pub fn create(self) -> raw::metask_agentcore_session_create_fn_v1 {
        self.table().create
    }
    pub fn destroy(self) -> raw::metask_agentcore_session_destroy_fn_v1 {
        self.table().destroy
    }
    pub fn run_input_constrained(
        self,
    ) -> raw::metask_agentcore_session_run_input_constrained_fn_v1 {
        optional_slot!(self.raw.as_ptr(), run_input_constrained)
    }
    pub fn abort_shell(self) -> raw::metask_agentcore_session_abort_shell_fn_v1 {
        optional_slot!(self.raw.as_ptr(), abort_shell)
    }
    pub fn run_input(self) -> raw::metask_agentcore_session_run_input_fn_v1 {
        self.table().run_input
    }
    pub fn abort(self) -> raw::metask_agentcore_session_abort_fn_v1 {
        self.table().abort
    }
    /// Revision 20: queue more user text for the active Run.
    pub fn submit_input(self) -> raw::metask_agentcore_session_submit_input_fn_v1 {
        self.table().submit_input
    }
    /// Revision 25: replace the Session's provider credential in place, also
    /// while a Run is active and from that Run's own callbacks.
    pub fn update_credential(self) -> raw::metask_agentcore_session_update_credential_fn_v1 {
        self.table().update_credential
    }
    pub fn run_shell(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().run_shell
    }
    pub fn request_background(self) -> raw::metask_agentcore_session_request_background_fn_v1 {
        self.table().request_background
    }
}

#[derive(Clone, Copy)]
pub struct SessionControlApi {
    raw: NonNull<raw::metask_agentcore_session_control_api_v1>,
}

#[repr(C)]
struct SessionControlPrefixV1 {
    struct_size: u32,
    reserved0: u32,
    restore: metask_agentcore_session_restore_fn_v1,
    describe: metask_agentcore_session_describe_fn_v1,
    set_model: metask_agentcore_session_set_model_fn_v1,
    update_permission_rules: metask_agentcore_session_update_permission_rules_fn_v1,
    compact: metask_agentcore_session_compact_fn_v1,
    abort_compact: metask_agentcore_session_abort_compact_fn_v1,
    export_checkpoint: metask_agentcore_session_export_checkpoint_fn_v1,
    set_prompt_profile: metask_agentcore_session_set_prompt_profile_fn_v1,
    update_permission_mode: metask_agentcore_session_update_permission_mode_fn_v1,
    rewind_to_user_message: metask_agentcore_session_rewind_to_user_message_fn_v1,
    set_run_policy: metask_agentcore_session_json_request_fn_v1,
    reload_hooks: metask_agentcore_session_json_request_fn_v1,
    set_reasoning_effort: metask_agentcore_session_json_request_fn_v1,
    set_route: metask_agentcore_session_json_request_fn_v1,
    set_additional_directories: metask_agentcore_session_json_request_fn_v1,
    poll_events: metask_agentcore_session_poll_events_fn_v1,
    append_input: metask_agentcore_session_append_input_fn_v1,
}

impl SessionControlApi {
    fn table(self) -> &'static SessionControlPrefixV1 {
        unsafe { self.raw.cast::<SessionControlPrefixV1>().as_ref() }
    }

    pub fn restore(self) -> raw::metask_agentcore_session_restore_fn_v1 {
        self.table().restore
    }
    pub fn describe(self) -> raw::metask_agentcore_session_describe_fn_v1 {
        self.table().describe
    }
    pub fn set_model(self) -> raw::metask_agentcore_session_set_model_fn_v1 {
        self.table().set_model
    }
    pub fn update_permission_rules(
        self,
    ) -> raw::metask_agentcore_session_update_permission_rules_fn_v1 {
        self.table().update_permission_rules
    }
    pub fn compact(self) -> raw::metask_agentcore_session_compact_fn_v1 {
        self.table().compact
    }
    pub fn abort_compact(self) -> raw::metask_agentcore_session_abort_compact_fn_v1 {
        self.table().abort_compact
    }
    pub fn export_checkpoint(self) -> raw::metask_agentcore_session_export_checkpoint_fn_v1 {
        self.table().export_checkpoint
    }
    /// Replaces the Session's prompt profile while idle; null clears it.
    pub fn set_prompt_profile(self) -> raw::metask_agentcore_session_set_prompt_profile_fn_v1 {
        self.table().set_prompt_profile
    }
    /// Replaces the Session's permission mode while idle; a change revokes
    /// every Session grant.
    pub fn update_permission_mode(
        self,
    ) -> raw::metask_agentcore_session_update_permission_mode_fn_v1 {
        self.table().update_permission_mode
    }
    /// Revision 27 (#441): drops the user message at a 1-based position and
    /// everything after it while idle, so the next Run reruns from there.
    pub fn rewind_to_user_message(
        self,
    ) -> raw::metask_agentcore_session_rewind_to_user_message_fn_v1 {
        self.table().rewind_to_user_message
    }
    pub fn set_run_policy(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().set_run_policy
    }
    pub fn reload_hooks(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().reload_hooks
    }
    pub fn set_reasoning_effort(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().set_reasoning_effort
    }
    pub fn set_route(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().set_route
    }
    pub fn set_additional_directories(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().set_additional_directories
    }
    pub fn poll_events(self) -> raw::metask_agentcore_session_poll_events_fn_v1 {
        self.table().poll_events
    }
    pub fn append_input(self) -> raw::metask_agentcore_session_append_input_fn_v1 {
        self.table().append_input
    }

    pub fn initialize(self) -> raw::metask_agentcore_session_initialize_fn_v1 {
        optional_slot!(self.raw.as_ptr(), initialize)
    }

    pub fn export_state(self) -> raw::metask_agentcore_session_export_checkpoint_fn_v1 {
        optional_slot!(self.raw.as_ptr(), export_state)
    }

    pub fn export_increment(self) -> raw::metask_agentcore_session_export_increment_fn_v1 {
        optional_slot!(self.raw.as_ptr(), export_increment)
    }

    pub fn rollback_for_retry(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        optional_slot!(self.raw.as_ptr(), rollback_for_retry)
    }

    pub fn rename_session(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        optional_slot!(self.raw.as_ptr(), rename_session)
    }

    pub fn handoff(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        optional_slot!(self.raw.as_ptr(), handoff)
    }
}

#[derive(Clone, Copy)]
pub struct SkillApi {
    raw: NonNull<raw::metask_agentcore_skill_api_v1>,
}

impl SkillApi {
    fn table(self) -> &'static raw::metask_agentcore_skill_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn resolve_catalog(self) -> raw::metask_agentcore_runtime_query_skill_catalog_fn_v1 {
        self.table().resolve_catalog
    }
    pub fn release_catalog(self) -> raw::metask_agentcore_skill_catalog_release_fn_v1 {
        self.table().release_catalog
    }
    pub fn bind_policy(self) -> raw::metask_agentcore_session_bind_skills_fn_v1 {
        self.table().bind_policy
    }
    pub fn set_overrides(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().set_overrides
    }
}

#[derive(Clone, Copy)]
pub struct McpApi {
    raw: NonNull<raw::metask_agentcore_mcp_api_v1>,
}

impl McpApi {
    fn table(self) -> &'static raw::metask_agentcore_mcp_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn apply_configuration(
        self,
    ) -> raw::metask_agentcore_runtime_apply_mcp_configuration_fn_v1 {
        self.table().apply_configuration
    }
    pub fn refresh(self) -> raw::metask_agentcore_runtime_refresh_mcp_fn_v1 {
        self.table().refresh
    }
    pub fn describe(self) -> raw::metask_agentcore_runtime_describe_mcp_fn_v1 {
        self.table().describe
    }
    pub fn update_selection(self) -> raw::metask_agentcore_session_update_mcp_fn_v1 {
        self.table().update_selection
    }
    pub fn list_configuration(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().list_configuration
    }
    pub fn edit_configuration(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().edit_configuration
    }
    pub fn begin_login(self) -> raw::metask_agentcore_mcp_begin_login_fn_v1 {
        self.table().begin_login
    }
    pub fn poll_login(self) -> raw::metask_agentcore_mcp_poll_login_fn_v1 {
        self.table().poll_login
    }
    pub fn submit_login_input(self) -> raw::metask_agentcore_mcp_submit_login_input_fn_v1 {
        self.table().submit_login_input
    }
    pub fn cancel_login(self) -> raw::metask_agentcore_mcp_cancel_login_fn_v1 {
        self.table().cancel_login
    }
    pub fn release_login(self) -> raw::metask_agentcore_mcp_release_login_fn_v1 {
        self.table().release_login
    }
    pub fn logout(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().logout
    }
    pub fn connect_configured(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().connect_configured
    }
}

#[derive(Clone, Copy)]
pub struct GoalApi {
    raw: NonNull<raw::metask_agentcore_goal_api_v1>,
}

impl GoalApi {
    fn table(self) -> &'static raw::metask_agentcore_goal_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn get(self) -> raw::metask_agentcore_goal_get_fn_v1 {
        self.table().get
    }
    pub fn set(self) -> raw::metask_agentcore_goal_set_fn_v1 {
        self.table().set
    }
    pub fn update(self) -> raw::metask_agentcore_goal_update_fn_v1 {
        self.table().update
    }
    pub fn clear(self) -> raw::metask_agentcore_goal_clear_fn_v1 {
        self.table().clear
    }
}

unsafe fn validate_goal_api(ptr: *const raw::metask_agentcore_goal_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_goal_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_goal_api_v1>()
        && table.reserved0 == 0
        && table.get.is_some()
        && table.set.is_some()
        && table.update.is_some()
        && table.clear.is_some()
}

#[derive(Clone, Copy)]
pub struct TeamApi {
    raw: NonNull<raw::metask_agentcore_team_api_v1>,
}

impl TeamApi {
    fn table(self) -> &'static raw::metask_agentcore_team_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn describe(self) -> raw::metask_agentcore_team_describe_fn_v1 {
        self.table().describe
    }
    pub fn poll(self) -> raw::metask_agentcore_team_poll_fn_v1 {
        self.table().poll
    }
    pub fn deliver_message(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().deliver_message
    }
    pub fn read_inbox(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().read_inbox
    }
    pub fn take_spawn(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().take_spawn
    }
}

unsafe fn validate_team_api(ptr: *const raw::metask_agentcore_team_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_team_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_team_api_v1>()
        && table.reserved0 == 0
        && table.describe.is_some()
        && table.poll.is_some()
        && table.deliver_message.is_some()
        && table.read_inbox.is_some()
        && table.take_spawn.is_some()
}

#[derive(Clone, Copy)]
pub struct AuthApi {
    raw: NonNull<raw::metask_agentcore_auth_api_v1>,
}

impl AuthApi {
    fn table(self) -> &'static raw::metask_agentcore_auth_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn status(self) -> raw::metask_agentcore_auth_status_fn_v1 {
        self.table().status
    }
    pub fn begin_login(self) -> raw::metask_agentcore_auth_begin_login_fn_v1 {
        self.table().begin_login
    }
    pub fn poll_login(self) -> raw::metask_agentcore_auth_poll_login_fn_v1 {
        self.table().poll_login
    }
    pub fn submit_login_input(self) -> raw::metask_agentcore_auth_submit_login_input_fn_v1 {
        self.table().submit_login_input
    }
    pub fn complete_login(self) -> raw::metask_agentcore_auth_complete_login_fn_v1 {
        self.table().complete_login
    }
    pub fn cancel_login(self) -> raw::metask_agentcore_auth_cancel_login_fn_v1 {
        self.table().cancel_login
    }
    pub fn release_login(self) -> raw::metask_agentcore_auth_release_login_fn_v1 {
        self.table().release_login
    }
    pub fn logout(self) -> raw::metask_agentcore_auth_logout_fn_v1 {
        self.table().logout
    }
    pub fn import_token_response(self) -> raw::metask_agentcore_auth_import_token_response_fn_v1 {
        self.table().import_token_response
    }
}

unsafe fn validate_auth_api(ptr: *const raw::metask_agentcore_auth_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_auth_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_auth_api_v1>()
        && table.reserved0 == 0
        && table.status.is_some()
        && table.begin_login.is_some()
        && table.poll_login.is_some()
        && table.submit_login_input.is_some()
        && table.complete_login.is_some()
        && table.cancel_login.is_some()
        && table.release_login.is_some()
        && table.logout.is_some()
        && table.import_token_response.is_some()
}

#[derive(Clone, Copy)]
pub struct ProviderApi {
    raw: NonNull<raw::metask_agentcore_provider_api_v1>,
}

impl ProviderApi {
    fn table(self) -> &'static raw::metask_agentcore_provider_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn list(self) -> raw::metask_agentcore_json_query_fn_v1 {
        self.table().list
    }
    pub fn describe(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().describe
    }
    pub fn add_custom(self) -> raw::metask_agentcore_json_keyed_request_fn_v1 {
        self.table().add_custom
    }
    pub fn remove_custom(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().remove_custom
    }
    pub fn set_default(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().set_default
    }
    pub fn probe(self) -> raw::metask_agentcore_json_keyed_request_fn_v1 {
        self.table().probe
    }
}

#[derive(Clone, Copy)]
pub struct ModelsApi {
    raw: NonNull<raw::metask_agentcore_models_api_v1>,
}

impl ModelsApi {
    fn table(self) -> &'static raw::metask_agentcore_models_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn list_offers(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().list_offers
    }
    pub fn validate_selection(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().validate_selection
    }
    pub fn resolve_selection(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().resolve_selection
    }
    pub fn usage_quota(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().usage_quota
    }
}

unsafe fn validate_models_api(ptr: *const raw::metask_agentcore_models_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_models_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_models_api_v1>()
        && table.reserved0 == 0
        && table.list_offers.is_some()
        && table.validate_selection.is_some()
        && table.resolve_selection.is_some()
        && table.usage_quota.is_some()
}

#[derive(Clone, Copy)]
pub struct AgentsApi {
    raw: NonNull<raw::metask_agentcore_agents_api_v1>,
}

impl AgentsApi {
    fn table(self) -> &'static raw::metask_agentcore_agents_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn list(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().list
    }
}

unsafe fn validate_agents_api(ptr: *const raw::metask_agentcore_agents_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_agents_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_agents_api_v1>()
        && table.reserved0 == 0
        && table.list.is_some()
}

#[derive(Clone, Copy)]
pub struct TranscriptApi {
    raw: NonNull<raw::metask_agentcore_transcript_api_v1>,
}

#[repr(C)]
struct TranscriptPrefixV1 {
    struct_size: u32,
    reserved0: u32,
    list_sessions: raw::metask_agentcore_json_request_fn_v1,
    read_messages: raw::metask_agentcore_json_request_fn_v1,
    resolve_session_id: raw::metask_agentcore_json_request_fn_v1,
    import_session: raw::metask_agentcore_json_request_fn_v1,
    delete_session: raw::metask_agentcore_json_request_fn_v1,
    export_session: raw::metask_agentcore_json_request_fn_v1,
    rename_session: raw::metask_agentcore_json_request_fn_v1,
    set_archived: raw::metask_agentcore_json_request_fn_v1,
    migrate_sessions: raw::metask_agentcore_json_request_fn_v1,
    session_occupancy: raw::metask_agentcore_json_request_fn_v1,
    request_handoff: raw::metask_agentcore_json_request_fn_v1,
}

impl TranscriptApi {
    fn table(self) -> &'static TranscriptPrefixV1 {
        unsafe { self.raw.cast::<TranscriptPrefixV1>().as_ref() }
    }

    pub fn list_sessions(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().list_sessions
    }
    pub fn read_messages(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().read_messages
    }
    pub fn resolve_session_id(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().resolve_session_id
    }
    pub fn import_session(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().import_session
    }
    pub fn delete_session(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().delete_session
    }
    pub fn export_session(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().export_session
    }
    pub fn rename_session(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().rename_session
    }
    pub fn set_archived(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().set_archived
    }
    pub fn migrate_sessions(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().migrate_sessions
    }
    pub fn session_occupancy(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().session_occupancy
    }
    pub fn request_handoff(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().request_handoff
    }
    pub fn import_progress(self) -> raw::metask_agentcore_json_request_fn_v1 {
        optional_slot!(self.raw.as_ptr(), import_progress)
    }
}

unsafe fn validate_transcript_api(ptr: *const raw::metask_agentcore_transcript_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_transcript_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr.cast::<TranscriptPrefixV1>() };
    table.struct_size as usize >= size_of::<TranscriptPrefixV1>()
        && table.struct_size as usize % std::mem::align_of::<TranscriptPrefixV1>() == 0
        && table.reserved0 == 0
        && table.list_sessions.is_some()
        && table.read_messages.is_some()
        && table.resolve_session_id.is_some()
        && table.import_session.is_some()
        && table.delete_session.is_some()
        && table.export_session.is_some()
        && table.rename_session.is_some()
        && table.set_archived.is_some()
        && table.migrate_sessions.is_some()
        && table.session_occupancy.is_some()
        && table.request_handoff.is_some()
}

#[derive(Clone, Copy)]
pub struct JobsApi {
    raw: NonNull<raw::metask_agentcore_jobs_api_v1>,
}

impl JobsApi {
    fn table(self) -> &'static raw::metask_agentcore_jobs_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn list(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().list
    }
    pub fn describe(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().describe
    }
    pub fn cancel(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().cancel
    }
    pub fn take_due(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().take_due
    }

    pub fn list_tasks(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().list_tasks
    }

    pub fn stop_all(self) -> raw::metask_agentcore_session_stop_background_fn_v1 {
        self.table().stop_all
    }
}

unsafe fn validate_jobs_api(ptr: *const raw::metask_agentcore_jobs_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_jobs_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_jobs_api_v1>()
        && table.reserved0 == 0
        && table.list.is_some()
        && table.describe.is_some()
        && table.cancel.is_some()
        && table.take_due.is_some()
        && table.list_tasks.is_some()
        && table.stop_all.is_some()
}

#[derive(Clone, Copy)]
pub struct KgApi {
    raw: NonNull<raw::metask_agentcore_kg_api_v1>,
}

impl KgApi {
    fn table(self) -> &'static raw::metask_agentcore_kg_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn status(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().status
    }
    pub fn plan_view(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().plan_view
    }
    pub fn sync(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().sync
    }
}

unsafe fn validate_kg_api(ptr: *const raw::metask_agentcore_kg_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_kg_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_kg_api_v1>()
        && table.reserved0 == 0
        && table.status.is_some()
        && table.plan_view.is_some()
        && table.sync.is_some()
}

#[derive(Clone, Copy)]
pub struct TeamworkApi {
    raw: NonNull<raw::metask_agentcore_teamwork_api_v1>,
}

impl TeamworkApi {
    fn table(self) -> &'static raw::metask_agentcore_teamwork_api_v1 {
        unsafe { self.raw.as_ref() }
    }

    pub fn snapshot(self) -> raw::metask_agentcore_json_request_fn_v1 {
        self.table().snapshot
    }

    pub fn prepare(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().prepare
    }

    pub fn interview(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().interview
    }

    pub fn start(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().start
    }

    pub fn abort_interview(self) -> raw::metask_agentcore_session_json_request_fn_v1 {
        self.table().abort_interview
    }
}

unsafe fn validate_teamwork_api(ptr: *const raw::metask_agentcore_teamwork_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_teamwork_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_teamwork_api_v1>()
        && table.reserved0 == 0
        && table.snapshot.is_some()
        && table.prepare.is_some()
        && table.interview.is_some()
        && table.start.is_some()
        && table.abort_interview.is_some()
}

unsafe fn validate_provider_api(ptr: *const raw::metask_agentcore_provider_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_provider_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_provider_api_v1>()
        && table.reserved0 == 0
        && table.list.is_some()
        && table.describe.is_some()
        && table.add_custom.is_some()
        && table.remove_custom.is_some()
        && table.set_default.is_some()
        && table.probe.is_some()
}

unsafe fn validate_runtime_api(ptr: *const raw::metask_agentcore_runtime_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_runtime_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_runtime_api_v1>()
        && table.reserved0 == 0
        && table.create.is_some()
        && table.destroy.is_some()
        && table.lock_process_spawn.is_some()
        && table.unlock_process_spawn.is_some()
        && table.describe_directories.is_some()
}

unsafe fn validate_session_api(ptr: *const raw::metask_agentcore_session_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_session_api_v1>() != 0
    {
        return false;
    }
    let prefix = unsafe { &*ptr.cast::<AbiPrefixV1>() };
    if prefix.struct_size < 72 {
        return false;
    }
    let table = unsafe { &*ptr.cast::<SessionPrefixV1>() };
    table.struct_size >= 72
        && table.reserved0 == 0
        && table.create.is_some()
        && table.destroy.is_some()
        && table.run_input.is_some()
        && table.abort.is_some()
        && table.submit_input.is_some()
        && table.update_credential.is_some()
        && table.run_shell.is_some()
        && table.request_background.is_some()
}

unsafe fn validate_session_control_api(
    ptr: *const raw::metask_agentcore_session_control_api_v1,
) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_session_control_api_v1>()
            != 0
    {
        return false;
    }
    let table = unsafe { &*ptr.cast::<SessionControlPrefixV1>() };
    table.struct_size as usize >= size_of::<SessionControlPrefixV1>()
        && table.struct_size as usize % std::mem::align_of::<SessionControlPrefixV1>() == 0
        && table.reserved0 == 0
        && table.restore.is_some()
        && table.describe.is_some()
        && table.set_model.is_some()
        && table.update_permission_rules.is_some()
        && table.compact.is_some()
        && table.abort_compact.is_some()
        && table.export_checkpoint.is_some()
        && table.set_prompt_profile.is_some()
        && table.update_permission_mode.is_some()
        && table.rewind_to_user_message.is_some()
        && table.set_run_policy.is_some()
        && table.reload_hooks.is_some()
        && table.set_reasoning_effort.is_some()
        && table.set_route.is_some()
        && table.set_additional_directories.is_some()
        && table.poll_events.is_some()
        && table.append_input.is_some()
        && (!covers_slot!(ptr, rename_session) || optional_slot!(ptr, rename_session).is_some())
        && (!covers_slot!(ptr, handoff) || optional_slot!(ptr, handoff).is_some())
}

unsafe fn validate_skill_api(ptr: *const raw::metask_agentcore_skill_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_skill_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_skill_api_v1>()
        && table.reserved0 == 0
        && table.resolve_catalog.is_some()
        && table.release_catalog.is_some()
        && table.bind_policy.is_some()
        && table.set_overrides.is_some()
}

unsafe fn validate_mcp_api(ptr: *const raw::metask_agentcore_mcp_api_v1) -> bool {
    if ptr.is_null()
        || (ptr as usize) % std::mem::align_of::<raw::metask_agentcore_mcp_api_v1>() != 0
    {
        return false;
    }
    let table = unsafe { &*ptr };
    table.struct_size as usize == size_of::<raw::metask_agentcore_mcp_api_v1>()
        && table.reserved0 == 0
        && table.apply_configuration.is_some()
        && table.refresh.is_some()
        && table.describe.is_some()
        && table.update_selection.is_some()
        && table.list_configuration.is_some()
        && table.edit_configuration.is_some()
        && table.begin_login.is_some()
        && table.poll_login.is_some()
        && table.submit_login_input.is_some()
        && table.cancel_login.is_some()
        && table.release_login.is_some()
        && table.logout.is_some()
        && table.connect_configured.is_some()
}

/// Library-owned output buffer. Use this only for diagnostics, catalog/session
/// descriptions, and restore reports returned by AgentCore. Host-owned MCP,
/// Tool, and UI callback buffers must use their paired Host release callback.
pub struct OwnedBuffer {
    api: Api,
    raw: raw::metask_agentcore_owned_bytes_v1,
}

impl OwnedBuffer {
    pub fn new(api: Api) -> Self {
        Self {
            api,
            raw: raw::metask_agentcore_owned_bytes_v1 {
                ptr: ptr::null_mut(),
                len: 0,
            },
        }
    }

    /// Pass this pointer only to an AgentCore output parameter. Release or
    /// clear the previous value before reusing it for another call.
    pub fn as_mut_ptr(&mut self) -> *mut raw::metask_agentcore_owned_bytes_v1 {
        &mut self.raw
    }

    pub fn as_raw(&self) -> &raw::metask_agentcore_owned_bytes_v1 {
        &self.raw
    }

    pub fn as_bytes(&self) -> Result<&[u8], AbiError> {
        owned_bytes_slice(&self.raw)
    }

    pub fn release(&mut self) {
        unsafe { (self.api.table().buffer_release.unwrap())(&mut self.raw) };
    }

    pub fn into_raw(self) -> raw::metask_agentcore_owned_bytes_v1 {
        let this = ManuallyDrop::new(self);
        this.raw
    }

    /// `raw` must be a canonical library-owned output produced by this exact
    /// `api`. It must not be a Host callback buffer.
    pub unsafe fn from_raw(api: Api, raw: raw::metask_agentcore_owned_bytes_v1) -> Self {
        Self { api, raw }
    }
}

impl Drop for OwnedBuffer {
    fn drop(&mut self) {
        self.release();
    }
}

/// Unique Runtime ownership guard. The caller must create it from a successful
/// `RuntimeApi::create` output and must not retain another owner of the handle.
pub struct Runtime {
    api: Api,
    raw: NonNull<raw::metask_agentcore_runtime>,
}

impl Runtime {
    pub unsafe fn from_owned_raw(
        api: Api,
        raw: *mut raw::metask_agentcore_runtime,
    ) -> Result<Self, AbiError> {
        Ok(Self {
            api,
            raw: NonNull::new(raw).ok_or(AbiError::UnsupportedAbi)?,
        })
    }

    pub fn as_raw(&self) -> *mut raw::metask_agentcore_runtime {
        self.raw.as_ptr()
    }

    pub fn into_raw(self) -> *mut raw::metask_agentcore_runtime {
        let this = ManuallyDrop::new(self);
        this.raw.as_ptr()
    }
}

impl Drop for Runtime {
    fn drop(&mut self) {
        let mut diagnostic = self.api.owned_buffer();
        unsafe {
            (self.api.runtime().destroy().unwrap())(self.raw.as_ptr(), diagnostic.as_mut_ptr());
        }
    }
}

/// Unique Session ownership guard. Its lifetime prevents the wrapped Runtime
/// from being dropped first. The Host must still obey the ABI rule that all
/// Run/compact/abort calls are quiescent before this guard is dropped.
pub struct Session<'runtime> {
    api: Api,
    raw: NonNull<raw::metask_agentcore_session>,
    _runtime: PhantomData<&'runtime Runtime>,
}

impl<'runtime> Session<'runtime> {
    pub unsafe fn from_owned_raw(
        runtime: &'runtime Runtime,
        raw: *mut raw::metask_agentcore_session,
    ) -> Result<Self, AbiError> {
        Ok(Self {
            api: runtime.api,
            raw: NonNull::new(raw).ok_or(AbiError::UnsupportedAbi)?,
            _runtime: PhantomData,
        })
    }

    pub fn as_raw(&self) -> *mut raw::metask_agentcore_session {
        self.raw.as_ptr()
    }

    pub fn into_raw(self) -> *mut raw::metask_agentcore_session {
        let this = ManuallyDrop::new(self);
        this.raw.as_ptr()
    }
}

impl Drop for Session<'_> {
    fn drop(&mut self) {
        let mut diagnostic = self.api.owned_buffer();
        unsafe {
            (self.api.session().destroy().unwrap())(self.raw.as_ptr(), diagnostic.as_mut_ptr());
        }
    }
}

pub fn bytes_view(bytes: &[u8]) -> raw::metask_agentcore_bytes_view_v1 {
    raw::metask_agentcore_bytes_view_v1 {
        ptr: if bytes.is_empty() {
            ptr::null()
        } else {
            bytes.as_ptr()
        },
        len: bytes.len() as u64,
    }
}

/// The returned lifetime must not outlive the synchronous callback or
/// AgentCore call that owns `view`.
pub unsafe fn borrowed_bytes<'a>(
    view: raw::metask_agentcore_bytes_view_v1,
) -> Result<&'a [u8], AbiError> {
    if view.len == 0 {
        return if view.ptr.is_null() {
            Ok(&[])
        } else {
            Err(AbiError::InvalidOwnedBytes)
        };
    }
    let len = usize::try_from(view.len).map_err(|_| AbiError::LengthOverflow)?;
    if view.ptr.is_null() {
        return Err(AbiError::InvalidOwnedBytes);
    }
    Ok(unsafe { slice::from_raw_parts(view.ptr, len) })
}

fn owned_bytes_slice(value: &raw::metask_agentcore_owned_bytes_v1) -> Result<&[u8], AbiError> {
    if value.len == 0 {
        return if value.ptr.is_null() {
            Ok(&[])
        } else {
            Err(AbiError::InvalidOwnedBytes)
        };
    }
    let len = usize::try_from(value.len).map_err(|_| AbiError::LengthOverflow)?;
    if value.ptr.is_null() {
        return Err(AbiError::InvalidOwnedBytes);
    }
    Ok(unsafe { slice::from_raw_parts(value.ptr, len) })
}

/// Converts Rust-owned callback bytes into the exact Host ownership token.
/// The paired release callback must call `release_host_bytes` exactly once.
pub fn host_bytes_from_vec(bytes: Vec<u8>) -> raw::metask_agentcore_owned_bytes_v1 {
    let boxed = bytes.into_boxed_slice();
    if boxed.is_empty() {
        return raw::metask_agentcore_owned_bytes_v1 {
            ptr: ptr::null_mut(),
            len: 0,
        };
    }
    let len = boxed.len();
    let ptr = Box::into_raw(boxed) as *mut u8;
    raw::metask_agentcore_owned_bytes_v1 {
        ptr,
        len: len as u64,
    }
}

/// `value` must be canonical and must have been produced by
/// `host_bytes_from_vec` in the same Rust allocator domain.
pub unsafe fn release_host_bytes(
    value: *mut raw::metask_agentcore_owned_bytes_v1,
) -> Result<(), AbiError> {
    let value = unsafe { value.as_mut() }.ok_or(AbiError::InvalidOwnedBytes)?;
    if value.len == 0 {
        if !value.ptr.is_null() {
            return Err(AbiError::InvalidOwnedBytes);
        }
        return Ok(());
    }
    let len = usize::try_from(value.len).map_err(|_| AbiError::LengthOverflow)?;
    if value.ptr.is_null() {
        return Err(AbiError::InvalidOwnedBytes);
    }
    let ptr = value.ptr;
    value.ptr = ptr::null_mut();
    value.len = 0;
    let slice = ptr::slice_from_raw_parts_mut(ptr, len);
    drop(unsafe { Box::from_raw(slice) });
    Ok(())
}

impl raw::metask_agentcore_run_context_v1 {
    pub fn job_id(&self) -> Result<Option<&str>, AbiError> {
        let bytes = unsafe { borrowed_bytes(self.job_id) }?;
        if bytes.is_empty() {
            return Ok(None);
        }
        std::str::from_utf8(bytes)
            .map(Some)
            .map_err(|_| AbiError::InvalidUtf8)
    }
}

impl raw::metask_agentcore_session_callbacks_v1 {
    pub fn empty() -> Self {
        Self {
            struct_size: size_of::<Self>() as u32,
            reserved0: 0,
            ctx: ptr::null_mut::<c_void>(),
            on_event: None,
            on_ui_request: None,
            release_response: None,
            reserved: [0; 4],
            flags: 0,
            on_pending_input: None,
        }
    }
}

impl raw::metask_agentcore_mcp_connector_v1 {
    pub fn empty() -> Self {
        Self {
            struct_size: size_of::<Self>() as u32,
            reserved0: 0,
            ctx: ptr::null_mut::<c_void>(),
            open: None,
            request: None,
            request_tool_stream: None,
            notify: None,
            close: None,
            release_response: None,
            retain_connector: None,
            release_connector: None,
            reserved: [0; 1],
        }
    }
}

impl raw::metask_agentcore_checkpoint_sink_v1 {
    pub fn empty() -> Self {
        Self {
            struct_size: size_of::<Self>() as u32,
            reserved0: 0,
            ctx: ptr::null_mut::<c_void>(),
            write: None,
            reserved: [0; 4],
        }
    }
}

impl raw::metask_agentcore_checkpoint_source_v1 {
    pub fn empty() -> Self {
        Self {
            struct_size: size_of::<Self>() as u32,
            reserved0: 0,
            ctx: ptr::null_mut::<c_void>(),
            read: None,
            reserved: [0; 4],
        }
    }
}

pub fn permission_mode_code(name: &str) -> Option<u32> {
    if name.len() > 32 {
        return None;
    }
    let spelled = |candidate: &str| match candidate {
        "default" | "prompt" => Some(raw::METASK_AGENTCORE_PERMISSION_DEFAULT),
        "acceptEdits" | "accept_edits" => Some(raw::METASK_AGENTCORE_PERMISSION_ACCEPT_EDITS),
        "auto" => Some(raw::METASK_AGENTCORE_PERMISSION_AUTO),
        "dontAsk" | "dont_ask" => Some(raw::METASK_AGENTCORE_PERMISSION_DONT_ASK),
        "bypassPermissions" | "bypass_permissions" | "bypass" | "full_access" => {
            Some(raw::METASK_AGENTCORE_PERMISSION_FULL_ACCESS)
        }
        _ => None,
    };
    spelled(name).or_else(|| spelled(&name.replace('-', "_")))
}

pub fn permission_mode_name(code: u32) -> Option<&'static str> {
    match code {
        raw::METASK_AGENTCORE_PERMISSION_DEFAULT => Some("default"),
        raw::METASK_AGENTCORE_PERMISSION_ACCEPT_EDITS => Some("acceptEdits"),
        raw::METASK_AGENTCORE_PERMISSION_AUTO => Some("auto"),
        raw::METASK_AGENTCORE_PERMISSION_DONT_ASK => Some("dontAsk"),
        raw::METASK_AGENTCORE_PERMISSION_FULL_ACCESS => Some("bypassPermissions"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn callback_flags_are_public_u64_constants() {
        let diagnostic: u64 = super::METASK_AGENTCORE_CALLBACK_FLAG_DIAGNOSTIC_EVENTS;
        let extended: u64 = super::METASK_AGENTCORE_CALLBACK_FLAG_EXTENDED_EVENTS;
        let background: u64 = super::METASK_AGENTCORE_CALLBACK_FLAG_BACKGROUND_HOST_TOOLS;
        let all: u64 = super::METASK_AGENTCORE_CALLBACK_FLAGS_ALL;
        assert_eq!((diagnostic, extended, background, all), (1, 2, 4, 7));
    }

    #[test]
    fn initialization_is_optional_on_the_original_control_prefix() {
        let original =
            unsafe { super::raw::metask_agentcore_get_api(super::raw::METASK_AGENTCORE_ABI_V1) };
        let original = unsafe { super::Api::from_raw(original.cast()) }.unwrap();
        assert!(original.session_control().initialize().is_none());
        assert!(original.session_control().export_state().is_none());
        assert!(super::Api::discover()
            .unwrap()
            .session_control()
            .initialize()
            .is_some());
        assert!(super::Api::discover()
            .unwrap()
            .session_control()
            .export_state()
            .is_some());
    }

    use super::*;

    #[test]
    fn discovery_does_not_read_an_optional_tail_from_a_72_byte_session_table() {
        let api = Api::discover().unwrap();
        let mut prefix = unsafe { ptr::read((*api.as_raw()).session.cast::<SessionPrefixV1>()) };
        assert_eq!(size_of::<SessionPrefixV1>(), 72);
        prefix.struct_size = 72;
        let mut root = unsafe { *api.as_raw() };
        root.session = (&prefix as *const SessionPrefixV1).cast();
        let legacy = unsafe { Api::from_raw(&root) }.unwrap();
        assert!(legacy.session().run_input().is_some());
        assert!(legacy.session().run_input_constrained().is_none());
        assert!(legacy.session().abort_shell().is_none());
    }

    #[test]
    fn each_optional_session_tail_is_read_at_its_own_end_offset() {
        let api = Api::discover().unwrap();
        let full = unsafe { ptr::read((*api.as_raw()).session) };
        assert_eq!(full.struct_size, 88);
        assert!(api.session().abort_shell().is_some());

        let mut eighty = full;
        eighty.struct_size = 80;
        let mut root = unsafe { *api.as_raw() };
        root.session = &eighty;
        let older = unsafe { Api::from_raw(&root) }.unwrap();
        assert!(older.session().run_input_constrained().is_some());
        assert!(older.session().abort_shell().is_none());

        let mut null_slot = full;
        null_slot.abort_shell = None;
        let mut root = unsafe { *api.as_raw() };
        root.session = &null_slot;
        let without = unsafe { Api::from_raw(&root) }.unwrap();
        assert!(without.session().run_input_constrained().is_some());
        assert!(without.session().abort_shell().is_none());
    }

    #[test]
    fn a_96_byte_transcript_table_has_no_import_progress_and_is_not_read_past_its_end() {
        let api = Api::discover().unwrap();
        let full = unsafe { &*(*api.as_raw()).transcript };
        assert_eq!(full.struct_size, 104);
        assert!(api.transcript().import_progress().is_some());
        assert_eq!(size_of::<TranscriptPrefixV1>(), 96);
        let mut older: Box<TranscriptPrefixV1> = Box::new(unsafe {
            ptr::read((*api.as_raw()).transcript.cast::<TranscriptPrefixV1>())
        });
        older.struct_size = 96;
        let mut root = unsafe { *api.as_raw() };
        root.transcript = (&*older as *const TranscriptPrefixV1).cast();
        let library = unsafe { Api::from_raw(&root) }.unwrap();
        assert!(library.transcript().request_handoff().is_some());
        assert!(library.transcript().import_progress().is_none());
        older.struct_size = 88;
        root.transcript = (&*older as *const TranscriptPrefixV1).cast();
        assert!(unsafe { Api::from_raw(&root) }.is_err());
    }

    #[test]
    fn permission_mode_names_map_to_their_codes() {
        let path = std::env::var("METACODES_PERMISSION_MODES_FIXTURE")
            .unwrap_or_else(|_| "tests/contract/abi/permission_modes.tsv".into());
        let fixture = std::fs::read_to_string(path).unwrap();
        for row in fixture.lines().skip(1) {
            let mut columns = row.split('\t');
            let name = columns.next().unwrap();
            let kernel_code: u32 = columns.next().unwrap().parse().unwrap();
            let _strict_code: u32 = columns.next().unwrap().parse().unwrap();
            let sdk_code: u32 = columns.next().unwrap().parse().unwrap();
            let canonical = columns.next().unwrap();
            assert_eq!(
                permission_mode_code(name),
                if sdk_code == 0 { None } else { Some(sdk_code) },
                "{name}"
            );
            if kernel_code != 0 {
                assert_eq!(permission_mode_name(kernel_code), Some(canonical), "{name}");
            }
        }
        assert_eq!(
            permission_mode_code("accept-edits"),
            Some(raw::METASK_AGENTCORE_PERMISSION_ACCEPT_EDITS)
        );
        assert_eq!(
            permission_mode_code("bypass"),
            Some(raw::METASK_AGENTCORE_PERMISSION_FULL_ACCESS)
        );
        assert_eq!(
            permission_mode_code("prompt"),
            Some(raw::METASK_AGENTCORE_PERMISSION_DEFAULT)
        );
        assert_eq!(permission_mode_code("plan"), None);
        assert_eq!(
            permission_mode_code("full_access"),
            Some(raw::METASK_AGENTCORE_PERMISSION_FULL_ACCESS)
        );
        for code in 1..=5 {
            assert_eq!(
                permission_mode_code(permission_mode_name(code).unwrap()),
                Some(code)
            );
        }
    }

    #[test]
    fn revision_fifteen_layout_codes_and_host_buffer_helpers_are_exact() {
        assert_eq!(raw::METASK_AGENTCORE_ABI_REVISION, 38);
        assert_eq!(raw::METASK_AGENTCORE_PREVIEW_ALL, 127);
        assert_eq!(
            std::mem::size_of::<raw::metask_agentcore_runtime_settings_v1>(),
            136
        );
        assert_eq!(
            std::mem::size_of::<raw::metask_agentcore_model_price_v1>(),
            72
        );
        assert_eq!(raw::METASK_AGENTCORE_MAX_CREDENTIAL_BYTES_V1, 16_384);
        assert_eq!(raw::METASK_AGENTCORE_MAX_AUTH_REQUEST_BYTES_V1, 4_096);
        assert_eq!(raw::METASK_AGENTCORE_MAX_SUBMITTED_INPUTS_V1, 64);
        assert_eq!(
            raw::METASK_AGENTCORE_MAX_SUBMITTED_INPUT_BYTES_V1,
            16_777_216
        );
        assert_eq!(size_of::<raw::metask_agentcore_submitted_input_v1>(), 48);
        assert_eq!(size_of::<raw::metask_agentcore_input_receipt_v1>(), 24);
        assert_eq!(size_of::<raw::metask_agentcore_run_result_v1>(), 72);
        assert_eq!(raw::METASK_AGENTCORE_PROMPT_OP_ADD, 1);
        assert_eq!(raw::METASK_AGENTCORE_PROMPT_OP_REPLACE, 2);
        assert_eq!(raw::METASK_AGENTCORE_PROMPT_OP_REMOVE, 3);
        assert_eq!(raw::METASK_AGENTCORE_MAX_PROMPT_PROFILE_SECTIONS_V1, 64);
        assert_eq!(raw::METASK_AGENTCORE_MAX_CONTEXT_BLOCKS_V1, 32);
        assert_eq!(size_of::<raw::metask_agentcore_prompt_section_v1>(), 72);
        assert_eq!(size_of::<raw::metask_agentcore_prompt_profile_v1>(), 56);
        assert_eq!(size_of::<raw::metask_agentcore_context_block_v1>(), 56);
        assert_eq!(size_of::<raw::metask_agentcore_run_options_v1>(), 40);
        assert_eq!(raw::METASK_AGENTCORE_MAX_STREAM_RETRY_BUDGET_V1, 8);
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_run_options_v1, stream_retry_budget),
            32
        );
        assert_eq!(
            size_of::<raw::metask_agentcore_session_create_config_v1>(),
            88
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_create_config_v1, auto_title_code),
            80
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_create_config_v1, sync_gate_code),
            84
        );
        assert_eq!(raw::METASK_AGENTCORE_AUTO_TITLE_DEFAULT, 0);
        assert_eq!(raw::METASK_AGENTCORE_AUTO_TITLE_ON, 1);
        assert_eq!(raw::METASK_AGENTCORE_AUTO_TITLE_OFF, 2);
        assert_eq!(raw::METASK_AGENTCORE_SYNC_GATE_OFF, 0);
        assert_eq!(raw::METASK_AGENTCORE_SYNC_GATE_ON, 1);
        assert_eq!(
            raw::METASK_AGENTCORE_STATUS_SESSION_HANDOFF_IN_PROGRESS,
            37
        );
        assert_eq!(raw::METASK_AGENTCORE_STATUS_SKILL_CATALOG_INCOMPLETE, 27);
        assert_eq!(raw::METASK_AGENTCORE_STATUS_IMAGE_INPUT_UNSUPPORTED, 28);
        assert_eq!(
            raw::METASK_AGENTCORE_STATUS_IMAGE_INPUT_CAPABILITY_UNKNOWN,
            29
        );
        assert_eq!(
            raw::METASK_AGENTCORE_STATUS_MESSAGE_POSITION_OUT_OF_RANGE,
            31
        );
        assert_eq!(raw::METASK_AGENTCORE_STATUS_NOT_USER_MESSAGE, 32);
        assert_eq!(raw::METASK_AGENTCORE_STATUS_MESSAGE_POSITION_COMPACTED, 33);
        assert_eq!(raw::METASK_AGENTCORE_STATUS_CONFIG_CONFLICT, 34);
        assert_eq!(raw::METASK_AGENTCORE_STATUS_CHECKPOINT_SUPERSEDED, 35);
        assert_eq!(
            raw::METASK_AGENTCORE_STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED,
            36
        );
        assert_eq!(raw::METASK_AGENTCORE_MAX_WRITER_PRODUCT_BYTES_V1, 128);
        assert_eq!(
            raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT,
            8
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_runtime_settings_v1, writer_product),
            104
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_runtime_settings_v1, sessions_dir),
            120
        );
        assert_eq!(raw::METASK_AGENTCORE_CAPABILITY_SUPPORTED, 1);
        assert_eq!(raw::METASK_AGENTCORE_CAPABILITY_UNSUPPORTED, 2);
        assert_eq!(raw::METASK_AGENTCORE_MAX_MODEL_CAPABILITIES_V1, 256);
        assert_eq!(
            raw::METASK_AGENTCORE_MAX_MODEL_CAPABILITY_MODEL_BYTES_V1,
            256
        );
        assert_eq!(size_of::<raw::metask_agentcore_model_capability_v1>(), 40);
        assert_eq!(size_of::<raw::metask_agentcore_model_profile_v1>(), 72);
        assert_eq!(
            size_of::<raw::metask_agentcore_session_host_config_v1>(),
            168
        );
        assert_eq!(raw::METASK_AGENTCORE_RUN_INPUT_MULTIMODAL, 3);
        assert_eq!(raw::METASK_AGENTCORE_RUN_INPUT_PART_TEXT, 1);
        assert_eq!(raw::METASK_AGENTCORE_RUN_INPUT_PART_IMAGE, 2);
        assert_eq!(raw::METASK_AGENTCORE_MAX_RUN_INPUT_PARTS_V1, 64);
        assert_eq!(
            raw::METASK_AGENTCORE_MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1,
            5_000_000
        );
        assert_eq!(size_of::<raw::metask_agentcore_run_input_part_v1>(), 72);
        assert_eq!(size_of::<raw::metask_agentcore_run_input_v1>(), 104);
        assert_eq!(raw::METASK_AGENTCORE_RUN_JOURNAL_EPHEMERAL, 0);
        assert_eq!(raw::METASK_AGENTCORE_RUN_JOURNAL_DURABLE_WORKSPACE, 1);
        assert_eq!(raw::METASK_AGENTCORE_MCP_NEGOTIATION_AUTO, 1);
        assert_eq!(raw::METASK_AGENTCORE_MCP_NEGOTIATION_MODERN_ONLY, 2);
        assert_eq!(raw::METASK_AGENTCORE_MCP_NEGOTIATION_LEGACY_ONLY, 3);
        assert_eq!(raw::METASK_AGENTCORE_MCP_NEGOTIATION_LEGACY_2025_06_ONLY, 4);
        assert_eq!(raw::METASK_AGENTCORE_MCP_ERA_2026_07_28, 1);
        assert_eq!(raw::METASK_AGENTCORE_MCP_ERA_2025_11_25, 2);
        assert_eq!(raw::METASK_AGENTCORE_MCP_ERA_2025_06_18, 3);
        assert_eq!(raw::METASK_AGENTCORE_MCP_APPLY_APPLIED, 1);
        assert_eq!(raw::METASK_AGENTCORE_MCP_APPLY_SUPERSEDED, 2);
        assert_eq!(raw::METASK_AGENTCORE_MCP_APPLY_REJECTED, 3);
        assert_eq!(size_of::<raw::metask_agentcore_runtime_api_v1>(), 48);
        assert_eq!(size_of::<raw::metask_agentcore_session_api_v1>(), 88);
        assert_eq!(size_of::<raw::metask_agentcore_run_constraints_v1>(), 72);
        assert_eq!(size_of::<raw::metask_agentcore_request_bound_v1>(), 24);
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_api_v1, run_input_constrained),
            72
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_api_v1, abort_shell),
            80
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_run_constraints_v1, on_request),
            32
        );
        assert_eq!(size_of::<raw::metask_agentcore_session_callbacks_v1>(), 88);
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_callbacks_v1, flags),
            72
        );
        assert_eq!(
            size_of::<raw::metask_agentcore_session_control_api_v1>(),
            192
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_control_api_v1, handoff),
            184
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_control_api_v1, rename_session),
            176
        );
        assert_eq!(size_of::<SessionControlPrefixV1>(), 144);
        assert_eq!(
            size_of::<raw::metask_agentcore_session_initialize_config_v1>(),
            48
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_control_api_v1, initialize),
            144
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_control_api_v1, append_input),
            136
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_session_callbacks_v1, on_pending_input),
            80
        );
        assert_eq!(size_of::<raw::metask_agentcore_skill_api_v1>(), 40);
        assert_eq!(size_of::<raw::metask_agentcore_mcp_api_v1>(), 112);
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_mcp_api_v1, connect_configured),
            104
        );
        assert_eq!(size_of::<raw::metask_agentcore_goal_api_v1>(), 40);
        assert_eq!(size_of::<raw::metask_agentcore_goal_set_v1>(), 56);
        assert_eq!(size_of::<raw::metask_agentcore_goal_update_v1>(), 64);
        assert_eq!(size_of::<raw::metask_agentcore_team_api_v1>(), 48);
        assert_eq!(size_of::<raw::metask_agentcore_team_config_v1>(), 88);
        assert_eq!(raw::METASK_AGENTCORE_TEAM_ROLE_LEAD, 1);
        assert_eq!(raw::METASK_AGENTCORE_TEAM_ROLE_MEMBER, 2);
        assert_eq!(raw::METASK_AGENTCORE_MAX_TEAM_NAME_BYTES_V1, 64);
        assert_eq!(raw::METASK_AGENTCORE_MAX_TEAM_MEMBER_BYTES_V1, 64);
        assert_eq!(size_of::<raw::metask_agentcore_auth_api_v1>(), 80);
        assert_eq!(size_of::<raw::metask_agentcore_provider_api_v1>(), 56);
        assert_eq!(size_of::<raw::metask_agentcore_models_api_v1>(), 40);
        assert_eq!(size_of::<raw::metask_agentcore_agents_api_v1>(), 16);
        assert_eq!(size_of::<raw::metask_agentcore_transcript_api_v1>(), 104);
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_transcript_api_v1, export_session),
            48
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_transcript_api_v1, rename_session),
            56
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_transcript_api_v1, set_archived),
            64
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_transcript_api_v1, migrate_sessions),
            72
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_transcript_api_v1, session_occupancy),
            80
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_transcript_api_v1, request_handoff),
            88
        );
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_transcript_api_v1, import_progress),
            96
        );
        assert_eq!(size_of::<raw::metask_agentcore_jobs_api_v1>(), 56);
        assert_eq!(
            std::mem::offset_of!(raw::metask_agentcore_jobs_api_v1, stop_all),
            48
        );
        assert_eq!(size_of::<raw::metask_agentcore_kg_api_v1>(), 32);
        assert_eq!(size_of::<raw::metask_agentcore_teamwork_api_v1>(), 48);
        assert_eq!(size_of::<raw::metask_agentcore_api_v1>(), 144);
        assert_eq!(
            size_of::<raw::metask_agentcore_process_plugin_source_v1>(),
            48
        );
        assert_eq!(
            size_of::<raw::metask_agentcore_runtime_plugin_config_v1>(),
            72
        );
        assert_eq!(size_of::<raw::metask_agentcore_host_result_sink_v1>(), 56);
        assert_eq!(size_of::<raw::metask_agentcore_host_stream_tool_v1>(), 96);
        assert_eq!(size_of::<raw::metask_agentcore_mcp_configuration_v1>(), 64);
        assert_eq!(size_of::<raw::metask_agentcore_mcp_apply_report_v1>(), 64);
        assert_eq!(
            size_of::<raw::metask_agentcore_session_host_config_v1>(),
            168
        );
        assert_eq!(
            size_of::<raw::metask_agentcore_checkpoint_export_result_v1>(),
            96
        );

        let mut raw = host_bytes_from_vec(b"owned".to_vec());
        assert_eq!(
            unsafe { borrowed_bytes(bytes_view(b"borrowed")) }.unwrap(),
            b"borrowed"
        );
        assert_eq!(owned_bytes_slice(&raw).unwrap(), b"owned");
        unsafe { release_host_bytes(&mut raw) }.unwrap();
        assert!(raw.ptr.is_null());
        assert_eq!(raw.len, 0);
    }
}
