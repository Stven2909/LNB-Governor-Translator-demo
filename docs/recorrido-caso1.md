# Recorrido completo del Caso 1 — consulta de boleto

Una sola corrida reproducible que muestra el tramo completo de nuestro frente:
**agente → worker/WS → fuente**, y de vuelta con el dato. Hoy la fuente es el
Apps Script de JD; cuando LNB autorice, la misma corrida se ejecuta contra Sybase
sin cambiar el contrato ni el script.

## Alcance

| Dentro del recorrido | Fuera del recorrido |
|---|---|
| Agente (`caso1-agente`) | Consumidor `pagaduria-api-g13` (equipo de Alex) |
| Worker/WS (`caso1-ws`) | Gateway `pagaduria-dev-gw` (ruta del agente pendiente de publicar) |
| Fuente: Apps Script (hoy) / Sybase (Paso 2) | Autorización de LNB y conectividad (Kimi + LNB) |

El recorrido **arranca en la consulta del boleto**, no en el evento de pago.

## Diagrama

```mermaid
flowchart LR
    C["Consumidor<br/>pagaduria-api-g13<br/>(fuera de alcance)"] -.->|"ID token aud=agente"| A

    A["[1] AGENTE<br/>caso1-agente<br/>POST /api/v1/agent/ticket-query"]
    W["[2] WORKER / WS<br/>caso1-ws<br/>POST /api/v1/tickets/lookup"]
    S["[3] FUENTE<br/>Apps Script (hoy)<br/>Sybase (Paso 2)"]

    C -.-> A --> W --> S
    S -->|"ResultSet / JSON"| W -->|"contrato ticket"| A -->|"respuesta"| C

    A -.- A1["Vertex: function call<br/>valida args sin cambios"]
    W -.- W1["normaliza LOTÍN -> LOTIN<br/>timeout 3s connect / 8s read"]
```

## Los tres saltos

| Salto | Endpoint | Qué se observa | Qué prueba |
|---|---|---|---|
| 1. Agente | `POST /api/v1/agent/ticket-query` | `traceId`, `result`, `prize`, `collectionStatus`, `provenance`, `source` | El modelo no alteró la clave y el agente no inventa premio ni monto |
| 2. Worker/WS | `POST /api/v1/tickets/lookup` | Mismo `X-Correlation-Id`, `found`, `awarded`, monto, moneda, cobro, `source` | La correlación no se pierde y el contrato se respeta |
| 3. Fuente | Apps Script (hoy) / Sybase (Paso 2) | La fila de origen | El dato existe en la fuente y `REAL` solo puede salir de Sybase |

## Dataset de la corrida (seed)

Draw `QA26-1102`, fuente Apps Script.

| Correlación | Lotería | Boleto | Resultado esperado | Monto | Cobro |
|---|---|---|---|---|---|
| `corr-be-rec-001` | LOTRA | 9911022000001 | FOUND | 100.00 | UNPAID |
| `corr-be-rec-002` | LOTIN | 9911022000002 | FOUND | 50.00 | UNPAID |
| `corr-be-rec-003` | LOTRA | 9911022000003 | FOUND | 120.00 | PAID |
| `corr-be-rec-004` | LOTIN | 9911022000004 | NOT_AWARDED | — | — |
| `corr-be-rec-005` | LOTRA | 9911022000005 | NOT_FOUND | — | — |
| `corr-be-rec-006` | LNB | 0012345678 | NOT_FOUND | — | — |
| `corr-be-rec-007` | LOTÍN | 9911022000002 | FOUND | 50.00 | UNPAID |

El caso 006 es el negativo que prueba que la semilla LNB ya no responde: si
devolviera `FOUND 50.00`, la fuente activa no sería Apps Script. El caso 007
prueba la normalización del acento antes de llamar al upstream.

## Contrato que se valida

**Resultados:** `FOUND`, `NOT_AWARDED`, `NOT_FOUND`.

**Procedencia:** `provenance=SYNTHETIC` + `source=SEED` con Apps Script;
`provenance=REAL` + `source=SYBASE` solo desde un `ResultSet` de Sybase. El
agente rechaza combinaciones inconsistentes.

**Forma:** en `NOT_AWARDED` y `NOT_FOUND` no deben existir las claves `prize` ni
`collectionStatus` (se omiten, no se envían como `null`).

**Errores:**

| Salto | HTTP | `code` | Cuándo |
|---|---|---|---|
| WS | 400 | `INVALID_INPUT` | Faltan campos obligatorios |
| WS | 502 | `WS_ERROR` | Fallo al consultar la fuente |
| WS | 502 | `DATA_INTEGRITY_ERROR` | Respuesta inconsistente de la fuente |
| WS | 503 | `DATABASE_UNAVAILABLE` | Pool Sybase caído |
| WS | 504 | `WS_TIMEOUT` | Timeout del WS contra su upstream |
| Agente | 400 | `INVALID_INPUT` | Validación de entrada |
| Agente | 502 | `WS_ERROR` / `INVALID_RESPONSE` / `DATA_INTEGRITY_ERROR` | Error del WS o respuesta inválida |
| Agente | 503 | `DATABASE_UNAVAILABLE` / `WS_ERROR` | Base o WS no disponible |
| Agente | 504 | `WS_TIMEOUT` | Timeout en cualquiera de los dos saltos; el `message` indica cuál |

