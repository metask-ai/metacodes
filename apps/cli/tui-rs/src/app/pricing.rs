use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rates {
    pub input_per_mtok: f64,
    pub output_per_mtok: f64,
    pub cache_read_per_mtok: f64,
    pub cache_write_per_mtok: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ModelPrice {
    pub model: String,
    pub rates: Rates,
}

const FREE: Rates = Rates {
    input_per_mtok: 0.0,
    output_per_mtok: 0.0,
    cache_read_per_mtok: 0.0,
    cache_write_per_mtok: 0.0,
};

const SONNET: Rates = Rates {
    input_per_mtok: 3.0,
    output_per_mtok: 15.0,
    cache_read_per_mtok: 0.30,
    cache_write_per_mtok: 3.75,
};

const OPUS: Rates = Rates {
    input_per_mtok: 15.0,
    output_per_mtok: 75.0,
    cache_read_per_mtok: 1.50,
    cache_write_per_mtok: 18.75,
};

const HAIKU: Rates = Rates {
    input_per_mtok: 1.0,
    output_per_mtok: 5.0,
    cache_read_per_mtok: 0.10,
    cache_write_per_mtok: 1.25,
};

pub fn rate_for(model: &str) -> Option<Rates> {
    let lower = model.to_ascii_lowercase();
    if lower.ends_with(":free") {
        return Some(FREE);
    }
    if !lower.contains("claude") {
        return None;
    }
    if lower.contains("opus") {
        return Some(OPUS);
    }
    if lower.contains("haiku") {
        return Some(HAIKU);
    }
    if lower.contains("sonnet") {
        return Some(SONNET);
    }
    None
}

fn configured_rates(prices: &[ModelPrice], model: &str) -> Option<Rates> {
    if let Some(p) = prices.iter().find(|p| p.model == model) {
        return Some(p.rates);
    }
    let bare = model.split_once('/').map(|(_, rest)| rest)?;
    prices.iter().find(|p| p.model == bare).map(|p| p.rates)
}

pub fn effective_rates(prices: &[ModelPrice], model: &str) -> Option<Rates> {
    configured_rates(prices, model).or_else(|| rate_for(model))
}

pub fn effective_rates_with_offer(
    prices: &[ModelPrice],
    offer: Option<&super::model_picker::Offer>,
    model: &str,
) -> Option<Rates> {
    configured_rates(prices, model)
        .or_else(|| {
            offer
                .filter(|o| o.model == model || o.canonical.as_deref() == Some(model))
                .and_then(|o| o.price)
                .map(super::model_picker::OfferPrice::rates)
        })
        .or_else(|| rate_for(model))
}

pub fn compute_cost(
    rates: Rates,
    input: u64,
    output: u64,
    cache_read: u64,
    cache_write: u64,
) -> f64 {
    let per = |tokens: u64, rate: f64| tokens as f64 / 1_000_000.0 * rate;
    per(input, rates.input_per_mtok)
        + per(output, rates.output_per_mtok)
        + per(cache_read, rates.cache_read_per_mtok)
        + per(cache_write, rates.cache_write_per_mtok)
}

fn price_field(
    fields: &serde_json::Map<String, serde_json::Value>,
    name: &str,
) -> Result<Option<f64>, ()> {
    match fields.get(name) {
        None => Ok(None),
        Some(v) => match v.as_f64() {
            Some(f) if f >= 0.0 && f.is_finite() => Ok(Some(f)),
            _ => Err(()),
        },
    }
}

pub fn parse_configured(config_json: &str) -> Option<Vec<ModelPrice>> {
    parse_table(config_json).ok()
}

fn parse_table(config_json: &str) -> Result<Vec<ModelPrice>, ()> {
    let root: serde_json::Value = serde_json::from_str(config_json).map_err(|_| ())?;
    let root = root.as_object().ok_or(())?;
    let Some(table) = root.get("model_prices") else {
        return Ok(Vec::new());
    };
    let table = table.as_object().ok_or(())?;
    let mut out = Vec::new();
    for (model, fields) in table {
        let fields = fields.as_object().ok_or(())?;
        if fields.keys().any(|k| {
            !matches!(
                k.as_str(),
                "input" | "output" | "cached_input" | "cache_write"
            )
        }) {
            return Err(());
        }
        let input = price_field(fields, "input")?.ok_or(())?;
        let output = price_field(fields, "output")?.ok_or(())?;
        out.push(ModelPrice {
            model: model.clone(),
            rates: Rates {
                input_per_mtok: input,
                output_per_mtok: output,
                cache_read_per_mtok: price_field(fields, "cached_input")?.unwrap_or(input),
                cache_write_per_mtok: price_field(fields, "cache_write")?.unwrap_or(input),
            },
        });
    }
    Ok(out)
}

pub fn load_configured(state_root: &Path) -> Vec<ModelPrice> {
    std::fs::read_to_string(state_root.join("config.json"))
        .ok()
        .and_then(|text| parse_configured(&text))
        .unwrap_or_default()
}
