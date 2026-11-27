# =============================================================================
# Recorrido completo del Caso 1: agente -> worker/WS -> fuente (seed o Sybase).
#
# Una sola corrida, un traceId por caso, y comparacion salto por salto:
#   [1] WS directo      POST /api/v1/tickets/lookup
#   [2] Agente          POST /api/v1/agent/ticket-query  (que internamente llama al WS)
#   [3] Gateway         opcional, solo si se pasa -GatewayUrl
#
# El script NO cambia nada en los servicios: solo consulta y guarda evidencia.
#
# Uso con los proxies de Cloud Run (puertos 18081/18082):
#   .\verify-recorrido-caso1.ps1
#
# Uso con el log del WS para probar que el agente si llamo al WS:
#   .\verify-recorrido-caso1.ps1 -WsLogPath .\ws.log
#
# Uso cuando exista Sybase (mismos saltos, otra fuente):
#   .\verify-recorrido-caso1.ps1 -CasesJson .\casos-sybase.json `
#       -ExpectedProvenance REAL -ExpectedSource SYBASE
#
# Formato de casos-sybase.json: array de objetos con las claves
#   corr, lottery, draw, ticket, wsFound, wsAwarded, amount, currency,
#   collection, agentResult, note
#
# Compatible con Windows PowerShell 5.1 y PowerShell 7+.
# =============================================================================

param(
    [string]$WsUrl       = "http://localhost:18081",
    [string]$AgentUrl    = "http://localhost:18082",
    [string]$GatewayUrl  = "",
    [string]$GatewayToken = "",
    [string]$OutDir      = "",
    [string]$CasesJson   = "",
    [string]$ExpectedProvenance = "SYNTHETIC",
    [string]$ExpectedSource     = "SEED",
    [string]$CorrPrefix  = "corr-be-rec",
    [string]$WsLogPath   = "",
    [switch]$SkipAgent
)

$ErrorActionPreference = "Stop"

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = "docs/evidencia/recorrido-$stamp"
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$TraceFile   = Join-Path $OutDir "trace.txt"
$SummaryFile = Join-Path $OutDir "resumen.txt"

"" | Out-File -FilePath $TraceFile -Encoding utf8
"" | Out-File -FilePath $SummaryFile -Encoding utf8

$fail = 0

function Write-Trace {
    param([string]$Text)
    $Text | Out-File -FilePath $script:TraceFile -Append -Encoding utf8
    Write-Host $Text
}

function Add-Fail {
    param([string]$Text)
    $script:fail++
    Write-Trace "FAIL $Text"
}

function Get-HeaderValue {
    param($Response, [string]$Name)
    if ($null -eq $Response -or $null -eq $Response.Headers) { return "" }
    $value = $Response.Headers[$Name]
    if ($null -eq $value) { return "" }
    if (($value -is [System.Collections.IEnumerable]) -and -not ($value -is [string])) {
        $first = @($value)[0]
        if ($null -eq $first) { return "" }
        return [string]$first
    }
    return [string]$value
}

