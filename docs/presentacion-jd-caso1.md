# Caso 1 — consulta de boleto: recorrido completo con fuente seed

Corrida del **2026-11-26 17:51 (UTC-6)**, ambiente `proy-comercial-dev-lnb`,
revisiones `caso1-ws-00002-5h8` y `caso1-agente-00002-mgd`
(commit `1ef98bd`).

El recorrido arranca en la **consulta del boleto**, no en el evento de pago, y
cubre los tres saltos de nuestro frente:

```text
[1] AGENTE  caso1-agente   POST /api/v1/agent/ticket-query
      -> [2] WORKER/WS  caso1-ws  POST /api/v1/tickets/lookup
            -> [3] FUENTE  Apps Script (hoy) / Sybase (Paso 2)
```

La fuente es el Apps Script de JD. No se usó Sybase y no se escribió en ninguna
base: el WS reporta `poolActive=false` y `ticketSource=APPS_SCRIPT`.

## 1. Los tres saltos y qué se observa en cada uno

| Salto | Quién llama | Qué devuelve | Qué se verifica |
|---|---|---|---|
| 1. Agente | runner → `caso1-agente` | `traceId`, `result`, `prize`, `collectionStatus`, `provenance`, `source` | El agente no altera la clave ni inventa premio o monto |
| 2. WS | runner y agente → `caso1-ws` | `found`, `awarded`, `prize`, `collectionStatus`, `source` | El mismo boleto da el mismo resultado por las dos vías |
| 3. Fuente | WS → Apps Script | fila del dataset `QA26-1102` | El dato existe en la fuente; `SYNTHETIC/SEED` lo declara |

La cabecera `X-Correlation-Id` se usa igual en los tres puntos, así que una
misma consulta se puede seguir de punta a punta.

## 2. Evidencia: caso 001 (`LOTRA` / `9911022000001`)

**Salto 2 — WS directo**

```http
POST /api/v1/tickets/lookup
X-Correlation-Id: corr-be-qa-001
{"lotteryCode":"LOTRA","drawNumber":"QA26-1102","ticketNumber":"9911022000001"}

HTTP 200
X-Correlation-Id: corr-be-qa-001
{"found":true,"awarded":true,"ticketNumber":"9911022000001",
 "prize":{"amount":"100.00","currency":"USD","category":"CASH"},
 "collectionStatus":"UNPAID","provenance":"SYNTHETIC","source":"SEED",
 "databaseSource":"Google Apps Script LNB DEV",
 "message":"Boleto encontrado y premiado"}
```

**Salto 1 — Agente**

```http
POST /api/v1/agent/ticket-query
X-Correlation-Id: corr-be-qa-001
{"ticket":{"lotteryCode":"LOTRA","drawNumber":"QA26-1102","ticketNumber":"9911022000001"}}

HTTP 200
X-Correlation-Id: corr-be-qa-001
{"traceId":"corr-be-qa-001",
 "ticket":{"lotteryCode":"LOTRA","drawNumber":"QA26-1102",
           "ticketNumber":"9911022000001","series":null,"checkDigit":null},
 "result":"FOUND",
 "prize":{"amount":"100.00","currency":"USD","category":"CASH"},
 "collectionStatus":"UNPAID","provenance":"SYNTHETIC","source":"SEED",
 "message":"Boleto encontrado y premiado"}
```

El agente devuelve exactamente el resultado que produjo el WS: mismo monto,
misma moneda, mismo estado de cobro. El `traceId` es el mismo
`X-Correlation-Id` que envió el cliente.

## 3. Prueba de que el agente sí llamó al WS

Log del servicio `caso1-ws` para la misma correlación (horas en UTC):

```text
23:49:17.722 [nio-8080-exec-6]  [correlationId=corr-be-qa-001] Procesando consulta de boleto: lottery=LOTRA, ...
23:49:18.544 [nio-8080-exec-6]  [correlationId=corr-be-qa-001] Resultado para boleto 9911022000001: found=true, awarded=true, provenance=SYNTHETIC, source=SEED
23:49:19.026 [nio-8080-exec-9]  [correlationId=corr-be-qa-001] Procesando consulta de boleto: lottery=LOTRA, ...
23:49:19.858 [nio-8080-exec-9]  [correlationId=corr-be-qa-001] Resultado para boleto 9911022000001: found=true, awarded=true, provenance=SYNTHETIC, source=SEED
```

