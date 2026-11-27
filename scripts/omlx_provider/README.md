<p align="center">
  <img src="assets/jeycode.png" width="112" alt="Jey Code">
</p>

<h1 align="center">omlx_provider</h1>

<p align="center">
A tiny client and OpenAI-compatible proxy for a local OMLX model server.<br>
One binary · one direct dependency (`serde_json`) · six crates compiled · no runtime
</p>

```bash
cargo build --release     # -> target/release/omlx, ~400 KB
./tests/run.sh            # 30 checks, no server, no network
```

---

## Why

OMLX already speaks the OpenAI wire format, but the key, the port and the model
ids live in its own settings file. Copying them into every agent rots as soon as a
model is renamed. This resolves them once, from a config file that stays outside
your repositories.

## Commands

| Command | What it does |
| --- | --- |
| `omlx models [--json]` | what the server is serving |
| `omlx chat "<prompt>"` | one prompt, streamed over SSE · `--model` `--system` `--no-stream` `--json` |
| `omlx serve [--port 8010]` | OpenAI-compatible endpoint that injects the key · `GET /healthz` |
| `omlx config [--json] [--show-key]` | which layer supplied each setting · key redacted by default |

Optional shell commands: `source bash/omlx.bash` → `omlx-models`, `omlx-chat`,
`omlx-health`, plus `omlx-sync` when the Pi integration is installed.

## Configuration

Three layers, first match wins:

1. `OMLX_BASE_URL`, `OMLX_API_KEY`
2. `OMLX_CONFIG`, else `~/ai_suite/configs/omlx/env.json`
3. `~/.omlx/settings.json`

The machine-local file lives outside every repository and is created by:

```bash
bash bash/init-config.sh      # writes ~/ai_suite/configs/omlx/env.json, mode 0600
```

Example of what that command writes on a default install: the values below are
the documented defaults, and `model` is filled in only if the server answers.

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
| `api_key_from` | `<path>#<json-pointer>` to the key that already exists, or a plain file holding it |
| `api_key` | literal key — not recommended, it gets copied around |
| `model` | default for `chat` |
| `serve_port` | default for `serve` |
| `paths` | endpoint names under the base URL: `models`, `chat`, `health` (defaults: `/models`, `/chat/completions`, `/healthz`) |

The base URL already carries the path prefix, and `paths` renames the endpoints
under it — nothing about `/v1`, `/models` or `/chat/completions` is compiled in:

```json
{
  "base_url": "http://127.0.0.1:8000/openai/v2",
  "paths": { "models": "/catalog", "chat": "/complete" }
}
```

`serve` proxies exactly that prefix and refuses the rest, so a wrong URL fails
loudly instead of hitting an unrelated endpoint.

Plain JSON: read it with `jq`, `yq` or `python3`. `omlx config` prints which layer
won, without the key unless you pass `--show-key`.

`omlx serve` binds loopback and authenticates nobody on purpose: it is a local
helper that holds a key, not a gateway.

## Integrations

| | Client | What it does |
| --- | --- | --- |
| [`integrations/pi/`](integrations/pi/) | Pi / Gentle | regenerates only `providers.omlx` in `models.json` from live discovery |

Anything else that speaks OpenAI needs no code: point it at `omlx serve`.

## Verification

| Layer | Command | Needs |
| --- | --- | --- |
| unit | `cargo test --release` | nothing (31 tests) |
| integration | `./tests/run.sh` | nothing: fake upstream (30 checks) |
| end-to-end | `./tests/e2e-real.sh` | a live server (`--check-config` needs none) |
| pre-push | `bash tests/publish-check.sh` | nothing |

## Notes

- Rust ≥ 1.74 · bash 3.2 compatible · `python3` for the shell tools
- loopback only, no TLS, by design: OMLX runs on this machine
- `chat` prints `delta.content` only; `serve` forwards every field, reasoning included
- `tests/run.sh` isolates `HOME`, so it never reads your real config

## License

MIT — see [LICENSE](LICENSE). The Jey Code name and logo are brand assets and are
not covered by the MIT grant.
