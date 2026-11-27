# omlx_provider — consumir los modelos locales con un bin ligero + extensión bash

Proyecto nuevo en `~/workspaces/ai_suite/local_llm/scripts/omlx_provider`.
Objetivo: un único binario Rust sin runtime externo que hable con OMLX (`127.0.0.1:8000/v1`), más una capa bash que lo expone como comandos y sincroniza el provider de Pi.

## Specs

- **S1** — La extensión se hace en bash: «extension en bash es suficiente no?». No se crea extensión TypeScript de Pi.
- **S2** — Todo nace en `~/workspaces/ai_suite/local_llm/scripts/omlx_provider`: «primero vamos a crear dir en workspace que sera donde nazca todo ~/workspaces/ai_suite/local_llm/scripts/omlx_provider».
- **S3** — Un solo binario con subcomandos: «Ambas, un binario con subcomandos» (models + chat + serve).
- **S4** — Consumir los modelos locales: «necesitamos extesnsion para consumir los modelos locales».
- **S5** — Binario ligero: «un pequeño bin ligero». Sin runtime externo, sin dependencias más allá de `serde_json`, arranque instantáneo.
- **S6** — El e2e real vive en el repo: «quiero e2e real, se ha lanzado? lo quiero en repo».
- **S7** — El repo lee lo específico de esta máquina desde config externa que no se pushea: «que el repo tenga cosas para leer todo lo que sea de esta maquina a traves config settings que no se pusheen o vivan en git».
- **S8** — Esa config vive fuera de los proyectos git, con un directorio por conjunto de settings: «idealmente en un ~/ai_suite o como llamaramos y dir configs / y ahi ir creando dirs de diferentes settings que vivan fuera de nuestros proyectos git».
- **S9** — La config se lee con herramientas estándar: «podemos leerlos con jq o yq etc», es decir JSON plano legible por `jq`, `yq` o `python3`.

## Tasks

| ID | Qué | Specs | Commit |
| --- | --- | --- | --- |
| T1 | Scaffold del repo, `Cargo.toml` (sólo `serde_json`), resolución de config (`OMLX_BASE_URL`/`OMLX_API_KEY`/`OMLX_SETTINGS_PATH` → `~/.omlx/settings.json`) y harness de test con server falso en Python | S2, S5 | c7fdaa6 |
| T2 | Subcomando `models`: discovery de `/v1/models`, salida tabla y `--json` | S3, S4 | c7fdaa6 |
| T3 | Subcomando `chat`: prompt a `/v1/chat/completions`, streaming SSE incremental a stdout, `--no-stream`, `--model`, `--system` | S3, S4 | c7fdaa6 |
| T4 | Subcomando `serve`: proxy OpenAI-compatible con inyección de auth, dechunking de upstream, passthrough SSE y `/healthz` | S3 | c7fdaa6 |
| T5 | Extensión bash: `bash/omlx.bash` (funciones) y `bash/sync-models.sh` (idempotente, backup, atómico, `--dry-run`) contra `~/.gentle-shell/agent/models.json` | S1 | 43349c8 |
| T6 | Tests unitarios (dechunk, SSE, config, tabla) + integración bash contra server falso, README y verificación final | S1-S5 | c7fdaa6 / 43349c8 / 4d5e7c4 / c2117f1 |
| T7 | Capa de config externa: `omlx config`, precedencia entorno > archivo de config > `~/.omlx/settings.json`, `api_key_from` por puntero JSON, modelo y puerto por defecto desde el archivo | S7, S9 | pendiente |
| T8 | `scripts/init-config.sh`: crea `~/ai_suite/configs/omlx/env.json` (0600, idempotente, `--dry-run`) y documenta la convención `~/ai_suite/configs/<componente>/` | S7, S8 | pendiente |
| T9 | `tests/e2e-real.sh` en el repo, sin datos de la máquina hardcodeados, con `--check-config` que corre sin server | S6 | pendiente |

Diseño fijado: cliente HTTP sobre `std::net::TcpStream` (upstream y proxy son loopback, no hace falta TLS); respuestas de streaming del proxy delimitadas por cierre de conexión; config nunca hardcodeada, siempre leída de `~/.omlx/settings.json` o del entorno.

## Log

