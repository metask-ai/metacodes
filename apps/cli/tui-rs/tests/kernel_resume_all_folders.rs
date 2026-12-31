#![cfg(feature = "kernel")]

mod kernel_support;

use std::ffi::OsString;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::OnceLock;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::sessions;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::OpenTarget;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::SessionListQuery;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::kernel::real::RealConfig;
use metacodes_tui::kernel::real::RealKernel;

static PROCESS_LOCK: Mutex<()> = Mutex::new(());

const ALL_FOLDERS: &str = "saved sessions listed across every folder";

struct SharedDirs {
    _root: tempfile::TempDir,
    state_dir: PathBuf,
    sessions_dir: PathBuf,
}

fn shared_dirs() -> (PathBuf, PathBuf) {
    static SHARED: OnceLock<SharedDirs> = OnceLock::new();
    let dirs = SHARED.get_or_init(|| {
        let root = tempfile::tempdir().expect("tempdir");
        let state_dir = real_dir(&root.path().join("state"));
        let sessions_dir = real_dir(&root.path().join("sessions"));
        SharedDirs {
            _root: root,
            state_dir,
            sessions_dir,
        }
    });
    let projects = dirs.sessions_dir.join("projects");
    if projects.exists() {
        let _ = std::fs::remove_dir_all(&projects);
    }
    let deleted = dirs.sessions_dir.join(".deleted-sessions");
    if deleted.exists() {
        let _ = std::fs::remove_dir_all(&deleted);
    }
    (dirs.state_dir.clone(), dirs.sessions_dir.clone())
}

struct CwdGuard(PathBuf);

impl CwdGuard {
    fn capture() -> Self {
        Self(std::env::current_dir().expect("current_dir"))
    }
}

impl Drop for CwdGuard {
    fn drop(&mut self) {
        let _ = std::env::set_current_dir(&self.0);
    }
}

struct EnvGuard {
    saved: Vec<(&'static str, Option<OsString>)>,
}

impl EnvGuard {
    fn set(pairs: &[(&'static str, &Path)]) -> Self {
        let mut saved = Vec::with_capacity(pairs.len());
        for (name, value) in pairs {
            saved.push((*name, std::env::var_os(name)));
            unsafe { std::env::set_var(name, value) };
        }
        Self { saved }
    }
}

impl Drop for EnvGuard {
    fn drop(&mut self) {
        for (name, value) in self.saved.drain(..) {
            match value {
                Some(v) => unsafe { std::env::set_var(name, v) },
                None => unsafe { std::env::remove_var(name) },
            }
        }
    }
}

fn real_dir(path: &Path) -> PathBuf {
    std::fs::create_dir_all(path).expect("mkdir");
    metacodes_tui::kernel::real_path(path).expect("canonical path")
}

fn make_config(
    state_dir: &Path,
    sessions_dir: &Path,
    home_dir: &Path,
    workspace: &Path,
    provider: &MockProvider,
) -> RealConfig {
    let mut cfg = RealConfig::new(
        state_dir.to_path_buf(),
        workspace.to_path_buf(),
        provider.url.clone(),
        "mock-model".into(),
    );
    cfg.api_key = metacodes_tui::route::Secret::new("test-key");
    cfg.sessions_dir = Some(sessions_dir.to_path_buf());
    cfg.workspace_home = Some(home_dir.to_path_buf());
    cfg
}

fn wait_all_listed(
    inbox: &mut kernel_support::Inbox,
    expected_seq: u64,
) -> Vec<sessions::SessionEntry> {
    let msg = inbox.wait_for(
        |m| matches!(m, KernelMsg::AllSessionsListed { seq, .. } if *seq == expected_seq),
    );
    let KernelMsg::AllSessionsListed { listed, .. } = msg else {
        unreachable!()
    };
    let json = listed.expect("scope=all listing succeeded");
    sessions::parse(&json).expect("valid all sessions json")
}

#[test]
fn all_folders_listing_orders_current_first_and_hints_other_folder_on_title_resume() {
    if kernel_support::skip_below_kernel_version((0, 24, 1), ALL_FOLDERS) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let _lock = PROCESS_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _cwd = CwdGuard::capture();

        let root = tempfile::tempdir().expect("tempdir");
        let (state_dir, sessions_dir) = shared_dirs();
        let home_dir = real_dir(&root.path().join("home"));
        let folder_a = real_dir(&root.path().join("folder-a"));
        let folder_b = real_dir(&root.path().join("folder-b"));

        let provider = MockProvider::start(vec![
            Step::Text("reply in a".into()),
            Step::Text("reply in b".into()),
        ]);

        let id_a = "aaaa11110000000000000001";
        let id_b = "bbbb22220000000000000002";

        {
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_a, &provider);
            cfg.new_session_id = Some(id_a.into());
            let mut k = RealKernel::start(cfg, sink).expect("start in a");
            k.run_input("alpha question").expect("run in a");
            let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
            else {
                unreachable!()
            };
            assert_eq!(end.outcome, RunOutcome::Completed);
            k.rename_session_in(None, id_a, "Alpha Title")
                .expect("rename a");
        }
        {
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_b, &provider);
            cfg.new_session_id = Some(id_b.into());
            let mut k = RealKernel::start(cfg, sink).expect("start in b");
            k.run_input("beta question").expect("run in b");
            let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
            else {
                unreachable!()
            };
            assert_eq!(end.outcome, RunOutcome::Completed);
            k.rename_session_in(None, id_b, "Beta Only Title")
                .expect("rename b");
        }

