//! `omlx chat`: one prompt, streamed from the local model.

use std::io::{self, Write};

use serde_json::{json, Value};

use crate::catalog;
use crate::config;
use crate::http::{self, Request};
use crate::sse;

const USAGE: &str = "\
usage: omlx chat [flags] <prompt...>

flags:
    -m, --model <ID>     model to use (default: first model reported by OMLX)
    -s, --system <TEXT>  system prompt
        --no-stream      wait for the full answer instead of streaming
        --json           print the raw upstream JSON response (implies --no-stream)
    -h, --help           show this help
";

pub fn run(args: &[String]) -> Result<(), String> {
    let mut model: Option<String> = None;
    let mut system: Option<String> = None;
    let mut stream = true;
    let mut raw = false;
    let mut prompt: Vec<String> = Vec::new();

    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        match arg {
            "-m" | "--model" => {
                index += 1;
                model = Some(value_of(args, index, arg)?);
            }
            "-s" | "--system" => {
                index += 1;
                system = Some(value_of(args, index, arg)?);
            }
            "--no-stream" => stream = false,
            "--json" => {
                raw = true;
                stream = false;
            }
            "-h" | "--help" => {
                print!("{USAGE}");
                return Ok(());
            }
            other if other.starts_with('-') => {
                return Err(format!("unknown flag {other}\n{USAGE}"));
            }
            other => prompt.push(other.to_string()),
        }
        index += 1;
    }

    if prompt.is_empty() {
        return Err(format!("missing prompt\n{USAGE}"));
    }
    let prompt = prompt.join(" ");

    let config = config::resolve()?;
    let model = match model.or_else(|| config.model.clone()) {
        Some(model) => model,
        None => catalog::first_id(&config)?,
    };

    let mut messages: Vec<Value> = Vec::new();
    if let Some(system) = system {
        messages.push(json!({"role": "system", "content": system}));
    }
    messages.push(json!({"role": "user", "content": prompt}));

    let payload = json!({"model": model, "messages": messages, "stream": stream});
    let body = payload.to_string();
    let path = config.endpoint.joined("/chat/completions");
    let request = Request {
        method: "POST",
        path: &path,
        api_key: config.api_key.as_deref(),
        body: Some(body.as_bytes()),
        content_type: Some("application/json"),
    };

    let mut connection = http::open(&config.endpoint, &request)?;
    if connection.head.status != 200 {
        let body = connection.read_to_vec()?;
        return Err(http::upstream_error(connection.head.status, &body));
    }

    if stream {
        stream_answer(&mut connection)
    } else {
        let body = connection.read_to_vec()?;
        print_answer(&body, raw)
    }
}

fn value_of(args: &[String], index: usize, flag: &str) -> Result<String, String> {
    args.get(index)
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("{flag} needs a value"))
}

/// Print streaming deltas as they arrive. Falls back to the whole payload when
/// the upstream ignores `stream` and answers with a single JSON document.
fn stream_answer(connection: &mut http::Connection) -> Result<(), String> {
    let stdout = io::stdout();
    let mut out = stdout.lock();
    let mut decoder = sse::Decoder::new();
    let mut head: Vec<u8> = Vec::new();
    let mut wrote = false;

    connection.read_body(&mut |chunk| {
        if head.len() < 64 * 1024 {
            head.extend_from_slice(chunk);
        }
        for event in decoder.push(chunk) {
            if event.trim() == "[DONE]" {
                continue;
            }
            let value: Value = match serde_json::from_str(&event) {
                Ok(value) => value,
                Err(_) => continue,
            };
            if let Some(text) = value.pointer("/choices/0/delta/content").and_then(Value::as_str) {
                if !text.is_empty() {
                    out.write_all(text.as_bytes())?;
                    out.flush()?;
                    wrote = true;
                }
            }
        }
        Ok(())
    })?;

    if wrote {
        write_out(&mut out, b"\n")?;
        out.flush().map_err(write_error)?;
        return Ok(());
    }

    // Nothing streamed: the body is a single JSON document.
    match serde_json::from_slice::<Value>(&head) {
        Ok(value) => {
            if let Some(text) = value.pointer("/choices/0/message/content").and_then(Value::as_str) {
                write_out(&mut out, format!("{text}\n").as_bytes())?;
                out.flush().map_err(write_error)?;
                return Ok(());
            }
            write_out(&mut out, format!("{value}\n").as_bytes())?;
            out.flush().map_err(write_error)?;
            Ok(())
        }
        Err(err) => Err(format!("upstream sent no readable answer: {err}")),
    }
}

fn write_out(out: &mut impl Write, bytes: &[u8]) -> Result<(), String> {
    out.write_all(bytes).map_err(write_error)
}

fn write_error(err: io::Error) -> String {
    format!("writing output: {err}")
}

fn print_answer(body: &[u8], raw: bool) -> Result<(), String> {
    if raw {
        println!("{}", String::from_utf8_lossy(body).trim());
        return Ok(());
    }
    let value: Value = serde_json::from_slice(body)
        .map_err(|err| format!("invalid JSON from upstream: {err}"))?;
    match value.pointer("/choices/0/message/content").and_then(Value::as_str) {
        Some(text) => println!("{text}"),
        None => println!("{value}"),
    }
    Ok(())
}
