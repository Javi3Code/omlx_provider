#!/usr/bin/env bash
# Integration suite for the omlx CLI and the bash extension.
# Runs against tests/fake_omlx.py, never against a real OMLX server.
# Bash 3.2 compatible (macOS /bin/bash): no associative arrays, no mapfile.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="${OMLX_TEST_BIN:-$ROOT/target/release/omlx}"
FAKE="$ROOT/tests/fake_omlx.py"

# Scratch lives outside the repository so it can never enter the diff.
TMP=$(mktemp -d) || exit 1
case "$TMP" in
    "$ROOT" | "$ROOT"/*)
        printf 'refusing to run: scratch dir %s is inside the repository\n' "$TMP" >&2
        exit 1
        ;;
esac

PASS=0
FAIL=0
FAILED=""

FAKE_PID=""
SERVE_PID=""

cleanup() {
    [ -n "$SERVE_PID" ] && kill "$SERVE_PID" 2>/dev/null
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
    : >"$TMP/auth.log"
    python3 "$FAKE" "$FAKE_PORT" >"$TMP/fake.out" 2>"$TMP/fake.err" &
    FAKE_PID=$!
    local i=0
    while [ "$i" -lt 200 ]; do
        if curl -s -o /dev/null -m 1 -H "Authorization: Bearer $OMLX_FAKE_API_KEY" \
            "http://127.0.0.1:$FAKE_PORT/v1/models"; then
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

test_chat_model_flag() {    local out code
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

# ----------------------------------------------------------------- serve ---

start_serve() {
    SERVE_PORT=$(free_port)
    env OMLX_BASE_URL="$BASE_URL" OMLX_API_KEY="testkey" \
        "$BIN" serve --port "$SERVE_PORT" >"$TMP/serve.out" 2>"$TMP/serve.err" &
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

test_serve_healthz() {
    local body code
    body=$(curl -s -m 5 -w '\n%{http_code}' "http://127.0.0.1:$SERVE_PORT/healthz")
    code=$(printf '%s' "$body" | tail -1)
    if [ "$code" = "200" ] && printf '%s' "$body" | grep -q '"status":"ok"'; then
        pass "serve: /healthz reports ok"
    else
        fail "serve: /healthz reports ok" "http $code body: $body"
    fi
}

test_serve_injects_auth() {
    local code seen
    : >"$TMP/auth.log"
    code=$(curl -s -m 5 -o "$TMP/proxy-models.json" -w '%{http_code}' \
        "http://127.0.0.1:$SERVE_PORT/v1/models")
    seen=$(tail -1 "$TMP/auth.log" 2>/dev/null)
    if [ "$code" != "200" ]; then
        fail "serve: injects the upstream api key" "http $code"
    elif [ "$seen" != "Bearer testkey" ]; then
        fail "serve: injects the upstream api key" "upstream saw: '$seen'"
    elif ! grep -q 'fake-small' "$TMP/proxy-models.json"; then
        fail "serve: injects the upstream api key" "body: $(cat "$TMP/proxy-models.json")"
    else
        pass "serve: injects the upstream api key"
    fi
}

check_sse_body() {
    # $1 = body file, $2 = label
    if python3 - "$1" <<'PY'
import json, sys
raw = open(sys.argv[1], "r", encoding="utf-8", errors="replace").read()
if "\r\n" in raw and "data: " not in raw:
    raise SystemExit("chunk framing not decoded")
text = ""
done = False
for line in raw.splitlines():
    if not line.strip():
        continue
    if not line.startswith("data: "):
        raise SystemExit("unexpected line: %r" % line)
    payload = line[len("data: "):]
    if payload == "[DONE]":
        done = True
        continue
    event = json.loads(payload)
    text += event["choices"][0]["delta"].get("content", "")
if not done:
    raise SystemExit("missing [DONE]")
if text != "Hola, mundo":
    raise SystemExit("text was %r" % text)
PY
    then
        pass "$2"
    else
        fail "$2" "body: $(head -c 400 "$1")"
    fi
}

test_serve_stream_chunked_passthrough() {
    local code
    code=$(curl -s -m 10 -o "$TMP/sse-chunked.txt" -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"ping"}],"stream":true}' \
        "http://127.0.0.1:$SERVE_PORT/v1/chat/completions")
    if [ "$code" != "200" ]; then
        fail "serve: streaming passthrough (chunked upstream)" "http $code"
    else
        check_sse_body "$TMP/sse-chunked.txt" "serve: streaming passthrough (chunked upstream)"
    fi
}

test_serve_stream_content_length_passthrough() {
    local code
    code=$(curl -s -m 10 -o "$TMP/sse-length.txt" -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"ping"}],"stream":true}' \
        "http://127.0.0.1:$SERVE_PORT/v1/chat/completions?framing=length")
    if [ "$code" != "200" ]; then
        fail "serve: streaming passthrough (content-length upstream)" "http $code"
    else
        check_sse_body "$TMP/sse-length.txt" "serve: streaming passthrough (content-length upstream)"
    fi
}

test_serve_forwards_json_body() {
    local code
    code=$(curl -s -m 10 -o "$TMP/json-body.json" -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        -d '{"model":"fake-small","messages":[{"role":"user","content":"hola desde el proxy"}],"stream":false}' \
        "http://127.0.0.1:$SERVE_PORT/v1/chat/completions")
    if [ "$code" != "200" ]; then
        fail "serve: forwards JSON requests and returns JSON" "http $code"
    elif grep -q 'hola desde el proxy' "$TMP/json-body.json"; then
        pass "serve: forwards JSON requests and returns JSON"
    else
        fail "serve: forwards JSON requests and returns JSON" "body: $(cat "$TMP/json-body.json")"
    fi
}

test_serve_replaces_client_auth() {
    local code seen
    : >"$TMP/auth.log"
    code=$(curl -s -m 5 -o "$TMP/proxy-auth.json" -w '%{http_code}' \
        -H 'Authorization: Bearer CLIENT-SECRET' \
        "http://127.0.0.1:$SERVE_PORT/v1/models")
    seen=$(tail -1 "$TMP/auth.log" 2>/dev/null)
    if [ "$code" != "200" ]; then
        fail "serve: replaces a client Authorization header" "http $code"
    elif [ "$seen" != "Bearer testkey" ]; then
        fail "serve: replaces a client Authorization header" "upstream saw: '$seen'"
    elif grep -q 'CLIENT-SECRET' "$TMP/proxy-auth.json" "$TMP/serve.err" 2>/dev/null; then
        fail "serve: replaces a client Authorization header" "client secret echoed back"
    else
        pass "serve: replaces a client Authorization header"
    fi
}

test_serve_unknown_path() {
    local code
    code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$SERVE_PORT/nope")
    if [ "$code" = "404" ]; then
        pass "serve: unknown path returns 404"
    else
        fail "serve: unknown path returns 404" "http $code"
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
BASE_URL="http://127.0.0.1:$FAKE_PORT/v1"
export BASE_URL

test_config_from_env_and_settings
test_config_missing_reports_how_to_configure
test_config_malformed_settings_is_named
test_models_table
test_models_json
test_models_unauthorized
test_chat_streams_text
test_chat_no_stream_forwards_body
test_chat_falls_back_when_upstream_ignores_stream
test_chat_model_flag

if start_serve; then
    test_serve_healthz
    test_serve_injects_auth
    test_serve_replaces_client_auth
    test_serve_stream_chunked_passthrough
    test_serve_stream_content_length_passthrough
    test_serve_forwards_json_body
    test_serve_unknown_path
else
    fail "serve: starts and answers /healthz" "$(cat "$TMP/serve.err" 2>/dev/null)"
fi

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
