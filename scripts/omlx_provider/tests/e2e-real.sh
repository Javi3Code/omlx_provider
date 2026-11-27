#!/usr/bin/env bash
# e2e-real.sh — end-to-end proof against the real OMLX server.
#
# This is intentionally NOT part of tests/run.sh: that suite must run anywhere
# with no server and no network. This script needs a live OMLX, and it reads
# every machine-specific detail from the external config
# (~/ai_suite/configs/omlx/env.json, or $OMLX_CONFIG) instead of hardcoding it.
#
# Usage:
#     tests/e2e-real.sh                 # full run against the live server
#     tests/e2e-real.sh --check-config  # only validate config resolution, no server
#
# Flags:
#     --check-config   resolve and validate the config, then exit (no server, no build)
#     --no-build       skip cargo build
#     --no-sync        skip the sync-models.sh dry-run
#     --prompt TEXT    prompt used for the generation checks
#
# Exit: 0 all checks passed, 1 a check failed, 2 no reachable server / no config.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="${OMLX_BIN:-$ROOT/target/release/omlx}"

TMP=$(mktemp -d) || exit 1
case "$TMP" in
    "$ROOT" | "$ROOT"/*)
        printf 'refusing to run: scratch dir %s is inside the repository\n' "$TMP" >&2
        exit 1
        ;;
esac
trap 'rm -rf "$TMP"' EXIT

CHECK_CONFIG=0
DO_BUILD=1
DO_SYNC=1
PROMPT="Responde solo con la palabra: listo"

while [ $# -gt 0 ]; do
    case "$1" in
        --check-config) CHECK_CONFIG=1 ;;
        --no-build) DO_BUILD=0 ;;
        --no-sync) DO_SYNC=0 ;;
        --prompt)
            shift
            PROMPT="${1:-}"
            ;;
        -h | --help)
            sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            printf 'e2e-real: unknown argument %s\n' "$1" >&2
            exit 2
            ;;
    esac
    shift
done

PASS=0
FAIL=0
FAILED=""

pass() {
    PASS=$((PASS + 1))
    printf 'PASS %s\n' "$1"
}
fail() {
    FAIL=$((FAIL + 1))
    FAILED="$FAILED $1"
    printf 'FAIL %s\n' "$1"
    printf '     %s\n' "${2:-}"
}
skip() { printf 'SKIP %s\n' "$1"; }

say() { printf '\n=== %s\n' "$1"; }

# ------------------------------------------------------------ config ----

if [ ! -x "$BIN" ]; then
    if [ "$CHECK_CONFIG" -eq 1 ]; then
        printf 'e2e-real: no binary at %s (build it with cargo build --release)\n' "$BIN" >&2
        exit 2
    fi
    printf 'e2e-real: no binary at %s\n' "$BIN" >&2
    exit 2
fi

if ! "$BIN" config --json >"$TMP/config.json" 2>"$TMP/config.err"; then
    printf 'e2e-real: cannot resolve the configuration: %s\n' "$(cat "$TMP/config.err")" >&2
    exit 2
fi

config_field() {
    python3 - "$TMP/config.json" "$1" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
value = data.get(sys.argv[2])
print("" if value is None else value)
PY
}

BASE_URL=$(config_field base_url)
CONFIG_MODEL=$(config_field model)
KEY_PRESENT=$(config_field api_key_present)

# Nothing here assumes /v1 or /healthz: both come from the resolved config.
API_PREFIX=$(python3 - "$BASE_URL" <<'PY2'
import sys
from urllib.parse import urlsplit

print(urlsplit(sys.argv[1]).path.rstrip("/"))
PY2
)
HEALTH_PATH=$(python3 - "$TMP/config.json" <<'PY2'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
print((data.get("paths") or {}).get("health") or "/healthz")
PY2
)
printf 'api prefix:  %s\n' "${API_PREFIX:-<none>}"
printf 'health path: %s\n' "$HEALTH_PATH"

say "configuracion (externa, fuera de git)"
printf 'config file: %s\n' "$(config_field config_file)"
printf 'base url:    %s\n' "$BASE_URL"
printf 'api key:     %s (%s)\n' "$(config_field api_key_present)" "$(config_field api_key_source)"
printf 'model:       %s\n' "${CONFIG_MODEL:-(first the server reports)}"

if [ -z "$BASE_URL" ]; then
    fail "config: base url resolved" "empty"
    printf '\n=== resultado e2e: %d fallo(s)\n' "$FAIL"
    exit 2
else
    pass "config: base url resolved"
fi

if [ "$KEY_PRESENT" = "True" ] || [ "$KEY_PRESENT" = "true" ]; then
    pass "config: api key resolved"
else
    fail "config: api key resolved" "the server will reject authenticated calls"
fi

if "$BIN" config --json >"$TMP/config-redacted.json" 2>/dev/null &&
    ! python3 - "$TMP/config-redacted.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
raise SystemExit(0 if "api_key" in data else 1)
PY
then
    pass "config: the key is not printed by default"
else
    fail "config: the key is not printed by default" "api_key leaked in plain `omlx config --json`"
fi

if [ "$CHECK_CONFIG" -eq 1 ]; then
    printf '\n=== resultado e2e: %d fallo(s) (solo configuracion)\n' "$FAIL"
    [ "$FAIL" -eq 0 ]
    exit $?
fi

# ------------------------------------------------------------- build ----

if [ "$DO_BUILD" -eq 1 ]; then
    say "build"
    if cargo build --release --manifest-path "$ROOT/Cargo.toml" >"$TMP/build.log" 2>&1; then
        pass "cargo build --release ($(stat -f%z "$BIN" 2>/dev/null || stat -c%s "$BIN") bytes)"
    else
        fail "cargo build --release" "$(tail -3 "$TMP/build.log")"
        printf '\n=== resultado e2e: %d fallo(s)\n' "$FAIL"
        exit 1
    fi
fi

# ------------------------------------------------------------ server ----

say "el server responde"
if "$BIN" models >"$TMP/models.txt" 2>"$TMP/models.err"; then
    pass "omlx models contra el server real"
    sed -e 's/^/     /' "$TMP/models.txt"
else
    fail "omlx models contra el server real" "$(cat "$TMP/models.err")"
    printf '\n=== resultado e2e: no hay server alcanzable en %s\n' "$BASE_URL" >&2
    exit 2
fi

MODEL="$CONFIG_MODEL"
if [ -z "$MODEL" ]; then
    MODEL=$("$BIN" models --json 2>/dev/null | python3 -c '
import json, sys
data = json.load(sys.stdin)
for model in data:
    if isinstance(model, dict) and model.get("id"):
        print(model["id"])
        break
')
fi
if [ -z "$MODEL" ]; then
    fail "modelo disponible" "el server no informa ninguno y la config no fija uno"
    exit 2
fi
printf 'modelo en uso: %s\n' "$MODEL"

# ------------------------------------------------------------- chat  ----

say "chat real"
if "$BIN" chat --no-stream --model "$MODEL" "$PROMPT" >"$TMP/chat-plain.txt" 2>"$TMP/chat-plain.err"; then
    if [ -n "$(tr -d '[:space:]' <"$TMP/chat-plain.txt")" ]; then
        pass "chat --no-stream devuelve texto"
        head -c 120 "$TMP/chat-plain.txt" | sed -e 's/^/     /'
        echo
    else
        fail "chat --no-stream devuelve texto" "respuesta vacia"
    fi
else
    fail "chat --no-stream devuelve texto" "$(cat "$TMP/chat-plain.err")"
fi

if "$BIN" chat --model "$MODEL" "$PROMPT" >"$TMP/chat-stream.txt" 2>"$TMP/chat-stream.err"; then
    if grep -q 'data:' "$TMP/chat-stream.txt"; then
        fail "chat streaming imprime solo texto" "el framing SSE llego a stdout"
    elif [ -z "$(tr -d '[:space:]' <"$TMP/chat-stream.txt")" ]; then
        fail "chat streaming imprime solo texto" "respuesta vacia"
    else
        pass "chat streaming imprime solo texto"
    fi
else
    fail "chat streaming imprime solo texto" "$(cat "$TMP/chat-stream.err")"
fi

# --------------------------------------------------------- extension  ----

say "extension bash"
if env OMLX_BIN="$BIN" bash -c 'source "$1/bash/omlx.bash"; omlx-health' _ "$ROOT" >"$TMP/bash-health.txt" 2>&1; then
    pass "omlx-health alcanza el server"
else
    fail "omlx-health alcanza el server" "$(cat "$TMP/bash-health.txt")"
fi
if env OMLX_BIN="$BIN" bash -c 'source "$1/bash/omlx.bash"; omlx-models' _ "$ROOT" >"$TMP/bash-models.txt" 2>&1; then
    pass "omlx-models lista modelos"
else
    fail "omlx-models lista modelos" "$(cat "$TMP/bash-models.txt")"
fi

# ------------------------------------------------------------- proxy  ----

say "proxy OpenAI-compatible"
PORT=$(python3 -c 'import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
"$BIN" serve --port "$PORT" >"$TMP/serve.log" 2>&1 &
SERVE_PID=$!

ready=0
i=0
while [ "$i" -lt 100 ]; do
    if curl -s -o /dev/null -m 1 "http://127.0.0.1:$PORT$HEALTH_PATH"; then
        ready=1
        break
    fi
    i=$((i + 1))
    sleep 0.1
done

if [ "$ready" -eq 1 ]; then
    pass "serve arranca en 127.0.0.1:$PORT"
    if curl -s -m 10 "http://127.0.0.1:$PORT$HEALTH_PATH" >"$TMP/health.json" &&
        grep -q '"status":"ok"' "$TMP/health.json"; then
        pass "serve /healthz reporta ok"
    else
        fail "serve /healthz reporta ok" "$(cat "$TMP/health.json" 2>/dev/null)"
    fi
    if curl -s -m 15 "http://127.0.0.1:$PORT$API_PREFIX/models" >"$TMP/proxy-models.json" &&
        grep -q "$MODEL" "$TMP/proxy-models.json"; then
        pass "serve proxya $API_PREFIX/models"
    else
        fail "serve proxya $API_PREFIX/models" "$(head -c 200 "$TMP/proxy-models.json" 2>/dev/null)"
    fi
    python3 - "$TMP/request.json" "$MODEL" "$PROMPT" <<'PY'
import json, sys
path, model, prompt = sys.argv[1], sys.argv[2], sys.argv[3]
json.dump({"model": model, "messages": [{"role": "user", "content": prompt}], "stream": True},
          open(path, "w", encoding="utf-8"))
PY
    if curl -s -N -m 240 -H 'Content-Type: application/json' \
        -H 'Authorization: Bearer E2E-CLIENT-SECRET' \
        --data-binary "@$TMP/request.json" \
        "http://127.0.0.1:$PORT$API_PREFIX/chat/completions" >"$TMP/proxy-sse.txt" 2>"$TMP/proxy-sse.err"; then
        if grep -q 'data: ' "$TMP/proxy-sse.txt" && grep -q '\[DONE\]' "$TMP/proxy-sse.txt"; then
            pass "serve reenvia streaming SSE real"
        else
            fail "serve reenvia streaming SSE real" "$(head -c 200 "$TMP/proxy-sse.txt")"
        fi
        if grep -q 'E2E-CLIENT-SECRET' "$TMP/proxy-sse.txt"; then
            fail "serve no filtra el header del cliente" "el secreto del cliente aparecio en la respuesta"
        else
            pass "serve no filtra el header del cliente"
        fi
    else
        fail "serve reenvia streaming SSE real" "$(cat "$TMP/proxy-sse.err")"
    fi
else
    fail "serve arranca" "$(tail -3 "$TMP/serve.log")"
fi
kill "$SERVE_PID" 2>/dev/null
wait "$SERVE_PID" 2>/dev/null

# -------------------------------------------------------------- sync  ----

if [ "$DO_SYNC" -eq 1 ]; then
    say "sync contra el models.json real (dry-run)"
    if [ ! -f "$ROOT/integrations/pi/sync-models.sh" ]; then
        skip "sync dry-run (el adaptador de Pi no esta instalado)"
    elif bash "$ROOT/integrations/pi/sync-models.sh" --dry-run >"$TMP/sync.txt" 2>"$TMP/sync.err"; then
        if [ -s "$TMP/sync.err" ]; then
            fail "sync --dry-run sin ruido en stderr" "$(cat "$TMP/sync.err")"
        else
            pass "sync --dry-run responde sin escribir"
            sed -e 's/^/     /' "$TMP/sync.txt"
        fi
    else
        fail "sync --dry-run responde sin escribir" "$(cat "$TMP/sync.err")"
    fi
fi

printf '\n=== resultado e2e real: %d ok, %d fallo(s)\n' "$PASS" "$FAIL"
[ -n "$FAILED" ] && printf 'fallaron:%s\n' "$FAILED"
[ "$FAIL" -eq 0 ]
