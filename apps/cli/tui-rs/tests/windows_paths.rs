use std::ffi::OsString;
use std::path::Path;
use std::path::PathBuf;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use crossterm::event::MouseButton;
use crossterm::event::MouseEvent;
use crossterm::event::MouseEventKind;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::UiState;
use metacodes_tui::app::terminal::Selection;
use metacodes_tui::app::terminal::SelectionState;
use metacodes_tui::app::terminal::web_url;
use metacodes_tui::kernel::HomeInputs;
use metacodes_tui::kernel::home_from;
use metacodes_tui::kernel::home_from_in;
use metacodes_tui::kernel::without_verbatim;
use metacodes_tui::path_style::PathStyle;
use metacodes_tui::term::env::TerminalEnv;
use metacodes_tui::term::input::AnswerFilter;
use metacodes_tui::transcript::CellKind;

fn some(s: &str) -> Option<OsString> {
    Some(s.into())
}

#[test]
fn home_prefers_home_then_the_windows_profile() {
    assert_eq!(
        home_from_in(
            HomeInputs {
                home: some("/h"),
                profile: some(r"C:\Users\p"),
                drive_path: None,
            },
            false,
        ),
        Some(PathBuf::from("/h"))
    );
    assert_eq!(
        home_from(some(""), some(r"C:\Users\p")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
    assert_eq!(
        home_from(None, some(r"C:\Users\p")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
    assert_eq!(home_from(None, some("")), None);
    assert_eq!(home_from(None, None), None);
}

#[test]
fn a_verbatim_home_or_codex_home_loses_its_prefix_at_the_source() {
    use metacodes_tui::app::skills::codex_home;
    use metacodes_tui::kernel::env_path;
    assert_eq!(
        home_from(some(r"\\?\C:\Users\p"), some(r"C:\Users\q")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
    assert_eq!(
        home_from(some(""), some(r"\\?\UNC\server\home\p")),
        Some(PathBuf::from(r"\\server\home\p"))
    );
    assert_eq!(env_path(some("")), None);
    assert_eq!(env_path(None), None);
    assert_eq!(
        codex_home(some(r"\\?\D:\codex"), std::path::Path::new("/h")),
        PathBuf::from(r"D:\codex")
    );
    assert_eq!(
        codex_home(some(""), std::path::Path::new("/h")),
        PathBuf::from("/h/.codex")
    );
}

#[test]
fn verbatim_drive_and_share_paths_lose_their_prefix() {
    assert_eq!(
        without_verbatim(PathBuf::from(r"\\?\C:\work\repo")),
        PathBuf::from(r"C:\work\repo")
    );
    assert_eq!(
        without_verbatim(PathBuf::from(r"\\?\UNC\server\share\repo")),
        PathBuf::from(r"\\server\share\repo")
    );
}

#[test]
fn a_verbatim_install_path_loses_only_its_prefix() {
    for (verbatim, plain) in [
        (
            r"\\?\C:\Users\someone\AppData\Local\Programs\metacodes\state",
            r"C:\Users\someone\AppData\Local\Programs\metacodes\state",
        ),
        (r"\\?\c:\work", r"c:\work"),
        (r"\\?\D:\", r"D:\"),
        (r"\\?\UNC\server\share", r"\\server\share"),
    ] {
        assert_eq!(
            without_verbatim(PathBuf::from(verbatim)),
            PathBuf::from(plain)
        );
    }
}

#[test]
fn a_verbatim_path_whose_first_folder_starts_with_a_non_ascii_character_loses_its_prefix() {
    for (verbatim, plain) in [
        (r"\\?\D:\工作\repo", r"D:\工作\repo"),
        (r"\\?\E:\é\x", r"E:\é\x"),
        (r"\\?\D:\😀\x", r"D:\😀\x"),
        (
            r"\\?\D:\软件\metacodes\bin\metacodes-tui.exe",
            r"D:\软件\metacodes\bin\metacodes-tui.exe",
        ),
        (r"\\?\UNC\服务器\共享\repo", r"\\服务器\共享\repo"),
    ] {
        assert_eq!(
            without_verbatim(PathBuf::from(verbatim)),
            PathBuf::from(plain)
        );
    }
    for path in [
        r"\\?\工作\repo",
        r"\\?\é",
        r"\\?\😀",
        r"\\?\UN",
        r"\\?\UNé\x",
    ] {
        assert_eq!(without_verbatim(PathBuf::from(path)), PathBuf::from(path));
    }
}

#[test]
fn a_verbatim_sessions_root_with_non_ascii_names_is_judged_without_a_panic() {
    use metacodes_tui::kernel::SessionsRootError;
    use metacodes_tui::kernel::resolve_sessions_root;
    let resolve = |path: &str| resolve_sessions_root(Some(Path::new(path)), None, None);
    for plain in [
        r"\\?\D:\工作\repo",
        r"\\?\E:\é\x",
        r"\\?\D:\😀\x",
        r"\\?\C:\aé工.txt\x",
        r"\\?\C:\COé1\x",
        r"\\?\C:\LPTé\x",
        r"\\?\C:\COMé.txt\x",
    ] {
        let expected = if cfg!(windows) {
            Ok(Some(without_verbatim(PathBuf::from(plain))))
        } else {
            Err(SessionsRootError::NotAbsolute)
        };
        assert_eq!(resolve(plain), expected, "{plain}");
    }
    for unsupported in [
        r"\\?\工作\repo",
        r"\\?\é1\x",
        r"\\?\😀\x",
        r"\\?\C:\COM¹\x",
        r"\\?\C:\lpt².txt\x",
    ] {
        assert_eq!(
            resolve(unsupported),
            Err(SessionsRootError::VerbatimUnsupported),
            "{unsupported}"
        );
    }
}

#[test]
fn add_dir_resolves_folders_with_non_ascii_names() {
    use metacodes_tui::commands::add_dir;
    use metacodes_tui::kernel::real_path;
    let work = tempfile::tempdir().unwrap();
    for name in ["工作", "é", "😀"] {
        std::fs::create_dir(work.path().join(name)).unwrap();
        let cwd = work.path().display().to_string();
        let resolved = real_path(&work.path().join(name)).unwrap();
        assert_eq!(add_dir::resolve(&cwd, name), resolved.display().to_string());
        assert_eq!(
            add_dir::resolve(&cwd, &work.path().join(name).display().to_string()),
            resolved.display().to_string()
        );
        let missing = work.path().join(name).join("缺失");
        assert_eq!(
            add_dir::resolve(&cwd, &missing.display().to_string()),
            missing.display().to_string()
        );
    }
}

#[test]
fn other_paths_stay_as_they_are() {
    for path in [
        "/Users/someone/work",
        r"C:\work",
        r"\\server\share",
        r"\\?\Volume{1234}\work",
        r"\\.\C:\work",
        r"\\?\GLOBALROOT\Device\HarddiskVolume1",
        r"C:\\?\work",
        "",
    ] {
        assert_eq!(without_verbatim(PathBuf::from(path)), PathBuf::from(path));
    }
}

#[test]
fn only_plain_web_addresses_are_handed_to_the_browser() {
    assert!(web_url("https://example.com/login?a=1&b=2"));
    assert!(web_url("HTTP://example.com"));
    assert!(!web_url(r"C:\Windows\System32\calc.exe"));
    assert!(!web_url("file:///C:/Windows/System32/calc.exe"));
    assert!(!web_url("https://example.com/a b"));
    assert!(!web_url("https://example.com/\"x"));
    assert!(!web_url("https://example.com/\nx"));
    assert!(!web_url("javascript:alert(1)"));
}

#[test]
fn the_rescue_sequence_still_ends_every_mode_it_started() {
    let all = metacodes_tui::term::undo::sequence(true, true);
    for part in [
        metacodes_tui::term::undo::SYNC_END,
        metacodes_tui::term::undo::PASTE_OFF,
        metacodes_tui::term::MOUSE_DISABLE,
        metacodes_tui::term::undo::KITTY_POP,
        metacodes_tui::term::undo::MODIFY_OTHER_KEYS_OFF,
        metacodes_tui::term::AUTOWRAP_ON,
        metacodes_tui::term::undo::LEAVE_ALT,
        metacodes_tui::term::undo::SHOW_CURSOR,
    ] {
        assert!(all.contains(part), "{part:?} missing");
    }
    let plain = metacodes_tui::term::undo::sequence(false, false);
    assert!(!plain.contains(metacodes_tui::term::MOUSE_DISABLE));
    assert!(!plain.contains(metacodes_tui::term::undo::KITTY_POP));
    assert!(!plain.contains(metacodes_tui::term::undo::MODIFY_OTHER_KEYS_OFF));
}

#[test]
fn ctrl_backspace_is_kept_where_there_is_no_termios_and_dropped_to_backspace_where_erase_is_unknown()
 {
    use crossterm::event::KeyCode;
    use crossterm::event::KeyEvent;
    use crossterm::event::KeyModifiers;
    use metacodes_tui::term::input::Erase;
    use metacodes_tui::term::input::erase_key;
    let ctrl = KeyEvent::new(KeyCode::Backspace, KeyModifiers::CONTROL);
    assert_eq!(erase_key(ctrl, Erase::NoTermios), ctrl);
    assert_eq!(
        erase_key(ctrl, Erase::Unknown),
        KeyEvent::new(KeyCode::Backspace, KeyModifiers::NONE)
    );
    let here = metacodes_tui::term::erase();
    if cfg!(windows) {
        assert_eq!(here, Erase::NoTermios);
        assert_eq!(erase_key(ctrl, here), ctrl);
    } else {
        assert_ne!(here, Erase::NoTermios);
    }
}

#[cfg(windows)]
mod common;

#[cfg(windows)]
mod windows {
    use metacodes_tui::kernel::HomeInputs;
    use std::path::Path;
    use std::path::PathBuf;

    use metacodes_tui::commands::add_dir;
    use metacodes_tui::kernel::real_path;
    use metacodes_tui::kernel::resolve_state_root;

    fn verbatim(path: &Path) -> PathBuf {
        PathBuf::from(format!(r"\\?\{}", path.display()))
    }

    fn plain(path: &Path) -> bool {
        !path.to_string_lossy().starts_with(r"\\?\")
    }

    static CONSOLE: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[derive(Clone, Copy)]
    struct Key {
        vk: u16,
        scan: u16,
        ch: u16,
        state: u32,
    }

    const fn typed_key(vk: u8, scan: u16, ch: u8) -> Key {
        Key {
            vk: vk as u16,
            scan,
            ch: ch as u16,
            state: 0,
        }
    }

    const fn arrow(vk: u16, scan: u16) -> Key {
        Key {
            vk,
            scan,
            ch: 0,
            state: windows_sys::Win32::System::Console::ENHANCED_KEY,
        }
    }

    const Y: Key = typed_key(b'Y', 0x15, b'y');
    const N: Key = typed_key(b'N', 0x31, b'n');
    const D: Key = typed_key(b'D', 0x20, b'd');
    const ONE: Key = typed_key(b'1', 0x02, b'1');
    const TWO: Key = typed_key(b'2', 0x03, b'2');
    const ENTER: Key = typed_key(0x0d, 0x1c, b'\r');
    const UP: Key = arrow(0x26, 0x48);
    const DOWN: Key = arrow(0x28, 0x50);
    const CTRL_C: Key = Key {
        vk: b'C' as u16,
        scan: 0x2e,
        ch: 0x03,
        state: windows_sys::Win32::System::Console::LEFT_CTRL_PRESSED,
    };

    fn key_record(key: Key, down: bool) -> windows_sys::Win32::System::Console::INPUT_RECORD {
        use windows_sys::Win32::System::Console::INPUT_RECORD;
        use windows_sys::Win32::System::Console::INPUT_RECORD_0;
        use windows_sys::Win32::System::Console::KEY_EVENT;
        use windows_sys::Win32::System::Console::KEY_EVENT_RECORD;
        use windows_sys::Win32::System::Console::KEY_EVENT_RECORD_0;
        INPUT_RECORD {
            EventType: KEY_EVENT as u16,
            Event: INPUT_RECORD_0 {
                KeyEvent: KEY_EVENT_RECORD {
                    bKeyDown: i32::from(down),
                    wRepeatCount: 1,
                    wVirtualKeyCode: key.vk,
                    wVirtualScanCode: key.scan,
                    uChar: KEY_EVENT_RECORD_0 {
                        UnicodeChar: key.ch,
                    },
                    dwControlKeyState: key.state,
                },
            },
        }
    }

    fn console_round_trip(keys: &[Key]) -> Vec<crossterm::event::KeyEvent> {
        use windows_sys::Win32::Foundation::CloseHandle;
        use windows_sys::Win32::Foundation::GENERIC_READ;
        use windows_sys::Win32::Foundation::GENERIC_WRITE;
        use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
        use windows_sys::Win32::Storage::FileSystem::CreateFileW;
        use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ;
        use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_WRITE;
        use windows_sys::Win32::Storage::FileSystem::OPEN_EXISTING;
        use windows_sys::Win32::System::Console::AllocConsole;
        use windows_sys::Win32::System::Console::FlushConsoleInputBuffer;
        use windows_sys::Win32::System::Console::WriteConsoleInputW;

        unsafe { AllocConsole() };
        let name: Vec<u16> = "CONIN$\0".encode_utf16().collect();
        let input = unsafe {
            CreateFileW(
                name.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                std::ptr::null(),
                OPEN_EXISTING,
                0,
                std::ptr::null_mut(),
            )
        };
        assert_ne!(input, INVALID_HANDLE_VALUE, "the test has no console input");
        crossterm::terminal::enable_raw_mode().expect("raw mode");
        assert_ne!(unsafe { FlushConsoleInputBuffer(input) }, 0);
        let records: Vec<_> = keys
            .iter()
            .flat_map(|key| [key_record(*key, true), key_record(*key, false)])
            .collect();
        let mut written = 0u32;
        assert_ne!(
            unsafe {
                WriteConsoleInputW(input, records.as_ptr(), records.len() as u32, &mut written)
            },
            0
        );
        assert_eq!(written as usize, records.len());
        let mut events = Vec::new();
        while events.len() < records.len() {
            assert!(
                crossterm::event::poll(std::time::Duration::from_secs(10)).expect("poll"),
                "only {} of {} key records came back from the console",
                events.len(),
                records.len()
            );
            if let crossterm::event::Event::Key(key) = crossterm::event::read().expect("read") {
                events.push(key);
            }
        }
        crossterm::terminal::disable_raw_mode().expect("cooked mode");
        unsafe { CloseHandle(input) };
        events
    }

    #[test]
    fn win32_console_key_records_drive_permission_and_ask_dialogs() {
        use metacodes_tui::app::Event;
        use metacodes_tui::app::dialog::Dialog;
        use metacodes_tui::kernel::UiResponse;
        use metacodes_tui::kernel::event::PermissionChoice;

        let _console = CONSOLE.lock().unwrap_or_else(|e| e.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let open = |script: &str| {
            let mut d = super::common::Driver::new(script, 80, 24, dir.path());
            d.advance(2);
            d
        };
        let press = |d: &mut super::common::Driver, keys: &[Key]| {
            for key in console_round_trip(keys) {
                d.event(Event::Key(key));
            }
        };

        let permission = "user q\npermission Bash {\"command\":\"ls\"}\nend\n";
        let cases: [(&[Key], PermissionChoice); 6] = [
            (&[Y], PermissionChoice::AllowOnce),
            (&[N], PermissionChoice::DenyOnce),
            (&[D], PermissionChoice::DenySession),
            (&[DOWN, ENTER], PermissionChoice::DenyOnce),
            (&[DOWN, DOWN, UP, ENTER], PermissionChoice::DenyOnce),
            (&[UP, ENTER], PermissionChoice::DenySession),
        ];
        for (keys, choice) in cases {
            let mut d = open(permission);
            assert!(matches!(d.state.dialog, Some(Dialog::Permission(_))));
            press(&mut d, keys);
            assert!(d.state.dialog.is_none());
            assert!(
                matches!(
                    d.kernel.answers.as_slice(),
                    [UiResponse::Permission { choice: c, .. }] if *c == choice
                ),
                "{choice:?}: {:?}",
                d.kernel.answers
            );
        }
        let mut d = open(permission);
        press(&mut d, &[CTRL_C]);
        assert!(d.state.dialog.is_none());
        assert!(
            matches!(
                d.kernel.answers.as_slice(),
                [UiResponse::Permission {
                    choice: PermissionChoice::DenyOnce,
                    ..
                }]
            ),
            "{:?}",
            d.kernel.answers
        );
        assert!(!d.state.is_generating());

        let ask = r#"user q
ask [{"question":"Pick a layout","header":"Layout","multi":false,"options":[{"label":"Grid","description":"","preview":""},{"label":"List","description":"","preview":""}]}]
end
"#;
        let cases: [(&[Key], &str); 4] = [
            (&[TWO], "List"),
            (&[ONE], "Grid"),
            (&[DOWN, ENTER], "List"),
            (&[DOWN, UP, ENTER], "Grid"),
        ];
        for (keys, label) in cases {
            let mut d = open(ask);
            assert!(matches!(d.state.dialog, Some(Dialog::Ask(_))));
            press(&mut d, keys);
            assert!(d.state.dialog.is_none());
            assert_eq!(
                d.kernel.answers,
                vec![UiResponse::Answers(vec![vec![label.to_string()]])]
            );
        }
        let mut d = open(ask);
        press(&mut d, &[CTRL_C]);
        assert!(d.state.dialog.is_none());
        assert_eq!(d.kernel.answers, vec![UiResponse::Unavailable]);
        assert!(!d.state.is_generating());
    }

    fn ctrl_j_record(down: bool) -> windows_sys::Win32::System::Console::INPUT_RECORD {
        use windows_sys::Win32::System::Console::INPUT_RECORD;
        use windows_sys::Win32::System::Console::INPUT_RECORD_0;
        use windows_sys::Win32::System::Console::KEY_EVENT;
        use windows_sys::Win32::System::Console::KEY_EVENT_RECORD;
        use windows_sys::Win32::System::Console::KEY_EVENT_RECORD_0;
        use windows_sys::Win32::System::Console::LEFT_CTRL_PRESSED;
        INPUT_RECORD {
            EventType: KEY_EVENT as u16,
            Event: INPUT_RECORD_0 {
                KeyEvent: KEY_EVENT_RECORD {
                    bKeyDown: i32::from(down),
                    wRepeatCount: 1,
                    wVirtualKeyCode: u16::from(b'J'),
                    wVirtualScanCode: 0x24,
                    uChar: KEY_EVENT_RECORD_0 { UnicodeChar: 0x0a },
                    dwControlKeyState: LEFT_CTRL_PRESSED,
                },
            },
        }
    }

    #[test]
    fn a_ctrl_j_key_record_reads_as_ctrl_j_and_starts_a_new_line() {
        use crossterm::event::KeyCode;
        use crossterm::event::KeyEventKind;
        use crossterm::event::KeyModifiers;
        use metacodes_tui::app::Effect;
        use metacodes_tui::app::Event;
        use metacodes_tui::app::UiState;
        use windows_sys::Win32::Foundation::CloseHandle;
        use windows_sys::Win32::Foundation::GENERIC_READ;
        use windows_sys::Win32::Foundation::GENERIC_WRITE;
        use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
        use windows_sys::Win32::Storage::FileSystem::CreateFileW;
        use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ;
        use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_WRITE;
        use windows_sys::Win32::Storage::FileSystem::OPEN_EXISTING;
        use windows_sys::Win32::System::Console::AllocConsole;
        use windows_sys::Win32::System::Console::FlushConsoleInputBuffer;
        use windows_sys::Win32::System::Console::WriteConsoleInputW;

        let _console = CONSOLE.lock().unwrap_or_else(|e| e.into_inner());
        unsafe { AllocConsole() };
        let name: Vec<u16> = "CONIN$\0".encode_utf16().collect();
        let input = unsafe {
            CreateFileW(
                name.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                std::ptr::null(),
                OPEN_EXISTING,
                0,
                std::ptr::null_mut(),
            )
        };
        assert_ne!(input, INVALID_HANDLE_VALUE, "the test has no console input");
        assert_ne!(unsafe { FlushConsoleInputBuffer(input) }, 0);
        let records = [ctrl_j_record(true), ctrl_j_record(false)];
        let mut written = 0u32;
        assert_ne!(
            unsafe { WriteConsoleInputW(input, records.as_ptr(), 2, &mut written) },
            0
        );
        assert_eq!(written, 2);
        let key = loop {
            assert!(
                crossterm::event::poll(std::time::Duration::from_secs(10)).expect("poll"),
                "the key record never came back from the console"
            );
            if let crossterm::event::Event::Key(key) = crossterm::event::read().expect("read") {
                break key;
            }
        };
        unsafe { CloseHandle(input) };
        assert_eq!(
            (key.code, key.modifiers, key.kind),
            (
                KeyCode::Char('j'),
                KeyModifiers::CONTROL,
                KeyEventKind::Press
            )
        );

        let mut state = UiState::new(metacodes_tui::kernel::SessionInfo::default(), 80, 24);
        let now = state.clock;
        metacodes_tui::app::dispatch(&mut state, Event::Paste("a".into()), now);
        let effects = metacodes_tui::app::dispatch(&mut state, Event::Key(key), now);
        assert_eq!(state.composer.text(), "a\n");
        assert!(
            !effects.iter().any(|e| matches!(e, Effect::RunInput(_))),
            "{effects:?}"
        );
        assert!(!state.is_generating());
    }

    #[test]
    fn a_relative_install_state_root_joins_onto_a_plain_path_from_a_verbatim_exe() {
        let prefix = tempfile::tempdir().unwrap();
        let prefix = real_path(prefix.path()).unwrap();
        let manifest = prefix.join(r"etc\metacodes\install.json");
        std::fs::create_dir_all(manifest.parent().unwrap()).unwrap();
        std::fs::write(
            &manifest,
            r#"{"schema_version":"metacodes-install-v1","state_root":"state"}"#,
        )
        .unwrap();
        let exe = verbatim(&prefix.join(r"bin\metacodes-tui.exe"));
        let root = resolve_state_root(None, None, Some(&exe), HomeInputs::default()).unwrap();
        assert_eq!(root, prefix.join("state"));
        assert!(plain(&root), "{}", root.display());
    }

    #[test]
    fn a_verbatim_state_dir_home_or_install_root_reaches_the_kernel_plain() {
        let some = |s: &str| Some(std::ffi::OsString::from(s));
        assert_eq!(
            resolve_state_root(
                Some(Path::new(r"\\?\C:\state\")),
                None,
                None,
                HomeInputs::default()
            ),
            Ok(PathBuf::from(r"C:\state"))
        );
        assert_eq!(
            resolve_state_root(
                None,
                some(r"\\?\D:\shared\.metacodes"),
                None,
                HomeInputs::default()
            ),
            Ok(PathBuf::from(r"D:\shared\.metacodes"))
        );
        assert_eq!(
            resolve_state_root(
                None,
                None,
                None,
                HomeInputs {
                    home: some(r"\\?\C:\Users\someone"),
                    ..Default::default()
                }
            ),
            Ok(PathBuf::from(r"C:\Users\someone\.metacodes"))
        );
        let prefix = tempfile::tempdir().unwrap();
        let prefix = real_path(prefix.path()).unwrap();
        let manifest = prefix.join(r"etc\metacodes\install.json");
        std::fs::create_dir_all(manifest.parent().unwrap()).unwrap();
        std::fs::write(
            &manifest,
            r#"{"schema_version":"metacodes-install-v1","state_root":"\\\\?\\C:\\shared\\state"}"#,
        )
        .unwrap();
        let exe = prefix.join(r"bin\metacodes-tui.exe");
        assert_eq!(
            resolve_state_root(None, None, Some(&exe), HomeInputs::default()),
            Ok(PathBuf::from(r"C:\shared\state"))
        );
    }

    #[test]
    fn a_verbatim_home_and_state_root_reach_the_skill_catalog_plain() {
        let base = tempfile::tempdir().unwrap();
        let base = real_path(base.path()).unwrap();
        let (work, home, state) = (base.join("work"), base.join("home"), base.join("state"));
        for dir in [
            work.join(r".metacodes\skills"),
            home.join(r".claude\skills"),
            state.join("skills"),
        ] {
            std::fs::create_dir_all(dir).unwrap();
        }
        let request = metacodes_tui::app::skills::catalog_request(
            &verbatim(&work).display().to_string(),
            Some(&verbatim(&home)),
            Some(&verbatim(&state)),
        )
        .unwrap();
        let v: serde_json::Value = serde_json::from_str(&request).unwrap();
        assert_eq!(v["workspace_root"], work.display().to_string());
        assert_eq!(v["workspace_home"], home.display().to_string());
        let roots: Vec<&str> = v["sources"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| s["root"].as_str().unwrap())
            .collect();
        let want = [
            work.join(".metacodes").join("skills"),
            state.join("skills"),
            home.join(".claude").join("skills"),
        ];
        assert_eq!(roots.len(), want.len(), "{request}");
        for (root, want) in roots.iter().zip(want) {
            assert_eq!(*root, want.display().to_string());
            assert!(!root.starts_with(r"\\?\"), "{root}");
        }
    }

    #[test]
    fn a_drive_root_folder_whose_name_starts_with_a_non_ascii_character_resolves_to_a_plain_path() {
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let drive = std::env::var("SystemDrive").unwrap_or_else(|_| "C:".to_string());
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let root = PathBuf::from(format!("{drive}\\工作-{}-{stamp}", std::process::id()));
        if let Err(err) = std::fs::create_dir(&root) {
            assert!(
                std::env::var_os("GITHUB_ACTIONS").is_none(),
                "cannot create {} on the CI runner: {err}",
                root.display()
            );
            eprintln!("skipped: cannot create {}: {err}", root.display());
            return;
        }
        let _cleanup = Cleanup(root.clone());
        let bin = root.join("软件").join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let exe = bin.join("metacodes-tui.exe");
        std::fs::write(&exe, b"").unwrap();
        for path in [&root, &bin, &exe] {
            let resolved = real_path(path).unwrap();
            assert!(plain(&resolved), "{}", resolved.display());
            assert!(
                resolved.ends_with(path.strip_prefix(&root).unwrap()),
                "{}",
                resolved.display()
            );
            assert!(
                resolved.display().to_string().contains("工作-"),
                "{}",
                resolved.display()
            );
        }
        eprintln!(
            "resolved a drive-root non-ASCII folder: {}",
            real_path(&root).unwrap().display()
        );
    }

    #[test]
    fn the_running_exe_resolves_to_a_plain_path() {
        let exe = real_path(&std::env::current_exe().unwrap()).unwrap();
        assert!(plain(&exe), "{}", exe.display());
    }

    #[test]
    fn add_dir_hands_the_kernel_a_plain_path() {
        let work = tempfile::tempdir().unwrap();
        std::fs::create_dir(work.path().join("extra")).unwrap();
        let cwd = work.path().display().to_string();
        let extra = real_path(&work.path().join("extra")).unwrap();
        assert!(plain(&extra), "{}", extra.display());
        assert_eq!(add_dir::resolve(&cwd, "extra"), extra.display().to_string());
        let absolute = verbatim(&extra);
        assert_eq!(
            add_dir::resolve(&cwd, &absolute.display().to_string()),
            extra.display().to_string()
        );
        let missing = verbatim(&extra.join("missing"));
        assert_eq!(
            add_dir::resolve(&cwd, &missing.display().to_string()),
            extra.join("missing").display().to_string()
        );
    }
}

fn console_env(pairs: &[(&str, &str)], windows: bool) -> TerminalEnv {
    let mut env = TerminalEnv::from_lookup(|name| {
        pairs
            .iter()
            .find(|(key, _)| *key == name)
            .map(|(_, value)| value.to_string())
    });
    env.windows = windows;
    env
}

fn mouse_event(kind: MouseEventKind, column: u16, row: u16) -> crossterm::event::Event {
    crossterm::event::Event::Mouse(MouseEvent {
        kind,
        column,
        row,
        modifiers: KeyModifiers::NONE,
    })
}

fn mouse(kind: MouseEventKind, column: u16, row: u16) -> Event {
    Event::Mouse(MouseEvent {
        kind,
        column,
        row,
        modifiers: KeyModifiers::NONE,
    })
}

fn long_conversation(mouse_on: bool) -> UiState {
    let mut state = UiState::new(metacodes_tui::kernel::SessionInfo::default(), 80, 24);
    for line in 0..200 {
        state
            .transcript
            .push(CellKind::CommandResult, &format!("line {line}"));
    }
    state.transcript.scroll_to_bottom();
    state.mouse = mouse_on;
    state
}

fn send(state: &mut UiState, event: Event) -> Vec<Effect> {
    let now = state.clock;
    metacodes_tui::app::dispatch(state, event, now)
}

#[test]
fn a_windows_console_reports_the_mouse_unless_it_is_switched_off() {
    assert!(console_env(&[], true).mouse_allowed());
    assert!(console_env(&[("WT_SESSION", "1")], true).mouse_allowed());
    assert!(!console_env(&[("METACODES_NO_MOUSE", "1")], true).mouse_allowed());
    assert!(console_env(&[("TERM", "xterm")], false).mouse_allowed());
}

#[test]
fn the_wheel_scrolls_the_conversation_back_and_forth_and_does_nothing_with_the_mouse_off() {
    let mut state = long_conversation(true);
    assert!(state.transcript.is_following());
    let up = send(&mut state, mouse(MouseEventKind::ScrollUp, 5, 5));
    assert_eq!(up, vec![Effect::Redraw]);
    assert!(!state.transcript.is_following());
    send(&mut state, mouse(MouseEventKind::ScrollUp, 5, 5));
    send(&mut state, mouse(MouseEventKind::ScrollDown, 5, 5));
    assert!(!state.transcript.is_following());
    send(&mut state, mouse(MouseEventKind::ScrollDown, 5, 5));
    assert!(state.transcript.is_following());

    let mut off = long_conversation(false);
    assert_eq!(
        send(&mut off, mouse(MouseEventKind::ScrollUp, 5, 5)),
        Vec::new()
    );
    assert!(off.transcript.is_following());
}

#[test]
fn a_left_drag_asks_for_the_selection_to_be_copied_when_the_button_is_released() {
    let mut state = long_conversation(true);
    send(
        &mut state,
        mouse(MouseEventKind::Down(MouseButton::Left), 2, 1),
    );
    send(
        &mut state,
        mouse(MouseEventKind::Drag(MouseButton::Left), 9, 2),
    );
    let released = send(
        &mut state,
        mouse(MouseEventKind::Up(MouseButton::Left), 10, 2),
    );
    assert_eq!(
        released,
        vec![
            Effect::CopySelection(Selection {
                anchor: (2, 1),
                focus: (10, 2)
            }),
            Effect::Redraw
        ]
    );
    assert_eq!(
        state.selection,
        Some(SelectionState::Kept(Selection {
            anchor: (2, 1),
            focus: (10, 2)
        }))
    );
}

#[test]
fn pointer_motion_without_a_button_never_reaches_the_app_and_the_rest_of_the_mouse_does() {
    use metacodes_tui::term::input::taken;
    let mut filter = AnswerFilter::default();
    assert_eq!(
        taken(&mut filter, mouse_event(MouseEventKind::Moved, 3, 4)),
        Vec::new()
    );
    for kind in [
        MouseEventKind::ScrollUp,
        MouseEventKind::ScrollDown,
        MouseEventKind::Down(MouseButton::Left),
        MouseEventKind::Drag(MouseButton::Left),
        MouseEventKind::Up(MouseButton::Left),
    ] {
        let event = mouse_event(kind, 3, 4);
        assert_eq!(taken(&mut filter, event.clone()), vec![event]);
    }
}

#[test]
fn a_right_click_on_a_local_windows_console_pastes_the_clipboard_as_one_paste() {
    assert!(console_env(&[], true).pastes_natively());
    assert!(!console_env(&[("SSH_TTY", "x")], true).pastes_natively());
    assert!(!console_env(&[], false).pastes_natively());

    let mut state = long_conversation(true);
    let right = || mouse(MouseEventKind::Down(MouseButton::Right), 5, 5);
    assert_eq!(send(&mut state, right()), Vec::new());
    state.right_click_pastes = true;
    assert_eq!(send(&mut state, right()), vec![Effect::PasteClipboard]);
    send(
        &mut state,
        mouse(MouseEventKind::Down(MouseButton::Left), 2, 1),
    );
    assert_eq!(send(&mut state, right()), Vec::new());
    send(
        &mut state,
        mouse(MouseEventKind::Up(MouseButton::Left), 2, 1),
    );

    let cells = state.transcript.cells().len();
    send(&mut state, Event::Paste("one\r\ntwo\r\n".into()));
    assert_eq!(state.composer.text(), "one\ntwo\n");
    assert_eq!(state.transcript.cells().len(), cells);
}

#[test]
fn ctrl_v_on_a_local_windows_console_pastes_the_clipboard_as_one_paste() {
    let key =
        |c, modifiers, kind| Event::Key(KeyEvent::new_with_kind(KeyCode::Char(c), modifiers, kind));
    let settle_burst = |state: &mut UiState| {
        state.clock += std::time::Duration::from_millis(200);
        assert!(!send(state, Event::Tick).contains(&Effect::PasteClipboard));
    };

    let mut remote_or_unix = long_conversation(false);
    remote_or_unix.right_click_pastes = false;
    remote_or_unix.local_windows_clipboard = false;
    assert!(
        !send(
            &mut remote_or_unix,
            key('v', KeyModifiers::CONTROL, KeyEventKind::Press)
        )
        .contains(&Effect::PasteClipboard)
    );
    settle_burst(&mut remote_or_unix);
    assert_eq!(remote_or_unix.composer.text(), "");

    let local = || {
        let mut state = long_conversation(false);
        state.mouse = false;
        state.right_click_pastes = false;
        state.local_windows_clipboard = true;
        state
    };

    let mut ctrl_lower = local();
    assert_eq!(
        send(
            &mut ctrl_lower,
            key('v', KeyModifiers::CONTROL, KeyEventKind::Press)
        ),
        vec![Effect::PasteClipboard]
    );
    assert_eq!(ctrl_lower.composer.text(), "");

    let mut ctrl_upper = local();
    assert_eq!(
        send(
            &mut ctrl_upper,
            key('V', KeyModifiers::CONTROL, KeyEventKind::Press)
        ),
        vec![Effect::PasteClipboard]
    );
    assert_eq!(ctrl_upper.composer.text(), "");

    let mut release = local();
    assert!(
        !send(
            &mut release,
            key('v', KeyModifiers::CONTROL, KeyEventKind::Release)
        )
        .contains(&Effect::PasteClipboard)
    );
    settle_burst(&mut release);
    assert_eq!(release.composer.text(), "");

    let mut ctrl_shift_upper = local();
    assert!(
        !send(
            &mut ctrl_shift_upper,
            key(
                'V',
                KeyModifiers::CONTROL | KeyModifiers::SHIFT,
                KeyEventKind::Press
            )
        )
        .contains(&Effect::PasteClipboard)
    );
    settle_burst(&mut ctrl_shift_upper);
    assert_eq!(ctrl_shift_upper.composer.text(), "");

    let mut ctrl_shift_lower = local();
    assert!(
        !send(
            &mut ctrl_shift_lower,
            key(
                'v',
                KeyModifiers::CONTROL | KeyModifiers::SHIFT,
                KeyEventKind::Press
            )
        )
        .contains(&Effect::PasteClipboard)
    );
    settle_burst(&mut ctrl_shift_lower);
    assert_eq!(ctrl_shift_lower.composer.text(), "");

    let mut ctrl_alt = local();
    assert!(
        !send(
            &mut ctrl_alt,
            key(
                'v',
                KeyModifiers::CONTROL | KeyModifiers::ALT,
                KeyEventKind::Press
            )
        )
        .contains(&Effect::PasteClipboard)
    );
    settle_burst(&mut ctrl_alt);
    #[cfg(windows)]
    assert_eq!(ctrl_alt.composer.text(), "v");
    #[cfg(not(windows))]
    assert_eq!(ctrl_alt.composer.text(), "");

    let mut pasted = local();
    let cells = pasted.transcript.cells().len();
    send(&mut pasted, Event::Paste("a\r\nb".into()));
    assert_eq!(pasted.composer.text(), "a\nb");
    assert_eq!(pasted.transcript.cells().len(), cells);
}

#[test]
fn clipboard_text_ends_at_its_terminator_and_keeps_every_character_before_it() {
    use metacodes_tui::term::clipboard::text_from_utf16;
    let wide = |text: &str| text.encode_utf16().collect::<Vec<u16>>();
    let mut held = wide("第一行\r\nline two 😀");
    held.extend([0, u16::from(b'x'), 0]);
    assert_eq!(text_from_utf16(&held), "第一行\r\nline two 😀");
    assert_eq!(text_from_utf16(&wide("no terminator")), "no terminator");
    assert_eq!(text_from_utf16(&[0]), "");
    assert_eq!(text_from_utf16(&[]), "");
    assert_eq!(text_from_utf16(&[0xd800, u16::from(b'a')]), "\u{fffd}a");
}

#[test]
fn a_windows_path_takes_both_slashes_and_a_posix_path_only_the_forward_one() {
    let windows = PathStyle::new(true);
    let posix = PathStyle::new(false);
    assert!(windows.is_separator('/'));
    assert!(windows.is_separator('\\'));
    assert!(posix.is_separator('/'));
    assert!(!posix.is_separator('\\'));
}

#[test]
fn trailing_separators_are_trimmed_but_a_drive_root_keeps_its_slash() {
    let windows = PathStyle::new(true);
    assert_eq!(windows.trim_trailing(r"C:\"), r"C:\");
    assert_eq!(windows.trim_trailing(r"C:\Users\me\"), r"C:\Users\me");
    assert_eq!(windows.trim_trailing(r"C:\Users\me\\/"), r"C:\Users\me");
    assert_eq!(windows.trim_trailing(r"\\server\share\"), r"\\server\share");
    assert_eq!(windows.trim_trailing("/"), "/");
    let posix = PathStyle::new(false);
    assert_eq!(posix.trim_trailing("/home/u/proj/"), "/home/u/proj");
    assert_eq!(posix.trim_trailing(r"/home/u/odd\"), r"/home/u/odd\");
    assert_eq!(posix.trim_trailing("/"), "/");
    assert_eq!(posix.trim_trailing(""), "/");
}

#[test]
fn only_a_drive_or_filesystem_root_counts_as_a_root() {
    assert!(PathStyle::new(true).is_root(r"C:\"));
    assert!(PathStyle::new(true).is_root("/"));
    assert!(!PathStyle::new(true).is_root("C:"));
    assert!(!PathStyle::new(true).is_root(r"C:\Users"));
    assert!(!PathStyle::new(false).is_root(r"C:\"));
    assert!(PathStyle::new(false).is_root("/"));
}

#[test]
fn the_last_component_is_split_on_each_platforms_separators() {
    assert_eq!(PathStyle::new(true).file_name(r"C:\Users\me\proj"), "proj");
    assert_eq!(PathStyle::new(true).file_name(r"C:\a\b.txt"), "b.txt");
    assert_eq!(PathStyle::new(false).file_name("/a/b.txt"), "b.txt");
    assert_eq!(PathStyle::new(false).file_name(r"/a/b\c.txt"), r"b\c.txt");
}

#[test]
fn the_title_names_the_directory_on_either_platform() {
    use metacodes_tui::term::title::dir_label_in;
    use metacodes_tui::term::title::dir_label_with_home_in;
    let windows = PathStyle::new(true);
    assert_eq!(dir_label_in(r"C:\Users\me\proj", windows), "proj");
    assert_eq!(dir_label_in(r"C:\Users\me\proj\", windows), "proj");
    assert_eq!(dir_label_in(r"C:\", windows), r"C:\");
    assert_eq!(dir_label_in("", windows), "metacodes");
    assert_eq!(
        dir_label_with_home_in(r"C:\Profiles\me", Some(r"C:\Profiles\me"), windows),
        "~"
    );
    assert_eq!(
        dir_label_with_home_in(r"c:\profiles\me\", Some(r"C:\Profiles\ME"), windows),
        "~"
    );
    assert_eq!(
        dir_label_with_home_in(r"C:/Profiles/me/", Some(r"c:\profiles\me\"), windows),
        "~"
    );
    assert_eq!(
        dir_label_with_home_in(r"C:\Profiles\me\proj", Some(r"C:\Profiles\me"), windows),
        "proj"
    );
    assert_eq!(
        dir_label_with_home_in(r"C:\Profiles\me2", Some(r"C:\Profiles\me"), windows),
        "me2"
    );
    assert_eq!(
        dir_label_with_home_in(r"C:\", Some(r"C:\Profiles\me"), windows),
        r"C:\"
    );
    let posix = PathStyle::new(false);
    assert_eq!(dir_label_in("/home/u/proj/", posix), "proj");
    assert_eq!(dir_label_in("/", posix), "/");
    assert_eq!(dir_label_in(r"/home/u/odd\dir", posix), r"odd\dir");
    assert_eq!(
        dir_label_with_home_in("/home/u", Some("/home/u"), posix),
        "~"
    );
    assert_eq!(
        dir_label_with_home_in("/home/u/", Some("/home/u"), posix),
        "~"
    );
    assert_eq!(
        dir_label_with_home_in("/home/u", Some("/home/u/"), posix),
        "~"
    );
    assert_eq!(
        dir_label_with_home_in("/home/U", Some("/home/u"), posix),
        "U"
    );
    assert_eq!(
        dir_label_with_home_in("/home/u/proj", Some("/home/u"), posix),
        "proj"
    );
    assert_eq!(dir_label_with_home_in("/", Some("/home/u"), posix), "/");
}

#[test]
fn a_tilde_prefix_expands_to_home_with_its_own_separator() {
    use metacodes_tui::commands::add_dir::expand_home;
    let home = Path::new("/h");
    assert_eq!(
        expand_home("~/proj", Some(home), PathStyle::new(false)),
        Path::new("/h").join("proj")
    );
    assert_eq!(
        expand_home(
            r"~\proj",
            Some(Path::new(r"C:\Users\p")),
            PathStyle::new(true)
        ),
        Path::new(r"C:\Users\p").join("proj")
    );
    assert_eq!(
        expand_home(r"~\proj", Some(home), PathStyle::new(false)),
        Path::new(r"~\proj")
    );
    assert_eq!(
        expand_home("~/proj", None, PathStyle::new(false)),
        Path::new("~/proj")
    );
    assert_eq!(
        expand_home("proj", Some(home), PathStyle::new(true)),
        Path::new("proj")
    );
}

#[cfg(windows)]
#[test]
fn a_typed_windows_directory_completes_its_children() {
    use metacodes_tui::composer::complete::at_candidates;
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("sub")).unwrap();
    std::fs::write(dir.path().join("sub").join("x.txt"), "").unwrap();
    let done = at_candidates(r"@sub\x", 6, dir.path(), 0);
    assert_eq!(done.candidates, vec!["x.txt".to_string()]);
}

fn windows_home(
    home: Option<&str>,
    profile: Option<&str>,
    drive_path: Option<&str>,
) -> Option<PathBuf> {
    home_from_in(
        HomeInputs {
            home: home.map(Into::into),
            profile: profile.map(Into::into),
            drive_path: drive_path.map(Into::into),
        },
        true,
    )
}

#[test]
fn a_windows_home_in_drive_or_unc_form_is_used_as_typed() {
    for home in [
        r"C:\Users\a",
        "c:/work/a",
        r"\\srv\share\a",
        "//srv/share/a",
    ] {
        assert_eq!(
            windows_home(Some(home), Some(r"D:\profile"), None),
            Some(PathBuf::from(home)),
            "HOME={home}"
        );
    }
}

#[test]
fn an_msys_home_is_translated_to_a_windows_path() {
    assert_eq!(
        windows_home(Some("/c/home/a"), None, None),
        Some(PathBuf::from(r"C:\home\a"))
    );
    assert_eq!(
        windows_home(Some("/C/home/a"), Some(r"D:\profile"), None),
        Some(PathBuf::from(r"C:\home\a"))
    );
    assert_eq!(
        windows_home(Some("/d"), None, None),
        Some(PathBuf::from(r"D:\"))
    );
    assert_eq!(
        windows_home(Some("/cygdrive/e/work"), None, None),
        Some(PathBuf::from(r"E:\work"))
    );
}

#[test]
fn an_unusable_home_with_userprofile_falls_back_to_userprofile() {
    for home in ["/home/a", "relative\\path", "/ab/c", ""] {
        assert_eq!(
            windows_home(Some(home), Some(r"C:\Users\p"), None),
            Some(PathBuf::from(r"C:\Users\p")),
            "HOME={home}"
        );
    }
    assert_eq!(
        windows_home(None, Some(r"C:\Users\p"), None),
        Some(PathBuf::from(r"C:\Users\p"))
    );
}

#[test]
fn without_userprofile_an_unusable_home_takes_homedrive_and_homepath() {
    assert_eq!(
        windows_home(Some("/home/a"), None, Some(r"C:\Users\p")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
    assert_eq!(
        windows_home(Some("relative\\path"), None, Some(r"D:\Users\q")),
        Some(PathBuf::from(r"D:\Users\q"))
    );
    assert_eq!(
        windows_home(Some(""), None, Some(r"C:\Users\p")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
    assert_eq!(
        windows_home(None, None, Some(r"C:\Users\p")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
}

#[test]
fn a_usable_home_wins_over_homedrive_and_homepath() {
    assert_eq!(
        windows_home(Some(r"C:\Users\a"), None, Some(r"D:\x")),
        Some(PathBuf::from(r"C:\Users\a"))
    );
}

#[test]
fn without_userprofile_or_a_usable_homedrive_homepath_the_home_is_refused() {
    assert_eq!(windows_home(Some("/home/a"), None, None), None);
    assert_eq!(windows_home(Some("relative\\path"), None, None), None);
    assert_eq!(windows_home(Some(""), None, None), None);
    assert_eq!(windows_home(None, None, None), None);
    assert_eq!(
        windows_home(Some("/home/a"), None, Some("C:Users\\p")),
        None
    );
}

#[test]
fn homedrive_and_homepath_join_only_when_both_are_set() {
    use metacodes_tui::kernel::home_drive_path;
    assert_eq!(
        home_drive_path(some("C:"), some(r"\Users\p")),
        some(r"C:\Users\p")
    );
    assert_eq!(home_drive_path(some("C:"), None), None);
    assert_eq!(home_drive_path(None, some(r"\Users\p")), None);
    assert_eq!(home_drive_path(some(""), some(r"\Users\p")), None);
}

#[test]
fn a_posix_home_is_never_translated_or_replaced() {
    assert_eq!(
        home_from_in(
            HomeInputs {
                home: some("/c/home/a"),
                profile: some(r"C:\Users\p"),
                drive_path: None,
            },
            false,
        ),
        Some(PathBuf::from("/c/home/a"))
    );
    assert_eq!(
        home_from_in(
            HomeInputs {
                home: some("/d"),
                ..Default::default()
            },
            false,
        ),
        Some(PathBuf::from("/d"))
    );
}

#[cfg(not(windows))]
#[test]
fn resolve_state_root_on_posix_uses_the_home_as_given() {
    use metacodes_tui::kernel::resolve_state_root;
    let root = resolve_state_root(
        None,
        None,
        None,
        HomeInputs {
            home: some("/home/a"),
            ..Default::default()
        },
    );
    assert_eq!(root, Ok(PathBuf::from("/home/a/.metacodes")));
}

#[cfg(windows)]
#[test]
fn resolve_state_root_on_windows_applies_the_same_home_rule() {
    use metacodes_tui::kernel::StateRootError;
    use metacodes_tui::kernel::resolve_state_root;
    let home = |home: &str, drive: Option<&str>| HomeInputs {
        home: some(home),
        profile: None,
        drive_path: drive.map(Into::into),
    };
    assert_eq!(
        resolve_state_root(None, None, None, home("/c/home/a", None)),
        Ok(PathBuf::from(r"C:\home\a\.metacodes"))
    );
    assert_eq!(
        resolve_state_root(None, None, None, home("/home/a", Some(r"C:\Users\p"))),
        Ok(PathBuf::from(r"C:\Users\p\.metacodes"))
    );
    assert_eq!(
        resolve_state_root(None, None, None, home("/home/a", None)),
        Err(StateRootError::NoStateRoot)
    );
}

#[test]
fn a_userprofile_that_is_not_a_windows_absolute_path_is_not_used() {
    assert_eq!(windows_home(Some("/home/a"), Some(r"Users\p"), None), None);
    assert_eq!(
        windows_home(Some("/home/a"), Some("relative"), Some(r"C:\Users\p")),
        Some(PathBuf::from(r"C:\Users\p"))
    );
    assert_eq!(windows_home(None, Some(r"\Users\p"), None), None);
    assert_eq!(
        windows_home(Some("/home/a"), Some(r"C:Users\p"), None),
        None
    );
}

#[test]
fn the_missing_state_root_message_says_what_applies_on_each_platform() {
    use metacodes_tui::kernel::StateRootError;
    assert_eq!(
        StateRootError::NoStateRoot.message_in(false),
        "metacodes-tui: --state-dir, METACODES_HOME or HOME is required"
    );
    assert_eq!(
        StateRootError::NoStateRoot.message_in(true),
        "metacodes-tui: --state-dir, METACODES_HOME, HOME or USERPROFILE is required; a HOME that is not a Windows absolute path (drive, UNC or MSYS form) is not used"
    );
}

#[cfg(unix)]
#[test]
fn a_file_name_with_a_backslash_is_never_offered_as_a_completion() {
    use metacodes_tui::composer::complete::at_candidates;
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join(r"sub\x.txt"), "").unwrap();
    let done = at_candidates(r"@sub\x", 6, dir.path(), 0);
    assert!(done.candidates.is_empty(), "{:?}", done.candidates);
}

#[test]
fn mcp_names_its_log_and_config_paths_with_the_platform_separator() {
    use metacodes_tui::app::reports::mcp_not_configured;
    use metacodes_tui::app::reports::mcp_report;
    let home = tempfile::tempdir().unwrap();
    let logs = home.path().join("logs").join("mcp");
    std::fs::create_dir_all(&logs).unwrap();
    std::fs::write(logs.join("files.log"), "started\n").unwrap();
    let root = home.path().display().to_string();
    let config_json = home.path().join("config.json").display().to_string();
    let log = logs.join("files.log").display().to_string();
    let configuration = r#"{"servers":[{"name":"files","origin":"config","origin_label":"metacodes config","origin_path":"/st/config.json"}],"pending":[{"name":"proj","origin_path":"/p/.mcp.json","reason":"needs_approval"}],"disabled":[],"problems":[]}"#;
    let describe = r#"{"configured":{"state":"ready","servers":[{"name":"files","state":"not_loaded","detail":"","tool_count":0}]}}"#;
    let report = mcp_report(configuration, Some(describe), &root);
    assert!(
        report
            .text()
            .contains(&format!("      /st/config.json  log: {log}\n")),
        "{}",
        report.text()
    );
    assert!(
        report
            .text()
            .ends_with(&format!("\"enabledMcpjsonServers\" in {config_json}")),
        "{}",
        report.text()
    );
    let empty = mcp_report(
        r#"{"servers":[],"pending":[],"disabled":[],"problems":[]}"#,
        None,
        &root,
    );
    assert!(
        empty
            .text()
            .contains(&format!("\n  {config_json}  {{\"mcpServers\"")),
        "{}",
        empty.text()
    );
    let config: serde_json::Value = serde_json::from_str(configuration).unwrap();
    assert_eq!(
        mcp_not_configured(&config, "proj", &root),
        format!(
            "'proj' is a project server awaiting approval; add \"proj\" to \"enabledMcpjsonServers\" in {config_json}, then reconnect."
        )
    );
}

#[test]
fn skill_sources_name_their_directories_with_the_platform_separator() {
    let dir = tempfile::tempdir().unwrap();
    let root = without_verbatim(dir.path().canonicalize().unwrap());
    let work = root.join("work");
    let home = root.join("home");
    let expected = [
        work.join(".metacodes").join("skills"),
        work.join(".claude").join("skills"),
        work.join(".codex").join("skills"),
        home.join(".claude").join("skills"),
    ];
    for p in &expected {
        std::fs::create_dir_all(p).unwrap();
    }
    let request =
        metacodes_tui::app::skills::catalog_request(&work.display().to_string(), Some(&home), None)
            .unwrap();
    let v: serde_json::Value = serde_json::from_str(&request).unwrap();
    let roots: Vec<String> = v["sources"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["root"].as_str().unwrap().to_string())
        .collect();
    let expected: Vec<String> = expected.iter().map(|p| p.display().to_string()).collect();
    assert_eq!(roots, expected);
}

#[test]
fn a_quoted_git_path_is_cut_at_its_forward_slashes_only() {
    const LEAD: &str = "  suggestion: explain or improve ";
    let mut state = UiState::new(metacodes_tui::kernel::SessionInfo::default(), 46, 24);
    metacodes_tui::app::startup::push_suggestion(&mut state, "\"notes/a\\033b.zig\"");
    let rows: Vec<String> = state
        .transcript
        .plain_lines(46)
        .into_iter()
        .filter(|r| r.starts_with(LEAD))
        .collect();
    assert_eq!(rows, vec![format!("{LEAD}\"a\\033b.zig\"")]);
}

#[test]
fn the_empty_skill_report_names_the_state_root_skills_folder_with_the_platform_separator() {
    use metacodes_tui::app::lines::skills_report;
    use metacodes_tui::app::skills::SkillsDialog;
    use metacodes_tui::app::skills::parse_catalog;
    let root = Path::new("state");
    let catalog = parse_catalog(r#"{"skills":[],"issues":[]}"#).unwrap();
    let dialog = SkillsDialog::new(Some(catalog), Vec::new());
    let report = skills_report(&dialog, Some(&root.display().to_string()));
    assert!(
        report.contains(&format!(
            ":\n  {}  ~/.agents/skills",
            root.join("skills").display()
        )),
        "{report}"
    );
}

#[test]
fn mcp_report_renders_windows_batch_rejections_and_timeouts_in_english_chinese_and_narrow_viewports()
 {
    use metacodes_tui::app::reports::mcp_report;
    use metacodes_tui::l10n::{self, Lang};

    let home = tempfile::tempdir().unwrap();
    let root = home.path().display().to_string();
    let configuration = r#"{"servers":[{"name":"bad-npx","origin":"config","origin_label":"metacodes config","origin_path":"C:\\Users\\alice\\.metacodes\\config.json"},{"name":"slow-npx","origin":"config","origin_label":"metacodes config","origin_path":"C:\\Users\\alice\\.metacodes\\config.json"},{"name":"dev-cmd","origin":"config","origin_label":"metacodes config","origin_path":"C:\\Users\\alice\\.metacodes\\config.json"}],"pending":[],"disabled":[],"problems":[]}"#;
    let describe = r#"{"configured":{"state":"ready","servers":[{"name":"bad-npx","state":"failed","detail":"argument #2 contains a batch special character (&, |, <, >, or ^), which cannot be passed safely through a Windows .cmd/.bat script; run `node` (or the target `.exe`) with the full `.js` script path instead, or connect over HTTP MCP for complex URLs","tool_count":0},{"name":"slow-npx","state":"failed","detail":"no response before the startup timeout","tool_count":0},{"name":"dev-cmd","state":"failed","detail":"the Windows .cmd/.bat script uses a reserved Windows device name (such as CON or NUL) and cannot be executed; rename the script or run `node` (or the target `.exe`) with the full `.js` script path instead","tool_count":0}]}}"#;

    let en_report = l10n::with(Lang::En, || {
        mcp_report(configuration, Some(describe), &root)
    });
    assert!(
        en_report
            .text()
            .contains("argument #2 contains a batch special character"),
        "{}",
        en_report.text()
    );
    assert!(
        en_report
            .text()
            .contains("no response before the startup timeout"),
        "{}",
        en_report.text()
    );
    assert!(
        en_report.text().contains("reserved Windows device name"),
        "{}",
        en_report.text()
    );

    let mut narrow_en = UiState::new(metacodes_tui::kernel::SessionInfo::default(), 46, 24);
    en_report.push(&mut narrow_en);
    let wrapped_en_lines = narrow_en.transcript.plain_lines(46);
    assert!(wrapped_en_lines.len() >= 15, "{wrapped_en_lines:?}");
    let normalized_en = wrapped_en_lines
        .join(" ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    assert!(
        normalized_en.contains("connect over HTTP MCP"),
        "{normalized_en}"
    );
    assert!(
        normalized_en.contains("before the startup timeout"),
        "{normalized_en}"
    );
    assert!(
        normalized_en.contains("reserved Windows device name"),
        "{normalized_en}"
    );

    let zh_report = l10n::with(Lang::ZhCn, || {
        mcp_report(configuration, Some(describe), &root)
    });
    assert!(
        zh_report.text().contains("第 2 个参数包含批处理特殊字符"),
        "{}",
        zh_report.text()
    );
    assert!(
        zh_report
            .text()
            .contains("启动超时，未在启动时限内收到服务响应"),
        "{}",
        zh_report.text()
    );
    assert!(
        zh_report.text().contains("Windows 保留设备名"),
        "{}",
        zh_report.text()
    );

    let mut narrow_zh = UiState::new(metacodes_tui::kernel::SessionInfo::default(), 46, 24);
    zh_report.push(&mut narrow_zh);
    let wrapped_zh_lines = narrow_zh.transcript.plain_lines(46);
    assert!(wrapped_zh_lines.len() >= 10, "{wrapped_zh_lines:?}");
    let joined_zh: String = wrapped_zh_lines.iter().map(|s| s.trim()).collect();
    assert!(
        joined_zh.contains("HTTP") && joined_zh.contains("MCP"),
        "{joined_zh}"
    );
    assert!(joined_zh.contains("启动超时"), "{joined_zh}");
    assert!(joined_zh.contains("保留设备名"), "{joined_zh}");
}
