<p align="center">
  <img src="assets/jeycode.png" width="112" alt="Jey Code">
</p>

<h1 align="center">omlx_provider</h1>

<p align="center">
What the OMLX CLI does not do: prompt from the terminal with real reasoning control,<br>
see the numbers, and keep an agent's provider list in sync.<br>
One binary · one direct dependency (`serde_json`) · no runtime<br>
<sub>A <strong>j.Ai</strong> project</sub>
</p>

```bash
cargo build --release     # -> target/release/omlx-client
bash bash/install.sh      # PATH + shell commands + machine config
omlx-client doctor        # is everything wired?
```

## What it is

`omlx-client` talks to the OMLX server's OpenAI-compatible API. It augments
`omlx start|serve|launch` — it does not replace it and it is not a proxy. The
binary is named `omlx-client` so it never shadows `omlx` on `PATH`.

It adds what the server CLI leaves out: `chat`, per-request reasoning and sampling
control, a usage summary, and a sync for Pi's provider list.

## Install

| Step | Command |
| --- | --- |
| build only | `cargo build --release` → `target/release/omlx-client` |
| install | `bash bash/install.sh` |
| machine config | `bash bash/init-config.sh` (also run by `install.sh` when no config exists) |

`install.sh` builds with `cargo build --release` when the release binary is not
there yet, copies the binary, appends a sourced block to your shell rc, creates
the config if missing, and installs the `omlx-docs` subagent when a Gentle
install is present. It is idempotent.

| Flag | Effect |
| --- | --- |
| `--dry-run` | print each step, change nothing |
| `--no-build` | skip `cargo build --release` |
| `--uninstall` | remove the binary, the rc block, the subagent and its routing key |
| `--prefix DIR` | install prefix (default `~/.local/bin`) |

## Commands

| Command | What it does |
| --- | --- |
| `omlx-client chat [flags] <prompt...>` | one prompt, streamed by default |
| `omlx-client serve [--port N] [--sessions-log PATH] [--request-log PATH]` | session-aware proxy with degradation detection |
| `omlx-client models [--status] [--json]` | what the server is serving; `--status` adds read-only residency and device status |
| `omlx-client stats [--json] [--usage]` | the server's own counters |
| `omlx-client config [--json] [--show-key]` | which layer supplied each setting |
| `omlx-client setup [--model ID] [--yes] [--dry-run]` | set the default model in the config |
| `omlx-client doctor [--json]` | check config, key, server, model, endpoints, Pi wiring |
| `omlx-client --version` / `--help` | version / usage |

Every subcommand takes `-h`/`--help`. Exit code is `0` on success and `1` on any
error.

### chat

Prompt: words are joined with spaces; with no words it reads stdin; a bare `-`
reads stdin explicitly.

| Flag | Meaning |
| --- | --- |
| `-m`, `--model <ID>` | model to use (default: config, else the first the server serves) |
| `-s`, `--system <TEXT>` | system prompt |
| `--system-file <PATH>` | read the system prompt from a file |
| `--reasoning-effort <S>` | sent as `reasoning_effort` |
| `--thinking-budget <N>` | sent as `thinking_budget` |
| `--no-thinking` | `enable_thinking: false` for this request |
| `--max-tokens <N>`, `--temperature <F>`, `--top-p <F>`, `--top-k <N>`, `--seed <N>` | sampling, passed through to the server |
| `--stop <TEXT>` | stop sequence, repeatable |
| `--no-stream` | wait for the whole answer |
| `--json` | raw upstream JSON (implies `--no-stream`) |
| `--envelope` | one JSON object `{model, text, usage}` (implies `--no-stream`) |
| `--stats` | token usage and speed on stderr |

```bash
omlx-client chat "quick answer, no deliberation" --no-thinking
omlx-client chat --reasoning-effort high --thinking-budget 512 "think this through"
omlx-client chat --max-tokens 200 --temperature 0.2 --top-p 0.9 --seed 7 --stop END "deterministic-ish"
omlx-client chat --stats "count to three"
# omlx-client: 14 prompt + 8 output (0 reasoning) · 7 cached (50%) · 169.2 tok/s · ttft 0.07s
```

`--stats` also asks the server for usage on streamed answers; when the server
reports none, it says so on stderr.

### serve

