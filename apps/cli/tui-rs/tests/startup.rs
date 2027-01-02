mod common;

use std::time::Duration;

use common::*;

fn first_frame(answers: Answers) -> Duration {
    let program = std::env::var("TUI_RS_MEASURE_BIN").unwrap_or_else(|_| bin().to_string());
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("demo.script");
    std::fs::write(&path, "user hi\n").unwrap();
    let spec = Spawn {
        program: &program,
        args: vec!["--demo-script".into(), path.to_string_lossy().into_owned()],
        cols: 100,
        rows: 30,
        answers,
        env: Vec::new(),
    };
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.first_frame_at.is_some());
    s.first_frame_at.unwrap()
}

fn median(mut v: Vec<Duration>) -> Duration {
    v.sort();
    v[v.len() / 2]
}

#[test]
fn startup_to_first_frame() {
    let kitty = median(
        (0..5)
            .map(|_| {
                first_frame(Answers {
                    kitty: true,
                    da1: true,
                })
            })
            .collect(),
    );
    let plain = median(
        (0..5)
            .map(|_| {
                first_frame(Answers {
                    kitty: false,
                    da1: true,
                })
            })
            .collect(),
    );
    let silent = first_frame(Answers {
        kitty: false,
        da1: false,
    });
    let report = format!(
        "first frame: kitty terminal {kitty:?}; DA1-only terminal {plain:?}; terminal that answers nothing {silent:?}"
    );
    println!("{report}");
    if let Some(dir) = Session::evidence_dir() {
        let _ = std::fs::write(dir.join("startup.txt"), &report);
    }
    assert!(kitty < Duration::from_secs(1), "{report}");
    assert!(plain < Duration::from_secs(1), "{report}");
    #[cfg(unix)]
    assert!(silent >= Duration::from_millis(300), "{report}");
    assert!(silent < Duration::from_millis(1000), "{report}");
}