- **L1** — «necesitamos extesnsion para consumir los modelos locales, un pequeño bin ligero»
- **L2** — «extension en bash es suficiente no?, primero vamos a crear dir en workspace que sera donde nazca todo ~/workspaces/ai_suite/local_llm/scripts/omlx_provider»
- **L3** — «Ambas, un binario con subcomandos»
- **L4** — «el dir que dije en primera pregunta» (ubicación = el path de L2)
- **L5** — Evidencia de entorno: OMLX sirve en `127.0.0.1:8000/v1` (OpenAI-compatible), `api_key` en `~/.omlx/settings.json`; Pi ya declara el provider `omlx` a mano en `~/.gentle-shell/agent/models.json`; jq/curl/python3/git presentes; bash 3.2; cargo 1.100 con red a crates.io.
- **L6** — Stack decidido por el orquestador (decisión técnica, no requerimiento): Rust con `serde_json` como única dependencia, HTTP/1.1 sobre `TcpStream` (loopback, sin TLS), binario de 404 KB.
- **L7** — Verificación observada: `cargo test --release` 23/23; `tests/run.sh` 16/16 + suite bash 10/10; contra el OMLX real, `models` lista `Qwen3.6-35B-A3B-oQ4e-mtp` (vlm, 262144), `/healthz` responde `{"models":1,"status":"ok"}`, streaming directo y vía proxy entregan deltas SSE válidos. OMLX emite `reasoning_content` además de `content`: `chat` imprime sólo `content`, `serve` pasa todo tal cual.
- **L8** — Dos defectos que la suite no veía, encontrados al correr el sync contra el `models.json` real (no contra el fixture): el trap de EXIT leía una variable `local`, así que bajo `set -u` moría con «unbound variable» después de `main` y filtraba el archivo temporal imprimiendo ruido en stderr con exit 0; y el merge reconstruía los bloques, descartando campos desconocidos (por ejemplo un `timeoutMs`) y reordenando claves. Corregido en `e67361e` con tests que ahora afirman stderr vacío, cero temporales sobrantes y supervivencia de campos desconocidos. Contra el config real el único delta restante es el newline final ausente del archivo del usuario.
- **L9** — Verificación independiente (`gentle-ai-verify`, read-only, sobre el commit que hoy es `8357234`, antes `e67361e`): S1-S5 **satisfied** con evidencia observada — 23/23 unitarios, 19/19 CLI, 21/21 bash; 501.650 lecturas concurrentes durante 24 reprogramaciones sin una sola lectura parcial; SIGTERM y SIGKILL a mitad de corrida dejan el hash del target intacto; el upstream nunca ve otra cosa que `Bearer <configurada>` y `CLIENT-SECRET` no aparece en ninguna respuesta ni log; ruta negativa con puerto cerrado → mensaje claro y exit 1; tests corren con `HOME` vacío, sin tocar el OMLX real. Encontró 1 blocker (`.pyc` commiteado por un `py_compile` suelto) y advisories reales (discovery vacío vaciaba la lista, symlink reemplazado, modo 0600, backups colisionando por segundo, traceback en fallo de backup, SIGTERM dejando temporal, comentarios que decían «byte for byte»), todos corregidos en el commit que hoy es `c2117f1`, antes `d483aa5` con tests que ahora los cubren.
- **L10** — «por cierto  que el dir del provider llm local lleve git» — el repositorio sube de `scripts/omlx_provider/` a la raíz `~/workspaces/ai_suite/local_llm`, que es el árbol que debe estar versionado. La historia se reconstruyó con prefijo `scripts/omlx_provider/` en un repo aislado (el original intacto hasta el swap), verificando blob por blob que los 19 archivos y sus modos quedaran idénticos. El `.git` original quedó apartado en `/tmp/omlx-original-git-20261127201923`. Los SHA cambian: 206f24b→c7fdaa6, 063504c→43349c8, 7117605→4d5e7c4, 26e8fca→7cb1b95, e67361e→8357234, d483aa5→c2117f1, d5b1374→abc5fbb.
- **L11** — «quiero e2e real, se ha lanzado? lo quiero en repo, pero obviamente que el repo tenga cosas para leer todo lo que sea de esta maquina a traves config settings que no se pusheen o vivan en git, idealmente en un ~/ai_suite o como llamaramos y dir configs / y ahi ir creando dirs de diferentes settings que vivan fuera de nuestros proyectos git, podemos leerlos con jq o yq etc»
