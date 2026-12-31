use std::ffi::OsString;
use std::io::Write;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use crate::app::run::RunOptions;
use crate::app::run::run;
use crate::app::settings::CliPermissions;
use crate::kernel::RequestOverrides;
use crate::kernel::fake::FakeKernel;
use crate::kernel::fake::Pace;
use crate::kernel::fake::Script;
use crate::kernel::protections::StallGate;
use crate::route::OpenAiProtocol;
use crate::route::Secret;
use crate::route::credentials::AuthPrecedence;
use crate::route::start::Flags;
use crate::term::newline::Newline;

pub const EXIT_OK: i32 = 0;
pub const EXIT_FAILURE: i32 = 1;
pub const EXIT_USAGE: i32 = 2;

const USAGE: &str = "usage: metacodes-tui [--provider <id>] [--channel <id>] [--offer <id>] [--preset <name>] [--model <name>] [--base-url <url>] [--api-key <key>] [--reasoning-effort <level>] [--temperature <n>] [--top-p <n>] [--max-tokens <n>] [--openai-protocol chat_completions|responses] [--auth-precedence api-key-first|oauth-first] [--permission <mode>] [--settings <file>] [--allowedTools <rules>] [--disallowedTools <rules>] [--add-dir <dir>] [--state-dir <dir>] [--sessions-dir <dir>] [--resume [<title>]] [--stall-gate | --stall-gate-observe | --no-stall-gate] [--preview | --no-preview | --preview=<list> | --no-preview=<list>] [--no-kitty] [--no-theme] [--verbose]
       metacodes-tui --version
       metacodes-tui (--demo | --fake-script <file>) [--pace manual|instant|auto:<ms>] [--state-dir <dir>]";

const HEADLESS_ONLY_ENVS: [&str; 3] = [
    "METACODES_API_KEY_FD",
    "METACODES_RECORD_DIR",
    "METACODES_LONG_HORIZON_ARM",
];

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

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LaunchHandoff {
    pub invoked_command: Option<String>,
    pub newline: Option<Newline>,
    pub recovered: Option<String>,
    pub sessions_root: Option<String>,
    pub sandbox_unused: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResumeArg {
    Latest,
    Query(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedResume {
    pub resume: Option<ResumeArg>,
    pub model: Option<String>,
    pub demo: bool,
}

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
    resume: Option<ResumeArg>,
    permissions: CliPermissions,
    add_dirs: Vec<String>,
    request: RequestOverrides,
    show_version: bool,
    preview: crate::app::preview::Setting,
    stall_gate: StallGate,
}

enum Parsed {
    Run(Box<Args>),
    Help,
    Refused(String),
}

pub fn write_stdout(text: &str) {
    let mut out = std::io::stdout().lock();
    let _ = out.write_all(text.as_bytes());
    let _ = out.flush();
}

pub fn write_stderr(text: &str) {
    let mut err = std::io::stderr().lock();
    let _ = err.write_all(text.as_bytes());
    let _ = err.flush();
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
    let mut args = argv.into_iter().peekable();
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
        if let Some(value) = arg.strip_prefix("--resume=") {
            if value.is_empty() {
                return Parsed::Refused("empty value for --resume".into());
            }
            a.resume = Some(ResumeArg::Query(value.to_string()));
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
                        Ok(0) => {
                            return Parsed::Refused(format!(
                                "invalid value '{v}' for {arg}: use 1 or more, or leave the flag out"
                            ));
                        }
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
            "--resume" => match args.peek().map(String::as_str) {
                None => a.resume = Some(ResumeArg::Latest),
                Some("") => {
                    let _ = args.next();
                    return Parsed::Refused("empty value for --resume".into());
                }
                Some(next) if next.starts_with('-') => a.resume = Some(ResumeArg::Latest),
                Some(_) => {
                    if let Some(value) = args.next() {
                        a.resume = Some(ResumeArg::Query(value));
                    }
                }
            },
            other => return Parsed::Refused(format!("unknown flag '{other}'")),
        }
    }
    Parsed::Run(Box::new(a))
}

pub fn parse_resume_summary(argv: Vec<String>) -> Result<ParsedResume, String> {
    match parse(argv) {
        Parsed::Run(args) => Ok(ParsedResume {
            resume: args.resume,
            model: args.flags.model,
            demo: args.demo,
        }),
        Parsed::Help => Err("help".into()),
        Parsed::Refused(why) => Err(why),
    }
}

fn parse_os(argv: Vec<OsString>) -> Parsed {
    let mut text = Vec::with_capacity(argv.len());
    for arg in argv {
        match arg.into_string() {
            Ok(arg) => text.push(arg),
            Err(arg) => {
                return Parsed::Refused(format!(
                    "argument '{}' is not UTF-8",
                    arg.to_string_lossy()
                ));
            }
        }
    }
    parse(text)
}

fn refuse(why: &str) -> i32 {
    write_stderr(&format!(
        "error: {why} (use --help to list supported flags)\n"
    ));
    EXIT_USAGE
}

fn headless_only_env(set: impl Fn(&str) -> bool) -> Option<&'static str> {
    HEADLESS_ONLY_ENVS.into_iter().find(|name| set(name))
}

