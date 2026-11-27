//! Configuration resolution for the OMLX client.
//!
//! Precedence: explicit environment variables first, then the OMLX settings
//! file. Nothing is hardcoded: the API key and port always come from evidence.

use std::env;
use std::fs;
use std::path::PathBuf;
use std::time::Duration;

use serde_json::Value;

const DEFAULT_HOST: &str = "127.0.0.1";
const DEFAULT_PORT: u16 = 8000;

/// Connection attempt timeout. Loopback is either instant or refused.
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// Read timeout. Generous: a long generation keeps the socket open.
pub const READ_TIMEOUT: Duration = Duration::from_secs(600);

#[derive(Clone, Debug)]
pub struct Config {
    /// Full base URL as resolved, e.g. `http://127.0.0.1:8000/v1`.
    pub base_url: String,
    pub endpoint: Endpoint,
    pub api_key: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Endpoint {
    pub host: String,
    pub port: u16,
    /// Path prefix without trailing slash, e.g. `/v1`. May be empty.
    pub path: String,
}

impl Endpoint {
    pub fn joined(&self, suffix: &str) -> String {
        format!("{}{}", self.path, suffix)
    }

    pub fn authority(&self) -> String {
        format!("{}:{}", self.host, self.port)
    }
}

pub fn settings_path() -> PathBuf {
    match env_nonempty("OMLX_SETTINGS_PATH") {
        Some(path) => PathBuf::from(path),
        None => match env_nonempty("HOME") {
            Some(home) => PathBuf::from(home).join(".omlx").join("settings.json"),
            None => PathBuf::from(".omlx/settings.json"),
        },
    }
}

fn env_nonempty(name: &str) -> Option<String> {
    env::var(name).ok().map(|v| v.trim().to_string()).filter(|v| !v.is_empty())
}

fn load_settings() -> Option<Value> {
    let path = settings_path();
    let text = fs::read_to_string(&path).ok()?;
    serde_json::from_str(&text).ok()
}

fn no_config_error() -> String {
    format!(
        "no OMLX server configured: {} was not found and OMLX_BASE_URL is not set\n  hint: start OMLX, or export OMLX_BASE_URL=http://{DEFAULT_HOST}:{DEFAULT_PORT}/v1 (and OMLX_API_KEY=<key>)",
        settings_path().display()
    )
}

pub fn resolve() -> Result<Config, String> {
    let settings = load_settings();
    let base_url = match env_nonempty("OMLX_BASE_URL") {
        Some(url) => url,
        None => match &settings {
            Some(value) => {
                let host = value
                    .pointer("/server/host")
                    .and_then(Value::as_str)
                    .unwrap_or(DEFAULT_HOST)
                    .to_string();
                let port = value
                    .pointer("/server/port")
                    .and_then(Value::as_u64)
                    .map(|p| p as u16)
                    .unwrap_or(DEFAULT_PORT);
                format!("http://{host}:{port}/v1")
            }
            None => return Err(no_config_error()),
        },
    };

    let api_key = env_nonempty("OMLX_API_KEY").or_else(|| {
        settings
            .as_ref()
            .and_then(|value| value.pointer("/auth/api_key"))
            .and_then(Value::as_str)
            .map(|key| key.trim().to_string())
            .filter(|key| !key.is_empty())
    });

    let endpoint = parse_base_url(&base_url)?;
    Ok(Config { base_url, endpoint, api_key })
}

pub fn parse_base_url(raw: &str) -> Result<Endpoint, String> {
    let trimmed = raw.trim();
    let trimmed = trimmed.trim_end_matches('/');
    let rest = trimmed
        .strip_prefix("http://")
        .ok_or_else(|| format!("unsupported base URL {raw:?}: only http:// is supported (OMLX runs locally)"))?;
    let (authority, path) = match rest.find('/') {
        Some(index) => (&rest[..index], &rest[index..]),
        None => (rest, ""),
    };
    if authority.is_empty() {
        return Err(format!("invalid base URL {raw:?}: missing host"));
    }
    let (host, port) = match authority.rsplit_once(':') {
        Some((host, port)) => {
            let port = port
                .parse::<u16>()
                .map_err(|_| format!("invalid base URL {raw:?}: bad port {port:?}"))?;
            (host.to_string(), port)
        }
        None => (authority.to_string(), 80),
    };
    Ok(Endpoint { host, port, path: path.to_string() })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_url_with_path_and_port() {
        let endpoint = parse_base_url("http://127.0.0.1:8000/v1").unwrap();
        assert_eq!(endpoint, Endpoint { host: "127.0.0.1".into(), port: 8000, path: "/v1".into() });
        assert_eq!(endpoint.joined("/models"), "/v1/models");
        assert_eq!(endpoint.authority(), "127.0.0.1:8000");
    }

    #[test]
    fn trims_trailing_slash() {
        let endpoint = parse_base_url("http://localhost:8080/v1/").unwrap();
        assert_eq!(endpoint.path, "/v1");
        assert_eq!(endpoint.port, 8080);
    }

    #[test]
    fn defaults_port_and_path() {
        let endpoint = parse_base_url("http://omlx.local").unwrap();
        assert_eq!(endpoint.port, 80);
        assert_eq!(endpoint.path, "");
        assert_eq!(endpoint.joined("/models"), "/models");
    }

    #[test]
    fn rejects_https_with_explanation() {
        let err = parse_base_url("https://127.0.0.1:8000/v1").unwrap_err();
        assert!(err.contains("http://"), "{err}");
    }

    #[test]
    fn rejects_bad_port() {
        assert!(parse_base_url("http://127.0.0.1:notaport/v1").is_err());
    }
}
