# Atlas del Caso 1 — Agente de consulta de boleto

**Para:** Henry Barrientos, Carlos Herrera
**Autor:** Steven Rivera
**Actualizado:** 18 de noviembre de 2026
**Estado:** Paso 1 cerrado y probado en Cloud Run · Paso 2 no iniciado

---

## Cómo usar este documento

No es un informe: es un mapa. Buscá tu pregunta en la tabla, saltá a la sección, y
si algo no coincide con lo que ves en el repo, **manda el código**: este documento
se desactualiza igual que cualquier otro, y ya nos pasó una vez (ver §13).

### Mapa rápido

| Si querés saber… | Andá a |
|---|---|
| Qué es el Caso 1, qué hacemos y qué no | §1 |
| Cómo se conectan las piezas | §2 |
| Qué recibe y devuelve el agente (contrato) | §3 |
| Dónde está el código y cómo se pushea | §4 |
| Cómo se despliega y con qué variables | §5 |
| Cómo levantarlo en tu máquina | §6 |
| Qué pruebas hay y qué cubren | §7 |
| Qué evidencia existe y qué prueba cada archivo | §8 |
| Cómo probar los servicios desplegados | §9 |
| Algo falla y no sabés por qué | §10 |
| Dónde estamos parados hoy | §11 |
| De quién dependemos | §12 |
| Qué está decidido y qué no | §13 |
| Qué significa "semilla", "fail-closed", etc. | §14 |

**Si tenés cinco minutos:** leé §1, §11 y §12. Con eso entendés el estado y los
bloqueos sin entrar en el detalle técnico.

---

## 1. Qué es y qué no es

El Caso 1 tiene dos hitos que **no hay que mezclar**:

| Hito | Qué acredita | Estado |
|---|---|---|
| **Paso 1** | El cableado y el contrato: consumidor → agente → WS, con respuestas correctas sobre datos de semilla | **Cerrado** (18/11) |
| **Paso 2** | La fuente: el WS lee Sybase de verdad y responde `provenance=REAL`, `source=SYBASE` | **No iniciado** |

**Lo que hacemos:** un agente que recibe una consulta de boleto (lotería, sorteo,
número), la resuelve contra el WS de boletos y devuelve premio, estado de cobro y
procedencia. **Nunca inventa un dato**: si el WS no responde, falla cerrado con un
error tipado.

**Lo que no hacemos:**

- No leemos Sybase desde el agente. Sólo el WS lo va a hacer, y sólo en el Paso 2.
- No sembramos datos en G13 ni copiamos datos de G13 a Sybase.
- No escribimos trazas en la base. Eso lo hace el backend de Alex (ver §13).
- No acreditamos datos reales con la semilla. Todo lo de hoy es `SYNTHETIC`/`SEED`
  y cada respuesta lo declara.

**Regla de oro:** el Caso 1 no se cierra hasta que exista una respuesta con
`provenance=REAL` y `source=SYBASE` leída del pool.

---

## 2. Arquitectura

```text
consumidor                 agente                    WS de boletos
(pagaduria-api-g13)        (caso1-agente)            (caso1-ws)
        |                        |                        |
        |  POST /api/v1/agent/   |  POST /api/v1/tickets/ |
        |  ticket-query          |  lookup                |
        |----------------------->|----------------------->|
        |  ID token (aud=agente) |  ID token (aud=WS)     |
        |<-----------------------|<-----------------------|
        |  200/400/502/503/504   |  respuesta + source    |
```

**Por qué dos servicios y no uno:** el aislamiento es para el Paso 2. El WS es el
único que va a tener la clave de Sybase y la salida de red. El agente nunca toca
la base, y así no hay forma de que un bug del agente termine con acceso a Sybase.

**Ambos son privados.** Sin `Authorization: Bearer <ID token>` con la audiencia
correcta, Cloud Run responde 403 antes de ejecutar código. Un 403 no es un fallo
del servicio: es la prueba de que está cerrado.

