# =============================================================================
# Verificacion controlada del Worker y Gobernador (caso1-worker en Cloud Run)
#
# Contrato oficial: PAYMENT_COMMITTED (CONTRACT_PAYMENT_COMMITTED_V0.1)
# Prueba el ciclo de vida del Worker de Pagaduria Digital con Vertex AI real:
#   [0] Health/Readiness:    GET /actuator/health/readiness
#   [1] Pago Valido:         POST /push (prizes.payment, 200-50=150) -> SUCCEEDED (invoca VertexGovernor)
#   [2] Idempotencia:        POST /push (mismo operationId)          -> IDEMPOTENT
#   [3] Entidad Prohibida:   POST /push (prizes.payroll_secret)      -> REJECTED (pre-filtro catalogo)
#   [4] Invariante Rota:     POST /push (200-50 != 140)              -> REJECTED (validationRules)
#   [5] Base64 Malformado:   POST /push (Base64 invalido)            -> DLQ_QUARANTINED
#
# Compatible con Windows PowerShell 5.1 y PowerShell 7+.
# =============================================================================

param(
    [string]$WorkerUrl = "http://localhost:18083",
    [string]$OutDir    = ""
)

$ErrorActionPreference = "Stop"

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = "docs/evidencia/worker-$stamp"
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

function New-PubSubEnvelope {
    param([string]$Base64Data, [string]$MessageId, [string]$PublishTime)
    $envObj = [ordered]@{
        subscription    = "projects/proy-comercial-dev-lnb/subscriptions/subs-pagaduria-dev"
        deliveryAttempt = 1
        message         = [ordered]@{
            data        = $Base64Data
            messageId   = $MessageId
            publishTime = $PublishTime
        }
    }
    return ($envObj | ConvertTo-Json -Depth 5 -Compress)
}

function New-PaymentEnvelope {
    param(
        [string]$EventId,
        [string]$EventType,
        [string]$AggregateType,
        [string]$OperationId,
        [string]$CorrelationId,
        [string]$OccurredAt,
        [string]$MessageId,
        [decimal]$Gross,
        [decimal]$Withholding,
        [decimal]$Net
    )
    $evtObj = [ordered]@{
        eventId           = $EventId
        eventType         = $EventType
        aggregateType     = $AggregateType
        aggregateId       = "agg-$OperationId"
        eventVersion      = 1
        destinationSystem = "SYBASE"
        occurredAt        = $OccurredAt
        correlationId     = $CorrelationId
        operationId       = $OperationId
        operationData     = [ordered]@{
            paymentId         = "pay-$OperationId"
            claimId           = "claim-$OperationId"
            status            = "COMMITTED"
            paymentMethod     = "CASH"
            grossAmount       = $Gross
            withholdingAmount = $Withholding
            netAmount         = $Net
            currency          = "USD"
        }
    }
    $json = $evtObj | ConvertTo-Json -Depth 5 -Compress
    $b64  = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    return (New-PubSubEnvelope -Base64Data $b64 -MessageId $MessageId -PublishTime $OccurredAt)
}

