use std::process::ExitCode;
use std::time::Duration;

use metacodes_tui::app::run::RunOptions;
use metacodes_tui::app::run::run;
use metacodes_tui::kernel::fake::FakeKernel;
use metacodes_tui::kernel::fake::Pace;
use metacodes_tui::kernel::fake::Script;

const USAGE: &str = "usage: metacodes-tui (--demo | --fake-script <file> | --kernel --base-url <url> --model <name>) [--pace manual|instant|auto:<ms>] [--provider anthropic|openai] [--state-dir <dir>] [--permission-mode <mode>] [--resume <session id>] [--preview | --no-preview | --preview=<list> | --no-preview=<list>] [--no-kitty] [--no-theme] [--verbose]";

#[derive(Default)]
struct KernelArgs {
    enabled: bool,
    base_url: Option<String>,
    model: Option<String>,
    provider: Option<String>,
    state_dir: Option<String>,
    permission_mode: Option<String>,
    resume: Option<String>,
}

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
    let mut verbose = false;
    let mut no_theme = false;
    let mut kernel = KernelArgs::default();
    let mut preview = metacodes_tui::app::preview::Setting::default();
    while let Some(arg) = args.next() {
        match preview.apply_arg(&arg) {
            Ok(true) => continue,
            Ok(false) => {}
            Err(err) => {
                eprintln!("{err}\n{USAGE}");
                return ExitCode::from(2);
            }
        }
        let slot = match arg.as_str() {
            "--base-url" => Some(&mut kernel.base_url),
            "--model" => Some(&mut kernel.model),
            "--provider" => Some(&mut kernel.provider),
            "--state-dir" => Some(&mut kernel.state_dir),
            "--permission-mode" => Some(&mut kernel.permission_mode),
            "--resume" => Some(&mut kernel.resume),
            _ => None,
        };
        if let Some(slot) = slot {
            match args.next() {
                Some(value) => *slot = Some(value),
                None => {
                    eprintln!("{USAGE}");
                    return ExitCode::from(2);
                }
            }
            continue;
        }
        match arg.as_str() {
            "--kernel" => kernel.enabled = true,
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
            "--verbose" => verbose = true,
            "--no-theme" => no_theme = true,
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
    if kernel.enabled {
        return run_kernel(kernel, preview, probe_kitty, verbose, no_theme);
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
            verbose,
            state_dir: None,
            state_root: kernel.state_dir.as_ref().map(std::path::PathBuf::from),
            preview: metacodes_tui::app::preview::resolve(
                preview,
                kernel.state_dir.as_deref().map(std::path::Path::new),
            ),
            no_theme,
        },
        move |sink| Ok(FakeKernel::new(script, pace, sink)),
    ) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("metacodes-tui: {err}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(not(feature = "kernel"))]
fn run_kernel(
    _: KernelArgs,
    _: metacodes_tui::app::preview::Setting,
    _: bool,
    _: bool,
    _: bool,
) -> ExitCode {
    eprintln!("metacodes-tui: built without the kernel feature");
    ExitCode::from(2)
}

#[cfg(feature = "kernel")]
fn run_kernel(
    args: KernelArgs,
    preview: metacodes_tui::app::preview::Setting,
    probe_kitty: bool,
    verbose: bool,
    no_theme: bool,
) -> ExitCode {
    use metacodes_tui::kernel::real::Provider;
    use metacodes_tui::kernel::real::RealConfig;
    use metacodes_tui::kernel::real::RealKernel;

    let (Some(base_url), Some(model)) = (args.base_url, args.model) else {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    };
    let workspace = match std::env::current_dir().and_then(|d| d.canonicalize()) {
        Ok(dir) => dir,
        Err(err) => {
            eprintln!("metacodes-tui: cannot resolve the working directory: {err}");
            return ExitCode::FAILURE;
        }
    };
    let hint_state_dir = args.state_dir.clone();
    let state_dir = match args
        .state_dir
        .map(std::path::PathBuf::from)
        .or_else(|| std::env::var_os("METACODES_HOME").map(std::path::PathBuf::from))
    {
        Some(dir) => dir,
        None => {
            eprintln!("metacodes-tui: --state-dir or METACODES_HOME is required");
            return ExitCode::from(2);
        }
    };
    let state_root = state_dir.clone();
    let mut config = RealConfig::new(state_dir, workspace, base_url, model);
    if let Some(name) = args.provider {
        match Provider::parse(&name) {
            Some(p) => config.provider = p,
            None => {
                eprintln!("metacodes-tui: unknown provider {name}");
                return ExitCode::from(2);
            }
        }
    }
    if let Some(mode) = args.permission_mode {
        config.permission_mode = mode;
    }
    config.resume_session_id = args.resume;
    config.max_turns = metacodes_tui::kernel::real::max_turns_from(
        std::env::var("METACODES_MAX_TURNS").ok().as_deref(),
    );
    config.cost_budget_usd = metacodes_tui::kernel::real::cost_budget_from(
        std::env::var("METACODES_COST_BUDGET").ok().as_deref(),
    );
    config.permission_rules = metacodes_tui::app::settings::PermissionPlaces::discover(
        &config.workspace_root,
        std::env::var_os("HOME").map(std::path::PathBuf::from),
    )
    .load();
    config.api_key = std::env::var("METACODES_TUI_API_KEY").unwrap_or_default();
    config.model_prices = metacodes_tui::app::pricing::load_configured(&config.state_dir);
    config.preview = metacodes_tui::app::preview::resolve(preview, Some(&config.state_dir));
    let preview_bits = config.preview;
    let result = run(
        RunOptions {
            auto_interval: None,
            probe_kitty,
            debug_keys: false,
            verbose,
            state_dir: hint_state_dir,
            state_root: Some(state_root),
            preview: preview_bits,
            no_theme,
        },
        |sink| RealKernel::start(config, sink).map_err(|e| format!("cannot start the kernel: {e}")),
    );
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("metacodes-tui: {err}");
            ExitCode::FAILURE
        }
    }
}