| Aspecto | Agente | WS |
|---|---|---|
| URL | `https://caso1-agente-qb2mmp3bfa-uc.a.run.app` | `https://caso1-ws-qb2mmp3bfa-uc.a.run.app` |
| SA de ejecución | `sa-run-agentes-dev-lnb` | `sa-run-integracion-dev-lnb` |
| Puerto contenedor | 8080 | 8080 |
| Timeout Cloud Run | 60 s | 60 s |
| Min instances | no definido (cold start posible) | 1 |
| Max instances | 2 | 2 |
| Rol en Paso 2 | ninguno sobre la base | único con la clave |

**Cadena de auth:** usuario/SA → agente (aud = URL del agente) → WS (aud = URL del
WS). Cada hop lleva su propio token; no se reutiliza el del consumidor.

---

## 3. El contrato

Fuente de verdad: `TicketAgentController`, `TicketAgentAdvice` y
`TicketAgentControllerTest`. Documento extendido: `docs/evidencia-agente-boleto.md`
(commit `abcf842`).

```text
POST /api/v1/agent/ticket-query
Content-Type: application/json
Cabeceras: X-Correlation-Id (preferida) y X-Request-Id (alias)
```

### Petición

```json
{"ticket":{"lotteryCode":"LNB","drawNumber":"2026-10-15","ticketNumber":"0012345678"}}
```

| Campo | Obligatorio | Límite |
|---|---|---|
| `lotteryCode` | sí | 10 caracteres, no vacío |
| `drawNumber` | sí | 20 caracteres, no vacío |
| `ticketNumber` | sí | 32 caracteres, no vacío |
| `series` | no | se devuelve tal cual o `null` |
| `checkDigit` | no | se devuelve tal cual o `null` |

### Respuestas 200

```json
{"traceId":"corr-cloud-e2e-001","ticket":{...},"result":"FOUND","prize":{"amount":"50.00","currency":"USD","category":"CASH"},"collectionStatus":"PENDING","provenance":"SYNTHETIC","source":"SEED","message":"Boleto encontrado y premiado"}
```

`result` toma **sólo tres valores**: `FOUND | NOT_AWARDED | NOT_FOUND`. `prize`
existe únicamente cuando `result=FOUND`. **`NOT_FOUND` es un 200 de negocio, no un
404.**

### Errores

Cuerpo `{"traceId","code","message"}`; el 400 agrega `errors[]`.

| HTTP | `code` | Causa |
|---|---|---|
| 400 | `INVALID_INPUT` | campo faltante, vacío o demasiado largo |
| 502 | `WS_ERROR` | WS caído, error no clasificado o 401/403 del WS |
| 502 | `INVALID_RESPONSE` | respuesta inconsistente (sin `ticketNumber`, `prize` en `NOT_AWARDED`, procedencia incoherente) |
| 502 | `DATA_INTEGRITY_ERROR` | el WS reportó inconsistencia de datos |
| 503 | `DATABASE_UNAVAILABLE` | el WS no tiene base disponible |
| 503 | `WS_ERROR` | 503 del WS sin causa declarada |
| 504 | `WS_TIMEOUT` | el agente cortó a los 15 s |

Un 500 no es parte del contrato: si aparece, es un error no clasificado y **no debe
mapearse a un dato**.

### Procedencia

`provenance` es `SYNTHETIC | REAL`; `source` es `SEED | SYBASE`. El agente **falla
cerrado** si no coinciden:

- `REAL` exige `source=SYBASE`
- `SYBASE` exige `provenance=REAL`
- `SEED` exige `provenance=SYNTHETIC`

Si el WS no declara `source`, el campo se omite. **Su ausencia no significa
`REAL`.**

### Boletos de la semilla (Paso 1)

| Clave | Respuesta |
|---|---|
| `LNB / 2026-10-15 / 0012345678` | `FOUND`, 50.00 USD CASH, `PENDING`, `SYNTHETIC`/`SEED` |
| `LNB / 2026-10-15 / 0011111111` | `NOT_AWARDED`, sin `prize` |
| `LNB / 2026-10-15 / 9999999999` | `NOT_FOUND`, sin `prize` |

### Correlación

El agente **no regenera** el id: toma `X-Correlation-Id` y, si no viene,
`X-Request-Id`. Lo propaga al WS y lo devuelve en ambas cabeceras, también en las
respuestas de error. Si llegan dos valores distintos, **gana `X-Correlation-Id`** y
el otro se descarta: el `traceId` del cuerpo es uno solo. Si querés conservar
ambos, mandá el mismo valor en los dos.

