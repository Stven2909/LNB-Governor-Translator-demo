# Agente de Consulta de Boleto — E3.2

**Estado:** Implementado y desplegable en Cloud Run (Paso 1 sobre semilla)  
**Fecha:** 24 octubre 2026 — contrato HTTP actualizado el 17 noviembre 2026  
**Responsable:** Steven Rivera

---

## 1. Visión del Agente

El agente de consulta de boleto es un servicio autónomo que recibe solicitudes de consulta de boleto, extrae los parámetros, llama a la herramienta de consulta y devuelve el resultado. El modelo **NUNCA** inventa premio/monto.

---

## 2. Archivos creados

### Contratos
- `TicketKey.java` - Clave tipada del boleto
- `TicketQueryRequest.java` - Wrapper de entrada
- `TicketQueryResult.java` - Resultado de la consulta
- `TicketLookupStatus.java` - Estado de negocio: FOUND | NOT_FOUND | NOT_AWARDED (los errores viajan por HTTP status + `code`)
- `TicketProvenance.java` - REAL | SYNTHETIC
- `PrizeInfo.java` - Información del premio

### Agente
- `TicketAgent.java` - Lógica principal con function calling
- `TicketAgentController.java` - Endpoint REST POST /api/v1/agent/ticket-query
- `TicketAgentException.java` - Manejo de errores
- `TicketQueryTool.java` - Interfaz de la herramienta

### Herramientas
- `FixtureTicketQueryTool.java` - Mock para pruebas (modo FIXTURE)
- `HttpTicketQueryTool.java` - Cliente real HTTP (modo HTTP)
- `TicketAgentProperties.java` - Configuración

### Recursos
- `/prompts/ticket-agent-v0.1.txt` - Prompt del modelo
- `/fixtures/tickets/found.json` - Fixture: boleto premiado
- `/fixtures/tickets/not-found.json` - Fixture: boleto no encontrado
- `/fixtures/tickets/not-awarded.json` - Fixture: boleto no premiado
- `/fixtures/tickets/timeout.json` - Fixture: timeout
- `scripts/ticket-query.ps1` - Runner de pruebas

---

## 3. Endpoint

Fuente de verdad: `TicketAgentController`, `TicketAgentAdvice` y
`TicketAgentControllerTest`. Este bloque reemplaza el contrato v0.1 del 24/10,
que no coincidía con el código.

```
POST /api/v1/agent/ticket-query
Content-Type: application/json
Cabeceras: X-Correlation-Id (preferida) y X-Request-Id (alias)
```

Si llegan las dos con valores distintos gana `X-Correlation-Id`. El agente no
regenera el id: lo propaga al WS y lo devuelve en ambas cabeceras, también en las
respuestas de error. Sin cabeceras genera uno y lo ecoa.

**Petición:**

```json
{"ticket":{"lotteryCode":"LNB","drawNumber":"2026-10-15","ticketNumber":"0012345678"}}
```

| Campo | Obligatorio | Límite |
|---|---|---|
| `ticket.lotteryCode` | sí | 10 caracteres, no vacío |
| `ticket.drawNumber` | sí | 20 caracteres, no vacío |
| `ticket.ticketNumber` | sí | 32 caracteres, no vacío |
| `ticket.series` | no | — |
| `ticket.checkDigit` | no | — |

`series` y `checkDigit` se devuelven tal como llegan. Si no se envían, la
respuesta los emite en `null`.

**Respuesta 200 — FOUND** (JSON real de la corrida E2E del 12/11 sobre semilla):

```json
{"traceId":"corr-e2e-0012345678","ticket":{"lotteryCode":"LNB","drawNumber":"2026-10-15","ticketNumber":"0012345678","series":null,"checkDigit":null},"result":"FOUND","prize":{"amount":"50.00","currency":"USD","category":"CASH"},"collectionStatus":"PENDING","provenance":"SYNTHETIC","source":"SEED","message":"Boleto encontrado y premiado"}
```

**Respuesta 200 — NOT_AWARDED** (sin `prize` ni `collectionStatus`):

```json
{"traceId":"corr-e2e-0011111111","ticket":{"lotteryCode":"LNB","drawNumber":"2026-10-15","ticketNumber":"0011111111","series":null,"checkDigit":null},"result":"NOT_AWARDED","provenance":"SYNTHETIC","source":"SEED","message":"Boleto no premiado"}
```

**Respuesta 200 — NOT_FOUND** (sin `prize`):

