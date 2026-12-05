use std::process::ExitCode;
use std::time::Duration;

use metacodes_tui::app::run::RunOptions;
use metacodes_tui::app::run::run;
use metacodes_tui::demo::Script;

const USAGE: &str = "usage: metacodes-tui --demo [--demo-script <file>] [--no-kitty]";

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    let mut demo = false;
    let mut script_path = None;
    let mut probe_kitty = true;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--demo" => demo = true,
            "--demo-script" => {
                demo = true;
                script_path = args.next();
                if script_path.is_none() {
                    eprintln!("{USAGE}");
                    return ExitCode::from(2);
                }
            }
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
    if !demo {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    }
    let (script, auto_interval) = match script_path {
        Some(path) => match std::fs::read_to_string(&path)
            .map_err(|e| e.to_string())
            .and_then(|src| Script::parse(&src))
        {
            Ok(script) => (script, None),
            Err(err) => {
                eprintln!("cannot load demo script {path}: {err}");
                return ExitCode::from(2);
            }
        },
        None => (Script::builtin(), Some(Duration::from_millis(400))),
    };
    match run(RunOptions {
        script,
        auto_interval,
        probe_kitty,
    }) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("metacodes-tui: {err}");
            ExitCode::FAILURE
        }
    }
}
