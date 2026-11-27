<p align="center">
  <img src="assets/jeycode.png" width="112" alt="Jey Code">
</p>

<h1 align="center">omlx_provider</h1>

<p align="center">🌹 <em>a wink to <a href="https://github.com/Gentleman-Programming/gentle-shell">Gentle Shell</a> — the rose is theirs</em></p>

<p align="center">
What the OMLX CLI does not do: prompt from the terminal with real reasoning control,<br>
see the numbers, and keep an agent's provider list in sync.<br>
One binary · one direct dependency (`serde_json`) · no runtime
</p>

```bash
cargo build --release     # -> target/release/omlx-client
bash bash/install.sh      # PATH + shell commands + machine config
omlx-client doctor        # is everything wired?
```

---

## Why

OMLX 0.8 already ships a CLI (`omlx start|serve|launch|…`) and an OpenAI-compatible
server. This does **not** replace either. It fills the gaps: there is no `chat`, no
per-request reasoning control from a shell, no usage summary, and nothing that
keeps Pi's provider list aligned with what the server is actually serving.

The binary is called `omlx-client` on purpose: naming it `omlx` would shadow the
server's own CLI on `PATH`.

## Commands

| Command | What it does |
| --- | --- |
| `omlx-client chat "<prompt>"` | one prompt, streamed · reads stdin when there are no words · `--envelope` for agents · `--stats` (tokens, prompt-cache hits, tok/s, ttft) |
| `omlx-client models [--status] [--json]` | what the server is serving · `--status` adds loaded state and real size |
| `omlx-client config [--json] [--show-key]` | which layer supplied each setting · key redacted |
| `omlx-client stats` | requests, tokens, cache hit rate and average throughput · `--range today\|yesterday\|7d\|30d\|90d\|month` and `--model` for the usage window |
| `omlx-client setup` | pick the default model and write it to the config · `--model`, `--yes`, `--dry-run` |
| `omlx-client doctor` | check config, key, server, endpoints and Pi wiring · `--json` for agents |

Reasoning and sampling, passed through to OMLX's own parameters:

```bash
omlx-client chat --no-thinking "quick answer, no deliberation"
omlx-client chat --reasoning-effort high --thinking-budget 512 "think this through"
omlx-client chat --max-tokens 200 --temperature 0.2 --top-p 0.9 --seed 7 \
  --stop END "deterministic-ish"
omlx-client chat --stats --json "raw response, plus the numbers on stderr"
# omlx-client: 14 prompt + 8 output (0 reasoning) · 7 cached (50%) · 169.2 tok/s · ttft 0.07s
```

For scripts and agents:

```bash
printf '%s' "$STACK_TRACE" | omlx-client chat --system-file prompt.md   # prompt from stdin
omlx-client chat --envelope "summarise this" | jq -r .text              # one JSON object: model, text, usage
omlx-client setup --model my-model --yes                               # write the default once
```

```bash
omlx-client models --status                # which models are loaded, and what they cost in memory
```

Optional shell commands: `source bash/omlx.bash` → `omlx-models`, `omlx-chat`,
`omlx-health`, and `omlx-sync` when the Pi integration is installed.

## Handing this to an agent

An agent that needs this tool should run three commands and stop guessing:

```bash
omlx-client doctor            # 0 = wired; 1 = something FAILed, with the fix on the same line
omlx-client chat --stats "ok" # proves a real generation works, and prints the numbers
omlx-sync --dry-run           # only if the agent keeps a provider list (Pi/Gentle)
```

`doctor` is the contract: each line is `ok`, `warn` or `FAIL` plus a `next:` action,
and `--json` returns the same as `{"ok": bool, "checks": [...]}`. It never mutates
anything, so it is safe to run before every session.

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
the documented defaults, and `model` is filled in only if the server answers:

```json
{
  "base_url": "http://127.0.0.1:8000/v1",
  "api_key_from": "~/.omlx/settings.json#/auth/api_key",
  "model": "your-model-id"
}
```

| Key | Meaning |
| --- | --- |
| `base_url` | what to talk to |
| `api_key_from` | `<path>#<json-pointer>` to the key that already exists, or a plain file holding it |
| `api_key` | literal key — not recommended, it gets copied around |
| `model` | default for `chat` |
| `paths` | endpoint names under the base URL: `models`, `chat` (defaults `/models`, `/chat/completions`) |

The base URL already carries the path prefix, and `paths` renames the endpoints
under it — nothing about `/v1`, `/models` or `/chat/completions` is compiled in:

```json
{
  "base_url": "http://127.0.0.1:8000/openai/v2",
  "paths": { "models": "/catalog", "chat": "/complete" }
}
```

Plain JSON: read it with `jq`, `yq` or `python3`. `omlx-client config` prints which
layer won, without the key unless you pass `--show-key`.

## Integrations

| | Client | What it does |
| --- | --- | --- |
| [`integrations/pi/`](integrations/pi/) | Pi / Gentle | regenerates only `providers.omlx` in `models.json`, and installs an `omlx-docs` subagent that writes documentation on the local model |

## Verification

| Layer | Command | Needs |
| --- | --- | --- |
| unit | `cargo test --release` | nothing (35 tests) |
| integration | `./tests/run.sh` | nothing: fake upstream (49 checks) |
| end-to-end | `./tests/e2e-real.sh` | a live server (`--check-config` needs none) |
| pre-push | `bash tests/publish-check.sh` | nothing |

## Notes

- Rust ≥ 1.74 · bash 3.2 compatible · `python3` for the shell tools
- loopback only, no TLS, by design: OMLX runs on this machine
- `chat` prints the answer; `--stats` writes usage to stderr so stdout stays pipeable
- `tests/run.sh` isolates `HOME`, so it never reads your real config

## Acknowledgements

The rose belongs to [Gentle Shell](https://github.com/Gentleman-Programming/gentle-shell);
this project grew inside that harness and borrowed its discipline.

In honor of **nan** and **helmcito**.

## License

MIT — see [LICENSE](LICENSE). The Jey Code name and logo are brand assets and are
not covered by the MIT grant.
