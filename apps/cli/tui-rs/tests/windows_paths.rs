use std::ffi::OsString;
use std::path::PathBuf;

use metacodes_tui::app::terminal::web_url;
use metacodes_tui::kernel::home_from;
use metacodes_tui::kernel::without_verbatim;

fn some(s: &str) -> Option<OsString> {
    Some(s.into())
}

#[test]
fn home_prefers_home_then_the_windows_profile() {
    assert_eq!(
        home_from(some("/h"), some(r"C:\Users\p")),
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
fn other_paths_stay_as_they_are() {
    for path in [
        "/Users/someone/work",
        r"C:\work",
        r"\\server\share",
        r"\\?\Volume{1234}\work",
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
        metacodes_tui::term::AUTOWRAP_ON,
        metacodes_tui::term::undo::LEAVE_ALT,
        metacodes_tui::term::undo::SHOW_CURSOR,
    ] {
        assert!(all.contains(part), "{part:?} missing");
    }
    let plain = metacodes_tui::term::undo::sequence(false, false);
    assert!(!plain.contains(metacodes_tui::term::MOUSE_DISABLE));
    assert!(!plain.contains(metacodes_tui::term::undo::KITTY_POP));
}
