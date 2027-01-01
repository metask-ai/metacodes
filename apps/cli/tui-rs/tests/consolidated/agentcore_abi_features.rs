#[path = "../../agentcore-sys/src/abi_features.rs"]
mod abi_features;

use abi_features::AbiFeatures;

const RAW_REV34: &str = "pub struct metask_agentcore_runtime_settings_v1 {\n    pub sessions_dir: metask_agentcore_bytes_view_v1,\n}\n";
const RAW_REV37: &str = "pub const METASK_AGENTCORE_AUTO_TITLE_ON: u32 = 1;\npub struct metask_agentcore_runtime_settings_v1 {\n    pub sessions_dir: metask_agentcore_bytes_view_v1,\n}\npub struct metask_agentcore_session_create_config_v1 {\n    pub auto_title_code: u32,\n}\n";
const RAW_REV38: &str = "pub const METASK_AGENTCORE_AUTO_TITLE_ON: u32 = 1;\npub struct metask_agentcore_runtime_settings_v1 {\n    pub sessions_dir: metask_agentcore_bytes_view_v1,\n}\npub struct metask_agentcore_session_create_config_v1 {\n    pub auto_title_code: u32,\n    pub sync_gate_code: u32,\n}\n";
const LIB_REV34: &str = "impl SessionControlApi {\n    pub fn poll_events(self) {}\n}\n";
const LIB_REV37: &str = "impl SessionControlApi {\n    pub fn rename_session(self) {}\n}\nimpl TranscriptApi {\n    pub fn rename_session(self) {}\n}\n";
const LIB_REV38: &str = "impl SessionControlApi {\n    pub fn rename_session(self) {}\n    pub fn handoff(self) {}\n}\nimpl TranscriptApi {\n    pub fn rename_session(self) {}\n    pub fn session_occupancy(self) {}\n    pub fn request_handoff(self) {}\n    pub fn import_progress(self) {}\n}\n";

#[test]
fn a_revision_34_bundle_lacks_auto_title_and_rename_and_cannot_back_a_release_build() {
    let features = AbiFeatures::probe(RAW_REV34, LIB_REV34);
    assert!(features.sessions_dir);
    assert!(!features.auto_title);
    assert!(!features.rename_session);
    let gap = features.release_gap().expect("release build refused");
    assert!(gap.contains("ABI revision 38"), "{gap}");
    assert!(gap.contains("auto_title_code"), "{gap}");
    assert!(gap.contains("rename_session"), "{gap}");
}

#[test]
fn a_revision_37_bundle_cannot_share_sessions_and_cannot_back_a_release_build() {
    let features = AbiFeatures::probe(RAW_REV37, LIB_REV37);
    assert_eq!(
        features,
        AbiFeatures {
            sessions_dir: true,
            auto_title: true,
            rename_session: true,
            shared_sessions: false,
            import_progress: false,
        }
    );
    let gap = features.release_gap().expect("release build refused");
    assert!(gap.contains("shared_sessions"), "{gap}");
}

#[test]
fn a_revision_38_bundle_has_every_feature_a_release_build_needs() {
    let features = AbiFeatures::probe(RAW_REV38, LIB_REV38);
    assert!(features.shared_sessions && features.import_progress);
    assert_eq!(features.release_gap(), None);
    let without_progress = LIB_REV38.replace("    pub fn import_progress(self) {}\n", "");
    let features = AbiFeatures::probe(RAW_REV38, &without_progress);
    assert!(features.shared_sessions && !features.import_progress);
    assert_eq!(features.release_gap(), None);
}

#[test]
fn this_tree_sdk_bindings_have_every_feature_a_release_build_needs() {
    let raw = include_str!("../../../../../sdk/rust/src/raw.rs");
    let lib = include_str!("../../../../../sdk/rust/src/lib.rs");
    assert_eq!(AbiFeatures::probe(raw, lib).release_gap(), None);
}

#[test]
fn the_release_build_script_asks_for_the_release_check() {
    let script = include_str!("../../scripts/release-build.sh");
    assert!(
        script.contains(&format!("export {}=1\n", abi_features::RELEASE_ENV)),
        "release-build.sh must export {}=1",
        abi_features::RELEASE_ENV
    );
}
