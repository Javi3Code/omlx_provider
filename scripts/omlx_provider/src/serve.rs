//! `omlx-client serve`: a session-aware proxy in front of the OMLX server.
//!
//! A client points at `http://127.0.0.1:<port>` (same path prefix as the
//! upstream base URL) and every request is forwarded with this binary's own
//! credentials — the client's key never reaches the upstream. Streaming
//! answers pass through byte for byte, so SSE keeps its cadence. `/healthz`
//! answers locally, without touching the upstream.
//!
//! This is deliberately not a second `omlx serve`: the proxy exists to watch
//! sessions. Per-session usage tracking and acting on it arrive with the
//! detection work; this module provides the pipe they will flow through.

use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;

use serde_json::{json, Value};

use crate::config::{self, Config};
use crate::http::{self, Request};
use jai_inference_rate_limiter_adapter::RateLimiter;

const USAGE: &str = "\
usage: omlx-client serve [--port N]

    --port <N>    port to listen on (default: 8080)
    -h, --help

Sits between an OpenAI-compatible client and the OMLX server: every
request is forwarded to the configured base URL with this binary's
credentials, and streaming answers pass through unchanged. /healthz
answers locally without touching the upstream.

The client must use the same path prefix as the upstream base URL.
";

const DEFAULT_PORT: u16 = 8080;
/// Requests carry a whole conversation; generous, but not unbounded.
const MAX_BODY_BYTES: usize = 64 * 1024 * 1024;

pub fn run(args: &[String]) -> Result<(), String> {
    let mut port = DEFAULT_PORT;
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        match arg {
            "--port" => {
                let value = args.get(index + 1).ok_or_else(|| "--port needs a value".to_string())?;
                port = value
                    .parse::<u16>()
                    .ok()
                    .filter(|port| *port > 0)
                    .ok_or_else(|| format!("--port expects a number between 1 and 65535, got {value:?}"))?;
                index += 1;
            }
            "-h" | "--help" => {
                print!("{USAGE}");
                std::process::exit(0);
            }
            other => return Err(format!("unknown flag {other}\n{USAGE}")),
        }
        index += 1;
    }

    let config = Arc::new(config::resolve()?);
    let limiter = Arc::new(RateLimiter::new(config.limits.adapter_config()));
    let listener = TcpListener::bind(("127.0.0.1", port))
        .map_err(|err| format!("cannot listen on 127.0.0.1:{port}: {err}"))?;
    eprintln!(
        "omlx-client: proxying http://127.0.0.1:{port} -> {} (max {} concurrent{})",
        config.base_url,
        config.limits.max_concurrent,
        config
            .limits
            .max_requests_per_minute
            .map_or(String::new(), |rpm| format!(", max {rpm} requests/min"))
    );

    // One thread per connection: requests are long-lived streams, and the
    // upstream half of each one blocks for the whole generation. The rate
    // limiter bounds how many of them touch the upstream at once.
    for stream in listener.incoming() {
        let Ok(stream) = stream else { continue };
        let config = Arc::clone(&config);
        let limiter = Arc::clone(&limiter);
        std::thread::spawn(move || handle(stream, &config, &limiter));
    }
    Ok(())
}

fn handle(mut client: TcpStream, config: &Config, limiter: &RateLimiter) {
    if let Err(err) = route(&mut client, config, limiter) {
        eprintln!("omlx-client: {err}");
    }
}

