mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;

const UNKNOWN: &str =
    "unknown mode (try: default, accept edits, full access, auto, allow rules only)";

const MENU: [(&str, &str); 5] = [
    (
        "/mode default",
        "Ordinary read-only calls run; others normally ask; deny rules refuse",
    ),
    (
        "/mode accept edits",
        "As default, plus ordinary working-directory edits run without asking",
    ),
    (
        "/mode full access",
        "Runs unless denied; ask rules, protected files and keychain reads ask",
    ),
    (
        "/mode auto",
        "As full access, but background sub-agents refuse MCP and host tools",
    ),
    (
        "/mode allow rules only",
        "Runs only what allow rules permit; refuses the rest, reads included",
    ),
];

const TITLES: [(&str, &str, &str); 5] = [
    ("default", "default", "default"),
    ("acceptEdits", "accept_edits", "accept edits"),
    ("bypassPermissions", "full_access", "full access"),
    ("auto", "auto", "auto"),
    ("dontAsk", "dont_ask", "allow rules only"),
];

fn driver() -> Driver {
    Driver::new("", 100, 30, Path::new("/work/project"))
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

fn typed(d: &mut Driver, text: &str) {
    for ch in text.chars() {
        d.event(key(KeyCode::Char(ch)));
        d.state.clock += std::time::Duration::from_millis(40);
        d.event(Event::Tick);
    }
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

fn menu(d: &Driver) -> Vec<(&'static str, &'static str)> {
    d.state
        .slash_menu()
        .iter()
        .map(|c| (c.name, c.desc.english()))
        .collect()
}

fn names(d: &Driver) -> Vec<&'static str> {
    menu(d).into_iter().map(|(name, _)| name).collect()
}

#[test]
fn the_mode_menu_lists_the_shift_tab_three_first_then_auto_and_allow_rules_only() {
    let mut d = driver();
    typed(&mut d, "/mode ");
    assert_eq!(menu(&d), MENU.to_vec());
}

#[test]
fn the_mode_menu_follows_a_spaced_or_separated_name_in_any_case() {
    for (typed_text, expected) in [
        ("/mode accept e", vec!["/mode accept edits"]),
        ("/mode Full-A", vec!["/mode full access"]),
        ("/mode full_access", vec!["/mode full access"]),
        ("/mode ALLOW RULES", vec!["/mode allow rules only"]),
        ("/mode allowrules", vec!["/mode allow rules only"]),
        ("/mode aut", vec!["/mode auto"]),
        ("/mode au", vec!["/mode auto", "/mode default"]),
    ] {
        let mut d = driver();
        typed(&mut d, typed_text);
        assert_eq!(names(&d), expected, "{typed_text}");
    }
}

#[test]
fn enter_on_a_spaced_menu_row_sets_that_mode() {
    let mut d = driver();
    typed(&mut d, "/mode accept e");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.modes, vec!["acceptEdits".to_string()]);
    assert_eq!(d.state.info.permission_mode, "accept_edits");
    assert_eq!(last(&d).1, "permission mode → accept edits");
}

#[test]
fn tab_on_the_third_row_completes_full_access_and_enter_applies_it() {
    let mut d = driver();
    typed(&mut d, "/mode");
    d.event(key(KeyCode::Tab));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.draft_text(), "/mode full access");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.modes, vec!["bypassPermissions".to_string()]);
    assert_eq!(d.state.info.permission_mode, "full_access");
}

#[test]
fn mode_accepts_any_case_and_separator_every_old_spelling_and_the_display_names() {
    let cases: &[(&str, &[&str])] = &[
        (
            "default",
            &["default", "DEFAULT", "Default", "prompt", "Prompt"],
        ),
        (
            "acceptEdits",
            &[
                "acceptEdits",
                "accept_edits",
                "accept-edits",
                "accept edits",
                "Accept Edits",
                "ACCEPT-EDITS",
                "AcceptEdits",
                "accept  edits",
                "accept_Edits",
            ],
        ),
        (
            "bypassPermissions",
            &[
                "bypassPermissions",
                "bypass_permissions",
                "bypass-permissions",
                "bypass",
                "BYPASS",
                "full access",
                "full-access",
                "full_access",
                "FullAccess",
                "Full Access",
                "fullaccess",
            ],
        ),
        ("auto", &["auto", "AUTO", "Auto"]),
        (
            "dontAsk",
            &[
                "dontAsk",
                "dont_ask",
                "dont-ask",
                "DontAsk",
                "allow rules only",
                "allow-rules-only",
                "allow_rules_only",
                "AllowRulesOnly",
                "Allow Rules Only",
            ],
        ),
    ];
    for (canonical, inputs) in cases {
        for input in *inputs {
            let mut d = driver();
            send(&mut d, &format!("/mode {input}"));
            assert_eq!(d.kernel.modes, vec![canonical.to_string()], "{input}");
            assert_eq!(last(&d).0, CellKind::CommandResult, "{input}");
        }
    }
}