---

## 4. Repo y ramas

| Remoto | URL | Uso |
|---|---|---|
| `corporate` | `git@github-avanzatech:avanzatechsv/avanzatech-lnb-agentes-vertex.git` | El repo de la organización. **Es el que se despliega.** |
| `origin` | `https://github.com/Stven2909/LNB-Governor-Translator-demo.git` | Remoto personal viejo. No se usa para desplegar. |

**Ojo con los nombres de rama:** local es `feat/e3.2-integracion`, remota es
`feature/e3.2-integracion`. El push va con refspec explícito:

```bash
git push corporate feat/e3.2-integracion:feature/e3.2-integracion
```

Historial reciente:

```text
c70e2b3  Kimi: escapa $$VPC_FLAGS y $$SECRET_FLAGS (sin esto el build falla siempre)
abcf842  Contrato HTTP corregido en docs/evidencia-agente-boleto.md
bf02f23  _AR_PROJECT: separa el proyecto de la imagen del proyecto destino
080558c  Desacopla el proyecto destino del proyecto del build
```

**Archivos que NO se commitean** (quedaron untracked a propósito):
`opencode.json`, `e2e-trace.txt`, `docs/pdf-output/*.pdf`. Si agregás algo, usá
rutas explícitas: nunca `git add -A`.

---

## 5. Pipeline y despliegue

`cloudbuild.yaml`: 7 steps (test → build → push → deploy-ws → deploy-agente →
urls), 23 sustituciones, `options.dynamicSubstitutions: true`.

### Sustituciones que importan

| Sustitución | Default | Qué hace |
|---|---|---|
| `_TARGET_PROJECT` | `proy-comercial-dev-lnb` | **Dónde se crean los servicios** |
| `_AR_PROJECT` | `${_TARGET_PROJECT}` | Dónde se publica la imagen |
| `_AR_REPO` | `cloud-run-source-deploy` | Repo de Artifact Registry |
| `_WS_RUN_SA` | `sa-run-integracion-dev-lnb@…` | SA del WS |
| `_AGENT_RUN_SA` | `sa-run-agentes-dev-lnb@…` | SA del agente |
| `_AGENT_AUTH_TO_WS` | `"true"` | El agente manda ID token al WS |
| `_TICKET_AGENT_MODEL_CLIENT` | `FAKE` | Modelo del agente: `FAKE` (determinista) o `VERTEX` |
| `_ENABLE_VPC` | `"false"` | Activa red/subred en el WS (Paso 2) |
| `_SYBASE_SECRET_NAME` | `""` | Si viene vacío, no se monta ningún secreto |

**Valores del trigger en `shared-cicd-lnb`** (los puso Kimi):

```text
_TARGET_PROJECT = proy-comercial-dev-lnb
_AR_PROJECT     = shared-cicd-lnb
_AR_REPO        = pagaduria-dev
```

`_AR_PROJECT` y `_AR_REPO` van juntos. Si cambiás uno solo, el push falla porque
ese repo no existe en el otro proyecto.

### Por qué `dynamicSubstitutions`

Un default que referencia otra sustitución sólo se expande automáticamente en
builds por trigger. Para que un `gcloud builds submit` manual se comporte igual,
está declarado `options.dynamicSubstitutions: true`. Sin eso, la ruta de la imagen
queda con el texto literal `${_TARGET_PROJECT}` y el push falla con un error que no
lo explica.

### La lección del `$$`

Cloud Build interpreta `$` como sustitución **sobre todo el texto del step, antes
de ejecutar nada**. Una variable de shell como `$VPC_FLAGS` hace fallar el build
entero, incluso si esa rama del script no se ejecuta. Las variables de shell van
con `$$` (`$$WS_URL`, `$$VPC_FLAGS`). Los built-ins (`$BUILD_ID`, `$PROJECT_ID`) y
las sustituciones (`${_VAR}`) van con un solo `$`.

### Artefacto y build actual

```text
Build:  e4f16359-ca22-4739-8416-a49de79e31d8
Imagen: us-central1-docker.pkg.dev/shared-cicd-lnb/pagaduria-dev/worker-poc
```