function Invoke-Push {
    param([string]$Label, [string]$Body, [string]$ExpectedStatus, [bool]$ExpectedAck = $true)
    $url = "$WorkerUrl/push"
    $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
    $failBefore = $script:fail

    Write-Trace ("--- {0} -> POST /push" -f $Label)

    try {
        $r = Invoke-WebRequest -Uri $url -Method POST -Body $bytes `
            -ContentType "application/json; charset=utf-8" -UseBasicParsing
        $content = [string]$r.Content
        try {
            if ($null -ne $r.RawContentStream) {
                $content = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
            }
        } catch { }

        Write-Trace ("    HTTP {0}: {1}" -f $r.StatusCode, $content)
        $json = $null
        try { $json = $content | ConvertFrom-Json } catch { }

        if ($r.StatusCode -ne 200) {
            Add-Fail ("{0}: HTTP status={1} (esperado 200)" -f $Label, $r.StatusCode)
        }
        if ($null -eq $json) {
            Add-Fail ("{0}: cuerpo no es JSON" -f $Label)
        } else {
            if ([bool]$json.ack -ne $ExpectedAck) {
                Add-Fail ("{0}: ack={1} (esperado {2})" -f $Label, $json.ack, $ExpectedAck)
            }
            if ([string]$json.status -ne $ExpectedStatus) {
                Add-Fail ("{0}: status={1} (esperado {2})" -f $Label, $json.status, $ExpectedStatus)
            }
        }

        return [pscustomobject]@{
            Caso      = $Label
            Http      = $r.StatusCode
            Ack       = $(if ($json) { $json.ack } else { "" })
            Status    = $(if ($json) { $json.status } else { "" })
            OpId      = $(if ($json) { $json.operationId } else { "" })
            Reason    = $(if ($json) { $json.reason } else { "" })
            Resultado = $(if ($script:fail -eq $failBefore) { "PASS" } else { "FAIL" })
        }
    } catch {
        $resp = $_.Exception.Response
        $status = if ($resp) { [int]$resp.StatusCode } else { 0 }
        $errBody = ""
        try {
            if ($null -ne $resp -and $null -ne $resp.PSObject.Methods["GetResponseStream"]) {
                $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
                $errBody = $reader.ReadToEnd()
            }
        } catch { }
        if ([string]::IsNullOrEmpty($errBody) -and $null -ne $_.ErrorDetails) {
            $errBody = $_.ErrorDetails.Message
        }
        $msg = if (-not [string]::IsNullOrEmpty($errBody)) { $errBody } else { $_.Exception.Message }
        Write-Trace ("    ERROR HTTP {0}: {1}" -f $status, $msg)
        Add-Fail ("{0}: HTTP {1}: {2}" -f $Label, $status, $msg)

        return [pscustomobject]@{
            Caso      = $Label
            Http      = $status
            Ack       = $false
            Status    = "ERROR"
            OpId      = ""
            Reason    = $msg
            Resultado = "FAIL"
        }
    }
}

Write-Trace "=== Verificacion Controlada del Worker & Gobernador (PAYMENT_COMMITTED) ==="
Write-Trace ("fecha={0}" -f (Get-Date -Format o))
Write-Trace ("worker={0}" -f $WorkerUrl)
Write-Trace ("host={0} powershell={1}" -f $env:COMPUTERNAME, $PSVersionTable.PSVersion)
Write-Trace ""

# Hop 0: Readiness probe
try {
    $st = Invoke-WebRequest -Uri "$WorkerUrl/actuator/health/readiness" -UseBasicParsing
    Write-Trace ("--- Worker /actuator/health/readiness http={0}" -f $st.StatusCode)
    Write-Trace ([string]$st.Content)
    Write-Trace ""
} catch {
    Add-Fail ("readiness fallo: {0}" -f $_.Exception.Message)
}

$runId = Get-Date -Format "yyyyMMddHHmmss"
$isoNow = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

# 1. Pago valido (Happy Path -> SUCCEEDED, invoca VertexGovernor real)
$env1 = New-PaymentEnvelope `
    -EventId "evt-$runId-001" `
    -EventType "PAYMENT_COMMITTED" `
    -AggregateType "prizes.payment" `
    -OperationId "op-$runId-001" `
    -CorrelationId "corr-worker-$runId-001" `
    -OccurredAt $isoNow `
    -MessageId "msg-$runId-001" `
    -Gross 200.00 -Withholding 50.00 -Net 150.00

# 2. Replica exacta (Idempotencia -> IDEMPOTENT)
$env2 = $env1

# 3. Entidad fuera de whitelist (Pre-filtro catalogo -> REJECTED)
$env3 = New-PaymentEnvelope `
    -EventId "evt-$runId-003" `
    -EventType "PAYMENT_COMMITTED" `
    -AggregateType "prizes.payroll_secret" `
    -OperationId "op-$runId-003" `
    -CorrelationId "corr-worker-$runId-003" `
    -OccurredAt $isoNow `
    -MessageId "msg-$runId-003" `
    -Gross 200.00 -Withholding 50.00 -Net 150.00

# 4. Invariante monetaria rota (200 - 50 != 140 -> REJECTED)
$env4 = New-PaymentEnvelope `
    -EventId "evt-$runId-004" `
    -EventType "PAYMENT_COMMITTED" `
    -AggregateType "prizes.payment" `
    -OperationId "op-$runId-004" `
    -CorrelationId "corr-worker-$runId-004" `
    -OccurredAt $isoNow `
    -MessageId "msg-$runId-004" `
    -Gross 200.00 -Withholding 50.00 -Net 140.00

# 5. Base64 malformado (Cuarentena -> DLQ_QUARANTINED)
$env5 = New-PubSubEnvelope -Base64Data "!!!NoEsBase64Valido!!!" -MessageId "msg-$runId-005" -PublishTime $isoNow

$rows = @()
$rows += Invoke-Push -Label "01. Pago Valido (VertexGovernor)" -Body $env1 -ExpectedStatus "SUCCEEDED"
$rows += Invoke-Push -Label "02. Reenvio Mismo OpId (Idempotencia)" -Body $env2 -ExpectedStatus "IDEMPOTENT"
$rows += Invoke-Push -Label "03. Entidad Prohibida (Pre-filtro)" -Body $env3 -ExpectedStatus "REJECTED"
$rows += Invoke-Push -Label "04. Invariante Monetaria Rota" -Body $env4 -ExpectedStatus "REJECTED"
$rows += Invoke-Push -Label "05. Base64 Malformado (DLQ)" -Body $env5 -ExpectedStatus "DLQ_QUARANTINED"

$summary = $rows | Format-Table -AutoSize | Out-String -Width 260
Write-Trace ""
Write-Trace "=== RESUMEN WORKER ==="
Write-Trace $summary

$summary | Out-File -FilePath $SummaryFile -Encoding utf8

if ($fail -gt 0) {
    Write-Trace ("=== VERIFICACION WORKER FAIL ({0} fallos) ===" -f $fail)
    exit 1
}

Write-Trace "=== VERIFICACION WORKER OK ==="
exit 0
