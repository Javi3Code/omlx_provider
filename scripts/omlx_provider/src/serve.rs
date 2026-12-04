//! `omlx-client serve`: a session-aware proxy in front of the OMLX server.
//!
//! A client points at `http://127.0.0.1:<port>` (same path prefix as the
//! upstream base URL) and every request is forwarded with this binary's own
//! credentials — the client's key never reaches the upstream. Streaming
//! answers pass through byte for byte, so SSE keeps its cadence. `/healthz`
//! answers locally, without touching the upstream.
//!
//! This is deliberately not a second `omlx serve`: the proxy exists to watch
//! sessions. Every chat turn is attributed to a session (model plus the
//! conversation's stable prefix), its upstream usage is recorded with a
//! rolling baseline, verdicts are served on `/sessions`, and `--sessions-log`
//! appends one JSON line per turn for later analysis.

use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use serde_json::{json, Map, Value};

use crate::catalog;
use crate::compact;
use crate::config::{self, Config};
use crate::http::{self, Request};
use crate::sessions::{self, session_key, Usage};
use crate::sse;
use jai_inference_rate_limiter_adapter::RateLimiter;

const USAGE: &str = "\
usage: omlx-client serve [--port N] [--sessions-log PATH] [--request-log PATH]

    --port <N>              port to listen on (default: 8080, config serve.port);
                            1-65535, not 0
    --sessions-log <PATH>   append one JSON line per chat turn to this file
                            (default: config serve.sessions_log)
    --request-log <PATH>    append one JSON line per chat request to this file
                            (default: config serve.request_log)
    -h, --help

Sits between an OpenAI-compatible client and the OMLX server: every
request is forwarded to the configured base URL with this binary's
credentials, and streaming answers pass through unchanged. /healthz
answers locally; GET /sessions reports every session the proxy has
seen, its per-turn usage, baseline speed and degradation verdict.
Detection thresholds (degrade_ratio, baseline_turns, degrade_min_turns)
come from the config serve section; CLI flags beat the config.

The client must use the same path prefix as the upstream base URL.
";

const MAX_BODY_BYTES: usize = 64 * 1024 * 1024;
/// Non-streaming responses are buffered for usage parsing up to this size.
/// Beyond it the buffer stops growing and that turn reports no usage: a chat
/// answer over 1 MiB is rare, and capping keeps memory bounded per request.
/// (Streaming answers are unaffected: usage is read from SSE events.)
const MAX_CAPTURE_BYTES: usize = 1024 * 1024;

/// What the proxy learned about one chat request before forwarding it.
struct ChatWatch {
    model: String,
    session: String,
    stream: bool,
    messages: Vec<Value>,
}

