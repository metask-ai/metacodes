use std::time::Duration;

use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;

use super::theme;
use crate::app::AgentJob;
use crate::app::TaskRow;
use crate::app::UiState;
use crate::text::truncate_to_width;

pub const MAX_AGENTS_SHOWN: usize = 3;
pub const BACKGROUND_HINT_AFTER: Duration = Duration::from_millis(2000);
const PANEL_RESERVED_ROWS: u16 = 8;
const PANEL_MAX_ROWS: u16 = 12;

pub fn budget(rows: u16) -> usize {
    if rows > PANEL_RESERVED_ROWS {
        (rows - PANEL_RESERVED_ROWS).min(PANEL_MAX_ROWS) as usize
    } else {
        0
    }
}

pub fn lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    let budget = budget(state.height);
    if budget == 0 {
        return Vec::new();
    }
    let mut out: Vec<Line<'static>> = agent_tree(state).into_iter().take(budget).collect();
    if out.len() < budget {
        out.extend(task_list(state, width, budget - out.len()));
    }
    out
}

fn plural(n: u64) -> &'static str {
    if n == 1 { "" } else { "s" }
}

pub fn format_tokens(n: u64) -> String {
    if n < 1000 {
        n.to_string()
    } else {
        format!("{:.1}k", n as f64 / 1000.0)
    }
}

pub fn agent_tree(state: &UiState) -> Vec<Line<'static>> {
    let jobs = &state.agents;
    if jobs.is_empty() {
        return Vec::new();
    }
    let running: Vec<&AgentJob> = jobs.iter().filter(|j| j.running()).collect();
    let mut out = Vec::new();
    let title = if running.is_empty() {
        format!(
            "{} subagent{} finished",
            jobs.len(),
            plural(jobs.len() as u64)
        )
    } else {
        let kind = &running[0].agent_type;
        let same = running.iter().all(|j| &j.agent_type == kind);
        let n = running.len() as u64;
        if same && !kind.is_empty() {
            format!("Running {n} {kind} agent{}…", plural(n))
        } else {
            format!("Running {n} agent{}…", plural(n))
        }
    };
    out.push(Line::from(vec![
        Span::styled("⏺", theme::accent()),
        Span::raw(format!(" {title}")),
    ]));
    let shown = jobs.len().min(MAX_AGENTS_SHOWN);
    for (idx, job) in jobs[..shown].iter().enumerate() {
        let last = idx == shown - 1 && jobs.len() <= MAX_AGENTS_SHOWN;
        out.extend(job_lines(job, last));
    }
    if jobs.len() > MAX_AGENTS_SHOWN {
        out.push(Line::from(vec![
            Span::raw("   "),
            Span::styled(
                format!("… +{} more", jobs.len() - MAX_AGENTS_SHOWN),
                theme::dim(),
            ),
        ]));
    }
    if let Some(first) = running.iter().map(|j| j.started).min()
        && state.clock.saturating_duration_since(first) >= BACKGROUND_HINT_AFTER
    {
        let hint = if state.in_tmux {
            "(ctrl+b ctrl+b to run in background)"
        } else {
            "(ctrl+b to run in background)"
        };
        out.push(Line::from(vec![
            Span::raw("     "),
            Span::styled(hint, theme::dim()),
        ]));
    }
    out
}

fn job_lines(job: &AgentJob, last: bool) -> [Line<'static>; 2] {
    let status = match job.state.as_str() {
        "running" => theme::accent(),
        "done" => theme::success(),
        "failed" => theme::danger(),
        "killed" => theme::warn(),
        _ => Style::default(),
    };
    let calls = job.tool_calls as u64;
    let mut meta = format!(" · {calls} tool use{}", plural(calls));
    if calls > 0 && job.tokens > 0 {
        meta.push_str(&format!(" · {} tokens", format_tokens(job.tokens)));
    }
    let action = if job.running() {
        "Initializing…"
    } else {
        "Done"
    };
    [
        Line::from(vec![
            Span::raw("   "),
            Span::styled(if last { "└" } else { "├" }, theme::dim()),
            Span::raw(" "),
            Span::styled(job.desc.clone(), status),
            Span::styled(meta, theme::dim()),
        ]),
        Line::from(vec![
            Span::raw("   "),
            Span::styled(
                format!("{}  ⎿ {action}", if last { " " } else { "│" }),
                theme::dim(),
            ),
        ]),
    ]
}

fn pick_rows(tasks: &[TaskRow], now: std::time::Instant, cap: usize) -> Vec<usize> {
    let mut picked: Vec<usize> = Vec::new();
    while picked.len() < cap {
        let best = tasks
            .iter()
            .enumerate()
            .filter(|(i, t)| t.entry.status == "in_progress" && !picked.contains(i))
            .max_by_key(|(i, t)| (t.entry.claim_seq, *i))
            .map(|(i, _)| i);
        match best {
            Some(i) => picked.push(i),
            None => break,
        }
    }
    for (i, t) in tasks.iter().enumerate() {
        if picked.len() == cap {
            break;
        }
        if t.entry.status == "pending" {
            picked.push(i);
        }
    }
    while picked.len() < cap {
        let best = tasks
            .iter()
            .enumerate()
            .filter(|(i, t)| t.entry.status == "completed" && t.visible(now) && !picked.contains(i))
            .max_by_key(|(i, t)| (t.done_at, std::cmp::Reverse(*i)))
            .map(|(i, _)| i);
        match best {
            Some(i) => picked.push(i),
            None => break,
        }
    }
    picked.sort_unstable();
    picked
}

pub fn task_list(state: &UiState, width: u16, max_lines: usize) -> Vec<Line<'static>> {
    if max_lines == 0 || !state.task_list_visible {
        return Vec::new();
    }
    let now = state.clock;
    let visible = state.tasks.iter().filter(|t| t.visible(now)).count();
    if visible == 0 {
        return Vec::new();
    }
    let cap = if visible <= max_lines {
        visible
    } else if max_lines >= 2 {
        max_lines - 1
    } else {
        1
    };
    let rows = pick_rows(&state.tasks, now, cap);
    let max_w = if width > 6 { width as usize - 6 } else { 8 };
    let mut out = Vec::new();
    for i in &rows {
        let entry = &state.tasks[*i].entry;
        let unicode = state.theme.unicode();
        let (icon, style) = match entry.status.as_str() {
            "in_progress" => (if unicode { "◼" } else { "[*]" }, theme::warn()),
            "pending" => (if unicode { "◻" } else { "[ ]" }, theme::dim()),
            "completed" => (if unicode { "✓" } else { "[x]" }, theme::success()),
            _ => ("", theme::dim()),
        };
        let label = entry
            .active_form
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or(&entry.subject);
        let shown = truncate_to_width(label, max_w);
        let tail = if shown.len() < label.len() { "…" } else { "" };
        out.push(Line::from(vec![
            Span::raw("  "),
            Span::styled(icon, style),
            Span::raw(format!(" {shown}{tail}")),
        ]));
    }
    if visible > rows.len() && out.len() < max_lines {
        out.push(Line::from(vec![
            Span::raw("  "),
            Span::styled(format!("… +{} more", visible - rows.len()), theme::dim()),
        ]));
    }
    out
}
