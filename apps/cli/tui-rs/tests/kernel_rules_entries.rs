#![cfg(feature = "kernel")]

mod kernel_support;

use std::path::PathBuf;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::Effect;
use metacodes_tui::app::UiState;
use metacodes_tui::app::preview;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::real::RealKernel;
use metacodes_tui::transcript::CellKind;

const FORK_SENTINEL: &str = "FORK_SKILL_RULES_SENTINEL";
const RULES_ENTRIES: &str = "the fork Skill and Teamwork project rules checks";

fn workspace_hash(sandbox: &kernel_support::Sandbox) -> String {
    metacodes_tui::kernel::lean_wait::session_cwd_hash(
        sandbox.workspace.to_str().expect("utf-8 workspace"),
    )
}

fn state_project(sandbox: &kernel_support::Sandbox) -> PathBuf {
    sandbox.state.join("projects").join(workspace_hash(sandbox))
}

fn rules_text(sandbox: &kernel_support::Sandbox) -> String {
    format!(
        "{}/projects/{}/project-rules",
        metacodes_tui::kernel::without_verbatim(sandbox.state.clone()).display(),
        workspace_hash(sandbox)
    )
}

fn activate_rules(sandbox: &kernel_support::Sandbox) -> String {
    let rules = state_project(sandbox).join("project-rules");
    std::fs::create_dir_all(&rules).unwrap();
    std::fs::write(rules.join("active.json"), "{\"fixture\":true}\n").unwrap();
    rules_text(sandbox)
}

#[cfg(unix)]
struct Unreadable(PathBuf);

#[cfg(unix)]
impl Unreadable {
    fn new(dir: PathBuf) -> Self {
        use std::os::unix::fs::PermissionsExt;
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o000)).unwrap();
        Unreadable(dir)
    }
}

#[cfg(unix)]
impl Drop for Unreadable {
    fn drop(&mut self) {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&self.0, std::fs::Permissions::from_mode(0o700));
    }
}

struct ForkRun {
    end: RunEnd,
    requests: usize,
    sent: String,
}

fn run_fork_skill<H>(prepare: impl FnOnce(&kernel_support::Sandbox) -> Option<H>) -> ForkRun {
    let sandbox = kernel_support::sandbox();
    let skill = sandbox.workspace.join(".claude/skills/forked");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(
        skill.join("SKILL.md"),
        format!(
            "---\nname: forked\ndescription: Runs apart\ncontext: fork\n---\n{FORK_SENTINEL}\n"
        ),
    )
    .unwrap();
    let provider = MockProvider::start(vec![
        Step::Text("the forked child answered".into()),
        Step::Text("the parent summed it up".into()),
    ]);
    let (sink, mut inbox) = kernel_support::channel_sink();
    let mut kernel =
        RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
    let mut info = kernel.session_info();
    info.cwd = sandbox.workspace.display().to_string();
    let mut state = UiState::new(info, 100, 30);
    state.state_root = kernel.state_root();
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let request = metacodes_tui::app::skills::catalog_request(
        &state.info.cwd,
        home.as_deref(),
        state.state_root.as_deref(),
    )
    .expect("catalog request");
    let json = match kernel.call(&Call::Json(Slot::SkillBind, request)) {
        Ok(Reply::Json(json)) => json,
        other => panic!("skill bind: {other:?}"),
    };
    metacodes_tui::app::skills::adopt_bound(&mut state, &json);
    assert!(
        state
            .skill_catalog
            .as_ref()
            .and_then(|c| c.find("forked"))
            .is_some(),
        "{json}"
    );
    let held = prepare(&sandbox);
    let now = state.clock;
    let effects = metacodes_tui::app::submit(&mut state, "/forked".into());
    let ask = effects
        .into_iter()
        .find_map(|e| match e {
            Effect::Kernel(ask) => Some(ask),
            _ => None,
        })
        .expect("a skill run");
    let event = metacodes_tui::app::calls::perform(&mut kernel, ask);
    metacodes_tui::app::dispatch(&mut state, event, now);
    let ended = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
    drop(held);
    let KernelMsg::RunEnded(end) = ended else {
        unreachable!()
    };
    assert_eq!(
        kernel_support::last_constraints(&kernel),
        kernel_support::skill_constraints()
    );
    let bodies = provider.bodies();
    ForkRun {
        end,
        requests: bodies.len(),
        sent: bodies
            .iter()
            .map(|b| b.to_string())
            .collect::<Vec<_>>()
            .join("\n"),
    }
}

#[test]
fn a_fork_skill_runs_when_the_project_has_no_active_rules() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), RULES_ENTRIES) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let run = run_fork_skill(|_| None::<()>);
        assert_eq!(run.end.outcome, RunOutcome::Completed, "{:?}", run.end);
        assert!(run.requests >= 1);
        assert!(run.sent.contains(FORK_SENTINEL), "{}", run.sent);
    });
}