La imagen se etiqueta con `${BUILD_ID}` porque `SHORT_SHA` no existe en builds
manuales.

---

## 6. Correrlo en tu máquina

Requisitos: JDK 21, el wrapper de Maven que ya está en el repo (`./mvnw`).

### Tests

```bash
./mvnw test
```

(En Windows: `.\mvnw.cmd test`.)

### Levantar el WS

```bash
SPRING_PROFILES_ACTIVE=carlos \
APP_SYBASE_TICKET_ENABLED=false \
APP_SYBASE_TICKET_SEED_ENABLED=true \
./mvnw spring-boot:run
```

El perfil `carlos` fija el puerto **8085** y los defaults de la semilla. En Cloud
Run no se usa: ahí `PORT=8080` lo inyecta la plataforma.

### Levantar el agente

```bash
APP_TICKET_AGENT_MODE=HTTP \
APP_TICKET_AGENT_BASE_URL=http://localhost:8085 \
APP_TICKET_AGENT_TIMEOUT=15s \
./mvnw spring-boot:run
```

El agente escucha en **8080** por `application.properties`.

> **Trampa:** no levantes el agente con `SPRING_PROFILES_ACTIVE=carlos`. El
> controlador tiene `@Profile("!carlos")`, así que con ese perfil **el endpoint no
> existe** y todo da 404. Es intencional: `carlos` es el perfil del WS.

### Variables del agente

| Variable | Default | Nota |
|---|---|---|
| `APP_TICKET_AGENT_MODE` | `FIXTURE` | `HTTP` para consultar al WS |
| `APP_TICKET_AGENT_MODEL_CLIENT` | `FAKE` | `VERTEX` requiere `app.vertex.project-id` |
| `APP_TICKET_AGENT_BASE_URL` | vacío | URL del WS |
| `APP_TICKET_AGENT_LOOKUP_PATH` | `/api/v1/tickets/lookup` | |
| `APP_TICKET_AGENT_TIMEOUT` | `5s` | Cloud Run usa `15s` |
| `APP_TICKET_AGENT_AUTH_ENABLED` | `false` | `true` cuando el WS es privado |
| `APP_TICKET_AGENT_AUTH_AUDIENCE` | vacío | vacío = usar `base-url` |
| `APP_TICKET_AGENT_AUTH_TOKEN` | vacío | **sólo pruebas manuales**; en Cloud Run se usa el metadata server |
| `APP_TICKET_AGENT_PROVENANCE` | `SYNTHETIC` | `REAL` exige `APP_TICKET_AGENT_SOURCE=SYBASE` |

---

## 7. Pruebas

| Archivo | Qué cubre |
|---|---|
| `TicketAgentControllerTest` | El contrato HTTP completo: 200 en los tres resultados, 400 con `errors[]`, 502/503/504, correlación en errores, gana `X-Correlation-Id`, generación cuando no hay cabeceras |
| `TicketAgentTest` | Lógica y procedencia: tool no invocada, argumentos alterados, timeout, respuesta inconsistente, `provenance`/`source` incoherentes (falla cerrado) |
| `TicketAgentHttpModeTest` | Modo HTTP contra un servidor embebido |
| `TicketAgentWithCarlosWsContractTest` | Contrato con el WS real de Carlos (local) |

Estado: la suite pasa. El único caso omitido es el que consulta **Sybase real**, y
está omitido a propósito hasta el Paso 2.

Para correr una clase sola:

```bash
./mvnw test -Dtest=TicketAgentControllerTest
```

---

## 8. Evidencia

Todo vive en `docs/evidencia/`.

| Carpeta | Qué contiene |
|---|---|
| `2026-11-18/` | **La corrida en Cloud Run del Paso 1** (la que vale para el cierre) |
| `2026-11-13/` | Corrida local E2E, fail-closed y comandos |
| `2026-11-06/` | Logs de agente/WS en modos fixture y HTTP, corrección del agente |
| `2026-11-05/` | Evidencia del WS de boleto (E1/E3.0) |
| `2026-10-25/` | Smoke E2E y function calling con Vertex |
| `2026-09-15`, `2026-09-22` | Evidencia de la PoC inicial |

