use std::process::ExitCode;
use std::time::Duration;

use metacodes_tui::app::run::RunOptions;
use metacodes_tui::app::run::run;
use metacodes_tui::kernel::fake::FakeKernel;
use metacodes_tui::kernel::fake::Pace;
use metacodes_tui::kernel::fake::Script;

const USAGE: &str = "usage: metacodes-tui (--demo | --fake-script <file>) [--pace manual|instant|auto:<ms>] [--no-kitty]";

fn parse_pace(text: &str) -> Option<Pace> {
    match text {
        "manual" => Some(Pace::Manual),
        "instant" => Some(Pace::Instant),
        other => other
            .strip_prefix("auto:")
            .and_then(|ms| ms.parse().ok())
            .map(|ms| Pace::Auto(Duration::from_millis(ms))),
    }
}

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    let mut demo = false;
    let mut script_path = None;
    let mut pace = None;
    let mut probe_kitty = true;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--demo" => demo = true,
            "--fake-script" | "--demo-script" => {
                script_path = args.next();
                if script_path.is_none() {
                    eprintln!("{USAGE}");
                    return ExitCode::from(2);
                }
            }
            "--pace" => match args.next().as_deref().and_then(parse_pace) {
                Some(p) => pace = Some(p),
                None => {
                    eprintln!("{USAGE}");
                    return ExitCode::from(2);
                }
            },
            "--no-kitty" => probe_kitty = false,
            "-h" | "--help" => {
                println!("{USAGE}");
                return ExitCode::SUCCESS;
            }
            other => {
                eprintln!("unknown argument: {other}\n{USAGE}");
                return ExitCode::from(2);
            }
        }
    }
    let (script, default_pace) = match script_path {
        Some(path) => match std::fs::read_to_string(&path)
            .map_err(|e| e.to_string())
            .and_then(|src| Script::parse(&src))
        {
            Ok(script) => (script, Pace::Manual),
            Err(err) => {
                eprintln!("cannot load fake script {path}: {err}");
                return ExitCode::from(2);
            }
        },
        None if demo => (Script::builtin(), Pace::Auto(Duration::from_millis(400))),
        None => {
            eprintln!("{USAGE}");
            return ExitCode::from(2);
        }
    };
    let pace = pace.or(script.pace).unwrap_or(default_pace);
    let auto_interval = match pace {
        Pace::Auto(interval) => Some(interval),
        Pace::Manual | Pace::Instant => None,
    };
    match run(
        RunOptions {
            auto_interval,
            probe_kitty,
            debug_keys: true,
        },
        move |sink| FakeKernel::new(script, pace, sink),
    ) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("metacodes-tui: {err}");
            ExitCode::FAILURE
        }
    }
}
