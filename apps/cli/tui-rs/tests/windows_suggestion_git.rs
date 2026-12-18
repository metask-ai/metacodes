#![cfg(windows)]

mod common;

use std::path::Path;
use std::time::Duration;
use std::time::Instant;

use common::*;

const FIRST_FRAME: Duration = Duration::from_secs(12);
const GIT_STARTS: Duration = Duration::from_secs(20);
const STOPPED_BY: Duration = Duration::from_secs(10);
const CTRL_C: [&str; 2] = ["67;46;3;1;8;1", "67;46;3;0;8;1"];

const FAKE_GIT: &str = r#"fn main() {
    if std::env::args().nth(1).as_deref() == Some("--child") {
        std::thread::sleep(std::time::Duration::from_secs(120));
        return;
    }
    let dir = std::path::PathBuf::from(std::env::var_os("FAKE_GIT_DIR").unwrap());
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--child")
        .spawn()
        .unwrap();
    let pids = format!("{} {}", std::process::id(), child.id());
    std::fs::write(dir.join("git.pid.part"), pids).unwrap();
    std::fs::rename(dir.join("git.pid.part"), dir.join("git.pid")).unwrap();
    std::thread::sleep(std::time::Duration::from_secs(120));
}
"#;

fn fake_git(dir: &Path) -> std::path::PathBuf {
    let bin = dir.join("fake-bin");
    std::fs::create_dir_all(&bin).unwrap();
    let source = dir.join("fake_git.rs");
    std::fs::write(&source, FAKE_GIT).unwrap();
    let rustc = std::env::var_os("RUSTC").unwrap_or_else(|| "rustc".into());
    let status = std::process::Command::new(rustc)
        .arg("--edition=2021")
        .arg("-o")
        .arg(bin.join("git.exe"))
        .arg(&source)
        .status()
        .expect("rustc");
    assert!(status.success(), "rustc {status}");
    bin
}

fn alive(pid: u32) -> bool {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::Foundation::STILL_ACTIVE;
    use windows_sys::Win32::System::Threading::GetExitCodeProcess;
    use windows_sys::Win32::System::Threading::OpenProcess;
    use windows_sys::Win32::System::Threading::PROCESS_QUERY_LIMITED_INFORMATION;
    unsafe {
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if handle.is_null() {
            return false;
        }
        let mut code = 0u32;
        let ok = GetExitCodeProcess(handle, &mut code);
        CloseHandle(handle);
        ok != 0 && code == STILL_ACTIVE as u32
    }
}

fn end(pid: u32) {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::System::Threading::OpenProcess;
    use windows_sys::Win32::System::Threading::PROCESS_TERMINATE;
    use windows_sys::Win32::System::Threading::TerminateProcess;
    unsafe {
        let handle = OpenProcess(PROCESS_TERMINATE, 0, pid);
        if !handle.is_null() {
            TerminateProcess(handle, 1);
            CloseHandle(handle);
        }
    }
}

fn launch_with_hung_git() -> (Session, Vec<u32>) {
    let (mut spec, dir) = Spawn::demo("await-input\nassistant hello\nend\n", 100, 30);
    let bin = fake_git(dir.path());
    let mut paths = vec![bin];
    paths.extend(std::env::split_paths(
        &std::env::var_os("PATH").unwrap_or_default(),
    ));
    let path = std::env::join_paths(paths).unwrap();
    spec.env
        .push(("PATH".into(), path.to_string_lossy().into_owned()));
    spec.env.push((
        "FAKE_GIT_DIR".into(),
        dir.path().to_string_lossy().into_owned(),
    ));
    let mut s = Session::start(spec, dir);
    assert!(
        s.try_wait_for(FIRST_FRAME, |s| s.draft_lines() == [""]),
        "no input box\n{}",
        s.dump()
    );
    let pid_file = s.dir.path().join("git.pid");
    assert!(
        s.try_wait_for(GIT_STARTS, |_| pid_file.is_file()),
        "the fake git never started\n{}",
        s.dump()
    );
    let pids: Vec<u32> = std::fs::read_to_string(&pid_file)
        .unwrap()
        .split_whitespace()
        .map(|p| p.parse().unwrap())
        .collect();
    assert_eq!(pids.len(), 2);
    assert!(pids.iter().all(|&pid| alive(pid)), "{pids:?}");
    (s, pids)
}

fn all_stopped(pids: &[u32]) -> bool {
    let until = Instant::now() + STOPPED_BY;
    while Instant::now() < until {
        if pids.iter().all(|&pid| !alive(pid)) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let left: Vec<u32> = pids.iter().copied().filter(|&pid| alive(pid)).collect();
    left.iter().for_each(|&pid| end(pid));
    left.is_empty()
}

fn ctrl_c(s: &mut Session) {
    let bytes: Vec<u8> = CTRL_C
        .iter()
        .flat_map(|record| format!("\x1b[{record}_").into_bytes())
        .collect();
    s.send(&bytes);
    s.settle(Duration::from_millis(300));
}

#[test]
fn a_hung_startup_git_and_its_child_are_stopped_when_the_tui_exits() {
    let (mut s, pids) = launch_with_hung_git();
    ctrl_c(&mut s);
    ctrl_c(&mut s);
    s.wait_exit();
    assert!(
        all_stopped(&pids),
        "the TUI exited and left its git running: {pids:?}"
    );
}

#[test]
fn a_hung_startup_git_and_its_child_are_stopped_when_the_tui_is_killed() {
    let (s, pids) = launch_with_hung_git();
    drop(s);
    assert!(
        all_stopped(&pids),
        "the TUI was killed and left its git running: {pids:?}"
    );
}
