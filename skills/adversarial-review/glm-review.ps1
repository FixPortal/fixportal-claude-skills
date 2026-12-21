#Requires -Version 7
<#
.SYNOPSIS
    z.AI (GLM) reviewer for the adversarial-review skill (metered Chat Completions API).
.DESCRIPTION
    Hermetic by construction: a single HTTPS call with every input inlined into the user
    message. No CLI, no tools, no repository access, no working-directory surface. Phase 1
    (-DiffPath) and Phase 2 (-DiffPath + -FindingsPath) are supported; -ContextPath supplies
    repo files as read-only background because this reviewer is repo-blind.
.NOTES
    PREFLIGHT_COMMAND: pwsh -NoProfile -File ~/.agents/skills/adversarial-review/glm-review.ps1 -Preflight -Model glm-5.3
    PREFLIGHT_SUCCESS: exit 0 and stdout is GLM_PREFLIGHT_OK (authenticated model response from the requested model).
    Windows credential: Read-Host 'z.AI API key' -AsSecureString | Export-Clixml -LiteralPath "$env:LOCALAPPDATA/YourOrg/glm-trial/zai-api-key.clixml"
    The model id is passed through verbatim and the response's own model field must equal it.
    Metered: drawn from the account's token bundle or balance. Error code 1113 means neither
    covers the requested model (observed 2026-11-30 for glm-5.4 and glm-5.3-flash).
#>
[CmdletBinding(DefaultParameterSetName='Review')]
param(
    [Parameter(Mandatory, ParameterSetName='Review')][string] $Instruction,
    [Parameter(Mandatory, ParameterSetName='Review')][string] $DiffPath,
    [string] $FindingsPath,
    [string[]] $ContextPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $Model,
    [string] $Effort,
    [string] $OutPath,
    [string] $UsageSidecarPath,
    [Parameter(Mandatory, ParameterSetName='Preflight')][switch] $Preflight,
    [ValidateRange(30,2700)][int] $TimeoutSeconds = 2400
)
$ErrorActionPreference = 'Stop'
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$BaseUrl = 'https://api.z.ai/api/paas/v4'

function ConvertTo-GlmReasoningEffort([string]$Effort) {
    # GLM-5.3 accepts only low|high|max, and an omitted reasoning_effort means max.
    switch -Regex ($Effort) {
        '^(low|minimal)$' { 'low'; break }
        '^(max|xhigh)$' { 'max'; break }
        default { 'high' }
    }
}

function New-GlmRequestBody([string]$Model, [string]$Prompt, [string]$Effort) {
    # shortcut: max_tokens covers thinking as well as the answer; raise it if a large diff returns finish_reason "length".
    @{ model = $Model; messages = @(@{ role = 'user'; content = $Prompt }); reasoning_effort = (ConvertTo-GlmReasoningEffort $Effort); max_tokens = 128000; stream = $false } |
        ConvertTo-Json -Depth 6 -Compress
}

function Invoke-GlmCompletion([string]$Uri, [string]$Key, [byte[]]$Body, [DateTime]$Deadline) {
    $maxAttempts = 3
    # Invoke-RestMethod -TimeoutSec bounds only the headers, so a stalled body would run past the deadline.
    $client = [Net.Http.HttpClient]::new()
    $client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
    try {
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            $status = $null
            $text = $null
            $budget = [TimeSpan]::FromSeconds([Math]::Max(1, ($Deadline - [DateTime]::UtcNow).TotalSeconds))
            $cts = [Threading.CancellationTokenSource]::new($budget)
            try {
                $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, $Uri)
                $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $Key)
                $request.Content = [Net.Http.ByteArrayContent]::new($Body)
                $request.Content.Headers.ContentType = [Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json; charset=utf-8')
                $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token).GetAwaiter().GetResult()
                $status = [int]$response.StatusCode
                $text = $response.Content.ReadAsStringAsync($cts.Token).GetAwaiter().GetResult()
                $detail = "Response status code does not indicate success: $status ($($response.ReasonPhrase)). $text"
            } catch {
                # An error status still decides the retry; a 2xx whose body never completed is a transport failure.
                if ($status -ge 200 -and $status -lt 300) { $status = $null }
                $detail = $cts.IsCancellationRequested ? "no complete response within the remaining $([int]$budget.TotalSeconds)s budget" : $_.Exception.GetBaseException().Message
            } finally {
                $cts.Dispose()
            }
            if ($status -ge 200 -and $status -lt 300) { return $text | ConvertFrom-Json }
            $detail = $detail.Replace($Key, '[REDACTED]')
            $backoff = [Math]::Pow(2, $attempt) + (Get-Random -Minimum 0.0 -Maximum 1.0)
            if ($attempt -eq $maxAttempts -or -not (Test-GlmRetry $status $detail) -or ([DateTime]::UtcNow.AddSeconds($backoff + 30) -gt $Deadline)) {
                throw "GLM API call failed ($($null -eq $status ? 'no HTTP response' : "HTTP $status")) after $attempt attempt(s): $detail"
            }
            Start-Sleep -Seconds $backoff
        }
    } finally {
        $client.Dispose()
    }
}

