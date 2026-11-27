# omlx_provider

A lightweight client for a local OMLX (MLX) model server: one Rust binary with
three subcommands, plus a thin bash layer that exposes it as shell commands and
keeps Pi's provider list in sync with what the server is actually serving.

- `omlx models` — what is running right now
- `omlx chat` — one prompt, streamed
- `omlx serve` — OpenAI-compatible front door that injects the API key

No runtime, no daemon, no config file to maintain: one dependency (`serde_json`),
~400 KB binary, everything local over loopback HTTP.

## Why

The server already speaks the OpenAI wire format, but the key, the model ids and
the port live in `~/.omlx/settings.json`. Copying them into every client rots as
soon as a model is added or renamed. This project centralises that: the binary
reads the settings file, the bash layer keeps the declarative config (Pi's
`models.json`) regenerated from live discovery instead of hand-edited.

## Install

```bash
cd ~/workspaces/ai_suite/local_llm/scripts/omlx_provider
cargo build --release          # -> target/release/omlx
./tests/run.sh                 # 19 CLI checks, then the bash suite (21)
cargo test --release           # 23 unit checks
```

Source the extension from your shell rc (`~/.zshrc`) to get the commands:

```bash
source ~/workspaces/ai_suite/local_llm/scripts/omlx_provider/bash/omlx.bash
```

Then: `omlx-models`, `omlx-chat "..."`, `omlx-sync`, `omlx-health`.

## Usage

```bash
omlx models                    # table of id / type / context
omlx models --json             # same data as JSON, for scripts
omlx chat "explain this stack trace"
omlx chat --model my-model --system "be terse" "hi"
omlx chat --no-stream "one shot"
omlx chat --json --no-stream "raw response for tooling"
omlx serve --port 8010         # http://127.0.0.1:8010/v1 for any OpenAI client
```

`serve` exposes `GET /healthz` (200 when the upstream answers, 503 when it does
not) and proxies `/v1/*` unchanged, replacing the client's `Authorization` with
the key from your settings file. Streaming responses are de-chunked and
re-emitted close-delimited, so any SSE client works.

It binds `127.0.0.1` on purpose and authenticates nobody: it is a local helper
that holds a key, not a gateway. `--host 0.0.0.0` would expose a key-injecting
proxy to your network, so do not do it on a shared machine.

Note on reasoning models: OMLX streams `reasoning_content` deltas before the
answer. `omlx chat` prints only `delta.content` (the answer, not the thinking),
while `omlx serve` forwards every field untouched so clients that render
reasoning still receive it.

## Configuration

First match wins:

| Source | What it provides |
| --- | --- |
| `OMLX_BASE_URL`, `OMLX_API_KEY` | explicit overrides |
| `OMLX_SETTINGS_PATH` | settings file to read (default `~/.omlx/settings.json`) |
| that file's `server.host` / `server.port` / `auth.api_key` | host, port, key |

Nothing is hardcoded; if neither the environment nor the settings file is
available the binary fails with the path it looked for and how to override it.

## Keeping Pi in sync

```bash
omlx-sync              # rewrite providers.omlx in ~/.gentle-shell/agent/models.json
omlx-sync --dry-run    # say what would change, write nothing
```

Rules the sync follows:

- only `providers.omlx` is rewritten; every other provider and key keeps its value
  and key order, and unknown fields inside the omlx block are carried over (the
  file itself is re-rendered with two-space indent, so the first run may show a
  whitespace-only diff)
- curated fields (`name`, or anything hand-written) of a model that still exists
  are kept, along with their original position
- a byte-identical result means no write at all, so repeated runs are no-ops
- an empty discovery is refused rather than allowed to wipe your model list
  (`--allow-empty` overrides); `--dry-run` reports without writing
- the previous file is copied to `models.json.bak.<timestamp>` before a write,
  with a unique name per change; a failed backup aborts before touching data
- the write is atomic (`mkstemp` + `fsync` + `os.replace`), keeps the original
  file mode, and follows a symlinked target instead of replacing the link
- `OMLX_PI_MODELS_PATH` points it somewhere else (tests use this)

`apiKey` is kept as the existing dynamic lookup, so the key never lands in the
file in plain text.

## Layout

```
src/main.rs      subcommand dispatch
src/config.rs    environment + settings.json resolution, base URL parsing
src/http.rs      HTTP/1.1 over TcpStream: chunked decode, streamed bodies
src/sse.rs       incremental Server-Sent Events decoder
src/catalog.rs   /v1/models discovery and table rendering
src/models.rs    `omlx models`
src/chat.rs      `omlx chat`
src/serve.rs     `omlx serve`
bash/omlx.bash       shell functions
bash/sync-models.sh  discovery -> models.json (bash + python3 merge)
bash/merge_models.py merge logic for the above
tests/fake_omlx.py   fake upstream used by the integration suite
tests/run.sh         integration suite
```

Bash code targets bash 3.2 (the `/bin/bash` macOS ships) and is also sourceable
from zsh.