```json
{"traceId":"corr-e2e-9999999999","ticket":{"lotteryCode":"LNB","drawNumber":"2026-10-15","ticketNumber":"9999999999","series":null,"checkDigit":null},"result":"NOT_FOUND","provenance":"SYNTHETIC","source":"SEED","message":"Boleto no encontrado"}
```

`result` toma solo tres valores: `FOUND | NOT_AWARDED | NOT_FOUND`. `prize`
existe únicamente cuando `result = FOUND`. `NOT_FOUND` es un 200 de negocio, no
un 404.

**Procedencia:** `provenance` es `SYNTHETIC | REAL`; `source` es `SEED | SYBASE`.
El agente falla cerrado si no coinciden: `REAL` exige `source=SYBASE`, `SYBASE`
exige `REAL` y `SEED` exige `SYNTHETIC`. Si el WS no declara `source`, el campo se
omite: **su ausencia no significa `REAL`**.

**Errores:** cuerpo `{"traceId","code","message"}`; el 400 agrega `errors[]` con
los campos inválidos.

| HTTP | `code` | Causa |
|---|---|---|
| 400 | `INVALID_INPUT` | campo faltante, vacío o demasiado largo |
| 502 | `WS_ERROR` | WS caído, error no clasificado o credencial rechazada (401/403 del WS) |
| 502 | `INVALID_RESPONSE` | respuesta del WS inconsistente (sin `ticketNumber`, `prize` en NOT_AWARDED, procedencia incoherente) |
| 502 | `DATA_INTEGRITY_ERROR` | el WS reportó 502 `DATA_INTEGRITY_ERROR` |
| 503 | `DATABASE_UNAVAILABLE` | el WS reportó 503 `DATABASE_UNAVAILABLE` |
| 503 | `WS_ERROR` | 503 del WS sin causa declarada |
| 504 | `WS_TIMEOUT` | el agente cortó a los 15 s (`APP_TICKET_AGENT_TIMEOUT`), o el WS reportó 504 `WS_TIMEOUT` porque agotó su propio timeout contra su upstream (hoy Apps Script, mañana Sybase). El `message` indica cuál de los dos saltos |

Un 500 no forma parte del contrato: si aparece es un error no clasificado y no
debe interpretarse como dato.

**Boletos de la semilla** (Paso 1: `SPRING_PROFILES_ACTIVE=carlos`,
`APP_SYBASE_TICKET_ENABLED=false`, `APP_SYBASE_TICKET_SEED_ENABLED=true`):

| lottery / draw / ticket | Respuesta |
|---|---|
| LNB / 2026-10-15 / 0012345678 | 200 `FOUND`, 50.00 USD CASH, PENDING, SYNTHETIC/SEED |
| LNB / 2026-10-15 / 0011111111 | 200 `NOT_AWARDED`, sin `prize` |
| LNB / 2026-10-15 / 9999999999 | 200 `NOT_FOUND`, sin `prize` |

Esos valores salen de la semilla y no de Sybase: `provenance=SYNTHETIC` y
`source=SEED` lo declaran en cada respuesta. Con `provenance=REAL` el validador de
arranque exige `APP_TICKET_AGENT_SOURCE=SYBASE`.

---

## 4. Matriz de pruebas

