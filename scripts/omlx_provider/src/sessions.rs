//! Session tracking for `serve`: the detection half of the proxy.
//!
//! The third party re-sends the whole conversation every turn, so the proxy can
//! identify a session with no cooperation at all: hash the model plus the
//! messages up to and including the first user message — a prefix that is
//! byte-identical on every turn of one conversation and different between
//! conversations. Each turn's upstream usage object is recorded per session, a
//! rolling baseline is derived from the first turns, and every turn is appended
//! to a JSONL log when one is configured. This phase only observes; acting on
//! the verdicts is the compaction work.

use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Map, Value};

/// Detection thresholds, configurable through the `serve` config section.
/// These defaults match the original constants.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Thresholds {
    /// How many of a session's first turns define its baseline.
    pub baseline_window: usize,
    /// A session is a candidate for degradation only after this many turns.
    pub degrade_after_turns: usize,
    /// Current speed below this fraction of the baseline flags degradation.
    pub degrade_ratio: f64,
}

impl Default for Thresholds {
    fn default() -> Self {
        Thresholds { baseline_window: 5, degrade_after_turns: 4, degrade_ratio: 0.6 }
    }
}

/// Per-session usage history kept in memory.
const MAX_USAGES: usize = 64;
/// Sessions kept before the oldest by last-seen are pruned.
const MAX_SESSIONS: usize = 4096;

/// FNV-1a 64-bit: a stable hash without a dependency.
pub fn fnv64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &byte in bytes {
        hash ^= byte as u64;
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

/// Stable identity for one conversation: model plus the messages up to and
/// including the first user message. Turn two of a conversation re-sends that
/// prefix byte for byte, while a different conversation opens differently.
pub fn session_key(model: &str, messages: &[Value]) -> String {
    let mut text = String::new();
    for message in messages {
        // `to_string` renders the same Value the same way every turn, which is
        // exactly the stability the key needs; content shape does not matter.
        // serde_json's Map is a BTreeMap in this build (no `preserve_order`
        // feature), so keys serialize sorted and a client that reshuffles its
        // JSON key order between turns still hashes to the same session.
        text.push_str(&message.to_string());
        if message.get("role").and_then(Value::as_str) == Some("user") {
            break;
        }
    }
    let combined = format!("{model}\x1f{text}");
    format!("{:016x}", fnv64(combined.as_bytes()))
}

/// The usage numbers one request reported, normalized for math and rendering.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Usage {
    pub prompt_tokens: Option<f64>,
    pub completion_tokens: Option<f64>,
    pub reasoning_tokens: Option<f64>,
    pub cached_tokens: Option<f64>,
    pub tps: Option<f64>,
    pub ttft: Option<f64>,
    pub total_time: Option<f64>,
}

impl Usage {
    /// Read the server's usage object; `None` when it carries no token counts.
    pub fn from_value(value: &Value) -> Option<Usage> {
        let number = |pointer: &str| value.pointer(pointer).and_then(Value::as_f64);
        let usage = Usage {
            prompt_tokens: number("/prompt_tokens"),
            completion_tokens: number("/completion_tokens"),
            reasoning_tokens: number("/completion_tokens_details/reasoning_tokens"),
            cached_tokens: number("/prompt_tokens_details/cached_tokens"),
            tps: number("/generation_tokens_per_second"),
            ttft: number("/time_to_first_token"),
            total_time: number("/total_time"),
        };
        if usage.prompt_tokens.is_none() && usage.completion_tokens.is_none() {
            return None;
        }
        Some(usage)
    }

    /// JSON with only the fields the server actually reported.
    pub fn to_json(&self) -> Value {
        let mut map = Map::new();
        let mut put = |key: &str, value: Option<f64>| {
            if let Some(value) = value {
                map.insert(key.to_string(), json!(value));
            }
        };
        put("prompt_tokens", self.prompt_tokens);
        put("completion_tokens", self.completion_tokens);
        put("reasoning_tokens", self.reasoning_tokens);
        put("cached_tokens", self.cached_tokens);
        put("tps", self.tps);
        put("ttft", self.ttft);
        put("total_time", self.total_time);
        Value::Object(map)
    }
}

