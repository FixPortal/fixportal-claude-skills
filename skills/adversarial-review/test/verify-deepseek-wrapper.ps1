$ErrorActionPreference = 'Stop'
$wrapper = Join-Path $PSScriptRoot '../deepseek-review.ps1'
if (-not (Test-Path $wrapper)) { throw 'DeepSeek wrapper is missing' }
$ast = [Management.Automation.Language.Parser]::ParseFile($wrapper, [ref]$null, [ref]$null)
foreach ($name in 'New-DeepseekRequestBody', 'Read-DeepseekResponse', 'Invoke-DeepseekCompletion') {
    $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    if (-not $definition) { throw "Missing tested boundary $name" }
    Invoke-Expression $definition.Extent.Text
}
$body = New-DeepseekRequestBody 'any-future-model-id' 'prompt' | ConvertFrom-Json
if ($body.model -cne 'any-future-model-id' -or $body.messages.Count -ne 1 -or $body.PSObject.Properties.Name -contains 'tools') { throw 'Request must pass the model id through verbatim, with one message and no tools' }
$good = [pscustomobject]@{ model = 'm'; choices = @([pscustomobject]@{ finish_reason = 'stop'; message = [pscustomobject]@{ content = 'F1: AGREE' } }) }
if ((Read-DeepseekResponse $good 'm') -ne 'F1: AGREE') { throw 'Good response was lost' }
foreach ($bad in @(
        [pscustomobject]@{ model = 'other'; choices = $good.choices },
        [pscustomobject]@{ model = 'm'; choices = @([pscustomobject]@{ finish_reason = 'length'; message = [pscustomobject]@{ content = 'x' } }) },
        [pscustomobject]@{ model = 'm'; choices = @([pscustomobject]@{ finish_reason = 'stop'; message = [pscustomobject]@{ content = ' ' } }) }
    )) {
    $rejected = $false
    try { $null = Read-DeepseekResponse $bad 'm' } catch { $rejected = $true }
    if (-not $rejected) { throw 'Wrong-model, truncated, or empty output was accepted' }
}

# A loopback endpoint sends the headers, then withholds the body for up to 20s against a 3s deadline.
. (Join-Path $PSScriptRoot 'fixtures' 'loopback-endpoint.ps1')
$endpoint = Start-LoopbackEndpoint @('stall')
$state = $endpoint.State
$failure = $null
try {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $requestBody = [Text.Encoding]::UTF8.GetBytes((New-DeepseekRequestBody 'deepseek-test' 'prompt'))
    try { $null = Invoke-DeepseekCompletion "$($endpoint.BaseUri)/chat/completions" 'fake-deepseek-key-offline-test' $requestBody ([DateTime]::UtcNow.AddSeconds(3)) } catch { $failure = $_.Exception.Message }
    $seconds = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
} finally {
    Stop-LoopbackEndpoint $endpoint
}
if (-not $failure -or $seconds -gt 10) { throw "A stalled body must fail at the 3s deadline, but the call took $($seconds)s (failure: $failure; server: $($state.Error))" }
if ($state.Requests -ne 1 -or $failure -notmatch 'no HTTP response\) after 1 attempt') { throw "A stalled body must fail as no HTTP response after 1 attempt (requests: $($state.Requests); failure: $failure)" }

# An error status decides the retry even when its body is cut short; a cut-short 200 is still a transport failure.
foreach ($cut in @(@{ Actions = @('cut400', 'ok'); Requests = 1 }, @{ Actions = @('cut200', 'ok'); Requests = 2 })) {
    $endpoint = Start-LoopbackEndpoint $cut.Actions
    $result = $null
    $failure = $null
    try {
        try { $result = Invoke-DeepseekCompletion "$($endpoint.BaseUri)/chat/completions" 'fake-deepseek-key-offline-test' $requestBody ([DateTime]::UtcNow.AddSeconds(60)) } catch { $failure = $_.Exception.Message }
    } finally {
        Stop-LoopbackEndpoint $endpoint
    }
    $outcomeOk = if ($cut.Requests -eq 1) { $failure -match 'HTTP 400\) after 1 attempt' } else { $result -and -not $failure }
    if ($endpoint.State.Requests -ne $cut.Requests -or -not $outcomeOk) { throw "$($cut.Actions[0]): expected $($cut.Requests) request(s), got $($endpoint.State.Requests) (failure: $failure)" }
}
$manifest = Get-Content (Join-Path $PSScriptRoot '../reviewers.json') -Raw | ConvertFrom-Json
$seat = @($manifest.reviewers | Where-Object id -eq 'D')
if ($seat.Count -ne 1 -or $seat[0].supplemental -or $seat[0].vendor -ne 'deepseek' -or $seat[0].repoAccess -or $seat[0].wrapper -ne 'deepseek' -or $seat[0].select.vendor -ne 'deepseek' -or $seat[0].select.tier -ne 'frontier') { throw 'DeepSeek must be a counted, repo-blind seat selecting the frontier tier' }
if (($manifest.roles | ConvertTo-Json -Depth 8) -match 'deepseek') { throw 'DeepSeek must not enter judging or verification' }
if (@($manifest.reviewers | Where-Object { $_.id -eq 'K' }).Count) { throw 'Kimi must stay retired to alternates' }
$registryPath = Join-Path $PSScriptRoot '../../model-registry/registry.json'
if (Test-Path -LiteralPath $registryPath) {
    $entry = (Get-Content $registryPath -Raw | ConvertFrom-Json).models.'deepseek-v4-pro'
    if ($entry.vendor -ne 'deepseek' -or $entry.tier -ne 'frontier') { throw 'Registry entry must exist and be triaged frontier' }
} else {
    Write-Host 'SKIP: model-registry not present in this tree - the frontier-triaged registry entry is not asserted'
}
'DeepSeek contracts passed: verbatim model pass-through, response-model/finish/empty checks, stalled body bounded by the deadline, counted repo-blind seat, no judge/verifier role, frontier-triaged registry entry.'