        let (sink, mut inbox) = kernel_support::channel_sink();
        let cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_a, &provider);
        let mut kernel = RealKernel::start(cfg, sink).expect("open in a");
        kernel.start_all_sessions_list(7, &SessionListQuery::default());
        let listed = wait_all_listed(&mut inbox, 7);
        assert_eq!(listed.len(), 2, "{listed:#?}");
        assert!(listed[0].last_modified_ns >= listed[1].last_modified_ns);
        let entry_a = listed.iter().find(|e| e.session_id == id_a).expect("id_a");
        let entry_b = listed.iter().find(|e| e.session_id == id_b).expect("id_b");
        assert!(entry_a.in_current_folder);
        assert!(!entry_b.in_current_folder);
        assert_eq!(entry_b.folder_source, "recorded");
        assert_eq!(
            entry_b.folder.as_deref(),
            Some(folder_b.to_string_lossy().as_ref())
        );

        let mut picker = sessions::Picker::new(Vec::new(), sessions::now_ns());
        picker.apply_all_sessions(listed, sessions::now_ns());
        assert_eq!(picker.sessions[0].session_id, id_a);
        assert_eq!(picker.sessions[1].session_id, id_b);

        let (sink_hint, _inbox_hint) = kernel_support::channel_sink();
        let mut cfg_hint = make_config(&state_dir, &sessions_dir, &home_dir, &folder_a, &provider);
        cfg_hint.resume_session_id = Some("Beta Only Title".into());
        cfg_hint.pick_when_refused = false;
        let err = match RealKernel::start(cfg_hint, sink_hint) {
            Ok(_) => panic!("expected --resume title in wrong folder to fail with hint"),
            Err(err) => err,
        };
        assert!(
            err.detail.contains("Found in another folder:")
                && err.detail.contains(&folder_b.display().to_string()),
            "{}",
            err.detail
        );
    });
}