/// One observed conversation.
pub struct SessionState {
    pub model: String,
    pub turns: usize,
    /// Newest last, capped at [`MAX_USAGES`].
    pub usages: Vec<Usage>,
    pub last_seen: u64,
    pub max_model_len: Option<f64>,
    pub thresholds: Thresholds,
    /// Compaction state.
    pub compacted: bool,
    /// Cached summary: (summary_text, middle_len).
    pub compaction_cache: Option<(String, usize)>,
    /// If the last compaction attempt failed.
    pub compaction_failed: bool,
    /// How many messages the last forwarded body carried, original vs compacted.
    pub original_len: Option<usize>,
    pub compacted_len: Option<usize>,
}

impl SessionState {
    #[cfg(test)]
    pub fn new(model: &str, max_model_len: Option<f64>) -> SessionState {
        SessionState::with_thresholds(model, max_model_len, Thresholds::default())
    }

    pub fn with_thresholds(
        model: &str,
        max_model_len: Option<f64>,
        thresholds: Thresholds,
    ) -> SessionState {
        SessionState {
            model: model.to_string(),
            turns: 0,
            usages: Vec::new(),
            last_seen: 0,
            max_model_len,
            thresholds,
            compacted: false,
            compaction_cache: None,
            compaction_failed: false,
            original_len: None,
            compacted_len: None,
        }
    }

    /// Median generation speed of the session's first turns: what is normal
    /// for this session on this machine, before context pressure piled up.
    pub fn baseline_tps(&self) -> Option<f64> {
        let mut values: Vec<f64> = self
            .usages
            .iter()
            .take(self.thresholds.baseline_window)
            .filter_map(|usage| usage.tps)
            .collect();
        median(&mut values)
    }

    /// The recorded verdict: current speed under the ratio after enough turns.
    pub fn is_degraded(&self) -> bool {
        match (self.baseline_tps(), self.usages.last().and_then(|usage| usage.tps)) {
            (Some(baseline), Some(current)) if self.turns >= self.thresholds.degrade_after_turns => {
                current < baseline * self.thresholds.degrade_ratio
            }
            _ => false,
        }
    }

    /// One turn short of the verdict: enough turns to judge, and the newest
    /// speed already under the ratio. Compacting here acts on the turn that
    /// reports the drop instead of the one after it; the summary is cached, so
    /// a session that recovers keeps its cache and nothing is wasted.
    pub fn is_degrading(&self) -> bool {
        match (self.baseline_tps(), self.usages.last().and_then(|usage| usage.tps)) {
            (Some(baseline), Some(current)) if self.turns + 1 >= self.thresholds.degrade_after_turns => {
                current < baseline * self.thresholds.degrade_ratio
            }
            _ => false,
        }
    }

    /// JSON view for `/sessions` and the JSONL log: last usage, baseline,
    /// degradation verdict, context pressure and cache ratio.
    pub fn view(&self) -> Value {
        let last = self.usages.last();
        let baseline = self.baseline_tps();
        let degraded = self.is_degraded();

        let mut map = Map::new();
        map.insert("model".to_string(), json!(self.model));
        map.insert("turns".to_string(), json!(self.turns));
        if let Some(usage) = last {
            map.insert("usage".to_string(), usage.to_json());
        }
        if let Some(baseline) = baseline {
            map.insert("baseline_tps".to_string(), json!(baseline));
        }
        map.insert("degraded".to_string(), json!(degraded));
        let prompt = last.and_then(|usage| usage.prompt_tokens);
        if let (Some(prompt), Some(max_len)) = (prompt, self.max_model_len) {
            if max_len > 0.0 {
                map.insert("context_pressure".to_string(), json!(prompt / max_len));
            }
        }
        if let (Some(cached), Some(prompt)) =
            (last.and_then(|usage| usage.cached_tokens), prompt)
        {
            if prompt > 0.0 {
                map.insert("cache_ratio".to_string(), json!(cached / prompt));
            }
        }
        if let Some(max_len) = self.max_model_len {
            map.insert("max_model_len".to_string(), json!(max_len));
        }
        if self.compacted {
            map.insert("compacted".to_string(), json!(true));
            if let Some(len) = self.original_len {
                map.insert("original_messages".to_string(), json!(len));
            }
            if let Some(len) = self.compacted_len {
                map.insert("compacted_messages".to_string(), json!(len));
            }
        }
        Value::Object(map)
    }
}