`serve` is a session-aware proxy in front of the OMLX server. It is not a
replacement for `omlx serve` — the OMLX server keeps serving — and it is not a
plain passthrough either: it exists to watch sessions. Point any
OpenAI-compatible client at `http://127.0.0.1:<port>` (same path prefix as the
upstream base URL) and it forwards every request with this binary's own
credentials; the client's key never reaches the upstream.

```bash
omlx-client serve --port 8080 --sessions-log ~/omlx-sessions.jsonl
curl http://127.0.0.1:8080/healthz   # {"ok":true} — local, upstream not needed
curl http://127.0.0.1:8080/sessions  # every session the proxy has seen
```

| Flag | Meaning |
| --- | --- |
| `--port <N>` | port to listen on (default: 8080, config `serve.port`) |
| `--sessions-log <PATH>` | one JSON line per chat turn (default: config `serve.sessions_log`) |
| `--request-log <PATH>` | one JSON line per chat request (default: config `serve.request_log`) |

CLI flags beat the config; the config beats the defaults. Streaming answers
pass through byte for byte. The proxy's own endpoints are `/healthz` and
`GET /sessions`; everything else forwards.

**Detection semantics.** A session is identified with zero cooperation from
the client: the model plus the messages up to and including the first user
message — a prefix every turn of one conversation re-sends byte for byte. Per
turn the proxy records the server's own usage numbers (prompt / completion /
reasoning / cached tokens, tok/s, ttft). The session's baseline is the median
tok/s of its first `baseline_turns` turns; once it has `degrade_min_turns`
turns, current tok/s under `degrade_ratio` of the baseline flags `degraded`.
`context_pressure` is prompt tokens over the model's `max_model_len` from the
catalog, and `cache_ratio` is cached over prompt tokens. `degraded` is a
verdict to act on, not an error: the proxy keeps forwarding either way.

```json
{
  "serve": {
    "port": 8080,
    "sessions_log": "/Users/you/omlx-sessions.jsonl",
    "request_log": "/Users/you/omlx-requests.jsonl",
    "degrade_ratio": 0.6,
    "baseline_turns": 5,
    "degrade_min_turns": 4,
    "compaction": {
      "enabled": false,
      "keep_recent": 8,
      "max_summary_tokens": 512
    }
  }
}
```

**Compaction (opt-in).** With `compaction.enabled`, a degraded session is
continued compacted and the third party never notices: the proxy asks the same
model for a summary of the older half, caches it per session, and forwards
`[system] + [summary] + [recent tail]` instead of the full history the client
re-sent. Tool-call pairs are never split — the middle stops before the first
message carrying `tool_calls`, `tool_call_id` or role `tool`, so those stay
verbatim with their pairing intact. It triggers on the degraded verdict and
also one turn early when the newest speed is already under the ratio (the
summary is cached, so a session that recovers keeps it). Fail-open: if the
summary request fails, the original history is forwarded untouched and that
session is not retried for the life of the proxy. The honest limit: the summary
comes from the same local model, so its quality is the model's.

To point Pi (or any OpenAI-compatible client) at the proxy, set the base URL
to the proxy port — `OMLX_BASE_URL=http://127.0.0.1:8080/v1` or the config
file's `base_url` — and run the sync; `integrations/pi/README.md` has the
details.

**Per-request usage log.** With `--request-log` (or config `serve.request_log`),
every chat request appends one JSON line with exactly these keys: `ts`
(RFC3339, local), `model`, `session` (the session key from `--sessions-log`),
`stream` (bool), `prompt_tokens`, `completion_tokens`, `reasoning_tokens`,
`cached_tokens`, `generation_tps`, `ttft_ms` (measured first-byte latency,
streaming requests only), `degraded` (bool verdict at record time). Unknown
values are `null`. A failed append never fails the request: the problem is
reported once on stderr and the proxy keeps serving.

Known limitations: session JSONL log write failures are silent (request-log
failures are reported once on stderr), and non-streaming responses over 1 MiB
report no usage (streaming is unaffected).

### models

| Flag | Meaning |
| --- | --- |
| `--status` | read-only residency and device status: `GET /models/status` under the API prefix plus `GET /admin/api/device-info` at the server root |
| `--json` | JSON array; with `--status` one merged object: `device`, `model_count`, `loaded_count`, `final_ceiling`, `current_model_memory`, and `models` (per model, only these keys: `id`, `loaded`, `is_loading`, `pinned`, `estimated_size`, `resident_estimated_size`, `actual_size`) |

