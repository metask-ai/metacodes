mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::Phase;
use metacodes_tui::view;

const REPLY: &str = "user q
think first thought
think \\nsecond thought
think \\nthird thought
event {\"thinking_discarded\":{\"index\":0,\"turn\":1,\"group\":0,\"bytes\":42}}
tool Read {\"file_path\":\"notes.txt\"}
result line one\\nline two
assistant done
end
";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Frame {
    transcript: u16,
    input_y: u16,
    activity: u16,
    unheld: u16,
    content: usize,
}

impl Frame {
    fn body_anchor(&self) -> i64 {
        i64::from(self.transcript) - self.content as i64
    }

    fn blank(&self) -> u16 {
        self.activity - self.unheld
    }
}

fn frame(d: &Driver) -> Frame {
    let areas = view::layout(&d.state);
    Frame {
        transcript: areas.transcript.height,
        input_y: areas.top_rule.y,
        activity: areas.activity.height + areas.notice.height,
        unheld: view::activity_rows(&d.state),
        content: d.state.transcript.display_lines(d.state.width),
    }
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn queue(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

const HISTORY_STEPS: usize = 36;

fn history(lines: usize) -> String {
    (0..lines)
        .map(|i| format!("user earlier {i}\nassistant answer {i}\nend\n"))
        .collect()
}

fn replying(prefix: &str, cols: u16, rows: u16) -> Driver {
    let script = format!("{prefix}{REPLY}");
    let mut d = Driver::new(&script, cols, rows, Path::new("/work/project"));
    let earlier = prefix.lines().count();
    d.advance(earlier);
    assert!(!d.state.is_generating());
    d
}

struct Reply {
    during: Vec<(&'static str, Frame)>,
    before: Frame,
    ended: Frame,
}

impl Reply {
    fn last(&self) -> Frame {
        self.during.last().unwrap().1
    }

    fn tallest(&self) -> u16 {
        self.during.iter().map(|(_, f)| f.activity).max().unwrap()
    }
}

fn run_reply(d: &mut Driver) -> Reply {
    let before = frame(d);
    let mut during = Vec::new();
    let steps: [&'static str; 7] = [
        "spinner",
        "thinking 1 row",
        "thinking 2 rows",
        "thinking 3 rows",
        "thinking withdrawn for a retry",
        "tool card",
        "tool done",
    ];
    for stage in steps {
        d.advance(1);
        assert!(d.state.is_generating(), "{stage}: the reply ended early");
        during.push((stage, frame(d)));
    }
    queue(d, "and then this");
    assert_eq!(d.state.queued.len(), 1);
    during.push(("queued", frame(d)));
    d.advance(1);
    assert!(d.state.is_generating());
    during.push(("assistant text", frame(d)));
    d.advance(1);
    assert!(!d.state.is_generating(), "the reply did not end");
    Reply {
        during,
        before,
        ended: frame(d),
    }
}

fn assert_holds_and_fills(reply: &Reply) {
    let mut reach = 0;
    for &(stage, f) in &reply.during {
        reach = reach.max(f.content + usize::from(f.unheld));
        let unfilled = reach - f.content - usize::from(f.unheld);
        assert_eq!(
            usize::from(f.blank()),
            unfilled,
            "{stage}: new transcript rows fill the held rows first: {:?}",
            reply.during
        );
    }
    for pair in reply.during.windows(2) {
        let ((was, a), (now, b)) = (pair[0], pair[1]);
        assert!(
            b.body_anchor() <= a.body_anchor(),
            "{was} -> {now}: the transcript text moved down: {:?}",
            reply.during
        );
        assert!(
            b.input_y >= a.input_y,
            "{was} -> {now}: the input box moved up from row {} to row {}: {:?}",
            a.input_y,
            b.input_y,
            reply.during
        );
    }
}

#[test]
fn a_full_screen_transcript_never_moves_down_until_the_reply_ends() {
    let mut d = replying(&history(12), 80, 24);
    let reply = run_reply(&mut d);
    let full = 24 - 4;
    assert_eq!(reply.before.transcript + reply.before.activity, full);
    assert!(
        reply
            .during
            .iter()
            .all(|(_, f)| f.transcript + f.activity == full)
    );
    assert_holds_and_fills(&reply);
    assert!(
        reply.during.iter().any(|(_, f)| f.blank() > 0),
        "nothing was held: {:?}",
        reply.during
    );
    let last = reply.last();
    assert!(
        last.activity < reply.tallest(),
        "the transcript filled none of the held rows: {:?}",
        reply.during
    );
    assert_eq!(reply.ended.activity, 1, "{:?}", reply.ended);
    assert_eq!(reply.ended.input_y, reply.before.input_y);
    let given_back = last.activity - reply.ended.activity;
    assert_eq!(
        given_back,
        last.blank() + last.unheld - 1,
        "only the rows still blank and the live rows come back: {last:?} -> {:?}",
        reply.ended
    );
}

#[test]
fn in_a_short_conversation_the_input_box_only_moves_down_and_jumps_back_once() {
    let mut d = replying("", 80, 40);
    let reply = run_reply(&mut d);
    assert_holds_and_fills(&reply);
    let last = reply.last();
    let tallest = reply.tallest();
    assert!(
        reply.during.iter().any(|(_, f)| f.blank() > 0),
        "nothing was held: {:?}",
        reply.during
    );
    assert!(last.activity < tallest, "{:?}", reply.during);
    assert_eq!(reply.ended.activity, 1, "{:?}", reply.ended);
    assert_eq!(
        reply.ended.input_y,
        reply.ended.transcript + 1,
        "{:?}",
        reply.ended
    );
    let added = (reply.ended.content - last.content) as u16;
    assert_eq!(
        last.input_y + added - reply.ended.input_y,
        last.blank() + last.unheld - 1,
        "the box rises by the rows still blank and the live rows only: {last:?} -> {:?}",
        reply.ended
    );
}

#[test]
fn an_interrupted_reply_gives_the_rows_back_at_once() {
    let mut d = replying(&history(12), 80, 24);
    let before = frame(&d);
    d.advance(4);
    assert!(d.state.is_generating());
    let thinking = frame(&d);
    assert!(thinking.activity > before.activity);
    d.event(key(KeyCode::Esc));
    assert!(!d.state.is_generating(), "Esc did not stop the reply");
    let after = frame(&d);
    assert_eq!(after.activity, 1, "{after:?}");
    assert_eq!(after.input_y, before.input_y, "{after:?}");
}

#[test]
fn a_failed_reply_gives_the_rows_back_at_once() {
    let script = format!(
        "{}user q\nthink a\\nb\\nc\ntool Read {{}}\nend failed boom\n",
        history(12)
    );
    let mut d = Driver::new(&script, 80, 24, Path::new("/work/project"));
    d.advance(HISTORY_STEPS);
    let before = frame(&d);
    d.advance(3);
    assert!(d.state.is_generating());
    assert!(frame(&d).activity > before.activity);
    d.advance(1);
    assert!(!d.state.is_generating());
    let after = frame(&d);
    assert_eq!(after.activity, 1, "{after:?}");
    assert_eq!(after.input_y, before.input_y, "{after:?}");
}

#[test]
fn a_finished_task_row_that_ages_out_during_a_reply_keeps_its_row() {
    let script = format!(
        "{}user q\ntasks {{\"tasks\":[{{\"id\":\"1\",\"subject\":\"Write tests\",\"status\":\"in_progress\",\"claim_seq\":1}},{{\"id\":\"2\",\"subject\":\"Plan\",\"status\":\"completed\"}}]}}\nassistant a\nend\n",
        history(12)
    );
    let mut d = Driver::new(&script, 80, 24, Path::new("/work/project"));
    d.advance(HISTORY_STEPS + 2);
    assert!(d.state.is_generating());
    let with_row = frame(&d);
    let lines = view::activity_lines(&d.state, 80).len();
    d.state.clock += Duration::from_secs(31);
    d.event(Event::Tick);
    assert!(d.state.is_generating());
    assert_eq!(view::activity_lines(&d.state, 80).len(), lines - 1);
    let aged = frame(&d);
    assert_eq!(
        aged.transcript, with_row.transcript,
        "{with_row:?} -> {aged:?}"
    );
    assert_eq!(aged.input_y, with_row.input_y, "{with_row:?} -> {aged:?}");
}

#[test]
fn a_resize_clamps_the_held_rows_to_the_room_left() {
    let mut d = replying(&history(12), 80, 24);
    d.advance(5);
    assert!(d.state.is_generating());
    let tall = frame(&d);
    assert!(tall.activity >= 5, "{tall:?}");
    d.event(Event::Resize(80, 8));
    let small = frame(&d);
    let below = 8 - small.input_y;
    assert!(small.activity + below <= 8, "{small:?}");
    d.advance(1);
    d.event(Event::Resize(80, 24));
    let back = frame(&d);
    assert!(
        back.activity < tall.activity,
        "the rows held before the resize came back: {tall:?} -> {back:?}"
    );
}

fn ctrl(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

#[test]
fn the_new_content_hint_does_not_leave_a_blank_row_after_scrolling_back_down() {
    let script = format!(
        "{}user q\nassistant first\nassistant second\nassistant third\nend\n",
        history(12)
    );
    let mut d = Driver::new(&script, 80, 24, Path::new("/work/project"));
    d.advance(HISTORY_STEPS + 2);
    assert!(d.state.is_generating());
    d.event(key(KeyCode::PageUp));
    assert!(!d.state.transcript.is_following());
    d.advance(2);
    assert!(d.state.is_generating());
    for _ in 0..10 {
        if d.state.transcript.is_following() {
            break;
        }
        d.event(key(KeyCode::PageDown));
    }
    assert!(d.state.transcript.is_following());
    let back = frame(&d);
    assert_eq!(back.blank(), 0, "{back:?}");
}

const AGENTS: &str = r#"event {"agent_lifecycle":{"spawned":{"id":"a1","agent_type":"Explore","desc":"Find the config","foreground":true}}}
event {"agent_lifecycle":{"spawned":{"id":"a2","agent_type":"Plan","desc":"Read the docs","foreground":true}}}"#;

#[test]
fn closing_the_agent_viewer_gives_its_rows_back_at_once() {
    let script = format!("user go\n{AGENTS}\nassistant working\nend\n");
    let mut d = Driver::new(&script, 80, 30, Path::new("/work/project"));
    d.advance(3);
    assert!(d.state.is_generating());
    let output: Vec<String> = (1..=60).map(|i| format!("out {i}")).collect();
    d.kernel
        .agent_outputs
        .insert("a1".into(), output.join("\n"));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    let viewing = frame(&d);
    d.event(key(KeyCode::Esc));
    assert!(d.state.is_generating());
    let closed = frame(&d);
    assert!(
        closed.unheld < viewing.activity,
        "{viewing:?} -> {closed:?}"
    );
    assert_eq!(closed.blank(), 0, "{viewing:?} -> {closed:?}");
}

#[test]
fn hiding_the_task_list_gives_its_rows_back_at_once() {
    let script = "user q\ntasks {\"tasks\":[{\"id\":\"1\",\"subject\":\"Write tests\",\"status\":\"in_progress\",\"claim_seq\":1},{\"id\":\"2\",\"subject\":\"Ship it\",\"status\":\"pending\"}]}\nassistant a\nend\n";
    let mut d = Driver::new(script, 80, 24, Path::new("/work/project"));
    d.advance(2);
    assert!(d.state.is_generating());
    let shown = frame(&d);
    d.event(ctrl('t'));
    let hidden = frame(&d);
    assert!(hidden.unheld < shown.activity, "{shown:?} -> {hidden:?}");
    assert_eq!(hidden.blank(), 0, "{shown:?} -> {hidden:?}");
}

fn typed(d: &mut Driver, text: &str) {
    for ch in text.chars() {
        d.event(key(KeyCode::Char(ch)));
        d.state.clock += Duration::from_millis(40);
        d.event(Event::Tick);
    }
}

fn reach(d: &Driver) -> usize {
    match &d.state.phase {
        Phase::Generating(g) => g.activity_reach,
        Phase::Input => panic!("the reply ended"),
    }
}

fn has_room(d: &Driver) -> bool {
    let held = reach(d) - d.state.transcript.display_lines(d.state.width);
    held <= usize::from(view::activity_room(&d.state))
}

fn filter_the_slash_menu_during_a_reply(prefix: &str, rows: u16, steps: usize) {
    let script = format!(
        "{prefix}user q\nthink a\\nb\\nc\nevent {{\"thinking_discarded\":{{\"index\":0,\"turn\":1,\"group\":0,\"bytes\":5}}}}\nassistant x\nend\n"
    );
    let mut d = Driver::new(&script, 80, rows, Path::new("/work/project"));
    d.advance(steps);
    assert!(d.state.is_generating());
    let closed = frame(&d);
    let held = reach(&d);
    assert!(closed.blank() > 0, "80x{rows}: nothing held: {closed:?}");
    typed(&mut d, "/");
    for ch in ["", "c", "o"] {
        typed(&mut d, ch);
        assert!(
            !d.state.slash_menu().is_empty(),
            "80x{rows}: {:?}",
            d.state.composer.text()
        );
        let now = frame(&d);
        assert!(
            reach(&d) >= held,
            "80x{rows} {:?}: the held rows were released: {closed:?} -> {now:?}",
            d.state.composer.text()
        );
        if has_room(&d) {
            assert_eq!(
                now.blank(),
                closed.blank(),
                "80x{rows} {:?}: {closed:?} -> {now:?}",
                d.state.composer.text()
            );
        }
    }
    for _ in 0..3 {
        d.event(key(KeyCode::Backspace));
    }
    assert!(d.state.composer.text().is_empty());
    assert!(d.state.slash_menu().is_empty());
    assert!(d.state.is_generating());
    assert_eq!(
        frame(&d),
        closed,
        "80x{rows}: the frame changed across the menu"
    );
}

#[test]
fn the_slash_menu_during_a_reply_keeps_the_held_rows_and_leaves_the_frame_as_it_was() {
    filter_the_slash_menu_during_a_reply("", 30, 3);
    filter_the_slash_menu_during_a_reply(&history(12), 30, HISTORY_STEPS + 3);
    filter_the_slash_menu_during_a_reply(&history(12), 16, HISTORY_STEPS + 3);
    filter_the_slash_menu_during_a_reply(&history(12), 12, HISTORY_STEPS + 3);
}