/// All sessions one proxy process has seen, plus the optional JSONL log.
pub struct Tracker {
    sessions: HashMap<String, SessionState>,
    lens: HashMap<String, f64>,
    log: Option<File>,
    /// Per-request usage JSONL (the S3 schema), optional.
    request_log: Option<File>,
    /// A failed request-log append is reported to stderr once per process.
    request_log_warned: bool,
    thresholds: Thresholds,
}

impl Tracker {
    #[cfg(test)]
    pub fn new(log_path: Option<&str>) -> Result<Tracker, String> {
        Tracker::with_thresholds(log_path, Thresholds::default())
    }

    pub fn with_thresholds(log_path: Option<&str>, thresholds: Thresholds) -> Result<Tracker, String> {
        let log = match log_path {
            Some(path) => Some(
                OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(path)
                    .map_err(|err| format!("cannot open the session log {path}: {err}"))?,
            ),
            None => None,
        };
        Ok(Tracker { sessions: HashMap::new(), lens: HashMap::new(), log, request_log: None, request_log_warned: false, thresholds })
    }

    /// Point the per-request usage log at `path`, creating it if needed.
    /// Fails only here at startup: a bad path is a configuration error the
    /// operator should see, unlike a failed append mid-flight (see
    /// [`Tracker::write_request_row`]).
    pub fn set_request_log(&mut self, path: &str) -> Result<(), String> {
        self.request_log = Some(
            OpenOptions::new()
                .create(true)
                .append(true)
                .open(path)
                .map_err(|err| format!("cannot open the request log {path}: {err}"))?,
        );
        Ok(())
    }

    /// Used by unit tests in this module.
    #[allow(dead_code)]
    pub fn max_model_len(&self, model: &str) -> Option<f64> {
        self.lens.get(model).copied()
    }

    /// Record what the catalog says about a model's context window.
    pub fn set_max_model_len(&mut self, model: &str, max_len: f64) {
        self.lens.insert(model.to_string(), max_len);
        // Sessions already seen learn the context window retroactively.
        for state in self.sessions.values_mut() {
            if state.model == model {
                state.max_model_len = Some(max_len);
            }
        }
    }

    /// One turn completed: count it, keep its usage, log a JSONL line.
    pub fn record(&mut self, key: &str, model: &str, usage: Option<Usage>, stream: bool) {
        let max_len = self.lens.get(model).copied();
        let state = self
            .sessions
            .entry(key.to_string())
            .or_insert_with(|| SessionState::with_thresholds(model, max_len, self.thresholds));
        if state.max_model_len.is_none() {
            state.max_model_len = max_len;
        }
        state.turns += 1;
        state.last_seen = now();
        if let Some(usage) = &usage {
            state.usages.push(usage.clone());
            if state.usages.len() > MAX_USAGES {
                state.usages.remove(0);
            }
        }

        let line = json!({
            "ts": state.last_seen,
            "session": key,
            "model": model,
            "turn": state.turns,
            "stream": stream,
            "degraded": state.view().get("degraded").cloned().unwrap_or(Value::Bool(false)),
            "usage": usage.map(|usage| usage.to_json()).unwrap_or(Value::Null),
            "compacted": state.compacted,
            "original_messages": state.original_len.map(|len| json!(len)),
            "compacted_messages": state.compacted_len.map(|len| json!(len)),
        });
        if let Some(log) = &mut self.log {
            let _ = writeln!(log, "{line}");
        }

        // Prune by last seen, so a long-running proxy cannot grow unbounded.
        if self.sessions.len() > MAX_SESSIONS {
            if let Some(oldest) = self
                .sessions
                .iter()
                .min_by_key(|(_, state)| state.last_seen)
                .map(|(key, _)| key.clone())
            {
                self.sessions.remove(&oldest);
            }
        }
    }

    /// Read access to one session's state.
    pub fn session(&self, key: &str) -> Option<&SessionState> {
        self.sessions.get(key)
    }

