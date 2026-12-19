use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use metacodes_tui::app::run::RunOptions;
use metacodes_tui::app::run::run;
use metacodes_tui::app::settings::CliPermissions;
use metacodes_tui::kernel::RequestOverrides;
use metacodes_tui::kernel::fake::FakeKernel;
use metacodes_tui::kernel::fake::Pace;
use metacodes_tui::kernel::fake::Script;
use metacodes_tui::kernel::protections::StallGate;
use metacodes_tui::route::OpenAiProtocol;
use metacodes_tui::route::Secret;
use metacodes_tui::route::credentials::AuthPrecedence;
use metacodes_tui::route::start::Flags;
use metacodes_tui::term::newline::Newline;
use metacodes_tui::zig_interface;
use metacodes_tui::zig_interface::HandBack;

const USAGE: &str = "usage: metacodes-tui [--provider <id>] [--channel <id>] [--offer <id>] [--preset <name>] [--model <name>] [--base-url <url>] [--api-key <key>] [--reasoning-effort <level>] [--temperature <n>] [--top-p <n>] [--max-tokens <n>] [--openai-protocol chat_completions|responses] [--auth-precedence api-key-first|oauth-first] [--permission <mode>] [--settings <file>] [--allowedTools <rules>] [--disallowedTools <rules>] [--add-dir <dir>] [--state-dir <dir>] [--sessions-dir <dir>] [--resume <session id>] [--stall-gate | --stall-gate-observe | --no-stall-gate] [--preview | --no-preview | --preview=<list> | --no-preview=<list>] [--no-kitty] [--no-theme] [--verbose]
       metacodes-tui --version
       metacodes-tui (--demo | --fake-script <file>) [--pace manual|instant|auto:<ms>] [--state-dir <dir>]";

const STRICT_MODES: [&str; 12] = [
    "default",
    "acceptEdits",
    "auto",
    "dontAsk",
    "bypassPermissions",
    "accept_edits",
    "dont_ask",
    "bypass_permissions",
    "prompt",
    "bypass",
    "full_access",
    "full-access",
];

const EFFORTS: [&str; 9] = [
    "none", "off", "minimal", "low", "medium", "med", "high", "xhigh", "max",
];

#[derive(Default)]
struct Args {
    demo: bool,
    script_path: Option<String>,
    pace: Option<Pace>,
    probe_kitty: bool,
    verbose: bool,
    no_theme: bool,
    flags: Flags,
    state_dir: Option<String>,
    sessions_dir: Option<String>,
    permission_mode: Option<String>,
    resume: Option<String>,
    permissions: CliPermissions,
    add_dirs: Vec<String>,
    request: RequestOverrides,
    show_version: bool,
    preview: metacodes_tui::app::preview::Setting,
    stall_gate: StallGate,
}

enum Parsed {
    Run(Box<Args>),
    Help,
    Refused(String),
    Unsupported(String),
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

fn normalized_effort(value: &str) -> Option<&'static str> {
    let lower = value.to_ascii_lowercase();
    let found = EFFORTS.iter().find(|e| **e == lower)?;
    Some(match *found {
        "off" => "none",
        "med" => "medium",
        other => other,
    })
}

