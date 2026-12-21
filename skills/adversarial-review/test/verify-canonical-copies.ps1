#Requires -Version 7
# canonical-copies.ps1 names the files of a repository that are byte-identical copies of an asset
# on the canonical repository's default branch, and run-review.ps1 leaves those out of the diff.
# A copy is reviewed once, in its source repository, not again in every repository that carries it.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'fixtures' 'preflight-fixture.ps1')
# This mirror does not publish the run-tests skill, so the cleanup guard ships beside this test.
$ownedDelete = Join-Path $PSScriptRoot 'Remove-OwnedTempTree.ps1'
if (-not (Test-Path -LiteralPath $ownedDelete)) { throw "test/Remove-OwnedTempTree.ps1 is missing; this suite deletes nothing without it" }
. $ownedDelete
$owned = [System.Collections.Generic.List[string]]::new()
$skillDir = Split-Path -Parent $PSScriptRoot
$helper = Join-Path $skillDir 'canonical-copies.ps1'
$spine = Join-Path $skillDir 'run-review.ps1'
$manifest = Join-Path $PSScriptRoot 'fixtures' 'pinned-reviewers.json'
$root = Join-Path ([IO.Path]::GetTempPath()) ('ar-canonical-copies-' + [Guid]::NewGuid().ToString('N'))

