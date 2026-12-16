#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AgentView {
    #[default]
    Closed,
    List,
    Viewing,
}

pub const VIEW_PAGE_STEP: usize = 10;

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AgentSwitcher {
    pub view: AgentView,
    pub selection_active: bool,
    pub sel: usize,
    pub viewing_id: Option<String>,
    pub view_top: usize,
    pub at_bottom: bool,
    pub output: Option<(String, String)>,
}

impl AgentSwitcher {
    pub fn select_up(&mut self) {
        if !self.selection_active {
            self.selection_active = true;
            return;
        }
        self.sel = self.sel.saturating_sub(1);
    }

    pub fn select_down(&mut self, agent_count: usize) {
        if !self.selection_active {
            self.selection_active = true;
            return;
        }
        if self.sel < agent_count {
            self.sel += 1;
        }
    }

    pub fn commit_viewing(&mut self, id: String) {
        self.viewing_id = Some(id);
        self.at_bottom = true;
    }

    pub fn page_up(&mut self, total: usize, rows: usize) {
        self.view_top = self.top(total, rows).saturating_sub(VIEW_PAGE_STEP);
        self.at_bottom = false;
    }

    pub fn page_down(&mut self, total: usize, rows: usize) {
        let max_top = total.saturating_sub(rows);
        self.view_top = (self.top(total, rows) + VIEW_PAGE_STEP).min(max_top);
        self.at_bottom = self.view_top >= max_top;
    }

    pub fn close(&mut self) {
        *self = Self::default();
    }

    pub fn output_for(&self, id: &str) -> Option<&str> {
        self.output
            .as_ref()
            .filter(|(owner, _)| owner == id)
            .map(|(_, text)| text.as_str())
    }

    pub fn top(&self, total: usize, rows: usize) -> usize {
        let max_top = total.saturating_sub(rows);
        if self.at_bottom {
            max_top
        } else {
            self.view_top.min(max_top)
        }
    }
}