### La corrida del 18/11, archivo por archivo

| Archivo | Qué prueba |
|---|---|
| `e2e-cloud-2026-11-18.txt` | Transcripción completa: health 200, los cuatro casos con sus ids, y el 403 sin token |
| `logs-agente-2026-11-18.txt` | Requests que recibió el agente, con status y latencia (3×200, 400, 403) |
| `logs-ws-2026-11-18.txt` | Los tres `lookup` que prueban el hop agente → WS |

Cruce que importa (UTC; restar 6 h para hora local):

```text
agente 200 (85 ms) 00:06:10.715  ->  WS lookup 200 00:06:10.752
agente 200 (35 ms) 00:06:10.934  ->  WS lookup 200 00:06:10.951
agente 200 (28 ms) 00:06:11.101  ->  WS lookup 200 00:06:11.115
agente 400 (7 ms)  00:06:11.263  ->  sin llamada al WS (validación)
agente 403 (0 s)   00:06:11.665  ->  sin ejecutar código (IAM)
```

Que el WS tenga exactamente tres consultas, una por cada 200 del agente, es lo que
descarta que el agente esté respondiendo de su propio fixture.

---

## 9. Probar los servicios desplegados

### El problema del token

`gcloud auth print-identity-token --audiences=<url>` **sólo funciona con cuentas de
servicio**. Con tu usuario falla:

```text
Invalid account type for `--audiences`. Requires valid service account.
```

Sin `--audiences`, el token sale con la audiencia equivocada y Cloud Run lo
rechaza. La solución para usuarios es el proxy.

### Proxy (camino recomendado)

```bash
gcloud run services proxy caso1-agente --project=proy-comercial-dev-lnb --region=us-central1 --port=18081
```

Dejalo corriendo y llamá a `http://localhost:18081`. El proxy inyecta el
`Authorization` con la audiencia correcta; vos no mandás token.

**Puertos:** en la máquina de Steven, **8081 lo ocupaba Apache (`httpd`)** y
devolvía 404 sin cuerpo — parece que el servicio no existe. Usá 18081 y
verificá antes:

```powershell
Get-NetTCPConnection -LocalPort 18081 -State Listen -ErrorAction SilentlyContinue
```

Si aparece algo, elegí otro puerto.

### Verificar que es el servicio y no otra cosa

```powershell
Invoke-WebRequest "http://localhost:18081/actuator/health/readiness" -UseBasicParsing |
  Select-Object StatusCode
```

`200` = es el agente. Si además querés el detalle, el header `X-Cloud-Trace-Context`
lo agrega Cloud Run.

### Pitfalls de PowerShell 5.1

| Síntoma | Causa | Solución |
|---|---|---|
| 400 al mandar JSON con `curl.exe` | PowerShell rompe el quoting del body | usar `Invoke-RestMethod` / `Invoke-WebRequest` |
| El 400 sale sin cuerpo | `$_.Exception.Response.GetResponseStream()` viene vacío | leer `$_.ErrorDetails.Message` |
| `gcloud logging read` parece colgado | el paginador espera una tecla | `$env:CLOUDSDK_PAGER = ""` |
| `gcloud logging read` tarda mucho | filtro por `logName` con `%2F` | filtrar por `resource.labels.service_name` y `--limit` |

### Consulta mínima

```powershell
$agent = "http://localhost:18081"
$h = @{ "X-Correlation-Id" = "corr-mia-001"; "X-Request-Id" = "corr-mia-001" }
$body = '{"ticket":{"lotteryCode":"LNB","drawNumber":"2026-10-15","ticketNumber":"0012345678"}}'
Invoke-RestMethod "$agent/api/v1/agent/ticket-query" -Method POST -ContentType 'application/json' -Headers $h -Body $body
```

---

## 10. Diagnóstico rápido

