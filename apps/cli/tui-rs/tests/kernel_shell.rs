#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::shell_output_text;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::real::RealKernel;

#[test]
fn bang_command_runs_in_the_workspace_and_lands_in_the_next_request() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        std::fs::write(sandbox.workspace.join("marker.txt"), "").unwrap();
        let provider = MockProvider::start(vec![Step::Text("seen".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        let result = kernel.run_shell("ls").expect("run_shell");
        assert_eq!(shell_output_text(&result), "marker.txt", "{result}");
        assert!(kernel.run_shell("   ").is_err());
        kernel.run_input("what did ls say").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let texts = kernel_support::user_texts(&provider.bodies()[0]);
        assert!(
            texts.iter().any(|t| t.contains("[shell] $ ls")),
            "{texts:#?}"
        );
    });
}

#[cfg(unix)]
#[test]
fn a_bang_command_that_reads_a_stored_password_returns_and_sends_only_the_note() {
    if kernel_support::skip_below_abi_revision(36) {
        return;
    }
    use std::os::unix::fs::PermissionsExt;
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let bin = sandbox.dir.path().canonicalize().unwrap().join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let security = bin.join("security");
        std::fs::write(&security, "#!/bin/sh\nprintf 'pw-4711-SECRET\\n'\n").unwrap();
        std::fs::set_permissions(&security, std::fs::Permissions::from_mode(0o755)).unwrap();
        let provider = MockProvider::start(vec![Step::Text("seen".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        let command = format!("{} find-generic-password -s example -w", security.display());
        let result = kernel.run_shell(&command).expect("run_shell");
        let shown = shell_output_text(&result);
        assert!(
            shown.starts_with("Output hidden: this command read a stored password."),
            "{result}"
        );
        assert!(!result.contains("pw-4711-SECRET"), "{result}");
        kernel.run_input("what did it say").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let body = provider.bodies()[0].to_string();
        assert!(
            body.contains("Output hidden: this command read a stored password."),
            "{body}"
        );
        assert!(!body.contains("pw-4711-SECRET"), "{body}");
        assert!(
            !format!("{:?}", inbox.seen).contains("pw-4711-SECRET"),
            "{:#?}",
            inbox.seen
        );
    });
}
