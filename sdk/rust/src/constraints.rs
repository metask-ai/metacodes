use crate::raw;
use std::ffi::c_void;
use std::mem::size_of;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::Arc;

#[derive(Debug)]
pub struct RequestBound {
    pub session_id: String,
    pub run_id: u64,
    pub max_input_tokens: u64,
    pub max_output_tokens: u64,
}

type Gate = dyn Fn(RequestBound) -> Result<bool, ()> + Send + Sync + 'static;

struct Context {
    gate: Box<Gate>,
}

pub struct RunConstraints {
    policy_json: Vec<u8>,
    context: Option<Arc<Context>>,
}

impl RunConstraints {
    pub fn new(policy_json: impl Into<Vec<u8>>) -> Self {
        Self {
            policy_json: policy_json.into(),
            context: None,
        }
    }

    pub fn with_request_gate<F>(mut self, gate: F) -> Self
    where
        F: Fn(RequestBound) -> Result<bool, ()> + Send + Sync + 'static,
    {
        self.context = Some(Arc::new(Context {
            gate: Box::new(gate),
        }));
        self
    }

    pub fn descriptor(&self) -> raw::metask_agentcore_run_constraints_v1 {
        let mut descriptor: raw::metask_agentcore_run_constraints_v1 =
            unsafe { std::mem::zeroed() };
        descriptor.struct_size = size_of::<raw::metask_agentcore_run_constraints_v1>() as u32;
        if !self.policy_json.is_empty() {
            descriptor.policy_json = raw::metask_agentcore_bytes_view_v1 {
                ptr: self.policy_json.as_ptr(),
                len: self.policy_json.len() as u64,
            };
        }
        if let Some(context) = &self.context {
            descriptor.ctx = Arc::as_ptr(context).cast_mut().cast();
            descriptor.on_request = Some(request);
            descriptor.retain = Some(retain);
            descriptor.release = Some(release);
        }
        descriptor
    }
}

unsafe extern "C" fn retain(ctx: *mut c_void) -> u32 {
    unsafe { Arc::increment_strong_count(ctx.cast::<Context>()) };
    raw::METASK_AGENTCORE_STATUS_OK
}

unsafe extern "C" fn release(ctx: *mut c_void) {
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        Arc::decrement_strong_count(ctx.cast::<Context>())
    }));
}

