# Proxy `omlx-client serve` — decisión archivada

El proxy se eliminó en el commit `5726d38`. Ya no existe el subcomando `serve`:
el cliente no abre ningún puerto propio.

## Para qué era

Detectar una sesión que se degrada (contexto largo, tok/s cayendo) y continuarla
compactada sin que el tercero se entere, reescribiendo el historial reenviado.

## Por qué se quitó

El CLI de OMLX ya levanta el server y su API expone todo bajo `/v1`, así
que un puerto extra eran tres puertos para una sola cosa (server 8000,
configurado 8082, compilado 8080) y Pi acabó apuntando a un puerto muerto.

## Contrato actual

El cliente resuelve el host y puerto del server (`OMLX_BASE_URL`, luego
`~/ai_suite/configs/omlx/env.json`, luego `~/.omlx/settings.json`) y usa el path
`/v1` del server. Un solo puerto: el del server OMLX.

## Racional completo

Log del proyecto: `scripts/omlx_provider/odd/tasks/omlx-provider.md`, L13-L15.
