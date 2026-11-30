//! `omlx-client doctor`: the procedure an agent (or a human) runs to find out
//! whether this is wired correctly, and what to do when it is not.
//!
//! Every check prints `ok`, `warn` or `FAIL` plus the next action, so the output
//! is usable as a handoff. `--json` gives the same as data.

use std::fs;
use std::path::PathBuf;

use serde_json::{json, Value};

use crate::catalog;
use crate::config::{self, Config};
use crate::http::{self, Request};

const USAGE: &str = "\
usage: omlx-client doctor [--json]

checks, in order:
    1. configuration resolves (which layer won)
    2. an api key is available
    3. the server answers and reports models
    4. the default model exists on the server
    5. the endpoint names answer
    6. Pi's models.json (when present) matches what the server serves

flags:
        --json   machine-readable result
    -h, --help

Exit code: 0 when nothing FAILed, 1 otherwise. Warnings do not fail the run.
";

struct Check {
    name: String,
    status: &'static str,
    detail: String,
    next: Option<String>,
}

impl Check {
    fn ok(name: impl Into<String>, detail: impl Into<String>) -> Self {
        Check { name: name.into(), status: "ok", detail: detail.into(), next: None }
    }
    fn warn(name: impl Into<String>, detail: impl Into<String>, next: impl Into<String>) -> Self {
        Check { name: name.into(), status: "warn", detail: detail.into(), next: Some(next.into()) }
    }
    fn failed(name: impl Into<String>, detail: impl Into<String>, next: impl Into<String>) -> Self {
        Check { name: name.into(), status: "FAIL", detail: detail.into(), next: Some(next.into()) }
    }
}

pub fn run(args: &[String]) -> Result<(), String> {
    let mut as_json = false;
    for arg in args {
        match arg.as_str() {
            "--json" => as_json = true,
            "-h" | "--help" => {
                print!("{USAGE}");
                return Ok(());
            }
            other => return Err(format!("unexpected argument {other:?} for `omlx-client doctor`\n{USAGE}")),
        }
    }

    let checks = diagnose();
    let failed = checks.iter().any(|check| check.status == "FAIL");

    if as_json {
        let payload = json!({
            "ok": !failed,
            "checks": checks.iter().map(|check| json!({
                "name": check.name,
                "status": check.status,
                "detail": check.detail,
                "next": check.next,
            })).collect::<Vec<_>>(),
        });
        println!("{payload}");
    } else {
        for check in &checks {
            println!("{:<5} {:<14} {}", check.status, check.name, check.detail);
            if let Some(next) = &check.next {
                println!("      {:<14} next: {next}", "");
            }
        }
        println!();
        if failed {
            println!("doctor: something is broken; fix the FAIL lines above.");
        } else {
            println!("doctor: everything checks out.");
        }
    }

    if failed {
        return Err("problems found (see the FAIL lines above)".to_string());
    }
    Ok(())
}

fn diagnose() -> Vec<Check> {
    let mut checks = Vec::new();

    let config = match config::resolve() {
        Ok(config) => config,
        Err(err) => {
            checks.push(Check::failed(
                "config",
                err.lines().next().unwrap_or("configuration did not resolve").to_string(),
                "bash bash/init-config.sh   (or export OMLX_BASE_URL/OMLX_API_KEY)",
            ));
            return checks;
        }
    };

    checks.push(Check::ok(
        "config",
        format!(
            "{}  [from {}]",
            config.base_url,
            config
                .config_file
                .as_ref()
                .map(|path| path.display().to_string())
                .unwrap_or_else(|| "environment".to_string())
        ),
    ));

    match config.api_key.as_ref() {
        Some(_) => checks.push(Check::ok("api key", format!("present [from {}]", config.api_key_source))),
        None => checks.push(Check::failed(
            "api key",
            "none available".to_string(),
            "set api_key_from in the config, or export OMLX_API_KEY",
        )),
    }

    let models = match catalog::fetch(&config) {
        Ok(models) => {
            checks.push(Check::ok(
                "server",
                format!("{} model(s) reported", models.len()),
            ));
            models
        }
        Err(err) => {
            checks.push(Check::failed(
                "server",
                err,
                "start OMLX (omlx start) or fix base_url in the config",
            ));
            return checks;
        }
    };

    let served: Vec<String> = models
        .iter()
        .filter_map(|model| model.get("id").and_then(Value::as_str).map(|id| id.to_string()))
        .collect();

    match &config.model {
        Some(model) if served.contains(model) => {
            checks.push(Check::ok("model", format!("{model} is served")))
        }
        Some(model) => checks.push(Check::warn(
            "model",
            format!("{model} is configured but not served"),
            format!("pick one of: {}", served.join(", ")),
        )),
        None if served.is_empty() => checks.push(Check::warn(
            "model",
            "no default configured and none served",
            "load a model in OMLX",
        )),
        None => checks.push(Check::ok(
            "model",
            format!("no default; chat will use {}", served[0]),
        )),
    }

    checks.push(endpoint_check(&config, &config.paths.models, "models"));
    checks.push(endpoint_check(&config, &config.paths.chat, "chat"));

    // The proxy check only runs when the config names a serve port: with no
    // `serve` section there is nothing to probe and nothing to report.
    if let Some(check) = serve_check(&config) {
        checks.push(check);
    }

    checks.push(pi_check(&served));
    checks
}