pub fn run(args: &[String]) -> Result<(), String> {
    let mut port: Option<u16> = None;
    let mut sessions_log: Option<String> = None;
    let mut request_log: Option<String> = None;
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        match arg {
            "--port" => {
                let value = args.get(index + 1).ok_or_else(|| "--port needs a value".to_string())?;
                port = Some(
                    value
                        .parse::<u16>()
                        .ok()
                        .filter(|port| *port > 0)
                        .ok_or_else(|| format!("--port expects a number between 1 and 65535, got {value:?}"))?,
                );
                index += 1;
            }
            "--sessions-log" => {
                let value = args.get(index + 1).ok_or_else(|| "--sessions-log needs a value".to_string())?;
                sessions_log = Some(value.clone());
                index += 1;
            }
            "--request-log" => {
                let value = args.get(index + 1).ok_or_else(|| "--request-log needs a value".to_string())?;
                request_log = Some(value.clone());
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
    // Config values are the defaults; explicit CLI flags win over both.
    let port = port.unwrap_or(config.serve.port);
    let sessions_log = sessions_log.or_else(|| config.serve.sessions_log.clone());
    let request_log = request_log.or_else(|| config.serve.request_log.clone());
    let limiter = Arc::new(RateLimiter::new(config.limits.adapter_config()));
    let thresholds = sessions::Thresholds {
        baseline_window: config.serve.baseline_turns,
        degrade_after_turns: config.serve.degrade_min_turns,
        degrade_ratio: config.serve.degrade_ratio,
    };
    let mut tracker = sessions::Tracker::with_thresholds(sessions_log.as_deref(), thresholds)?;;
    if let Some(path) = request_log.as_deref() {
        tracker.set_request_log(path)?;
    }
    // Context windows come from the catalog, best effort: the proxy starts
    // before models load too, and /healthz must work while the upstream is
    // down. Sessions without a lens simply report no context pressure.
    if let Ok(models) = catalog::fetch(&config) {
        for model in &models {
            if let (Some(id), Some(max_len)) = (
                model.get("id").and_then(Value::as_str),
                model.get("max_model_len").and_then(Value::as_f64),
            ) {
                tracker.set_max_model_len(id, max_len);
            }
        }
    }
    let tracker = Arc::new(Mutex::new(tracker));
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
        let tracker = Arc::clone(&tracker);
        std::thread::spawn(move || handle(stream, &config, &limiter, &tracker));
    }
    Ok(())
}

fn handle(
    mut client: TcpStream,
    config: &Config,
    limiter: &RateLimiter,
    tracker: &Mutex<sessions::Tracker>,
) {
    if let Err(err) = route(&mut client, config, limiter, tracker) {
        eprintln!("omlx-client: {err}");
    }
}

fn route(
    client: &mut TcpStream,
    config: &Config,
    limiter: &RateLimiter,
    tracker: &Mutex<sessions::Tracker>,
) -> Result<(), String> {
    let mut reader = BufReader::new(
        client
            .try_clone()
            .map_err(|err| format!("cannot use the connection: {err}"))?,
    );
    let head = http::read_request_head(&mut reader)
        .map_err(|err| format!("reading the request head: {err}"))?;
    let bare_path = head.path.split('?').next().unwrap_or("").to_string();

    // Health and sessions are the proxy's own endpoints.
    if bare_path == "/healthz" {
        return write_json(client, 200, &json!({"ok": true}));
    }
    if head.method == "GET" && bare_path == "/sessions" {
        let snapshot = tracker
            .lock()
            .map_err(|_| "the session tracker is poisoned".to_string())?
            .snapshot();
        return write_json(client, 200, &snapshot);
    }

    let body = match read_request_body(&mut reader, &head) {
        Ok(body) => body,
        Err(failure) => {
            let _ = write_json(client, failure.0, &json!({"error": {"message": failure.1}}));
            return Err(failure.1);
        }
    };

    // Chat requests get session tracking; everything else forwards as-is.
    // This is local work, done before the lease so the slot only covers the
    // upstream exchange.
    let mut forwarded = body.clone();
    let mut watch: Option<ChatWatch> = None;
    if head.method == "POST" && bare_path == config.endpoint.joined(&config.paths.chat) {
        if let Some(body) = &body {
            if let Ok(value) = serde_json::from_slice::<Value>(body) {
                let model = value
                    .get("model")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string();
                let stream = value.get("stream").and_then(Value::as_bool).unwrap_or(false);
                if !model.is_empty() {
                    let messages = value
                        .get("messages")
                        .and_then(Value::as_array)
                        .cloned()
                        .unwrap_or_default();
                    watch = Some(ChatWatch {
                        session: session_key(&model, &messages),
                        model,
                        stream,
                        messages: messages.clone(),
                    });
                }
                if stream {
                    // Without this, a streaming server reports no usage, and
                    // usage is the whole point of watching. The extra chunk a
                    // strict client receives is the standard OpenAI shape.
                    forwarded = Some(patch_include_usage(value));
                }
            }
        }
    }

    // Phase 2: transparent compaction. When a watched session is degraded
    // and compaction is enabled, the history is rewritten before forwarding:
    // [system] + [summary of the middle] + [recent tail]. The third party
    // keeps re-sending its full history; the upstream just sees the compacted
    // one. Fail-open: any failure forwards the original body untouched.
    let mut compaction_applied: Option<(usize, usize)> = None;
    if let Some(watch) = &watch {
        if config.serve.compaction.enabled {
            // The verdict is evaluated on the turns already recorded, so a
            // session degrades on the turn that reports the drop and compacts
            // from the next one. To act on the same turn, a session close to
            // its threshold (enough turns, current speed trending down) also
            // summarizes: the summary is cached, so nothing is wasted if the
            // session recovers.
            let needs_summary = tracker
                .lock()
                .map(|tracker| {
                    tracker
                        .session(&watch.session)
                        .map(|state| {
                            (state.is_degraded() || state.is_degrading())
                                && state.compaction_cache.is_none()
                                && !state.compaction_failed
                        })
                        .unwrap_or(false)
                })
                .unwrap_or(false);
            if needs_summary {
                match summarize(config, watch) {
                    Ok(text) => {
                        if let Ok(mut tracker) = tracker.lock() {
                            if let Some(state) = tracker.session_mut(&watch.session) {
                                state.compaction_cache = Some((text, 0));
                            }
                        }
                    }
                    Err(err) => {
                        eprintln!("omlx-client: compaction summary failed, forwarding the original history: {err}");
                        if let Ok(mut tracker) = tracker.lock() {
                            if let Some(state) = tracker.session_mut(&watch.session) {
                                state.compaction_failed = true;
                            }
                        }
                    }
                }
            }
            // With a cached summary (just created or from a previous turn),
            // rewrite the history now.
            let cached = tracker
                .lock()
                .ok()
                .and_then(|tracker| {
                    tracker
                        .session(&watch.session)
                        .and_then(|state| state.compaction_cache.clone())
                });
            if let Some((summary_text, _)) = cached {
                let original_len = watch.messages.len();
                let compacted_messages = compact::rewritten(
                    &watch.messages,
                    &summary_text,
                    config.serve.compaction.keep_recent,
                );
                let compacted_len = compacted_messages.len();
                if let Some(mut value) = forwarded
                    .take()
                    .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
                {
                    if let Some(object) = value.as_object_mut() {
                        object.insert("messages".to_string(), Value::Array(compacted_messages));
                        if watch.stream {
                            patch_include_usage_in_place(&mut value);
                        }
                        forwarded = Some(value.to_string().into_bytes());
                        compaction_applied = Some((original_len, compacted_len));
                    }
                }
            }
        }
    }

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
        body: forwarded.as_deref(),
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
    // answer reaches the client at the upstream's cadence, not ours. While
    // forwarding, capture the usage object for the watched session.
    let mut writer = FlushWriter { stream: client };
    let mut decoder = sse::Decoder::new();
    let mut buffered: Vec<u8> = Vec::new();
    let mut usage: Option<Value> = None;
    // First-byte latency for the request log: measured here because the
    // server-reported ttft is not a proxy measurement. Streaming only; the
    // row reports null for non-streaming requests.
    let started = Instant::now();
    let mut first_byte_ms: Option<f64> = None;
    let is_sse = content_type.contains("text/event-stream");
    upstream
        .read_body(&mut |chunk| {
            writer.write_all(chunk)?;
            writer.flush()?;
            if first_byte_ms.is_none() {
                first_byte_ms = Some(started.elapsed().as_secs_f64() * 1000.0);
            }
            if watch.is_some() {
                if is_sse {
                    for event in decoder.push(chunk) {
                        if let Ok(value) = serde_json::from_str::<Value>(&event) {
                            if let Some(reported) = value.get("usage").filter(|usage| !usage.is_null()) {
                                usage = Some(reported.clone());
                            }
                        }
                    }
                } else if buffered.len() < MAX_CAPTURE_BYTES {
                    buffered.extend_from_slice(chunk);
                }
            }
            Ok(())
        })
        .map_err(|err| format!("forwarding the response body: {err}"))?;

    if let Some(watch) = watch {
        // A streamed answer carries `usage` inside its final event; a whole
        // JSON answer carries it under `/usage`. Normalize both to the usage
        // object before reading the numbers.
        let usage = usage.take().or_else(|| {
            serde_json::from_slice::<Value>(&buffered)
                .ok()
                .and_then(|value| value.get("usage").cloned())
        });
        let usage = usage.as_ref().and_then(Usage::from_value);
        if let Ok(mut tracker) = tracker.lock() {
            // Mark the compaction BEFORE recording, so the JSONL line for this
            // turn already carries it.
            if let Some((original_len, compacted_len)) = compaction_applied {
                if let Some(state) = tracker.session_mut(&watch.session) {
                    state.compacted = true;
                    state.original_len = Some(original_len);
                    state.compacted_len = Some(compacted_len);
                }
            }
            tracker.record(&watch.session, &watch.model, usage.clone(), watch.stream);
            // The request-log row carries the verdict at record time, so it
            // goes right after the record, on the same state.
            let ttft_ms = if watch.stream { first_byte_ms } else { None };
            tracker.write_request_row(&watch.session, &watch.model, usage.as_ref(), watch.stream, ttft_ms);
        }
    }
    Ok(())
}

/// Ask the upstream model for a summary of a degraded session's middle. The
/// same model, same credentials, non-streaming: a short, cheap request whose
/// answer is cached for the rest of the session.
fn summarize(config: &Config, watch: &ChatWatch) -> Result<String, String> {
    let mut messages: Vec<Value> = Vec::new();
    messages.push(json!({"role": "system", "content": compact::summarization_prompt()}));
    for message in &watch.messages {
        messages.push(message.clone());
    }
    // Keep the summarization request itself bounded: the recent tail plus the
    // summary is what continues the session; older than that, the middle is
    // what gets summarized, so send it whole but capped by the tail rules.
    let payload = json!({
        "model": watch.model,
        "messages": messages,
        "stream": false,
        "max_tokens": config.serve.compaction.max_summary_tokens,
    });
    let body = payload.to_string();
    let path = config.endpoint.joined(&config.paths.chat);
    let request = Request {
        method: "POST",
        path: &path,
        api_key: config.api_key.as_deref(),
        body: Some(body.as_bytes()),
        content_type: Some("application/json"),
    };
    let response = http::request_body(&config.endpoint, &request)?;
    let value: Value = serde_json::from_slice(&response)
        .map_err(|err| format!("invalid JSON from the summarizer: {err}"))?;
    let text = value
        .pointer("/choices/0/message/content")
        .and_then(Value::as_str)
        .map(|text| text.trim().to_string())
        .filter(|text| !text.is_empty())
        .ok_or_else(|| "the summarizer returned no text".to_string())?;
    Ok(text)
}

/// Add `stream_options.include_usage = true` to an already-parsed body.
fn patch_include_usage_in_place(value: &mut Value) {
    if let Some(object) = value.as_object_mut() {
        let options = object
            .entry("stream_options")
            .or_insert_with(|| Value::Object(Map::new()));
        if let Some(options) = options.as_object_mut() {
            options.insert("include_usage".to_string(), Value::Bool(true));
        }
    }
}

/// Add `stream_options.include_usage = true` without disturbing anything else
/// the caller sent.
fn patch_include_usage(mut value: Value) -> Vec<u8> {
    patch_include_usage_in_place(&mut value);
    value.to_string().into_bytes()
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