    /// Append one S3-schema row to the per-request usage log. Call it right
    /// after [`Tracker::record`] for the same turn, so `degraded` is the
    /// verdict at record time. A failed append never fails the request: the
    /// problem goes to stderr once per process and serving continues.
    pub fn write_request_row(
        &mut self,
        session: &str,
        model: &str,
        usage: Option<&Usage>,
        stream: bool,
        ttft_ms: Option<f64>,
    ) {
        let Some(log) = self.request_log.as_mut() else { return };
        let degraded = self.sessions.get(session).map(SessionState::is_degraded).unwrap_or(false);
        let row = request_row(&rfc3339_local_now(), model, session, stream, usage, ttft_ms, degraded);
        if writeln!(log, "{row}").is_err() && !self.request_log_warned {
            self.request_log_warned = true;
            eprintln!("omlx-client: cannot append to the request log; continuing without it");
        }
    }

    /// Mutable access to one session's state.
    pub fn session_mut(&mut self, key: &str) -> Option<&mut SessionState> {
        self.sessions.get_mut(key)
    }

    /// Read access to one session's state.
    pub fn snapshot(&self) -> Value {
        let mut sessions: Vec<(u64, Value)> = self
            .sessions
            .iter()
            .map(|(key, state)| {
                let mut view = state.view();
                if let Value::Object(map) = &mut view {
                    map.insert("session".to_string(), json!(key));
                }
                (state.last_seen, view)
            })
            .collect();
        sessions.sort_by(|a, b| b.0.cmp(&a.0));
        json!({"sessions": sessions.into_iter().map(|(_, view)| view).collect::<Vec<_>>()})
    }
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|since| since.as_secs())
        .unwrap_or(0)
}

/// One JSONL row of the per-request usage log: the S3 schema, exactly these
/// keys, in this shape. Unknown values are `null`; the keys never change.
pub fn request_row(
    ts: &str,
    model: &str,
    session: &str,
    stream: bool,
    usage: Option<&Usage>,
    ttft_ms: Option<f64>,
    degraded: bool,
) -> Value {
    let number = |value: Option<f64>| value.map(Value::from).unwrap_or(Value::Null);
    json!({
        "ts": ts,
        "model": model,
        "session": session,
        "stream": stream,
        "prompt_tokens": number(usage.and_then(|usage| usage.prompt_tokens)),
        "completion_tokens": number(usage.and_then(|usage| usage.completion_tokens)),
        "reasoning_tokens": number(usage.and_then(|usage| usage.reasoning_tokens)),
        "cached_tokens": number(usage.and_then(|usage| usage.cached_tokens)),
        "generation_tps": number(usage.and_then(|usage| usage.tps)),
        "ttft_ms": number(ttft_ms),
        "degraded": degraded,
    })
}

/// RFC3339 timestamp in the machine's local time zone. `date` is the only
/// portable source of the local UTC offset without a time dependency; when it
/// is unavailable the fallback is UTC, which is still valid RFC3339.
pub fn rfc3339_local_now() -> String {
    let local = std::process::Command::new("date")
        .args(["+%Y-%m-%dT%H:%M:%S%z"])
        .output()
        .ok()
        .filter(|out| out.status.success())
        .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
        .filter(|text| {
            // `2026-12-04T22:43:00-0300`: the date, T, the time, and ±HHMM.
            text.len() == 24
                && text.as_bytes()[10] == b'T'
                && (text.as_bytes()[19] == b'+' || text.as_bytes()[19] == b'-')
                && text.as_bytes()[20..].iter().all(|byte| byte.is_ascii_digit())
        });
    match local {
        // RFC3339 wants the offset colon-separated: ±HHMM -> ±HH:MM.
        Some(text) => format!("{}{}:{}", &text[..19], &text[19..22], &text[22..]),
        None => utc_rfc3339(now()),
    }
}

/// RFC3339 in UTC from Unix seconds: the fallback when `date` is unavailable.
fn utc_rfc3339(secs: u64) -> String {
    let days = (secs / 86_400) as i64;
    let rest = secs % 86_400;
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + if month <= 2 { 1 } else { 0 };
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        rest / 3600,
        (rest % 3600) / 60,
        rest % 60
    )
}