fn parse(argv: Vec<String>) -> Parsed {
    let mut a = Args {
        probe_kitty: true,
        ..Args::default()
    };
    let mut args = argv.into_iter();
    while let Some(arg) = args.next() {
        match a.preview.apply_arg(&arg) {
            Ok(true) => continue,
            Ok(false) => {}
            Err(_) => return Parsed::Refused(format!("unknown preview feature in '{arg}'")),
        }
        if let Some(setting) = StallGate::from_flag(&arg) {
            a.stall_gate = setting;
            continue;
        }
        if let Some(value) = arg.strip_prefix("--state-dir=") {
            if value.is_empty() {
                return Parsed::Refused("empty value for --state-dir".into());
            }
            a.state_dir = Some(value.to_string());
            continue;
        }
        if let Some(value) = arg.strip_prefix("--sessions-dir=") {
            if value.is_empty() {
                return Parsed::Refused("empty value for --sessions-dir".into());
            }
            a.sessions_dir = Some(value.to_string());
            continue;
        }
        let missing = || Parsed::Refused(format!("missing value for {arg}"));
        match arg.as_str() {
            "-h" | "--help" => return Parsed::Help,
            "--version" => a.show_version = true,
            "--temperature" | "--top-p" | "--max-tokens" => {
                let Some(v) = args.next() else {
                    return missing();
                };
                let invalid = || Parsed::Refused(format!("invalid value '{v}' for {arg}"));
                match arg.as_str() {
                    "--temperature" => match v.parse::<f32>() {
                        Ok(n) => a.request.temperature = Some(n),
                        Err(_) => return invalid(),
                    },
                    "--top-p" => match v.parse::<f32>() {
                        Ok(n) => a.request.top_p = Some(n),
                        Err(_) => return invalid(),
                    },
                    _ => match v.parse::<u32>() {
                        Ok(n) => a.request.max_tokens = Some(n),
                        Err(_) => return invalid(),
                    },
                }
            }
            "--demo" => a.demo = true,
            "--fake-script" | "--demo-script" => match args.next() {
                Some(path) => a.script_path = Some(path),
                None => return missing(),
            },
            "--pace" => match args.next().as_deref().and_then(parse_pace) {
                Some(p) => a.pace = Some(p),
                None => return Parsed::Refused("invalid value for --pace".into()),
            },
            "--no-kitty" => a.probe_kitty = false,
            "--verbose" => a.verbose = true,
            "--no-theme" => a.no_theme = true,
            "--model" | "--base-url" | "--api-key" => {
                let Some(v) = args.next() else {
                    return missing();
                };
                match arg.as_str() {
                    "--model" => a.flags.model = Some(v),
                    "--base-url" => a.flags.base_url = Some(v),
                    _ => a.flags.api_key = Some(Secret::new(v)),
                }
            }
            "--provider" | "--channel" | "--offer" | "--preset" => {
                let Some(v) = args.next() else {
                    return missing();
                };
                let slot = match arg.as_str() {
                    "--provider" => &mut a.flags.provider,
                    "--channel" => &mut a.flags.channel,
                    "--offer" => &mut a.flags.offer,
                    _ => &mut a.flags.preset,
                };
                *slot = Some(v);
            }
            "--openai-protocol" => {
                let Some(v) = args.next() else {
                    return missing();
                };
                match OpenAiProtocol::parse(&v) {
                    Some(protocol) => a.flags.openai_protocol = Some(protocol),
                    None => {
                        return Parsed::Refused(format!(
                            "invalid value '{v}' for --openai-protocol (chat|chat_completions|responses)"
                        ));
                    }
                }
            }
            "--auth-precedence" => {
                let Some(v) = args.next() else {
                    return missing();
                };
                match AuthPrecedence::parse(&v) {
                    Some(precedence) => a.flags.auth_precedence = Some(precedence),
                    None => {
                        return Parsed::Refused(format!(
                            "invalid value '{v}' for --auth-precedence (api-key-first|oauth-first)"
                        ));
                    }
                }
            }
            "--reasoning-effort" | "--thinking" => {
                let Some(v) = args.next() else {
                    return missing();
                };
                match normalized_effort(&v) {
                    Some(level) => a.flags.reasoning_effort = Some(level.to_string()),
                    None => return Parsed::Refused(format!("invalid value '{v}' for {arg}")),
                }
            }
            "--permission" | "--permission-mode" => {
                let Some(v) = args.next() else {
                    return missing();
                };
                if !STRICT_MODES.contains(&v.as_str()) {
                    return Parsed::Refused(format!("invalid permission mode '{v}'"));
                }
                a.permission_mode = Some(v);
            }
            "--settings" => match args.next() {
                Some(v) => a.permissions.settings = Some(PathBuf::from(v)),
                None => return missing(),
            },
            "--allowedTools" | "--allowed-tools" => match args.next() {
                Some(v) => a.permissions.add_allowed(&v),
                None => return missing(),
            },
            "--disallowedTools" | "--disallowed-tools" => match args.next() {
                Some(v) => a.permissions.add_disallowed(&v),
                None => return missing(),
            },
            "--add-dir" => match args.next() {
                Some(v) => a.add_dirs.push(v),
                None => return missing(),
            },
            "--state-dir" => match args.next() {
                Some(v) if v.is_empty() => {
                    return Parsed::Refused("empty value for --state-dir".into());
                }
                Some(v) => a.state_dir = Some(v),
                None => return missing(),
            },
            "--sessions-dir" => match args.next() {
                Some(v) if v.is_empty() => {
                    return Parsed::Refused("empty value for --sessions-dir".into());
                }
                Some(v) => a.sessions_dir = Some(v),
                None => return missing(),
            },
            "--resume" => match args.next() {
                Some(v) if !v.is_empty() && !v.starts_with('-') => a.resume = Some(v),
                _ => return Parsed::Refused("missing session id for --resume".into()),
            },
            other => return Parsed::Unsupported(other.to_string()),
        }
    }
    Parsed::Run(Box::new(a))
}

