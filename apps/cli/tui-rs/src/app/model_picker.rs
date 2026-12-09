use std::collections::BTreeMap;

use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Control {
    pub id: String,
    pub label: String,
    pub values: Vec<String>,
    pub default: Option<String>,
    pub warning: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Offer {
    pub offer_id: String,
    pub revision: u64,
    pub provider: String,
    pub channel: String,
    pub model: String,
    pub display_name: String,
    pub canonical: Option<String>,
    pub protocol: String,
    pub region: Option<String>,
    pub plan: Option<String>,
    pub context_window: Option<u64>,
    pub controls: Vec<Control>,
    pub is_default: bool,
}

impl Offer {
    pub fn key(&self) -> &str {
        self.canonical.as_deref().unwrap_or(&self.model)
    }
}

fn text(v: &Value, key: &str) -> Option<String> {
    v.get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn control_of(v: &Value) -> Option<Control> {
    if v.get("kind")
        .and_then(Value::as_str)
        .unwrap_or("enumeration")
        != "enumeration"
    {
        return None;
    }
    let values: Vec<String> = v
        .get("values")
        .or_else(|| v.get("allowed_values"))
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|x| x.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();
    Some(Control {
        id: text(v, "id")?,
        label: text(v, "label").unwrap_or_else(|| "Reasoning effort".into()),
        values,
        default: text(v, "default"),
        warning: text(v, "warning"),
    })
}

pub fn parse_offers(json: &str) -> Vec<Offer> {
    let Ok(root) = serde_json::from_str::<Value>(json) else {
        return Vec::new();
    };
    let list = root
        .get("offers")
        .and_then(Value::as_array)
        .or_else(|| root.as_array());
    let Some(list) = list else {
        return Vec::new();
    };
    list.iter()
        .filter_map(|o| {
            let model = text(o, "model")?;
            Some(Offer {
                offer_id: text(o, "offer_id")?,
                revision: o.get("offer_revision").and_then(Value::as_u64).unwrap_or(0),
                provider: text(o, "provider")?,
                channel: text(o, "channel").unwrap_or_default(),
                display_name: text(o, "display_name").unwrap_or_else(|| model.clone()),
                canonical: text(o, "canonical_model"),
                model,
                protocol: text(o, "protocol").unwrap_or_default(),
                region: text(o, "region"),
                plan: text(o, "plan"),
                context_window: o
                    .get("limits")
                    .and_then(|l| l.get("context_window"))
                    .and_then(Value::as_u64),
                is_default: o.get("default").and_then(Value::as_bool).unwrap_or(false),
                controls: o
                    .get("controls")
                    .and_then(Value::as_array)
                    .map(|a| a.iter().filter_map(control_of).collect())
                    .unwrap_or_default(),
            })
        })
        .collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Scope {
    #[default]
    Session,
    Global,
    Once,
}

impl Scope {
    pub fn label(self) -> &'static str {
        match self {
            Scope::Session => "this session",
            Scope::Global => "from now on",
            Scope::Once => "this turn",
        }
    }

    pub fn phrase(self) -> &'static str {
        match self {
            Scope::Session => "for this session",
            Scope::Global => "from now on",
            Scope::Once => "for this turn",
        }
    }

    fn next(self) -> Self {
        match self {
            Scope::Session => Scope::Global,
            Scope::Global => Scope::Once,
            Scope::Once => Scope::Session,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Status {
    #[default]
    Loading,
    Ready,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Row {
    Heading {
        offer: usize,
    },
    Model {
        offer: usize,
        count: usize,
        current: bool,
    },
    Route {
        offer: usize,
        current: bool,
        preferred: bool,
        last: bool,
    },
    More {
        offer: usize,
        hidden: usize,
        open: bool,
    },
    Vendor {
        offer: usize,
    },
}

impl Row {
    pub fn focusable(&self) -> bool {
        !matches!(self, Row::Heading { .. } | Row::Vendor { .. })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum RowId {
    None,
    Model { provider: String, key: String },
    Route { offer_id: String },
    More { provider: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Commit {
    pub offer_id: String,
    pub revision: u64,
    pub display_name: String,
    pub controls: Vec<(String, String)>,
    pub scope: Scope,
    pub via: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    Redraw,
    Ignored,
    Closed,
    Commit(Commit),
    Refresh,
    RetryList,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Key {
    Up,
    Down,
    PageUp,
    PageDown,
    Home,
    End,
    Left,
    Right,
    Enter,
    Escape,
    Cancel,
    Backspace,
    CycleScope,
    Retry,
    Char(char),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Match {
    Whole,
    Scattered,
}

pub const MAX_FILTER: usize = 64;
pub const LONG_LIST: usize = 40;
const LEVELS: [&str; 7] = ["none", "minimal", "low", "medium", "high", "xhigh", "max"];

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Picker {
    pub offers: Vec<Offer>,
    pub status: Status,
    pub current: Option<String>,
    pub filter: String,
    pub cursor: usize,
    pub window_top: usize,
    pub page_rows: usize,
    pub scope: Scope,
    pub notice: Option<String>,
    pub failure: Option<String>,
    pub receipt_on_cancel: bool,
    expanded: Option<(String, String)>,
    open_route: Option<String>,
    open_more: Option<String>,
    intents: BTreeMap<String, String>,
    focus_current: bool,
    ready: Option<Vec<String>>,
    pub local_config: Option<String>,
    pub list_note: Option<super::openrouter::ListNote>,
    pub gateway: super::gateway_list::Shown,
}

impl Picker {
    pub fn open(current: Option<String>, effort: Option<&str>) -> Self {
        let mut picker = Self {
            current,
            page_rows: 10,
            focus_current: true,
            ..Self::default()
        };
        if let Some(level) = effort {
            picker
                .intents
                .insert("reasoning_effort".into(), level.to_string());
        }
        picker
    }

    pub fn adopt(&mut self, offers: Result<Vec<Offer>, String>) {
        let keep = self.cursor_row();
        match offers {
            Ok(mut list) => {
                if let Some(ready) = &self.ready {
                    list.retain(|o| ready.iter().any(|id| id.eq_ignore_ascii_case(&o.provider)));
                }
                list.retain(|o| !self.gateway.withholds(&o.provider));
                if self.current.is_none() {
                    self.current = list
                        .iter()
                        .find(|o| o.is_default)
                        .map(|o| o.offer_id.clone());
                }
                self.offers = list;
                self.settle_status();
            }
            Err(reason) => {
                self.failure = Some(reason);
                self.status = Status::Failed;
            }
        }
        self.refocus(keep);
    }

    fn settle_status(&mut self) {
        if !self.offers.is_empty() {
            self.status = Status::Ready;
            return;
        }
        if self.gateway.asked() {
            self.status = Status::Loading;
            return;
        }
        match self.gateway.unread_reason() {
            Some(reason) => {
                self.failure = Some(super::gateway_list::unlisted_text(reason));
                self.status = Status::Failed;
            }
            None => self.status = Status::Ready,
        }
    }

    pub fn gateway_asked_again(&mut self) {
        use super::gateway_list::Fallback;
        use super::gateway_list::Shown;
        let Shown::Unread { fallback, .. } = &self.gateway else {
            return;
        };
        if *fallback != Fallback::Nothing {
            self.gateway = Shown::AsListed;
            return;
        }
        self.gateway = Shown::Asked;
        self.settle_status();
    }

    pub fn set_readiness(
        &mut self,
        readiness: crate::kernel::ReadinessCheck,
    ) -> Result<(), String> {
        match readiness {
            crate::kernel::ReadinessCheck::Judged(r) => {
                self.ready = Some(r.providers);
                self.local_config = r.local_config;
                Ok(())
            }
            crate::kernel::ReadinessCheck::Unsupported => {
                self.ready = None;
                Ok(())
            }
            crate::kernel::ReadinessCheck::Failed(reason) => {
                self.ready = None;
                Err(format!(
                    "could not tell which providers have a key: {reason}"
                ))
            }
        }
    }

    pub fn shown_list_note(&self) -> Option<super::openrouter::ListNote> {
        let provider = crate::route::openrouter_listing::PROVIDER;
        let listed = self
            .ready
            .as_ref()
            .is_none_or(|ready| ready.iter().any(|id| id.eq_ignore_ascii_case(provider)));
        self.list_note.filter(|_| listed)
    }

    pub fn none_configured(&self) -> bool {
        self.ready.as_ref().is_some_and(|r| r.is_empty())
    }

    pub fn set_page_rows(&mut self, rows: usize) {
        self.page_rows = rows.max(1);
        let list = self.rows();
        self.scroll_to(&list);
    }

    pub fn rows(&self) -> Vec<Row> {
        let mut out = Vec::new();
        let providers = self.providers();
        if self.filter.is_empty() {
            for first in providers {
                let start = out.len();
                out.push(Row::Heading { offer: first });
                self.model_rows(&mut out, &self.offers[first].provider, None);
                if out.len() == start + 1 {
                    out.truncate(start);
                }
            }
            return out;
        }
        for best in [Match::Whole, Match::Scattered] {
            for &first in &providers {
                let provider = &self.offers[first].provider;
                if self.provider_match(provider) != Some(best) {
                    continue;
                }
                let start = out.len();
                out.push(Row::Heading { offer: first });
                self.model_rows(&mut out, provider, Some(Match::Whole));
                self.model_rows(&mut out, provider, Some(Match::Scattered));
                if out.len() == start + 1 {
                    out.truncate(start);
                }
            }
        }
        out
    }

    fn providers(&self) -> Vec<usize> {
        let mut out: Vec<usize> = Vec::new();
        for (index, offer) in self.offers.iter().enumerate() {
            if !out
                .iter()
                .any(|&f| self.offers[f].provider == offer.provider)
            {
                out.push(index);
            }
        }
        if let Some(current) = self.current_index() {
            let provider = &self.offers[current].provider;
            if let Some(pos) = out
                .iter()
                .position(|&f| &self.offers[f].provider == provider)
            {
                out[..=pos].rotate_right(1);
            }
        }
        out
    }

    fn model_rows(&self, out: &mut Vec<Row>, provider: &str, tier: Option<Match>) {
        let start = out.len();
        for (index, offer) in self.offers.iter().enumerate() {
            if offer.provider != provider || !self.matches_offer(offer) {
                continue;
            }
            let key = offer.key();
            if let Some(wanted) = tier
                && self.model_match(provider, key) != wanted
            {
                continue;
            }
            let current = self.is_current(offer);
            if let Some(at) = find_model(&self.offers, &out[start..], key) {
                if let Row::Model {
                    offer: rep,
                    count,
                    current: cur,
                } = &mut out[start + at]
                {
                    *count += 1;
                    if current && !*cur {
                        *rep = index;
                    }
                    *cur = *cur || current;
                }
                continue;
            }
            out.push(Row::Model {
                offer: index,
                count: 1,
                current,
            });
        }
        if tier.is_none() && self.filter.is_empty() {
            self.fold_long_list(out, start);
        }
        let Some((exp_provider, exp_key)) = &self.expanded else {
            return;
        };
        if exp_provider != provider {
            return;
        }
        let Some(at) = find_model(&self.offers, &out[start..], exp_key) else {
            return;
        };
        let Row::Model {
            offer: preferred,
            count,
            ..
        } = out[start + at]
        else {
            return;
        };
        if count < 2 {
            return;
        }
        let mut routes: Vec<usize> = Vec::new();
        for (index, o) in self.offers.iter().enumerate() {
            if o.provider != provider || o.key() != exp_key.as_str() {
                continue;
            }
            match routes
                .iter()
                .position(|&r| self.offers[r].region == o.region)
            {
                Some(site) => {
                    if self.is_current(o) {
                        routes[site] = index;
                    }
                }
                None => routes.push(index),
            }
        }
        if routes.len() < 2 {
            return;
        }
        let total = routes.len();
        for (n, index) in routes.into_iter().enumerate() {
            out.insert(
                start + at + 1 + n,
                Row::Route {
                    offer: index,
                    current: self.is_current(&self.offers[index]),
                    preferred: index == preferred,
                    last: n + 1 == total,
                },
            );
        }
    }

    fn fold_long_list(&self, out: &mut Vec<Row>, start: usize) {
        let models: Vec<Row> = out[start..].to_vec();
        if models.len() <= LONG_LIST {
            return;
        }
        let offer_of = |row: &Row| match row {
            Row::Model { offer, .. } => *offer,
            _ => 0,
        };
        let is_current = |row: &Row| matches!(row, Row::Model { current: true, .. });
        if !models
            .iter()
            .any(|row| is_latest_alias(&self.offers[offer_of(row)]))
        {
            return;
        }
        let mut shown: Vec<Row> = models.iter().filter(|r| is_current(r)).cloned().collect();
        let mut rest: Vec<Row> = Vec::new();
        for row in models.iter().filter(|r| !is_current(r)) {
            if is_latest_alias(&self.offers[offer_of(row)]) {
                shown.push(row.clone());
            } else {
                rest.push(row.clone());
            }
        }
        if rest.is_empty() {
            return;
        }
        let first = offer_of(&models[0]);
        let provider = &self.offers[first].provider;
        let open = self.open_more.as_deref() == Some(provider.as_str());
        out.truncate(start);
        out.extend(shown);
        out.push(Row::More {
            offer: first,
            hidden: rest.len(),
            open,
        });
        if !open {
            return;
        }
        rest.sort_by_key(|row| vendor_of(self.offers[offer_of(row)].key()).to_ascii_lowercase());
        let mut previous: Option<String> = None;
        for row in rest {
            let vendor = vendor_of(self.offers[offer_of(&row)].key()).to_ascii_lowercase();
            if previous.as_deref() != Some(vendor.as_str()) {
                out.push(Row::Vendor {
                    offer: offer_of(&row),
                });
            }
            previous = Some(vendor);
            out.push(row);
        }
    }

    fn model_match(&self, provider: &str, key: &str) -> Match {
        let needle = &self.filter;
        for offer in &self.offers {
            if offer.provider != provider || offer.key() != key {
                continue;
            }
            if holds(&offer.display_name, needle)
                || holds(key, needle)
                || holds(&offer.model, needle)
                || holds(&offer.provider, needle)
            {
                return Match::Whole;
            }
        }
        Match::Scattered
    }

    fn provider_match(&self, provider: &str) -> Option<Match> {
        let mut best = None;
        for offer in &self.offers {
            if offer.provider != provider || !self.matches_offer(offer) {
                continue;
            }
            if self.model_match(provider, offer.key()) == Match::Whole {
                return Some(Match::Whole);
            }
            best = Some(Match::Scattered);
        }
        best
    }

    fn matches_offer(&self, offer: &Offer) -> bool {
        let needle = &self.filter;
        matches(needle, &offer.display_name)
            || matches(needle, offer.key())
            || matches(needle, &offer.model)
            || matches(needle, &offer.provider)
    }

    fn current_index(&self) -> Option<usize> {
        let current = self.current.as_deref()?;
        self.offers.iter().position(|o| o.offer_id == current)
    }

    fn is_current(&self, offer: &Offer) -> bool {
        self.current.as_deref() == Some(offer.offer_id.as_str())
    }

    fn id_of(&self, row: &Row) -> RowId {
        match row {
            Row::Heading { .. } | Row::Vendor { .. } => RowId::None,
            Row::More { offer, .. } => RowId::More {
                provider: self.offers[*offer].provider.clone(),
            },
            Row::Model { offer, .. } => RowId::Model {
                provider: self.offers[*offer].provider.clone(),
                key: self.offers[*offer].key().to_string(),
            },
            Row::Route { offer, .. } => RowId::Route {
                offer_id: self.offers[*offer].offer_id.clone(),
            },
        }
    }

    fn cursor_row(&self) -> RowId {
        let list = self.rows();
        if list.is_empty() {
            return RowId::None;
        }
        self.id_of(&list[self.cursor.min(list.len() - 1)])
    }

    fn collapse(&mut self) {
        self.expanded = None;
        self.open_route = None;
    }

    fn focus(&mut self, id: RowId) {
        match &id {
            RowId::Model { provider, key } => {
                self.expanded = Some((provider.clone(), key.clone()));
                self.open_route = None;
            }
            RowId::Route { offer_id } => self.open_route = Some(offer_id.clone()),
            RowId::None | RowId::More { .. } => self.collapse(),
        }
        let list = self.rows();
        let at = list
            .iter()
            .position(|row| row.focusable() && self.id_of(row) == id);
        let near = self.cursor.min(list.len().saturating_sub(1));
        self.cursor = at
            .or_else(|| focusable_near(&list, near, false))
            .or_else(|| focusable_near(&list, near, true))
            .unwrap_or(0);
        if at.is_none() && !list.is_empty() {
            let landed = self.id_of(&list[self.cursor]);
            let different_kind = std::mem::discriminant(&landed) != std::mem::discriminant(&id);
            if different_kind || matches!(landed, RowId::Model { .. }) {
                return self.focus(landed);
            }
        }
        self.scroll_to(&list);
    }

    fn refocus(&mut self, keep: RowId) {
        if self.focus_current {
            if let Some(current) = self.current_index() {
                let offer = &self.offers[current];
                let id = RowId::Model {
                    provider: offer.provider.clone(),
                    key: offer.key().to_string(),
                };
                self.focus_current = false;
                return self.focus(id);
            }
            if !self.offers.is_empty() {
                self.focus_current = false;
            }
        }
        if keep == RowId::None {
            let list = self.rows();
            if list.is_empty() {
                self.cursor = 0;
                self.window_top = 0;
                return;
            }
            let first = focusable_near(&list, 0, true)
                .or_else(|| focusable_near(&list, 0, false))
                .unwrap_or(0);
            self.cursor = first;
            let id = self.id_of(&list[first]);
            return self.focus(id);
        }
        self.focus(keep);
    }

    pub fn focused_offer(&self) -> Option<&Offer> {
        let list = self.rows();
        if list.is_empty() {
            return None;
        }
        match list[self.cursor.min(list.len() - 1)] {
            Row::Model { offer, .. } | Row::Route { offer, .. } => Some(&self.offers[offer]),
            _ => None,
        }
    }

    pub fn effective_value<'a>(&self, spec: &'a Control) -> Option<&'a str> {
        if spec.values.is_empty() {
            return None;
        }
        self.wanted_value(spec).or_else(|| declared_default(spec))
    }

    fn wanted_value<'a>(&self, spec: &'a Control) -> Option<&'a str> {
        let wanted = self.intents.get(&spec.id)?;
        if let Some(found) = spec.values.iter().find(|v| v.eq_ignore_ascii_case(wanted)) {
            return Some(found.as_str());
        }
        if spec.id != "reasoning_effort" {
            return None;
        }
        nearest_level(&spec.values, wanted)
    }

    pub fn wanted_instead(&self, spec: &Control) -> Option<&'static str> {
        let wanted = self.intents.get(&spec.id)?;
        let shown = self.effective_value(spec)?;
        if shown.eq_ignore_ascii_case(wanted) {
            return None;
        }
        let level = level_rank(wanted)?;
        if let Some(shown_level) = level_rank(shown)
            && top_level(shown_level)
            && top_level(level)
        {
            return None;
        }
        Some(LEVELS[level])
    }

    pub fn on_key(&mut self, key: Key) -> Outcome {
        let visible = self.rows();
        match key {
            Key::Cancel => Outcome::Closed,
            Key::Up => self.step(&visible, false),
            Key::Down => self.step(&visible, true),
            Key::PageUp => self.page(&visible, false),
            Key::PageDown => self.page(&visible, true),
            Key::Home => self.jump(&visible, false),
            Key::End => self.jump(&visible, true),
            Key::Left => self.adjust(false),
            Key::Right => self.adjust(true),
            Key::CycleScope => {
                self.scope = self.scope.next();
                Outcome::Redraw
            }
            Key::Retry => {
                if self.shown_list_note().is_some_and(|n| n.retryable()) {
                    Outcome::RetryList
                } else {
                    Outcome::Refresh
                }
            }
            Key::Backspace => {
                if self.filter.pop().is_none() {
                    return Outcome::Ignored;
                }
                self.focus_first();
                Outcome::Redraw
            }
            Key::Escape => self.back(),
            Key::Char(c) => {
                if c.is_control() || self.filter.len() + c.len_utf8() > MAX_FILTER {
                    return Outcome::Ignored;
                }
                self.filter.push(c);
                self.focus_first();
                Outcome::Redraw
            }
            Key::Enter => self.advance(&visible),
        }
    }

    pub fn on_paste(&mut self, text: &str) {
        let line = text.lines().next().unwrap_or("");
        let mut taken = false;
        for c in line.chars().filter(|c| !c.is_control()) {
            if self.filter.len() + c.len_utf8() > MAX_FILTER {
                break;
            }
            self.filter.push(c);
            taken = true;
        }
        if taken {
            self.focus_first();
        }
    }

    fn focus_first(&mut self) {
        self.collapse();
        self.window_top = 0;
        let list = self.rows();
        if list.is_empty() {
            self.cursor = 0;
            return;
        }
        self.cursor = focusable_near(&list, 0, false).unwrap_or(0);
        let id = self.id_of(&list[self.cursor]);
        self.focus(id);
    }

    fn land(&mut self, visible: &[Row], index: usize) -> Outcome {
        self.cursor = index;
        let id = self.id_of(&visible[index]);
        self.focus(id);
        Outcome::Redraw
    }

    fn step(&mut self, visible: &[Row], down: bool) -> Outcome {
        let count = visible.len();
        if count == 0 {
            return Outcome::Ignored;
        }
        let mut index = self.cursor.min(count - 1);
        for _ in 0..count {
            index = if down {
                (index + 1) % count
            } else if index == 0 {
                count - 1
            } else {
                index - 1
            };
            if visible[index].focusable() {
                return self.land(visible, index);
            }
        }
        Outcome::Ignored
    }

    fn page(&mut self, visible: &[Row], down: bool) -> Outcome {
        let count = visible.len();
        if count == 0 {
            return Outcome::Ignored;
        }
        let step = if self.page_rows > 1 {
            self.page_rows - 1
        } else {
            1
        };
        let target = if down {
            (self.cursor + step).min(count - 1)
        } else {
            self.cursor.saturating_sub(step)
        };
        match focusable_near(visible, target, !down)
            .or_else(|| focusable_near(visible, target, down))
        {
            Some(index) => self.land(visible, index),
            None => Outcome::Ignored,
        }
    }

    fn jump(&mut self, visible: &[Row], to_end: bool) -> Outcome {
        let count = visible.len();
        if count == 0 {
            return Outcome::Ignored;
        }
        let Some(index) = focusable_near(visible, if to_end { count - 1 } else { 0 }, to_end)
        else {
            return Outcome::Ignored;
        };
        self.land(visible, index);
        if to_end {
            let list = self.rows();
            if !list.is_empty() && self.cursor < list.len() - 1 {
                self.cursor = focusable_near(&list, list.len() - 1, true).unwrap_or(self.cursor);
                self.scroll_to(&list);
            }
        }
        Outcome::Redraw
    }

    fn scroll_to(&mut self, list: &[Row]) {
        let count = list.len();
        let visible = self.page_rows.max(1);
        if count <= visible {
            self.window_top = 0;
            return;
        }
        if self.cursor < self.window_top {
            self.window_top = self.cursor;
        } else if self.cursor >= self.window_top + visible {
            self.window_top = self.cursor + 1 - visible;
        }
        if self.window_top > 0 && self.window_top == self.cursor && visible > 1 {
            self.window_top -= 1;
        }
        self.window_top = self.window_top.min(count - visible);
    }

    fn back(&mut self) -> Outcome {
        if !self.filter.is_empty() {
            let keep = self.cursor_row();
            self.filter.clear();
            self.window_top = 0;
            self.focus(keep);
            return Outcome::Redraw;
        }
        if let Some(provider) = self.open_more.take() {
            self.focus(RowId::More { provider });
            return Outcome::Redraw;
        }
        Outcome::Closed
    }

    fn advance(&mut self, visible: &[Row]) -> Outcome {
        if visible.is_empty() {
            return Outcome::Ignored;
        }
        let row = visible[self.cursor.min(visible.len() - 1)].clone();
        match row {
            Row::Heading { .. } | Row::Vendor { .. } => Outcome::Ignored,
            Row::Model { .. } | Row::Route { .. } => self.commit_now(),
            Row::More { offer, open, .. } => {
                self.open_more = if open {
                    None
                } else {
                    Some(self.offers[offer].provider.clone())
                };
                let id = self.id_of(&row);
                self.focus(id);
                Outcome::Redraw
            }
        }
    }

    fn adjust(&mut self, forward: bool) -> Outcome {
        let Some(spec) = self
            .focused_offer()
            .and_then(|o| first_enumeration(&o.controls))
            .cloned()
        else {
            return Outcome::Ignored;
        };
        let shown = self.effective_value(&spec);
        let position = shown.and_then(|v| spec.values.iter().rposition(|c| c == v));
        let last = spec.values.len() - 1;
        let unset_first = declared_default(&spec).is_none();
        let next = if forward {
            Some(position.map_or(0, |at| (at + 1).min(last)))
        } else {
            match position {
                Some(at) if at > 0 => Some(at - 1),
                Some(at) if !unset_first => Some(at),
                _ => None,
            }
        };
        if next.is_none() && position.is_none() {
            return Outcome::Ignored;
        }
        if next.is_some() && next == position {
            return Outcome::Ignored;
        }
        match next {
            Some(index) => {
                self.intents
                    .insert(spec.id.clone(), spec.values[index].clone());
            }
            None => {
                self.intents.remove(&spec.id);
            }
        }
        Outcome::Redraw
    }

    pub fn commit_now(&mut self) -> Outcome {
        let Some(offer) = self.focused_offer() else {
            return Outcome::Ignored;
        };
        let controls = offer
            .controls
            .iter()
            .filter_map(|spec| {
                self.effective_value(spec)
                    .map(|v| (spec.id.clone(), v.to_string()))
            })
            .collect();
        Outcome::Commit(Commit {
            offer_id: offer.offer_id.clone(),
            revision: offer.revision,
            display_name: offer.display_name.clone(),
            controls,
            scope: self.scope,
            via: None,
        })
    }
}

pub fn is_latest_alias(offer: &Offer) -> bool {
    offer.model.starts_with('~')
}

pub fn vendor_of(key: &str) -> &str {
    let bare = key.strip_prefix('~').unwrap_or(key);
    bare.split_once('/').map_or("", |(vendor, _)| vendor)
}

fn find_model(offers: &[Offer], rows: &[Row], key: &str) -> Option<usize> {
    rows.iter().position(|row| match row {
        Row::Model { offer, .. } => offers[*offer].key() == key,
        _ => false,
    })
}

fn focusable_near(list: &[Row], from: usize, backward: bool) -> Option<usize> {
    if list.is_empty() {
        return None;
    }
    let mut index = from.min(list.len() - 1);
    loop {
        if list[index].focusable() {
            return Some(index);
        }
        if backward {
            if index == 0 {
                return None;
            }
            index -= 1;
        } else {
            if index + 1 >= list.len() {
                return None;
            }
            index += 1;
        }
    }
}

pub fn first_enumeration(specs: &[Control]) -> Option<&Control> {
    specs.iter().find(|s| !s.values.is_empty())
}

pub fn declared_default(spec: &Control) -> Option<&str> {
    let declared = spec.default.as_deref()?;
    spec.values
        .iter()
        .find(|c| c.eq_ignore_ascii_case(declared))
        .map(String::as_str)
}

fn level_rank(text: &str) -> Option<usize> {
    if text.eq_ignore_ascii_case("off") {
        return Some(0);
    }
    if text.eq_ignore_ascii_case("med") {
        return Some(3);
    }
    LEVELS.iter().position(|l| text.eq_ignore_ascii_case(l))
}

fn top_level(rank: usize) -> bool {
    rank >= 5
}

pub fn nearest_level<'a>(allowed: &'a [String], wanted: &str) -> Option<&'a str> {
    let wanted_rank = level_rank(wanted)?;
    if top_level(wanted_rank)
        && let Some(found) = allowed
            .iter()
            .find(|c| level_rank(c).is_some_and(top_level))
    {
        return Some(found.as_str());
    }
    let mut best: Option<(&str, usize, usize)> = None;
    for candidate in allowed {
        let Some(rank) = level_rank(candidate) else {
            continue;
        };
        let distance = rank.abs_diff(wanted_rank);
        let better = match best {
            None => true,
            Some((_, best_rank, best_distance)) => {
                distance < best_distance || (distance == best_distance && rank < best_rank)
            }
        };
        if better {
            best = Some((candidate.as_str(), rank, distance));
        }
    }
    best.map(|(c, _, _)| c)
}

fn holds(haystack: &str, needle: &str) -> bool {
    haystack.to_lowercase().contains(&needle.to_lowercase())
}

pub fn matches(needle: &str, haystack: &str) -> bool {
    let needle: Vec<char> = needle.chars().flat_map(char::to_lowercase).collect();
    if needle.is_empty() {
        return true;
    }
    let mut at = 0;
    for c in haystack.chars().flat_map(char::to_lowercase) {
        if at == needle.len() {
            break;
        }
        if c == needle[at] {
            at += 1;
        }
    }
    at == needle.len()
}
