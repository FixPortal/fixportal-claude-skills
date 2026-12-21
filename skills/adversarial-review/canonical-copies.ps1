#Requires -Version 7
<#
.SYNOPSIS
    Lists the files of a repository that are verbatim copies of a canonical asset.

.DESCRIPTION
    scaffold-ci ships controls by copy, so every consuming repository carries the same files.
    Reviewing them in each consumer files the same findings once per repository, none of which can
    be fixed there. A copy is reviewed once, in its source repository.

    A path is printed only when all of these hold:
      - the repository's .github/canonical-assets.json lists it with `verbatim: true`;
      - its content is byte-identical to a blob reachable from the canonical repository's default
        branch (any version: a stale copy is still nothing but canonical content). The default
        branch is origin/HEAD, else a local main, else a local master; with none of them nothing
        is a copy;
      - the canonical checkout's origin is the repository that manifest names;
      - the repository under review is not that canonical repository.
    Anything else prints nothing, so a locally edited asset, a missing canonical checkout or a
    manifest that names another source all leave the file in review.

.PARAMETER Commit
    Read the manifest and the assets from this commit. Omitted: read the working tree, so an
    uncommitted edit to a copy stops it being one.

.PARAMETER CanonicalRepo
    The canonical checkout. Omitted: the repository holding this script.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string] $RepoPath,
    [string] $Commit,
    [string] $CanonicalRepo
)

$ErrorActionPreference = 'Stop'

function Get-OriginSlug([string] $Repo) {
    $url = "$(& git -C $Repo remote get-url origin 2>$null)".Trim()
    $match = [regex]::Match($url, '(?:[:/])([^/:]+/[^/:]+?)(?:\.git)?$')
    if ($match.Success) { $match.Groups[1].Value } else { '' }
}

$manifestText = if ($Commit) { (& git -C $RepoPath show "${Commit}:.github/canonical-assets.json" 2>$null) -join "`n" }
else {
    $manifestFile = Join-Path $RepoPath '.github' 'canonical-assets.json'
    if (Test-Path -LiteralPath $manifestFile -PathType Leaf) { Get-Content -LiteralPath $manifestFile -Raw }
}
if ([string]::IsNullOrWhiteSpace($manifestText)) { return }
try { $manifest = $manifestText | ConvertFrom-Json } catch { return }
$source = "$($manifest.canonical.repository)"
if (-not $source) { return }

if (-not $CanonicalRepo) {
    # Claude Code reaches each skill through a directory junction, and git walks the path as
    # written: from the junction it would find the repository that holds the junction instead.
    $here = Get-Item -LiteralPath $PSScriptRoot
    $CanonicalRepo = "$(& git -C $(if ($here.LinkTarget) { $here.LinkTarget } else { $here.FullName }) rev-parse --show-toplevel 2>$null)".Trim()
}
if (-not $CanonicalRepo -or (Get-OriginSlug $CanonicalRepo) -ine $source) { return }
if ((Get-OriginSlug $RepoPath) -ieq $source) { return }

# Never HEAD: the checkout may sit on a branch whose content never merged.
$defaultBranch = @('refs/remotes/origin/HEAD', 'refs/heads/main', 'refs/heads/master') |
    Where-Object { & git -C $CanonicalRepo rev-parse --verify --quiet $_ 2>$null } | Select-Object -First 1
if (-not $defaultBranch) { return }
$canonical = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($line in @(& git -C $CanonicalRepo rev-list --objects $defaultBranch 2>$null)) { [void]$canonical.Add(($line -split ' ', 2)[0]) }

foreach ($asset in @($manifest.assets)) {
    $path = "$($asset.path)"
    if ($asset.verbatim -ne $true -or -not $path -or [IO.Path]::IsPathRooted($path) -or ($path -split '[\\/]') -contains '..') { continue }
    $blob = if ($Commit) { "$(& git -C $RepoPath rev-parse --verify --quiet "${Commit}:$path" 2>$null)".Trim() }
    elseif (Test-Path -LiteralPath (Join-Path $RepoPath $path) -PathType Leaf) { "$(& git -C $RepoPath hash-object -- $path 2>$null)".Trim() }
    if ($blob -and $canonical.Contains($blob)) { $path }
}
