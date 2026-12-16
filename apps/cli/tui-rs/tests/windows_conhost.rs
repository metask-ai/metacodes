#![cfg(windows)]

use std::ffi::OsString;
use std::io::BufWriter;
use std::os::windows::ffi::OsStringExt;
use std::os::windows::process::CommandExt;
use std::path::Path;
use std::path::PathBuf;
use std::process::Command;

use metacodes_tui::term::backend::RowBackend;
use ratatui::Terminal;
use ratatui::layout::Rect;
use ratatui::style::Color;
use ratatui::style::Style;
use windows_sys::Win32::Foundation::CloseHandle;
use windows_sys::Win32::Foundation::GENERIC_READ;
use windows_sys::Win32::Foundation::GENERIC_WRITE;
use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
use windows_sys::Win32::Storage::FileSystem::CreateFileW;
use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ;
use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_WRITE;
use windows_sys::Win32::Storage::FileSystem::OPEN_EXISTING;
use windows_sys::Win32::System::Console::CHAR_INFO;
use windows_sys::Win32::System::Console::COMMON_LVB_LEADING_BYTE;
use windows_sys::Win32::System::Console::COMMON_LVB_TRAILING_BYTE;
use windows_sys::Win32::System::Console::CONSOLE_SCREEN_BUFFER_INFO;
use windows_sys::Win32::System::Console::COORD;
use windows_sys::Win32::System::Console::GetConsoleScreenBufferInfo;
use windows_sys::Win32::System::Console::GetConsoleWindow;
use windows_sys::Win32::System::Console::ReadConsoleOutputW;
use windows_sys::Win32::System::Console::SMALL_RECT;
use windows_sys::Win32::System::Console::STD_OUTPUT_HANDLE;
use windows_sys::Win32::System::Console::SetConsoleOutputCP;
use windows_sys::Win32::System::Console::SetStdHandle;
use windows_sys::Win32::System::SystemInformation::GetSystemDirectoryW;
use windows_sys::Win32::System::Threading::CREATE_NEW_CONSOLE;
use windows_sys::Win32::System::Threading::OpenProcess;
use windows_sys::Win32::System::Threading::PROCESS_NAME_WIN32;
use windows_sys::Win32::System::Threading::PROCESS_QUERY_LIMITED_INFORMATION;
use windows_sys::Win32::System::Threading::QueryFullProcessImageNameW;

const CHILD: &str = "METACODES_TUI_CONHOST_CHILD";
const WIDTH: u16 = 24;
const ROWS: [&str; 2] = ["测试 目录", "> 中文 ok"];
const TEST: &str = "chinese_takes_one_pair_of_cells_per_character_in_a_real_console";

