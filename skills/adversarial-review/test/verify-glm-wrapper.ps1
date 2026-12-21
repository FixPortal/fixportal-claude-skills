$ErrorActionPreference = 'Stop'
$wrapper = Join-Path $PSScriptRoot '../glm-review.ps1'
if (-not (Test-Path $wrapper)) { throw 'GLM wrapper is missing' }
$ast = [Management.Automation.Language.Parser]::ParseFile($wrapper, [ref]$null, [ref]$null)
foreach ($name in 'ConvertTo-GlmReasoningEffort', 'New-GlmRequestBody', 'Read-GlmResponse', 'Test-GlmRetry', 'Invoke-GlmCompletion', 'Write-GlmUsageSidecar') {
    $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    if (-not $definition) { throw "Missing tested boundary $name" }
    Invoke-Expression $definition.Extent.Text
}
$body = New-GlmRequestBody 'any-future-model-id' 'prompt' | ConvertFrom-Json
if ($body.model -cne 'any-future-model-id' -or $body.messages.Count -ne 1 -or $body.PSObject.Properties.Name -contains 'tools') { throw 'Request must pass the model id through verbatim, with one message and no tools' }
$good = [pscustomobject]@{ model = 'm'; choices = @([pscustomobject]@{ finish_reason = 'stop'; message = [pscustomobject]@{ content = 'F1: AGREE' } }) }
if ((Read-GlmResponse $good 'm') -ne 'F1: AGREE') { throw 'Good response was lost' }
foreach ($bad in @(
        [pscustomobject]@{ model = 'other'; choices = $good.choices },
        [pscustomobject]@{ model = 'm'; choices = @([pscustomobject]@{ finish_reason = 'length'; message = [pscustomobject]@{ content = 'x' } }) },
        [pscustomobject]@{ model = 'm'; choices = @([pscustomobject]@{ finish_reason = 'stop'; message = [pscustomobject]@{ content = ' ' } }) }
    )) {
    $rejected = $false
    try { $null = Read-GlmResponse $bad 'm' } catch { $rejected = $true }
    if (-not $rejected) { throw 'Wrong-model, truncated, or empty output was accepted' }
}
# An empty or expired bundle answers 429 code 1113; retrying it only delays the failure.
if (Test-GlmRetry 429 '{"error":{"code":"1113","message":"Insufficient balance or no resource package. Please recharge."}}') { throw 'An exhausted balance must not be retried' }
if (-not (Test-GlmRetry 429 '{"error":{"code":"1302","message":"rate limit"}}')) { throw 'A rate limit must be retried' }
if (-not (Test-GlmRetry $null '')) { throw 'A dropped connection must be retried' }
if (Test-GlmRetry 401 '') { throw 'An auth failure must not be retried' }

# The driver forwards a seat's effort only to wrappers that declare -Effort; an omitted reasoning_effort means max.
if ($ast.ParamBlock.Parameters.Name.VariablePath.UserPath -notcontains 'Effort') { throw 'The wrapper must declare -Effort, or the driver drops the seat effort' }
foreach ($case in @(@('low', 'low'), @('medium', 'high'), @('high', 'high'), @('xhigh', 'max'), @('max', 'max'), @('', 'high'))) {
    $sent = (New-GlmRequestBody 'm' 'p' $case[0] | ConvertFrom-Json).reasoning_effort
    if ($sent -cne $case[1]) { throw "Effort '$($case[0])' must send reasoning_effort '$($case[1])', sent '$sent'" }
}

# Offline orchestration harness: a scripted loopback endpoint per case.
. (Join-Path $PSScriptRoot 'fixtures' 'loopback-endpoint.ps1')
function Invoke-GlmCase([string[]]$Actions, [int]$DeadlineSeconds) {
    $endpoint = Start-LoopbackEndpoint $Actions
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $result = $null
        $failure = $null
        try { $result = Invoke-GlmCompletion "$($endpoint.BaseUri)/chat/completions" $fakeKey $requestBody ([DateTime]::UtcNow.AddSeconds($DeadlineSeconds)) } catch { $failure = $_.Exception.Message }
        [pscustomobject]@{ Result = $result; Failure = $failure; Seconds = [Math]::Round($clock.Elapsed.TotalSeconds, 1); Requests = $endpoint.State.Requests; Authorization = $endpoint.State.Authorization; Body = $endpoint.State.Body; ServerError = $endpoint.State.Error }
    } finally {
        Stop-LoopbackEndpoint $endpoint
    }
}

$fakeKey = 'fake-glm-key-offline-test'
$requestBody = [Text.Encoding]::UTF8.GetBytes((New-GlmRequestBody 'glm-test' 'prompt' 'high'))