#[test]
fn folder_switch_isolates_permissions_and_keeps_origin_when_target_settings_are_broken() {
    kernel_support::run_on_big_stack(|| {
        let _lock = PROCESS_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _cwd = CwdGuard::capture();

        let root = tempfile::tempdir().expect("tempdir");
        let (state_dir, sessions_dir) = shared_dirs();
        let home_dir = real_dir(&root.path().join("home"));
        let folder_a = real_dir(&root.path().join("folder-a"));
        let folder_b = real_dir(&root.path().join("folder-b"));
        let folder_c = real_dir(&root.path().join("folder-c"));
        let folder_e = real_dir(&root.path().join("folder-e"));
        for dir in [&folder_a, &folder_b, &folder_c, &folder_e] {
            std::fs::create_dir_all(dir.join(".git")).unwrap();
        }

        std::fs::create_dir_all(home_dir.join(".claude")).unwrap();
        std::fs::write(
            home_dir.join(".claude").join("settings.json"),
            r#"{"permissions":{"defaultMode":"default"}}"#,
        )
        .unwrap();

        std::fs::create_dir_all(folder_a.join(".claude")).unwrap();
        std::fs::write(
            folder_a.join(".claude").join("settings.json"),
            r#"{"permissions":{"defaultMode":"bypassPermissions","allow":["Write"]}}"#,
        )
        .unwrap();

        std::fs::create_dir_all(folder_b.join(".claude")).unwrap();
        std::fs::write(
            folder_b.join(".claude").join("settings.json"),
            r#"{"permissions":{"deny":["Write"]}}"#,
        )
        .unwrap();

        std::fs::create_dir_all(folder_c.join(".claude")).unwrap();
        std::fs::write(
            folder_c.join(".claude").join("settings.json"),
            "{ malformed json",
        )
        .unwrap();

        let denied_file = folder_b.join("denied.txt");
        let prompted_file = folder_e.join("prompted.txt");
        let provider = MockProvider::start(vec![
            Step::Text("saved in b".into()),
            Step::Text("saved in e".into()),
            Step::Tool(
                "Write".into(),
                serde_json::json!({
                    "file_path": denied_file.display().to_string(),
                    "content": "must not be written"
                }),
            ),
            Step::Text("after denied tool".into()),
            Step::Text("still alive in b".into()),
            Step::Tool(
                "Write".into(),
                serde_json::json!({
                    "file_path": prompted_file.display().to_string(),
                    "content": "requires prompt"
                }),
            ),
            Step::Text("after denied prompt in e".into()),
        ]);

        let id_b = "bbbb33330000000000000003";
        let id_e = "eeee33330000000000000009";
        {
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_b, &provider);
            cfg.new_session_id = Some(id_b.into());
            let mut kb = RealKernel::start(cfg, sink).expect("start in b");
            kb.run_input("seed b").expect("seed b");
            let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
            else {
                unreachable!()
            };
            assert_eq!(end.outcome, RunOutcome::Completed);
        }
        {
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_e, &provider);
            cfg.new_session_id = Some(id_e.into());
            let mut ke = RealKernel::start(cfg, sink).expect("start in e");
            ke.run_input("seed e").expect("seed e");
            let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
            else {
                unreachable!()
            };
            assert_eq!(end.outcome, RunOutcome::Completed);
        }

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg_a = make_config(&state_dir, &sessions_dir, &home_dir, &folder_a, &provider);
        let places_a = metacodes_tui::app::settings::PermissionPlaces::discover(
            &folder_a,
            Some(home_dir.clone()),
        );
        cfg_a.permission_mode = places_a.startup(None).mode.to_string();
        assert_eq!(cfg_a.permission_mode, "bypassPermissions");
        cfg_a.permission_rules = places_a.load_checked().expect("rules a");
        assert!(cfg_a.permission_rules.allow.iter().any(|r| r == "Write"));
        let mut kernel = RealKernel::start(cfg_a, sink).expect("start in a");

        let target_b = OpenTarget {
            id: id_b.into(),
            line: "/resume seed b".into(),
            title: None,
            untitled: false,
        };
        let outcome = kernel
            .switch_folder(&folder_b, &target_b)
            .expect("switch a -> b");
        assert!(outcome.deferred_target.is_none());
        assert!(!outcome.messages.is_empty());
        assert_eq!(kernel.session_info().cwd, folder_b.display().to_string());
        assert_eq!(kernel.session_info().permission_mode, "default");
        assert_eq!(
            metacodes_tui::kernel::real_path(&std::env::current_dir().unwrap()).unwrap(),
            folder_b
        );

        kernel.run_input("try write in b").expect("run in b");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed);
        assert!(
            !denied_file.exists(),
            "folder B deny rule must block Write instead of inheriting folder A allow"
        );
        assert!(inbox.seen.iter().any(|m| matches!(
            m,
            KernelMsg::Event(CoreEvent::ToolResult(r)) if r.name == "Write" && r.is_error
        )));
        assert_eq!(
            kernel_support::last_constraints(&kernel)["project_rules"],
            serde_json::json!(true)
        );

        let target_c = OpenTarget {
            id: "cccc44440000000000000004".into(),
            line: "/resume broken".into(),
            title: None,
            untitled: false,
        };
        let err = kernel
            .switch_folder(&folder_c, &target_c)
            .expect_err("malformed settings in target folder must fail switch");
        assert!(!err.is_empty());
        assert_eq!(kernel.session_info().cwd, folder_b.display().to_string());
        assert_eq!(kernel.session_info().permission_mode, "default");
        assert_eq!(kernel.session_id().as_deref(), Some(id_b));

        kernel
            .run_input("continue in b after failure")
            .expect("run b");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed);

        let (sink_rev, mut inbox_rev) = kernel_support::channel_sink();
        let mut cfg_a2 = make_config(&state_dir, &sessions_dir, &home_dir, &folder_a, &provider);
        cfg_a2.permission_mode = places_a.startup(None).mode.to_string();
        cfg_a2.permission_rules = places_a.load_checked().expect("rules a2");
        let mut kernel_rev = RealKernel::start(cfg_a2, sink_rev).expect("start in a2");
        let target_e = OpenTarget {
            id: id_e.into(),
            line: "/resume seed e".into(),
            title: None,
            untitled: false,
        };
        kernel_rev
            .switch_folder(&folder_e, &target_e)
            .expect("switch a -> e");
        assert_eq!(kernel_rev.session_info().permission_mode, "default");
        kernel_rev.run_input("try write in clean e").expect("run e");
        let req =
            inbox_rev.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)));
        let KernelMsg::UiRequest(UiRequest::Permission(perm)) = req else {
            panic!("folder A allow rule must not carry over to clean folder E: {req:?}");
        };
        assert_eq!(perm.tool.name, "Write");
        kernel_rev.answer(UiResponse::Permission {
            choice: PermissionChoice::DenyOnce,
            request_id: perm.request_id,
            policy_generation: perm.policy_generation,
            rule_id: None,
        });
        let KernelMsg::RunEnded(end) = inbox_rev.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed);
        assert!(!prompted_file.exists());
    });
}