fn parse_os(argv: &[OsString]) -> Parsed {
    match argv
        .iter()
        .map(|arg| arg.to_str().map(str::to_owned))
        .collect::<Option<Vec<String>>>()
    {
        Some(argv) => parse(argv),
        None => Parsed::Unsupported(
            argv.iter()
                .find(|arg| arg.to_str().is_none())
                .map(|arg| arg.to_string_lossy().into_owned())
                .unwrap_or_default(),
        ),
    }
}

fn refuse(why: &str) -> ExitCode {
    eprintln!("error: {why} (use --help to list supported flags)");
    ExitCode::from(2)
}

enum Unsupported<'a> {
    Flag(&'a str),
    Env(&'static str),
}

fn hand_back(unsupported: Unsupported, argv: Vec<OsString>) -> ExitCode {
    let Some(hand_back) = HandBack::from_process(argv) else {
        return match unsupported {
            Unsupported::Flag(flag) => refuse(&format!("unknown flag '{flag}'")),
            Unsupported::Env(name) => {
                eprintln!(
                    "error: metacodes-tui does not read {name}; unset it to start metacodes-tui"
                );
                ExitCode::from(2)
            }
        };
    };
    eprintln!(
        "{}",
        match unsupported {
            Unsupported::Flag(flag) => zig_interface::note(flag),
            Unsupported::Env(name) => zig_interface::env_note(name),
        }
    );
    let err = zig_interface::replace_with(hand_back.command());
    eprintln!("error: cannot start {}: {err}", hand_back.program.display());
    ExitCode::from(2)
}

fn main() -> ExitCode {
    let newline = metacodes_tui::term::newline::take_from_process();
    let recovered = metacodes_tui::app::startup::take_recovered_from_process();
    let argv: Vec<OsString> = std::env::args_os().skip(1).collect();
    let args = match parse_os(&argv) {
        Parsed::Run(args) => args,
        Parsed::Help => {
            println!("{USAGE}");
            return ExitCode::SUCCESS;
        }
        Parsed::Refused(why) => return refuse(&why),
        Parsed::Unsupported(unsupported) => {
            return hand_back(Unsupported::Flag(&unsupported), argv);
        }
    };
    if let Some(name) = zig_interface::zig_only_env(|name| std::env::var_os(name).is_some()) {
        return hand_back(Unsupported::Env(name), argv);
    }
    metacodes_tui::term::console_log::record(|| {
        format!("start version={}", env!("METACODES_VERSION"))
    });
    #[cfg(windows)]
    let _console = metacodes_tui::term::console::begin();
    if args.show_version {
        println!("metacodes {}", env!("METACODES_VERSION"));
        return ExitCode::SUCCESS;
    }
    if let Some(value) = std::env::var_os(metacodes_tui::route::OPENAI_PROTOCOL_ENV) {
        let value = value.to_string_lossy();
        if OpenAiProtocol::parse(&value).is_none() {
            eprintln!(
                "error: invalid {} '{value}'",
                metacodes_tui::route::OPENAI_PROTOCOL_ENV
            );
            return ExitCode::from(2);
        }
    }
    let code = if !args.demo && args.script_path.is_none() {
        run_kernel(*args, newline, recovered)
    } else {
        run_fake(*args, newline, recovered)
    };
    if let Some(sig) = metacodes_tui::term::ended_by() {
        metacodes_tui::term::end_like(sig);
    }
    metacodes_tui::term::console_log::record(|| format!("exit code={code:?}"));
    code
}

fn run_fake(args: Args, newline: Option<Newline>, recovered: Option<String>) -> ExitCode {
    let (script, default_pace) = match &args.script_path {
        Some(path) => match std::fs::read_to_string(path)
            .map_err(|e| e.to_string())
            .and_then(|src| Script::parse(&src))
        {
            Ok(script) => (script, Pace::Manual),
            Err(err) => {
                eprintln!("cannot load fake script {path}: {err}");
                return ExitCode::from(2);
            }
        },
        None => (Script::builtin(), Pace::Auto(Duration::from_millis(400))),
    };
    let pace = args.pace.or(script.pace).unwrap_or(default_pace);
    let auto_interval = match pace {
        Pace::Auto(interval) => Some(interval),
        Pace::Manual | Pace::Instant => None,
    };
    match run(
        RunOptions {
            auto_interval,
            probe_kitty: args.probe_kitty,
            debug_keys: true,
            verbose: args.verbose,
            state_dir: None,
            sessions_dir: None,
            state_root: args.state_dir.as_ref().map(PathBuf::from),
            preview: metacodes_tui::app::preview::resolve(
                args.preview,
                args.state_dir.as_deref().map(std::path::Path::new),
            ),
            no_theme: args.no_theme,
            cli_permissions: args.permissions,
            add_dirs: Vec::new(),
            newline,
            first_choice_allowed: std::io::IsTerminal::is_terminal(&std::io::stdin())
                && std::io::IsTerminal::is_terminal(&std::io::stdout()),
            recovered,
        },
        move |sink| {
            if let Some(wait) = script.startup {
                std::thread::sleep(wait);
            }
            Ok(FakeKernel::new(script, pace, sink))
        },
    ) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("metacodes-tui: {err}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(not(feature = "kernel"))]
fn run_kernel(_: Args, _: Option<Newline>, _: Option<String>) -> ExitCode {
    eprintln!(
        "metacodes-tui: built without the kernel feature; use --demo or --fake-script <file>"
    );
    ExitCode::from(2)
}

#[cfg(feature = "kernel")]
fn run_kernel(args: Args, newline: Option<Newline>, recovered: Option<String>) -> ExitCode {
    use metacodes_tui::kernel::real::RealConfig;
    use metacodes_tui::kernel::real::RealKernel;
    use metacodes_tui::route::credentials::Env;
    use metacodes_tui::route::start::StartInput;

    let workspace = match std::env::current_dir().and_then(|d| metacodes_tui::kernel::real_path(&d))
    {
        Ok(dir) => dir,
        Err(err) => {
            eprintln!("metacodes-tui: cannot resolve the working directory: {err}");
            return ExitCode::FAILURE;
        }
    };
    let hint_state_dir = args.state_dir.clone();
    let hint_sessions_dir = args.sessions_dir.clone();
    let flag = args.state_dir.as_ref().map(|d| workspace.join(d));
    let sessions_flag = args.sessions_dir.as_ref().map(|d| workspace.join(d));
    let exe = std::env::current_exe()
        .ok()
        .and_then(|e| metacodes_tui::kernel::real_path(&e).ok());
    let state_dir = match metacodes_tui::kernel::resolve_state_root(
        flag.as_deref(),
        std::env::var_os(metacodes_tui::kernel::STATE_ENV),
        exe.as_deref(),
        metacodes_tui::kernel::HomeInputs::from_env(),
    ) {
        Ok(dir) => dir,
        Err(err) => {
            eprintln!("{}", err.message());
            return ExitCode::from(2);
        }
    };
    let sessions_dir = match metacodes_tui::kernel::resolve_sessions_root(
        sessions_flag.as_deref(),
        std::env::var_os(metacodes_tui::kernel::SESSIONS_ENV),
    ) {
        Ok(dir) => dir,
        Err(err) => {
            eprintln!("{}", err.message());
            return ExitCode::from(2);
        }
    };
    let add_dirs: Vec<String> = args
        .add_dirs
        .iter()
        .map(|d| metacodes_tui::commands::add_dir::resolve(&workspace.display().to_string(), d))
        .collect();
    let input = StartInput {
        state_root: state_dir.clone(),
        cwd: workspace.clone(),
        flags: args.flags,
        env: Env::process(),
        now: metacodes_tui::route::start::now_seconds(),
    };
    let mut config = RealConfig::startup(state_dir.clone(), workspace, input);
    config.sessions_dir = sessions_dir;
    let places = metacodes_tui::app::settings::PermissionPlaces::discover(
        &config.workspace_root,
        metacodes_tui::kernel::home_dir(),
    )
    .with_cli(args.permissions.clone());
    let startup = places.startup(args.permission_mode.as_deref());
    config.permission_mode = startup.mode.to_string();
    config.bypass_disabled = places.bypass_disabled();
    config.auto_disabled = places.auto_disabled();
    config.startup_notices = startup.notices;
    config.resume_session_id = args.resume;
    config.stall_gate = args.stall_gate;
    config.additional_dirs = add_dirs.clone();
    config.request_overrides = args.request;
    config.permission_rules = places.load();
    config.model_prices = metacodes_tui::app::pricing::load_configured(&config.state_dir);
    config.preview = metacodes_tui::app::preview::resolve(args.preview, Some(&config.state_dir));
    let preview_bits = config.preview;
    config.kernel_log = metacodes_tui::kernel::real::kernel_log(
        args.verbose,
        std::io::IsTerminal::is_terminal(&std::io::stderr()),
    );
    let install = metacodes_tui::kernel::install_dir();
    config.install_layout = install.is_some();
    config.kg_service = metacodes_tui::kernel::real::kg_service(
        std::env::var_os(metacodes_tui::kernel::CLI_BIN_ENV),
        install.as_deref(),
        std::env::var_os("PATH"),
    );
    let refused = std::cell::Cell::new(false);
    let result = run(
        RunOptions {
            auto_interval: None,
            probe_kitty: args.probe_kitty,
            debug_keys: false,
            verbose: args.verbose,
            state_dir: hint_state_dir,
            sessions_dir: hint_sessions_dir,
            state_root: Some(state_dir),
            preview: preview_bits,
            no_theme: args.no_theme,
            cli_permissions: args.permissions,
            add_dirs,
            newline,
            first_choice_allowed: std::io::IsTerminal::is_terminal(&std::io::stdin())
                && std::io::IsTerminal::is_terminal(&std::io::stdout()),
            recovered,
        },
        |sink| {
            RealKernel::start(config, sink).map_err(|e| {
                refused.set(true);
                e.detail.clone()
            })
        },
    );
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) if refused.get() => {
            eprintln!("error: {err}");
            ExitCode::from(2)
        }
        Err(err) => {
            eprintln!("metacodes-tui: {err}");
            ExitCode::FAILURE
        }
    }
}