pub fn run_os_args(argv: Vec<OsString>, handoff: LaunchHandoff) -> i32 {
    run_parsed(parse_os(argv), handoff)
}

pub fn run_args(argv: Vec<String>, handoff: LaunchHandoff) -> i32 {
    run_parsed(parse(argv), handoff)
}

fn run_parsed(parsed: Parsed, handoff: LaunchHandoff) -> i32 {
    let args = match parsed {
        Parsed::Run(args) => args,
        Parsed::Help => {
            write_stdout(&format!("{USAGE}\n"));
            return EXIT_OK;
        }
        Parsed::Refused(why) => return refuse(&why),
    };
    if let Some(name) = headless_only_env(|name| std::env::var_os(name).is_some()) {
        write_stderr(&format!(
            "error: an interactive session does not read {name}; unset it, or pass -p/--print to run headless\n"
        ));
        return EXIT_USAGE;
    }
    crate::term::console_log::record(|| format!("start version={}", env!("METACODES_VERSION")));
    #[cfg(windows)]
    let _console = crate::term::console::begin();
    if args.show_version {
        write_stdout(&format!("metacodes {}\n", env!("METACODES_VERSION")));
        return EXIT_OK;
    }
    if let Some(value) = std::env::var_os(crate::route::OPENAI_PROTOCOL_ENV) {
        let value = value.to_string_lossy();
        if OpenAiProtocol::parse(&value).is_none() {
            write_stderr(&format!(
                "error: invalid {} '{value}'\n",
                crate::route::OPENAI_PROTOCOL_ENV
            ));
            return EXIT_USAGE;
        }
    }
    let code = if !args.demo && args.script_path.is_none() {
        run_kernel(*args, handoff)
    } else {
        run_fake(*args, handoff)
    };
    if let Some(sig) = crate::term::ended_by() {
        crate::term::end_like(sig);
    }
    let exit_code = ExitCode::from(u8::try_from(code).unwrap_or(1));
    crate::term::console_log::record(|| format!("exit code={exit_code:?}"));
    code
}

