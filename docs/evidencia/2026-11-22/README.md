# Evidencia — Caso 1, fuente Apps Script (2026-11-22 UTC)

Verificacion funcional del Worker LNB desplegado en Cloud Run, con la fuente
sintetica de JD (Google Apps Script) como origen de boletos.

## Identificacion del despliegue

| Dato | Valor |
|---|---|
| Repo / rama | `avanzatech-lnb-agentes-vertex` / `feature/e3.2-integracion` |
| Commit desplegado | `1ef98bd` |
| Build | `bc3abf96-64c2-47ac-9694-468f26320c3a` |
| Revision WS | `caso1-ws-00002-5h8` |
| Revision agente | `caso1-agente-00002-mgd` |
| URL WS | https://caso1-ws-qb2mmp3bfa-uc.a.run.app |
| URL agente | https://caso1-agente-qb2mmp3bfa-uc.a.run.app |
| Proyecto / region | `proy-comercial-dev-lnb` / `us-central1` |
| Suite previa al deploy | 237 tests, 0 fallos, 1 omitido (`SybaseTicketRealTest`) |
| Ventana de pruebas | 2026-11-22T01:10Z – 01:18Z (UTC) |

## Que prueba cada archivo

| Archivo | Que demuestra |
|---|---|
| `ws-status.txt` | La fuente efectiva del WS es `APPS_SCRIPT` y el pool de Sybase esta apagado. Es la prueba de configuracion, no de datos. |
| `tabla-ws.txt` | El adaptador de Apps Script responde el contrato completo: 3 premiados (2 UNPAID, 1 PAID), 1 sin premio y 1 no encontrado, con eco de correlacion. |
| `tabla-agente.txt` | La cadena agente -> WS entrega el mismo resultado que el WS directo, con `traceId` igual a la correlacion. Prueba que el agente no resuelve por su cuenta. |
| `pruebas-negativo-acento-shape.txt` | (a) la semilla LNB ya no responde (`NOT_FOUND`); (b) el codigo con tilde se normaliza; (c) `prize`/`collectionStatus` se omiten en `NOT_AWARDED`. |
| `logs-ws.txt` | Log de aplicacion del WS: linea de arranque con `ticket source = APPS_SCRIPT`, los 8 `corr-be-*` con `provenance=SYNTHETIC, source=SEED`, y la normalizacion `LOTIN`. |
| `logs-agente.txt` | Request logs de Cloud Run del agente: 8 POST a `/api/v1/agent/ticket-query` con `status=200`, latencia y revision. |
| `logs-agente-arranque.txt` | stdout del agente: `ticket source = SEED` (inerte, ver nota 1) y **cero** lineas con `corr-be-` (ver nota 2). |

`logs-agente.txt` mezcla dos tipos de entrada: las 8 primeras filas son request
logs (traen status, latencia y tamanos); las filas siguientes son stdout del
contenedor y por eso muestran las columnas `httpRequest.*` vacias.

## Resultado de los 5 casos

| Caso | Boleto | WS directo | Agente | Monto | Cobro |
|---|---|---|---|---|---|
| `corr-be-e2e-001` | LOTRA / 9911022000001 | FOUND | FOUND | 100.00 | UNPAID |
| `corr-be-e2e-002` | LOTIN / 9911022000002 | FOUND | FOUND | 50.00 | UNPAID |
| `corr-be-e2e-003` | LOTRA / 9911022000003 | FOUND | FOUND | 120.00 | PAID |
| `corr-be-e2e-004` | LOTIN / 9911022000004 | NOT_AWARDED | NOT_AWARDED | — | — |
| `corr-be-e2e-005` | LOTRA / 9911022000005 | NOT_FOUND | NOT_FOUND | — | — |

Todos: `drawNumber=QA26-1102`, `provenance=SYNTHETIC`, `source=SEED`, HTTP 200.

Extras:

| Caso | Entrada | Resultado |
|---|---|---|
| `corr-be-neg-001` | LNB / 2026-10-15 / 0012345678 | NOT_FOUND (la semilla LNB ya no responde) |
| `corr-be-acc-001` | LOTÍN / QA26-1102 / 9911022000002 | FOUND 50.00 UNPAID (normalizacion a LOTIN) |
| `corr-be-shape-001` | LOTIN / QA26-1102 / 9911022000004 | NOT_AWARDED sin `prize` ni `collectionStatus` |

## Notas de lectura (para no confundir sintoma con fallo)

1. **`ticket source = SEED` en el agente es inerte.** El agente comparte
   artefacto con el WS, pero `TicketAgent` solo depende de `TicketModelClient`
   y `TicketQueryTool` (HTTP al WS). No referencia `TicketLookupService` ni el
   repositorio, asi que no puede servir semilla por su cuenta. La linea aparece
   porque `deploy-agent` no inyecta `APP_TICKET_SOURCE`.

2. **El agente no emite log de aplicacion por request.** Solo warnings de error
   y un `debug` del function call. Por eso `corr-be-*` no aparece en su stdout.
   La correlacion se prueba del lado del WS: `corr-be-shape-001` se envio solo
   al agente y el WS lo registro. Mejora propuesta para Paso 2: un `log.info`
   por request con `traceId`, `result`, `provenance` y `source`.

3. **`LOT?N` en los logs es codificacion de stdout, no perdida de datos.** El
   valor enviado al upstream fue `LOTIN` y el boleto se encontro con 50.00.
   Arreglo cosmetico posible en Paso 2: fijar UTF-8 en la imagen/contenedor.

4. **Nada de esto es Sybase real.** `provenance=SYNTHETIC` y `source=SEED` en
   todas las respuestas. `provenance=REAL` solo puede originarse en un
   `ResultSet` de Sybase y el agente lo rechaza si no viene con `source=SYBASE`.

## Alcance

Probado: despliegue automatico por push, fuente efectiva Apps Script, contrato
completo de 5 casos por dos entradas, eco de correlacion, propagacion
agente -> WS, negativo contra la semilla LNB, normalizacion de acentos y forma
del JSON.

No probado (Paso 2): Sybase real, `jconn4` en la imagen, credenciales
read-only, egress a `192.168.2.14:5000`, DDL y autorizacion de IT LNB.

## Reproduccion

```powershell
$env:CLOUDSDK_PAGER = ""
$P = "proy-comercial-dev-lnb"
$R = "us-central1"

gcloud run services proxy caso1-ws     --project=$P --region=$R --port=18081
gcloud run services proxy caso1-agente --project=$P --region=$R --port=18082

gcloud logging read 'resource.labels.service_name="caso1-ws"' `
  --project=$P --limit=300 --freshness=120m `
  --format="value(timestamp,textPayload)"
```

Los comandos completos de cada prueba estan en el encabezado de su archivo.