function Invoke-Post {
    param([string]$Url, [string]$Body, [string]$Corr, [string]$Token = "")

    $headers = @{
        "X-Correlation-Id" = $Corr
        "X-Request-Id"     = $Corr
    }
    if (-not [string]::IsNullOrWhiteSpace($Token)) {
        $headers["Authorization"] = "Bearer $Token"
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($Body)

    try {
        $r = Invoke-WebRequest -Uri $Url -Method POST -Body $bytes `
            -ContentType "application/json; charset=utf-8" `
            -Headers $headers -UseBasicParsing
        # PS 5.1 decodifica un JSON sin charset como ISO-8859-1 y corrompe los
        # acentos (LOTIN con tilde -> U+00C3 U+008D). Se decodifica el cuerpo
        # crudo como UTF-8, que es lo que realmente envia el servicio.
        $content = [string]$r.Content
        try {
            if ($null -ne $r.RawContentStream) {
                $content = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
            }
        } catch { }
        return @{
            Status  = [int]$r.StatusCode
            Corr    = (Get-HeaderValue -Response $r -Name "X-Correlation-Id")
            Req     = (Get-HeaderValue -Response $r -Name "X-Request-Id")
            Content = $content
            Ok      = $true
        }
    } catch {
        $resp = $_.Exception.Response
        if ($null -eq $resp) {
            return @{ Status = 0; Corr = ""; Req = ""; Content = $_.Exception.Message; Ok = $false }
        }
        $status = [int]$resp.StatusCode
        $content = ""
        try {
            if ($null -ne $resp.PSObject.Methods["GetResponseStream"]) {
                $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
                $content = $reader.ReadToEnd()
            } elseif ($null -ne $resp.Content -and $null -ne $resp.Content.PSObject.Methods["ReadAsStringAsync"]) {
                $content = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            }
        } catch { }
        if ([string]::IsNullOrEmpty($content) -and $null -ne $_.ErrorDetails) {
            $content = $_.ErrorDetails.Message
        }
        return @{ Status = $status; Corr = ""; Req = ""; Content = $content; Ok = $false }
    }
}

function Get-ExpectedResult {
    param($WsJson)
    if ($null -eq $WsJson) { return "" }
    if (-not $WsJson.found) { return "NOT_FOUND" }
    if (-not $WsJson.awarded) { return "NOT_AWARDED" }
    return "FOUND"
}

function Write-Case-Trace {
    param([string]$Label, [string]$Corr, $Res)
    Write-Trace ("--- {0}  corr={1}  http={2}" -f $Label, $Corr, $Res.Status)
    Write-Trace ("    X-Correlation-Id: {0}" -f $Res.Corr)
    Write-Trace ("    X-Request-Id:     {0}" -f $Res.Req)
    Write-Trace ([string]$Res.Content)
    Write-Trace ""
}

# ---------------------------------------------------------------------------
# Dataset seed (Apps Script, draw QA26-1102).
# El acento se construye por codigo para que PS 5.1 no lo corrompa al leer
# el archivo: "LOT" + U+00CD + "N" = LOTIN con tilde.
# ---------------------------------------------------------------------------
$lotinAccent = "LOT" + [char]0xCD + "N"

$cases = @(
    @{ corr="corr-be-rec-001"; lottery="LOTRA"; draw="QA26-1102"; ticket="9911022000001";
       wsFound=$true; wsAwarded=$true; amount="100.00"; currency="USD"; collection="UNPAID";
       agentResult="FOUND"; note="premiado, cobro pendiente" },

    @{ corr="corr-be-rec-002"; lottery="LOTIN"; draw="QA26-1102"; ticket="9911022000002";
       wsFound=$true; wsAwarded=$true; amount="50.00"; currency="USD"; collection="UNPAID";
       agentResult="FOUND"; note="premiado, cobro pendiente" },

    @{ corr="corr-be-rec-003"; lottery="LOTRA"; draw="QA26-1102"; ticket="9911022000003";
       wsFound=$true; wsAwarded=$true; amount="120.00"; currency="USD"; collection="PAID";
       agentResult="FOUND"; note="premiado y ya cobrado" },

    @{ corr="corr-be-rec-004"; lottery="LOTIN"; draw="QA26-1102"; ticket="9911022000004";
       wsFound=$true; wsAwarded=$false; amount=$null; currency=$null; collection=$null;
       agentResult="NOT_AWARDED"; note="existe sin premio" },

    @{ corr="corr-be-rec-005"; lottery="LOTRA"; draw="QA26-1102"; ticket="9911022000005";
       wsFound=$false; wsAwarded=$false; amount=$null; currency=$null; collection=$null;
       agentResult="NOT_FOUND"; note="no existe en la fuente" },

    @{ corr="corr-be-rec-006"; lottery="LNB"; draw="2026-10-15"; ticket="0012345678";
       wsFound=$false; wsAwarded=$false; amount=$null; currency=$null; collection=$null;
       agentResult="NOT_FOUND"; note="negativo: la semilla LNB ya no responde" },

    @{ corr="corr-be-rec-007"; lottery=$lotinAccent; draw="QA26-1102"; ticket="9911022000002";
       wsFound=$true; wsAwarded=$true; amount="50.00"; currency="USD"; collection="UNPAID";
       agentResult="FOUND"; note="borde: codigo con tilde normalizado a LOTIN" }
)

if (-not [string]::IsNullOrWhiteSpace($CasesJson)) {
    if (-not (Test-Path -LiteralPath $CasesJson)) {
        Write-Host "ERROR: no existe -CasesJson $CasesJson"
        exit 2
    }
    $loaded = Get-Content -LiteralPath $CasesJson -Raw | ConvertFrom-Json
    $cases = @($loaded)
    Write-Trace "dataset desde archivo: $CasesJson ($($cases.Count) casos)"
} else {
    # Los correlativos se generan con el prefijo pedido para poder aislar la
    # corrida en los logs y en el SELECT sin mezclarla con corridas anteriores.
    for ($i = 0; $i -lt $cases.Count; $i++) {
        $cases[$i].corr = "{0}-{1:D3}" -f $CorrPrefix, ($i + 1)
    }
}

$wsLookup  = "$WsUrl/api/v1/tickets/lookup"
$agentPath = "$AgentUrl/api/v1/agent/ticket-query"

Write-Trace "=== Recorrido Caso 1: agente -> WS -> fuente ==="
Write-Trace ("fecha={0}" -f (Get-Date -Format o))
Write-Trace ("ws={0} agente={1} gateway={2}" -f $WsUrl, $AgentUrl, $(if ($GatewayUrl) { $GatewayUrl } else { "(no usado)" }))
Write-Trace ("esperado: provenance={0} source={1}" -f $ExpectedProvenance, $ExpectedSource)
Write-Trace ("host={0} powershell={1}" -f $env:COMPUTERNAME, $PSVersionTable.PSVersion)
Write-Trace ""

# Hop 0: estado del WS. Es opcional para los casos, pero es la prueba de configuracion.
try {
    $st = Invoke-WebRequest -Uri "$WsUrl/api/v1/tickets/status" -UseBasicParsing
    Write-Trace ("--- WS /status http={0}" -f $st.StatusCode)
    Write-Trace ([string]$st.Content)
    Write-Trace ""
} catch {
    Write-Trace ("WARN /status no disponible: {0}" -f $_.Exception.Message)
}

$rows = @()

foreach ($case in $cases) {
    $corr   = [string]$case.corr
    $ticket = [string]$case.ticket
    $expect = [string]$case.agentResult
    $failBefore = $fail

    $key = @{
        lotteryCode  = [string]$case.lottery
        drawNumber   = [string]$case.draw
        ticketNumber = $ticket
    }

    # ---- Hop 1: WS directo -------------------------------------------------
    $wsBody = $key | ConvertTo-Json -Depth 5 -Compress
    $ws = Invoke-Post -Url $wsLookup -Body $wsBody -Corr $corr
    Write-Case-Trace -Label "WS      $($case.note)" -Corr $corr -Res $ws

    $wsJson = $null
    try { $wsJson = $ws.Content | ConvertFrom-Json } catch { }

    if ($ws.Status -ne 200) {
        Add-Fail "WS $corr status=$($ws.Status) (esperado 200)"
    }
    if ($null -eq $wsJson) {
        Add-Fail "WS $corr cuerpo no es JSON"
    } else {
        if ([bool]$wsJson.found -ne [bool]$case.wsFound) {
            Add-Fail "WS $corr found=$($wsJson.found) esperado=$($case.wsFound)"
        }
        if ([bool]$wsJson.awarded -ne [bool]$case.wsAwarded) {
            Add-Fail "WS $corr awarded=$($wsJson.awarded) esperado=$($case.wsAwarded)"
        }
        if ($null -ne $case.amount) {
            if ($null -eq $wsJson.prize -or [string]$wsJson.prize.amount -ne [string]$case.amount) {
                Add-Fail "WS $corr amount inesperado (esperado=$($case.amount))"
            }
            if ($null -eq $wsJson.prize -or [string]$wsJson.prize.currency -ne [string]$case.currency) {
                Add-Fail "WS $corr currency inesperada (esperado=$($case.currency))"
            }
        }
        if ($null -ne $case.collection -and [string]$wsJson.collectionStatus -ne [string]$case.collection) {
            Add-Fail "WS $corr collectionStatus=$($wsJson.collectionStatus) esperado=$($case.collection)"
        }
        if ([string]$wsJson.provenance -ne $ExpectedProvenance) {
            Add-Fail "WS $corr provenance=$($wsJson.provenance) esperado=$ExpectedProvenance"
        }
        if ([string]$wsJson.source -ne $ExpectedSource) {
            Add-Fail "WS $corr source=$($wsJson.source) esperado=$ExpectedSource"
        }
    }
    if ($ws.Corr -ne $corr) { Add-Fail "WS $corr no ecoa X-Correlation-Id" }

    $agentJson = $null
    $agent = $null

    if (-not $SkipAgent) {
        # ---- Hop 2: agente -------------------------------------------------
        $agentBody = @{ ticket = $key } | ConvertTo-Json -Depth 5 -Compress
        $agent = Invoke-Post -Url $agentPath -Body $agentBody -Corr $corr
        Write-Case-Trace -Label "AGENTE  $($case.note)" -Corr $corr -Res $agent

        try { $agentJson = $agent.Content | ConvertFrom-Json } catch { }

        if ($agent.Status -ne 200) {
            Add-Fail "AGENTE $corr status=$($agent.Status) (esperado 200)"
        }
        if ($null -eq $agentJson) {
            Add-Fail "AGENTE $corr cuerpo no es JSON"
        } else {
            if ([string]$agentJson.result -ne $expect) {
                Add-Fail "AGENTE $corr result=$($agentJson.result) esperado=$expect"
            }
            if ([string]$agentJson.traceId -ne $corr) {
                Add-Fail "AGENTE $corr traceId=$($agentJson.traceId) esperado=$corr"
            }
            if ([string]$agentJson.provenance -ne $ExpectedProvenance) {
                Add-Fail "AGENTE $corr provenance=$($agentJson.provenance) esperado=$ExpectedProvenance"
            }
            if ([string]$agentJson.source -ne $ExpectedSource) {
                Add-Fail "AGENTE $corr source=$($agentJson.source) esperado=$ExpectedSource"
            }
            if ($null -ne $case.amount) {
                if ($null -eq $agentJson.prize -or [string]$agentJson.prize.amount -ne [string]$case.amount) {
                    Add-Fail "AGENTE $corr amount inesperado (esperado=$($case.amount))"
                }
            }
            if ($null -ne $case.collection -and [string]$agentJson.collectionStatus -ne [string]$case.collection) {
                Add-Fail "AGENTE $corr collectionStatus=$($agentJson.collectionStatus) esperado=$($case.collection)"
            }
            # Coherencia WS -> agente: el agente no puede inventar un resultado.
            $mapped = Get-ExpectedResult -WsJson $wsJson
            if ($mapped -ne "" -and [string]$agentJson.result -ne $mapped) {
                Add-Fail "AGENTE $corr result=$($agentJson.result) no coincide con WS=$mapped"
            }
            # En NOT_FOUND/NOT_AWARDED el campo no debe existir en el JSON crudo.
            if ($expect -ne "FOUND") {
                if ($agent.Content -match '"prize"\s*:') {
                    Add-Fail "AGENTE $corr JSON crudo contiene prize en $expect"
                }
                if ($agent.Content -match '"collectionStatus"\s*:') {
                    Add-Fail "AGENTE $corr JSON crudo contiene collectionStatus en $expect"
                }
            }
        }
        if ($agent.Corr -ne $corr) { Add-Fail "AGENTE $corr no ecoa X-Correlation-Id" }
    }

    # ---- Hop 3: gateway (opcional) ----------------------------------------
    $gwResult = "(no usado)"
    if (-not [string]::IsNullOrWhiteSpace($GatewayUrl)) {
        $suffix = $corr.Substring($corr.Length - 3)
        $gwCorr = "corr-be-gw-$suffix"
        $agentBody = @{ ticket = $key } | ConvertTo-Json -Depth 5 -Compress
        $gw = Invoke-Post -Url ($GatewayUrl.TrimEnd('/') + "/api/v1/agent/ticket-query") `
            -Body $agentBody -Corr $gwCorr -Token $GatewayToken
        Write-Case-Trace -Label "GATEWAY $($case.note)" -Corr $gwCorr -Res $gw

        $gwJson = $null
        try { $gwJson = $gw.Content | ConvertFrom-Json } catch { }
        if ($gw.Status -ne 200) {
            Add-Fail "GATEWAY $gwCorr status=$($gw.Status) (ruta no publicada o error)"
            $gwResult = "HTTP $($gw.Status)"
        } elseif ($null -eq $gwJson) {
            Add-Fail "GATEWAY $gwCorr cuerpo no es JSON"
            $gwResult = "no JSON"
        } else {
            $gwResult = [string]$gwJson.result
            if ($gwResult -ne $expect) {
                Add-Fail "GATEWAY $gwCorr result=$gwResult esperado=$expect"
            }
        }
    }

    $rows += [pscustomobject]@{
        corr      = $corr
        caso      = $case.note
        ws_http   = $ws.Status
        ws_found  = $(if ($null -ne $wsJson) { $wsJson.found } else { "" })
        ws_award  = $(if ($null -ne $wsJson) { $wsJson.awarded } else { "" })
        monto     = $(if ($null -ne $wsJson -and $null -ne $wsJson.prize) { $wsJson.prize.amount } else { "" })
        cobro     = $(if ($null -ne $wsJson -and $null -ne $wsJson.collectionStatus) { $wsJson.collectionStatus } else { "" })
        agente    = $(if ($null -ne $agentJson) { $agentJson.result } else { "" })
        gw        = $gwResult
        resultado = $(if ($fail -eq $failBefore) { "PASS" } else { "FAIL" })
    }
}

# ---------------------------------------------------------------------------
# Prueba documental: con -WsLogPath, cada correlacion debe aparecer 2 veces
# en el log del WS (llamada directa del runner + llamada del agente). En modo
# FIXTURE aparece una sola vez.
# ---------------------------------------------------------------------------
if (-not [string]::IsNullOrWhiteSpace($WsLogPath)) {
    if (-not (Test-Path -LiteralPath $WsLogPath)) {
        Add-Fail "WsLogPath no existe: $WsLogPath"
    } else {
        $log = Get-Content -LiteralPath $WsLogPath -ErrorAction SilentlyContinue
        foreach ($case in $cases) {
            $caseCorr = [string]$case.corr
            if ($caseCorr -like "corr-be-gw-*") { continue }
            $needle = "correlationId=$caseCorr] Procesando consulta de boleto"
            $count = ($log | Select-String -SimpleMatch $needle | Measure-Object).Count
            $expectedCount = $(if ($SkipAgent) { 1 } else { 2 })
            if ($count -ne $expectedCount) {
                Add-Fail ("WS log {0}: {1} apariciones de '{2}' (esperadas {3})" -f `
                    $caseCorr, $count, $needle, $expectedCount)
                if ($count -lt $expectedCount) {
                    Write-Trace ("    pista: si el servicio si respondio, Cloud Logging puede no haber" +
                        " ingerido todas las lineas; recapturar el log ~60 s despues de la corrida")
                }
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Resumen
# ---------------------------------------------------------------------------
$summary = $rows | Format-Table -AutoSize | Out-String -Width 240
Write-Trace "=== RESUMEN ==="
Write-Trace $summary

if ($fail -gt 0) {
    Write-Trace ("=== RECORRIDO FAIL ({0} fallos) ===" -f $fail)
    $summary | Out-File -FilePath $SummaryFile -Encoding utf8
    exit 1
}

Write-Trace "=== RECORRIDO OK ==="
$summary | Out-File -FilePath $SummaryFile -Encoding utf8
exit 0