function Invoke-Git([string] $Repo, [string[]] $Arguments) {
    $output = @(& git -C $Repo -c user.email=t@t -c user.name=t -c core.autocrlf=false @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "fixture git $($Arguments -join ' ') failed: $($output -join ' ')" }
    $output
}
function Write-File([string] $Repo, [string] $File, [string] $Text) {
    $path = Join-Path $Repo $File
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, $Text)
}
function Commit-All([string] $Repo, [string] $Message) {
    $null = Invoke-Git $Repo @('add', '-A')
    $null = Invoke-Git $Repo @('commit', '-qm', $Message)
}
function New-Repo([string] $Name, [string] $Origin) {
    $path = Join-Path $root $Name
    New-Item -ItemType Directory -Path $path | Out-Null
    $null = Invoke-Git $path @('init', '-q', '-b', 'main')
    if ($Origin) { $null = Invoke-Git $path @('remote', 'add', 'origin', $Origin) }
    $path
}
function Write-Manifest([string] $Repo, [string] $Canonical, [object[]] $Assets) {
    $json = [ordered]@{ schema = 1; canonical = @{ repository = $Canonical }; assets = @($Assets | ForEach-Object { @{ path = $_[0]; sha256 = 'unused'; verbatim = $_[1] } }) } | ConvertTo-Json -Depth 5
    Write-File $Repo '.github/canonical-assets.json' $json
}
function Get-Copies([string] $Repo, [string[]] $Extra) {
    $output = @(& pwsh -NoProfile -File $helper -RepoPath $Repo @Extra 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "canonical-copies.ps1 exited $LASTEXITCODE`n$($output -join "`n")" }
    @($output | ForEach-Object { "$_" } | Where-Object { $_ } | Sort-Object)
}
function Assert-Copies([string] $Case, [string[]] $Actual, [string[]] $Expected) {
    if (($Actual -join '|') -cne (@($Expected | Sort-Object) -join '|')) { throw "${Case}: expected [$($Expected -join ', ')], got [$($Actual -join ', ')]" }
}

try {
    New-Item -ItemType Directory -Path $root | Out-Null
    $owned.Add($root)

    # The canonical repository: two released versions of one asset on its default branch, and a
    # third that exists only on an unmerged branch.
    $canon = New-Repo 'canon' 'https://example.invalid/Acme/canon.git'
    Write-File $canon 'assets/check.py' "print('v1')`n"
    Write-File $canon 'assets/gate.yml' "name: gate`n"
    Commit-All $canon 'v1'
    Write-File $canon 'assets/check.py' "print('v2')`n"
    Commit-All $canon 'v2'
    $null = Invoke-Git $canon @('switch', '-qc', 'unmerged')
    Write-File $canon 'assets/check.py' "print('unmerged')`n"
    Commit-All $canon 'unmerged work'
    $null = Invoke-Git $canon @('switch', '-q', '-')

    # A consumer: a stale copy, a locally edited copy, a non-verbatim template, a copy of the
    # unmerged version, and a file of its own.
    $consumer = New-Repo 'consumer' 'https://example.invalid/Acme/consumer.git'
    Write-File $consumer '.github/scripts/check.py' "print('v1')`n"
    Write-File $consumer '.github/scripts/edited.py' "print('v2')  # local tweak`n"
    Write-File $consumer '.github/workflows/gate.yml' "name: gate`n"
    Write-File $consumer '.github/scripts/ahead.py' "print('unmerged')`n"
    Write-File $consumer 'src/app.py' "print('app')`n"
    Write-Manifest $consumer 'Acme/canon' @(
        @('.github/scripts/check.py', $true), @('.github/scripts/edited.py', $true),
        @('.github/workflows/gate.yml', $false), @('.github/scripts/ahead.py', $true), @('.github/scripts/absent.py', $true))
    Commit-All $consumer 'adopt canonical assets'

    Assert-Copies 'only a verbatim asset whose content is on the canonical default branch is a copy' `
        (Get-Copies $consumer @('-Commit', 'HEAD', '-CanonicalRepo', $canon)) @('.github/scripts/check.py')

    # Working-tree mode reads the file on disk, so an uncommitted local edit stops it being a copy.
    Assert-Copies 'working-tree mode sees the committed copy' (Get-Copies $consumer @('-CanonicalRepo', $canon)) @('.github/scripts/check.py')
    Write-File $consumer '.github/scripts/check.py' "print('v1')  # uncommitted`n"
    Assert-Copies 'an uncommitted edit is not a copy' (Get-Copies $consumer @('-CanonicalRepo', $canon)) @()
    Assert-Copies 'the committed tree is unaffected by that edit' (Get-Copies $consumer @('-Commit', 'HEAD', '-CanonicalRepo', $canon)) @('.github/scripts/check.py')
    $null = Invoke-Git $consumer @('checkout', '-q', '--', '.github/scripts/check.py')

    # The fixture has no origin/HEAD. The default branch is then main or master, never whatever
    # the canonical checkout has checked out: here a branch whose content never merged.
    $null = Invoke-Git $canon @('switch', '-q', 'unmerged')
    Assert-Copies 'a canonical checkout left on an unmerged branch still proves against main' `
        (Get-Copies $consumer @('-Commit', 'HEAD', '-CanonicalRepo', $canon)) @('.github/scripts/check.py')
    $null = Invoke-Git $canon @('branch', '-m', 'main', 'trunk')
    Assert-Copies 'with no origin/HEAD, main or master no branch is provably canonical' `
        (Get-Copies $consumer @('-Commit', 'HEAD', '-CanonicalRepo', $canon)) @()
    $null = Invoke-Git $canon @('update-ref', 'refs/remotes/origin/trunk', 'trunk')
    $null = Invoke-Git $canon @('symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/trunk')
    Assert-Copies 'origin/HEAD names the default branch' `
        (Get-Copies $consumer @('-Commit', 'HEAD', '-CanonicalRepo', $canon)) @('.github/scripts/check.py')
    $null = Invoke-Git $canon @('symbolic-ref', '--delete', 'refs/remotes/origin/HEAD')
    $null = Invoke-Git $canon @('update-ref', '-d', 'refs/remotes/origin/trunk')
    $null = Invoke-Git $canon @('branch', '-m', 'trunk', 'main')
    $null = Invoke-Git $canon @('switch', '-q', 'main')

    # The canonical repository reviews its own assets: nothing is a copy there.
    Write-File $canon '.github/scripts/check.py' "print('v2')`n"
    Write-Manifest $canon 'Acme/canon' @(, @('.github/scripts/check.py', $true))
    Commit-All $canon 'self-hosted copy'
    Assert-Copies 'the canonical repository has no copies of itself' (Get-Copies $canon @('-Commit', 'HEAD', '-CanonicalRepo', $canon)) @()

    # A checkout that is not the repository the manifest names proves nothing.
    $impostor = New-Repo 'impostor' 'https://example.invalid/Acme/other.git'
    Write-File $impostor 'assets/check.py' "print('v1')`n"
    Commit-All $impostor 'same bytes, wrong repository'
    Assert-Copies 'a checkout of another repository is not canonical' (Get-Copies $consumer @('-Commit', 'HEAD', '-CanonicalRepo', $impostor)) @()

    $plain = New-Repo 'plain' 'https://example.invalid/Acme/plain.git'
    Write-File $plain 'src/app.py' "print('v1')`n"
    Commit-All $plain 'no manifest'
    Assert-Copies 'a repository with no manifest has no copies' (Get-Copies $plain @('-Commit', 'HEAD', '-CanonicalRepo', $canon)) @()

    # The driver: a range whose only change is a canonical copy leaves nothing to review.
    Write-File $consumer '.github/scripts/check.py' "print('v2')`n"
    Commit-All $consumer 're-sync the canonical asset'
    $workA = Join-Path $root 'work-a'
    New-Item -ItemType Directory -Path $workA | Out-Null
    Write-PreflightFixture -Dir $workA -ManifestPath $manifest
    $output = & pwsh -NoProfile -File $spine -Target 'HEAD~1..HEAD' -RepoPath $consumer -ManifestPath $manifest -WorkDir $workA -CanonicalRepo $canon 2>&1 | Out-String
    if ($LASTEXITCODE -ne 3) { throw "a range holding only a canonical copy must exit 3 (nothing to review), got $LASTEXITCODE`n$output" }
    if ($output -notmatch 'canonical cop' -or $output -notmatch [regex]::Escape('.github/scripts/check.py')) { throw "the exit must name the excluded canonical copy`n$output" }

    # -IncludeCanonicalCopies reviews it anyway: the same range now has a diff, so the run reaches
    # the run-identity check (exit 5 on the planted foreign status.json) instead of exit 3.
    $workB = Join-Path $root 'work-b'
    New-Item -ItemType Directory -Path $workB | Out-Null
    Write-PreflightFixture -Dir $workB -ManifestPath $manifest
    '{"runIdentity":"different-run"}' | Set-Content -LiteralPath (Join-Path $workB 'status.json') -Encoding utf8
    $output = & pwsh -NoProfile -File $spine -Target 'HEAD~1..HEAD' -RepoPath $consumer -ManifestPath $manifest -WorkDir $workB -CanonicalRepo $canon -IncludeCanonicalCopies 2>&1 | Out-String
    if ($LASTEXITCODE -ne 5) { throw "-IncludeCanonicalCopies must keep the copy in the diff (expected the exit-5 identity check), got $LASTEXITCODE`n$output" }

    # A PR target, offline: a gh stub first on PATH serves that same change as the PR diff and the
    # consumer's HEAD as the PR head. Both work dirs plant a foreign status.json, so a copy left in
    # the diff stops at the exit-5 identity check instead of reaching a reviewer.
    $bin = Join-Path $root 'bin'
    New-Item -ItemType Directory -Path $bin | Out-Null
    $prDiff = Join-Path $root 'pr.diff'
    [IO.File]::WriteAllText($prDiff, ((Invoke-Git $consumer @('diff', 'HEAD~1', 'HEAD')) -join "`n") + "`n")
    $prHead = "$(Invoke-Git $consumer @('rev-parse', 'HEAD'))".Trim()
    Set-Content -LiteralPath (Join-Path $bin 'gh.ps1') -Value "if (`$args[1] -eq 'diff') { Get-Content -LiteralPath '$prDiff' } else { '$prHead' }; exit 0"
    $savedPath = $env:PATH
    $env:PATH = $bin + [IO.Path]::PathSeparator + $env:PATH
    try {
        $workC = Join-Path $root 'work-c'
        New-Item -ItemType Directory -Path $workC | Out-Null
        Write-PreflightFixture -Dir $workC -ManifestPath $manifest
        '{"runIdentity":"different-run"}' | Set-Content -LiteralPath (Join-Path $workC 'status.json') -Encoding utf8
        $output = & pwsh -NoProfile -File $spine -Target '7' -RepoPath $consumer -ManifestPath $manifest -WorkDir $workC -CanonicalRepo $canon 2>&1 | Out-String
        if ($LASTEXITCODE -ne 3) { throw "a PR holding only a canonical copy must exit 3 (nothing to review), got $LASTEXITCODE`n$output" }
        if ($output -notmatch 'canonical cop' -or $output -notmatch [regex]::Escape('.github/scripts/check.py')) { throw "the PR exit must name the excluded canonical copy`n$output" }

        $workD = Join-Path $root 'work-d'
        New-Item -ItemType Directory -Path $workD | Out-Null
        Write-PreflightFixture -Dir $workD -ManifestPath $manifest
        '{"runIdentity":"different-run"}' | Set-Content -LiteralPath (Join-Path $workD 'status.json') -Encoding utf8
        $output = & pwsh -NoProfile -File $spine -Target '7' -RepoPath $consumer -ManifestPath $manifest -WorkDir $workD -CanonicalRepo $canon -IncludeCanonicalCopies 2>&1 | Out-String
        if ($LASTEXITCODE -ne 5) { throw "-IncludeCanonicalCopies must keep the copy in a PR diff (expected the exit-5 identity check), got $LASTEXITCODE`n$output" }
    }
    finally { $env:PATH = $savedPath }

    'canonical-copies OK - copies proven against the canonical default branch; the driver excludes them from range and PR targets unless told otherwise'
}
finally {
    foreach ($dir in $owned) { Remove-OwnedTempTree -Path $dir }
}
