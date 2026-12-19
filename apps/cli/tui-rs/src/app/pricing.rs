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
