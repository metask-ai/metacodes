use std::collections::BTreeMap;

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

impl OfferPrice {
    pub fn rates(self) -> super::pricing::Rates {
        let input = self.input_micros as f64 / 1_000_000.0;
        let output = self.output_micros as f64 / 1_000_000.0;
        super::pricing::Rates {
            input_per_mtok: input,
            output_per_mtok: output,
            cache_read_per_mtok: self
                .cached_input_micros
                .map_or(input, |m| m as f64 / 1_000_000.0),
            cache_write_per_mtok: self
                .cache_write_micros
                .map_or(input, |m| m as f64 / 1_000_000.0),
        }
    }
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Match {
    Whole,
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
        let mut out = Vec::new();
        let providers = self.providers();
        if listing != Listing::Shown || self.filter.is_empty() {
            for first in providers {
                let start = out.len();
                let provider = &self.offers[first].provider;
                let heading = usize::from(!provider.is_empty());
                if heading > 0 {
                    out.push(Row::Heading { offer: first });
                }
                self.model_rows(&mut out, provider, None, listing);
                if out.len() == start + heading {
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
                let heading = usize::from(!provider.is_empty());
                if heading > 0 {
                    out.push(Row::Heading { offer: first });
                }
                self.model_rows(&mut out, provider, Some(Match::Whole), listing);
                self.model_rows(&mut out, provider, Some(Match::Scattered), listing);
                if out.len() == start + heading {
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

    fn model_rows(
        &self,
        out: &mut Vec<Row>,
        provider: &str,
        tier: Option<Match>,
        listing: Listing,
    ) {
        let start = out.len();
        for (index, offer) in self.offers.iter().enumerate() {
            if offer.provider != provider
                || (listing == Listing::Shown && !self.matches_offer(offer))
            {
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
        if tier.is_none() && (listing != Listing::Shown || self.filter.is_empty()) {
            self.fold_long_list(out, start, listing);
        }
        if listing != Listing::Shown {
            return;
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
        Some(format!("{shown} not on this route"))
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
            Key::Enter => self.advance(&visible),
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
        KeyCode::Backspace if alt => Some(Key::DeleteWord),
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
        None => Some("Use the model's default reasoning depth"),
        Some(v) if v.eq_ignore_ascii_case("none") => {
            Some("No reasoning; fastest replies, lowest cost")
        }
        Some(v) if v.eq_ignore_ascii_case("medium") && is_thinking_switch(spec) => {
            Some("Enable thinking before answering")
        }
        Some(v) if v.eq_ignore_ascii_case("minimal") => {
            Some("Briefest thinking pass for simple tasks")
        }
        Some(v) if v.eq_ignore_ascii_case("low") => Some("Light reasoning for everyday questions"),
        Some(v) if v.eq_ignore_ascii_case("medium") => Some("Balanced reasoning speed and depth"),
        Some(v) if v.eq_ignore_ascii_case("high") => Some("Deep reasoning for multi-step problems"),
        Some(v) if v.eq_ignore_ascii_case("xhigh") => Some("Extended reasoning for hard problems"),
        Some(v) if v.eq_ignore_ascii_case("max") => {
            Some("Maximum reasoning depth; slowest, highest cost")
        }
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
