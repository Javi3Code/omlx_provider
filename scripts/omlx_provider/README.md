# omlx_provider

The local-model provider for OMLX: one Rust binary called `omlx` with four
subcommands, a bash layer that exposes it as shell commands, and integrations
that plug it into specific agents.

OMLX speaks the OpenAI wire format, so `omlx serve` is the bridge for any agent or
client — Gentle/Pi, Claude Code, opencode, aider, a raw SDK. Only the integrations
directory knows about specific clients.

- `omlx models` — what is running right now
- `omlx chat` — one prompt, streamed
- `omlx serve` — OpenAI-compatible front door that injects the API key
- `omlx config` — which configuration layer won, and where each value came from

## Integrations

| Integration | What it plugs into | Status |
| --- | --- | --- |
| [`integrations/pi/`](integrations/pi/) | Pi / Gentle: keeps `providers.omlx` in `models.json` regenerated from live discovery | included |

Adding another one does not touch the binary: most agents only need a base URL,
and `omlx serve` already gives them one with the key injected. An integration is
worth its own directory only when the client keeps a config file of its own, as
Pi does.

No runtime, no daemon, no config file to maintain: one dependency (`serde_json`),
~400 KB binary, everything local over loopback HTTP.

## Why

The server already speaks the OpenAI wire format, but the key, the model ids and
the port live in `~/.omlx/settings.json`. Copying them into every client rots as
soon as a model is added or renamed. This project centralises that: the binary
resolves host, port, key and default model once, from a config file that lives
outside your repositories.

## Install

```bash
cargo build --release          # -> target/release/omlx
./tests/run.sh                 # 28 checks, no server or network needed
cargo test --release           # 31 unit checks
```

Source the extension from your shell rc (`~/.zshrc`) to get the commands:

```bash
source /path/to/omlx/bash/omlx.bash
```

Then: `omlx-models`, `omlx-chat "..."`, `omlx-health`, and `omlx-sync` when the
Pi adapter is installed.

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
| `OMLX_CONFIG`, else `~/ai_suite/configs/omlx/env.json` | machine-local config (see below) |
| `OMLX_SETTINGS_PATH` (default `~/.omlx/settings.json`) | host, port, key |

Nothing is hardcoded; if no layer provides a base URL the binary fails with every
path it looked for and how to override it. `omlx config` prints what won and why:

```bash
$ omlx config
config file:   /Users/you/ai_suite/configs/omlx/env.json
base url:      http://127.0.0.1:8000/v1  [from /Users/you/ai_suite/configs/omlx/env.json]
api key:       present  [from /Users/you/ai_suite/configs/omlx/env.json (~/.omlx/settings.json#/auth/api_key)]
default model: your-model-id
serve port:    8010

$ omlx config --json | jq -r .base_url
http://127.0.0.1:8000/v1
```

## Machine-local config, outside every repository

Anything specific to this machine — host, port, default model, key location —
lives outside the repos, one directory per component:

```
~/ai_suite/configs/<component>/env.json
~/ai_suite/configs/omlx/env.json      # what this project reads
```

Create it with:

```bash
bash scripts/omlx_provider/bash/init-config.sh --dry-run   # preview
bash scripts/omlx_provider/bash/init-config.sh             # write, mode 0600
```

It never overwrites an existing file (`--force` rewrites), the directory is
`0700` and the file `0600`, and the key is **referenced, not copied**.

```json
{
  "base_url": "http://127.0.0.1:8000/v1",
  "api_key_from": "~/.omlx/settings.json#/auth/api_key",
  "model": "your-model-id",
  "serve_port": 8010
}
```

| Key | Meaning |
| --- | --- |
| `base_url` | what to talk to |
| `api_key` | literal key (not recommended: it gets copied around) |
| `api_key_from` | `<path>#<json-pointer>` to the file that already holds the key, or a plain file whose whole content is the key |
| `model` | default for `omlx chat` |
| `serve_port` | default for `omlx serve` |

Plain JSON on purpose: read it with whatever you already use —

```bash
jq -r .base_url ~/ai_suite/configs/omlx/env.json
yq -p json '.model' ~/ai_suite/configs/omlx/env.json
python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["serve_port"])' ~/ai_suite/configs/omlx/env.json
```

Keep secrets out of git: those files live outside the repo by construction, and
`.gitignore` additionally blocks `env.local.json` and `*.secret.json`.

## End-to-end against the real server

`tests/run.sh` must pass anywhere, so it never touches a real server. The real
proof is a separate script that reads everything from the config above:

```bash
tests/e2e-real.sh                  # full run: build, discovery, chat, proxy, sync dry-run
tests/e2e-real.sh --check-config   # only validate config resolution (no server)
tests/e2e-real.sh --no-build --no-sync --prompt "di hola"
```

It exits `2` when no server is reachable, so a missing server can never be
mistaken for a pass.

## Optional: keeping Pi (Gentle) in sync

Everything above works with any OpenAI-compatible client. This adapter is the
only Pi-aware part of the project, and it is skippable:

```bash
bash integrations/pi/sync-models.sh            # rewrite providers.omlx in ~/.gentle-shell/agent/models.json
bash integrations/pi/sync-models.sh --dry-run  # say what would change, write nothing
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
src/config_cmd.rs `omlx config`: where each setting came from
bash/omlx.bash       shell functions
bash/init-config.sh  create the machine-local config
integrations/pi/sync-models.sh   Pi adapter: discovery -> models.json
integrations/pi/merge_models.py  merge logic for the adapter
tests/fake_omlx.py   fake upstream used by the integration suite
tests/run.sh         suite: no server, no network
tests/run-bash.sh    shell-layer checks (invoked by run.sh)
tests/e2e-real.sh    the real thing, needs a live server
tests/e2e-real.sh --check-config   validates config only, no server
```

Bash code targets bash 3.2 (the `/bin/bash` macOS ships) and is also sourceable
from zsh.
