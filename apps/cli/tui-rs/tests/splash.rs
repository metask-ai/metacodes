mod common;

use std::io::Write;
use std::sync::Arc;
use std::sync::Mutex;
use std::time::Duration;

use common::*;
use metacodes_tui::app::splash_play;
use metacodes_tui::app::splash_play::Clock;
use metacodes_tui::app::splash_play::Outcome;
use metacodes_tui::app::splash_play::Woken;
use metacodes_tui::view::color::ColorCapability;
use metacodes_tui::view::splash::*;
use metacodes_tui::view::theme::Variant;
use ratatui::Terminal;
use ratatui::TerminalOptions;
use ratatui::Viewport;
use ratatui::backend::CrosstermBackend;
use ratatui::layout::Rect;

const STYLE: SplashStyle = SplashStyle {
    mode: ColorMode::Truecolor,
    bg: Background::Dark,
};

#[test]
fn layout_fits_the_wordmark_inside_the_margins_and_leaves_a_spare_row() {
    let mut cols = 40u16;
    while cols <= 320 {
        let mut rows = 4u16;
        while rows <= 80 {
            if let Some(l) = layout_for(cols, rows) {
                assert!(l.scale >= MIN_SCALE && l.scale <= MAX_SCALE);
                assert!(l.rows + 2 <= rows);
                assert!(l.origin_x >= 1.0);
                assert!(l.origin_x + word_width_em() * l.scale <= (cols - 2 + 1) as f32);
                assert!(l.baseline - l.scale >= 1.5);
                assert!(l.baseline <= l.rows as f32 * 2.0 - 1.5);
            }
            rows += 5;
        }
        cols += 7;
    }
    assert!(layout_for(80, 24).is_some());
    assert_eq!(layout_for(300, 60).unwrap().scale, MAX_SCALE);
    assert!(layout_for(60, 40).is_none());
    assert!(layout_for(120, 7).is_none());
}

#[test]
fn every_frame_is_drawn_only_with_the_letters_of_metask_lab() {
    let l = layout_for(100, 30).unwrap();
    let mut sp = Splash::new(l, STYLE, 7);
    let mut t = 0.0f32;
    let mut frame = 0u32;
    let mut lit_frames = 0;
    while t < DURATION {
        sp.advance_to(t);
        sp.compose(t, frame);
        frame += 1;
        let mut lit = 0;
        for ink in sp.cells.iter().flatten() {
            assert!(b"MetaskLb".contains(&ink.ch));
            assert!(ink.tier >= 1 && ink.tier <= TIERS);
            lit += 1;
        }
        if lit > 0 {
            lit_frames += 1;
        }
        t += 0.1;
    }
    assert_eq!(lit_frames, frame);
}

#[test]
fn the_settled_wordmark_ignores_the_seed_and_the_moment_of_the_skip() {
    let l = layout_for(120, 40).unwrap();
    let mut a = Splash::new(l, STYLE, 1);
    let mut b = Splash::new(l, STYLE, 2);
    a.advance_to(0.1);
    a.compose(0.1, 3);
    b.advance_to(1.2);
    b.compose(1.2, 36);
    a.compose_final();
    b.compose_final();
    assert_eq!(a.cells, b.cells);
    assert!(a.cells.iter().flatten().all(|i| !i.italic));
}

#[test]
fn the_settled_wordmark_has_ink_under_the_letters_and_blank_margins() {
    let l = layout_for(120, 40).unwrap();
    let mut sp = Splash::new(l, STYLE, 1);
    sp.compose_final();
    let blank = sp.cells.iter().filter(|c| c.is_none()).count();
    assert!(blank * 3 > sp.cells.len());
    let cols = l.cols as usize;
    for row in 0..l.rows as usize {
        assert!(sp.cells[row * cols].is_none());
        assert!(sp.cells[row * cols + cols - 1].is_none());
    }
    let core = sp
        .cells
        .iter()
        .flatten()
        .filter(|i| i.tier >= TIERS - 1)
        .count();
    assert!(core > 40, "{core}");
}

#[test]
fn in_flight_the_light_is_italic() {
    let l = layout_for(120, 40).unwrap();
    let mut sp = Splash::new(l, STYLE, 11);
    sp.advance_to(0.2);
    sp.compose(0.2, 6);
    assert!(sp.cells.iter().flatten().any(|i| i.italic));
}

#[test]
fn palette_tiers_brighten_on_dark_and_darken_on_light() {
    let luma = |c: [u8; 3]| c[0] as u32 * 299 + c[1] as u32 * 587 + c[2] as u32 * 114;
    for t in 2..=TIERS {
        assert!(luma(tier_rgb(Background::Dark, t)) > luma(tier_rgb(Background::Dark, t - 1)));
        assert!(luma(tier_rgb(Background::Light, t)) < luma(tier_rgb(Background::Light, t - 1)));
    }
    assert!(tier_index(Background::Dark, 1) >= 16);
}