Un 404 del WS sin payload de negocio **no** se traduce a `NOT_FOUND`: se reporta
como error de integración. Un 503 tampoco: nunca se convierte una caída de red
en un falso "boleto no encontrado".

**Timeouts:** agente→WS 15 s (connect y read); WS→fuente 3 s connect / 8 s read.

## Criterios de aceptación

1. Un solo `traceId` por caso, ecoado por el agente y por el WS.
2. El WS directo y el agente devuelven el mismo resultado para el mismo boleto.
3. El agente no devuelve un `result` distinto al que se deduce del WS.
4. Los montos y estados coinciden con el dataset.
5. `NOT_FOUND`/`NOT_AWARDED` sin `prize` ni `collectionStatus` en el JSON crudo.
6. `provenance` y `source` coinciden con la fuente declarada.
7. Con `-WsLogPath`, cada correlación aparece dos veces en el log del WS
   (llamada directa del runner + llamada del agente).

## Cómo se ejecuta

Requisitos: los proxies de Cloud Run levantados en `18081` (WS) y `18082`
(agente).

```powershell
cd .\worker-poc
.\scripts\verify-recorrido-caso1.ps1 -WsUrl http://localhost:18081 `
  -AgentUrl http://localhost:18082
```

Los correlativos por defecto son `corr-be-rec-001..007`. Para aislar una corrida
de las anteriores (en el log del WS y en el `SELECT` de Daniel) se cambia el
prefijo, sin tocar el dataset:

```powershell
.\scripts\verify-recorrido-caso1.ps1 -WsUrl http://localhost:18081 `
  -AgentUrl http://localhost:18082 -CorrPrefix corr-be-fin
```

Con validación del log del WS:

```powershell
gcloud logging read 'resource.labels.service_name="caso1-ws"' `
  --project=proy-comercial-dev-lnb --limit=600 --freshness=10m `
  --format="value(textPayload)" | Out-File -Encoding utf8 .\ws.log

.\scripts\verify-recorrido-caso1.ps1 -WsUrl http://localhost:18081 `
  -AgentUrl http://localhost:18082 -WsLogPath .\ws.log
```

El log se captura **después** de la corrida y **esperando ~60 s**: Cloud Logging
tarda en ingerir las líneas y una captura inmediata puede traer solo una de las
dos apariciones por correlación. Antes de validar conviene contar:

```powershell
foreach ($i in 1..7) {
  $c = "corr-be-fin-{0:D3}" -f $i
  "{0} : {1}" -f $c, (Select-String -Path .\ws.log `
    -SimpleMatch "correlationId=$c] Procesando consulta de boleto" |
    Measure-Object).Count
}
```

Las siete deben dar 2. Si alguna da 1, no es un fallo del agente: se recaptura
el log y se repite la validación.

Cuando Kimi publique la ruta del agente en el gateway:

```powershell
.\scripts\verify-recorrido-caso1.ps1 -WsUrl http://localhost:18081 `
  -AgentUrl http://localhost:18082 -GatewayUrl https://<gateway> `
  -GatewayToken <token>
```

## Evidencia que genera

Por defecto escribe en `docs/evidencia/recorrido-<fecha-hora>/`:

| Archivo | Contenido |
|---|---|
| `trace.txt` | `/status`, y por cada salto: correlación, HTTP, cabeceras y cuerpo |
| `resumen.txt` | Tabla con los 7 casos y el estado PASS/FAIL |

Salida esperada en consola: `=== RECORRIDO OK ===` y código de salida 0. Si hay
un fallo, lista cada uno y devuelve 1.

## Paso 2: la misma corrida con Sybase

No cambia el script ni el contrato. Se pasa otro dataset y la procedencia real:

```powershell
.\scripts\verify-recorrido-caso1.ps1 -CasesJson .\casos-sybase.json `
  -ExpectedProvenance REAL -ExpectedSource SYBASE
```

`casos-sybase.json` es un array con las claves:

```json
[
  {
    "corr": "corr-be-syb-001",
    "lottery": "LOTRA",
    "draw": "2026-11-20",
    "ticket": "<boleto real autorizado>",
    "wsFound": true,
    "wsAwarded": true,
    "amount": "100.00",
    "currency": "USD",
    "collection": "UNPAID",
    "agentResult": "FOUND",
    "note": "corrida Sybase"
  }
]
```

En la evidencia de Sybase conviene agregar, para un boleto, la **fila cruda del
`SELECT` junto a la respuesta de la API**: es lo que demuestra que el dato se
trajo de la base y no se completó en el camino.

## Notas

- El runner no escribe en ningún servicio: solo consulta.
- El acento de LOTÍN se construye con `[char]0xCD` dentro del script para que
  PowerShell 5.1 no lo corrompa al leer el archivo.
- La respuesta se decodifica desde los bytes crudos como UTF-8. Sin eso,
  PowerShell 5.1 interpreta un JSON sin `charset` como ISO-8859-1 y el eco de
  `LOTÍN` aparece como `LOTÃN` en la evidencia, aunque el servicio haya recibido
  el valor correcto. Es un artefacto de captura, no del contrato.
- `verify-agent-e2e.ps1` sigue existiendo para el dataset LNB; este runner es el
  del recorrido con la fuente de JD.