fn median(values: &mut Vec<f64>) -> Option<f64> {
    if values.is_empty() {
        return None;
    }
    values.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let middle = values.len() / 2;
    if values.len() % 2 == 1 {
        Some(values[middle])
    } else {
        Some((values[middle - 1] + values[middle]) / 2.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn fnv64_matches_known_vectors() {
        assert_eq!(fnv64(b""), 0xcbf2_9ce4_8422_2325);
        assert_eq!(fnv64(b"a"), 0xaf63_dc4c_8601_ec8c);
        assert_eq!(fnv64(b"foobar"), 0x85944171f73967e8);
    }

    #[test]
    fn session_key_is_stable_across_turns() {
        let turn1 = vec![json!({"role": "user", "content": "hola"})];
        let turn2 = vec![
            json!({"role": "user", "content": "hola"}),
            json!({"role": "assistant", "content": "Hola, mundo"}),
            json!({"role": "user", "content": "seguimos"}),
        ];
        assert_eq!(session_key("fake-small", &turn1), session_key("fake-small", &turn2));
    }

    #[test]
    fn session_key_separates_conversations_and_models() {
        let a = vec![json!({"role": "user", "content": "hola"})];
        let b = vec![json!({"role": "user", "content": "otra cosa"})];
        assert_ne!(session_key("fake-small", &a), session_key("fake-small", &b));
        assert_ne!(session_key("fake-small", &a), session_key("fake-vision", &a));
    }

    #[test]
    fn session_key_includes_the_system_prompt() {
        let with_system = vec![
            json!({"role": "system", "content": "sos un tester"}),
            json!({"role": "user", "content": "hola"}),
        ];
        let bare = vec![json!({"role": "user", "content": "hola"})];
        assert_ne!(session_key("m", &with_system), session_key("m", &bare));
    }

    #[test]
    fn usage_extraction_reads_the_servers_shape() {
        let reported = json!({
            "prompt_tokens": 14,
            "completion_tokens": 8,
            "prompt_tokens_details": {"cached_tokens": 12},
            "completion_tokens_details": {"reasoning_tokens": 3},
            "generation_tokens_per_second": 149.32,
            "time_to_first_token": 0.03,
            "total_time": 0.09
        });
        let usage = Usage::from_value(&reported).unwrap();
        assert_eq!(usage.prompt_tokens, Some(14.0));
        assert_eq!(usage.cached_tokens, Some(12.0));
        assert_eq!(usage.reasoning_tokens, Some(3.0));
        assert_eq!(usage.tps, Some(149.32));
        assert_eq!(usage.ttft, Some(0.03));
        assert!(Usage::from_value(&json!({})).is_none());
        assert!(Usage::from_value(&json!({"prompt_tokens": null})).is_none());
    }

    #[test]
    fn usage_json_omits_unreported_fields() {
        let usage = Usage { prompt_tokens: Some(14.0), tps: Some(10.0), ..Usage::default() };
        let rendered = usage.to_json();
        assert_eq!(rendered.get("prompt_tokens"), Some(&json!(14.0)));
        assert_eq!(rendered.get("tps"), Some(&json!(10.0)));
        assert!(rendered.get("ttft").is_none());
    }

    fn usage_with_tps(tps: f64) -> Usage {
        Usage { tps: Some(tps), ..Usage::default() }
    }

    #[test]
    fn baseline_is_the_median_of_the_first_turns() {
        let mut state = SessionState::new("m", None);
        for tps in [100.0, 200.0, 100.0, 100.0, 50.0] {
            state.usages.push(usage_with_tps(tps));
        }
        assert_eq!(state.baseline_tps(), Some(100.0));
        // Later turns never move the baseline.
        state.usages.push(usage_with_tps(1.0));
        assert_eq!(state.baseline_tps(), Some(100.0));
    }

    #[test]
    fn degradation_needs_a_baseline_and_enough_turns() {
        // Too few turns: no verdict even with a crash.
        let mut early = SessionState::new("m", None);
        for _ in 0..3 {
            early.usages.push(usage_with_tps(100.0));
        }
        early.usages.push(usage_with_tps(1.0));
        assert_eq!(early.view().get("degraded"), Some(&json!(false)));

        // Enough turns and a real drop below 60% of baseline: degraded.
        let mut long = SessionState::new("m", None);
        for _ in 0..5 {
            long.usages.push(usage_with_tps(100.0));
        }
        long.usages.push(usage_with_tps(50.0));
        long.turns = 6;
        assert_eq!(long.view().get("degraded"), Some(&json!(true)));

        // A mild dip that stays above the ratio is not degradation.
        let mut mild = SessionState::new("m", None);
        for _ in 0..5 {
            mild.usages.push(usage_with_tps(100.0));
        }
        mild.usages.push(usage_with_tps(70.0));
        mild.turns = 6;
        assert_eq!(mild.view().get("degraded"), Some(&json!(false)));
    }

    #[test]
    fn view_reports_context_pressure_and_cache_ratio() {
        let mut state = SessionState::new("m", Some(8192.0));
        state.usages.push(Usage {
            prompt_tokens: Some(4096.0),
            cached_tokens: Some(512.0),
            ..Usage::default()
        });
        let view = state.view();
        assert_eq!(view.get("context_pressure"), Some(&json!(0.5)));
        assert_eq!(view.get("cache_ratio"), Some(&json!(0.125)));
    }

    #[test]
    fn tracker_counts_turns_per_session() {
        let mut tracker = Tracker::new(None).unwrap();
        tracker.record("k1", "fake-small", Some(usage_with_tps(10.0)), true);
        tracker.record("k1", "fake-small", Some(usage_with_tps(9.0)), true);
        tracker.record("k2", "fake-small", None, false);

        let snapshot = tracker.snapshot();
        let sessions = snapshot.get("sessions").and_then(Value::as_array).unwrap();
        assert_eq!(sessions.len(), 2);
        let k1 = sessions.iter().find(|s| s.get("session") == Some(&json!("k1"))).unwrap();
        assert_eq!(k1.get("turns"), Some(&json!(2)));
        assert_eq!(k1.get("usage").and_then(|u| u.get("tps")), Some(&json!(9.0)));
    }

    #[test]
    fn jsonl_log_gets_one_line_per_turn() {
        let path = std::env::temp_dir().join(format!("omlx-sessions-test-{}.jsonl", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let mut tracker = Tracker::new(path.to_str()).unwrap();
        tracker.record("k1", "fake-small", Some(usage_with_tps(10.0)), true);
        tracker.record("k1", "fake-small", Some(usage_with_tps(5.0)), true);
        drop(tracker);

        let text = std::fs::read_to_string(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines.len(), 2);
        let first: Value = serde_json::from_str(lines[0]).unwrap();
        let second: Value = serde_json::from_str(lines[1]).unwrap();
        assert_eq!(first.get("turn"), Some(&json!(1)));
        assert_eq!(second.get("turn"), Some(&json!(2)));
        assert_eq!(second.get("session"), Some(&json!("k1")));
        assert!(second.get("ts").is_some());
    }

    #[test]
    fn request_row_uses_the_exact_s3_schema() {
        let usage = Usage {
            prompt_tokens: Some(14.0),
            completion_tokens: Some(8.0),
            reasoning_tokens: Some(3.0),
            cached_tokens: Some(12.0),
            tps: Some(149.32),
            ..Usage::default()
        };
        let row = request_row("2026-12-04T22:43:00-03:00", "fake-small", "abcd1234", true, Some(&usage), Some(12.5), false);
        let mut keys: Vec<String> = row.as_object().unwrap().keys().cloned().collect();
        keys.sort();
        let mut expected = vec![
            "cached_tokens",
            "completion_tokens",
            "degraded",
            "generation_tps",
            "model",
            "prompt_tokens",
            "reasoning_tokens",
            "session",
            "stream",
            "ts",
            "ttft_ms",
        ];
        expected.sort();
        assert_eq!(keys, expected, "{row}");
        assert_eq!(row.get("ts"), Some(&json!("2026-12-04T22:43:00-03:00")));
        assert_eq!(row.get("model"), Some(&json!("fake-small")));
        assert_eq!(row.get("session"), Some(&json!("abcd1234")));
        assert_eq!(row.get("stream"), Some(&json!(true)));
        assert_eq!(row.get("prompt_tokens"), Some(&json!(14.0)));
        assert_eq!(row.get("completion_tokens"), Some(&json!(8.0)));
        assert_eq!(row.get("reasoning_tokens"), Some(&json!(3.0)));
        assert_eq!(row.get("cached_tokens"), Some(&json!(12.0)));
        assert_eq!(row.get("generation_tps"), Some(&json!(149.32)));
        assert_eq!(row.get("ttft_ms"), Some(&json!(12.5)));
        assert_eq!(row.get("degraded"), Some(&json!(false)));
    }

    #[test]
    fn request_row_serializes_unknown_values_as_null() {
        let row = request_row("ts", "m", "s", false, None, None, true);
        for key in [
            "prompt_tokens",
            "completion_tokens",
            "reasoning_tokens",
            "cached_tokens",
            "generation_tps",
            "ttft_ms",
        ] {
            assert_eq!(row.get(key), Some(&Value::Null), "{key} in {row}");
        }
        assert_eq!(row.get("stream"), Some(&json!(false)));
        assert_eq!(row.get("degraded"), Some(&json!(true)));
        let keys: Vec<String> = row.as_object().unwrap().keys().cloned().collect();
        assert_eq!(keys.len(), 11, "{keys:?}");
    }

    #[test]
    fn request_log_gets_one_row_per_call() {
        let path = std::env::temp_dir().join(format!("omlx-request-log-test-{}.jsonl", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let mut tracker = Tracker::new(None).unwrap();
        tracker.set_request_log(path.to_str().unwrap()).unwrap();
        tracker.record("k1", "fake-small", Some(usage_with_tps(10.0)), true);
        tracker.write_request_row("k1", "fake-small", Some(&usage_with_tps(10.0)), true, Some(1.5));
        tracker.write_request_row("k1", "fake-small", None, false, None);
        drop(tracker);

        let text = std::fs::read_to_string(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        let rows: Vec<Value> = text.lines().map(|line| serde_json::from_str(line).unwrap()).collect();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].get("ttft_ms"), Some(&json!(1.5)));
        assert_eq!(rows[0].get("stream"), Some(&json!(true)));
        assert_eq!(rows[1].get("ttft_ms"), Some(&Value::Null));
        assert_eq!(rows[1].get("stream"), Some(&json!(false)));
        assert_eq!(rows[1].get("prompt_tokens"), Some(&Value::Null));
    }

    #[test]
    fn request_log_open_failure_is_an_error_not_a_panic() {
        let mut tracker = Tracker::new(None).unwrap();
        let missing = std::env::temp_dir().join("omlx-missing-dir-request-log").join("request.jsonl");
        assert!(tracker.set_request_log(missing.to_str().unwrap()).is_err());
    }

    #[test]
    fn rfc3339_local_now_is_rfc3339() {
        let ts = rfc3339_local_now();
        let bytes = ts.as_bytes();
        assert_eq!(ts.len(), 25, "{ts}");
        assert!(bytes[..4].iter().all(|b| b.is_ascii_digit()), "{ts}");
        assert_eq!(bytes[4], b'-');
        assert_eq!(bytes[7], b'-');
        assert_eq!(bytes[10], b'T');
        assert!(bytes[19] == b'+' || bytes[19] == b'-', "{ts}");
        assert_eq!(bytes[22], b':');
    }

    #[test]
    fn model_lens_apply_to_new_and_existing_sessions() {
        let mut tracker = Tracker::new(None).unwrap();
        tracker.record("k1", "fake-small", None, false);
        tracker.set_max_model_len("fake-small", 8192.0);
        assert_eq!(tracker.max_model_len("fake-small"), Some(8192.0));
        // Existing sessions learn the context window too.
        let snapshot = tracker.snapshot();
        let sessions = snapshot.get("sessions").and_then(Value::as_array).unwrap();
        assert_eq!(
            sessions[0].get("max_model_len"),
            Some(&json!(8192.0)),
            "{sessions:?}"
        );
    }
}
