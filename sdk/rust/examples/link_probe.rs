fn main() {
    let api = metask_agentcore_sys::Api::discover()
        .expect("AgentCore Revision 28 exact discovery failed");
    let output = api.owned_buffer();
    assert!(output
        .as_bytes()
        .expect("empty output is canonical")
        .is_empty());
    assert_eq!(
        unsafe { (*api.as_raw()).abi_revision },
        metask_agentcore_sys::METASK_AGENTCORE_ABI_REVISION
    );
    let raw = unsafe { &*api.as_raw() };
    let runtime = unsafe { &*raw.runtime };
    let session = unsafe { &*raw.session };
    let session_control = unsafe { &*raw.session_control };
    let skill = unsafe { &*raw.skill };
    let mcp = unsafe { &*raw.mcp };
    let goal = unsafe { &*raw.goal };
    let team = unsafe { &*raw.team };
    let transcript = unsafe { &*raw.transcript };

    macro_rules! assert_slot {
        ($safe:expr, $raw:expr) => {
            assert_eq!($safe.unwrap() as usize, $raw.unwrap() as usize)
        };
    }

    assert_slot!(api.buffer_release(), raw.buffer_release);
    assert_slot!(api.runtime().create(), runtime.create);
    assert_slot!(api.runtime().destroy(), runtime.destroy);
    assert_slot!(
        api.runtime().describe_directories(),
        runtime.describe_directories
    );
    assert_slot!(api.session().create(), session.create);
    assert_slot!(api.session().destroy(), session.destroy);
    assert_slot!(api.session().run_input(), session.run_input);
    assert_slot!(api.session().abort(), session.abort);
    assert_slot!(api.session().submit_input(), session.submit_input);
    assert_slot!(api.session().update_credential(), session.update_credential);
    assert_slot!(api.session_control().restore(), session_control.restore);
    assert_slot!(api.session_control().describe(), session_control.describe);
    assert_slot!(api.session_control().set_model(), session_control.set_model);
    assert_slot!(
        api.session_control().update_permission_rules(),
        session_control.update_permission_rules
    );
    assert_slot!(api.session_control().compact(), session_control.compact);
    assert_slot!(
        api.session_control().abort_compact(),
        session_control.abort_compact
    );
    assert_slot!(
        api.session_control().export_checkpoint(),
        session_control.export_checkpoint
    );
    assert_slot!(
        api.session_control().rewind_to_user_message(),
        session_control.rewind_to_user_message
    );
    assert_slot!(api.skill().resolve_catalog(), skill.resolve_catalog);
    assert_slot!(api.skill().release_catalog(), skill.release_catalog);
    assert_slot!(api.skill().bind_policy(), skill.bind_policy);
    assert_slot!(api.mcp().apply_configuration(), mcp.apply_configuration);
    assert_slot!(api.mcp().refresh(), mcp.refresh);
    assert_slot!(api.mcp().describe(), mcp.describe);
    assert_slot!(api.mcp().update_selection(), mcp.update_selection);
    assert_slot!(api.goal().get(), goal.get);
    assert_slot!(api.goal().set(), goal.set);
    assert_slot!(api.goal().update(), goal.update);
    assert_slot!(api.goal().clear(), goal.clear);
    assert_slot!(api.team().describe(), team.describe);
    assert_slot!(api.team().poll(), team.poll);
    assert_slot!(
        api.session_control().rename_session(),
        session_control.rename_session
    );
    assert_slot!(api.session_control().handoff(), session_control.handoff);
    assert_slot!(api.transcript().rename_session(), transcript.rename_session);
    assert_slot!(api.transcript().set_archived(), transcript.set_archived);
    assert_slot!(
        api.transcript().migrate_sessions(),
        transcript.migrate_sessions
    );
    assert_slot!(
        api.transcript().session_occupancy(),
        transcript.session_occupancy
    );
    assert_slot!(
        api.transcript().request_handoff(),
        transcript.request_handoff
    );
    assert_slot!(
        api.transcript().import_progress(),
        transcript.import_progress
    );
    assert!(unsafe {
        metask_agentcore_sys::metask_agentcore_get_api(
            metask_agentcore_sys::METASK_AGENTCORE_ABI_V1 + 1,
        )
    }
    .is_null());
    let mut prior_revision = unsafe { *api.as_raw() };
    prior_revision.abi_revision = metask_agentcore_sys::METASK_AGENTCORE_ABI_REVISION - 1;
    assert!(matches!(
        unsafe { metask_agentcore_sys::Api::from_raw(&prior_revision) },
        Err(metask_agentcore_sys::AbiError::UnsupportedAbi)
    ));
}