fn route(client: &mut TcpStream, config: &Config, limiter: &RateLimiter) -> Result<(), String> {
    let mut reader = BufReader::new(
        client
            .try_clone()
            .map_err(|err| format!("cannot use the connection: {err}"))?,
    );
    let head = http::read_request_head(&mut reader)
        .map_err(|err| format!("reading the request head: {err}"))?;

    // Health is the proxy's own: it must answer while the upstream is down.
    if head.path.split('?').next() == Some("/healthz") {
        return write_json(client, 200, &json!({"ok": true}));
    }

    let body = match read_request_body(&mut reader, &head) {
        Ok(body) => body,
        Err(failure) => {
            let _ = write_json(client, failure.0, &json!({"error": {"message": failure.1}}));
            return Err(failure.1);
        }
    };

    // The lease spans the whole upstream exchange and drops when this frame
    // ends: concurrency and RPM are enforced against the OMLX server, while
    // a slow client reading its own body stays free. Blocking here is the
    // point: a full proxy applies backpressure instead of shedding load.
    let _lease = match acquire_lease(limiter) {
        Ok(lease) => lease,
        Err(err) => {
            let _ = write_json(client, 503, &json!({"error": {"message": err}}));
            return Err(err);
        }
    };

    let request = Request {
        method: &head.method,
        path: &head.path,
        api_key: config.api_key.as_deref(),
        body: body.as_deref(),
        content_type: head.header("content-type"),
    };

    let mut upstream = match http::open(&config.endpoint, &request) {
        Ok(connection) => connection,
        Err(err) => {
            let _ = write_json(client, 502, &json!({"error": {"message": err}}));
            return Err(format!("upstream request failed: {err}"));
        }
    };

    let content_type = upstream
        .head
        .header("content-type")
        .unwrap_or("application/json")
        .to_string();
    http::write_response_head(client, upstream.head.status, &content_type)
        .map_err(|err| format!("writing the response head: {err}"))?;

    // Forward body bytes as they arrive and flush each chunk, so a streamed
    // answer reaches the client at the upstream's cadence, not ours.
    let mut writer = FlushWriter { stream: client };
    upstream
        .read_body(&mut |chunk| {
            writer.write_all(chunk)?;
            writer.flush()
        })
        .map_err(|err| format!("forwarding the response body: {err}"))?;
    Ok(())
}

/// Acquire a rate-limit lease for forwarding one request. Blocks while the
/// limiter is at capacity (backpressure). `Err` only for a misconfigured
/// (zero-limit) setup, which the proxy answers with 503 instead of hanging.
fn acquire_lease(
    limiter: &RateLimiter,
) -> Result<jai_inference_rate_limiter_adapter::Slot, String> {
    limiter
        .acquire()
        .map_err(|err| format!("rate limiter rejected the request: {err}"))
}

/// A client-side failure the proxy can still answer with a status code.
type ClientError = (u16, String);

/// Read an inbound request body by `Content-Length`. Loopback clients (curl,
/// SDKs) always send one; chunked uploads are refused rather than misparsed.
fn read_request_body<R: BufRead>(reader: &mut R, head: &http::RequestHead) -> Result<Option<Vec<u8>>, ClientError> {
    if let Some(encoding) = head.header("transfer-encoding") {
        if encoding.to_ascii_lowercase().contains("chunked") {
            let message = "chunked request bodies are not supported".to_string();
            return Err((501, message));
        }
    }
    let Some(raw) = head.header("content-length") else { return Ok(None) };
    let length: usize = raw
        .trim()
        .parse()
        .map_err(|_| (400u16, format!("invalid Content-Length {raw:?}")))?;
    if length == 0 {
        return Ok(Some(Vec::new()));
    }
    if length > MAX_BODY_BYTES {
        return Err((413, format!("request body of {length} bytes exceeds the {MAX_BODY_BYTES}-byte limit")));
    }
    let mut buffer = vec![0u8; length];
    reader
        .read_exact(&mut buffer)
        .map_err(|err| (400u16, format!("reading the request body: {err}")))?;
    Ok(Some(buffer))
}

/// Write a JSON body with the proxy's own framing: close-delimited.
fn write_json(client: &mut TcpStream, status: u16, value: &Value) -> Result<(), String> {
    http::write_response_head(client, status, "application/json")
        .map_err(|err| format!("writing the response head: {err}"))?;
    let body = format!("{}\n", value);
    client
        .write_all(body.as_bytes())
        .and_then(|_| client.flush())
        .map_err(|err| format!("writing the response body: {err}"))
}

/// Flushes after every write: `Write::flush` on a `TcpStream` is a no-op, so
/// this is what actually pushes each SSE event out immediately.
struct FlushWriter<'a> {
    stream: &'a mut TcpStream,
}

impl Write for FlushWriter<'_> {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.stream.write(bytes)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.stream.flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use jai_inference_rate_limiter_adapter as adapter;

    fn limiter(max_concurrent: usize) -> adapter::RateLimiter {
        adapter::RateLimiter::new(
            adapter::Config::builder()
                .max_concurrent(max_concurrent)
                .slot_ttl(std::time::Duration::from_secs(600))
                .build(),
        )
    }

    /// A misconfigured (zero-capacity) limiter must surface as an error the
    /// proxy can answer with 503 — never a hang.
    #[test]
    fn zero_capacity_is_an_error_not_a_hang() {
        assert!(acquire_lease(&limiter(0)).is_err());
    }

    /// With capacity, the lease is granted and held RAII.
    #[test]
    fn capacity_grants_the_lease() {
        let _lease = acquire_lease(&limiter(1)).expect("capacity must admit");
    }
}
