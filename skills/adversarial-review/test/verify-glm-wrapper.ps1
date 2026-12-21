$ErrorActionPreference = 'Stop'
$wrapper = Join-Path $PSScriptRoot '../glm-review.ps1'
if (-not (Test-Path $wrapper)) { throw 'GLM wrapper is missing' }
$ast = [Management.Automation.Language.Parser]::ParseFile($wrapper, [ref]$null, [ref]$null)
foreach ($name in 'New-GlmRequestBody', 'Read-GlmResponse', 'Test-GlmRetry') {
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
'GLM contracts passed: verbatim model pass-through, response-model/finish/empty checks, no retry on exhausted balance, counted repo-blind API seat with a glm-5.3 fallback.'
