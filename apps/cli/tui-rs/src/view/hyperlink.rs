use std::num::NonZeroU16;
use std::sync::Mutex;

use ratatui::buffer::Buffer;
use ratatui::buffer::CellDiffOption;
use ratatui::style::Color;
use unicode_width::UnicodeWidthStr;

pub const OPEN_PREFIX: &str = "\x1b]8;;";
pub const OPEN_SUFFIX: &str = "\x1b\\";
pub const CLOSE: &str = "\x1b]8;;\x1b\\";

static URLS: Mutex<Vec<String>> = Mutex::new(Vec::new());
thread_local! {
    static SCOPED: std::cell::RefCell<Vec<String>> = const { std::cell::RefCell::new(Vec::new()) };
}
const SCOPED_BASE: u32 = 0x0080_0000;

pub fn safe_target(url: &str) -> bool {
    !url.is_empty() && !url.chars().any(char::is_control)
}

pub fn web_address(url: &str) -> bool {
    (url.starts_with("https://") || url.starts_with("http://"))
        && url.len() > "https://".len()
        && !url.chars().any(|c| c.is_control() || c.is_whitespace())
}

pub fn scoped_marker(url: &str) -> Color {
    let index = SCOPED.with_borrow_mut(|urls| match urls.iter().position(|u| u == url) {
        Some(i) => i,
        None => {
            urls.push(url.to_string());
            urls.len() - 1
        }
    });
    let id = SCOPED_BASE + index as u32 + 1;
    Color::Rgb((id >> 16) as u8, (id >> 8) as u8, id as u8)
}

pub fn reset_scoped() {
    SCOPED.with_borrow_mut(Vec::clear);
}

pub fn scoped_len() -> usize {
    SCOPED.with_borrow(Vec::len)
}

pub fn marker(url: &str) -> Color {
    let mut urls = URLS.lock().unwrap_or_else(|e| e.into_inner());
    let index = match urls.iter().position(|u| u == url) {
        Some(i) => i,
        None => {
            urls.push(url.to_string());
            urls.len() - 1
        }
    };
    let id = (index as u32 + 1) & 0x00ff_ffff;
    Color::Rgb((id >> 16) as u8, (id >> 8) as u8, id as u8)
}

pub fn url_of(color: Color) -> Option<String> {
    let Color::Rgb(r, g, b) = color else {
        return None;
    };
    let id = ((r as usize) << 16) | ((g as usize) << 8) | b as usize;
    if id > SCOPED_BASE as usize {
        return SCOPED.with_borrow(|urls| urls.get(id - SCOPED_BASE as usize - 1).cloned());
    }
    let index = id.checked_sub(1)?;
    let urls = URLS.lock().unwrap_or_else(|e| e.into_inner());
    urls.get(index).cloned()
}

pub fn apply(buf: &mut Buffer, enabled: bool) {
    for cell in buf.content.iter_mut() {
        let Some(url) = url_of(cell.underline_color) else {
            continue;
        };
        cell.underline_color = Color::Reset;
        if !enabled || !safe_target(&url) {
            continue;
        }
        let symbol = cell.symbol().to_string();
        let width = NonZeroU16::new(symbol.width().max(1) as u16).unwrap_or(NonZeroU16::MIN);
        cell.set_symbol(&format!("{OPEN_PREFIX}{url}{OPEN_SUFFIX}{symbol}{CLOSE}"));
        cell.set_diff_option(CellDiffOption::ForcedWidth(width));
    }
}