#[test]
fn metawork_0_3_12_automatic_workspace_without_folder_json_e2e_resume_and_continue() {
    if kernel_support::skip_below_kernel_version((0, 24, 1), ALL_FOLDERS) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let _lock = PROCESS_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _cwd = CwdGuard::capture();

        let root = tempfile::tempdir().expect("tempdir");
        let (state_dir, sessions_dir) = shared_dirs();
        let fake_home = real_dir(&root.path().join("fake-home"));
        let folder_a = real_dir(&root.path().join("folder-a"));

        #[cfg(target_os = "macos")]
        let mw_workspace_rel =
            Path::new("Library/Application Support/MetaWork/Data/workspaces/mw-auto-0312");
        #[cfg(windows)]
        let mw_workspace_rel = Path::new("AppData/Roaming/MetaWork/Data/workspaces/mw-auto-0312");
        #[cfg(all(unix, not(target_os = "macos")))]
        let mw_workspace_rel = Path::new(".config/MetaWork/Data/workspaces/mw-auto-0312");

        let mw_workspace = real_dir(&fake_home.join(mw_workspace_rel));
        let xdg_config = real_dir(&fake_home.join(".config"));
        let appdata = real_dir(&fake_home.join("AppData/Roaming"));

        let _env = EnvGuard::set(&[
            ("HOME", &fake_home),
            ("USERPROFILE", &fake_home),
            ("XDG_CONFIG_HOME", &xdg_config),
            ("APPDATA", &appdata),
        ]);

        let provider = MockProvider::start(vec![
            Step::Text("metawork initial answer".into()),
            Step::Text("metacodes follow-up answer".into()),
        ]);

        let mw_session_id = "abab55550000000000000005";
        {
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = make_config(
                &state_dir,
                &sessions_dir,
                &fake_home,
                &mw_workspace,
                &provider,
            );
            cfg.new_session_id = Some(mw_session_id.into());
            let mut k = RealKernel::start(cfg, sink).expect("seed metawork session");
            k.run_input("metawork 0.3.12 original prompt")
                .expect("seed run");
            let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
            else {
                unreachable!()
            };
            assert_eq!(end.outcome, RunOutcome::Completed);
        }

        let projects_root = sessions_dir.join("projects");
        let mut mw_project_dir = None;
        for entry in std::fs::read_dir(&projects_root).unwrap() {
            let p = entry.unwrap().path();
            if p.join(mw_session_id).is_dir() {
                mw_project_dir = Some(p);
                break;
            }
        }
        let mw_project_dir = mw_project_dir.expect("metawork project dir exists");
        let folder_json = mw_project_dir.join("folder.json");
        if folder_json.exists() {
            std::fs::remove_file(&folder_json).expect("simulate 0.3.12 without folder.json");
        }
        let meta_path = mw_project_dir.join(mw_session_id).join("meta.json");
        let mut meta: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&meta_path).unwrap()).unwrap();
        meta["creator_product"] = serde_json::Value::String("metawork".into());
        meta["writer_product"] = serde_json::Value::String("metawork".into());
        std::fs::write(&meta_path, serde_json::to_string(&meta).unwrap()).unwrap();

        let (sink, mut inbox) = kernel_support::channel_sink();
        let cfg = make_config(&state_dir, &sessions_dir, &fake_home, &folder_a, &provider);
        let mut kernel = RealKernel::start(cfg, sink).expect("start in folder a");
        kernel.start_all_sessions_list(1, &SessionListQuery::default());
        let listed = wait_all_listed(&mut inbox, 1);
        let mw_entry = listed
            .iter()
            .find(|e| e.session_id == mw_session_id)
            .expect("metawork 0.3.12 session must be discovered");
        assert!(!mw_entry.in_current_folder);
        assert_eq!(mw_entry.folder_source, "metawork_automatic");
        assert_eq!(mw_entry.effective_source(), "metawork");
        assert_eq!(
            mw_entry.folder.as_deref(),
            Some(mw_workspace.to_string_lossy().as_ref())
        );
        assert_eq!(
            metacodes_tui::l10n::with(metacodes_tui::l10n::Lang::En, || {
                sessions::folder_display_label(mw_entry)
            }),
            "MetaWork (no folder)"
        );
        assert_eq!(
            metacodes_tui::l10n::with(metacodes_tui::l10n::Lang::ZhCn, || {
                sessions::folder_display_label(mw_entry)
            }),
            "MetaWork（未选文件夹）"
        );

        let target = OpenTarget {
            id: mw_entry.session_id.clone(),
            line: format!("/resume {}", sessions::title(mw_entry)),
            title: sessions::session_title(mw_entry),
            untitled: mw_entry.untitled(),
        };
        let outcome = kernel
            .switch_folder(Path::new(mw_entry.folder.as_deref().unwrap()), &target)
            .expect("switch to metawork workspace");
        assert!(outcome.deferred_target.is_none());
        assert!(!outcome.messages.is_empty());

        kernel
            .run_input("follow up from metacodes")
            .expect("continue metawork session");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed);

        let transcript_text =
            std::fs::read_to_string(mw_project_dir.join(mw_session_id).join("transcript.jsonl"))
                .expect("read shared transcript");
        assert!(
            transcript_text.contains("metawork 0.3.12 original prompt"),
            "{transcript_text}"
        );
        assert!(
            transcript_text.contains("follow up from metacodes"),
            "{transcript_text}"
        );
        assert!(
            transcript_text.contains("metacodes follow-up answer"),
            "{transcript_text}"
        );
        assert!(folder_json.exists());
    });
}

