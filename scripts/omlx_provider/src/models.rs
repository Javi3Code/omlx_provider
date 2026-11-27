//! `omlx models`: what the local server is currently offering.

use serde_json::Value;

use crate::catalog;
use crate::config;

const USAGE: &str = "\
usage: omlx-client models [--json]

flags:
    --json   print the upstream model objects as JSON (for scripts)
    -h, --help
";

pub fn run(args: &[String]) -> Result<(), String> {
    let mut as_json = false;
    for arg in args {
        match arg.as_str() {
            "--json" => as_json = true,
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
    let models = catalog::fetch(&config)?;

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
    print!("{}", catalog::table(&models));
    Ok(())
}