| Síntoma | Causa más probable | Quién lo arregla |
|---|---|---|
| 403 con token puesto | la cuenta activa de `gcloud` no es la que tiene `run.invoker` | vos: `gcloud auth list` |
| 403 sin token | correcto: el servicio es privado | nadie |
| 404 en `/api/v1/agent/ticket-query` | el puerto no es el proxy (otro proceso escuchando) o el agente corre con perfil `carlos` | vos |
| 502 `WS_ERROR` en todas las consultas | el agente no llega al WS: URL mal resuelta o falta `run.invoker` agente→WS | Nube (Kimi) |
| 504 `WS_TIMEOUT` | el WS está lento o colgado | mirar logs del WS |
| 503 `DATABASE_UNAVAILABLE` | el WS apunta a Sybase con la base caída | config del WS |
| `provenance=REAL` y el servicio no arranca | `APP_TICKET_AGENT_SOURCE` no está en `SYBASE`; el validador de arranque lo rechaza | config |
| Build falla antes de empezar | `$VAR` de shell sin escapar (`$$`) | quien toque el yaml |
| Build falla al crear la revisión | pull cruzado de imagen o `actAs` sobre la SA | Nube |

---

## 11. Estado actual

### Paso 1 — cerrado

| Verificación | Resultado |
|---|---|
| Servicios desplegados y privados | `caso1-ws` y `caso1-agente`, ambos `no-allow-unauthenticated` |
| Contrato sobre el servicio real | 200 en `FOUND` / `NOT_AWARDED` / `NOT_FOUND`, 400 en inválido |
| Correlación | mismo id en ambas cabeceras, cuerpo y errores |
| Hop agente → WS | probado por log del WS (3 lookups dentro de la ventana de cada request) |
| Fail-closed | 403 sin token; errores tipados; sin datos por defecto |
| Procedencia | `SYNTHETIC`/`SEED` declarado en cada respuesta |

### Paso 2 — no iniciado

Bloqueos, en orden de criticidad:

1. Autorización de acceso a Sybase por parte de IT LNB.
2. DDL y confirmación de la tabla/vista y sus columnas (hoy el SQL usa
   `ticket_number`, `awarded`, `prize_amount`, `prize_currency`, `prize_category`,
   `collection_status`, filtrando por `lottery_code`, `draw_number`,
   `ticket_number`).
3. Driver `jconn4`: procedencia, licencia y checksum. **Cloud Run no permite montar
   volúmenes**, así que el jar tiene que entrar en la imagen.
4. Credenciales de solo lectura y secreto en Secret Manager con acceso exclusivo de
   la SA del WS.
5. Salida de red del WS hacia `192.168.2.14:5000` (conector VPC / egress y firewall).

---

## 12. Dependencias

| Equipo | Qué necesitamos | Estado | Qué bloquea |
|---|---|---|---|
| **IT LNB** | Autorización de acceso, DDL, credenciales read-only, driver `jconn4` | Pendiente | Todo el Paso 2 |
| **Nube (Kimi)** | Repo, build, URLs, invokers | **Entregado** | nada del Paso 1 |
| **Nube (Kimi)** | Egress a Sybase + secreto con acceso exclusivo del WS | Pendiente | Paso 2 |
| **Backend (Alex)** | Cablear `APP_AGENT_BASE_URL` / `APP_AGENT_AUDIENCE`; persistir traza en `integration.agent_call_trace` | Pendiente | Prueba conectada backend → agente |
| **JD** | Alcance de "conservar ambos identificadores"; mapeo de `reason_code` | Pendiente | Primera fila de la traza |
| **Frontend (Matthew)** | Mostrar el resultado en pantalla | Opcional | nada del Caso 1 |
| **Wendy** | Ventana de prueba conjunta; criterio de domicilio fiscal | Pendiente | coordinación |

**Para que Henry pueda reproducir la prueba**, necesita `roles/run.invoker` sobre
`caso1-agente` y `caso1-ws`. Hoy lo tienen Steven y Carlos; si Henry no lo tiene,
el 403 va a parecer un problema del servicio.

---

## 13. Decisiones abiertas y deuda conocida

Esto es lo que conviene saber antes de tocar algo, y lo que no está resuelto.

### Abierto, esperando decisión

1. **Dos identificadores.** Hoy hay un id canónico: se propaga el mismo valor en
   `X-Correlation-Id` y `X-Request-Id`. Si el requisito es que dos valores distintos
   lleguen intactos hasta el WS, hay que cambiar el contrato en agente **y** WS.
   Decisión de JD.
