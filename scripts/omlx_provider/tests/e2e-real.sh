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
BIN="${OMLX_BIN:-$ROOT/target/release/omlx-client}"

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

# ------------------------------------------------------------- serve  ----
# The proxy against the real server: /healthz answers locally, a real chat
# streams through it, and /sessions records the turn with real usage numbers.
say "serve contra el server real (proxy, sesiones)"
SERVE_PORT=$(python3 -c 'import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
SESSIONS_LOG="$TMP/real-sessions.jsonl"
"$BIN" serve --port "$SERVE_PORT" --sessions-log "$SESSIONS_LOG" >"$TMP/serve.out" 2>"$TMP/serve.err" &
SERVE_PID=$!
SERVE_READY=0
i=0
while [ "$i" -lt 200 ]; do
    if curl -s -o /dev/null -m 1 "http://127.0.0.1:$SERVE_PORT/healthz"; then
        SERVE_READY=1
        break
    fi
    i=$((i + 1))
    sleep 0.05
done
if [ "$SERVE_READY" -eq 1 ]; then
    pass "serve: /healthz responde en el puerto elegido"
else
    fail "serve: /healthz responde en el puerto elegido" "$(cat "$TMP/serve.err")"
fi

if [ "$SERVE_READY" -eq 1 ] && [ -n "$MODEL" ]; then
    # Un turno real a traves del proxy: el modelo contesta y el proxy lo cuenta.
    STATUS=$(curl -s -o "$TMP/serve-chat.txt" -m 120 -w '%{http_code}' \
        -X POST "http://127.0.0.1:$SERVE_PORT/v1/chat/completions" \
        -H 'Content-Type: application/json' \
        -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"responde solo: ok\"}],\"max_tokens\":8}" 2>/dev/null)
    if [ "$STATUS" = "200" ] && grep -q '"choices"' "$TMP/serve-chat.txt"; then
        pass "serve: un chat real atraviesa el proxy"
    else
        fail "serve: un chat real atraviesa el proxy" "HTTP $STATUS: $(head -c 200 "$TMP/serve-chat.txt")"
    fi

    sleep 0.3
    if curl -s -m 5 "http://127.0.0.1:$SERVE_PORT/sessions" | python3 -c '
import json, sys
try:
    session = json.load(sys.stdin)["sessions"][0]
except Exception:
    raise SystemExit("no session recorded")
assert session["turns"] >= 1, session
usage = session.get("usage") or {}
assert usage.get("prompt_tokens"), session
print("ok")
' 2>/dev/null | grep -q ok; then
        pass "serve: /sessions registra el turno con usage real"
    else
        fail "serve: /sessions registra el turno con usage real" "$(curl -s -m 5 "http://127.0.0.1:$SERVE_PORT/sessions" | head -c 300)"
    fi

    if [ -s "$SESSIONS_LOG" ]; then
        pass "serve: el JSONL de sesiones recibe el turno"
    else
        fail "serve: el JSONL de sesiones recibe el turno" "log vacio"
    fi
else
    skip "serve: chat real a traves del proxy (sin modelo determinado)"
fi
kill "$SERVE_PID" 2>/dev/null

printf '\n=== resultado e2e real: %d ok, %d fallo(s)\n' "$PASS" "$FAIL"
[ -n "$FAILED" ] && printf 'fallaron:%s\n' "$FAILED"
[ "$FAIL" -eq 0 ]
