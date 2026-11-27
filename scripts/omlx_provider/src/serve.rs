//! `omlx serve`: an OpenAI-compatible front door to the local model.
//!
//! Why it exists: the model server's API key stays in one place instead of being
//! copied into every tool, and streaming responses are re-framed so any client
//! that speaks SSE against an OpenAI endpoint works unchanged.

use std::io::{BufRead, BufReader, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::Arc;
use std::thread;

use serde_json::json;

use crate::catalog;
use crate::config::{self, Config, READ_TIMEOUT};
use crate::http;

const MAX_REQUEST_BODY: usize = 64 * 1024 * 1024;

const USAGE: &str = "\
usage: omlx serve [--host HOST] [--port PORT]

flags:
        --host <HOST>   address to bind (default 127.0.0.1)
    -p, --port <PORT>   port to bind (default 8010, or serve_port from the config file)
    -h, --help

This proxy injects your OMLX api key and authenticates nobody: it is a local
helper, not a gateway. Keep it on loopback.
";

pub fn run(args: &[String]) -> Result<(), String> {
    let mut host = "127.0.0.1".to_string();
    let mut port: Option<u16> = None;

    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--host" => {
                index += 1;
                host = args.get(index).map(|v| v.trim().to_string()).unwrap_or_default();
                if host.is_empty() {
                    return Err("--host needs a value".to_string());
                }
            }
            "-p" | "--port" => {
                index += 1;
                let raw = args.get(index).ok_or_else(|| "--port needs a value".to_string())?;
                port = Some(
                    raw.trim()
                        .parse::<u16>()
                        .map_err(|_| format!("invalid port {raw:?}"))?,
                );
            }
            "-h" | "--help" => {
                print!("{USAGE}");
                return Ok(());
            }
            other => return Err(format!("unexpected argument {other:?} for `omlx serve`\n{USAGE}")),
        }
        index += 1;
    }

    let config = Arc::new(config::resolve()?);
    let port = port.or(config.serve_port).unwrap_or(8010);
    let listener = TcpListener::bind((host.as_str(), port))
        .map_err(|err| format!("cannot bind {host}:{port}: {err}"))?;
    let bound = listener
        .local_addr()
        .map(|addr| addr.to_string())
        .unwrap_or_else(|_| format!("{host}:{port}"));
    eprintln!("omlx: listening on http://{bound} -> {}", config.base_url);

    for incoming in listener.incoming() {
        match incoming {
            Ok(stream) => {
                let config = Arc::clone(&config);
                thread::spawn(move || {
                    if let Err(err) = handle(stream, &config) {
                        eprintln!("omlx: request failed: {err}");
                    }
                });
            }
            Err(err) => eprintln!("omlx: accept failed: {err}"),
        }
    }

    Ok(())
}

struct ClientRequest {
    method: String,
    target: String,
    content_type: Option<String>,
    body: Vec<u8>,
}

fn handle(mut stream: TcpStream, config: &Config) -> Result<(), String> {
    let _ = stream.set_read_timeout(Some(READ_TIMEOUT));
    let _ = stream.set_write_timeout(Some(READ_TIMEOUT));
    let _ = stream.set_nodelay(true);

    let reader_stream = stream.try_clone().map_err(|err| format!("cloning socket: {err}"))?;
    let mut reader = BufReader::new(reader_stream);

    let request = match read_request(&mut reader) {
        Ok(request) => request,
        Err(err) => {
            write_json(
                &mut stream,
                400,
                &json!({"error": {"message": err, "type": "invalid_request"}}),
            );
            return Ok(());
        }
    };

    let route = request.target.split('?').next().unwrap_or("");

    let health_path = config.paths.health.as_str();
    if route == health_path && request.method == "GET" {
        return health(&mut stream, config);
    }

    // The proxy serves whatever prefix the base URL names: /v1 only when the
    // base URL says /v1. With no path in the base URL it accepts everything.
    let prefix = if config.endpoint.path.is_empty() {
        "/"
    } else {
        config.endpoint.path.as_str()
    };
    let under_prefix = prefix == "/" || route == prefix || route.starts_with(&format!("{prefix}/"));
    if !under_prefix {
        write_json(
            &mut stream,
            404,
            &json!({"error": {"message": format!("unknown path {route:?}; this proxy serves {prefix}* and {health_path}"), "type": "invalid_request"}}),
        );
        return Ok(());
    }

    proxy(&mut stream, config, &request)
}

