use std::collections::BTreeMap;
use std::collections::HashMap;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Control {
    pub id: String,
    pub label: String,
    pub values: Vec<String>,
    pub default: Option<String>,
    pub warning: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OfferPrice {
    pub input_micros: u64,
    pub output_micros: u64,
    pub cached_input_micros: Option<u64>,
    pub cache_write_micros: Option<u64>,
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
    pub price: Option<OfferPrice>,
    pub controls: Vec<Control>,
    pub is_default: bool,
    pub start_candidate: Option<bool>,
}

impl Offer {
    pub fn key(&self) -> &str {
        self.canonical.as_deref().unwrap_or(&self.model)
    }

    pub fn is_authoritative_metask(&self) -> bool {
        self.provider
            .eq_ignore_ascii_case(crate::route::start::METASK)
            && self.start_candidate == Some(true)
    }

    pub fn allows_effort(&self, effort: &str) -> bool {
        self.controls
            .iter()
            .find(|c| c.id == "reasoning_effort")
            .is_some_and(|c| c.values.iter().any(|v| v.eq_ignore_ascii_case(effort)))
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

fn price_of(v: &Value) -> Option<OfferPrice> {
    let price = v.get("price")?.as_object()?;
    let currency = price.get("currency").and_then(Value::as_str)?;
    if !currency.eq_ignore_ascii_case("USD") {
        return None;
    }
    if let Some(unit) = price.get("unit").and_then(Value::as_str)
        && unit != "per_million_tokens"
    {
        return None;
    }
    Some(OfferPrice {
        input_micros: price.get("input_micros").and_then(Value::as_u64)?,
        output_micros: price.get("output_micros").and_then(Value::as_u64)?,
        cached_input_micros: price.get("cached_input_micros").and_then(Value::as_u64),
        cache_write_micros: price.get("cache_write_micros").and_then(Value::as_u64),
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
            let provider = text(o, "provider")?;
            Some(Offer {
                offer_id: text(o, "offer_id")?,
                revision: o.get("offer_revision").and_then(Value::as_u64).unwrap_or(0),
                provider,
                channel: text(o, "channel").unwrap_or_default(),
                display_name: text(o, "display_name")
                    .and_then(|s| sanitize_display_name(&s))
                    .unwrap_or_else(|| model.clone()),
                canonical: text(o, "canonical_model"),
                model,
                protocol: text(o, "protocol").unwrap_or_default(),
                region: text(o, "region"),
                plan: text(o, "plan"),
                context_window: o
                    .get("limits")
                    .and_then(|l| l.get("context_window"))
                    .and_then(Value::as_u64),
                price: price_of(o),
                is_default: o.get("default").and_then(Value::as_bool).unwrap_or(false),
                start_candidate: o.get("start_candidate").and_then(Value::as_bool),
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
            Scope::Session => crate::l10n::picker_this_session(),
            Scope::Global => crate::l10n::picker_from_now_on(),
            Scope::Once => crate::l10n::picker_this_turn(),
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

    fn prev(self) -> Self {
        match self {
            Scope::Session => Scope::Once,
            Scope::Global => Scope::Session,
            Scope::Once => Scope::Global,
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
    pub effort_label: Option<String>,
    pub scope: Scope,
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
    DeleteWord,
    ClearFilter,
    CycleScope,
    CycleScopeBack,
    Retry,
    Char(char),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Listing {
    Shown,
    Resting,
    Unfolded,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Match {
    Scattered,
    WholeCompact,
    WholeLiteral,
}

impl Match {
    fn is_complete(self) -> bool {
        matches!(self, Match::WholeLiteral | Match::WholeCompact)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MatchGroup {
    Complete,
    Scattered,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ModelKey {
    pub provider: String,
    pub model: String,
}

impl ModelKey {
    pub fn new(provider: impl Into<String>, model: impl Into<String>) -> Self {
        Self {
            provider: provider.into(),
            model: model.into(),
        }
    }

    pub fn of(offer: &Offer) -> Self {
        Self {
            provider: offer.provider.clone(),
            model: offer.model.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ControlChoice {
    Default,
    Value(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlSlot {
    pub value: Option<String>,
    pub label: String,
}

pub const MAX_FILTER: usize = 64;
pub const LONG_LIST: usize = 40;

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Picker {
    pub offers: Vec<Offer>,
    search_index: Vec<OfferSearch>,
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
    choices: BTreeMap<(ModelKey, String), ControlChoice>,
    initial_current_effort: Option<String>,
    focus_current: bool,
    ready: Option<Vec<String>>,
    pub local_config: Option<String>,
    pub list_note: Option<super::openrouter::ListNote>,
    pub gateway: super::gateway_list::Shown,
}

impl Picker {
    pub fn open(current: Option<String>, effort: Option<&str>) -> Self {
        Self {
            current,
            page_rows: 10,
            focus_current: true,
            initial_current_effort: effort.map(str::to_string),
            ..Self::default()
        }
    }

    pub fn open_with_remembered(
        current: Option<String>,
        remembered: &BTreeMap<ModelKey, String>,
    ) -> Self {
        let mut picker = Self::open(current, None);
        for (key, value) in remembered {
            picker.choices.insert(
                (key.clone(), "reasoning_effort".to_string()),
                ControlChoice::Value(value.clone()),
            );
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
                self.search_index = self.offers.iter().map(OfferSearch::of).collect();
                if let Some(effort) = self.initial_current_effort.take()
                    && let Some(index) = self.current_index()
                {
                    let key = ModelKey::of(&self.offers[index]);
                    self.choices
                        .entry((key, "reasoning_effort".to_string()))
                        .or_insert(ControlChoice::Value(effort));
                }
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
                Err(crate::l10n::picker_keys_unknown(&reason))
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
        self.list(Listing::Shown)
    }

    pub fn resting_rows(&self) -> Vec<Row> {
        self.list(Listing::Resting)
    }

    pub fn tallest_list(&self) -> usize {
        let mut sites: BTreeMap<(&str, &str), Vec<Option<&str>>> = BTreeMap::new();
        for offer in &self.offers {
            let seen = sites.entry((&offer.provider, offer.key())).or_default();
            if !seen.contains(&offer.region.as_deref()) {
                seen.push(offer.region.as_deref());
            }
        }
        let routes = sites
            .values()
            .map(Vec::len)
            .filter(|&n| n >= 2)
            .max()
            .unwrap_or(0);
        self.list(Listing::Unfolded).len() + routes
    }

    fn list(&self, listing: Listing) -> Vec<Row> {
        let query_terms = if listing == Listing::Shown {
            compile_query(&self.filter)
        } else {
            Vec::new()
        };
        let filtering = !query_terms.is_empty();
        let has_index = self.search_index.len() == self.offers.len();
        let expanded = if listing == Listing::Shown {
            self.expanded.as_ref()
        } else {
            None
        };

        let mut provider_buckets: Vec<ProviderBucket<'_>> = Vec::new();
        let mut provider_index: HashMap<&str, usize> = HashMap::new();
        let mut metask_pos: Option<usize> = None;
        let mut active_provider_pos: Option<usize> = None;
        let mut any_complete = false;
        let mut expanded_routes: Vec<usize> = Vec::new();

        for (index, offer) in self.offers.iter().enumerate() {
            let p_idx = match provider_index.get(offer.provider.as_str()).copied() {
                Some(idx) => idx,
                None => {
                    let idx = provider_buckets.len();
                    if metask_pos.is_none()
                        && offer
                            .provider
                            .eq_ignore_ascii_case(crate::route::start::METASK)
                    {
                        metask_pos = Some(idx);
                    }
                    provider_index.insert(offer.provider.as_str(), idx);
                    provider_buckets.push(ProviderBucket {
                        provider: offer.provider.as_str(),
                        first_offer: index,
                        models: Vec::new(),
                        model_index: HashMap::new(),
                    });
                    idx
                }
            };

            let current = self.is_current(offer);
            if current && active_provider_pos.is_none() {
                active_provider_pos = Some(p_idx);
            }

            if let Some((exp_provider, exp_key)) = expanded
                && offer.provider.as_str() == exp_provider.as_str()
                && offer.key() == exp_key.as_str()
            {
                match expanded_routes
                    .iter()
                    .position(|&r| self.offers[r].region == offer.region)
                {
                    Some(site) => {
                        if current {
                            expanded_routes[site] = index;
                        }
                    }
                    None => expanded_routes.push(index),
                }
            }

            let offer_match = if filtering {
                let matched = if has_index {
                    classify_offer(offer, &self.search_index[index], &query_terms)
                } else {
                    let fallback = OfferSearch::of(offer);
                    classify_offer(offer, &fallback, &query_terms)
                };
                let Some(m) = matched else {
                    continue;
                };
                if m.is_complete() {
                    any_complete = true;
                }
                Some(m)
            } else {
                None
            };

            let bucket = &mut provider_buckets[p_idx];
            let key = offer.key();
            if let Some(&m_idx) = bucket.model_index.get(key) {
                let entry = &mut bucket.models[m_idx];
                entry.count += 1;
                if current && !entry.current {
                    entry.offer = index;
                }
                entry.current = entry.current || current;
                if offer_match > entry.best_match {
                    entry.best_match = offer_match;
                }
            } else {
                let m_idx = bucket.models.len();
                bucket.model_index.insert(key, m_idx);
                bucket.models.push(ModelGroup {
                    offer: index,
                    count: 1,
                    current,
                    best_match: offer_match,
                });
            }
        }

        let mut provider_order: Vec<usize> = (0..provider_buckets.len()).collect();
        let active_start = if let Some(pos) = metask_pos {
            provider_order[..=pos].rotate_right(1);
            1
        } else {
            0
        };
        if let Some(active_p_idx) = active_provider_pos
            && let Some(rel) = provider_order[active_start..]
                .iter()
                .position(|&p| p == active_p_idx)
        {
            let pos = active_start + rel;
            provider_order[active_start..=pos].rotate_right(1);
        }

        let wanted = filtering.then_some(if any_complete {
            MatchGroup::Complete
        } else {
            MatchGroup::Scattered
        });

        let mut out = Vec::new();
        for p_idx in provider_order {
            let bucket = &mut provider_buckets[p_idx];
            if let Some(tier) = wanted {
                bucket
                    .models
                    .retain(|entry| match (tier, entry.best_match) {
                        (MatchGroup::Complete, Some(m)) => m.is_complete(),
                        (MatchGroup::Scattered, Some(Match::Scattered)) => true,
                        _ => false,
                    });
            }
            if bucket.models.is_empty() {
                continue;
            }
            if bucket
                .provider
                .eq_ignore_ascii_case(crate::route::start::METASK)
            {
                sort_metask_by_vendor(&mut bucket.models, |entry| {
                    self.offers[entry.offer].model.clone()
                });
            }
            if wanted == Some(MatchGroup::Complete) {
                bucket.models.sort_by_key(|entry| {
                    usize::from(entry.best_match != Some(Match::WholeLiteral))
                });
            }
            if !bucket.provider.is_empty() {
                out.push(Row::Heading {
                    offer: bucket.first_offer,
                });
            }
            let start = out.len();
            for entry in &bucket.models {
                out.push(Row::Model {
                    offer: entry.offer,
                    count: entry.count,
                    current: entry.current,
                });
            }
            if !filtering {
                self.fold_long_list(&mut out, start, listing);
            }
            if let Some((exp_provider, exp_key)) = expanded
                && bucket.provider == exp_provider.as_str()
                && expanded_routes.len() >= 2
                && let Some(at) = find_model(&self.offers, &out[start..], exp_key.as_str())
                && let Row::Model {
                    offer: preferred,
                    count,
                    ..
                } = out[start + at]
                && count >= 2
            {
                let total = expanded_routes.len();
                for (n, &index) in expanded_routes.iter().enumerate() {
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
        }
        out
    }

    fn fold_long_list(&self, out: &mut Vec<Row>, start: usize, listing: Listing) {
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
        let open = match listing {
            Listing::Shown => self.open_more.as_deref() == Some(provider.as_str()),
            Listing::Resting => false,
            Listing::Unfolded => true,
        };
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
        let offer = self.focused_offer()?;
        self.highlighted_value(offer, spec)
    }

    pub fn slot_index(&self, offer: &Offer, spec: &Control) -> usize {
        let key = (ModelKey::of(offer), spec.id.clone());
        control_slot_index(spec, self.choices.get(&key))
    }

    pub fn is_untouched_default(&self, offer: &Offer, spec: &Control) -> bool {
        declared_default(spec).is_some()
            && !self
                .choices
                .contains_key(&(ModelKey::of(offer), spec.id.clone()))
    }

    pub fn route_fallback_note(&self, offer: &Offer, spec: &Control) -> Option<String> {
        let key = (ModelKey::of(offer), spec.id.clone());
        let Some(ControlChoice::Value(wanted)) = self.choices.get(&key) else {
            return None;
        };
        if spec.values.iter().any(|v| v.eq_ignore_ascii_case(wanted)) {
            return None;
        }
        let shown = control_value_label(spec, wanted);
        Some(crate::l10n::picker_not_on_route(&shown))
    }

    pub fn match_count(&self) -> usize {
        self.rows()
            .iter()
            .filter(|row| matches!(row, Row::Model { .. }))
            .count()
    }

    pub fn has_open_more(&self) -> bool {
        self.open_more.is_some()
    }

    fn highlighted_value<'a>(&self, offer: &Offer, spec: &'a Control) -> Option<&'a str> {
        let key = (ModelKey::of(offer), spec.id.clone());
        control_highlighted_value(spec, self.choices.get(&key))
    }

    fn committed_value<'a>(&self, offer: &Offer, spec: &'a Control) -> Option<&'a str> {
        let key = (ModelKey::of(offer), spec.id.clone());
        control_committed_value(spec, self.choices.get(&key))
    }

    pub fn on_key(&mut self, key: Key) -> Outcome {
        match key {
            Key::Cancel => Outcome::Closed,
            Key::Up => {
                let visible = self.rows();
                self.step(&visible, false)
            }
            Key::Down => {
                let visible = self.rows();
                self.step(&visible, true)
            }
            Key::PageUp => {
                let visible = self.rows();
                self.page(&visible, false)
            }
            Key::PageDown => {
                let visible = self.rows();
                self.page(&visible, true)
            }
            Key::Home => {
                let visible = self.rows();
                self.jump(&visible, false)
            }
            Key::End => {
                let visible = self.rows();
                self.jump(&visible, true)
            }
            Key::Left => self.adjust(false),
            Key::Right => self.adjust(true),
            Key::CycleScope => {
                self.scope = self.scope.next();
                Outcome::Redraw
            }
            Key::CycleScopeBack => {
                self.scope = self.scope.prev();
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
            Key::DeleteWord => self.delete_filter_word(),
            Key::ClearFilter => self.clear_filter(),
            Key::Escape => self.back(),
            Key::Char(c) => {
                if c.is_control() || self.filter.len() + c.len_utf8() > MAX_FILTER {
                    return Outcome::Ignored;
                }
                self.filter.push(c);
                self.focus_first();
                Outcome::Redraw
            }
            Key::Enter => {
                let visible = self.rows();
                self.advance(&visible)
            }
        }
    }

    pub fn wheel(&mut self, down: bool) -> Outcome {
        let visible = self.rows();
        self.step(&visible, down)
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

    fn delete_filter_word(&mut self) -> Outcome {
        if self.filter.is_empty() {
            return Outcome::Ignored;
        }
        while self
            .filter
            .chars()
            .next_back()
            .is_some_and(char::is_whitespace)
        {
            self.filter.pop();
        }
        while self
            .filter
            .chars()
            .next_back()
            .is_some_and(|c| c == '/' || c == '-')
        {
            self.filter.pop();
        }
        while self
            .filter
            .chars()
            .next_back()
            .is_some_and(|c| !c.is_whitespace() && c != '/' && c != '-')
        {
            self.filter.pop();
        }
        self.focus_first();
        Outcome::Redraw
    }

    fn clear_filter(&mut self) -> Outcome {
        if self.filter.is_empty() {
            return Outcome::Ignored;
        }
        let keep = self.cursor_row();
        self.filter.clear();
        self.window_top = 0;
        self.focus(keep);
        Outcome::Redraw
    }

    fn back(&mut self) -> Outcome {
        if !self.filter.is_empty() {
            return self.clear_filter();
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
        let Some(offer) = self.focused_offer().cloned() else {
            return Outcome::Ignored;
        };
        let Some(spec) = first_enumeration(&offer.controls).cloned() else {
            return Outcome::Ignored;
        };
        let slots = control_slots(&spec);
        let key = (ModelKey::of(&offer), spec.id.clone());
        let current = control_slot_index(&spec, self.choices.get(&key));
        let last = slots.len().saturating_sub(1);
        let next = if forward {
            (current + 1).min(last)
        } else {
            current.saturating_sub(1)
        };
        if next == current {
            return Outcome::Ignored;
        }
        let choice = match &slots[next].value {
            None => ControlChoice::Default,
            Some(v) => ControlChoice::Value(v.clone()),
        };
        self.choices.insert(key, choice);
        Outcome::Redraw
    }

    pub fn commit_now(&mut self) -> Outcome {
        let Some(offer) = self.focused_offer() else {
            return Outcome::Ignored;
        };
        let controls: Vec<(String, String)> = offer
            .controls
            .iter()
            .filter_map(|spec| {
                self.committed_value(offer, spec)
                    .map(|v| (spec.id.clone(), v.to_string()))
            })
            .collect();
        let effort_label = effort_label_for_controls(offer, &controls);
        Outcome::Commit(Commit {
            offer_id: offer.offer_id.clone(),
            revision: offer.revision,
            display_name: offer.display_name.clone(),
            controls,
            effort_label,
            scope: self.scope,
        })
    }
}

pub fn key_from_event(key: KeyEvent, allow_scope: bool, allow_refresh: bool) -> Option<Key> {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let alt = key.modifiers.contains(KeyModifiers::ALT);
    let foreign = key
        .modifiers
        .intersects(KeyModifiers::ALT | KeyModifiers::SUPER | KeyModifiers::META);
    match key.code {
        KeyCode::Char('c') if ctrl && !foreign => Some(Key::Cancel),
        KeyCode::Char('r') if ctrl && !foreign && allow_refresh => Some(Key::Retry),
        KeyCode::Char('h') if ctrl && !foreign => Some(Key::Backspace),
        KeyCode::Char('w') if ctrl && !foreign => Some(Key::DeleteWord),
        KeyCode::Char('u') if ctrl && !foreign => Some(Key::ClearFilter),
        KeyCode::Char('n') if ctrl && !foreign => Some(Key::Down),
        KeyCode::Char('p') if ctrl && !foreign => Some(Key::Up),
        KeyCode::Char(_) if ctrl || foreign => None,
        KeyCode::Char(c) => Some(Key::Char(c)),
        KeyCode::Up => Some(Key::Up),
        KeyCode::Down => Some(Key::Down),
        KeyCode::PageUp => Some(Key::PageUp),
        KeyCode::PageDown => Some(Key::PageDown),
        KeyCode::Home => Some(Key::Home),
        KeyCode::End => Some(Key::End),
        KeyCode::Left => Some(Key::Left),
        KeyCode::Right => Some(Key::Right),
        KeyCode::Enter => Some(Key::Enter),
        KeyCode::Esc => Some(Key::Escape),
        KeyCode::Backspace if alt || ctrl => Some(Key::DeleteWord),
        KeyCode::Backspace => Some(Key::Backspace),
        KeyCode::BackTab if allow_scope => Some(Key::CycleScopeBack),
        KeyCode::Tab if allow_scope && key.modifiers.contains(KeyModifiers::SHIFT) => {
            Some(Key::CycleScopeBack)
        }
        KeyCode::Tab if allow_scope => Some(Key::CycleScope),
        _ => None,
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

pub fn is_thinking_switch(spec: &Control) -> bool {
    spec.id == "reasoning_effort"
        && spec.label.eq_ignore_ascii_case("Thinking")
        && spec.values.len() == 2
        && spec.values.iter().any(|v| v.eq_ignore_ascii_case("none"))
        && spec.values.iter().any(|v| v.eq_ignore_ascii_case("medium"))
}

pub fn is_disable_only(spec: &Control) -> bool {
    spec.id == "reasoning_effort"
        && spec.values.len() == 1
        && spec.values[0].eq_ignore_ascii_case("none")
}

pub fn has_default_choice(spec: &Control) -> bool {
    declared_default(spec).is_none() || is_disable_only(spec)
}

pub fn control_value_label<'a>(spec: &Control, value: &'a str) -> &'a str {
    if is_thinking_switch(spec) {
        if value.eq_ignore_ascii_case("none") {
            return "off";
        }
        if value.eq_ignore_ascii_case("medium") {
            return "on";
        }
    } else if spec.id == "reasoning_effort" && value.eq_ignore_ascii_case("none") {
        return "off";
    }
    value
}

pub fn effort_label_for_controls(offer: &Offer, controls: &[(String, String)]) -> Option<String> {
    let (_, value) = controls
        .iter()
        .find(|(id, v)| id == "reasoning_effort" && !v.is_empty())?;
    let label = offer
        .controls
        .iter()
        .find(|c| c.id == "reasoning_effort")
        .map(|spec| control_value_label(spec, value))
        .unwrap_or_else(|| {
            if value.eq_ignore_ascii_case("none") {
                "off"
            } else {
                value.as_str()
            }
        });
    Some(label.to_string())
}

pub fn level_description(spec: &Control, slot: &ControlSlot) -> Option<&'static str> {
    if spec.id != "reasoning_effort" {
        return None;
    }
    match slot.value.as_deref() {
        None => Some(crate::l10n::picker_level_default()),
        Some(v) if v.eq_ignore_ascii_case("none") => Some(crate::l10n::picker_level_none()),
        Some(v) if v.eq_ignore_ascii_case("medium") && is_thinking_switch(spec) => {
            Some(crate::l10n::picker_level_on())
        }
        Some(v) if v.eq_ignore_ascii_case("minimal") => Some(crate::l10n::picker_level_minimal()),
        Some(v) if v.eq_ignore_ascii_case("low") => Some(crate::l10n::picker_level_low()),
        Some(v) if v.eq_ignore_ascii_case("medium") => Some(crate::l10n::picker_level_medium()),
        Some(v) if v.eq_ignore_ascii_case("high") => Some(crate::l10n::picker_level_high()),
        Some(v) if v.eq_ignore_ascii_case("xhigh") => Some(crate::l10n::picker_level_xhigh()),
        Some(v) if v.eq_ignore_ascii_case("max") => Some(crate::l10n::picker_level_max()),
        Some(_) => None,
    }
}

pub fn control_slots(spec: &Control) -> Vec<ControlSlot> {
    if spec.values.is_empty() {
        return Vec::new();
    }
    let mut slots = Vec::with_capacity(spec.values.len() + 1);
    if has_default_choice(spec) {
        slots.push(ControlSlot {
            value: None,
            label: "default".to_string(),
        });
    }
    for value in &spec.values {
        slots.push(ControlSlot {
            value: Some(value.clone()),
            label: control_value_label(spec, value).to_string(),
        });
    }
    slots
}

pub fn control_highlighted_value<'a>(
    spec: &'a Control,
    choice: Option<&ControlChoice>,
) -> Option<&'a str> {
    if spec.values.is_empty() {
        return None;
    }
    match choice {
        Some(ControlChoice::Default) => {
            if has_default_choice(spec) {
                None
            } else {
                declared_default(spec)
            }
        }
        Some(ControlChoice::Value(wanted)) => spec
            .values
            .iter()
            .find(|v| v.eq_ignore_ascii_case(wanted))
            .map(String::as_str)
            .or_else(|| declared_default(spec)),
        None => declared_default(spec),
    }
}

pub fn control_committed_value<'a>(
    spec: &'a Control,
    choice: Option<&ControlChoice>,
) -> Option<&'a str> {
    if spec.values.is_empty() {
        return None;
    }
    match choice {
        Some(ControlChoice::Value(wanted)) => spec
            .values
            .iter()
            .find(|v| v.eq_ignore_ascii_case(wanted))
            .map(String::as_str),
        Some(ControlChoice::Default) | None => None,
    }
}

pub fn control_slot_index(spec: &Control, choice: Option<&ControlChoice>) -> usize {
    let slots = control_slots(spec);
    match control_highlighted_value(spec, choice) {
        None => slots.iter().position(|s| s.value.is_none()).unwrap_or(0),
        Some(v) => slots
            .iter()
            .rposition(|s| {
                s.value
                    .as_deref()
                    .is_some_and(|c| c.eq_ignore_ascii_case(v))
            })
            .unwrap_or(0),
    }
}

fn canonical_positive_effort(text: &str) -> Option<&'static str> {
    match text {
        "minimal" => Some("minimal"),
        "low" => Some("low"),
        "medium" => Some("medium"),
        "high" => Some("high"),
        "xhigh" => Some("xhigh"),
        "max" => Some("max"),
        _ => None,
    }
}

pub fn control_from_gateway_reasoning(reasoning: &Value) -> Option<Control> {
    if reasoning["supported"].as_bool() != Some(true)
        || reasoning["translated"].as_bool() != Some(true)
    {
        return None;
    }
    let disable = reasoning["disable"]["supported"].as_bool() == Some(true);
    let declared = reasoning["default_effort"].as_str();
    match reasoning.get("efforts").and_then(Value::as_array) {
        Some(arr) if arr.is_empty() => {
            if !disable {
                return None;
            }
            let default = match declared {
                Some("none") => Some("none".to_string()),
                Some("medium") => Some("medium".to_string()),
                _ => None,
            };
            Some(Control {
                id: "reasoning_effort".to_string(),
                label: "Thinking".to_string(),
                values: vec!["none".to_string(), "medium".to_string()],
                default,
                warning: None,
            })
        }
        Some(arr) => {
            let mut positive: Vec<String> = Vec::new();
            for item in arr {
                if let Some(raw) = item.as_str()
                    && let Some(canon) = canonical_positive_effort(raw)
                    && !positive.iter().any(|existing| existing == canon)
                {
                    positive.push(canon.to_string());
                }
            }
            if positive.is_empty() {
                if !disable {
                    return None;
                }
                let default = declared
                    .filter(|d| *d == "none")
                    .map(|_| "none".to_string());
                return Some(Control {
                    id: "reasoning_effort".to_string(),
                    label: "Thinking".to_string(),
                    values: vec!["none".to_string()],
                    default,
                    warning: None,
                });
            }
            let mut values = Vec::with_capacity(positive.len() + usize::from(disable));
            if disable {
                values.push("none".to_string());
            }
            values.extend(positive);
            let default = declared.and_then(|d| {
                if d == "none" && disable {
                    Some("none".to_string())
                } else {
                    canonical_positive_effort(d)
                        .filter(|canon| values.iter().any(|v| v == canon))
                        .map(str::to_string)
                }
            });
            Some(Control {
                id: "reasoning_effort".to_string(),
                label: "Reasoning effort".to_string(),
                values,
                default,
                warning: None,
            })
        }
        None => {
            if !disable {
                return None;
            }
            let default = declared
                .filter(|d| *d == "none")
                .map(|_| "none".to_string());
            Some(Control {
                id: "reasoning_effort".to_string(),
                label: "Thinking".to_string(),
                values: vec!["none".to_string()],
                default,
                warning: None,
            })
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MetaskVendor {
    Anthropic,
    OpenAi,
    Google,
    DeepSeek,
    Zhipu,
    Tencent,
    Moonshot,
    Alibaba,
    Xiaomi,
    MiniMax,
    ByteDance,
    Xai,
    Meta,
    Mistral,
    StepFun,
}

fn has_prefix_boundary(text: &str, prefix: &str) -> bool {
    let Some(rest) = text.strip_prefix(prefix) else {
        return false;
    };
    match rest.as_bytes().first() {
        None => true,
        Some(&b) => matches!(b, b'-' | b'_' | b'.' | b' ' | b'/') || b.is_ascii_digit(),
    }
}

fn has_strict_prefix_boundary(text: &str, prefix: &str) -> bool {
    let Some(rest) = text.strip_prefix(prefix) else {
        return false;
    };
    match rest.as_bytes().first() {
        None => true,
        Some(&b) => matches!(b, b'-' | b'_' | b'.' | b' ' | b'/'),
    }
}

fn has_hy_prefix(text: &str) -> bool {
    let Some(rest) = text.strip_prefix("hy") else {
        return false;
    };
    let rest = rest.strip_prefix('-').unwrap_or(rest);
    rest.as_bytes().first().is_some_and(u8::is_ascii_digit)
}

fn has_digit_after(text: &str, prefix: &str) -> bool {
    text.strip_prefix(prefix)
        .and_then(|rest| rest.as_bytes().first())
        .is_some_and(u8::is_ascii_digit)
}

fn has_dash_or_digit_after(text: &str, prefix: &str) -> bool {
    text.strip_prefix(prefix)
        .and_then(|rest| rest.as_bytes().first())
        .is_some_and(|b| *b == b'-' || b.is_ascii_digit())
}

fn metask_vendor(model_id: &str) -> Option<MetaskVendor> {
    let trimmed = model_id.trim();
    let bare = trimmed.strip_prefix('~').unwrap_or(trimmed);
    let slug = bare.rsplit_once('/').map_or(bare, |(_, s)| s);
    let lower = slug.to_ascii_lowercase();
    if has_prefix_boundary(&lower, "claude") {
        Some(MetaskVendor::Anthropic)
    } else if has_prefix_boundary(&lower, "gpt")
        || has_prefix_boundary(&lower, "chatgpt")
        || has_strict_prefix_boundary(&lower, "o1")
        || has_strict_prefix_boundary(&lower, "o3")
        || has_strict_prefix_boundary(&lower, "o4")
    {
        Some(MetaskVendor::OpenAi)
    } else if has_prefix_boundary(&lower, "gemini") || has_prefix_boundary(&lower, "gemma") {
        Some(MetaskVendor::Google)
    } else if has_prefix_boundary(&lower, "deepseek") {
        Some(MetaskVendor::DeepSeek)
    } else if has_prefix_boundary(&lower, "glm")
        || has_prefix_boundary(&lower, "chatglm")
        || has_prefix_boundary(&lower, "codegeex")
    {
        Some(MetaskVendor::Zhipu)
    } else if has_prefix_boundary(&lower, "hunyuan") || has_hy_prefix(&lower) {
        Some(MetaskVendor::Tencent)
    } else if has_prefix_boundary(&lower, "kimi") || has_prefix_boundary(&lower, "moonshot") {
        Some(MetaskVendor::Moonshot)
    } else if has_prefix_boundary(&lower, "qwen")
        || has_prefix_boundary(&lower, "qwq")
        || has_prefix_boundary(&lower, "qvq")
    {
        Some(MetaskVendor::Alibaba)
    } else if has_prefix_boundary(&lower, "mimo") {
        Some(MetaskVendor::Xiaomi)
    } else if has_prefix_boundary(&lower, "minimax") || has_digit_after(&lower, "abab") {
        Some(MetaskVendor::MiniMax)
    } else if has_prefix_boundary(&lower, "doubao") {
        Some(MetaskVendor::ByteDance)
    } else if has_prefix_boundary(&lower, "grok") {
        Some(MetaskVendor::Xai)
    } else if has_prefix_boundary(&lower, "llama") {
        Some(MetaskVendor::Meta)
    } else if has_prefix_boundary(&lower, "mistral")
        || has_prefix_boundary(&lower, "mixtral")
        || has_prefix_boundary(&lower, "codestral")
        || has_prefix_boundary(&lower, "devstral")
        || has_prefix_boundary(&lower, "ministral")
        || has_prefix_boundary(&lower, "pixtral")
        || has_prefix_boundary(&lower, "magistral")
    {
        Some(MetaskVendor::Mistral)
    } else if has_dash_or_digit_after(&lower, "step") {
        Some(MetaskVendor::StepFun)
    } else {
        None
    }
}

fn parse_small_uint(text: &str) -> Option<u32> {
    if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let value: u32 = text.parse().ok()?;
    (value < 100).then_some(value)
}

fn token_version(token: &str) -> Option<((u32, u32, u32), bool)> {
    let digit_pos = token.bytes().position(|b| b.is_ascii_digit())?;
    if !token[..digit_pos].bytes().all(|b| b.is_ascii_alphabetic()) {
        return None;
    }
    let tail = &token[digit_pos..];
    let bytes = tail.as_bytes();
    let mut end = 0usize;
    let mut dot_count = 0usize;
    while end < bytes.len() {
        if bytes[end].is_ascii_digit() {
            end += 1;
        } else if bytes[end] == b'.'
            && end > 0
            && end + 1 < bytes.len()
            && bytes[end + 1].is_ascii_digit()
            && dot_count < 2
        {
            dot_count += 1;
            end += 1;
        } else {
            break;
        }
    }
    let numeric = &tail[..end];
    let suffix = &tail[end..];
    if matches!(suffix, "b" | "k" | "m" | "t") {
        return None;
    }
    if !suffix.is_empty() && !suffix.bytes().all(|b| b.is_ascii_alphabetic()) {
        return None;
    }
    let mut parts = numeric.split('.');
    let major = parse_small_uint(parts.next()?)?;
    let minor = match parts.next() {
        Some(p) => parse_small_uint(p)?,
        None => 0,
    };
    let patch = match parts.next() {
        Some(p) => parse_small_uint(p)?,
        None => 0,
    };
    let can_take_next = dot_count == 0 && suffix.is_empty();
    Some(((major, minor, patch), can_take_next))
}

pub(crate) fn sanitize_display_name(raw: &str) -> Option<String> {
    let clean = crate::term::title::sanitize(raw);
    (!clean.is_empty()).then_some(clean)
}

fn parse_ascii_digits(text: &str) -> Option<u32> {
    if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    text.parse().ok()
}

fn parse_full_date_token(token: &str) -> Option<u32> {
    if !token.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    match token.len() {
        8 => {
            let year: u32 = token[..4].parse().ok()?;
            let month: u32 = token[4..6].parse().ok()?;
            let day: u32 = token[6..8].parse().ok()?;
            ((2000..=2099).contains(&year) && (1..=12).contains(&month) && (1..=31).contains(&day))
                .then_some(year * 10_000 + month * 100 + day)
        }
        6 => {
            let yy: u32 = token[..2].parse().ok()?;
            let month: u32 = token[2..4].parse().ok()?;
            let day: u32 = token[4..6].parse().ok()?;
            ((20..=99).contains(&yy) && (1..=12).contains(&month) && (1..=31).contains(&day))
                .then_some((2000 + yy) * 10_000 + month * 100 + day)
        }
        _ => None,
    }
}

fn extract_date_stamp(tokens: &[&str], start: usize) -> Option<u32> {
    for i in start..tokens.len() {
        if let Some(full) = parse_full_date_token(tokens[i]) {
            return Some(full);
        }
        if tokens[i].len() == 4
            && let Some(year) = parse_ascii_digits(tokens[i])
            && (2000..=2099).contains(&year)
            && let (Some(m_tok), Some(d_tok)) = (tokens.get(i + 1), tokens.get(i + 2))
            && m_tok.len() == 2
            && d_tok.len() == 2
            && let (Some(month), Some(day)) = (parse_ascii_digits(m_tok), parse_ascii_digits(d_tok))
            && (1..=12).contains(&month)
            && (1..=31).contains(&day)
        {
            return Some(year * 10_000 + month * 100 + day);
        }
    }
    None
}

fn metask_recency(model_id: &str) -> (bool, Option<(u32, u32, u32)>, Option<u32>) {
    let trimmed = model_id.trim();
    let bare = trimmed.strip_prefix('~').unwrap_or(trimmed);
    let slug = bare.rsplit_once('/').map_or(bare, |(_, s)| s);
    let lower = slug.to_ascii_lowercase();
    let tokens: Vec<&str> = lower
        .split(['-', '_', ' ', ':'])
        .filter(|t| !t.is_empty())
        .collect();
    let is_latest = tokens.contains(&"latest");
    let mut version = None;
    let mut version_end = 0usize;
    for (i, token) in tokens.iter().enumerate() {
        let Some(((major, mut minor, mut patch), can_take_next)) = token_version(token) else {
            continue;
        };
        let mut consumed_end = i + 1;
        if can_take_next
            && let Some(next_minor) = tokens.get(i + 1).and_then(|t| parse_small_uint(t))
        {
            minor = next_minor;
            consumed_end = i + 2;
            if let Some(next_patch) = tokens.get(i + 2).and_then(|t| parse_small_uint(t)) {
                patch = next_patch;
                consumed_end = i + 3;
            }
        }
        version = Some((major, minor, patch));
        version_end = consumed_end;
        break;
    }
    let date = extract_date_stamp(&tokens, version_end);
    (is_latest, version, date)
}

#[derive(Clone, Copy)]
struct MetaskSortKey {
    unknown: usize,
    group: usize,
    is_latest: bool,
    version: Option<(u32, u32, u32)>,
    date: Option<u32>,
    index: usize,
}

pub(crate) fn sort_metask_by_vendor<T>(items: &mut [T], model_id: impl Fn(&T) -> String) {
    if items.len() <= 1 {
        return;
    }
    let mut vendor_order: Vec<MetaskVendor> = Vec::new();
    let mut keys: Vec<MetaskSortKey> = Vec::with_capacity(items.len());
    for (index, item) in items.iter().enumerate() {
        let id = model_id(item);
        match metask_vendor(&id) {
            Some(vendor) => {
                let group = match vendor_order.iter().position(|&v| v == vendor) {
                    Some(pos) => pos,
                    None => {
                        vendor_order.push(vendor);
                        vendor_order.len() - 1
                    }
                };
                let (is_latest, version, date) = metask_recency(&id);
                keys.push(MetaskSortKey {
                    unknown: 0,
                    group,
                    is_latest,
                    version,
                    date,
                    index,
                });
            }
            None => {
                keys.push(MetaskSortKey {
                    unknown: 1,
                    group: 0,
                    is_latest: false,
                    version: None,
                    date: None,
                    index,
                });
            }
        }
    }
    let mut order: Vec<usize> = (0..items.len()).collect();
    order.sort_by(|&a, &b| {
        let ka = keys[a];
        let kb = keys[b];
        ka.unknown
            .cmp(&kb.unknown)
            .then_with(|| ka.group.cmp(&kb.group))
            .then_with(|| kb.is_latest.cmp(&ka.is_latest))
            .then_with(|| kb.version.cmp(&ka.version))
            .then_with(|| ka.index.cmp(&kb.index))
    });
    let mut bucket_start = 0;
    while bucket_start < order.len() {
        let first = keys[order[bucket_start]];
        if first.unknown != 0 {
            break;
        }
        let mut bucket_end = bucket_start + 1;
        while bucket_end < order.len() {
            let next = keys[order[bucket_end]];
            if next.unknown != 0
                || next.group != first.group
                || next.is_latest != first.is_latest
                || next.version != first.version
            {
                break;
            }
            bucket_end += 1;
        }
        let bucket = &mut order[bucket_start..bucket_end];
        if bucket.len() >= 2 && bucket.iter().all(|&idx| keys[idx].date.is_some()) {
            bucket.sort_by(|&a, &b| {
                keys[b]
                    .date
                    .cmp(&keys[a].date)
                    .then_with(|| keys[a].index.cmp(&keys[b].index))
            });
        }
        bucket_start = bucket_end;
    }
    let mut done = vec![false; items.len()];
    for start in 0..items.len() {
        if done[start] {
            continue;
        }
        let mut cur = start;
        while !done[cur] {
            done[cur] = true;
            let next = order[cur];
            if !done[next] {
                items.swap(cur, next);
                cur = next;
            }
        }
    }
}

struct ModelGroup {
    offer: usize,
    count: usize,
    current: bool,
    best_match: Option<Match>,
}

struct ProviderBucket<'a> {
    provider: &'a str,
    first_offer: usize,
    models: Vec<ModelGroup>,
    model_index: HashMap<&'a str, usize>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct FieldSearch {
    lower: String,
    compact_keep_dots: String,
    compact_no_dots: String,
}

impl FieldSearch {
    fn of(text: &str) -> Self {
        Self {
            lower: text.to_lowercase(),
            compact_keep_dots: compact_with_boundaries(text, false),
            compact_no_dots: compact_with_boundaries(text, true),
        }
    }

    fn matches_literal(&self, term: &QueryTerm) -> bool {
        self.lower.contains(&term.raw_lower)
    }

    fn matches_compact(&self, term: &QueryTerm) -> bool {
        let Some(needle) = term.compact.as_deref() else {
            return false;
        };
        let haystack = if term.strip_dots {
            &self.compact_no_dots
        } else {
            &self.compact_keep_dots
        };
        haystack.contains(needle)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct OfferSearch {
    display_name: FieldSearch,
    canonical: Option<FieldSearch>,
    model: FieldSearch,
    provider: FieldSearch,
}

impl OfferSearch {
    fn of(offer: &Offer) -> Self {
        Self {
            display_name: FieldSearch::of(&offer.display_name),
            canonical: offer.canonical.as_deref().map(FieldSearch::of),
            model: FieldSearch::of(&offer.model),
            provider: FieldSearch::of(&offer.provider),
        }
    }

    fn any_literal(&self, term: &QueryTerm) -> bool {
        self.display_name.matches_literal(term)
            || self
                .canonical
                .as_ref()
                .is_some_and(|c| c.matches_literal(term))
            || self.model.matches_literal(term)
            || self.provider.matches_literal(term)
    }

    fn any_compact_only(&self, term: &QueryTerm) -> bool {
        self.display_name.matches_compact(term)
            || self
                .canonical
                .as_ref()
                .is_some_and(|c| c.matches_compact(term))
            || self.model.matches_compact(term)
            || self.provider.matches_compact(term)
    }
}

struct QueryTerm {
    raw_lower: String,
    strip_dots: bool,
    compact: Option<String>,
    scattered: Vec<char>,
}

fn compile_query(filter: &str) -> Vec<QueryTerm> {
    filter
        .split_whitespace()
        .map(|raw| {
            let strip_dots = !raw.contains('.');
            let compact_raw = compact_with_boundaries(raw, strip_dots);
            let compact = compact_raw
                .chars()
                .any(|c| c != '\0')
                .then_some(compact_raw);
            QueryTerm {
                raw_lower: raw.to_lowercase(),
                strip_dots,
                compact,
                scattered: raw.chars().flat_map(char::to_lowercase).collect(),
            }
        })
        .collect()
}

fn compact_with_boundaries(text: &str, strip_dots: bool) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        if c == '/' || c == ':' {
            out.push('\0');
        } else if c == '-' || c == '_' || c.is_whitespace() || (strip_dots && c == '.') {
            continue;
        } else {
            for lc in c.to_lowercase() {
                out.push(lc);
            }
        }
    }
    out
}

fn classify_offer(offer: &Offer, search: &OfferSearch, terms: &[QueryTerm]) -> Option<Match> {
    let mut all_literal = true;
    let mut all_compact = true;
    for term in terms {
        if search.any_literal(term) {
            continue;
        }
        all_literal = false;
        if !search.any_compact_only(term) {
            all_compact = false;
            break;
        }
    }
    if all_literal {
        return Some(Match::WholeLiteral);
    }
    if all_compact {
        return Some(Match::WholeCompact);
    }
    if terms.iter().all(|term| offer_term_scattered(offer, term)) {
        return Some(Match::Scattered);
    }
    None
}

fn offer_term_scattered(offer: &Offer, term: &QueryTerm) -> bool {
    matches_scattered_chars(&term.scattered, &offer.display_name)
        || offer
            .canonical
            .as_deref()
            .is_some_and(|c| matches_scattered_chars(&term.scattered, c))
        || matches_scattered_chars(&term.scattered, &offer.model)
        || matches_scattered_chars(&term.scattered, &offer.provider)
}

fn matches_scattered_chars(needle: &[char], haystack: &str) -> bool {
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

pub fn matches(needle: &str, haystack: &str) -> bool {
    let needle: Vec<char> = needle.chars().flat_map(char::to_lowercase).collect();
    matches_scattered_chars(&needle, haystack)
}