#[link(name = "user32")]
unsafe extern "system" {
    fn GetWindowThreadProcessId(
        window: windows_sys::Win32::Foundation::HWND,
        process: *mut u32,
    ) -> u32;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Half {
    Whole,
    Lead,
    Trail,
}

fn console_host() -> PathBuf {
    let window = unsafe { GetConsoleWindow() };
    assert!(
        !window.is_null(),
        "GetConsoleWindow returned no window, so the console host cannot be named"
    );
    let mut pid = 0u32;
    unsafe { GetWindowThreadProcessId(window, &mut pid) };
    assert_ne!(
        pid,
        0,
        "GetWindowThreadProcessId named no process for the console window: {}",
        std::io::Error::last_os_error()
    );
    let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    assert!(
        !process.is_null(),
        "OpenProcess failed for console host pid {pid}: {}",
        std::io::Error::last_os_error()
    );
    let mut name = [0u16; 1024];
    let mut len = name.len() as u32;
    let ok = unsafe {
        QueryFullProcessImageNameW(process, PROCESS_NAME_WIN32, name.as_mut_ptr(), &mut len)
    };
    let error = std::io::Error::last_os_error();
    unsafe { CloseHandle(process) };
    assert_ne!(
        ok, 0,
        "QueryFullProcessImageNameW failed for console host pid {pid}: {error}"
    );
    PathBuf::from(OsString::from_wide(&name[..len as usize]))
}

fn system_conhost() -> PathBuf {
    let mut dir = [0u16; 1024];
    let len = unsafe { GetSystemDirectoryW(dir.as_mut_ptr(), dir.len() as u32) } as usize;
    assert!(
        len > 0 && len < dir.len(),
        "GetSystemDirectoryW failed: {}",
        std::io::Error::last_os_error()
    );
    PathBuf::from(OsString::from_wide(&dir[..len])).join("conhost.exe")
}

fn normalized(path: &Path) -> String {
    std::fs::canonicalize(path)
        .unwrap_or_else(|e| panic!("cannot resolve {}: {e}", path.display()))
        .to_string_lossy()
        .to_lowercase()
}

fn conout() -> windows_sys::Win32::Foundation::HANDLE {
    let name: Vec<u16> = "CONOUT$\0".encode_utf16().collect();
    let handle = unsafe {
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
    assert_ne!(handle, INVALID_HANDLE_VALUE, "the child has no console");
    handle
}

fn row_cells(handle: windows_sys::Win32::Foundation::HANDLE, row: i16) -> Vec<(char, Half)> {
    let mut buf = vec![
        CHAR_INFO {
            Char: windows_sys::Win32::System::Console::CHAR_INFO_0 { UnicodeChar: 0 },
            Attributes: 0,
        };
        usize::from(WIDTH)
    ];
    let mut region = SMALL_RECT {
        Left: 0,
        Top: row,
        Right: WIDTH as i16 - 1,
        Bottom: row,
    };
    let ok = unsafe {
        ReadConsoleOutputW(
            handle,
            buf.as_mut_ptr(),
            COORD {
                X: WIDTH as i16,
                Y: 1,
            },
            COORD { X: 0, Y: 0 },
            &mut region,
        )
    };
    assert_ne!(ok, 0, "ReadConsoleOutputW failed");
    buf.iter()
        .map(|cell| {
            let ch = char::from_u32(u32::from(unsafe { cell.Char.UnicodeChar })).unwrap_or('?');
            let half = if cell.Attributes & COMMON_LVB_LEADING_BYTE != 0 {
                Half::Lead
            } else if cell.Attributes & COMMON_LVB_TRAILING_BYTE != 0 {
                Half::Trail
            } else {
                Half::Whole
            };
            (ch, half)
        })
        .collect()
}

fn shown(cells: &[(char, Half)]) -> String {
    cells
        .iter()
        .filter(|(_, half)| *half != Half::Trail)
        .map(|(ch, _)| *ch)
        .collect::<String>()
        .trim_end()
        .to_owned()
}

fn pairs_hold(cells: &[(char, Half)]) -> bool {
    cells.iter().enumerate().all(|(at, (ch, half))| {
        let wide = unicode_width::UnicodeWidthChar::width(*ch) == Some(2);
        match half {
            Half::Lead => wide && cells.get(at + 1).map(|c| c.1) == Some(Half::Trail),
            Half::Trail => at > 0 && cells[at - 1].1 == Half::Lead,
            Half::Whole => !wide,
        }
    })
}

fn render_here(start_cp: u32) -> String {
    let host = console_host();
    assert_eq!(
        normalized(&host),
        normalized(&system_conhost()),
        "the console is hosted by {}, not the system conhost",
        host.display()
    );
    let handle = conout();
    unsafe { SetStdHandle(STD_OUTPUT_HANDLE, handle) };
    assert_ne!(unsafe { SetConsoleOutputCP(start_cp) }, 0);
    let _console = metacodes_tui::term::console::begin();
    assert!(
        metacodes_tui::term::console::vt(),
        "{}",
        metacodes_tui::term::NO_VT
    );
    let mut terminal = Terminal::with_options(
        RowBackend::new(BufWriter::new(std::io::stdout())),
        ratatui::TerminalOptions {
            viewport: ratatui::Viewport::Fixed(Rect::new(0, 0, WIDTH, ROWS.len() as u16)),
        },
    )
    .expect("terminal");
    for text in [ROWS[0], ROWS[1]] {
        terminal
            .draw(|frame| {
                let buf = frame.buffer_mut();
                buf.set_string(0, 0, ROWS[0], Style::default().fg(Color::Gray));
                buf.set_string(0, 1, text, Style::default());
            })
            .expect("draw");
    }
    let mut info: CONSOLE_SCREEN_BUFFER_INFO = unsafe { std::mem::zeroed() };
    assert_ne!(unsafe { GetConsoleScreenBufferInfo(handle, &mut info) }, 0);
    let top = info.srWindow.Top;
    (0..ROWS.len() as i16)
        .map(|row| {
            let cells = row_cells(handle, top + row);
            format!("{}\t{}", pairs_hold(&cells), shown(&cells))
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn run_child(start_cp: u32) -> String {
    let dir = std::env::temp_dir().join(format!("conhost-{}-{start_cp}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("report dir");
    let report = dir.join("report.txt");
    let output = Command::new(std::env::current_exe().expect("test exe"))
        .args(["--exact", TEST, "--nocapture", "--test-threads=1"])
        .env(CHILD, format!("{start_cp}|{}", report.display()))
        .creation_flags(CREATE_NEW_CONSOLE)
        .stdin(std::process::Stdio::null())
        .output()
        .expect("child");
    assert!(output.status.success(), "{output:?}");
    let text = std::fs::read_to_string(&report).expect("child report");
    std::fs::remove_dir_all(&dir).ok();
    text
}

#[test]
fn chinese_takes_one_pair_of_cells_per_character_in_a_real_console() {
    if let Some(child) = std::env::var_os(CHILD) {
        let child = child.to_string_lossy().into_owned();
        let (cp, report) = child.split_once('|').expect("child spec");
        let text = render_here(cp.parse().expect("code page"));
        std::fs::write(report, text).expect("write report");
        return;
    }
    for start_cp in [936, 437, 65001] {
        let report = run_child(start_cp);
        let expected = ROWS
            .iter()
            .map(|row| format!("true\t{row}"))
            .collect::<Vec<_>>()
            .join("\n");
        assert_eq!(report, expected, "console started at code page {start_cp}");
    }
}
