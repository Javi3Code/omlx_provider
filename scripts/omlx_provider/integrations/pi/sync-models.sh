#!/usr/bin/env bash
# sync-models.sh — Pi / Gentle adapter: keep the `omlx` provider block in Pi's
# models.json honest. This is the only part of the project that knows about Pi;
# the omlx binary itself works with any OpenAI-compatible client.
#
# Reads the models the local server is actually serving (via `omlx models --json`)
# and rewrites only the `providers.omlx` entry: other providers keep their values
# and key order, and fields this script does not know about are carried over. The
# file itself is re-rendered with two-space indentation. The previous file is
# backed up, the write is atomic, and the original mode is kept.
#
# Usage:
#     bash integrations/pi/sync-models.sh [--dry-run]
#
# Environment:
#     OMLX_PI_MODELS_PATH   file to update (default ~/.gentle-shell/agent/models.json)
#     OMLX_BIN              omlx binary (default: this checkout's release build)
#     OMLX_BASE_URL         base URL to record (default: derived from ~/.omlx/settings.json)
#     OMLX_SETTINGS_PATH    settings file used for that derivation
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
MERGER="$ROOT/integrations/pi/merge_models.py"
DRY_RUN=0

# Scratch file shared with the EXIT trap: it must outlive main(), because a
# `local` would already be unwound when the trap runs under `set -u`.
DISCOVERED_TMP=""

cleanup() {
    if [ -n "$DISCOVERED_TMP" ] && [ -f "$DISCOVERED_TMP" ]; then
        rm -f "$DISCOVERED_TMP"
    fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

for argument in "$@"; do
    case "$argument" in
        --dry-run)
            DRY_RUN=1
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            printf 'sync-models: unknown argument %s\n' "$argument" >&2
            exit 2
            ;;
    esac
done

settings_file() {
    printf '%s\n' "${OMLX_SETTINGS_PATH:-$HOME/.omlx/settings.json}"
}

resolve_bin() {
    if [ -n "${OMLX_BIN:-}" ]; then
        printf '%s\n' "$OMLX_BIN"
        return 0
    fi
    local candidate
    for candidate in "$ROOT/target/release/omlx-client" "$ROOT/target/debug/omlx-client"; do
        if [ -x "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    command -v omlx-client 2>/dev/null
}

resolve_base_url() {
    if [ -n "${OMLX_BASE_URL:-}" ]; then
        printf '%s\n' "${OMLX_BASE_URL%/}"
        return 0
    fi
    python3 - "$(settings_file)" <<'PY'
import json
import sys

path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
except OSError as exc:
    sys.stderr.write("sync-models: cannot read %s: %s\n" % (path, exc))
    raise SystemExit(1)
except ValueError as exc:
    sys.stderr.write("sync-models: %s is not valid JSON: %s\n" % (path, exc))
    raise SystemExit(1)

server = data.get("server") or {}
host = server.get("host") or "127.0.0.1"
port = server.get("port") or 8000
print("http://%s:%s/v1" % (host, port))
PY
}

main() {
    local bin base_url target
    bin=$(resolve_bin)
    if [ -z "$bin" ]; then
        printf 'sync-models: no omlx-client binary. Build it: cargo build --release --manifest-path %s/Cargo.toml\n' \
            "$ROOT/Cargo.toml" >&2
        return 127
    fi

    base_url=$(resolve_base_url) || return 1
    target="${OMLX_PI_MODELS_PATH:-$HOME/.gentle-shell/agent/models.json}"

    DISCOVERED_TMP=$(mktemp) || return 1
    if ! "$bin" models --json >"$DISCOVERED_TMP" 2>/dev/null; then
        printf 'sync-models: cannot list models from %s (is OMLX running?)\n' "$base_url" >&2
        return 1
    fi

    local python_args
    python_args=(--target "$target" --models "$DISCOVERED_TMP" --base-url "$base_url")
    if [ "$DRY_RUN" = "1" ]; then
        python_args+=(--dry-run)
    fi

    python3 "$MERGER" "${python_args[@]}"
}

main "$@"