function Write-GlmUsageSidecar($Response, [string]$Model, [string]$Path) {
    # Priced at the registry list rate, an upper bound: a prepaid bundle and cache hits cost less.
    $in = [long]$Response.usage.prompt_tokens
    $out = [long]$Response.usage.completion_tokens
    $cost = Get-RegistryCost $Model $in $out
    @{ vendor = 'zai'; model = $Model; inputTokens = $in; outputTokens = $out; costUsd = ($cost ?? 0.0); costUnknown = ($null -eq $cost); costEstimated = ($null -ne $cost); billingRoute = 'api' } |
        ConvertTo-Json -Compress | Set-Content -LiteralPath $Path -Encoding utf8 -NoNewline
}

function Read-GlmResponse($Response, [string]$Model) {
    if ($Response.model -cne $Model) { throw "GLM response model '$($Response.model)' differs from the requested '$Model'." }
    $choice = @($Response.choices)[0]
    if ($null -eq $choice -or $choice.finish_reason -ne 'stop') { throw "GLM did not return a complete response (finish_reason: $($choice.finish_reason))." }
    if ([string]::IsNullOrWhiteSpace($choice.message.content)) { throw 'GLM returned an empty response.' }
    $choice.message.content
}

function Test-GlmRetry($Status, [string]$Detail) {
    if ($Detail -match '"code"\s*:\s*"1113"') { return $false }
    $null -eq $Status -or @(408, 429, 500, 502, 503, 504) -contains $Status
}

function Get-RegistryCost([string]$Model, [long]$InTok, [long]$OutTok) {
    $registryPath = Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'model-registry') 'registry.json'
    $priceHelper = Join-Path (Split-Path $registryPath -Parent) 'price.ps1'
    if (-not (Test-Path -LiteralPath $registryPath) -or -not (Test-Path -LiteralPath $priceHelper)) { return $null }
    . $priceHelper
    try {
        $registry = Get-Content -LiteralPath $registryPath -Raw | ConvertFrom-Json -AsHashtable
        if (-not $registry.models.ContainsKey($Model)) { return $null }
        $on = $env:MODEL_REGISTRY_EFFECTIVE_DATE ?? (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
        $cost = Get-ModelRegistryCost -Facts $registry.models[$Model] -InputTokens $InTok -OutputTokens $OutTok -Channel api -On $on
    } catch { return $null }
    if ($null -ne $cost) { [Math]::Round($cost, 8) }
}

function Read-InputFile([string]$Path, [string]$Label) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "$Label not found: $Path" }
    Get-Content -LiteralPath $Path -Raw
}

if ($MyInvocation.InvocationName -eq '.') { return }
if (-not $IsWindows) { throw 'GLM credential uses Windows DPAPI; configure this reviewer only on its Windows host.' }

$prompt = if ($Preflight) { 'Reply exactly GLM_PREFLIGHT_OK.' } else {
    $parts = @($Instruction)
    if (-not $FindingsPath) {
        $parts += 'STYLE REQUIREMENT: Terse output only. No preamble, no summary, no closing remarks. Per finding: severity + location + one-sentence description + one-sentence fix. Skip any finding you cannot substantiate from the diff.'
    }
    $parts += @('--- DIFF UNDER REVIEW ---', (Read-InputFile $DiffPath 'Diff file'))
    if ($FindingsPath) { $parts += @('--- POOLED FINDINGS (attribution removed) ---', (Read-InputFile $FindingsPath 'Findings file')) }
    foreach ($path in @($ContextPath | ForEach-Object { $_ -split ';' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $parts += @("--- CONTEXT: $path (background, not under review; raise no findings against it) ---", (Read-InputFile $path 'Context file'))
    }
    $parts -join "`n`n"
}

$credentialPath = Join-Path $env:LOCALAPPDATA 'YourOrg/glm-trial/zai-api-key.clixml'
$secureKey = Import-Clixml -LiteralPath $credentialPath
if ($secureKey -isnot [Security.SecureString]) { throw 'Expected a DPAPI-encrypted SecureString credential.' }
$key = [Net.NetworkCredential]::new('', $secureKey).Password
if ([string]::IsNullOrWhiteSpace($key)) { throw 'Empty GLM credential.' }

try {
    $effortForRequest = if ($Preflight) { 'low' } else { $Effort }
    $body = [Text.Encoding]::UTF8.GetBytes((New-GlmRequestBody $Model $prompt $effortForRequest))
    # TimeoutSeconds is a TOTAL budget across attempts, so the wrapper fails on its own before the driver's
    # 2700s round ceiling instead of letting three full-length attempts run past it.
    $response = Invoke-GlmCompletion "$BaseUrl/chat/completions" $key $body ([DateTime]::UtcNow.AddSeconds($TimeoutSeconds))
    $text = Read-GlmResponse $response $Model
    if ($Preflight) {
        # GLM echoes the prompt's closing full stop ("GLM_PREFLIGHT_OK."), observed 2026-10-07.
        if (($text.Trim() -replace '\.$', '') -ne 'GLM_PREFLIGHT_OK') { throw "Unexpected GLM preflight response: $($text.Trim())" }
        'GLM_PREFLIGHT_OK'
        return
    }
    if ($UsageSidecarPath) { Write-GlmUsageSidecar $response $Model $UsageSidecarPath }
    if ($OutPath) { Set-Content -LiteralPath $OutPath -Value $text.TrimEnd() -Encoding utf8 } else { $text.TrimEnd() }
} finally {
    $key = $null
    $secureKey.Dispose()
}