The table shows `ID`, `TYPE` (`model_type`), `CONTEXT` (`max_model_len`). Without
`--status`, `models` behaves exactly as before.

`models --status` is tokenmonitor's "Models alive" source: strictly read-only —
load, unload and pin stay `omlx`'s job, there is no second control surface here.
An older server without these endpoints (404) fails with a hint: it needs a
recent OMLX (0.8+) and a key with admin rights.

### stats

Reads `/admin/api/stats`, and `/admin/api/usage` with `--usage`.

| Flag | Meaning |
| --- | --- |
| `--usage` | include the time-windowed usage summary |
| `--range <RANGE>` | `today`, `yesterday`, `7d`, `30d`, `90d`, `month` — implies `--usage` |
| `--model <ID>` | restrict the usage summary to one model — implies `--usage` |
| `--json` | `{"stats": …, "usage": …}` |

Usage details (prompt_tokens, completion_tokens, etc.) ride `--usage` — the client always sends `include_details=true` to the server. The server only supports fixed ranges (today, yesterday, 7d, 30d, 90d, month); arbitrary windows via `--since`/`--until` are not available. Anything outside that range list is rejected before the request. The admin endpoints live at the server root, need OMLX 0.8+ and a key with admin rights.

### config

Prints the resolved config file, base URL and where it came from, whether a key is
present and from where, the default model and the endpoint names. The key itself
is only printed with `--show-key`.

### setup

Writes the `model` key of an existing config file and nothing else: base URL and
key keep coming from wherever they already came from. Requires a reachable server.

| Flag | Meaning |
| --- | --- |
| `--model <ID>` | set this model; must be one the server serves |
| `--yes` | take the first served model, no prompt |
| `--dry-run` | print what would be written, change nothing |

Without a terminal it fails instead of hanging, so pass `--model` or `--yes`.

### doctor

Checks, in order: config resolves, a key is available, the server answers, the
default model is served, each endpoint name answers, Pi's `models.json` matches
what is served. Each line is `ok`, `warn` or `FAIL` plus a `next:`
action; `--json` returns `{"ok": bool, "checks": [{name, status, detail, next}]}`.
Warnings do not fail the run. It never mutates anything.

## For scripts and agents

```bash
printf '%s' "$STACK_TRACE" | omlx-client chat --system-file prompt.md   # prompt from stdin
omlx-client chat --envelope "summarise this" | jq -r .text              # one JSON object out
omlx-client doctor --json | jq -e .ok                                  # gate a session on it
omlx-client setup --model my-model --yes                              # write the default once
```

## Configuration

Three layers, first match wins:

| Layer | Source |
| --- | --- |
| 1 | `OMLX_BASE_URL`, `OMLX_API_KEY` |
| 2 | `OMLX_CONFIG`, else `~/ai_suite/configs/omlx/env.json` |
| 3 | `OMLX_SETTINGS_PATH`, else `~/.omlx/settings.json` |

The machine-local file lives outside every repository. `init-config.sh` writes it
with mode `0600` (`--dry-run`, `--force`; `OMLX_CONFIG_DIR` changes the
directory) and fills `model` only if the server answers.

| Key | Meaning |
| --- | --- |
| `base_url` | what to talk to, path prefix included |
| `api_key_from` | `<path>#<json-pointer>`, or a plain file holding the key |
| `api_key` | literal key — not recommended, it gets copied around |
| `model` | default for `chat` |
| `paths` | endpoint names under the base URL: `models` (default `/models`), `chat` (default `/chat/completions`) |

Nothing about `/v1`, `/models` or `/chat/completions` is compiled in:

```json
{
  "base_url": "http://127.0.0.1:8000/openai/v2",
  "paths": { "models": "/catalog", "chat": "/complete" }
}
```

Plain JSON: read it with `jq`, `yq` or `python3`.