/// A HEAD-ish probe: a 404 means the name is wrong, anything else means the
/// route exists (auth or method errors included).
/// Probe the session-aware proxy when the config file configures one. Only an
/// explicit `"serve": {"port": ...}` triggers the check; the default port is
/// not probed (nothing says a proxy should be running).
fn serve_check(config: &Config) -> Option<Check> {
    let port = config_file_serve_port(config)?;
    let endpoint = match config::parse_base_url(&format!("http://127.0.0.1:{port}")) {
        Ok(endpoint) => endpoint,
        Err(_) => return None,
    };
    let request = Request {
        method: "GET",
        path: "/healthz",
        api_key: None,
        body: None,
        content_type: None,
    };
    // Loopback refused connections fail in milliseconds; no short timeout is
    // needed for the dead case.
    Some(match http::open(&endpoint, &request) {
        Ok(connection) if connection.head.status == 200 => {
            Check::ok("serve", format!("proxy answers on 127.0.0.1:{port}/healthz"))
        }
        Ok(connection) => Check::warn(
            "serve",
            format!("proxy on 127.0.0.1:{port} answered HTTP {}", connection.head.status),
            "check what else listens on that port",
        ),
        Err(_) => Check::warn(
            "serve",
            format!("proxy not answering on 127.0.0.1:{port}"),
            "omlx-client serve   (or remove serve.port from the config)",
        ),
    })
}

/// The serve port only as explicitly configured in the config file — `None`
/// when the file has no `serve` section, so the default port is never probed.
fn config_file_serve_port(config: &Config) -> Option<u16> {
    let path = config.config_file.as_ref()?;
    let text = std::fs::read_to_string(path).ok()?;
    let value: Value = serde_json::from_str(&text).ok()?;
    let port = value.pointer("/serve/port")?.as_u64()?;
    if (1..=65535).contains(&port) {
        Some(port as u16)
    } else {
        None
    }
}

fn endpoint_check(config: &Config, suffix: &str, label: &str) -> Check {
    let path = config.endpoint.joined(suffix);
    let request = Request {
        method: "GET",
        path: &path,
        api_key: config.api_key.as_deref(),
        body: None,
        content_type: None,
    };
    match http::open(&config.endpoint, &request) {
        Ok(connection) if connection.head.status == 404 => Check::failed(
            "paths",
            format!("{path} is not there"),
            format!("fix paths.{label} in the config"),
        ),
        // 405 means the route exists and only the method is wrong: probing a
        // generate endpoint with GET must not look like a missing endpoint.
        Ok(connection) if connection.head.status == 405 => {
            Check::ok("paths", format!("{path} answers (405: POST only)"))
        }
        Ok(_) => Check::ok("paths", format!("{path} answers")),
        Err(err) => Check::warn(
            "paths",
            format!("could not probe {path}: {err}"),
            "check the server by hand",
        ),
    }
}

fn pi_models_path() -> Option<PathBuf> {
    let home = std::env::var("HOME").ok()?;
    let path = PathBuf::from(home).join(".gentle-shell").join("agent").join("models.json");
    if path.is_file() {
        Some(path)
    } else {
        None
    }
}

fn pi_check(served: &[String]) -> Check {
    let Some(path) = pi_models_path() else {
        return Check::ok("pi", "no Pi models.json on this machine; nothing to wire");
    };
    let text = match fs::read_to_string(&path) {
        Ok(text) => text,
        Err(err) => {
            return Check::warn("pi", format!("cannot read {}: {err}", path.display()), "check permissions")
        }
    };
    let value: Value = match serde_json::from_str(&text) {
        Ok(value) => value,
        Err(err) => {
            return Check::warn("pi", format!("{} is not valid JSON: {err}", path.display()), "fix or restore the file")
        }
    };

    let configured: Vec<String> = value
        .pointer("/providers/omlx/models")
        .and_then(Value::as_array)
        .map(|models| {
            models
                .iter()
                .filter_map(|model| model.get("id").and_then(Value::as_str).map(|id| id.to_string()))
                .collect()
        })
        .unwrap_or_default();

    if configured.is_empty() {
        return Check::warn(
            "pi",
            "the omlx provider has no models",
            "omlx-sync   (or: bash integrations/pi/sync-models.sh)",
        );
    }

    let stale: Vec<&String> = configured.iter().filter(|id| !served.contains(id)).collect();
    if stale.is_empty() {
        Check::ok("pi", format!("{} model(s) in sync", configured.len()))
    } else {
        Check::warn(
            "pi",
            format!(
                "{} model(s) listed but not served: {}",
                stale.len(),
                stale.iter().map(|id| id.as_str()).collect::<Vec<_>>().join(", ")
            ),
            "omlx-sync",
        )
    }
}