$retried = Invoke-GlmCase @('busy', 'ok') 60
if ($retried.Failure -or $retried.Requests -ne 2) { throw "A 503 then 200 must succeed on attempt 2 (requests: $($retried.Requests); failure: $($retried.Failure); server: $($retried.ServerError))" }
if ((Read-GlmResponse $retried.Result 'glm-test') -ne 'F1: AGREE') { throw 'The retried response was lost' }
if ($retried.Authorization -cne "Bearer $fakeKey" -or ($retried.Body | ConvertFrom-Json).reasoning_effort -cne 'high') { throw 'The request must carry the bearer key and the seat effort' }

$denied = Invoke-GlmCase @('denied', 'ok') 60
if ($denied.Requests -ne 1 -or $denied.Failure -notmatch 'HTTP 401\) after 1 attempt') { throw "A 401 must fail on the first attempt without retry (requests: $($denied.Requests); failure: $($denied.Failure))" }
if ($denied.Failure.Contains($fakeKey) -or -not $denied.Failure.Contains('[REDACTED]')) { throw "The terminal error must redact the key: $($denied.Failure)" }

# An error status decides the retry even when its body is cut short; a cut-short 200 is still a transport failure.
$cutError = Invoke-GlmCase @('cut400', 'ok') 60
if ($cutError.Requests -ne 1 -or $cutError.Failure -notmatch 'HTTP 400\) after 1 attempt') { throw "A 400 with a truncated body must fail on the first attempt as HTTP 400 (requests: $($cutError.Requests); failure: $($cutError.Failure))" }
$cutOk = Invoke-GlmCase @('cut200', 'ok') 60
if ($cutOk.Failure -or $cutOk.Requests -ne 2 -or -not $cutOk.Result) { throw "A 200 with a truncated body must be retried (requests: $($cutOk.Requests); failure: $($cutOk.Failure))" }

# The endpoint sends headers, then holds the body for 20s against a 3s deadline.
$stalled = Invoke-GlmCase @('stall') 3
if (-not $stalled.Failure -or $stalled.Seconds -gt 10) { throw "A stalled body must fail at the 3s deadline, but the call took $($stalled.Seconds)s (failure: $($stalled.Failure))" }
if ($stalled.Requests -ne 1 -or $stalled.Failure -notmatch 'no HTTP response') { throw "A stalled body must fail as no HTTP response after 1 attempt (requests: $($stalled.Requests); failure: $($stalled.Failure))" }

function Get-RegistryCost { 0.25 }
$sidecar = New-TemporaryFile
try {
    Write-GlmUsageSidecar $retried.Result 'glm-test' $sidecar.FullName
    $usageText = Get-Content -LiteralPath $sidecar.FullName -Raw
    $usage = $usageText | ConvertFrom-Json
    if ($usage.vendor -cne 'zai' -or $usage.model -cne 'glm-test' -or $usage.inputTokens -ne 11 -or $usage.outputTokens -ne 7 -or $usage.costUsd -ne 0.25 -or $usage.costUnknown -or -not $usage.costEstimated -or $usage.billingRoute -cne 'api') { throw "The usage sidecar is wrong: $usageText" }
} finally {
    Remove-Item -LiteralPath $sidecar.FullName -Force
}

$manifest = Get-Content (Join-Path $PSScriptRoot '../reviewers.json') -Raw | ConvertFrom-Json
$seat = @($manifest.reviewers | Where-Object id -eq 'Z')
if ($seat.Count -ne 1 -or $seat[0].supplemental -or $seat[0].expiresAt -or $seat[0].vendor -ne 'zai' -or $seat[0].wrapper -ne 'glm' -or $seat[0].repoAccess -or $seat[0].fallbackWrapper -or $seat[0].select.channel -ne 'api') { throw 'GLM must be a counted, repo-blind, API-channel, registry-selected seat without a fallback wrapper' }
# Public mirror: the seat carries a literal `model` BESIDE its `select` as the registry-absent
# fallback (run-review.ps1 Resolve-SeatModel), pinned to the id the registry resolved when this
# copy was published. The private copy asserts there is no pin; this mirror needs one.
if ($seat[0].model -cne 'glm-5.3') { throw "GLM literal fallback must be glm-5.3, got '$($seat[0].model)'" }
if (($manifest.roles | ConvertTo-Json -Depth 8) -match 'zai|glm') { throw 'GLM must not enter judging or verification' }
$resolveScript = Join-Path $PSScriptRoot '../../model-registry/resolve.py'
if (Test-Path -LiteralPath $resolveScript) {
    $resolved = @(python $resolveScript --vendor $seat[0].select.vendor --tier $seat[0].select.tier --channel $seat[0].select.channel)
    if (($resolved -join ',') -cne 'glm-5.3') { throw "Seat Z select resolved to '$($resolved -join ',')', not glm-5.3" }
} else {
    Write-Host 'SKIP: model-registry not present in this tree - registry resolution of seat Z not asserted; the literal fallback was checked above'
}
'GLM contracts passed: verbatim model pass-through, effort forwarding, response-model/finish/empty checks, no retry on exhausted balance, retry-then-success, redacted terminal error, stalled body bounded by the deadline, usage sidecar, counted repo-blind API seat with a glm-5.3 fallback.'
