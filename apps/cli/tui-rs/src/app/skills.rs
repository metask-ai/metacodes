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
    pub initial: Vec<SkillState>,
    pub current: Vec<SkillState>,
    pub mode: Mode,
    pub query: String,
    pub sel: usize,
    pub top: usize,
}

const QUERY_MAX: usize = 64;

pub fn list_rows(term_rows: usize) -> usize {
    crate::app::help::list_rows(term_rows, 12)
}

impl SkillsDialog {
    pub fn new(catalog: Option<Catalog>, states: Vec<SkillState>) -> Self {
        Self {
            catalog,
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
        if ctrl {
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

pub fn catalog_request(
    cwd: &str,
    home: Option<&Path>,
    state_root: Option<&Path>,
) -> Option<String> {
    let home = home?;
    let root = Path::new(cwd);
    let workspace = [
        (root.join(".metacodes/skills"), "metacodes.workspace", 4),
        (root.join(".claude/skills"), "claude.workspace", 2),
        (root.join(".codex/skills"), "codex.workspace", 1),
    ];
    let codex_home = std::env::var_os("CODEX_HOME")
        .filter(|v| !v.is_empty())
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| home.join(".codex"));
    let mut user = vec![
        (home.join(".claude/skills"), "claude.user", 2),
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
            "workspace_root": cwd,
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
    let issue_count = v["issues"].as_array().map(Vec::len).unwrap_or(0);
    Ok(Catalog {
        skills,
        issue_count,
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