| Caso | Esperado | Cobertura |
|------|----------|-----------|
| encontrado | 200 `FOUND`, `prize`, `collectionStatus` | `TicketAgentControllerTest.encontrado_devuelve_200_y_premio` |
| origen semilla | 200 y `source=SEED` | `source_seed_se_expone_en_la_respuesta` |
| no premiado | 200 `NOT_AWARDED`, sin `prize` | `no_premiado_devuelve_200_sin_premio` |
| no encontrado | 200 `NOT_FOUND`, sin `prize` | `no_encontrado_devuelve_200_sin_premio` |
| entrada inválida | 400 `INVALID_INPUT` + `errors[]` | `entrada_invalida_devuelve_400` |
| timeout del WS | 504 `WS_TIMEOUT` | `timeout_del_ws_devuelve_504`, `TicketAgentTest.caso7` |
| timeout del WS contra su upstream | 504 `WS_TIMEOUT` (mismo `code`, `message` distinto) | `error_504_con_code_ws_timeout_se_preserva_como_timeout_del_ws` |
| 504 sin `code` del contrato | 502 `WS_ERROR` | `error_504_sin_code_no_se_disfraza_de_timeout_de_negocio`, `error_504_con_otro_code_se_reporta_como_ws_error` |
| respuesta inconsistente | 502 `INVALID_RESPONSE` | `respuesta_inconsistente_devuelve_502`, `caso8` |
| BD no disponible | 503 `DATABASE_UNAVAILABLE` | `database_unavailable_del_ws_devuelve_503_y_conserva_el_codigo` |
| WS 503 sin causa | 503 `WS_ERROR` | `ws_unavailable_sin_causa_declarada_devuelve_503...` |
| inconsistencia de datos | 502 `DATA_INTEGRITY_ERROR` | `data_integrity_del_ws_devuelve_502_con_su_propio_codigo` |
| sin function call | 502 `INVALID_RESPONSE` | `TicketAgentTest.caso5_modelo_sin_function_call_falla` |
| argumentos alterados | 502 `INVALID_RESPONSE` | `TicketAgentTest.caso6_modelo_altera_argumentos_falla` |
| procedencia incoherente | 502 `INVALID_RESPONSE` | `provenance_real_sin_source_falla_cerrado` y 3 más |
| correlación en error | mismo id en body y ambas cabeceras | `correlacion_se_conserva_en_*` (400, 504, 502) |
| dos cabeceras distintas | gana `X-Correlation-Id` | `x_correlation_id_gana_sobre_x_request_id` |
| sin cabeceras | id generado, igual en body y cabeceras | `sin_cabeceras_se_genera_la_misma_correlacion...` |

---

## 5. Configuración

```properties
# Modo del agente
app.ticket-agent.mode=${APP_TICKET_AGENT_MODE:FIXTURE}                # FIXTURE | HTTP
app.ticket-agent.model-client=${APP_TICKET_AGENT_MODEL_CLIENT:FAKE}   # FAKE | VERTEX

# WS de tickets (solo en modo HTTP)
app.ticket-agent.base-url=${APP_TICKET_AGENT_BASE_URL:}
app.ticket-agent.lookup-path=${APP_TICKET_AGENT_LOOKUP_PATH:/api/v1/tickets/lookup}
app.ticket-agent.timeout=${APP_TICKET_AGENT_TIMEOUT:5s}               # Cloud Run usa 15s
app.ticket-agent.provenance=${APP_TICKET_AGENT_PROVENANCE:SYNTHETIC}

# Origen declarado por el WS. Obligatorio con provenance=REAL: el validador de
# arranque rechaza el servicio si REAL no viene acompanado de SYBASE.
app.ticket-agent.source=${APP_TICKET_AGENT_SOURCE:}

# ID token hacia un WS privado de Cloud Run. Audiencia vacia = usar base-url.
# auth-token solo sirve para pruebas manuales; en Cloud Run se usa el metadata server.
app.ticket-agent.auth-enabled=${APP_TICKET_AGENT_AUTH_ENABLED:false}
app.ticket-agent.auth-audience=${APP_TICKET_AGENT_AUTH_AUDIENCE:}
app.ticket-agent.auth-token=${APP_TICKET_AGENT_AUTH_TOKEN:}
```

---

## 6. Próximos pasos

1. ✅ D1: Contrato + fixtures + tool + tests (27/10) - COMPLETADO
2. ✅ D2: Agente con tool-calling + suite verde - COMPLETADO
3. 🟡 D3: Llamada real al WS de Carlos + modelo verificado - verificado en local (modo HTTP); pendiente contra el WS desplegado

---

## 7. Bloqueo actual

- **Modelo Vertex:** `gemini-2.5-flash` venció 20/10. Model Garden confirma `gemini-3.8-flash` como Flash vigente; seleccionado vía `APP_TICKET_AGENT_MODEL`. Verificado el 25/10/2026: `us-central1` responde `404 NOT_FOUND`, mientras `locations/global` responde `200` con `modelVersion: gemini-3.8-flash`; por eso `APP_TICKET_AGENT_REGION=global`. Function calling y flujo end-to-end verificados: `POST /api/v1/agent/ticket-query` devolvió `FOUND` con `prize.amount=150.00` y `provenance=SYNTHETIC` (valor del fixture de esa fecha; la semilla actual del Caso 1 devuelve `50.00`). Evidencia en `docs/evidencia/2026-10-25/`. Pendiente: WS real de Carlos (modo `HTTP`).
- **WS de Carlos:** No publicado. Avanzamos con contrato v0.1 y fixtures SINTÉTICOS