#[test]
fn an_unrecognized_mode_lists_the_names_and_never_reaches_the_kernel() {
    for input in [
        "plan",
        "yolo",
        "full",
        "accept",
        "rules only",
        "bypass permission",
        "full access please",
        "a-very-long-name-that-is-not-a-mode-at-all",
    ] {
        let mut d = driver();
        d.event(Event::Paste(format!("/mode {input}")));
        d.event(key(KeyCode::Esc));
        d.event(key(KeyCode::Enter));
        assert_eq!(
            last(&d),
            (CellKind::CommandResult, UNKNOWN.into()),
            "{input}"
        );
        assert!(d.kernel.modes.is_empty(), "{input}");
    }
}

#[test]
fn every_surface_names_each_mode_by_its_display_name() {
    for (canonical, internal, title) in TITLES {
        let mut d = driver();
        send(&mut d, &format!("/mode {title}"));
        assert_eq!(d.kernel.modes, vec![canonical.to_string()], "{title}");
        assert_eq!(d.state.info.permission_mode, internal, "{title}");
        assert_eq!(last(&d).1, format!("permission mode → {title}"));

        send(&mut d, "/mode");
        assert_eq!(last(&d).1, format!("permission mode: {title}"));

        d.kernel.json.insert(
            Slot::Describe,
            Ok(format!(r#"{{"permission_mode":"{internal}"}}"#)),
        );
        send(&mut d, "/mode");
        assert_eq!(last(&d).1, format!("permission mode: {title}"));

        send(&mut d, "/status");
        let status = last(&d).1;
        assert!(
            status.contains(&format!("\n  Permissions: {title}\n")),
            "{status}"
        );

        send(&mut d, "/permissions");
        let permissions = last(&d).1;
        assert!(
            permissions.starts_with(&format!("Permission mode: {title} · Shift+Tab to cycle\n")),
            "{permissions}"
        );

        let footer = d.rows().last().unwrap().clone();
        if title == "default" {
            assert!(footer.starts_with(" ? for shortcuts"), "{footer}");
        } else {
            assert!(
                footer.starts_with(&format!(" ⏵⏵ {title} on (shift+tab to cycle)")),
                "{footer}"
            );
        }

        let mut m = driver();
        typed(&mut m, "/mode ");
        assert!(names(&m).contains(&format!("/mode {title}").as_str()));

        for shown in [last(&d).1, status, footer] {
            for word in ["bypassPermissions", "dontAsk", "acceptEdits", "don't ask"] {
                assert!(!shown.contains(word), "{word} in {shown}");
            }
        }
    }
}

#[test]
fn a_mode_the_settings_disable_is_refused_by_its_display_name_and_setting() {
    let mut d = driver();
    d.state.info.bypass_disabled = true;
    send(&mut d, "/mode full access");
    assert!(d.kernel.modes.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "Permission mode not changed: full access is disabled by settings (disableBypassPermissionsMode)"
                .into()
        )
    );
    send(&mut d, "/mode bypassPermissions");
    assert!(d.kernel.modes.is_empty());
    send(&mut d, "/mode auto");
    assert!(d.kernel.modes.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "Permission mode not changed: auto is disabled by settings (disableBypassPermissionsMode)"
                .into()
        )
    );
    d.state.info.bypass_disabled = false;
    d.state.info.auto_disabled = true;
    send(&mut d, "/mode AUTO");
    assert!(d.kernel.modes.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "Permission mode not changed: auto is disabled by settings (disableAutoMode)".into()
        )
    );
}

#[test]
fn the_pending_shift_tab_footer_uses_the_display_names() {
    let mut d = Driver::new(
        "user q\nassistant a\nend\n",
        100,
        30,
        Path::new("/work/project"),
    );
    d.state.info.permission_mode = "dont_ask".into();
    d.advance(2);
    assert!(d.state.is_generating());
    d.kernel.refuse_mode = Some("Busy".into());
    d.event(Event::Key(KeyEvent::new(
        KeyCode::BackTab,
        KeyModifiers::SHIFT,
    )));
    assert_eq!(
        d.rows().last().unwrap().split("  ").next().unwrap(),
        " ⏵⏵ allow rules only → default once this turn ends · esc to interrupt"
    );
}

#[test]
fn every_mode_description_shows_whole_in_a_100_column_menu() {
    let mut d = driver();
    typed(&mut d, "/mode ");
    let rows = d.rows();
    for (name, desc) in MENU {
        let row = rows
            .iter()
            .find(|r| r.trim_start().starts_with(&format!("{name} ")))
            .unwrap_or_else(|| panic!("{name} not on screen:\n{}", rows.join("\n")));
        assert!(row.trim_end().ends_with(desc), "{row:?}");
        assert!(!row.contains('…'), "{row:?}");
    }
}