2. **`reason_code` de la traza.** La tabla `integration.agent_call_trace` no tiene
   columna para el `code` del agente, así que `502 WS_ERROR` y `502 INVALID_RESPONSE`
   caen en la misma fila. Propuesta: para 5xx del agente guardar su propio `code`
   (la tabla admite motivos no vacíos). Ojo con dos colisiones de nombre:
   `AGENT_INVALID_RESPONSE` es para un 2xx que no es JSON, y el `INVALID_RESPONSE`
   del agente es un 502; y el 504 del agente es `AGENT_HTTP_ERROR` con
   `http_status=504`, no `AGENT_TIMEOUT`.

### Deuda técnica conocida

3. **El agente no loguea cada llamada exitosa.** Sólo hay `WARN` en errores y lo que
   registra Cloud Run por request (método, ruta, status, latencia). La procedencia y
   la fuente viajan en el cuerpo y las persiste el backend. Si se quisiera una línea
   propia por llamada, es un cambio chico y un redeploy.
4. **`APP_TICKET_AGENT_SOURCE` no está cableada en el pipeline.** Con el default
   vacío no molesta, pero si algún día se pone `provenance=REAL` sin esa variable, el
   `DeploymentConfigValidator` mata el arranque. Es a propósito (falla cerrado), pero
   hay que saberlo antes de tocar la sustitución.
5. **El agente desplegado usa `_TICKET_AGENT_MODEL_CLIENT=FAKE`.** Es determinista y
   sirve para el contrato. `VERTEX` requiere `app.vertex.project-id` y todavía no se
   validó en Cloud Run.
6. **El documento del contrato estuvo desactualizado** hasta `abcf842` (hablaba de un
   `result=ERROR` que no existe). Lección: el contrato se verifica contra el código y
   contra una corrida, no contra el `.md`.

---

## 14. Glosario

| Término | Qué es |
|---|---|
| **Semilla** | Datos en memoria del WS para el Paso 1. Se declaran `SYNTHETIC`/`SEED`. |
| **Provenance** | De dónde salió el dato: `SYNTHETIC` o `REAL`. |
| **Source** | Qué lo produjo: `SEED` o `SYBASE`. Debe ser coherente con `provenance`. |
| **Fail-closed** | Ante duda, error tipado; nunca un dato por defecto. |
| **Id canónico** | Un solo `traceId` que viaja en ambas cabeceras y en el cuerpo. |
| **Hop** | Cada salto: consumidor→agente y agente→WS. |
| **Paso 1 / Paso 2** | Cableado / fuente real. No se mezclan. |
| **`_AR_PROJECT`** | Proyecto de Artifact Registry donde se publica la imagen. |
| **`_TARGET_PROJECT`** | Proyecto donde se crean los servicios Cloud Run. |

---

## 15. Preguntas frecuentes

**¿Ya lee Sybase?**
No. Todo lo de hoy es semilla, y cada respuesta lo declara.

**¿Por qué `NOT_FOUND` no es 404?**
Porque "no está" es una respuesta de negocio válida, no un error de protocolo.

**¿Por qué el agente no escribe la traza?**
Porque usuario y agencia tienen que venir del contexto autorizado del backend, no de
un cuerpo que controla el frontend.

**¿Qué pasa si el WS se cae?**
502 tipado. Nunca un dato inventado.

**¿Se puede abrir el servicio para la demo?**
Es una sustitución del pipeline (`--allow-unauthenticated`), no un cambio de código.
No se hizo y no se recomienda: queda expuesto a quien tenga la URL.

**¿Por qué el build corre en un proyecto y despliega en otro?**
Porque el proyecto de CI es compartido. Por eso el yaml pasa `--project` en cada
comando y la imagen se publica con `_AR_PROJECT`.

---

## 16. Quién sabe qué

| Tema | Quién |
|---|---|
| Contrato, agente, evidencia | Steven |
| WS de boletos | Carlos |
| Pipeline, build, deploy, IAM, red | Kimi |
| Backend consumidor, traza en G13 | Alex |
| Catálogo y estructura de G13, criterios de aceptación | JD |
| Criterio de negocio, ventana conjunta | Wendy |
| Interfaz | Matthew |