Dos procesamientos en hilos distintos: el primero es la llamada directa del
runner y el segundo es la que hizo el agente. Esto se cumple para las siete
correlaciones.

## 4. Los siete casos de la corrida

| Correlación | Boleto | Resultado | Monto | Cobro | Qué prueba |
|---|---|---|---|---|---|
| `corr-be-qa-001` | LOTRA 9911022000001 | FOUND | 100.00 | UNPAID | Premiado con cobro pendiente |
| `corr-be-qa-002` | LOTIN 9911022000002 | FOUND | 50.00 | UNPAID | Otra lotería, mismo contrato |
| `corr-be-qa-003` | LOTRA 9911022000003 | FOUND | 120.00 | PAID | Premiado y ya cobrado |
| `corr-be-qa-004` | LOTIN 9911022000004 | NOT_AWARDED | — | — | Existe en la fuente pero sin premio |
| `corr-be-qa-005` | LOTRA 9911022000005 | NOT_FOUND | — | — | No existe en la fuente |
| `corr-be-qa-006` | LNB 0012345678 | NOT_FOUND | — | — | Negativo: la semilla LNB ya no responde |
| `corr-be-qa-007` | LOTÍN 9911022000002 | FOUND | 50.00 | UNPAID | Código con tilde normalizado a `LOTIN` |

Los siete dieron `PASS` en la comparación WS ↔ agente. En `NOT_AWARDED` y
`NOT_FOUND` las claves `prize` y `collectionStatus` **no aparecen** en el JSON,
no se envían como `null`.

El caso 006 es el control de la fuente: si todavía estuviera activa la semilla
LNB, devolvería `FOUND 50.00`; devuelve `NOT_FOUND`, como corresponde a Apps
Script.

## 5. Qué queda probado y qué no

**Probado en esta corrida**

- El contrato del agente y del WS responde igual para los siete casos.
- La correlación sobrevive los dos saltos (`traceId` = `X-Correlation-Id`).
- El agente no inventa ni modifica premio, monto, moneda ni estado de cobro.
- `provenance=SYNTHETIC` + `source=SEED` es consistente con la fuente declarada.
- La normalización del acento ocurre antes de llamar al upstream.
- El WS registra dos llamadas por correlación: runner y agente.

**No probado todavía, y no se presenta como hecho**

- Lectura real desde Sybase (`provenance=REAL`) y su `ResultSet`.
- La ruta `pagaduria-dev-gw → caso1-agente` en el gateway.
- El consumidor `pagaduria-api-g13` (equipo de Alex).

## 6. Lo que falta para el Paso 2 (Sybase)

1. Autorización de LNB: usuario read-only, tabla y firewall (Wendy/Herbert).
2. Egress de `caso1-ws` solo a `192.168.2.14:5000` y secreto de conexión (Kimi).
3. La misma corrida, con otro dataset y `-ExpectedProvenance REAL -ExpectedSource SYBASE`.
4. Para esa evidencia, junto a la respuesta de la API se adjunta la fila cruda
   del `SELECT` del boleto, que es lo que demuestra que el dato salió de la base.

Con la fuente seed no hay escritura en `integration.agent_call_trace` porque no
hay base conectada. La trazabilidad de esta corrida es el log del WS y la
respuesta de los dos servicios.

## 7. Cómo se reproduce

```powershell
cd .\worker-poc
.\scripts\verify-recorrido-caso1.ps1 -CorrPrefix corr-be-qa
```

Con los proxies de Cloud Run en `18081` (WS) y `18082` (agente). El runner solo
consulta: no escribe en los servicios. Genera `trace.txt` y `resumen.txt` en
`docs/evidencia/recorrido-<fecha-hora>/`; con `-WsLogPath` además exige dos
apariciones por correlación en el log del WS.

## 8. Notas de lectura

- En el log del contenedor el acento aparece como `LOT?N`: es el charset de la
  consola, no el dato. La respuesta HTTP muestra `LOTÍN` correcto (U+00CD).
- Las horas del log están en UTC; la corrida local fue 17:51 (UTC-6).
- `requestId` no forma parte del contrato de respuesta; `traceId` sí.
