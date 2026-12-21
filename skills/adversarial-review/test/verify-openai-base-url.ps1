#requires -Version 7
$ErrorActionPreference = 'Stop'

# openai-review.ps1 honours OPENAI_BASE_URL (an API-compatible gateway), but the key
# rides the Authorization header on every request: an http:// override must be refused
# BEFORE any request is attempted, never sent in the clear.

$skillDir = Split-Path $PSScriptRoot -Parent
$wrapper = Join-Path $skillDir 'openai-review.ps1'
. (Join-Path $PSScriptRoot 'fixtures' 'loopback-endpoint.ps1')
$root = Join-Path ([IO.Path]::GetTempPath()) ('openai-base-url-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root -Force | Out-Null
$saved = @{ key = $env:OPENAI_API_KEY; url = $env:OPENAI_BASE_URL; obsKey = $env:OBSERVATORY_API_KEY }

try {
    $diff = Join-Path $root 'diff.txt'
    Set-Content $diff '+ fixed'
    $env:OPENAI_API_KEY = 'fixture-key-not-real'
    $env:OBSERVATORY_API_KEY = ''
    # .invalid never resolves, so even a regressed wrapper cannot reach a real host.
    $env:OPENAI_BASE_URL = 'http://example.invalid/v1'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $out = & pwsh -NoProfile -File $wrapper -Instruction 'Review.' -DiffPath $diff -Model 'fixture-model' 2>&1 | Out-String
    $sw.Stop()
    if ($LASTEXITCODE -eq 0 -or $out -notmatch 'https://') {
        throw "a plain-http OPENAI_BASE_URL must be refused naming https://, got exit $LASTEXITCODE`n$out"
    }
    if ($out -match 'attempt \d/\d') { throw "the refusal must come before any request is attempted:`n$out" }

    $source = Get-Content -LiteralPath $wrapper -Raw
    if ($source -notmatch '-Uri "\$openAiBaseUrl/chat/completions"') {
        throw 'the request must be sent to the resolved base URL, not a hard-coded endpoint'
    }

    # A loopback endpoint sends the headers, then withholds the body for up to 20s against a 3s attempt timeout.
    $ast = [Management.Automation.Language.Parser]::ParseFile($wrapper, [ref]$null, [ref]$null)
    $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-OpenAiCompletion' }, $true)
    if (-not $definition) { throw 'Missing tested boundary Invoke-OpenAiCompletion' }
    Invoke-Expression $definition.Extent.Text
    $endpoint = Start-LoopbackEndpoint @('stall')
    $state = $endpoint.State
    $failure = $null
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $requestBody = [Text.Encoding]::UTF8.GetBytes('{"model":"fixture-model","messages":[]}')
        try { $null = Invoke-OpenAiCompletion -Uri "$($endpoint.BaseUri)/chat/completions" -Key 'fixture-key-not-real' -Body $requestBody -AttemptTimeoutSeconds 3 -MaxAttempts 1 } catch { $failure = $_.Exception.Message }
        $seconds = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
    } finally {
        Stop-LoopbackEndpoint $endpoint
    }
    if (-not $failure -or $seconds -gt 10) { throw "A stalled body must fail at the 3s attempt timeout, but the call took $($seconds)s (failure: $failure; server: $($state.Error))" }
    if ($state.Requests -ne 1 -or $failure -notmatch 'no HTTP response\) after 1 attempt') { throw "A stalled body must fail as no HTTP response after 1 attempt (requests: $($state.Requests); failure: $failure)" }
    # An error status decides the retry even when its body is cut short; a cut-short 200 is still a transport failure.
    foreach ($cut in @(@{ Actions = @('cut400', 'ok'); Requests = 1 }, @{ Actions = @('cut200', 'ok'); Requests = 2 })) {
        $endpoint = Start-LoopbackEndpoint $cut.Actions
        $result = $null
        $failure = $null
        try {
            try { $result = Invoke-OpenAiCompletion -Uri "$($endpoint.BaseUri)/chat/completions" -Key 'fixture-key-not-real' -Body $requestBody -AttemptTimeoutSeconds 30 } catch { $failure = $_.Exception.Message }
        } finally {
            Stop-LoopbackEndpoint $endpoint
        }
        $outcomeOk = if ($cut.Requests -eq 1) { $failure -match 'HTTP 400\) after 1 attempt' } else { $result -and -not $failure }
        if ($endpoint.State.Requests -ne $cut.Requests -or -not $outcomeOk) { throw "$($cut.Actions[0]): expected $($cut.Requests) request(s), got $($endpoint.State.Requests) (failure: $failure)" }
    }
    'openai-review.ps1 OK - OPENAI_BASE_URL honoured, plain http refused before any request, stalled body bounded per attempt'
}
finally {
    $env:OPENAI_API_KEY = $saved.key
    $env:OPENAI_BASE_URL = $saved.url
    $env:OBSERVATORY_API_KEY = $saved.obsKey
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