#[test]
fn deleted_other_folder_remains_listed_and_refuses_switch_while_keeping_origin() {
    if kernel_support::skip_below_kernel_version((0, 24, 1), ALL_FOLDERS) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let _lock = PROCESS_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _cwd = CwdGuard::capture();

        let root = tempfile::tempdir().expect("tempdir");
        let (state_dir, sessions_dir) = shared_dirs();
        let home_dir = real_dir(&root.path().join("home"));
        let folder_a = real_dir(&root.path().join("folder-a"));
        let folder_d = real_dir(&root.path().join("folder-d"));

        let provider = MockProvider::start(vec![Step::Text("saved in d".into())]);
        let id_d = "dddd66660000000000000006";
        {
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_d, &provider);
            cfg.new_session_id = Some(id_d.into());
            let mut kd = RealKernel::start(cfg, sink).expect("start in d");
            kd.run_input("ephemeral folder prompt").expect("run in d");
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        }
        std::fs::remove_dir_all(&folder_d).expect("delete folder d");

        let (sink, mut inbox) = kernel_support::channel_sink();
        let cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_a, &provider);
        let mut kernel = RealKernel::start(cfg, sink).expect("start in a");
        kernel.start_all_sessions_list(1, &SessionListQuery::default());
        let listed = wait_all_listed(&mut inbox, 1);
        let entry_d = listed
            .iter()
            .find(|e| e.session_id == id_d)
            .expect("deleted folder session still listed");
        assert_eq!(
            entry_d.folder.as_deref(),
            Some(folder_d.to_string_lossy().as_ref())
        );

        let target_d = OpenTarget {
            id: id_d.into(),
            line: "/resume ephemeral".into(),
            title: None,
            untitled: false,
        };
        let err = kernel
            .switch_folder(&folder_d, &target_d)
            .expect_err("deleted folder must be refused");
        assert!(err.contains("no longer exists"), "{err}");
        assert_eq!(kernel.session_info().cwd, folder_a.display().to_string());
    });
}