| Variable | Read by | Meaning |
| --- | --- | --- |
| `OMLX_BASE_URL`, `OMLX_API_KEY` | binary | overrides, win over every file |
| `OMLX_CONFIG` | binary | config file to use |
| `OMLX_SETTINGS_PATH` | binary, `init-config.sh`, `sync-models.sh` | OMLX settings file |
| `OMLX_BIN` | `omlx.bash`, `init-config.sh`, `tests/e2e-real.sh` | binary to use |
| `OMLX_CONFIG_DIR` | `init-config.sh` | directory to write the config into |
| `OMLX_INSTALL_PREFIX`, `OMLX_RC_FILE`, `OMLX_GENTLE_DIR` | `install.sh` | prefix, shell rc, Gentle install |
| `OMLX_PI_MODELS_PATH` | `integrations/pi/sync-models.sh` | file to update |

## Shell extension

`source bash/omlx.bash` adds thin wrappers, one per job:

| Function | Delegates to |
| --- | --- |
| `omlx <args…>` | the binary, resolved as `OMLX_BIN`, then this checkout's `target/{release,debug}`, then `PATH` |
| `omlx-models [args…]` | `omlx-client models` |
| `omlx-chat [args…]` | `omlx-client chat` |
| `omlx-health` | `omlx-client models --json`, prints reachable or not |
| `omlx-sync [--dry-run]` | `integrations/pi/sync-models.sh`; exits 127 when the adapter is absent |

## Integrations

| Directory | Client | What it does |
| --- | --- | --- |
| [`integrations/pi/`](integrations/pi/) | Pi / Gentle | regenerates only `providers.omlx` in `~/.gentle-shell/agent/models.json`, and installs an `omlx-docs` subagent that writes documentation on the local model |

The binary itself knows nothing about Pi; any OpenAI-compatible client can talk to
the server directly. See [`integrations/pi/README.md`](integrations/pi/README.md)
for the guarantees of the sync and the limits of thinking levels on OMLX.

## Verification

| Layer | Command | Needs |
| --- | --- | --- |
| unit | `cargo test --release` | nothing (33 tests) |
| integration | `bash tests/run.sh` | the release binary built (`cargo build --release`); `tests/fake_omlx.py` as upstream (49 checks) |
| bash + Pi sync | run by `tests/run.sh` through `bash tests/run-bash.sh` | nothing |
| end-to-end | `bash tests/e2e-real.sh` | a live server; `--check-config` skips the server, `--no-build`, `--no-sync`, `--prompt TEXT` |
| pre-push | `bash tests/publish-check.sh [--quiet]` | nothing; deny terms from `~/ai_suite/configs/publish/deny-terms.txt` or `OMLX_DENY_TERMS` |

`tests/run.sh` isolates `HOME` in a scratch directory outside the repository, so
it never reads your real config.

## Limits

- plain `http://` only: OMLX runs on this machine, and `https://` is rejected with
  an error rather than ignored
- connect timeout 10 s, read timeout 600 s
- `stats` needs the admin endpoints and a key with admin rights; other commands
  work with any key the server accepts
- `chat` prints the answer to stdout; `--stats` and errors go to stderr, so stdout
  stays pipeable
- Rust ≥ 1.74 · bash 3.2 compatible · `python3` for the shell tools

## Acknowledgements

This project grew inside [Gentle Shell](https://github.com/Gentleman-Programming/gentle-shell).
NaN is a community of builders who share GPUs to run open models at a flat rate
instead of paying per token.

| <a href="https://github.com/Gentleman-Programming/gentle-shell"><img src="https://raw.githubusercontent.com/Gentleman-Programming/gentle-shell/main/assets/gentle-logo-only.png" width="110" alt="Gentle Shell"></a> | <a href="https://nan.builders/?ref=built-with-nan"><picture><source media="(prefers-color-scheme: light)" srcset="https://nan.builders/badge/built-with-nan-light.svg"><img width="266" src="https://nan.builders/badge/built-with-nan-dark.svg" alt="Built with NaN"></picture></a> | <a href="https://github.com/Javi3Code/omlx_provider"><img src="assets/badge.svg" width="248" height="28" alt="Built with omlx-client"></a> |
|:---:|:---:|:---:|
| **Gentle Shell** | **NaN** | **j.Ai · omlx-client** |
| the shell this project grew inside | shared GPUs for open models at a flat rate | the client this repository ships |

🌹 a wink to both.

In honor of **nan** and **helmcito**.

## License

MIT — see [LICENSE](LICENSE). The Jey Code and j.Ai names and logos are brand
assets and are not covered by the MIT grant.
