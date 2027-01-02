use std::path::Path;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use serde_json::Value;
use serde_json::json;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkillState {
    On,
    NameOnly,
    UserOnly,
    Off,
}

impl SkillState {
    pub fn next(self) -> Self {
        match self {
            Self::On => Self::NameOnly,
            Self::NameOnly => Self::UserOnly,
            Self::UserOnly => Self::Off,
            Self::Off => Self::On,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::On => "on",
            Self::NameOnly => "name-only",
            Self::UserOnly => "user-only",
            Self::Off => "off",
        }
    }

    pub fn wire(self) -> &'static str {
        match self {
            Self::On => "on",
            Self::NameOnly => "name-only",
            Self::UserOnly => "user-invocable-only",
            Self::Off => "off",
        }
    }

    pub fn parse(text: &str) -> Self {
        match text {
            "name-only" => Self::NameOnly,
            "user-invocable-only" => Self::UserOnly,
            "off" => Self::Off,
            _ => Self::On,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SkillRow {
    pub name: String,
    pub description: String,
    pub scope: String,
    pub user_invocable: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Catalog {
    pub skills: Vec<SkillRow>,
    pub issue_count: usize,
    pub issues: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    List,
    Search,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    None,
    Redraw,
    Done,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SkillsDialog {
    pub catalog: Option<Catalog>,
    pub unbound: Option<String>,
    pub initial: Vec<SkillState>,
    pub current: Vec<SkillState>,
    pub mode: Mode,
    pub query: String,
    pub sel: usize,
    pub top: usize,
}

const QUERY_MAX: usize = 64;

pub fn list_rows(term_rows: usize) -> usize {
    crate::app::help::list_rows(term_rows, 13)
}

impl SkillsDialog {
    pub fn new(catalog: Option<Catalog>, states: Vec<SkillState>) -> Self {
        Self {
            catalog,
            unbound: None,
            initial: states.clone(),
            current: states,
            mode: Mode::List,
            query: String::new(),
            sel: 0,
            top: 0,
        }
    }

    pub fn records(&self) -> &[SkillRow] {
        self.catalog
            .as_ref()
            .map(|c| c.skills.as_slice())
            .unwrap_or(&[])
    }

    fn matches(&self, row: &SkillRow) -> bool {
        let q = self.query.to_lowercase();
        q.is_empty()
            || row.name.to_lowercase().contains(&q)
            || row.description.to_lowercase().contains(&q)
    }

    pub fn matched(&self) -> Vec<usize> {
        self.records()
            .iter()
            .enumerate()
            .filter(|(_, r)| self.matches(r))
            .map(|(i, _)| i)
            .collect()
    }

    pub fn changes(&self) -> Vec<(String, SkillState)> {
        self.records()
            .iter()
            .zip(self.initial.iter().zip(&self.current))
            .filter(|(_, (a, b))| a != b)
            .map(|(r, (_, b))| (r.name.clone(), *b))
            .collect()
    }

    pub fn key(&mut self, key: KeyEvent) -> Step {
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        if ctrl && key.code == KeyCode::Char('c') {
            return Step::Done;
        }
        if ctrl || key.modifiers.contains(KeyModifiers::ALT) {
            return Step::None;
        }
        match self.mode {
            Mode::List => self.list_key(key.code),
            Mode::Search => self.search_key(key.code),
        }
    }

    fn list_key(&mut self, code: KeyCode) -> Step {
        match code {
            KeyCode::Esc => Step::Done,
            KeyCode::Up => {
                if self.sel == 0 {
                    return Step::None;
                }
                self.sel -= 1;
                Step::Redraw
            }
            KeyCode::Down => {
                if self.sel + 1 >= self.matched().len() {
                    return Step::None;
                }
                self.sel += 1;
                Step::Redraw
            }
            KeyCode::Enter | KeyCode::Char(' ') => self.cycle(),
            KeyCode::Char(c) => {
                self.mode = Mode::Search;
                if c == '/' {
                    return Step::Redraw;
                }
                self.type_char(c)
            }
            KeyCode::Backspace => {
                self.mode = Mode::Search;
                self.delete_char();
                Step::Redraw
            }
            _ => Step::None,
        }
    }

    fn search_key(&mut self, code: KeyCode) -> Step {
        match code {
            KeyCode::Esc => {
                if self.query.is_empty() {
                    self.mode = Mode::List;
                } else {
                    self.query.clear();
                    self.sel = 0;
                    self.top = 0;
                }
                Step::Redraw
            }
            KeyCode::Down | KeyCode::Enter => {
                self.mode = Mode::List;
                Step::Redraw
            }
            KeyCode::Backspace => self.delete_char(),
            KeyCode::Char(c) => self.type_char(c),
            _ => Step::None,
        }
    }

    pub fn paste(&mut self, text: &str) -> Step {
        self.mode = Mode::Search;
        let mut step = Step::None;
        for c in text.chars() {
            let c = if matches!(c, '\r' | '\n' | '\t') {
                ' '
            } else {
                c
            };
            if self.type_char(c) == Step::Redraw {
                step = Step::Redraw;
            }
        }
        step
    }

    fn type_char(&mut self, c: char) -> Step {
        if (c as u32) < 0x20 || self.query.len() + c.len_utf8() > QUERY_MAX {
            return Step::None;
        }
        self.query.push(c);
        self.sel = 0;
        self.top = 0;
        Step::Redraw
    }

    fn delete_char(&mut self) -> Step {
        if self.query.pop().is_none() {
            return Step::None;
        }
        self.sel = 0;
        self.top = 0;
        Step::Redraw
    }

    fn cycle(&mut self) -> Step {
        let Some(&index) = self.matched().get(self.sel) else {
            return Step::None;
        };
        self.current[index] = self.current[index].next();
        Step::Redraw
    }

    pub fn scroll_into_view(&mut self, visible: usize) {
        let total = self.matched().len();
        if total == 0 {
            return;
        }
        self.sel = self.sel.min(total - 1);
        if self.sel < self.top {
            self.top = self.sel;
        }
        if self.sel >= self.top + visible {
            self.top = self.sel + 1 - visible;
        }
    }
}

pub fn token_estimate(row: &SkillRow) -> String {
    let bytes = row.name.len() + 4 + row.description.len();
    let tokens = bytes.div_ceil(4);
    if tokens < 20 {
        "< 20 tok".to_string()
    } else {
        format!("~{tokens} tok")
    }
}

pub fn codex_home(named: Option<std::ffi::OsString>, home: &Path) -> std::path::PathBuf {
    crate::kernel::env_path(named).unwrap_or_else(|| home.join(".codex"))
}

pub fn catalog_request(
    cwd: &str,
    home: Option<&Path>,
    state_root: Option<&Path>,
) -> Option<String> {
    let home = crate::kernel::without_verbatim(home?.to_path_buf());
    let state_root = state_root.map(|s| crate::kernel::without_verbatim(s.to_path_buf()));
    let root = crate::kernel::without_verbatim(Path::new(cwd).to_path_buf());
    let workspace = [
        (
            root.join(".metacodes").join("skills"),
            "metacodes.workspace",
            4,
        ),
        (root.join(".claude").join("skills"), "claude.workspace", 2),
        (root.join(".codex").join("skills"), "codex.workspace", 1),
    ];
    let codex_home = codex_home(std::env::var_os("CODEX_HOME"), &home);
    let mut user = vec![
        (home.join(".claude").join("skills"), "claude.user", 2),
        (codex_home.join("skills"), "codex.user", 1),
    ];
    if let Some(state) = state_root {
        user.insert(0, (state.join("skills"), "metacodes.user", 4));
    }
    let mut seen: Vec<std::path::PathBuf> = Vec::new();
    let mut sources = Vec::new();
    for (path, id, priority, is_workspace) in workspace
        .into_iter()
        .map(|(p, i, n)| (p, i, n, true))
        .chain(user.into_iter().map(|(p, i, n)| (p, i, n, false)))
    {
        let Ok(key) = path.canonicalize() else {
            continue;
        };
        if !key.is_dir() || seen.contains(&key) {
            continue;
        }
        seen.push(key);
        sources.push(json!({
            "root": path.display().to_string(),
            "id": id,
            "workspace": is_workspace,
            "priority": priority,
        }));
    }
    Some(
        json!({
            "workspace_root": root.display().to_string(),
            "workspace_home": home.display().to_string(),
            "user_priority": 3,
            "workspace_priority": 3,
            "sources": sources,
        })
        .to_string(),
    )
}

pub fn parse_catalog(json: &str) -> Result<Catalog, String> {
    let v: Value = serde_json::from_str(json).map_err(|e| e.to_string())?;
    let skills = v["skills"]
        .as_array()
        .map(|list| {
            list.iter()
                .map(|s| SkillRow {
                    name: s["invocation_name"].as_str().unwrap_or("").to_string(),
                    description: s["description"].as_str().unwrap_or("").to_string(),
                    scope: match s["source"]["source_scope"].as_str() {
                        Some("workspace") => "project".to_string(),
                        Some(other) => other.to_string(),
                        None => String::new(),
                    },
                    user_invocable: s["user_invocable"].as_bool().unwrap_or(true),
                })
                .collect()
        })
        .unwrap_or_default();
    let issues: Vec<String> = v["issues"]
        .as_array()
        .map(|list| {
            list.iter()
                .map(|i| {
                    let name = i["skill_policy_key"].as_str().unwrap_or("(invalid name)");
                    let code = i["code"].as_str().unwrap_or("");
                    match i["reason"].as_str() {
                        Some(reason) => format!("{name}: {code} / {reason}"),
                        None => format!("{name}: {code}"),
                    }
                })
                .collect()
        })
        .unwrap_or_default();
    Ok(Catalog {
        skills,
        issue_count: issues.len(),
        issues,
    })
}

pub fn states_request(cwd: &str, changes: &[(String, SkillState)], names: &[String]) -> String {
    let changes: Vec<Value> = changes
        .iter()
        .map(|(name, state)| json!({"name": name, "state": state.wire()}))
        .collect();
    json!({"workspace_root": cwd, "changes": changes, "names": names}).to_string()
}

pub fn parse_states(json: &str, names: &[String]) -> Result<Vec<SkillState>, String> {
    let v: Value = serde_json::from_str(json).map_err(|e| e.to_string())?;
    let listed = v["states"].as_array().cloned().unwrap_or_default();
    Ok(names
        .iter()
        .map(|name| {
            listed
                .iter()
                .find(|s| s["name"].as_str() == Some(name))
                .and_then(|s| s["state"].as_str())
                .map(SkillState::parse)
                .unwrap_or(SkillState::On)
        })
        .collect())
}

pub const MAX_ARGUMENT_VALUES: usize = 64;
pub const MAX_ARGUMENT_BYTES: usize = 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SlashSkill {
    pub name: String,
    pub skill_id: String,
    pub description: String,
    pub hint: String,
    pub takes_args: bool,
    pub user_invocable: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct BoundCatalog {
    pub revision: String,
    pub skills: Vec<SlashSkill>,
    pub off: Vec<String>,
}

impl BoundCatalog {
    pub fn find(&self, name: &str) -> Option<&SlashSkill> {
        self.skills.iter().find(|s| s.name == name)
    }
}

pub fn parse_bound(json: &str) -> BoundCatalog {
    let v: Value = serde_json::from_str(json).unwrap_or(Value::Null);
    let skills = v["skills"]
        .as_array()
        .map(|list| {
            list.iter()
                .filter_map(|s| {
                    let hint = s["argument_hint"].as_str().unwrap_or("").to_string();
                    let named = s["argument_schema"]["names"]
                        .as_array()
                        .is_some_and(|n| !n.is_empty());
                    Some(SlashSkill {
                        name: s["invocation_name"].as_str()?.to_string(),
                        skill_id: s["skill_id"].as_str()?.to_string(),
                        description: s["description"]
                            .as_str()
                            .unwrap_or("")
                            .split_whitespace()
                            .collect::<Vec<_>>()
                            .join(" "),
                        takes_args: !hint.is_empty() || named,
                        hint,
                        user_invocable: s["user_invocable"].as_bool().unwrap_or(true),
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    BoundCatalog {
        revision: v["catalog_revision"].as_str().unwrap_or("").to_string(),
        skills,
        off: Vec::new(),
    }
}

pub fn menu_rows(catalog: &BoundCatalog) -> Vec<crate::composer::complete::SlashCmd> {
    use super::login::intern;
    use crate::composer::complete::SlashCmd;
    use crate::composer::complete::TABLE;
    catalog
        .skills
        .iter()
        .filter(|s| s.user_invocable && !catalog.off.contains(&s.name))
        .filter(|s| {
            let name = format!("/{}", s.name);
            !TABLE.iter().any(|b| b.name == name)
        })
        .map(|s| SlashCmd {
            name: intern(format!("/{}", s.name)),
            desc: crate::composer::complete::Desc::Raw(intern(s.description.clone())),
            hint: intern(s.hint.clone()),
            args: if s.takes_args {
                crate::composer::complete::Args::Required
            } else {
                crate::composer::complete::Args::None
            },
            hidden: false,
            arg_of: "",
            needs_preview: 0,
        })
        .collect()
}

pub fn parse_values(raw: &str) -> Result<Vec<String>, &'static str> {
    if raw.len() > MAX_ARGUMENT_BYTES {
        return Err("ResourceLimit");
    }
    let mut values = Vec::new();
    let mut rest = raw;
    loop {
        rest = rest.trim_start_matches([' ', '\t']);
        if rest.is_empty() {
            break;
        }
        if values.len() == MAX_ARGUMENT_VALUES {
            return Err("InvalidArguments");
        }
        if let Some(quoted) = rest.strip_prefix('"') {
            let Some(end) = quoted.find('"') else {
                return Err("InvalidArguments");
            };
            values.push(quoted[..end].to_string());
            rest = &quoted[end + 1..];
        } else {
            let end = rest.find([' ', '\t']).unwrap_or(rest.len());
            values.push(rest[..end].to_string());
            rest = &rest[end..];
        }
    }
    Ok(values)
}

pub fn bound(state: &mut super::UiState, outcome: Result<String, String>) -> Vec<super::Effect> {
    match outcome {
        Ok(json) => {
            state.skills_unbound = None;
            adopt_bound(state, &json);
            let request = states_request(&state.info.cwd, &[], &bound_names(state));
            vec![
                super::reports::ask(
                    super::reports::Purpose::SkillsRebound,
                    crate::kernel::Slot::SkillOverrides,
                    request,
                ),
                super::Effect::Redraw,
            ]
        }
        Err(why) => {
            crate::term::console_log::record(|| {
                format!("the skills could not be bound to the session: {why}")
            });
            state.skills_unbound = Some(why);
            Vec::new()
        }
    }
}

pub fn unbound_notice(why: &str) -> String {
    let why = super::sessions::shown(why);
    format!(
        "Skills do not work in this session: {}.",
        why.trim_end_matches('.')
    )
}

pub fn adopt_bound(state: &mut super::UiState, json: &str) {
    let catalog = parse_bound(json);
    state.skill_count = Some(catalog.skills.len());
    state.skill_rows = menu_rows(&catalog);
    state.skill_catalog = Some(catalog);
}

pub fn bound_names(state: &super::UiState) -> Vec<String> {
    state
        .skill_catalog
        .as_ref()
        .map(|c| c.skills.iter().map(|s| s.name.clone()).collect())
        .unwrap_or_default()
}

pub fn adopt_states(state: &mut super::UiState, json: &str) {
    let names = bound_names(state);
    let Ok(states) = parse_states(json, &names) else {
        return;
    };
    let Some(catalog) = &mut state.skill_catalog else {
        return;
    };
    catalog.off = names
        .into_iter()
        .zip(states)
        .filter(|(_, s)| *s == SkillState::Off)
        .map(|(n, _)| n)
        .collect();
    state.skill_rows = menu_rows(catalog);
}

pub const DISABLED_TAIL: &str =
    "Re-enable it in /skills or remove the override from your settings to run it.";

pub fn invocable(state: &super::UiState, name: &str) -> bool {
    state
        .skill_catalog
        .as_ref()
        .and_then(|catalog| catalog.find(name))
        .is_some_and(|skill| skill.user_invocable)
}

pub fn dispatch(state: &mut super::UiState, line: &str) -> Option<Vec<super::Effect>> {
    let crate::commands::Slash {
        line: trimmed,
        name: head,
        args,
    } = crate::commands::slash(line)?;
    if crate::commands::find(head).is_some() {
        return None;
    }
    let catalog = state.skill_catalog.as_ref()?;
    let skill = catalog.find(head).filter(|s| s.user_invocable)?;
    if catalog.off.iter().any(|n| n == head) {
        state.transcript.push(
            crate::transcript::CellKind::ResultWarn,
            &format!("Skill \"{head}\" is disabled via skillOverrides. {DISABLED_TAIL}"),
        );
        state.transcript.scroll_to_bottom();
        return Some(vec![super::Effect::Redraw]);
    }
    if state.info.unbound.is_some() {
        return super::refuse_unbound(state, trimmed);
    }
    let run = crate::kernel::SkillRun {
        skill_id: skill.skill_id.clone(),
        catalog_revision: catalog.revision.clone(),
        values: Vec::new(),
    };
    state.echo_user(trimmed);
    match parse_values(args) {
        Ok(values) => Some(vec![
            super::Effect::Kernel(super::calls::Ask::Skill {
                name: head.to_string(),
                run: crate::kernel::SkillRun { values, ..run },
            }),
            super::Effect::RedrawNow,
        ]),
        Err(err) => {
            state.transcript.push(
                crate::transcript::CellKind::ResultDanger,
                &format!("/{head}: invalid Skill arguments: {err}"),
            );
            state.transcript.scroll_to_bottom();
            Some(vec![super::Effect::Redraw])
        }
    }
}
