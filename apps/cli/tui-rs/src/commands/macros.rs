use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMIT_PROMPT: &str = r#"Please help create a git commit for the current working tree.

Steps you should follow:
  1) Run `git status` and `git diff --stat` (via the Bash tool) to see what changed.
  2) Run `git log -n 5 --oneline` to match the project's commit style.
  3) Draft a concise, conventional commit message summarising the WHY of the change.
  4) Stage the intended files with `git add <path> ...` (do NOT use `git add -A`; skip secrets).
  5) Run `git commit -m "..."`.
  6) Show `git status` at the end to confirm.

Do NOT push. If the diff is empty, say so and stop."#;

pub const REVIEW_PROMPT: &str = r#"Please review the current change set (unstaged + staged diff against HEAD).

Steps:
  1) Run `git diff HEAD` (via Bash) to see all pending changes.
  2) Identify bugs, edge cases, missing error handling, broken invariants, style issues.
  3) Group findings by severity: blockers → warnings → nits.
  4) Quote the specific lines you are commenting on.
  5) End with a one-line verdict: ready to merge / needs fixes."#;

pub const INIT_PROMPT: &str = r#"Please analyze this codebase and create a CLAUDE.md file in the repository root, which will be
provided to future Claude Code sessions as project memory.

What to do:
  1) Explore the codebase (use Bash to find files and search code, then Read the relevant lines) to
     understand: build & test & lint commands, the high-level architecture, key modules and how they
     fit together, and any non-obvious conventions.
  2) If a CLAUDE.md already exists, improve it rather than overwrite — preserve anything still correct.
  3) Also incorporate any existing rules files if present (e.g. .cursorrules, .github/copilot-instructions.md)
     and useful pointers from README.
  4) Write CLAUDE.md with the Write tool. Begin the file with this exact header:

     # CLAUDE.md

     This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Keep it concise and high-signal: commands a developer actually runs, the architecture a newcomer needs,
and conventions that are NOT obvious from reading a single file. Do not pad it with restated source code."#;

pub const COMMIT: Command = Command {
    name: "commit",
    description: "Ask the model to create a git commit",
    takes_args: false,
    run: commit,
    during_reply: super::after_reply,
};

pub const REVIEW: Command = Command {
    name: "review",
    description: "Ask the model to review the current diff",
    takes_args: false,
    run: review,
    during_reply: super::after_reply,
};

pub const INIT: Command = Command {
    name: "init",
    description: "Ask the model to write CLAUDE.md for this codebase",
    takes_args: false,
    run: init,
    during_reply: super::after_reply,
};

pub fn command_for(prompt: &str) -> Option<&'static str> {
    [
        (COMMIT_PROMPT, "/commit"),
        (REVIEW_PROMPT, "/review"),
        (INIT_PROMPT, "/init"),
    ]
    .into_iter()
    .find(|(p, _)| *p == prompt)
    .map(|(_, c)| c)
}

fn submit(state: &mut UiState, prompt: &str) -> Vec<Effect> {
    state.start_generating();
    vec![Effect::RunMacro(prompt.to_string()), Effect::RedrawNow]
}

fn commit(state: &mut UiState, _args: &str) -> Vec<Effect> {
    submit(state, COMMIT_PROMPT)
}

fn review(state: &mut UiState, _args: &str) -> Vec<Effect> {
    submit(state, REVIEW_PROMPT)
}

fn init(state: &mut UiState, _args: &str) -> Vec<Effect> {
    submit(state, INIT_PROMPT)
}
