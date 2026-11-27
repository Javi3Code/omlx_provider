//! `omlx-client quant`: what the server knows about model weights and about the
//! best-known settings for this machine.
//!
//! Reads two admin endpoints: the quantization inventory (`/admin/api/oq/models`)
//! and, for one model, the recommended profile derived from community benchmarks
//! (`/admin/api/models/<id>/settings/optimal`).

use serde_json::Value;

use crate::config::{self, Config};
use crate::http::{self, Request};

const OQ_MODELS_PATH: &str = "/admin/api/oq/models";

const USAGE: &str = "\
usage: omlx-client quant [flags]

flags:
        --optimal <MODEL>   recommended settings for this machine, from benchmarks
        --json              print the raw upstream JSON
    -h, --help

'quant' lists every known model with its size, type and whether the weights are
quantized; '--optimal' answers what the server would pick for your chip.
";

pub fn run(args: &[String]) -> Result<(), String> {
    let mut as_json = false;
    let mut optimal: Option<String> = None;

    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--json" => as_json = true,
            "--optimal" => {
                index += 1;
                optimal = args.get(index).map(|value| value.trim().to_string());
                if optimal.as_deref().unwrap_or("").is_empty() {
                    return Err("--optimal needs a model id".to_string());
                }
            }
            "-h" | "--help" => {
                print!("{USAGE}");
                return Ok(());
            }
            other => return Err(format!("unexpected argument {other:?} for `omlx-client quant`\n{USAGE}")),
        }
        index += 1;
    }

    let config = config::resolve()?;
    match optimal {
        Some(model) => {
            let value = fetch(&config, &optimal_path(&model))?;
            if as_json {
                println!("{value}");
            } else {
                render_optimal(&value);
            }
        }
        None => {
            let value = fetch(&config, OQ_MODELS_PATH)?;
            if as_json {
                println!("{value}");
            } else {
                render_inventory(&value);
            }
        }
    }
    Ok(())
}

fn optimal_path(model: &str) -> String {
    format!("/admin/api/models/{model}/settings/optimal")
}

fn fetch(config: &Config, path: &str) -> Result<Value, String> {
    let request = Request {
        method: "GET",
        path,
        api_key: config.api_key.as_deref(),
        body: None,
        content_type: None,
    };
    match http::request_body(&config.endpoint, &request) {
        Ok(body) => serde_json::from_slice(&body)
            .map_err(|err| format!("invalid JSON from {path}: {err}")),
        Err(err) => Err(format!(
            "{err}\n  hint: {path} is an admin endpoint; it needs a recent OMLX and an admin key"
        )),
    }
}

fn text(value: &Value, key: &str) -> String {
    match value.get(key) {
        Some(Value::String(text)) => text.clone(),
        Some(Value::Bool(flag)) => {
            if *flag {
                "yes".to_string()
            } else {
                "no".to_string()
            }
        }
        Some(Value::Number(number)) => number.to_string(),
        _ => "-".to_string(),
    }
}

fn human_bytes(bytes: f64) -> String {
    const GB: f64 = 1024.0 * 1024.0 * 1024.0;
    if bytes >= GB {
        format!("{:.1} GB", bytes / GB)
    } else {
        format!("{:.0} MB", bytes / (1024.0 * 1024.0))
    }
}

fn render_inventory(payload: &Value) {
    let models = payload
        .get("all_models")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    if models.is_empty() {
        println!("no models known to the server");
        return;
    }

    let mut width = "NAME".len();
    for model in &models {
        width = width.max(text(model, "name").chars().count());
    }

    println!(
        "{:<width$}  {:>9}  {:<14}  {:<9}  {}",
        "NAME",
        "SIZE",
        "TYPE",
        "QUANTIZED",
        "OQH",
        width = width
    );
    for model in &models {
        let size = model
            .get("size")
            .and_then(Value::as_f64)
            .map(human_bytes)
            .or_else(|| model.get("size_formatted").and_then(Value::as_str).map(|text| text.to_string()))
            .unwrap_or_else(|| "-".to_string());
        let oqh = model
            .get("oqh_max_level")
            .and_then(Value::as_u64)
            .map(|level| format!("up to {level}"))
            .unwrap_or_else(|| text(model, "oqh_supported"));
        println!(
            "{:<width$}  {:>9}  {:<14}  {:<9}  {}",
            text(model, "name"),
            size,
            text(model, "model_type"),
            text(model, "is_quantized"),
            oqh,
            width = width
        );
    }
}

fn render_optimal(payload: &Value) {
    if payload.get("found").and_then(Value::as_bool) == Some(false) {
        println!("the server has no recommendation for this model yet");
        return;
    }

    let device = payload.get("device").cloned().unwrap_or(Value::Null);
    let chip = text(&device, "chip_name");
    let variant = text(&device, "chip_variant");
    let memory = text(&device, "memory_gb");
    println!("model    {}", text(payload, "model_name"));
    println!("device   {chip} {variant} · {memory} GB");
    if let Some(context) = payload.get("context_length").and_then(Value::as_u64) {
        println!("context  {context}");
    }

    let rows = payload
        .get("by_pp")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if rows.is_empty() {
        return;
    }

    println!();
    println!("{:>9}  {:>8}  {:>8}  {:<16}  {}", "QUANT", "PP tok/s", "TG tok/s", "PROFILE", "OMLX");
    for row in &rows {
        println!(
            "{:>9}  {:>8.1}  {:>8.1}  {:<16}  {}",
            text(row, "quantization"),
            row.get("pp_tps").and_then(Value::as_f64).unwrap_or(0.0),
            row.get("tg_tps").and_then(Value::as_f64).unwrap_or(0.0),
            text(row, "context_profile"),
            text(row, "omlx_version")
        );
    }

    if let Some(url) = rows
        .iter()
        .find_map(|row| row.get("benchmark_url").and_then(Value::as_str))
    {
        println!("\nbenchmark {url}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn formats_sizes_in_gb() {
        assert_eq!(human_bytes(22_134_045_633.0), "20.6 GB");
        assert_eq!(human_bytes(512.0 * 1024.0 * 1024.0), "512 MB");
    }

    #[test]
    fn reads_booleans_as_words() {
        let model = json!({"is_quantized": true, "name": "m"});
        assert_eq!(text(&model, "is_quantized"), "yes");
        assert_eq!(text(&model, "missing"), "-");
    }

    #[test]
    fn builds_the_optimal_path() {
        assert_eq!(
            optimal_path("m-1"),
            "/admin/api/models/m-1/settings/optimal"
        );
    }
}