fn run_fake(args: Args, handoff: LaunchHandoff) -> i32 {
    let (script, default_pace) = match &args.script_path {
        Some(path) => match std::fs::read_to_string(path)
            .map_err(|e| e.to_string())
            .and_then(|src| Script::parse(&src))
        {
            Ok(script) => (script, Pace::Manual),
            Err(err) => {
                write_stderr(&format!("cannot load fake script {path}: {err}\n"));
                return EXIT_USAGE;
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
            preview: crate::app::preview::resolve(
                args.preview,
                args.state_dir.as_deref().map(std::path::Path::new),
            ),
            no_theme: args.no_theme,
            cli_permissions: args.permissions,
            add_dirs: Vec::new(),
            newline: handoff.newline,
            first_choice_allowed: std::io::IsTerminal::is_terminal(&std::io::stdin())
                && std::io::IsTerminal::is_terminal(&std::io::stdout()),
            recovered: handoff.recovered,
        },
        move |sink| {
            if let Some(wait) = script.startup {
                std::thread::sleep(wait);
            }
            let mut kernel = FakeKernel::new(script, pace, sink);
            kernel.open_resume_picker =
                matches!(args.resume, Some(ResumeArg::Latest)) && has_full_screen();
            Ok(kernel)
        },
    ) {
        Ok(()) => EXIT_OK,
        Err(err) => {
            write_stderr(&format!("metacodes-tui: {err}\n"));
            EXIT_FAILURE
        }
    }
}

fn has_full_screen() -> bool {
    crate::app::lines::draws_tui(
        std::io::IsTerminal::is_terminal(&std::io::stdin()),
        std::env::var("TERM").ok().as_deref(),
    )
}

fn refuses_resume(detail: &str) -> bool {
    detail.starts_with("error: --resume:") || detail.starts_with("error: cannot resume session ")
}

const PICK_IN_A_TERMINAL: &str = " Run --resume in a terminal to pick one.";

pub fn start_refusal(detail: &str) -> (String, i32) {
    if refuses_resume(detail) {
        (format!("{detail}\n"), EXIT_FAILURE)
    } else {
        (format!("error: {detail}\n"), EXIT_USAGE)
    }
}

pub fn start_refusal_for(detail: &str, can_fullscreen: bool) -> (String, i32) {
    let detail = if !can_fullscreen && refuses_resume(detail) {
        detail.strip_suffix(PICK_IN_A_TERMINAL).unwrap_or(detail)
    } else {
        detail
    };
    start_refusal(detail)
}

#[cfg(not(feature = "kernel"))]
fn run_kernel(_: Args, _: LaunchHandoff) -> i32 {
    write_stderr(
        "metacodes-tui: built without the kernel feature; use --demo or --fake-script <file>\n",
    );
    EXIT_USAGE
}

#[cfg(feature = "kernel")]
fn run_kernel(args: Args, handoff: LaunchHandoff) -> i32 {
    use crate::kernel::real::RealConfig;
    use crate::kernel::real::RealKernel;
    use crate::route::credentials::Env;
    use crate::route::start::StartInput;

    let workspace = match std::env::current_dir().and_then(|d| crate::kernel::real_path(&d)) {
        Ok(dir) => dir,
        Err(err) => {
            write_stderr(&format!(
                "metacodes-tui: cannot resolve the working directory: {err}\n"
            ));
            return EXIT_FAILURE;
        }
    };
    let hint_state_dir = args.state_dir.clone();
    let hint_sessions_dir = args.sessions_dir.clone();
    let flag = args.state_dir.as_ref().map(|d| workspace.join(d));
    let sessions_flag = args.sessions_dir.as_ref().map(|d| workspace.join(d));
    let exe = std::env::current_exe()
        .ok()
        .and_then(|e| crate::kernel::real_path(&e).ok());
    let home_inputs = crate::kernel::HomeInputs::from_env();
    let state_env = std::env::var_os(crate::kernel::STATE_ENV);
    let state_dir = match crate::kernel::resolve_state_root(
        flag.as_deref(),
        state_env.clone(),
        exe.as_deref(),
        home_inputs.clone(),
    ) {
        Ok(dir) => dir,
        Err(err) => {
            write_stderr(&format!("{}\n", err.message()));
            return EXIT_USAGE;
        }
    };
    let resolved_sessions = match crate::kernel::resolve_sessions_root_with_defaults(
        sessions_flag.as_deref(),
        std::env::var_os(crate::kernel::SESSIONS_ENV),
        std::env::var_os(crate::kernel::METASK_HOME_ENV),
        flag.as_deref(),
        state_env,
        &state_dir,
        home_inputs,
    ) {
        Ok(resolved) => resolved,
        Err(err) => {
            write_stderr(&format!("{}\n", err.message()));
            return EXIT_USAGE;
        }
    };
    let (sessions_dir, sessions_warning) = match handoff.sessions_root {
        Some(decided) => (Some(std::path::PathBuf::from(decided)), None),
        None => crate::kernel::prepare_tui_sessions_dir(resolved_sessions, &state_dir),
    };
    if let Some(warning) = sessions_warning {
        write_stderr(&warning);
    }
    let add_dirs: Vec<String> = args
        .add_dirs
        .iter()
        .map(|d| crate::commands::add_dir::resolve(&workspace.display().to_string(), d))
        .collect();
    let launch_flags = args.flags.clone();
    let input = StartInput {
        state_root: state_dir.clone(),
        cwd: workspace.clone(),
        flags: args.flags,
        env: Env::process(),
        now: crate::route::start::now_seconds(),
    };
    let mut config = RealConfig::startup(state_dir.clone(), workspace, input);
    config.launch = crate::kernel::real::LaunchBlueprint {
        cli_permission_mode: args.permission_mode.clone(),
        cli_permissions: args.permissions.clone(),
        cli_flags: launch_flags,
        cli_add_dirs: add_dirs.clone(),
    };
    config.switches.host_command = Some(crate::kernel::real::invoked_command(
        handoff.invoked_command.map(OsString::from),
        std::env::args_os().next().as_deref(),
    ));
    config.sessions_dir = sessions_dir;
    let places = crate::app::settings::PermissionPlaces::discover(
        &config.workspace_root,
        crate::kernel::home_dir(),
    )
    .with_cli(args.permissions.clone());
    let startup = places.startup(args.permission_mode.as_deref());
    config.permission_mode = startup.mode.to_string();
    config.bypass_disabled = places.bypass_disabled();
    config.auto_disabled = places.auto_disabled();
    config.startup_notices = startup.notices;
    if handoff.sandbox_unused {
        config
            .startup_notices
            .push(crate::app::startup::SANDBOX_UNUSED.to_string());
    }
    let interactive_tty = has_full_screen();
    if handoff.sandbox_unused && !interactive_tty {
        write_stderr(&format!("{}\n", crate::app::startup::SANDBOX_UNUSED));
    }
    match args.resume {
        Some(ResumeArg::Latest) if interactive_tty => {
            config.open_resume_picker = true;
        }
        Some(ResumeArg::Latest) => {
            config.resume_latest = true;
        }
        Some(ResumeArg::Query(query)) => {
            config.resume_session_id = Some(query);
            config.announce_resume = !interactive_tty;
            config.view_when_held = interactive_tty;
            config.pick_when_refused = interactive_tty;
        }
        None => {}
    }
    config.stall_gate = args.stall_gate;
    config.additional_dirs = add_dirs.clone();
    config.request_overrides = args.request;
    config.permission_rules = match places.load_checked() {
        Ok(rules) => rules,
        Err(why) => {
            let (line, code) = start_refusal(&why);
            write_stderr(&line);
            return code;
        }
    };
    config.model_prices = crate::app::pricing::load_configured(&config.state_dir);
    config.preview = crate::app::preview::resolve(args.preview, Some(&config.state_dir));
    let preview_bits = config.preview;
    config.kernel_log = crate::kernel::real::kernel_log(
        args.verbose,
        std::io::IsTerminal::is_terminal(&std::io::stderr()),
    );
    let install = crate::kernel::install_dir();
    config.install_layout = install.is_some();
    config.kg_service = crate::kernel::real::kg_service(
        std::env::var_os(crate::kernel::CLI_BIN_ENV),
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
            newline: handoff.newline,
            first_choice_allowed: std::io::IsTerminal::is_terminal(&std::io::stdin())
                && std::io::IsTerminal::is_terminal(&std::io::stdout()),
            recovered: handoff.recovered,
        },
        |sink| {
            let kernel = RealKernel::start(config, sink).map_err(|e| {
                refused.set(true);
                e.detail.clone()
            })?;
            if let Some(label) = kernel.announced_resume_label() {
                write_stderr(&format!("Resuming: {label}\n"));
            }
            Ok(kernel)
        },
    );
    match result {
        Ok(()) => EXIT_OK,
        Err(err) if refused.get() || refuses_resume(&err.to_string()) => {
            let (line, code) = start_refusal_for(&err.to_string(), interactive_tty);
            write_stderr(&line);
            code
        }
        Err(err) => {
            write_stderr(&format!("metacodes-tui: {err}\n"));
            EXIT_FAILURE
        }
    }
}
