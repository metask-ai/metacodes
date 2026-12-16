#![cfg(windows)]

use std::io::BufWriter;
use std::os::windows::process::CommandExt;
use std::process::Command;

use metacodes_tui::term::backend::RowBackend;
use ratatui::Terminal;
use ratatui::layout::Rect;
use ratatui::style::Color;
use ratatui::style::Style;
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
use windows_sys::Win32::System::Threading::CREATE_NEW_CONSOLE;

const CHILD: &str = "METACODES_TUI_CONHOST_CHILD";
const WIDTH: u16 = 24;
const ROWS: [&str; 2] = ["测试 目录", "> 中文 ok"];
const TEST: &str = "chinese_takes_one_pair_of_cells_per_character_in_a_real_console";

#[link(name = "user32")]
unsafe extern "system" {
    fn GetClassNameW(
        window: windows_sys::Win32::Foundation::HWND,
        name: *mut u16,
        room: i32,
    ) -> i32;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Half {
    Whole,
    Lead,
    Trail,
}

fn console_window_class() -> String {
    let window = unsafe { GetConsoleWindow() };
    assert!(!window.is_null(), "the child has no console window");
    let mut name = [0u16; 64];
    let len = unsafe { GetClassNameW(window, name.as_mut_ptr(), name.len() as i32) };
    assert!(len > 0, "GetClassNameW failed");
    String::from_utf16_lossy(&name[..len as usize])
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
    assert_eq!(console_window_class(), "ConsoleWindowClass");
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