#[test]
fn a_fork_skill_is_refused_under_active_project_rules_and_the_refusal_names_them() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), RULES_ENTRIES) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let mut rules = String::new();
        let run = run_fork_skill(|sandbox| {
            rules = activate_rules(sandbox);
            None::<()>
        });
        assert_eq!(run.end.outcome, RunOutcome::Failed, "{:?}", run.end);
        let error = run.end.error.unwrap_or_default();
        assert!(
            error.contains("ProjectRulesUnsupportedForIsolatedRun"),
            "{error}"
        );
        assert!(error.contains(&rules), "{error}");
        assert_eq!(run.requests, 0, "{}", run.sent);
    });
}

#[cfg(unix)]
#[test]
fn a_fork_skill_is_refused_when_the_rules_lookup_cannot_check_a_location() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), RULES_ENTRIES) {
        return;
    }
    if unsafe { libc::geteuid() } == 0 {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let mut unchecked = String::new();
        let run = run_fork_skill(|sandbox| {
            let project = state_project(sandbox);
            unchecked = rules_text(sandbox);
            Some(Unreadable::new(project))
        });
        assert_eq!(run.end.outcome, RunOutcome::Failed, "{:?}", run.end);
        let error = run.end.error.unwrap_or_default();
        assert!(error.contains("cannot check"), "{error}");
        assert!(error.contains(&unchecked), "{error}");
        assert_eq!(run.requests, 0, "{}", run.sent);
    });
}

fn pump(state: &mut UiState, kernel: &mut RealKernel, mut effects: Vec<Effect>) {
    while let Some(effect) = effects.pop() {
        if let Effect::Kernel(ask) = effect {
            let event = metacodes_tui::app::calls::perform(kernel, ask);
            let now = state.clock;
            effects.extend(metacodes_tui::app::dispatch(state, event, now));
        }
    }
}

fn teamwork_kernel(
    sandbox: &kernel_support::Sandbox,
) -> (RealKernel, UiState, MockProvider, kernel_support::Inbox) {
    let provider = MockProvider::start(vec![]);
    let (sink, inbox) = kernel_support::channel_sink();
    let mut cfg = kernel_support::config(sandbox, &provider);
    cfg.preview = preview::TEAMWORK;
    let kernel = RealKernel::start(cfg, sink).expect("start");
    let mut info = kernel.session_info();
    info.cwd = sandbox.workspace.display().to_string();
    let mut state = UiState::new(info, 100, 30);
    state.state_root = kernel.state_root();
    state.preview = preview::TEAMWORK;
    (kernel, state, provider, inbox)
}

fn last_cell(state: &UiState) -> (CellKind, String) {
    let cell = state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

#[test]
fn teamwork_refuses_to_start_under_active_project_rules_from_the_interview_entry() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), RULES_ENTRIES) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let (mut kernel, mut state, provider, mut inbox) = teamwork_kernel(&sandbox);
        let rules = activate_rules(&sandbox);
        let fx = metacodes_tui::commands::dispatch(&mut state, "/teamwork tidy the tree").unwrap();
        pump(&mut state, &mut kernel, fx);
        let (kind, text) = last_cell(&state);
        assert_eq!(kind, CellKind::ResultDanger, "{text}");
        assert!(
            text.contains("ProjectRulesUnsupportedForTeamwork"),
            "{text}"
        );
        assert!(text.contains(&rules), "{text}");
        assert!(state.teamwork.is_none());
        assert!(provider.bodies().is_empty());

        let started = kernel.call(&Call::Json(
            Slot::TeamworkStart,
            r#"{"run_id":"run-none","decision":"approve"}"#.into(),
        ));
        let detail = format!("{started:?}");
        assert!(
            detail.contains("ProjectRulesUnsupportedForTeamwork"),
            "{detail}"
        );
        kernel
            .call(&Call::TeamworkInterview(r#"{"run_id":"run-none"}"#.into()))
            .expect("the interview call is accepted and answers on its thread");
        let interviewed = inbox.wait_for(|m| matches!(m, KernelMsg::TeamworkInterviewed(_)));
        let KernelMsg::TeamworkInterviewed(result) = interviewed else {
            unreachable!()
        };
        let refusal = result.expect_err("the interview is refused");
        assert!(
            refusal.contains("ProjectRulesUnsupportedForTeamwork"),
            "{refusal}"
        );
    });
}

#[cfg(unix)]
#[test]
fn teamwork_refuses_to_start_when_the_rules_lookup_cannot_check_a_location() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), RULES_ENTRIES) {
        return;
    }
    if unsafe { libc::geteuid() } == 0 {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let (mut kernel, mut state, _provider, _inbox) = teamwork_kernel(&sandbox);
        let project = state_project(&sandbox);
        let unchecked = rules_text(&sandbox);
        let held = Unreadable::new(project);
        let fx = metacodes_tui::commands::dispatch(&mut state, "/teamwork tidy the tree").unwrap();
        pump(&mut state, &mut kernel, fx);
        drop(held);
        let (kind, text) = last_cell(&state);
        assert_eq!(kind, CellKind::ResultDanger, "{text}");
        assert!(text.contains("cannot check"), "{text}");
        assert!(text.contains(&unchecked), "{text}");
        assert!(state.teamwork.is_none());
    });
}