fn read_request<R: BufRead>(reader: &mut R) -> Result<ClientRequest, String> {
    let mut request_line = String::new();
    if reader.read_line(&mut request_line).map_err(|err| err.to_string())? == 0 {
        return Err("empty request".to_string());
    }
    let mut parts = request_line.split_whitespace();
    let method = parts.next().ok_or("malformed request line")?.to_string();
    let target = parts.next().ok_or("malformed request line")?.to_string();
    if !target.starts_with('/') {
        return Err(format!("invalid request target {target:?}"));
    }

    let mut content_type: Option<String> = None;
    let mut content_length = 0usize;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).map_err(|err| err.to_string())? == 0 {
            return Err("connection closed inside headers".to_string());
        }
        if line.trim().is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            let name = name.trim().to_ascii_lowercase();
            let value = value.trim().to_string();
            match name.as_str() {
                "content-type" => content_type = Some(value),
                "content-length" => {
                    content_length = value
                        .parse::<usize>()
                        .map_err(|_| format!("invalid Content-Length {value:?}"))?;
                }
                _ => {}
            }
        }
    }

    if content_length > MAX_REQUEST_BODY {
        return Err(format!("request body too large ({content_length} bytes)"));
    }

    let mut body = vec![0u8; content_length];
    if content_length > 0 {
        reader.read_exact(&mut body).map_err(|err| format!("reading body: {err}"))?;
    }

    Ok(ClientRequest { method, target, content_type, body })
}

fn health(stream: &mut TcpStream, config: &Config) -> Result<(), String> {
    match catalog::fetch(config) {
        Ok(models) => write_json(
            stream,
            200,
            &json!({"status": "ok", "upstream": config.base_url, "models": models.len()}),
        ),
        Err(err) => write_json(
            stream,
            503,
            &json!({"status": "degraded", "upstream": config.base_url, "error": err}),
        ),
    }
    Ok(())
}

fn proxy(stream: &mut TcpStream, config: &Config, request: &ClientRequest) -> Result<(), String> {
    let body = if request.body.is_empty() { None } else { Some(request.body.as_slice()) };
    let upstream_request = http::Request {
        method: &request.method,
        path: &request.target,
        api_key: config.api_key.as_deref(),
        body,
        content_type: request.content_type.as_deref(),
    };

    let mut connection = match http::open(&config.endpoint, &upstream_request) {
        Ok(connection) => connection,
        Err(err) => {
            write_json(
                stream,
                502,
                &json!({"error": {"message": format!("proxy cannot reach OMLX: {err}"), "type": "proxy_error"}}),
            );
            return Ok(());
        }
    };

    let status = connection.head.status;
    let content_type = connection
        .head
        .header("content-type")
        .unwrap_or("application/json")
        .to_string();
    let declared_length = connection
        .head
        .header("content-length")
        .and_then(|value| value.trim().parse::<usize>().ok());

    write_response_head(stream, status, &content_type, declared_length);
    connection
        .read_body(&mut |chunk| stream.write_all(chunk))
        .map_err(|err| format!("streaming response: {err}"))?;
    stream.flush().map_err(|err| format!("writing response: {err}"))?;
    let _ = stream.shutdown(Shutdown::Write);
    Ok(())
}

fn write_json(stream: &mut TcpStream, status: u16, payload: &serde_json::Value) {
    let body = payload.to_string();
    write_response_head(stream, status, "application/json", Some(body.len()));
    let _ = stream.write_all(body.as_bytes());
    let _ = stream.flush();
    let _ = stream.shutdown(Shutdown::Write);
}

fn write_response_head(stream: &mut TcpStream, status: u16, content_type: &str, length: Option<usize>) {
    let mut head = format!(
        "HTTP/1.1 {status} {}\r\nContent-Type: {content_type}\r\n",
        reason(status)
    );
    if let Some(length) = length {
        head.push_str(&format!("Content-Length: {length}\r\n"));
    }
    // A streaming upstream has no length we can trust: the body ends at close.
    head.push_str("Connection: close\r\n\r\n");
    let _ = stream.write_all(head.as_bytes());
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        413 => "Payload Too Large",
        422 => "Unprocessable Entity",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        _ => "OK",
    }
}

// Silence the unused import warning when only READ_TIMEOUT is used from config.
#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn parses_get_request() {
        let raw = b"GET /v1/models HTTP/1.1\r\nHost: localhost\r\n\r\n";
        let mut reader = Cursor::new(raw.to_vec());
        let request = read_request(&mut reader).unwrap();
        assert_eq!(request.method, "GET");
        assert_eq!(request.target, "/v1/models");
        assert!(request.body.is_empty());
    }

    #[test]
    fn parses_post_body_and_content_type() {
        let raw = b"POST /v1/chat/completions HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 9\r\n\r\n{\"a\":100}";
        let mut reader = Cursor::new(raw.to_vec());
        let request = read_request(&mut reader).unwrap();
        assert_eq!(request.body, b"{\"a\":100}");
        assert_eq!(request.content_type.as_deref(), Some("application/json"));
    }

    #[test]
    fn rejects_relative_target() {
        let raw = b"GET models HTTP/1.1\r\n\r\n";
        let mut reader = Cursor::new(raw.to_vec());
        assert!(read_request(&mut reader).is_err());
    }

    #[test]
    fn rejects_oversized_body() {
        let raw = format!("POST /v1/chat/completions HTTP/1.1\r\nContent-Length: {}\r\n\r\n", MAX_REQUEST_BODY + 1);
        let mut reader = Cursor::new(raw.into_bytes());
        assert!(read_request(&mut reader).is_err());
    }
}
