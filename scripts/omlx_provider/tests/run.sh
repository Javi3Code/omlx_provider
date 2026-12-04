#!/usr/bin/env bash
# Integration suite for the omlx CLI and the bash extension.
# Runs against tests/fake_omlx.py, never against a real OMLX server.
# Bash 3.2 compatible (macOS /bin/bash): no associative arrays, no mapfile.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="${OMLX_TEST_BIN:-$ROOT/target/release/omlx-client}"
FAKE="$ROOT/tests/fake_omlx.py"

# Scratch lives outside the repository so it can never enter the diff.
TMP=$(mktemp -d) || exit 1
case "$TMP" in
    "$ROOT" | "$ROOT"/*)
        printf 'refusing to run: scratch dir %s is inside the repository\n' "$TMP" >&2
        exit 1
        ;;
esac

# The suite must never read this machine's real config (~/ai_suite/configs/omlx).
export HOME="$TMP/home-suite"
mkdir -p "$HOME"

# The fake upstream's prefix. One place, so the suite never assumes /v1
# implicitly; tests/run.sh's path tests exercise other prefixes on purpose.
PREFIX="/v1"

PASS=0
FAIL=0
FAILED=""

FAKE_PID=""
EXTRA_PID=""
SERVE_PID=""

cleanup() {
    [ -n "$SERVE_PID" ] && kill "$SERVE_PID" 2>/dev/null
    [ -n "$EXTRA_PID" ] && kill "$EXTRA_PID" 2>/dev/null
    [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT

pass() {
    PASS=$((PASS + 1))
    printf 'ok   %s\n' "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    FAILED="$FAILED $1"
    printf 'FAIL %s\n' "$1"
    printf '     %s\n' "${2:-}"
}

free_port() {
    python3 -c 'import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()'
}

start_fake() {
    FAKE_PORT=$(free_port)
    export OMLX_FAKE_API_KEY="testkey"
    export OMLX_FAKE_AUTH_LOG="$TMP/auth.log"
    # Every request body is recorded here; tests assert what the client sends.
    export OMLX_FAKE_BODY_LOG="$TMP/body.json"
    : >"$TMP/auth.log"
    python3 "$FAKE" "$FAKE_PORT" >"$TMP/fake.out" 2>"$TMP/fake.err" &
    FAKE_PID=$!
    local i=0
    while [ "$i" -lt 200 ]; do
        if curl -s -o /dev/null -m 1 -H "Authorization: Bearer $OMLX_FAKE_API_KEY" \
            "http://127.0.0.1:$FAKE_PORT$PREFIX/models"; then
            : >"$TMP/auth.log"
            return 0
        fi
        i=$((i + 1))
        sleep 0.05
    done
    return 1
}

# Shared environment for every CLI invocation: config comes from the environment.
cli() {
    env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" "$BIN" "$@"
}

# ---------------------------------------------------------------- harness ---

test_binary_exists() {
    if [ -x "$BIN" ]; then
        pass "binary exists at $BIN"
    else
        fail "binary exists at $BIN" "missing; run: cargo build --release"
    fi
}

start_extra_fake() {
    # $1 = api prefix, $2 = models path, $3 = chat path (empty = derive from prefix)
    EXTRA_PORT=$(free_port)
    env OMLX_FAKE_API_PREFIX="${1:-/v1}" \
        OMLX_FAKE_MODELS_PATH="${2:-}" \
        OMLX_FAKE_CHAT_PATH="${3:-}" \
        python3 "$FAKE" "$EXTRA_PORT" >"$TMP/extra-fake.out" 2>&1 &
    EXTRA_PID=$!
    local i=0
    while [ "$i" -lt 200 ]; do
        if curl -s -o /dev/null -m 1 "http://127.0.0.1:$EXTRA_PORT/"; then
            return 0
        fi
        i=$((i + 1))
        sleep 0.05
    done
    return 1
}

test_custom_api_prefix() {
    local url out code i
    if ! start_extra_fake "/openai/v2"; then
        fail "paths: works under a base path other than $PREFIX" "could not start the fake"
        return
    fi
    url="http://127.0.0.1:$EXTRA_PORT/openai/v2"

    if env OMLX_BASE_URL="$url" OMLX_API_KEY="testkey" "$BIN" models --json 2>"$TMP/err" | grep -q 'fake-small'; then
        pass "paths: models works under a base path other than $PREFIX"
    else
        fail "paths: models works under a base path other than $PREFIX" "$(cat "$TMP/err")"
    fi

    out=$(env OMLX_BASE_URL="$url" OMLX_API_KEY="testkey" "$BIN" chat --no-stream "ping" 2>"$TMP/err")
    code=$?
    if [ "$code" -eq 0 ] && [ "$out" = "Hola, mundo|ping" ]; then
        pass "paths: chat works under a base path other than $PREFIX"
    else
        fail "paths: chat works under a base path other than $PREFIX" "exit $code: $out $(cat "$TMP/err")"
    fi

    kill "$EXTRA_PID" 2>/dev/null
    EXTRA_PID=""
}

test_custom_endpoint_paths() {
    local url fixture out code
    if ! start_extra_fake "" "/catalog" "/complete"; then
        fail "paths: endpoint names come from the config file" "could not start the fake"
        return
    fi
    url="http://127.0.0.1:$EXTRA_PORT"
    fixture="$TMP/env-paths.json"
    python3 - "$fixture" "$url" <<'PY2'
import json, sys
path, base_url = sys.argv[1], sys.argv[2]
json.dump({
    "base_url": base_url,
    "api_key": "testkey",
    "paths": {"models": "/catalog", "chat": "/complete"},
}, open(path, "w", encoding="utf-8"), indent=2)
PY2

    if env -u OMLX_BASE_URL -u OMLX_API_KEY OMLX_CONFIG="$fixture" OMLX_SETTINGS_PATH="$TMP/none.json" \
        "$BIN" models --json 2>"$TMP/err" | grep -q 'fake-small'; then
        pass "paths: models honours a custom endpoint name"
    else
        fail "paths: models honours a custom endpoint name" "$(cat "$TMP/err")"
    fi

    out=$(env -u OMLX_BASE_URL -u OMLX_API_KEY OMLX_CONFIG="$fixture" OMLX_SETTINGS_PATH="$TMP/none.json" \
        "$BIN" chat --no-stream "ping" 2>"$TMP/err")
    code=$?
    if [ "$code" -eq 0 ] && [ "$out" = "Hola, mundo|ping" ]; then
        pass "paths: chat honours a custom endpoint name"
    else
        fail "paths: chat honours a custom endpoint name" "exit $code: $out $(cat "$TMP/err")"
    fi

    kill "$EXTRA_PID" 2>/dev/null
    EXTRA_PID=""
}

# ---------------------------------------------------------------- config ---

test_config_from_env_and_settings() {
    local home out code
    home="$TMP/home-settings"
    mkdir -p "$home/.omlx"
    cat >"$home/.omlx/settings.json" <<JSON
{"server":{"host":"127.0.0.1","port":$FAKE_PORT},"auth":{"api_key":"testkey"}}
JSON
    out=$(env -u OMLX_BASE_URL -u OMLX_API_KEY HOME="$home" "$BIN" models --json 2>"$TMP/err")
    code=$?
    if [ "$code" -ne 0 ]; then
        fail "config: settings.json is discovered under \$HOME" "exit $code: $(cat "$TMP/err")"
    elif printf '%s' "$out" | grep -q 'fake-small'; then
        pass "config: settings.json is discovered under \$HOME"
    else
        fail "config: settings.json is discovered under \$HOME" "no model id in output: $out"
    fi
}

test_config_missing_reports_how_to_configure() {
    local home code err
    home="$TMP/home-empty"
    mkdir -p "$home"
    err=$(env -u OMLX_BASE_URL -u OMLX_API_KEY -u OMLX_SETTINGS_PATH HOME="$home" \
        "$BIN" models 2>&1 >/dev/null)
    code=$?
    if [ "$code" -eq 0 ]; then
        fail "config: missing settings fails with guidance" "exited 0"
    elif printf '%s' "$err" | grep -q 'settings.json' &&
        printf '%s' "$err" | grep -q 'OMLX_BASE_URL'; then
        pass "config: missing settings fails with guidance"
    else
        fail "config: missing settings fails with guidance" "stderr was: $err"
    fi
}

test_config_malformed_settings_is_named() {
    local home code err
    home="$TMP/home-broken"
    mkdir -p "$home/.omlx"
    printf '{ broken json' >"$home/.omlx/settings.json"
    err=$(env -u OMLX_BASE_URL -u OMLX_API_KEY -u OMLX_SETTINGS_PATH HOME="$home" \
        "$BIN" models 2>&1 >/dev/null)
    code=$?
    if [ "$code" -eq 0 ]; then
        fail "config: a malformed settings.json is reported as malformed" "exited 0"
    elif printf '%s' "$err" | grep -qi 'json'; then
        pass "config: a malformed settings.json is reported as malformed"
    else
        fail "config: a malformed settings.json is reported as malformed" "stderr was: $err"
    fi
}

test_chat_sends_reasoning_and_sampling() {
    local body="$TMP/body.json" code
    env OMLX_FAKE_BODY_LOG="$body" OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" \
        "$BIN" chat --no-stream --no-thinking --reasoning-effort high --thinking-budget 64 \
        --max-tokens 5 --temperature 0.2 --top-p 0.9 --top-k 10 --seed 7 --stop END "ping" \
        >/dev/null 2>"$TMP/err"
    code=$?
    if [ "$code" -ne 0 ]; then
        fail "chat: exposes reasoning and sampling flags" "exit $code: $(cat "$TMP/err")"
        return
    fi
    if python3 - "$body" <<'PY2'
import json, sys
sent = json.load(open(sys.argv[1], encoding="utf-8"))
expected = {
    "enable_thinking": False,
    "reasoning_effort": "high",
    "thinking_budget": 64,
    "max_tokens": 5,
    "temperature": 0.2,
    "top_p": 0.9,
    "top_k": 10,
    "seed": 7,
    "stop": ["END"],
}
for key, want in expected.items():
    got = sent.get(key)
    assert got == want, "%s: sent %r, want %r" % (key, got, want)
PY2
    then
        pass "chat: exposes reasoning and sampling flags"
    else
        fail "chat: exposes reasoning and sampling flags" "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])))' "$body" 2>/dev/null | head -c 300)"
    fi
}

test_chat_stats_reports_usage() {
    local out err code
    out=$(env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" "$BIN" chat --no-stream --stats "ping" 2>"$TMP/stats.err")
    code=$?
    err=$(cat "$TMP/stats.err")
    if [ "$code" -ne 0 ]; then
        fail "chat --stats: reports tokens, cache, speed and ttft" "exit $code: $err"
    elif [ "$out" != "Hola, mundo|ping" ]; then
        fail "chat --stats: reports tokens and speed" "stdout changed: $out"
    elif ! printf '%s' "$err" | grep -q '14 prompt' || ! printf '%s' "$err" | grep -q '149.3 tok/s' \
        || ! printf '%s' "$err" | grep -q '12 cached (86%)'; then
        fail "chat --stats: reports tokens and speed" "stderr: $err"
    else
        pass "chat --stats: reports tokens, cache, speed and ttft"
    fi
}

test_chat_stats_asks_for_usage_when_streaming() {
    local body="$TMP/body.json" err
    env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" \
        "$BIN" chat --stats "ping" >/dev/null 2>"$TMP/stats-stream.err"
    err=$(cat "$TMP/stats-stream.err")
    if python3 -c 'import json,sys
sent = json.load(open(sys.argv[1], encoding="utf-8"))
assert sent.get("stream") is True, sent.get("stream")
assert (sent.get("stream_options") or {}).get("include_usage") is True, sent.get("stream_options")' "$body" 2>"$TMP/err"; then
        if printf '%s' "$err" | grep -q 'tok/s'; then
            pass "chat --stats: pide usage en streaming y lo reporta"
        else
            fail "chat --stats: pide usage en streaming y lo reporta" "stderr: $err"
        fi
    else
        fail "chat --stats: pide usage en streaming y lo reporta" "$(cat "$TMP/err")"
    fi
}

test_chat_rejects_bad_values() {
    local code err
    err=$(env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" "$BIN" chat --max-tokens abc "ping" 2>&1 >/dev/null)
    code=$?
    if [ "$code" -eq 0 ]; then
        fail "chat: rejects a non-numeric flag value" "exited 0"
    elif printf '%s' "$err" | grep -q 'max-tokens'; then
        pass "chat: rejects a non-numeric flag value"
    else
        fail "chat: rejects a non-numeric flag value" "stderr: $err"
    fi
}

# ---------------------------------------------------------------- models ---

test_models_table() {
    local out code
    out=$(cli models 2>"$TMP/err")
    code=$?
    if [ "$code" -ne 0 ]; then
        fail "models: lists upstream models" "exit $code: $(cat "$TMP/err")"
    elif printf '%s' "$out" | grep -q 'fake-small' &&
        printf '%s' "$out" | grep -q 'fake-vision'; then
        pass "models: lists upstream models"
    else
        fail "models: lists upstream models" "output: $out"
    fi
}

test_models_json() {
    local out code
    out=$(cli models --json 2>"$TMP/err")
    code=$?
    if [ "$code" -ne 0 ]; then
        fail "models --json: valid JSON with ids" "exit $code: $(cat "$TMP/err")"
        return
    fi
    if printf '%s' "$out" | python3 -c 'import json,sys
data = json.load(sys.stdin)
ids = [m["id"] for m in data]
assert ids == ["fake-small", "fake-vision"], ids' 2>"$TMP/json.err"; then
        pass "models --json: valid JSON with ids"
    else
        fail "models --json: valid JSON with ids" "$(cat "$TMP/json.err") :: $out"
    fi
}

test_models_unauthorized() {
    local err code
    err=$(env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="wrong" "$BIN" models 2>&1 >/dev/null)
    code=$?
    if [ "$code" -eq 0 ]; then
        fail "models: upstream 401 surfaces as failure" "exited 0"
    elif printf '%s' "$err" | grep -q '401'; then
        pass "models: upstream 401 surfaces as failure"
    else
        fail "models: upstream 401 surfaces as failure" "stderr was: $err"
    fi
}

test_stats_prints_counters() {
    local out
    out=$(cli stats 2>&1)
    if printf '%s' "$out" | grep -q '83' && printf '%s' "$out" | grep -q '164.5 tok/s' \
        && printf '%s' "$out" | grep -q '97.6%'; then
        pass "stats: prints requests, throughput and cache hit rate"
    else
        fail "stats: prints requests, throughput and cache hit rate" "$out"
    fi
}

test_stats_json_includes_usage() {
    local out
    out=$(cli stats --json --usage 2>&1)
    if printf '%s' "$out" | python3 -c 'import json,sys
data = json.load(sys.stdin)
assert data["stats"]["total_requests"] == 83, data["stats"]
assert data["usage"]["totals"]["requests"] == 92, data["usage"]' 2>"$TMP/err"; then
        pass "stats --json --usage: both payloads"
    else
        fail "stats --json --usage: both payloads" "$(cat "$TMP/err") :: $out"
    fi
}

test_stats_range_window() {
    local out
    out=$(cli stats --range 7d 2>&1)
    if printf '%s' "$out" | grep -q 'usage (7d)' && printf '%s' "$out" | grep -q 'cached    2654995 (97%)'; then
        pass "stats --range: asks for a window the server accepts, cache included"
    else
        fail "stats --range: asks for a window the server accepts, cache included" "$out"
    fi
}

test_stats_rejects_unknown_range() {
    local err code
    err=$(cli stats --range week 2>&1 >/dev/null)
    code=$?
    if [ "$code" -eq 0 ]; then
        fail "stats --range: rejects a window the server does not accept" "exited 0"
    elif printf '%s' "$err" | grep -q 'valid:' && printf '%s' "$err" | grep -q '30d'; then
        pass "stats --range: rejects a window the server does not accept"
    else
        fail "stats --range: rejects a window the server does not accept" "$err"
    fi
}

test_stats_model_filter() {
    local out
    out=$(cli stats --model fake-small 2>&1)
    if printf '%s' "$out" | grep -q 'usage (today) · model fake-small'; then
        pass "stats --model: restricts the usage summary"
    else
        fail "stats --model: restricts the usage summary" "$out"
    fi
}

test_stats_unknown_flag() {
    local code err
    err=$(cli stats --nope 2>&1 >/dev/null)
    code=$?
    if [ "$code" -ne 0 ] && printf '%s' "$err" | grep -q 'nope'; then
        pass "stats: rejects an unknown flag"
    else
        fail "stats: rejects an unknown flag" "exit $code: $err"
    fi
}

test_doctor_reports_healthy() {
    local out code
    out=$(cli doctor 2>&1)
    code=$?
    if [ "$code" -eq 0 ] && printf '%s' "$out" | grep -q 'everything checks out'; then
        pass "doctor: a working setup passes"
    else
        fail "doctor: a working setup passes" "exit $code: $out"
    fi
}

test_doctor_fails_when_server_is_down() {
    local out code
    out=$(env OMLX_BASE_URL="http://127.0.0.1:1$PREFIX" OMLX_API_KEY="testkey" "$BIN" doctor 2>&1)
    code=$?
    if [ "$code" -eq 0 ]; then
        fail "doctor: an unreachable server fails loudly" "exited 0"
    elif printf '%s' "$out" | grep -q 'FAIL.*server' && printf '%s' "$out" | grep -q 'next:'; then
        pass "doctor: an unreachable server fails loudly"
    else
        fail "doctor: an unreachable server fails loudly" "$out"
    fi
}

test_doctor_json_is_machine_readable() {
    if cli doctor --json 2>/dev/null | python3 -c 'import json,sys
data = json.load(sys.stdin)
assert data["ok"] is True, data
names = [c["name"] for c in data["checks"]]
assert "config" in names and "server" in names and "pi" in names, names' 2>"$TMP/err"; then
        pass "doctor --json: machine-readable checks"
    else
        fail "doctor --json: machine-readable checks" "$(cat "$TMP/err")"
    fi
}

test_models_status_json_object() {
    local out
    out=$(cli models --status --json 2>"$TMP/err")
    if printf '%s' "$out" | python3 -c 'import json,sys
data = json.load(sys.stdin)
assert data["device"]["chip_name"] == "M5", data["device"]
assert data["model_count"] == 2, data
assert data["loaded_count"] == 1, data
assert isinstance(data["final_ceiling"], (int, float)), data
assert isinstance(data["current_model_memory"], (int, float)), data
by_id = {m["id"]: m for m in data["models"]}
assert by_id["fake-small"]["loaded"] is True, by_id["fake-small"]
assert by_id["fake-small"]["pinned"] is True, by_id["fake-small"]
assert by_id["fake-vision"]["loaded"] is False, by_id["fake-vision"]
s7 = {"id", "loaded", "is_loading", "pinned", "estimated_size",
      "resident_estimated_size", "actual_size"}
for model in data["models"]:
    assert set(model) <= s7 and "id" in model, model
' 2>"$TMP/status.err"; then
        pass "models --status --json: one object with device, counts and S7 model rows"
    else
        fail "models --status --json: one object with device, counts and S7 model rows" "$(cat "$TMP/status.err") :: $out"
    fi
}

test_models_status_human_lines() {
    local out
    out=$(cli models --status 2>"$TMP/err")
    if printf '%s' "$out" | grep -q 'fake-small' && printf '%s' "$out" | grep -q '2.0 GB / 2.1 GB resident · pinned' \
        && printf '%s' "$out" | grep -q 'fake-vision' \
        && printf '%s' "$out" | grep -q 'M5 Max · 128 GB · 40 GPU cores' \
        && printf '%s' "$out" | grep -q 'resident 74.4 GB of ceiling 121.7 GB'; then
        pass "models --status: one line per model, device line and memory line"
    else
        fail "models --status: one line per model, device line and memory line" "$out $(cat "$TMP/err")"
    fi
}

test_models_status_old_server_hint() {
    local port old_pid err code i=0
    port=$(free_port)
    env OMLX_FAKE_API_KEY="testkey" OMLX_FAKE_NO_STATUS=1 \
        python3 "$FAKE" "$port" >"$TMP/old-fake.out" 2>&1 &
    old_pid=$!
    while [ "$i" -lt 200 ]; do
        curl -s -o /dev/null -m 1 "http://127.0.0.1:$port/" && break
        i=$((i + 1))
        sleep 0.05
    done
    err=$(env OMLX_BASE_URL="http://127.0.0.1:$port/v1" OMLX_API_KEY="testkey" "$BIN" models --status 2>&1 >/dev/null)
    code=$?
    kill "$old_pid" 2>/dev/null
    if [ "$code" -ne 0 ] && printf '%s' "$err" | grep -q '404' \
        && printf '%s' "$err" | grep -q '0.8+' && printf '%s' "$err" | grep -q 'admin'; then
        pass "models --status: an older server (404) fails with the admin-endpoint hint"
    else
        fail "models --status: an older server (404) fails with the admin-endpoint hint" "exit $code: $err"
    fi
}



test_chat_reads_prompt_from_stdin() {
    local out code
    out=$(printf 'ping' | cli chat --no-stream 2>"$TMP/err")
    code=$?
    if [ "$code" -eq 0 ] && [ "$out" = "Hola, mundo|ping" ]; then
        pass "chat: reads the prompt from stdin when there are no words"
    else
        fail "chat: reads the prompt from stdin when there are no words" "exit $code: $out $(cat "$TMP/err")"
    fi
}

test_chat_dash_reads_stdin() {
    local out
    out=$(printf 'ping' | cli chat --no-stream - 2>/dev/null)
    if [ "$out" = "Hola, mundo|ping" ]; then
        pass "chat: '-' means stdin explicitly"
    else
        fail "chat: '-' means stdin explicitly" "$out"
    fi
}

test_chat_envelope_is_one_object() {
    local out
    out=$(cli chat --envelope "ping" 2>"$TMP/err")
    if printf '%s' "$out" | python3 -c 'import json,sys
data = json.load(sys.stdin)
assert data["text"] == "Hola, mundo|ping", data["text"]
assert data["model"] == "fake-small", data["model"]
assert data["usage"]["completion_tokens"] == 8, data["usage"]' 2>"$TMP/err"; then
        pass "chat --envelope: one JSON object with text, model and usage"
    else
        fail "chat --envelope: one JSON object with text, model and usage" "$(cat "$TMP/err") :: $out"
    fi
}

test_chat_system_file() {
    local body="$TMP/body.json" prompt_file="$TMP/system.txt"
    printf 'eres breve' >"$prompt_file"
    env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" \
        "$BIN" chat --no-stream --system-file "$prompt_file" "ping" >/dev/null 2>"$TMP/err"
    if python3 -c 'import json,sys
sent = json.load(open(sys.argv[1], encoding="utf-8"))
messages = sent["messages"]
assert messages[0]["role"] == "system", messages[0]
assert messages[0]["content"] == "eres breve", messages[0]' "$body" 2>"$TMP/err"; then
        pass "chat --system-file: the file becomes the system prompt"
    else
        fail "chat --system-file: the file becomes the system prompt" "$(cat "$TMP/err")"
    fi
}

test_setup_writes_the_chosen_model() {
    local fixture="$TMP/env-setup.json" code
    write_config_fixture "$fixture" "base_url=$BASE_URL" api_key=testkey
    env OMLX_CONFIG="$fixture" OMLX_SETTINGS_PATH="$TMP/none.json" \
        "$BIN" setup --model fake-vision --yes >"$TMP/setup.txt" 2>&1
    code=$?
    if [ "$code" -ne 0 ]; then
        fail "setup: writes the chosen default model" "$(cat "$TMP/setup.txt")"
    elif python3 -c 'import json,sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["model"] == "fake-vision", data.get("model")
assert data["base_url"] == sys.argv[2], data["base_url"]
assert data["api_key"] == "testkey", "other keys must survive"' "$fixture" "$BASE_URL" 2>"$TMP/err"; then
        pass "setup: writes the chosen default model"
    else
        fail "setup: writes the chosen default model" "$(cat "$TMP/err")"
    fi
}

test_setup_dry_run_writes_nothing() {
    local fixture="$TMP/env-setup-dry.json" before after
    write_config_fixture "$fixture" "base_url=$BASE_URL" api_key=testkey
    before=$(shasum "$fixture" | cut -d' ' -f1)
    env OMLX_CONFIG="$fixture" OMLX_SETTINGS_PATH="$TMP/none.json" \
        "$BIN" setup --model fake-small --dry-run >/dev/null 2>&1
    after=$(shasum "$fixture" | cut -d' ' -f1)
    if [ "$before" = "$after" ]; then
        pass "setup --dry-run: writes nothing"
    else
        fail "setup --dry-run: writes nothing" "the config changed"
    fi
}

test_setup_rejects_unknown_model() {
    local fixture="$TMP/env-setup-bad.json" err
    write_config_fixture "$fixture" "base_url=$BASE_URL" api_key=testkey
    err=$(env OMLX_CONFIG="$fixture" OMLX_SETTINGS_PATH="$TMP/none.json" \
        "$BIN" setup --model nope --yes 2>&1 >/dev/null)
    if printf '%s' "$err" | grep -q 'not served' && printf '%s' "$err" | grep -q 'fake-small'; then
        pass "setup: an unknown model fails and lists what is served"
    else
        fail "setup: an unknown model fails and lists what is served" "$err"
    fi
}

# ---------------------------------------------------------------- serve ---

start_proxy() {
    # $1 = optional --sessions-log path, $2 = optional --request-log path.
    # Forwards to the fake upstream.
    SERVE_PORT=$(free_port)
    env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" \
        "$BIN" serve --port "$SERVE_PORT" ${1:+--sessions-log "$1"} ${2:+--request-log "$2"} \
        >"$TMP/serve.out" 2>"$TMP/serve.err" &
    SERVE_PID=$!
    local i=0
    while [ "$i" -lt 200 ]; do
        if curl -s -o /dev/null -m 1 "http://127.0.0.1:$SERVE_PORT/healthz"; then
            return 0
        fi
        i=$((i + 1))
        sleep 0.05
    done
    return 1
}

stop_proxy() {
    [ -n "$SERVE_PID" ] && kill "$SERVE_PID" 2>/dev/null
    SERVE_PID=""
}

test_serve_healthz_answers_locally() {
    local out code
    if ! start_proxy; then
        fail "serve: /healthz answers without the upstream" "proxy did not come up: $(cat "$TMP/serve.err")"
        return
    fi
    out=$(curl -s -m 5 "http://127.0.0.1:$SERVE_PORT/healthz")
    code=$?
    if [ "$code" -eq 0 ] && echo "$out" | grep -q '"ok": *true'; then
        pass "serve: /healthz answers without the upstream"
    else
        fail "serve: /healthz answers without the upstream" "exit $code: $out"
    fi
}

test_serve_forwards_models_and_injects_auth() {
    local out
    # No Authorization header on the client side: the proxy must inject its own.
    : >"$TMP/auth.log"
    out=$(curl -s -m 5 "http://127.0.0.1:$SERVE_PORT$PREFIX/models")
    if echo "$out" | grep -q 'fake-small' && grep -q 'Bearer testkey' "$TMP/auth.log"; then
        pass "serve: forwards /models and injects the upstream key"
    else
        fail "serve: forwards /models and injects the upstream key" \
            "models: $out; auth log: $(cat "$TMP/auth.log")"
    fi
}

test_serve_replaces_client_key_with_configured_one() {
    local out
    # A wrong client key must not reach the upstream: the proxy's key wins.
    : >"$TMP/auth.log"
    out=$(curl -s -m 5 -H "Authorization: Bearer wrong-key" \
        "http://127.0.0.1:$SERVE_PORT$PREFIX/models")
    if echo "$out" | grep -q 'fake-small' && grep -q 'Bearer testkey' "$TMP/auth.log"; then
        pass "serve: replaces the client key with the configured one"
    else
        fail "serve: replaces the client key with the configured one" \
            "models: $out; auth log: $(cat "$TMP/auth.log")"
    fi
}

test_serve_streams_chat_passthrough() {
    local out
    out=$(curl -s -m 10 -N -X POST "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions" \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"ping"}],"stream":true}')
    if echo "$out" | grep -q 'data: ' && echo "$out" | grep -q '\[DONE\]'; then
        pass "serve: streams chat SSE through unchanged"
    else
        fail "serve: streams chat SSE through unchanged" "got: $out"
    fi
}

test_serve_json_chat_passthrough() {
    local out
    out=$(curl -s -m 10 -X POST "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions" \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"ping"}]}')
    if echo "$out" | grep -q 'Hola, mundo|ping'; then
        pass "serve: forwards non-streaming chat and its JSON body"
    else
        fail "serve: forwards non-streaming chat and its JSON body" "got: $out"
    fi
}

test_serve_reports_upstream_errors() {
    local code
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' \
        "http://127.0.0.1:$SERVE_PORT$PREFIX/nope")
    if [ "$code" = "404" ]; then
        pass "serve: passes upstream status codes through"
    else
        fail "serve: passes upstream status codes through" "got HTTP $code"
    fi
}

test_serve_refuses_chunked_body_with_501() {
    local code
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' \
        -H "Transfer-Encoding: chunked" -X POST \
        "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions" -d '{}')
    if [ "$code" = "501" ]; then
        pass "serve: chunked request bodies get 501"
    else
        fail "serve: chunked request bodies get 501" "got HTTP $code"
    fi
}

test_serve_rejects_malformed_content_length_with_400() {
    # curl rewrites a hand-set Content-Length, so speak the raw protocol.
    local out
    out=$(python3 - "$SERVE_PORT" "$PREFIX/chat/completions" <<'PYEOF'
import socket, sys
sock = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5)
request = ("POST " + sys.argv[2] + " HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: abc\r\n\r\n{}").encode()
sock.sendall(request)
try:
    data = sock.recv(4096)
except socket.timeout:
    data = b"<timeout>"
print(data.decode("utf-8", "replace").split("\r\n")[0])
PYEOF
)
    if echo "$out" | grep -q ' 400 '; then
        pass "serve: malformed Content-Length gets 400"
    else
        fail "serve: malformed Content-Length gets 400" "status line: $out"
    fi
}

test_serve_rejects_oversized_body_with_413() {
    local code
    code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' -X POST \
        "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions" \
        -H 'Content-Type: application/json' -H 'Content-Length: 70000000' -d '{}')
    if [ "$code" = "413" ]; then
        pass "serve: oversized body gets 413"
    else
        fail "serve: oversized body gets 413" "got HTTP $code"
    fi
}

test_serve_rejects_port_zero() {
    local out code pid
    # Watchdog: if a regression ever makes --port 0 listen, the run must fail,
    # not hang. Bash 3.2: no timeout(1) on macOS, so poll and kill.
    env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" \
        "$BIN" serve --port 0 >"$TMP/port0.out" 2>&1 &
    pid=$!
    local i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 60 ]; do
        i=$((i + 1))
        sleep 0.05
done
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
        fail "serve: rejects --port 0" "--port 0 started listening instead of failing"
        return
    fi
    wait "$pid" 2>/dev/null
    code=$?
    out=$(cat "$TMP/port0.out")
    if [ "$code" -ne 0 ] && echo "$out" | grep -q 'between 1 and 65535'; then
        pass "serve: rejects --port 0"
    else
        fail "serve: rejects --port 0" "exit $code: $out"
    fi
}

test_serve_tracks_sessions_and_logs_jsonl() {
    local out turn_line
    if ! start_proxy "$TMP/sessions.jsonl"; then
        fail "serve: session tracking with JSONL log" "proxy did not come up: $(cat "$TMP/serve.err")"
        return
    fi
    # Two turns of one conversation: the prefix (first user message) repeats.
    curl -s -o /dev/null -m 10 -X POST "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions" \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"hola"}],"stream":true}'
    curl -s -o /dev/null -m 10 -X POST "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions" \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"hola"},{"role":"assistant","content":"chau"},{"role":"user","content":"seguimos"}],"stream":true}'

    out=$(curl -s -m 5 "http://127.0.0.1:$SERVE_PORT/sessions")
    if printf '%s' "$out" | python3 -c '
import json, sys
payload = json.load(sys.stdin)
sessions = payload["sessions"]
assert len(sessions) == 1, sessions
session = sessions[0]
assert session["turns"] == 2, session
assert session["model"] == "fake-small", session
assert session["usage"]["tps"] == 149.32, session
assert session["usage"]["prompt_tokens"] == 14, session
assert session["baseline_tps"] == 149.32, session
assert session["max_model_len"] == 8192, session
assert "context_pressure" in session, session
' 2>/dev/null; then
        pass "serve: /sessions reports one session with two turns of usage"
    else
        fail "serve: /sessions reports one session with two turns of usage" "$out"
    fi

    if [ -s "$TMP/sessions.jsonl" ] && [ "$(wc -l <"$TMP/sessions.jsonl" | tr -d ' ')" = "2" ]; then
        turn_line=$(python3 -c '
import json, sys
with open(sys.argv[1]) as handle:
    lines = [json.loads(line) for line in handle if line.strip()]
print("ok" if [line["turn"] for line in lines] == [1, 2] and all(line["session"] == lines[0]["session"] for line in lines) else "bad")
' "$TMP/sessions.jsonl" 2>/dev/null)
        if [ "$turn_line" = "ok" ]; then
            pass "serve: JSONL session log gets one line per turn"
        else
            fail "serve: JSONL session log gets one line per turn" "$(cat "$TMP/sessions.jsonl")"
        fi
    else
        fail "serve: JSONL session log gets one line per turn" \
            "log: $(cat "$TMP/sessions.jsonl" 2>/dev/null)"
    fi
    stop_proxy
}

test_serve_request_log_rows() {
    if ! start_proxy "$TMP/reqlog-sessions.jsonl" "$TMP/request.log"; then
        fail "serve: --request-log appends one row per chat request" \
            "proxy did not come up: $(cat "$TMP/serve.err")"
        return
    fi
    # One streaming and one non-streaming chat request, one row each.
    curl -s -o /dev/null -m 10 -X POST "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions" \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"stream one"}],"stream":true}'
    curl -s -o /dev/null -m 10 -X POST "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions" \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"plain one"}]}'
    sleep 0.5
    stop_proxy

    if [ -s "$TMP/request.log" ] && python3 - "$TMP/request.log" <<'PYEOF' 2>"$TMP/reqlog.err"
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    rows = [json.loads(line) for line in handle if line.strip()]
assert len(rows) == 2, rows
keys = {"ts", "model", "session", "stream", "prompt_tokens", "completion_tokens",
        "reasoning_tokens", "cached_tokens", "generation_tps", "ttft_ms", "degraded"}
for row in rows:
    assert set(row.keys()) == keys, row
    assert row["model"] == "fake-small", row
    assert isinstance(row["session"], str) and row["session"], row
    assert row["prompt_tokens"] > 0, row
    assert row["completion_tokens"] > 0, row
    assert isinstance(row["stream"], bool), row
    assert isinstance(row["degraded"], bool), row
    ts = row["ts"]
    assert len(ts) == 25 and ts[10] == "T" and ts[19] in "+-" and ts[22] == ":", ts
streamed = [row for row in rows if row["stream"]]
plain = [row for row in rows if not row["stream"]]
assert len(streamed) == 1 and len(plain) == 1, rows
assert isinstance(streamed[0]["ttft_ms"], (int, float)), streamed[0]
assert plain[0]["ttft_ms"] is None, plain[0]
PYEOF
    then
        pass "serve: --request-log appends one row per chat request"
    else
        fail "serve: --request-log appends one row per chat request" \
            "$(cat "$TMP/reqlog.err" 2>/dev/null) log: $(cat "$TMP/request.log" 2>/dev/null)"
    fi

    if [ -s "$TMP/reqlog-sessions.jsonl" ] &&
        [ "$(wc -l <"$TMP/reqlog-sessions.jsonl" | tr -d ' ')" = "2" ]; then
        pass "serve: request log and session log coexist"
    else
        fail "serve: request log and session log coexist" \
            "session log: $(cat "$TMP/reqlog-sessions.jsonl" 2>/dev/null)"
    fi
}

test_serve_reads_port_and_log_from_config() {
    local cfg port out
    port=$(free_port)
    cfg="$TMP/serve-env.json"
    cat >"$cfg" <<JSON
{
  "base_url": "$BASE_URL",
  "api_key": "testkey",
  "serve": {"port": $port, "sessions_log": "$TMP/config-sessions.jsonl"}
}
JSON
    rm -f "$TMP/config-sessions.jsonl"
    env OMLX_CONFIG="$cfg" "$BIN" serve >"$TMP/serve.out" 2>"$TMP/serve.err" &
    SERVE_PID=$!
    local i=0
    while [ "$i" -lt 200 ]; do
        if curl -s -o /dev/null -m 1 "http://127.0.0.1:$port/healthz"; then
            break
        fi
        i=$((i + 1))
        sleep 0.05
    done
    if ! curl -s -o /dev/null -m 1 "http://127.0.0.1:$port/healthz"; then
        fail "serve: port and sessions_log come from the config file" \
            "proxy did not come up on $port: $(cat "$TMP/serve.err")"
        stop_proxy
        return
    fi
    curl -s -o /dev/null -m 10 -X POST "http://127.0.0.1:$port$PREFIX/chat/completions" \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"hola"}],"stream":true}'
    stop_proxy
    if [ -s "$TMP/config-sessions.jsonl" ]; then
        pass "serve: port and sessions_log come from the config file"
    else
        fail "serve: port and sessions_log come from the config file" \
            "no JSONL at the configured path"
    fi
}

test_doctor_checks_the_serve_proxy() {
    local cfg port out
    port=$(free_port)
    cfg="$TMP/serve-env.json"
    if [ ! -f "$cfg" ]; then
        cat >"$cfg" <<JSON
{
  "base_url": "$BASE_URL",
  "api_key": "testkey",
  "serve": {"port": $port}
}
JSON
    fi

    # Dead port: warn, not FAIL (the proxy is optional infrastructure).
    out=$(env OMLX_CONFIG="$cfg" "$BIN" doctor 2>/dev/null)
    if echo "$out" | grep -q 'warn.*serve.*not answering'; then
        pass "doctor: warns when the configured serve proxy is down"
    else
        fail "doctor: warns when the configured serve proxy is down" "$(echo "$out" | grep serve)"
    fi

    # Live proxy: ok.
    env OMLX_CONFIG="$cfg" "$BIN" serve >"$TMP/serve.out" 2>"$TMP/serve.err" &
    SERVE_PID=$!
    local i=0
    while [ "$i" -lt 200 ]; do
        curl -s -o /dev/null -m 1 "http://127.0.0.1:$port/healthz" && break
        i=$((i + 1))
        sleep 0.05
    done
    out=$(env OMLX_CONFIG="$cfg" "$BIN" doctor 2>/dev/null)
    if echo "$out" | grep -q 'ok.*serve.*healthz'; then
        pass "doctor: ok when the serve proxy answers"
    else
        fail "doctor: ok when the serve proxy answers" "$(echo "$out" | grep serve)"
    fi
    stop_proxy

    # No serve section in the config: the check is absent, not warn.
    out=$(cli doctor 2>/dev/null)
    if echo "$out" | grep -q ' serve '; then
        fail "doctor: skips the serve check when unconfigured" "$(echo "$out" | grep serve)"
    else
        pass "doctor: skips the serve check when unconfigured"
    fi
}

test_serve_compaction_rewrites_degraded_history() {
    local cfg port
    port=$(free_port)
    cfg="$TMP/compact-env.json"
    cat >"$cfg" <<JSON
{
  "base_url": "http://127.0.0.1:$COMPACT_FAKE_PORT/v1",
  "api_key": "testkey",
  "serve": {
    "port": $port,
    "sessions_log": "$TMP/compact-sessions.jsonl",
    "degrade_min_turns": 4,
    "compaction": {"enabled": true, "keep_recent": 2}
  }
}
JSON
    rm -f "$TMP/compact-sessions.jsonl"
    env OMLX_CONFIG="$cfg" "$BIN" serve >"$TMP/compact.out" 2>"$TMP/compact.err" &
    SERVE_PID=$!
    local i=0
    while [ "$i" -lt 200 ]; do
        curl -s -o /dev/null -m 1 "http://127.0.0.1:$port/healthz" && break
        i=$((i + 1))
        sleep 0.05
    done

    # Six turns of ONE conversation, each re-sending the whole history, as the
    # third party really does. The fake reports falling tok/s (100,100,100,
    # 100,100,20), so the last turn is far under the baseline. The body is
    # built by python3 so the JSON is always well formed.
    python3 - "$port" <<'PYEOF'
import json, sys, urllib.request
port = sys.argv[1]
url = f"http://127.0.0.1:{port}/v1/chat/completions"
messages = [{"role": "user", "content": "start"}]
# Seven turns: the drop lands on turn six, so the rewrite applies on turn
# seven (the summary is cached on the turn that reports the drop).
for turn in range(1, 8):
    messages.append({"role": "assistant", "content": f"a{turn}"})
    messages.append({"role": "user", "content": f"u{turn}"})
    body = json.dumps({"model": "fake-small", "stream": True, "messages": messages}).encode()
    request = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=20) as response:
        response.read()
PYEOF
    sleep 0.3
    local sessions compacted
    sessions=$(curl -s -m 5 "http://127.0.0.1:$port/sessions")
    stop_proxy

    compacted=$(printf '%s' "$sessions" | python3 -c '
import json, sys
try:
    session = json.load(sys.stdin)["sessions"][0]
except Exception:
    print("no-session"); raise SystemExit
print("yes" if session.get("compacted") else "no")
' 2>/dev/null)
    if [ "$compacted" = "yes" ]; then
        pass "serve: a degraded session gets compacted"
    else
        fail "serve: a degraded session gets compacted" "$sessions"
    fi

    if printf '%s' "$sessions" | python3 -c '
import json, sys
session = json.load(sys.stdin)["sessions"][0]
original = session.get("original_messages")
compacted = session.get("compacted_messages")
assert isinstance(original, int) and isinstance(compacted, int), session
assert compacted < original, (original, compacted)
' 2>/dev/null; then
        pass "serve: the compacted history is shorter than the original"
    else
        fail "serve: the compacted history is shorter than the original" "$sessions"
    fi

    if [ -s "$TMP/compact-sessions.jsonl" ] && grep -q '"compacted":true' "$TMP/compact-sessions.jsonl"; then
        pass "serve: the JSONL log records the compaction"
    else
        fail "serve: the JSONL log records the compaction" "$(tail -2 "$TMP/compact-sessions.jsonl" 2>/dev/null)"
    fi
}

test_serve_compaction_off_by_default() {
    local cfg port configureq
    port=$(free_port)
    cfg="$TMP/nocompact-env.json"
    cat >"$cfg" <<JSON
{
  "base_url": "http://127.0.0.1:$COMPACT_FAKE_PORT/v1",
  "api_key": "testkey",
  "serve": {"port": $port}
}
JSON
    env OMLX_CONFIG="$cfg" "$BIN" serve >"$TMP/nocompact.out" 2>"$TMP/nocompact.err" &
    SERVE_PID=$!
    local i=0
    while [ "$i" -lt 200 ]; do
        curl -s -o /dev/null -m 1 "http://127.0.0.1:$port/healthz" && break
        i=$((i + 1))
        sleep 0.05
    done
    python3 - "$port" <<'PYEOF'
import json, sys, urllib.request
port = sys.argv[1]
url = f"http://127.0.0.1:{port}/v1/chat/completions"
messages = [{"role": "user", "content": "start"}]
# Seven turns: the drop lands on turn six, so the rewrite applies on turn
# seven (the summary is cached on the turn that reports the drop).
for turn in range(1, 8):
    messages.append({"role": "assistant", "content": f"a{turn}"})
    messages.append({"role": "user", "content": f"u{turn}"})
    body = json.dumps({"model": "fake-small", "stream": True, "messages": messages}).encode()
    request = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=20) as response:
        response.read()
PYEOF
    sleep 0.3
    local sessions
    sessions=$(curl -s -m 5 "http://127.0.0.1:$port/sessions")
    stop_proxy
    if printf '%s' "$sessions" | python3 -c '
import json, sys
session = json.load(sys.stdin)["sessions"][0]
assert not session.get("compacted"), session
' 2>/dev/null; then
        pass "serve: compaction stays off when not configured"
    else
        fail "serve: compaction stays off when not configured" "$sessions"
    fi
}

test_serve_proxy_suite() {
    # One proxy instance shared by the checks above, then stopped.
    test_serve_healthz_answers_locally
    test_serve_forwards_models_and_injects_auth
    test_serve_replaces_client_key_with_configured_one
    test_serve_streams_chat_passthrough
    test_serve_json_chat_passthrough
    test_serve_reports_upstream_errors
    test_serve_refuses_chunked_body_with_501
    test_serve_rejects_malformed_content_length_with_400
    test_serve_rejects_oversized_body_with_413
    test_serve_rejects_port_zero
    stop_proxy
    test_serve_tracks_sessions_and_logs_jsonl
    test_serve_request_log_rows
    test_serve_reads_port_and_log_from_config
    test_doctor_checks_the_serve_proxy

    # Compaction needs its own upstream with a tok/s sequence: a degraded
    # session is what triggers the rewrite.
    COMPACT_FAKE_PORT=$(free_port)
    env OMLX_FAKE_API_KEY="testkey" OMLX_FAKE_TPS_SEQUENCE="100,100,100,100,100,20" \
        python3 "$FAKE" "$COMPACT_FAKE_PORT" >"$TMP/compact-fake.out" 2>&1 &
    EXTRA_PID=$!
    local i=0
    while [ "$i" -lt 200 ]; do
        curl -s -o /dev/null -m 1 -H "Authorization: Bearer testkey" \
            "http://127.0.0.1:$COMPACT_FAKE_PORT/v1/models" && break
        i=$((i + 1))
        sleep 0.05
    done
    test_serve_compaction_rewrites_degraded_history
    test_serve_compaction_off_by_default
    kill "$EXTRA_PID" 2>/dev/null
    EXTRA_PID=""
}

# ------------------------------------------------------------------ chat ---

test_chat_streams_text() {
    local out code
    out=$(cli chat "ping" 2>"$TMP/err")
    code=$?
    if [ "$code" -ne 0 ]; then
        fail "chat: streams assistant text" "exit $code: $(cat "$TMP/err")"
    elif [ "$out" != "Hola, mundo" ]; then
        fail "chat: streams assistant text" "stdout was: $out"
    else
        pass "chat: streams assistant text"
    fi
}

test_chat_no_stream_forwards_body() {
    local out code
    out=$(cli chat --no-stream "ping" 2>"$TMP/err")
    code=$?
    if [ "$code" -ne 0 ]; then
        fail "chat --no-stream: single response, prompt forwarded" "exit $code: $(cat "$TMP/err")"
    elif [ "$out" != "Hola, mundo|ping" ]; then
        fail "chat --no-stream: single response, prompt forwarded" "stdout was: $out"
    else
        pass "chat --no-stream: single response, prompt forwarded"
    fi
}

test_chat_falls_back_when_upstream_ignores_stream() {
    local out code
    out=$(cli chat --model fake-json "ping" 2>"$TMP/err")
    code=$?
    if [ "$code" -ne 0 ]; then
        fail "chat: falls back when the upstream ignores stream" "exit $code: $(cat "$TMP/err")"
    elif [ "$out" != "Hola, mundo|ping" ]; then
        fail "chat: falls back when the upstream ignores stream" "stdout was: $out"
    else
        pass "chat: falls back when the upstream ignores stream"
    fi
}

test_chat_model_flag() {
    local out code
    out=$(cli chat --json --no-stream --model fake-vision "ping" 2>"$TMP/err")
    code=$?
    if [ "$code" -ne 0 ]; then
        fail "chat --json: exposes chosen model in raw response" "exit $code: $(cat "$TMP/err")"
    elif printf '%s' "$out" | grep -q 'fake-vision'; then
        pass "chat --json: exposes chosen model in raw response"
    else
        fail "chat --json: exposes chosen model in raw response" "output: $out"
    fi
}

# ------------------------------------------------- external config file ---

# Build a config fixture from key=value pairs; numeric values stay numbers.
write_config_fixture() {
    local path="$1"
    shift
    python3 - "$path" "$@" <<'PY2'
import json
import sys

path, pairs = sys.argv[1], sys.argv[2:]
data = {}
for pair in pairs:
    key, _, value = pair.partition("=")
    data[key] = int(value) if value.isdigit() else value
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle, indent=2)
PY2
}

test_config_file_is_used() {
    local fixture="$TMP/env-file.json" out err
    write_config_fixture "$fixture" "base_url=$BASE_URL" api_key=testkey model=fake-small
    out=$(env -u OMLX_BASE_URL -u OMLX_API_KEY OMLX_CONFIG="$fixture" OMLX_SETTINGS_PATH="$TMP/none.json" \
        "$BIN" config --json 2>"$TMP/err")
    err=$(cat "$TMP/err")
    if [ -z "$out" ]; then
        fail "config: the external file supplies the settings" "$err"
        return
    fi
    if python3 -c 'import json,sys
data = json.loads(sys.argv[1])
assert data["config_file"] == sys.argv[2], data["config_file"]
assert data["base_url"] == sys.argv[3], data["base_url"]
assert data["base_url_source"] == sys.argv[2], data["base_url_source"]
assert data["api_key_present"] is True, data
assert data["model"] == "fake-small", data["model"]
assert "paths" in data, data' "$out" "$fixture" "$BASE_URL" 2>"$TMP/parse.err"; then
        if env -u OMLX_BASE_URL -u OMLX_API_KEY OMLX_CONFIG="$fixture" OMLX_SETTINGS_PATH="$TMP/none.json" \
            "$BIN" models --json 2>/dev/null | grep -q 'fake-small'; then
            pass "config: the external file supplies the settings"
        else
            fail "config: the external file supplies the settings" "models did not use the file"
        fi
    else
        fail "config: the external file supplies the settings" "$(cat "$TMP/parse.err")"
    fi
}

test_config_env_beats_file() {
    local fixture="$TMP/env-closed.json"
    write_config_fixture "$fixture" "base_url=http://127.0.0.1:1/v1" api_key=wrongkey
    if env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" OMLX_CONFIG="$fixture" \
        "$BIN" models --json 2>"$TMP/err" | grep -q 'fake-small'; then
        pass "config: environment wins over the external file"
    else
        fail "config: environment wins over the external file" "$(cat "$TMP/err")"
    fi
}

test_config_api_key_from_pointer() {
    local fixture="$TMP/env-keyfrom.json" secret="$TMP/secret.json"
    printf '{"auth": {"api_key": "testkey"}, "unrelated": 1}\n' >"$secret"
    write_config_fixture "$fixture" "base_url=$BASE_URL" "api_key_from=$secret#/auth/api_key"
    if env -u OMLX_API_KEY OMLX_BASE_URL="$BASE_URL" OMLX_CONFIG="$fixture" \
        OMLX_SETTINGS_PATH="$TMP/none.json" "$BIN" models --json 2>"$TMP/err" | grep -q 'fake-small'; then
        pass "config: api_key_from reads the key where it already lives"
    else
        fail "config: api_key_from reads the key where it already lives" "$(cat "$TMP/err")"
    fi
}

test_config_redacts_key_by_default() {
    local fixture="$TMP/env-file.json"
    write_config_fixture "$fixture" "base_url=$BASE_URL" api_key=testkey
    if env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" OMLX_CONFIG="$fixture" \
        "$BIN" config --json >"$TMP/redacted.json" 2>/dev/null &&
        env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" OMLX_CONFIG="$fixture" \
            "$BIN" config --json --show-key >"$TMP/revealed.json" 2>/dev/null; then
        if python3 -c 'import json,sys
redacted = json.load(open(sys.argv[1]))
revealed = json.load(open(sys.argv[2]))
assert "api_key" not in redacted, "key leaked without --show-key"
assert revealed["api_key"] == "testkey"' "$TMP/redacted.json" "$TMP/revealed.json" 2>"$TMP/err"; then
            pass "config: the key is redacted unless --show-key"
        else
            fail "config: the key is redacted unless --show-key" "$(cat "$TMP/err")"
        fi
    else
        fail "config: the key is redacted unless --show-key" "omlx config failed"
    fi
}

test_config_malformed_file_is_named() {
    local fixture="$TMP/env-broken.json" err code
    printf '{ broken config' >"$fixture"
    err=$(env -u OMLX_BASE_URL -u OMLX_API_KEY OMLX_CONFIG="$fixture" "$BIN" config --json 2>&1 >/dev/null)
    code=$?
    if [ "$code" -eq 0 ]; then
        fail "config: a malformed external file is reported as malformed" "exited 0"
    elif printf '%s' "$err" | grep -qi 'json'; then
        pass "config: a malformed external file is reported as malformed"
    else
        fail "config: a malformed external file is reported as malformed" "stderr was: $err"
    fi
}

test_e2e_check_config_runs_without_server() {
    local fixture="$TMP/env-e2e.json"
    write_config_fixture "$fixture" "base_url=$BASE_URL" api_key=testkey
    if env OMLX_CONFIG="$fixture" OMLX_BIN="$BIN" OMLX_SETTINGS_PATH="$TMP/none.json" \
        bash "$ROOT/tests/e2e-real.sh" --check-config >"$TMP/e2e.txt" 2>&1; then
        if grep -q 'PASS config: api key resolved' "$TMP/e2e.txt"; then
            pass "e2e: --check-config valida la config sin server"
        else
            fail "e2e: --check-config valida la config sin server" "$(cat "$TMP/e2e.txt")"
        fi
    else
        fail "e2e: --check-config valida la config sin server" "$(cat "$TMP/e2e.txt")"
    fi
}

test_init_config_creates_private_file() {
    local dir="$TMP/cfgdir" target mode
    target="$dir/env.json"
    if ! env OMLX_CONFIG_DIR="$dir" OMLX_SETTINGS_PATH="$TMP/none.json" OMLX_BIN="$BIN" \
        bash "$ROOT/bash/init-config.sh" >"$TMP/init.txt" 2>&1; then
        fail "init-config: crea el archivo externo en 0600" "$(cat "$TMP/init.txt")"
        return
    fi
    mode=$(stat -f '%Lp' "$target" 2>/dev/null || stat -c '%a' "$target")
    if [ "$mode" != "600" ]; then
        fail "init-config: crea el archivo externo en 0600" "mode is $mode"
    elif python3 -c 'import json,sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert "base_url" in data, data
assert "api_key_from" in data, "the key must be referenced, not copied"
assert "api_key" not in data, "the key must not be copied into the file"' "$target" 2>"$TMP/err"; then
        pass "init-config: crea el archivo externo en 0600"
    else
        fail "init-config: crea el archivo externo en 0600" "$(cat "$TMP/err")"
    fi
}

test_init_config_is_idempotent() {
    local dir="$TMP/cfgdir2" before after
    env OMLX_CONFIG_DIR="$dir" OMLX_SETTINGS_PATH="$TMP/none.json" OMLX_BIN="$BIN" \
        bash "$ROOT/bash/init-config.sh" >/dev/null 2>&1
    before=$(shasum "$dir/env.json" | cut -d' ' -f1)
    env OMLX_CONFIG_DIR="$dir" OMLX_SETTINGS_PATH="$TMP/none.json" OMLX_BIN="$BIN" \
        bash "$ROOT/bash/init-config.sh" >"$TMP/init2.txt" 2>&1
    after=$(shasum "$dir/env.json" | cut -d' ' -f1)
    if [ "$before" = "$after" ] && grep -q 'already exists' "$TMP/init2.txt"; then
        pass "init-config: no pisa una config existente"
    else
        fail "init-config: no pisa una config existente" "$(cat "$TMP/init2.txt")"
    fi
}

test_init_config_dry_run_writes_nothing() {
    local dir="$TMP/cfgdir3"
    if env OMLX_CONFIG_DIR="$dir" OMLX_SETTINGS_PATH="$TMP/none.json" OMLX_BIN="$BIN" \
        bash "$ROOT/bash/init-config.sh" --dry-run >"$TMP/init3.txt" 2>&1 &&
        [ ! -e "$dir/env.json" ]; then
        pass "init-config --dry-run: no escribe nada"
    else
        fail "init-config --dry-run: no escribe nada" "$(cat "$TMP/init3.txt")"
    fi
}

test_publish_check_detects_deny_terms() {
    local deny_present="$TMP/deny-present.txt" deny_absent="$TMP/deny-absent.txt" code
    printf 'omlx\n' >"$deny_present"
    # Generated, never written as a literal: a hardcoded "absent" term would end
    # up in this file, get committed, and then legitimately exist in the history.
    printf 'absent-%s-%s\n' "$$" "$RANDOM" >"$deny_absent"

    env OMLX_DENY_TERMS="$deny_present" bash "$ROOT/tests/publish-check.sh" --quiet \
        >"$TMP/pub-present.txt" 2>&1
    code=$?
    if [ "$code" -eq 0 ]; then
        fail "publish-check: detecta un deny term presente en la historia" "salio 0"
    elif grep -q 'BLOCKER' "$TMP/pub-present.txt"; then
        pass "publish-check: detecta un deny term presente en la historia"
    else
        fail "publish-check: detecta un deny term presente en la historia" "$(cat "$TMP/pub-present.txt")"
    fi

    env OMLX_DENY_TERMS="$deny_absent" bash "$ROOT/tests/publish-check.sh" --quiet \
        >"$TMP/pub-absent.txt" 2>&1
    code=$?
    if [ "$code" -eq 0 ]; then
        pass "publish-check: no inventa blockers cuando el arbol esta limpio"
    else
        fail "publish-check: no inventa blockers cuando el arbol esta limpio" "$(cat "$TMP/pub-absent.txt")"
    fi
}

# ------------------------------------------------------------------ main ---

printf '# omlx test suite\n'
test_binary_exists

if [ ! -x "$BIN" ]; then
    printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
    printf 'aborting: build the binary first (cargo build --release)\n'
    exit 1
fi

if ! start_fake; then
    printf 'FAIL could not start the fake upstream: %s\n' "$(cat "$TMP/fake.err")"
    exit 1
fi
BASE_URL="http://127.0.0.1:$FAKE_PORT$PREFIX"
export BASE_URL

test_config_from_env_and_settings
test_custom_api_prefix
test_custom_endpoint_paths
test_config_missing_reports_how_to_configure
test_config_malformed_settings_is_named
test_config_file_is_used
test_config_env_beats_file
test_config_api_key_from_pointer
test_config_redacts_key_by_default
test_config_malformed_file_is_named
test_e2e_check_config_runs_without_server
test_init_config_creates_private_file
test_init_config_is_idempotent
test_init_config_dry_run_writes_nothing
test_publish_check_detects_deny_terms
test_setup_writes_the_chosen_model
test_setup_dry_run_writes_nothing
test_setup_rejects_unknown_model
test_chat_reads_prompt_from_stdin
test_chat_dash_reads_stdin
test_chat_envelope_is_one_object
test_chat_system_file
test_models_table
test_models_json
test_models_unauthorized
test_stats_prints_counters
test_stats_range_window
test_stats_rejects_unknown_range
test_stats_model_filter
test_stats_json_includes_usage
test_stats_unknown_flag
test_models_status_json_object
test_models_status_human_lines
test_models_status_old_server_hint
test_doctor_reports_healthy
test_doctor_fails_when_server_is_down
test_doctor_json_is_machine_readable
test_chat_streams_text
test_chat_no_stream_forwards_body
test_chat_falls_back_when_upstream_ignores_stream
test_chat_model_flag
test_chat_sends_reasoning_and_sampling
test_chat_stats_reports_usage
test_chat_stats_asks_for_usage_when_streaming
test_chat_rejects_bad_values
test_serve_proxy_suite


# The extension suite lives beside the CLI suite and is optional on its own.
if [ -f "$ROOT/tests/run-bash.sh" ]; then
    if bash "$ROOT/tests/run-bash.sh" "$BIN" "$BASE_URL"; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        FAILED="$FAILED bash-extension-suite"
    fi
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ -n "$FAILED" ] && printf 'failed:%s\n' "$FAILED"
[ "$FAIL" -eq 0 ]