#[test]
fn archived_cross_folder_session_can_be_resumed_via_switch_folder() {
    kernel_support::run_on_big_stack(|| {
        let _lock = PROCESS_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _cwd = CwdGuard::capture();

        let root = tempfile::tempdir().expect("tempdir");
        let (state_dir, sessions_dir) = shared_dirs();
        let home_dir = real_dir(&root.path().join("home"));
        let folder_a = real_dir(&root.path().join("folder-a"));
        let folder_b = real_dir(&root.path().join("folder-b"));

        let provider = MockProvider::start(vec![Step::Text("archived reply".into())]);
        let id_b = "aaaa77770000000000000007";
        {
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_b, &provider);
            cfg.new_session_id = Some(id_b.into());
            let mut kb = RealKernel::start(cfg, sink).expect("start in b");
            kb.run_input("archived prompt").expect("run in b");
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        }

        let projects_root = sessions_dir.join("projects");
        for entry in std::fs::read_dir(&projects_root).unwrap() {
            let p = entry.unwrap().path().join(id_b).join("meta.json");
            if p.is_file() {
                let mut meta: serde_json::Value =
                    serde_json::from_str(&std::fs::read_to_string(&p).unwrap()).unwrap();
                meta["archived"] = serde_json::Value::Bool(true);
                std::fs::write(&p, serde_json::to_string(&meta).unwrap()).unwrap();
            }
        }

        let (sink, _inbox) = kernel_support::channel_sink();
        let cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_a, &provider);
        let mut kernel = RealKernel::start(cfg, sink).expect("start in a");
        let target_b = OpenTarget {
            id: id_b.into(),
            line: "/resume archived prompt".into(),
            title: None,
            untitled: false,
        };
        let outcome = kernel
            .switch_folder(&folder_b, &target_b)
            .expect("archived cross-folder session must open via switch_folder");
        assert!(outcome.deferred_target.is_none());
        assert!(!outcome.messages.is_empty());
        assert_eq!(kernel.session_id().as_deref(), Some(id_b));
    });
}

#[test]
fn switching_folders_stops_the_old_folders_background_command_and_silences_its_kernel() {
    kernel_support::run_on_big_stack(|| {
        let _lock = PROCESS_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _cwd = CwdGuard::capture();

        let root = tempfile::tempdir().expect("tempdir");
        let (state_dir, sessions_dir) = shared_dirs();
        let home_dir = real_dir(&root.path().join("home"));
        let folder_a = real_dir(&root.path().join("folder-a"));
        let folder_b = real_dir(&root.path().join("folder-b"));
        let marker = folder_a.join("late.txt");

        let provider = MockProvider::start(vec![
            Step::Text("saved in b".into()),
            Step::Tool(
                "Bash".into(),
                serde_json::json!({
                    "command": "sleep 3; echo late > late.txt",
                    "run_in_background": true,
                }),
            ),
            Step::Text("started".into()),
        ]);
        let id_b = "aaaa88880000000000000008";
        {
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_b, &provider);
            cfg.new_session_id = Some(id_b.into());
            let mut kb = RealKernel::start(cfg, sink).expect("start in b");
            kb.run_input("prompt in b").expect("run in b");
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        }

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = make_config(&state_dir, &sessions_dir, &home_dir, &folder_a, &provider);
        cfg.permission_mode = "bypassPermissions".into();
        let mut kernel = RealKernel::start(cfg, sink).expect("start in a");
        kernel.run_input("start it").expect("run in a");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));

        let switched_at = std::time::Instant::now();
        kernel
            .switch_folder(
                &folder_b,
                &OpenTarget {
                    id: id_b.into(),
                    line: "/resume prompt in b".into(),
                    title: None,
                    untitled: false,
                },
            )
            .expect("switch to b");
        assert!(
            switched_at.elapsed() < std::time::Duration::from_secs(3),
            "the switch waited for the background command"
        );
        std::thread::sleep(std::time::Duration::from_secs(4));
        assert!(
            !marker.exists(),
            "the old folder's background command kept running after the switch"
        );
        assert_eq!(kernel.session_id().as_deref(), Some(id_b));
    });
}