#[test]
fn monochrome_keeps_only_the_bright_letters_without_styles() {
    let l = layout_for(100, 30).unwrap();
    let mut sp = Splash::new(
        l,
        SplashStyle {
            mode: ColorMode::None,
            bg: Background::Dark,
        },
        1,
    );
    sp.compose_final();
    for line in sp.lines() {
        for span in &line.spans {
            assert_eq!(span.style, ratatui::style::Style::default());
        }
    }
    let shown: usize = sp
        .lines()
        .iter()
        .map(|l| l.to_string().chars().filter(|c| *c != ' ').count())
        .sum();
    let lit = sp.cells.iter().flatten().count();
    assert!(shown > 0 && shown < lit);
}

fn gate() -> Gate {
    Gate {
        stdin_tty: true,
        stdout_tty: true,
        env_disabled: false,
        config: None,
        term_dumb: false,
        size: Some((120, 40)),
    }
}

#[test]
fn the_gate_skips_for_each_reason() {
    assert!(decide(gate()).is_ok());
    assert_eq!(
        decide(Gate {
            stdin_tty: false,
            ..gate()
        }),
        Err(Skip::NotATty)
    );
    assert_eq!(
        decide(Gate {
            stdout_tty: false,
            ..gate()
        }),
        Err(Skip::NotATty)
    );
    assert_eq!(
        decide(Gate {
            env_disabled: true,
            ..gate()
        }),
        Err(Skip::DisabledByEnv)
    );
    assert_eq!(
        decide(Gate {
            config: Some(false),
            ..gate()
        }),
        Err(Skip::DisabledByConfig)
    );
    assert!(
        decide(Gate {
            config: Some(true),
            ..gate()
        })
        .is_ok()
    );
    assert_eq!(
        decide(Gate {
            term_dumb: true,
            ..gate()
        }),
        Err(Skip::DumbTerminal)
    );
    assert_eq!(
        decide(Gate {
            size: Some((50, 40)),
            ..gate()
        }),
        Err(Skip::TooSmall)
    );
    assert_eq!(
        decide(Gate {
            size: None,
            ..gate()
        }),
        Err(Skip::TooSmall)
    );
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("config.json"),
        r#"{"startupAnimation": false}"#,
    )
    .unwrap();
    assert_eq!(
        metacodes_tui::view::theme::persisted_startup_animation(dir.path()),
        Some(false)
    );
}

#[test]
fn style_follows_the_theme_and_color_level() {
    assert_eq!(
        style_for(Variant::Monochrome, ColorCapability::Truecolor).mode,
        ColorMode::None
    );
    assert_eq!(
        style_for(Variant::Dark, ColorCapability::Extended256).mode,
        ColorMode::Extended256
    );
    assert_eq!(
        style_for(Variant::Light, ColorCapability::Basic16),
        SplashStyle {
            mode: ColorMode::Basic16,
            bg: Background::Light
        }
    );
    assert_eq!(
        style_for(Variant::Auto, ColorCapability::None).mode,
        ColorMode::None
    );
}

#[derive(Clone, Default)]
struct Sink(Arc<Mutex<Vec<u8>>>);

