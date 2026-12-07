use crossterm::event::Event;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::term::input::AnswerFilter;

fn key(code: KeyCode, modifiers: KeyModifiers) -> Event {
    Event::Key(KeyEvent::new(code, modifiers))
}

fn legacy(bytes: &str) -> Vec<Event> {
    let mut out = Vec::new();
    let mut chars = bytes.chars().peekable();
    while let Some(c) = chars.next() {
        let ev = match c {
            '\x1b' => match chars.next() {
                Some(n) if n.is_ascii_uppercase() => {
                    key(KeyCode::Char(n), KeyModifiers::ALT | KeyModifiers::SHIFT)
                }
                Some(n) => key(KeyCode::Char(n), KeyModifiers::ALT),
                None => key(KeyCode::Esc, KeyModifiers::NONE),
            },
            '\x07' => key(KeyCode::Char('g'), KeyModifiers::CONTROL),
            '\r' => key(KeyCode::Enter, KeyModifiers::NONE),
            '\x03' => key(KeyCode::Char('c'), KeyModifiers::CONTROL),
            c if c.is_ascii_uppercase() => key(KeyCode::Char(c), KeyModifiers::SHIFT),
            c => key(KeyCode::Char(c), KeyModifiers::NONE),
        };
        out.push(ev);
    }
    out
}

fn through(filter: &mut AnswerFilter, bytes: &str) -> Vec<Event> {
    let mut out = Vec::new();
    for ev in legacy(bytes) {
        out.extend(filter.feed(ev));
    }
    out
}

#[test]
fn osc_and_dcs_answers_are_dropped_whole() {
    for answer in [
        "\x1b]11;rgb:ffff/ffff/ffff\x07",
        "\x1b]11;rgb:1e1e/1e1e/1e1e\x1b\\",
        "\x1b]10;rgb:0000/0000/0000\x1b\\",
        "\x1bP>|kitty(0.51.1)\x1b\\",
        "\x1bP1$r0m\x1b\\",
    ] {
        let mut f = AnswerFilter::default();
        assert_eq!(through(&mut f, answer), Vec::<Event>::new(), "{answer:?}");
        assert_eq!(f.flush(), Vec::<Event>::new());
        assert_eq!(through(&mut f, "x"), legacy("x"), "{answer:?}");
    }
}

#[test]
fn an_answer_between_keys_leaves_the_keys() {
    let mut f = AnswerFilter::default();
    let out = through(&mut f, "ab\x1b]11;rgb:ffff/ffff/ffff\x07cd");
    assert_eq!(out, legacy("abcd"));
}

#[test]
fn alt_bracket_typed_by_hand_is_given_back() {
    let mut f = AnswerFilter::default();
    assert_eq!(through(&mut f, "\x1b]x"), legacy("\x1b]x"));
    let mut f = AnswerFilter::default();
    assert_eq!(through(&mut f, "\x1b]12a"), legacy("\x1b]12a"));
    let mut f = AnswerFilter::default();
    assert_eq!(through(&mut f, "\x1b]"), Vec::<Event>::new());
    assert_eq!(f.flush(), legacy("\x1b]"));
    let mut f = AnswerFilter::default();
    assert_eq!(through(&mut f, "\x1bPq"), legacy("\x1bPq"));
}

#[test]
fn a_control_key_inside_an_answer_ends_it_and_still_counts() {
    let mut f = AnswerFilter::default();
    assert_eq!(through(&mut f, "\x1b]11;rgb:ff\r"), legacy("\r"));
    assert_eq!(through(&mut f, "z"), legacy("z"));
    let mut f = AnswerFilter::default();
    assert_eq!(through(&mut f, "\x1b]11;rgb\x03"), legacy("\x03"));
}

#[test]
fn an_answer_cut_by_the_read_timeout_is_dropped() {
    let mut f = AnswerFilter::default();
    assert_eq!(through(&mut f, "\x1b]11;rgb:ff"), Vec::<Event>::new());
    assert_eq!(f.flush(), Vec::<Event>::new());
    assert_eq!(through(&mut f, "ok"), legacy("ok"));
}

#[test]
fn other_events_pass_untouched() {
    let mut f = AnswerFilter::default();
    let paste = Event::Paste("\x1b]11;x\x07".into());
    assert_eq!(f.feed(paste.clone()), vec![paste]);
    assert_eq!(f.feed(Event::Resize(80, 24)), vec![Event::Resize(80, 24)]);
}
