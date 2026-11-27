//! `omlx models`: what the local server is currently offering.

use serde_json::Value;

use crate::catalog;
use crate::config;

const USAGE: &str = "\
usage: omlx-client models [flags]

flags:
    --status   add loaded state and real size (needs /models/status)
    --json     print JSON (for scripts); with --status the two are merged
    -h, --help
";

pub fn run(args: &[String]) -> Result<(), String> {
    let mut as_json = false;
    let mut with_status = false;
    for arg in args {
        match arg.as_str() {
            "--json" => as_json = true,
            "--status" => with_status = true,
            "-h" | "--help" => {
                print!("{USAGE}");
                return Ok(());
            }
            other => {
                return Err(format!("unexpected argument {other:?} for `omlx-client models`\n{USAGE}"));
            }
        }
    }

    let config = config::resolve()?;
    let mut models = catalog::fetch(&config)?;
    let status = if with_status { Some(catalog::status(&config)?) } else { None };

    if let Some(status) = &status {
        for model in models.iter_mut() {
            let id = model.get("id").and_then(Value::as_str).unwrap_or("").to_string();
            if let Some(entry) = status
                .iter()
                .find(|entry| entry.get("id").and_then(Value::as_str) == Some(id.as_str()))
            {
                if let Some(object) = model.as_object_mut() {
                    for key in ["loaded", "actual_size", "resident_estimated_size", "pinned"] {
                        if let Some(value) = entry.get(key) {
                            object.insert(key.to_string(), value.clone());
                        }
                    }
                }
            }
        }
    }

    if as_json {
        let array = Value::Array(models);
        let text = serde_json::to_string_pretty(&array)
            .map_err(|err| format!("cannot serialize models: {err}"))?;
        println!("{text}");
        return Ok(());
    }

    if models.is_empty() {
        eprintln!("omlx-client: no models reported by {}", config.base_url);
    }
    if status.is_some() {
        print!("{}", catalog::table_with_status(&models));
    } else {
        print!("{}", catalog::table(&models));
    }
    Ok(())
}