impl Write for Sink {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

struct FakeClock {
    now: Duration,
    key_at_frame: Option<u32>,
    frames: u32,
    size: (u16, u16),
    resize_at_frame: Option<u32>,
}

impl Clock for FakeClock {
    fn now(&mut self) -> Duration {
        self.now
    }
    fn wait_key(&mut self, until: Duration) -> Woken {
        self.frames += 1;
        self.now = until;
        if Some(self.frames) == self.resize_at_frame {
            self.size = (self.size.0 - 1, self.size.1);
        }
        if Some(self.frames) == self.key_at_frame {
            Woken::Key
        } else {
            Woken::Due
        }
    }
    fn size(&mut self) -> Option<(u16, u16)> {
        Some(self.size)
    }
}

fn clock(key: Option<u32>, resize: Option<u32>) -> FakeClock {
    FakeClock {
        now: Duration::ZERO,
        key_at_frame: key,
        frames: 0,
        size: (100, 30),
        resize_at_frame: resize,
    }
}

fn played(c: &mut FakeClock) -> (Outcome, Option<Vec<String>>, Vec<u8>) {
    let sink = Sink::default();
    let mut term = Terminal::with_options(
        CrosstermBackend::new(sink.clone()),
        TerminalOptions {
            viewport: Viewport::Fixed(Rect::new(0, 0, 100, 30)),
        },
    )
    .unwrap();
    let l = layout_for(100, 30).unwrap();
    let played = splash_play::play(&mut term, l, STYLE, 3, c).unwrap();
    assert_eq!(played.frames, c.frames);
    let bytes = sink.0.lock().unwrap().clone();
    (
        played.outcome,
        played
            .wordmark
            .map(|ls| ls.iter().map(|l| l.to_string()).collect()),
        bytes,
    )
}

#[test]
fn playing_runs_the_frames_and_settles_on_the_wordmark() {
    let mut full = clock(None, None);
    let (outcome, lines, bytes) = played(&mut full);
    assert_eq!(outcome, Outcome::Completed);
    assert_eq!(full.frames, 46);
    assert_eq!(count(&bytes, b"\x1b[?2026h"), 47);
    assert_eq!(count(&bytes, b"\x1b[?2026l"), 47);
    let lines = lines.unwrap();
    let mut parser = vt100::Parser::new(30, 100, 0);
    parser.process(&bytes);
    let screen: Vec<String> = parser
        .screen()
        .rows(0, 100)
        .map(|r| r.trim_end().to_string())
        .collect();
    for (i, line) in lines.iter().enumerate() {
        assert_eq!(&screen[i], line.trim_end());
    }
    let mut skipped = clock(Some(3), None);
    let (outcome, skipped_lines, _) = played(&mut skipped);
    assert_eq!(outcome, Outcome::SkippedByKey);
    assert_eq!(skipped.frames, 3);
    assert_eq!(skipped_lines.unwrap(), lines);
    let mut resized = clock(None, Some(2));
    let (outcome, none, _) = played(&mut resized);
    assert_eq!(outcome, Outcome::Resized);
    assert!(none.is_none());
}

#[test]
fn the_wordmark_stays_above_the_banner_and_a_key_reaches_the_input() {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("demo.script");
    std::fs::write(&script, "user hi\n").unwrap();
    let spec = Spawn {
        program: BIN,
        args: vec![
            "--demo-script".into(),
            script.to_string_lossy().into_owned(),
        ],
        cols: 100,
        rows: 30,
        answers: Answers {
            kitty: false,
            da1: true,
        },
        env: vec![(PLAY_SPLASH.to_string(), "1".to_string())],
    };
    let mut s = Session::start(spec, dir);
    s.wait_for("a splash frame", |s| {
        s.lines()
            .iter()
            .take(10)
            .any(|l| l.chars().any(|c| "MetaskLb".contains(c)))
    });
    s.send(b"x");
    s.wait_for("banner under the wordmark", |s| {
        s.lines().iter().any(|l| l.starts_with("╭─ metacodes v"))
    });
    s.wait_for("the key in the input box", |s| {
        s.draft_lines().iter().any(|l| l.contains('x'))
    });
    let lines = s.lines();
    let banner = lines
        .iter()
        .position(|l| l.starts_with("╭─ metacodes v"))
        .unwrap();
    let rows = layout_for(100, 30).unwrap().rows as usize;
    assert_eq!(banner, rows + 1, "{lines:#?}");
    assert_eq!(lines[rows], "");
    for l in &lines[..rows] {
        assert!(l.chars().all(|c| c == ' ' || "MetaskLb".contains(c)), "{l}");
    }
    assert!(lines[..rows].iter().any(|l| !l.trim().is_empty()));
}

fn starting_with_splash(script: &str) -> Session {
    let (mut spec, dir) = Spawn::demo(script, 100, 30);
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    spec.args.push("--state-dir".into());
    spec.args.push(state.to_string_lossy().into_owned());
    spec.env.push((PLAY_SPLASH.to_string(), "1".to_string()));
    spec.answers = Answers {
        kitty: false,
        da1: true,
    };
    let mut s = Session::start(spec, dir);
    s.wait_for("a splash frame", |s| {
        s.lines()
            .iter()
            .take(10)
            .any(|l| l.chars().any(|c| "MetaskLb".contains(c)))
    });
    s
}

fn nothing_submitted(s: &Session) {
    assert!(
        !s.transcript_rows().iter().any(|l| l.starts_with("❯ ")),
        "{}",
        s.dump()
    );
    assert!(s.status().contains("steps=0;"), "{}", s.status());
    assert!(s.status().ends_with(";input;"), "{}", s.status());
}

#[test]
fn startup_paste_over_4kib_lands_unsubmitted_and_enter_skip_leaves_prompt_empty() {
    let mut s = starting_with_splash("startup 1500\npace manual\nuser never\n");
    let lines: Vec<String> = (0..80)
        .map(|i| format!("pasted line {i:02} {}", "x".repeat(48)))
        .collect();
    let text = lines.join("\n");
    assert!(text.len() > 4096);
    let mut bytes = b"\x1b[200~".to_vec();
    bytes.extend_from_slice(text.as_bytes());
    bytes.extend_from_slice(b"\n\x1b[201~");
    s.send(&bytes);
    s.wait_for("the paste in the input box", |s| {
        s.draft_lines() == ["[Pasted text #1 +80 lines]"]
    });
    s.settle(Duration::from_millis(400));
    assert_eq!(s.draft_lines(), ["[Pasted text #1 +80 lines]"]);
    nothing_submitted(&s);
    let stored = s.dir.path().join("state").join("pastes").join("1.txt");
    assert_eq!(
        std::fs::read_to_string(&stored).unwrap(),
        format!("{text}\n")
    );

    let mut s = starting_with_splash("startup 1500\npace manual\nuser never\n");
    s.send(ENTER);
    s.wait_for("the banner after the skipped splash", |s| {
        s.lines().iter().any(|l| l.starts_with("╭─ metacodes v"))
    });
    s.wait_for("an empty input box", |s| s.draft_lines() == [""]);
    s.settle(Duration::from_millis(400));
    assert_eq!(s.draft_lines(), [""]);
    nothing_submitted(&s);
}
