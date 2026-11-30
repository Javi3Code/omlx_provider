//! Transparent history compaction for `serve`: the rewrite half of phase 2.
//!
//! When a session degrades, the proxy continues it compacted so the third
//! party never notices: the history the client re-sends is rewritten as
//! `[system] + [summary] + [recent tail]` before forwarding. Tool-call pairs
//! are never split or summarized — the middle stops at the first message that
//! carries `tool_calls`, `tool_call_id` or role `tool`, so those messages stay
//! verbatim in the tail with their pairing intact.

use serde_json::{json, Value};

/// Split a message list into `(middle_to_summarize, tail_to_keep)`.
///
/// The system message (index 0 by convention) is never part of the middle.
/// The tail keeps at least `keep_recent` messages; when a tool-related message
/// sits inside that window, the boundary moves earlier so the tool pair stays
/// whole and verbatim. `None` when there is nothing to summarize.
pub fn split(messages: &[Value], keep_recent: usize) -> Option<(Vec<Value>, Vec<Value>)> {
    let len = messages.len();
    if len <= 1 {
        return None;
    }

    // The middle may not contain tool-related messages: it stops at the first
    // one, which becomes the start of the tail instead.
    let mut tool_boundary = len;
    for (index, message) in messages.iter().enumerate() {
        if is_tool_message(message) {
            tool_boundary = index;
            break;
        }
    }

    // The earliest message the tail may start at, to honor keep_recent. The
    // effective boundary is the smaller of the two: tool safety wins over the
    // recency window (keeping more messages verbatim is always safe).
    let tail_boundary = if len > keep_recent { len - keep_recent } else { 1 };
    let tail_start = tool_boundary.min(tail_boundary);

    // Index 0 is the system message (or the conversation opener): the middle
    // is never empty-trivial; a tail that starts at or before it leaves
    // nothing to summarize.
    if tail_start <= 1 {
        return None;
    }

    Some((messages[1..tail_start].to_vec(), messages[tail_start..].to_vec()))
}

/// The rewritten history: `[system (if any)] + [summary] + [tail]`.
///
/// The tail is re-derived with the same rules as [`split`], so the same
/// inputs always produce the same rewrite. The original first user message
/// is replaced by the summary message; that is safe because the session key
/// is computed from the original body before any rewriting happens.
pub fn rewritten(messages: &[Value], summary_text: &str, keep_recent: usize) -> Vec<Value> {
    let len = messages.len();
    let mut new_messages = Vec::new();

    if let Some(system) = messages
        .iter()
        .find(|message| message.get("role").and_then(Value::as_str) == Some("system"))
    {
        new_messages.push(system.clone());
    }

    new_messages.push(json!({
        "role": "user",
        "content": format!("Summary of the earlier conversation (auto-compacted by the proxy):\n{summary_text}")
    }));

    let mut tool_boundary = len;
    for (index, message) in messages.iter().enumerate() {
        if is_tool_message(message) {
            tool_boundary = index;
            break;
        }
    }
    let tail_boundary = if len > keep_recent { len - keep_recent } else { 1 };
    let tail_start = tool_boundary.min(tail_boundary).max(1);

    new_messages.extend(messages[tail_start..].iter().cloned());
    new_messages
}

/// The instruction sent upstream when asking for a summary.
pub fn summarization_prompt() -> &'static str {
    "Summarize this conversation so an assistant can continue it: keep key \
     facts, decisions, file paths, commands and open tasks. Mention how the \
     conversation began. Be terse."
}

fn is_tool_message(message: &Value) -> bool {
    if message.get("role").and_then(Value::as_str) == Some("tool") {
        return true;
    }
    message.get("tool_calls").is_some() || message.get("tool_call_id").is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn user(text: &str) -> Value {
        json!({"role": "user", "content": text})
    }

    fn assistant(text: &str) -> Value {
        json!({"role": "assistant", "content": text})
    }

    #[test]
    fn splits_middle_and_tail_by_recency() {
        let messages: Vec<Value> = (0..12).map(|i| user(&format!("m{i}"))).collect();
        let (middle, tail) = split(&messages, 4).unwrap();
        assert_eq!(middle.len(), 7); // messages 1..8
        assert_eq!(tail.len(), 4); // messages 8..12
        assert_eq!(middle[0]["content"], "m1");
        assert_eq!(tail[3]["content"], "m11");
    }

    #[test]
    fn nothing_to_compact_returns_none() {
        let short = vec![user("a"), user("b")];
        assert!(split(&short, 8).is_none());
        assert!(split(&[], 8).is_none());
    }

    #[test]
    fn tool_messages_bound_the_middle() {
        let mut messages: Vec<Value> = (0..8).map(|i| user(&format!("m{i}"))).collect();
        messages[3] = json!({"role": "assistant", "tool_calls": [{"id": "t1", "function": {"name": "ls"}}]});
        messages[4] = json!({"role": "tool", "tool_call_id": "t1", "content": "out"});
        let (middle, tail) = split(&messages, 2).unwrap();
        // The tail starts at the tool_call (index 3), keeping the pair intact.
        assert_eq!(middle.len(), 2); // messages 1..3
        assert!(tail[0].get("tool_calls").is_some());
        assert_eq!(tail[1]["role"], "tool");
        // Nothing tool-related ever lands in the middle.
        assert!(middle.iter().all(|m| !is_tool_message(m)));
    }

    #[test]
    fn rewritten_is_system_summary_tail() {
        let messages = vec![
            json!({"role": "system", "content": "sys"}),
            user("first"),
            assistant("answer"),
            user("second"),
        ];
        let rewritten = rewritten(&messages, "the summary", 2);
        assert_eq!(rewritten.len(), 4);
        assert_eq!(rewritten[0]["role"], "system");
        assert_eq!(rewritten[0]["content"], "sys");
        assert_eq!(rewritten[1]["role"], "user");
        assert!(rewritten[1]["content"].as_str().unwrap().contains("the summary"));
        assert!(rewritten[1]["content"].as_str().unwrap().contains("auto-compacted"));
        // Tail of 2: the last two messages.
        assert_eq!(rewritten[2]["content"], "answer");
        assert_eq!(rewritten[3]["content"], "second");
    }
}
