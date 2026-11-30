# omlx-client serve — estado y cosas a tener en cuenta

Fecha: 2026-11-30 · Branch: `feat/rate-limited-proxy` · Último commit: `bd97d4e` (pusheado)

## Qué es esto

`omlx-client serve` es un proxy loopback que se pone entre el tercero (Pi u otro
cliente OpenAI-compatible) y el server OMLX. Nació para responder a una pregunta
concreta: cuando una sesión con un modelo se degrada (contexto largo, muchas
idas y vueltas, tok/s cayendo), ¿podemos detectarlo y continuar la sesión
compactada sin que el tercero se entere? Sí, y está implementado.

## Cómo se usa

```bash
# proxy en 8080, log de sesiones por turno
omlx-client serve --port 8080 --sessions-log ~/omlx-sessions.jsonl

curl http://127.0.0.1:8080/healthz    # local, no toca el upstream
curl http://127.0.0.1:8080/sessions   # snapshot de todas las sesiones
```

Para que Pi use el proxy, el `base_url` apunta al puerto del proxy (mismo
prefijo que el upstream):

```bash
export OMLX_BASE_URL=http://127.0.0.1:8080/v1
bash integrations/pi/sync-models.sh
```

### Config (`~/ai_suite/configs/omlx/env.json`)

```json
{
  "serve": {
    "port": 8080,
    "sessions_log": "/Users/javitxy/omlx-sessions.jsonl",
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

Precedencia: config file < `OMLX_SERVE_JSON` < flags de CLI.

## Cómo detecta

- **Identidad de sesión**: modelo + mensajes hasta el primer mensaje de usuario
  inclusive (FNV-1a). El tercero no coopera en nada. Es estable porque
  `serde_json` está sin la feature `preserve_order`, así que su `Map` es un
  `BTreeMap` y serializa las claves ordenadas siempre.
- **Métricas por turno**: las del propio server — prompt/completion/reasoning/
  cached tokens, tok/s, ttft.
- **Baseline**: mediana de los primeros `baseline_turns` turnos.
- **`degraded`**: tok/s actual < `degrade_ratio` × baseline, con al menos
  `degrade_min_turns` turnos.
- **`context_pressure`**: prompt tokens / `max_model_len` del catálogo.

## Cómo compacta (opt-in, `compaction.enabled`)

Cuando la sesión degrada, reescribe el historial que el cliente re-envía:
`[system] + [resumen] + [tail reciente]`. El resumen lo pide al mismo modelo
(non-streaming), se cachea por sesión, y los pares de `tool_calls` **nunca** se
parten: el corte se mueve antes del primer mensaje con `tool_calls`,
`tool_call_id` o rol `tool`.

Fail-open: si el resumen falla, forwardea el historial original sin reintentar.
`is_degrading()` hace que compacte en el mismo turno que reporta la caída.

## Verificación (estado actual, todo verde)

| Nivel | Comando | Resultado |
| --- | --- | --- |
| unit | `cargo test --release` | 63/63 |
| integración | `bash tests/run.sh` | 69/69 |
| e2e real | `bash tests/e2e-real.sh` | 13/13 contra OMLX 0.8.4 vivo |
| higiene | `bash tests/publish-check.sh --quiet` | limpio |

## Lo que hay que tener en cuenta

### 1. El repo se reestructuró en este branch

`main` tiene la estructura vieja (código en la raíz). Este branch movió todo a
`scripts/omlx_provider/`. Por eso el diff contra `main` son 33 archivos y ~14.6k
líneas: **arrastra la reorganización, no solo el feature**. Para un PR legible
conviene mergear primero la reorganización y después el feature, o revisar
commit por commit.

### 2. Hay otro actor trabajando en este repo

El rate limiter (`jai-inference-rate-limiter-adapter`) lo hizo otra sesión en
paralelo. Reescribió la historia dos veces y dejó commits huérfanos. Se resolvió
con restauración cooperativa y fusión manual, pero **antes de commitear acá hay
que mirar si el árbol se movió**.

### 3. Los workers con modelo local mueren por rate limit

Tres `gentle-ai-worker` fallaron con `rate_limit` (y uno se colgó 4 minutos).
T4 y T5 terminaron inline. Lección: con modelos locales, las unidades grandes de
trabajo chocan contra el límite; conviene hacerlas inline o en pasos chicos con
build verde entre ediciones.

### 4. El e2e real paga solo

Un bug que el fake nunca podía encontrar: las respuestas **no-streaming** anidan
el `usage` bajo `/usage`, y el parser esperaba el objeto plano. Resultado:
ningún turno no-streaming registraba métricas. Corregido en `bd97d4e`. El fake
con forma OpenAI estándar no lo habría detectado jamás.

### 5. Una review nativa quedó sin cerrar (a propósito)

Lineage `review-fdaeda70eac1b25b` (branch completo) está **aprobada y quemada**.

El lineage de T4 — commit `dddee8d`, umbrales + `Thresholds` + doctor + docs,
7 archivos, 418 líneas — quedó como `review-b5d72d7ca6907724` en estado
`escalated`. Las tres lentes corrieron completas; el coordinador se plantó
porque la causa del finding **R2-001** es `unknown_causality`: no pudo
determinar si lo causó el cambio o ya existía en el base, y sin eso no puede
clasificarlo como bloqueante ni como follow-up.

R2-001 era una observación de legibilidad: el closure de `upstream.read_body`
agrupa forwarding de chunks, decodificación SSE y buffer de fallback en un solo
bloque anidado.

**Decisión: dejarlo documentado, no recuperado.** El provider sí ofrece hoy una
ruta `review.recover` con `disposition=escalated`, pero es una operación
destructiva y se eligió no ejecutarla. No bloquea nada: el branch completo
(review-fdaeda70eac1b25b) ya cubrió los mismos archivos y se aprobó, con un
refuter que desestimó tres hallazgos graves. Es un cabo de **contabilidad de
autoridad**, no de calidad del código.

### 6. Hallazgos de review anotados (no bloqueantes)

- **R4-004 (el más interesante)**: el request de resumen **agrega carga a un
  server que ya está degradado**, y podría empeorar la ratio de todas las
  sesiones activas. Una guarda de "no resumir si el server está saturado" o un
  backoff lo resolvería.
- **R4-003**: lectura de headers crece un `Vec` sin cota en `http.rs`.
- **R4-002**: errores de escritura del JSONL se ignoran en silencio.
- **R3-002**: el resumen va con el historial completo, sin guarda de longitud.
- **Truncación 1 MiB**: respuestas no-streaming de más de 1 MiB no reportan
  usage (está documentado en el README como limitación conocida).

### 7. La spec vive fuera del repo

`odd/tasks/proxy-auto-compact.md` está en `.gitignore`. La copia durable es la
memoria de Engram, observación **#22** (`odd/proxy-auto-compact/tasks`), con el
documento completo, el plan de tasks y el log de decisiones.

## Si retomás el trabajo

1. Leer la obs #22 de Engram y `odd/tasks/proxy-auto-compact.md` (si sigue en
   disco) para reconciliar antes de tocar nada.
2. `git status` primero: puede haber movimiento del otro actor.
3. Correr los tres niveles de verificación antes de creer que algo funciona —
   sobre todo el e2e real, que es el único que ve el server de verdad.
4. Fase 3 pendiente, si se quiere: compactación automática (sin opt-in) y
   métricas de efectividad (cuánto bajó el prompt tras compactar).
