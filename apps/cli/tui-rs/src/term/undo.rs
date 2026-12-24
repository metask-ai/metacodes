pub const SYNC_END: &str = "\x1b[?2026l";
pub const PASTE_OFF: &str = "\x1b[?2004l";
pub const KITTY_POP: &str = "\x1b[<u";
pub const MODIFY_OTHER_KEYS_OFF: &str = "\x1b[>4m";
pub const LEAVE_ALT: &str = "\x1b[?1049l";
pub const SHOW_CURSOR: &str = "\x1b[?25h";

pub fn rescue_bytes(mouse: bool, kitty: bool, title: bool, focus: bool) -> String {
    let mut out = String::new();
    if focus {
        out.push_str(super::FOCUS_DISABLE);
    }
    out.push_str(&sequence(mouse, kitty));
    if title {
        out.push_str(super::title::RESTORE);
    }
    out
}

pub fn sequence(mouse: bool, kitty: bool) -> String {
    let mut out = String::from(SYNC_END);
    out.push_str(PASTE_OFF);
    if mouse {
        out.push_str(super::MOUSE_DISABLE);
    }
    if kitty {
        out.push_str(KITTY_POP);
        out.push_str(MODIFY_OTHER_KEYS_OFF);
    }
    out.push_str(super::AUTOWRAP_ON);
    out.push_str(LEAVE_ALT);
    out.push_str(SHOW_CURSOR);
    out
}