unsafe extern "C" fn request(
    ctx: *mut c_void,
    run: *const raw::metask_agentcore_run_context_v1,
    bound: *const raw::metask_agentcore_request_bound_v1,
) -> u32 {
    catch_unwind(AssertUnwindSafe(|| {
        let context = unsafe { &*ctx.cast::<Context>() };
        let run = unsafe { &*run };
        let bound = unsafe { &*bound };
        let id =
            unsafe { std::slice::from_raw_parts(run.session_id.ptr, run.session_id.len as usize) };
        let session_id = std::str::from_utf8(id).map_err(|_| ())?.to_owned();
        (context.gate)(RequestBound {
            session_id,
            run_id: run.run_id,
            max_input_tokens: bound.max_input_tokens,
            max_output_tokens: bound.max_output_tokens,
        })
    }))
    .ok()
    .and_then(Result::ok)
    .map(u32::from)
    .unwrap_or(2)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn callback_panics_do_not_escape_the_c_boundary() {
        let constraints =
            RunConstraints::new(b"{}".to_vec()).with_request_gate(|_| panic!("gate failure"));
        let descriptor = constraints.descriptor();
        let mut run: raw::metask_agentcore_run_context_v1 = unsafe { std::mem::zeroed() };
        run.session_id = raw::metask_agentcore_bytes_view_v1 {
            ptr: b"test".as_ptr(),
            len: 4,
        };
        let bound = raw::metask_agentcore_request_bound_v1 {
            struct_size: 24,
            reserved0: 0,
            max_input_tokens: 100,
            max_output_tokens: 10,
        };
        assert_eq!(
            unsafe { descriptor.on_request.unwrap()(descriptor.ctx, &run, &bound) },
            2
        );
    }

    #[test]
    fn retained_context_survives_descriptor_owner() {
        let constraints = RunConstraints::new(b"{}".to_vec()).with_request_gate(|_| Ok(false));
        let descriptor = constraints.descriptor();
        let context = constraints.context.as_ref().unwrap();
        let weak = Arc::downgrade(context);
        unsafe { assert_eq!(descriptor.retain.unwrap()(descriptor.ctx), 0) };
        drop(constraints);
        assert!(weak.upgrade().is_some());
        unsafe { descriptor.release.unwrap()(descriptor.ctx) };
        assert!(weak.upgrade().is_none());
    }
    #[test]
    fn native_gate_denies_before_network_on_the_old_options_and_callback_layouts() {
        std::thread::Builder::new()
            .stack_size(64 * 1024 * 1024)
            .spawn(|| unsafe {
                use std::ptr;
                let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
                listener.set_nonblocking(true).unwrap();
                let endpoint = format!("http://{}/v1/messages", listener.local_addr().unwrap());
                let api = crate::Api::discover().unwrap();
                let mut runtime = ptr::null_mut();
                let mut config: raw::metask_agentcore_runtime_config_v1 = std::mem::zeroed();
                config.struct_size = size_of::<raw::metask_agentcore_runtime_config_v1>() as u32;
                let mut diagnostic = api.owned_buffer();
                assert_eq!(
                    api.runtime().create().unwrap()(
                        &config,
                        ptr::null(),
                        &mut runtime,
                        diagnostic.as_mut_ptr()
                    ),
                    0
                );
                let view = |s: &str| raw::metask_agentcore_bytes_view_v1 {
                    ptr: s.as_ptr(),
                    len: s.len() as u64,
                };
                let mut host: raw::metask_agentcore_session_host_config_v1 = std::mem::zeroed();
                host.struct_size = size_of::<raw::metask_agentcore_session_host_config_v1>() as u32;
                host.provider_kind_code = raw::METASK_AGENTCORE_PROVIDER_ANTHROPIC;
                host.permission_mode_code = raw::METASK_AGENTCORE_PERMISSION_DEFAULT;
                host.shell_policy_code = raw::METASK_AGENTCORE_SHELL_DISABLED;
                host.api_key = view("test-key");
                host.base_url = view(&endpoint);
                let workspace = std::env::current_dir().unwrap();
                host.workspace_root = view(workspace.to_str().unwrap());
                let mut create: raw::metask_agentcore_session_create_config_v1 = std::mem::zeroed();
                create.struct_size =
                    size_of::<raw::metask_agentcore_session_create_config_v1>() as u32;
                create.host = &host;
                create.model = view("mock-model");
                let mut session = ptr::null_mut();
                let mut callbacks: raw::metask_agentcore_session_callbacks_v1 = std::mem::zeroed();
                callbacks.struct_size = 88;
                unsafe extern "C" fn event(
                    _: *mut c_void,
                    _: *const raw::metask_agentcore_run_context_v1,
                    _: raw::metask_agentcore_bytes_view_v1,
                ) -> u32 {
                    0
                }
                callbacks.on_event = Some(event);
                assert_eq!(
                    api.session().create().unwrap()(
                        runtime,
                        &create,
                        &callbacks,
                        &mut session,
                        diagnostic.as_mut_ptr()
                    ),
                    0
                );
                let constraints = RunConstraints::new(b"{}".to_vec()).with_request_gate(|bound| {
                    assert_eq!(bound.run_id, 1);
                    assert!(!bound.session_id.is_empty());
                    assert!(bound.max_input_tokens > 0 && bound.max_output_tokens > 0);
                    Ok(false)
                });
                let descriptor = constraints.descriptor();
                let mut input: raw::metask_agentcore_run_input_v1 = std::mem::zeroed();
                input.struct_size = size_of::<raw::metask_agentcore_run_input_v1>() as u32;
                input.kind_code = raw::METASK_AGENTCORE_RUN_INPUT_TEXT;
                input.text = view("stop at the request boundary");
                let mut options: raw::metask_agentcore_run_options_v1 = std::mem::zeroed();
                options.struct_size = 40;
                options.max_turns = 1;
                let mut result = std::mem::zeroed();
                assert_eq!(
                    api.session().run_input_constrained().unwrap()(
                        session,
                        1,
                        &input,
                        &options,
                        &descriptor,
                        &mut result,
                        diagnostic.as_mut_ptr()
                    ),
                    0
                );
                assert_eq!(result.stop_reason_code, raw::METASK_AGENTCORE_STOP_BUDGET);
                assert_eq!(
                    listener.accept().unwrap_err().kind(),
                    std::io::ErrorKind::WouldBlock
                );
                drop(constraints);
                assert_eq!(
                    api.session().destroy().unwrap()(session, diagnostic.as_mut_ptr()),
                    0
                );
                assert_eq!(
                    api.runtime().destroy().unwrap()(runtime, diagnostic.as_mut_ptr()),
                    0
                );
            })
            .unwrap()
            .join()
            .unwrap();
    }
}
