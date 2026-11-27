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

# The suite must never read this machine's real config (~/ai_suite/configs/omlx).
export HOME="$TMP/home-suite"
mkdir -p "$HOME"

# The fake upstream's prefix. One place, so the suite never assumes /v1
# implicitly; tests/run.sh's path tests exercise other prefixes on purpose.
PREFIX="/v1"
HEALTH="/healthz"

PASS=0
FAIL=0
FAILED=""

FAKE_PID=""
SERVE_PID=""
EXTRA_PID=""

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
    local url out code proxied foreign i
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

    SERVE_PORT=$(free_port)
    env OMLX_BASE_URL="$url" OMLX_API_KEY="testkey" \
        "$BIN" serve --port "$SERVE_PORT" >"$TMP/serve-extra.log" 2>&1 &
    SERVE_PID=$!
    i=0
    while [ "$i" -lt 200 ]; do
        if curl -s -o /dev/null -m 1 "http://127.0.0.1:$SERVE_PORT/openai/v2/models"; then
            break
        fi
        i=$((i + 1))
        sleep 0.05
    done

    proxied=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$SERVE_PORT/openai/v2/models")
    foreign=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$SERVE_PORT$PREFIX/models")
    kill "$SERVE_PID" 2>/dev/null
    wait "$SERVE_PID" 2>/dev/null
    SERVE_PID=""

    if [ "$proxied" = "200" ] && [ "$foreign" = "404" ]; then
        pass "paths: serve proxies the configured prefix and refuses the others"
    else
        fail "paths: serve proxies the configured prefix and refuses the others" \
            "configured prefix -> $proxied (want 200), /v1 -> $foreign (want 404)"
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
        if curl -s -o /dev/null -m 1 "http://127.0.0.1:$SERVE_PORT$HEALTH"; then
            return 0
        fi
        i=$((i + 1))
        sleep 0.05
    done
    return 1
}

test_serve_healthz() {
    local body code
    body=$(curl -s -m 5 -w '\n%{http_code}' "http://127.0.0.1:$SERVE_PORT$HEALTH")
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
        "http://127.0.0.1:$SERVE_PORT$PREFIX/models")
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
        "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions")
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
        "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions?framing=length")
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
        "http://127.0.0.1:$SERVE_PORT$PREFIX/chat/completions")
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
        "http://127.0.0.1:$SERVE_PORT$PREFIX/models")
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
    write_config_fixture "$fixture" "base_url=$BASE_URL" api_key=testkey model=fake-small serve_port=8099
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
assert data["serve_port"] == 8099, data["serve_port"]' "$out" "$fixture" "$BASE_URL" 2>"$TMP/parse.err"; then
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
