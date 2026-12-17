use std::path::Path;
use std::path::PathBuf;

use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;
use crate::path_style::PathStyle;

pub const COMMAND: Command = Command {
    name: "add-dir",
    description: "Add a working directory",
    takes_args: true,
    run,
    during_reply: super::now_without_args,
};

pub fn expand_home(dir: &str, home: Option<&Path>, style: PathStyle) -> PathBuf {
    let rest = dir
        .strip_prefix("~/")
        .or_else(|| style.windows_tilde_rest(dir));
    match (rest, home) {
        (Some(rest), Some(home)) => home.join(rest),
        _ => Path::new(dir).to_path_buf(),
    }
}

pub fn resolve(cwd: &str, dir: &str) -> String {
    let home = crate::kernel::home_dir();
    let expanded = expand_home(dir, home.as_deref(), PathStyle::HOST);
    let absolute = if expanded.is_absolute() {
        expanded
    } else {
        Path::new(cwd).join(expanded)
    };
    crate::kernel::real_path(&absolute)
        .unwrap_or_else(|_| crate::kernel::without_verbatim(absolute))
        .display()
        .to_string()
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args.is_empty() {
        state.push_result("Usage: /add-dir <path>");
        return vec![Effect::Redraw];
    }
    let mut dirs = state.additional_dirs.clone();
    let path = resolve(&state.info.cwd, args);
    if !dirs.contains(&path) {
        dirs.push(path);
    }
    let request = serde_json::json!({ "directories": dirs }).to_string();
    vec![reports::ask(
        Purpose::AddDir(args.to_string()),
        Slot::SetAdditionalDirectories,
        request,
    )]
}
