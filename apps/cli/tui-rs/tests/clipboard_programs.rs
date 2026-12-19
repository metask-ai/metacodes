#![cfg(target_os = "linux")]

use std::num::NonZeroUsize;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use metacodes_tui::term::clipboard;
use metacodes_tui::term::clipboard::CopyNotice;
use metacodes_tui::term::env::TerminalEnv;

fn fake(bin: &Path, name: &str, log: &Path, exit: i32) {
    let path = bin.join(name);
    std::fs::write(
        &path,
        format!(
            "#!/bin/sh\n{{ printf '{name}'; for a in \"$@\"; do printf ' %s' \"$a\"; done; printf ':'; /bin/cat; printf '\\n'; }} >> '{}'\nexit {exit}\n",
            log.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn env_with(pairs: &[(&str, &str)]) -> TerminalEnv {
    TerminalEnv::from_lookup(|name| {
        pairs
            .iter()
            .find(|(k, _)| *k == name)
            .map(|(_, v)| v.to_string())
    })
}

fn copied(env: &TerminalEnv, log: &Path) -> (Vec<u8>, Option<CopyNotice>, String) {
    let _ = std::fs::remove_file(log);
    let mut out = Vec::new();
    let notice = clipboard::copy("hi", env, &mut out);
    (
        out,
        notice,
        std::fs::read_to_string(log).unwrap_or_default(),
    )
}

#[test]
fn a_linux_copy_sends_osc52_then_tries_wl_copy_xclip_and_xsel_in_turn() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let log = dir.path().join("log");
    let path = std::env::var_os("PATH").unwrap_or_default();
    let mut dirs = vec![bin.clone()];
    dirs.extend(std::env::split_paths(&path));
    unsafe {
        std::env::set_var("PATH", std::env::join_paths(dirs).unwrap());
    }
    let two = NonZeroUsize::new(2).unwrap();
    let both = env_with(&[("WAYLAND_DISPLAY", "wayland-0"), ("DISPLAY", ":0")]);

    fake(&bin, "wl-copy", &log, 1);
    fake(&bin, "xclip", &log, 1);
    fake(&bin, "xsel", &log, 0);
    let (out, notice, calls) = copied(&both, &log);
    assert_eq!(out, clipboard::osc52("hi").as_bytes());
    assert_eq!(
        calls,
        "wl-copy:hi\nxclip -selection clipboard:hi\nxsel --clipboard --input:hi\n"
    );
    assert_eq!(notice, Some(CopyNotice::SystemClipboard { chars: two }));

    fake(&bin, "wl-copy", &log, 0);
    let (out, notice, calls) = copied(&both, &log);
    assert_eq!(out, clipboard::osc52("hi").as_bytes());
    assert_eq!(calls, "wl-copy:hi\n");
    assert_eq!(notice, Some(CopyNotice::SystemClipboard { chars: two }));

    fake(&bin, "xclip", &log, 0);
    let (_, notice, calls) = copied(&env_with(&[("DISPLAY", ":0")]), &log);
    assert_eq!(calls, "xclip -selection clipboard:hi\n");
    assert_eq!(notice, Some(CopyNotice::SystemClipboard { chars: two }));

    fake(&bin, "xclip", &log, 1);
    fake(&bin, "xsel", &log, 1);
    let (out, notice, calls) = copied(&env_with(&[("DISPLAY", ":0")]), &log);
    assert_eq!(out, clipboard::osc52("hi").as_bytes());
    assert_eq!(
        calls,
        "xclip -selection clipboard:hi\nxsel --clipboard --input:hi\n"
    );
    assert_eq!(notice, Some(CopyNotice::TerminalClipboard { chars: two }));

    let (out, notice, calls) = copied(&env_with(&[]), &log);
    assert_eq!(out, clipboard::osc52("hi").as_bytes());
    assert_eq!(calls, "");
    assert_eq!(notice, Some(CopyNotice::TerminalClipboard { chars: two }));

    let (_, notice, calls) = copied(
        &env_with(&[("DISPLAY", ":0"), ("SSH_TTY", "/dev/pts/3")]),
        &log,
    );
    assert_eq!(calls, "");
    assert_eq!(notice, Some(CopyNotice::TerminalClipboard { chars: two }));
}
