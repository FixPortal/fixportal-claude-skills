[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $RepositoryRoot,
    [Parameter(Mandatory)] [string] $ScaffoldRoot,
    [string] $ActionsEvidencePath,
    [string] $ExpectedHeadSha,
    # Forwarded to the cost check; required only when the lane is over budget and an approval is consulted.
    [string] $ApprovalRunEvidencePath,
    # Fixture-only: skips the clean-checkout requirement for the audited files.
    [switch] $AllowDirtyCheckout,
    # The repository's GitHub visibility. The private secret job is required only on a
    # non-public repository, so the checker must know which one it is reading; omitted, it
    # asks `gh repo view` and, failing that, treats visibility as unknown (never as public).
    [ValidateSet('public', 'private', 'internal')] [string] $Visibility
)

$ErrorActionPreference = 'Stop'
$repository = (Resolve-Path -LiteralPath $RepositoryRoot).Path
$scaffold = (Resolve-Path -LiteralPath $ScaffoldRoot).Path
# The primary workflow's FILENAME is read from the repo's own review policy, not
# hardcoded. review-policy.md permits adjusting it, while this checker built the literal
# `ci.yml` path, derived the required HIGH entries to the same literal, and byte-compared
# review-policy-guard.yml -- so a repo whose primary workflow is `build.yml` had no
# compliant state: follow the prose and the audit reports drift, ignore it and the HIGH
# entry protects a file that does not exist.
$policyPath = Join-Path $repository '.claude/review-policy.json'
if (-not (Test-Path -LiteralPath $policyPath)) { throw 'Missing review policy.' }
$policy = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json
# One primary workflow, chosen deterministically: ci.yml when the policy tiers it HIGH (a
# repo may also tier a deploy workflow HIGH, and array order must not decide which file is
# audited), else the single remaining candidate, else ci.yml by default. Two or more
# candidates without ci.yml is ambiguous and fails rather than guessing.
$candidates = @($policy.high | Where-Object { $_ -match '^\.github/workflows/[^*]+\.ya?ml$' } |
    Where-Object { $_ -notmatch '(?:review-policy-(?:guard|tier)|review-tier)\.ya?ml$' -and $_ -notmatch 'canonical-asset-drift' })
$primaryWorkflow = if ($candidates -contains '.github/workflows/ci.yml') { '.github/workflows/ci.yml' }
    elseif ($candidates.Count -eq 1) { [string]$candidates[0] }
    elseif ($candidates.Count -eq 0) { '.github/workflows/ci.yml' }
    else { throw "Ambiguous primary workflow: HIGH lists $($candidates -join ', ') and no ci.yml; tier exactly one primary workflow, or name ci.yml." }
$ciPath = Join-Path $repository $primaryWorkflow
$ciContract = Get-Content -LiteralPath (Join-Path $scaffold 'references/ci-workflow.md') -Raw
$securityContract = Get-Content -LiteralPath (Join-Path $scaffold 'references/dependencies-and-security.md') -Raw
$reviewContract = Get-Content -LiteralPath (Join-Path $scaffold 'references/review-policy.md') -Raw

# Copies recorded as a sanctioned superset of their canonical asset, for the result object.
$extendedAssets = [Collections.Generic.List[string]]::new()

# SANCTIONED-SUPERSET mode, for an asset the inventory marks `verbatim: false`. It is the
# drift sweep's `extended` class (sweep-canonical-asset-drift.ps1): every non-blank canonical
# line is still present, plus local additions. That alone is only content presence, so the
# extension must also be DELIBERATE: the repository's .github/canonical-assets.json records
# this copy's exact hash, and regenerating that manifest is the reviewed act that sanctions a
# local divergence. Same limits as the sweep: line order is not compared, and an added line
# can still weaken a canonical one, so the result names every extended copy for a reader.
function Test-SanctionedSuperset([string] $relativePath, [string] $canonicalText, [string] $actualText) {
    $inventory = Get-Content -LiteralPath (Join-Path $scaffold 'scripts/canonical-assets.json') -Raw | ConvertFrom-Json
    $entry = @($inventory.assets | Where-Object { $_.relative -ceq $relativePath }) | Select-Object -First 1
    if (-not $entry -or $entry.verbatim) { return 'it is shipped verbatim, so no local extension is sanctioned' }
    $canonicalLines = @($canonicalText -split "`n" | Where-Object { $_.Trim() })
    $actualLines = @($actualText -split "`n" | Where-Object { $_.Trim() })
    if (-not $actualLines.Count) { return 'the copy is empty' }
    $diff = @(Compare-Object -ReferenceObject $canonicalLines -DifferenceObject $actualLines -CaseSensitive -SyncWindow ([int]::MaxValue))
    $missing = @($diff | Where-Object SideIndicator -eq '<=').Count
    $added = @($diff | Where-Object SideIndicator -eq '=>').Count
    if ($missing) { return "it lacks $missing canonical line(s)" }
    $manifestPath = Join-Path $repository '.github/canonical-assets.json'
    $recorded = $null
    try { $recorded = @((Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json).assets | Where-Object { $_.path -ceq $relativePath })[0].sha256 } catch { $recorded = $null } # unreadable manifest: refused below as no record
    if (-not $recorded) { return "it extends canonical by $added line(s), but .github/canonical-assets.json records no hash for it" }
    # The scaffold's own hash implementation, so the manifest contract has one definition.
    $hashCode = 'import importlib.util, pathlib, sys; s = importlib.util.spec_from_file_location("a", sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.asset_hash(pathlib.Path(sys.argv[2])))'
    $copyHash = (& $python -I -c $hashCode (Join-Path $scaffold 'assets/assert_canonical_assets.py') (Join-Path $repository $relativePath) 2>$null | Select-Object -Last 1)
    if ($LASTEXITCODE -ne 0 -or "$copyHash" -cne "$recorded") { return "it extends canonical by $added line(s), but .github/canonical-assets.json does not record this copy's hash" }
    $extendedAssets.Add("$relativePath (+$added line(s), recorded in .github/canonical-assets.json)")
    return $null
}

function Assert-CanonicalFile([string] $relativePath, [string] $assetName, [string[]] $PermittedDifference, [switch] $AllowSanctionedSuperset) {
    $actual = Join-Path $repository $relativePath
    $canonical = Join-Path $scaffold "assets/$assetName"
    if (-not (Test-Path -LiteralPath $actual)) { throw "Missing scaffold asset: $relativePath" }
    # A byte-compared asset that hardcodes `main` cannot be adapted: audit-ci itself
    # anticipates a non-main mainline, so adapt the branch and the audit reports drift,
    # leave it and the guard never fires on that repo's mainline pushes. GitHub does not
    # evaluate ${{ }} expressions in an `on:` trigger block, so the branch cannot be
    # templated -- it is listed as a permitted difference instead, normalised away here
    # and nowhere else.
    if ($PermittedDifference) {
        $canonicalText = ([IO.File]::ReadAllText($canonical) -replace "`r`n", "`n")
        $actualText = ([IO.File]::ReadAllText($actual) -replace "`r`n", "`n")
        # Normalised ONLY on the lines that carry the permitted fields -- the trigger
        # branch lists and workflow paths -- never across the whole file. A global replace
        # let any other line that swapped the token pass as canonical, and it also fired
        # inside words: mainline `develop` turned the comment "per developer" into "per
        # mainer", so no adapted guard could ever pass. (code review.)
        # Both alternatives anchored: unanchored, the workflow-path branch also matched
        # comment lines that merely mention a path. (code review.)
        $fieldLine = '^\s*(?:branches:|\.github/workflows/)'
        $actualText = @($actualText -split "`n" | ForEach-Object {
            $line = $_
            if ($line -match $fieldLine) {
                foreach ($difference in $PermittedDifference) {
                    $parts = $difference -split '=>', 2
                    # WHOLE TOKENS only. A raw substring replace with primary workflow
                    # `guard.yml` also rewrote `review-policy-guard.yml` on the same line
                    #. A token is a run of name characters, so `-` and `.` bind.
                    if ($parts.Count -eq 2) {
                        $canonicalToken = $parts[0]
                        $line = [regex]::Replace($line, '(?<![\w.-])' + [regex]::Escape($parts[1]) + '(?![\w.-])', { param($m) $canonicalToken })
                    }
                }
            }
            $line
        }) -join "`n"
        if ($actualText -cne $canonicalText) {
            if (-not $AllowSanctionedSuperset) { throw "Scaffold asset drift: $relativePath" }
            $refusal = Test-SanctionedSuperset $relativePath $canonicalText $actualText
            if ($refusal) { throw "Scaffold asset drift: $relativePath ($refusal)" }
        }
        return
    }
    # -cne. PowerShell's -ne on strings is case-INSENSITIVE, so a case-only edit
    # (`branches: [Main]`, a recased filename in a SHA-pin exemption set) compared equal
    # and passed the drift audit while behaving differently on GitHub and on Linux. The
    # sibling compare-canonical-file.ps1 already uses -ceq.
    if (([IO.File]::ReadAllText($actual) -replace "`r`n", "`n") -cne
        ([IO.File]::ReadAllText($canonical) -replace "`r`n", "`n")) {
        throw "Scaffold asset drift: $relativePath"
    }
}

function Get-JobBlocks([string] $text) {
    $lines = @($text -split "\r?\n")
    $jobsAt = [array]::IndexOf($lines, 'jobs:')
    if ($jobsAt -lt 0) { throw 'Workflow has no jobs mapping.' }
    $starts = [Collections.Generic.List[object]]::new()
    for ($i = $jobsAt + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^  (?<id>[A-Za-z_][A-Za-z0-9_-]*):\s*(?:#.*)?$') {
            $starts.Add([pscustomobject]@{ Id = $Matches.id; Index = $i })
        }
    }
    if (-not $starts.Count) { throw 'Workflow jobs mapping has no parseable jobs.' }
    $blocks = [ordered]@{}
    for ($i = 0; $i -lt $starts.Count; $i++) {
        $end = if ($i + 1 -lt $starts.Count) { $starts[$i + 1].Index } else { $lines.Count }
        $blocks[$starts[$i].Id] = @($lines[$starts[$i].Index..($end - 1)])
    }
    $blocks
}

function Get-Steps([string[]] $job) {
    $starts = [Collections.Generic.List[int]]::new()
    for ($i = 1; $i -lt $job.Count; $i++) {
        if ($job[$i] -match '^      -\s+') { $starts.Add($i) }
    }
    $steps = @()
    for ($i = 0; $i -lt $starts.Count; $i++) {
        $end = if ($i + 1 -lt $starts.Count) { $starts[$i + 1] } else { $job.Count }
        # A comment line becomes a blank line, not nothing: its newline still ends a backslash-continued
        # shell command, and dropping it joined the next line onto that command.
        $block = @($job[$starts[$i]..($end - 1)] | ForEach-Object { if ($_ -match '^\s*#') { '' } else { $_ } }) -join "`n"
        $steps += $block
    }
    $steps
}

# A YAML block-scalar header: the indicator, an optional indentation/chomping indicator in
# either order, and an optional trailing comment. `run: |`, `run: >-`, `run: |2` and
# `run: | # diagnostic script` are all headers whose VALUE is the following indented
# lines. Every reader of a `run:` value has to agree on this, or one of them treats the
# header text as the command and never reads the body - which is how a correct tag-fired
# publish job lost its ancestry assertion and its continue-on-error scan at once.
# (code review.)
$BlockScalarHeader = '[>|](?:[0-9][+-]?|[+-][0-9]?)?(?:\s+#.*)?'

function ConvertFrom-YamlInlineValue([string] $raw) {
    # A single-line YAML scalar as its value: quotes removed (`''` unescaped), and an unquoted
    # value's trailing ` # comment` dropped -- the comment is not part of the value.
    $value = $raw.Trim()
    if ($value -match "^'((?:[^']|'')*)'") { return $Matches[1].Replace("''", "'") }
    if ($value -match '^"((?:[^"\\]|\\.)*)"') { return $Matches[1] }
    return ($value -replace '(?:^|\s+)#.*$', '').Trim()
}

function Get-RunSteps([string[]] $job) {
    @(Get-Steps $job | Where-Object { $_ -match '(?m)^\s*(?:-\s*)?run:\s*' })
}

function Get-StepCommands([string] $step) {
    $lines = @($step -split "\r?\n")
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '^\s*(?:-\s*)?run:\s*(?<value>.*)$') { continue }
        $inline = $Matches.value.Trim()
        if ($inline -and $inline -notmatch "^$BlockScalarHeader$") { return @($inline) }
        # Trailing whitespace is kept until continuations are read: in bash a backslash continues
        # the line only when it is the LAST character, so `\ ` escapes a space and ends the command.
        $body = @($lines[($i + 1)..($lines.Count - 1)])
        # A FOLDED body (`run: >`) reaches the shell as one line per paragraph: YAML joins its
        # lines with spaces and only a blank line separates them. Read line by line, a
        # `dotnet test` whose `--timeout` sat on the second line counted as having none.
        # A line indented MORE than the block is not folded: YAML keeps the line break on both
        # sides of it, so a deeper `--blame-hang-timeout` is its own shell command.
        if ($inline.StartsWith('>')) {
            $firstContent = @($body | Where-Object { $_.Trim() }) | Select-Object -First 1
            $blockIndent = if ($inline -match '^>[+-]?(?<n>[0-9])') { $lines[$i].IndexOf('run:') + [int] $Matches.n }
                elseif ($firstContent) { $firstContent.Length - $firstContent.TrimStart().Length } else { 0 }
            $paragraphs = [Collections.Generic.List[string]]::new()
            $current = [Collections.Generic.List[string]]::new()
            $previousDeeper = $false
            foreach ($line in $body + '') {
                $deeper = $line.Trim() -and ($line.Length - $line.TrimStart().Length) -gt $blockIndent
                if ($current.Count -and (-not $line.Trim() -or $deeper -or $previousDeeper)) { $paragraphs.Add($current -join ' '); $current.Clear() }
                if ($line.Trim()) { $current.Add($line.Trim()) }
                $previousDeeper = $deeper
            }
            $body = @($paragraphs)
        }
        else { $body = @($body | ForEach-Object { $_.TrimStart() }) }
        # A trailing backslash continues the shell command on the next line.
        $commands = [Collections.Generic.List[string]]::new()
        $pending = ''
        foreach ($line in $body) {
            # A blank or comment line ends a continued command: bash drops only the
            # backslash-newline pair, so the next newline still terminates it.
            if (-not $line.Trim() -or $line -match '^#') {
                if ($pending) { $commands.Add($pending.TrimEnd()); $pending = '' }
                continue
            }
            if ($line -match '^(?<head>.*?)\s*\\$') { $pending += $Matches.head + ' '; continue }
            $commands.Add(($pending + $line).TrimEnd())
            $pending = ''
        }
        if ($pending) { $commands.Add($pending.TrimEnd()) }
        return @($commands)
    }
    @()
}

# BEST-EFFORT detector, and it must be read that way: an absent finding here is not
# evidence that a publish path was checked. It was `^`-anchored per trimmed line, so
# `cd src && npm publish`, a `for ... dotnet nuget push` loop and `./scripts/release.sh`
# all read as "not a publish step". The anchor is gone and the shapes below are widened;
# an arbitrary wrapper script still cannot be recognised by pattern.
function Test-PublishDeployStep([string] $step) {
    foreach ($command in @(Get-StepCommands $step)) {
        if ($command -match '(?:^|[\s;&|(])(?:dotnet\s+(?:pack|publish|nuget\s+push)|npm\s+publish|pnpm\s+publish|yarn\s+npm\s+publish|gh\s+release\s+create|docker\s+(?:push|buildx\s+build\b.*--push)|az\s+(?:deployment|acr\s+build|containerapp|webapp\s+deploy|functionapp\s+deploy|storage\s+blob\s+upload(?:-batch)?)|kubectl\s+(?:apply|set\s+image)|helm\s+upgrade|twine\s+upload)\b') {
            return $true
        }
    }
    $step -match '(?im)^\s*(?:-\s*)?uses:\s*(?:docker/(?:build-push-action|login-action)|azure/(?:webapps-deploy|functions-action|container-apps-deploy-action|static-web-apps-deploy)|softprops/action-gh-release|ncipollo/release-action|JS-DevTools/npm-publish|pypa/gh-action-pypi-publish)@'
}

# A publish step that runs whatever happened upstream is not gated by anything, so a
# failing ancestry assertion does not stop it.
function Test-UnconditionalPublishStep([string] $step) {
    $condition = [regex]::Match($step, '(?m)^\s*(?:-\s*)?if:\s*(?<condition>.+?)\s*$').Groups['condition'].Value
    $condition -match '(?i)\b(?:always|cancelled)\s*\(\s*\)'
}

function Assert-AncestryRunsOnTag([string[]] $job, [string] $step, [string] $jobId, [string] $workflowName) {
    # Indentation-independent. Both checks were keyed to an absolute column (four spaces
    # for job scope, eight for the step), while Get-Steps accepts a dash followed by any
    # whitespace run -- so one extra space put `continue-on-error: true` at nine spaces
    # and made it invisible, and the inline dash form evaded it identically. The one
    # control stopping a tag-fired ancestry assertion being defanged could itself be
    # defanged by re-indenting one key. Any non-false value anywhere in a tag-fired
    # publish job is rejected, at either scope.
    # BLOCK-SCALAR BODIES ARE EXCLUDED before the scan. The pattern is deliberately
    # unanchored (see above), which also means it matches inside a `run: |` script:
    # probed, `# continue-on-error: true` and `echo continue-on-error: true` both match,
    # so a diagnostic line in a shell body could reject a correct tag-fired publish job.
    # (A QUOTED `echo "continue-on-error: true"` does not match - the preceding character
    # is a quote, not whitespace - so the reachable shapes are the unquoted and commented
    # ones.) Dropping only the `run:` LINE would not help; the body is what matters, and a
    # block scalar's body is every following line indented deeper than its key.
    $mappingLines = [Collections.Generic.List[string]]::new()
    $blockIndent = -1
    foreach ($line in @($job) + @($step -split "\r?\n")) {
        $indent = $line.Length - $line.TrimStart(' ').Length
        if ($blockIndent -ge 0) {
            if ([string]::IsNullOrWhiteSpace($line) -or $indent -gt $blockIndent) { continue }
            $blockIndent = -1
        }
        $mappingLines.Add($line)
        # ANY key opening a block scalar, not just run:. See $BlockScalarHeader above for
        # why the trailing-comment form has to be part of it.
        if ($line -match ":\s*$BlockScalarHeader\s*$") { $blockIndent = $indent }
    }
    $continueValues = @(
        $mappingLines |
            ForEach-Object {
                if ($_ -match '(?:^|\s|-\s*)continue-on-error:\s*(?<value>.*?)\s*$') { $Matches.value.Trim() }
            } |
            Where-Object { $null -ne $_ }
    )
    if ($continueValues | Where-Object { $_ -notmatch '^(?i:false)(?:\s+#.*)?$' }) {
        throw "Tag-fired job '$jobId' in '$workflowName' has a non-failing continue-on-error value."
    }
    $condition = [regex]::Match($step, '(?m)^\s*(?:-\s*)?if:\s*(?<condition>.+?)\s*$').Groups['condition'].Value.Trim()
    if (-not $condition) { return }
    if ($condition -match '^\$\{\{\s*(?<body>.*?)\s*\}\}$') { $condition = $Matches.body.Trim() }
    # The prefix must be EXACTLY refs/tags/. Accepting any prefix let a workflow with
    # `tags: ['v*','hotfix-*']` condition the ancestry step on `refs/tags/v`, so a
    # `hotfix-1.2` tag skipped the assertion while the unconditioned publish step ran.
    if ($condition -notmatch '^github\.ref_type\s*==\s*[''\"]tag[''\"]$' -and
        $condition -notmatch '^startsWith\(github\.ref,\s*[''\"]refs/tags/[''\"]\)$') {
        throw "Tag-fired job '$jobId' in '$workflowName' has an ancestry step that does not execute on every tag it can fire for (accept an unconditioned step, github.ref_type == 'tag', or startsWith(github.ref, 'refs/tags/'))."
    }
}

# The top-level `&&` conjuncts of a GitHub expression, each without redundant outer
# parentheses, or $null when the expression has a top-level `||` (any disjunct may admit a
# tag) or does not balance. Quoted strings are skipped, so `'a||b'` is not an operator.
function Remove-OuterParens([string] $text) {
    $text = $text.Trim()
    while ($text.StartsWith('(') -and $text.EndsWith(')')) {
        $depth = 0; $quote = $null; $closesAt = -1
        for ($i = 0; $i -lt $text.Length; $i++) {
            $c = $text[$i]
            if ($quote) { if ($c -eq $quote) { $quote = $null }; continue }
            if ($c -eq "'" -or $c -eq '"') { $quote = $c; continue }
            if ($c -eq '(') { $depth++ } elseif ($c -eq ')') { $depth--; if ($depth -eq 0) { $closesAt = $i; break } }
        }
        if ($closesAt -ne $text.Length - 1) { break }
        $text = $text.Substring(1, $text.Length - 2).Trim()
    }
    $text
}

function Get-TopLevelConjuncts([string] $expression) {
    $text = $expression.Trim()
    if ($text -match '^\$\{\{\s*(?<body>.*?)\s*\}\}$') { $text = $Matches.body }
    $text = Remove-OuterParens $text
    $parts = [Collections.Generic.List[string]]::new()
    $depth = 0; $quote = $null; $start = 0
    for ($i = 0; $i -lt $text.Length; $i++) {
        $c = $text[$i]
        if ($quote) { if ($c -eq $quote) { $quote = $null }; continue }
        if ($c -eq "'" -or $c -eq '"') { $quote = $c; continue }
        if ($c -eq '(') { $depth++; continue }
        if ($c -eq ')') { $depth--; if ($depth -lt 0) { return $null }; continue }
        if ($depth -ne 0 -or $i + 1 -ge $text.Length) { continue }
        $pair = $text.Substring($i, 2)
        if ($pair -eq '||') { return $null }
        if ($pair -eq '&&') { $parts.Add((Remove-OuterParens $text.Substring($start, $i - $start))); $start = $i + 2; $i++ }
    }
    if ($quote -or $depth -ne 0) { return $null }
    $parts.Add((Remove-OuterParens $text.Substring($start)))
    @($parts)
}

# The tagged commit as an ancestry assertion may spell it: GitHub's variable, braced or not,
# optionally peeled with `^{commit}` (the identity on a commit; what an annotated tag needs).
$TaggedSha = '"\$(?:GITHUB_SHA|\{GITHUB_SHA\})(?:\^\{commit\})?"'
$InlineAncestry = "^if ! git merge-base --is-ancestor $TaggedSha FETCH_HEAD; then$"
# A repository SHELL script handed the fetched mainline, e.g.
# `./scripts/assert-release-eligibility.sh "$GITHUB_WORKSPACE" "$GITHUB_SHA" FETCH_HEAD`.
# Shell only: its body is read for a fail-closed merge-base line, which other languages
# would need a parser for.
$ScriptAncestry = '^(?:(?:bash|sh)\s+)?(?:\./)?(?<script>[\w./-]+\.(?:sh|bash))\s+(?<args>.*)$'
# Ancestry scripts the audit relied on; the clean-checkout check covers them too.
$ancestryScripts = [Collections.Generic.List[string]]::new()

# Whether a shell script's own body enforces ancestry for the commit under test. FAIL CLOSED:
# anything this reader cannot follow returns $false. It requires
#   - errexit on (`set -e...` or `set -o errexit`) and never turned off (`set +e`, `set +o
#     errexit`) anywhere in the script;
#   - no `||` on a merge-base line;
#   - merge-base operands that resolve to the tagged commit and the fetched mainline: the
#     call's `"$GITHUB_SHA"` (or peeled) and `FETCH_HEAD` arguments, by position, through
#     single-assignment variables and `git rev-parse "<x>^{commit}"`, or those two directly,
#     with no `shift` or `set` argument list anywhere to rebind those positions, and no `eval`,
#     `source` or `.` running commands this reader does not see;
#   - either a bare top-level `git merge-base --is-ancestor A B` line, or an
#     `if ! git merge-base --is-ancestor A B; then` block whose body fails: `exit N` or
#     `exit "$v"` with a non-zero literal, `false`, or `return N` inside a function. A block
#     inside a function counts only when a top-level line calls that function.
# A mention in a comment or an echo is not a check.
function Get-ShellWords([string] $text) {
    @([regex]::Matches($text, '"[^"]*"|''[^'']*''|\S+') | ForEach-Object Value)
}

function Resolve-ShellOperand([string] $word, [hashtable] $assigned, [int] $depth = 0) {
    if ($depth -gt 6) { return $null }
    $w = $word.Trim()
    if ($w -match '^"(?<inner>\$\(.*\))"$' -or $w -match '^"(?<inner>[^"]*)"$') { $w = $Matches.inner }
    $w = $w -replace '\^\{commit\}$', ''
    if ($w -ceq 'FETCH_HEAD') { return 'fetch' }
    if ($w -match '^\$(?:GITHUB_SHA|\{GITHUB_SHA\})$') { return 'sha' }
    if ($w -match '^\$(?<n>[1-9])$' -or $w -match '^\$\{(?<n>[1-9])(?::?[?][^}]*)?\}$') { return "pos$($Matches.n)" }
    if ($w -match '^\$\(git rev-parse (?:--verify )?(?<x>"[^"]*"|\S+)\)$') { return Resolve-ShellOperand $Matches.x $assigned ($depth + 1) }
    if ($w -match '^\$(?<v>[A-Za-z_]\w*)$' -or $w -match '^\$\{(?<v>[A-Za-z_]\w*)\}$') {
        $name = $Matches.v
        if ($assigned.ContainsKey($name) -and $null -ne $assigned[$name]) { return Resolve-ShellOperand $assigned[$name] $assigned ($depth + 1) }
    }
    $null
}

function Test-AncestryScriptBody([string] $text, [string] $callArguments) {
    $lines = @($text -split "\r?\n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^#' })
    if (-not @($lines | Where-Object { $_ -match '^set -(?:[a-z]*e[a-z]*)(?:\s|$)' -or $_ -match '^set -o errexit\b' }).Count) { return $false }
    if (@($lines | Where-Object { $_ -match '^set \+[a-z]*e' -or $_ -match '^set \+o errexit\b' -or $_ -match '(?:^|[\s;])set \+(?:[a-z]*e|o errexit)' }).Count) { return $false }
    if (@($lines | Where-Object { $_ -match 'merge-base --is-ancestor' -and $_ -match '\|\|' }).Count) { return $false }
    # `shift` or `set` with arguments rebinds $1, $2, ... and the call positions below would no
    # longer describe them, so any rebinding is refused rather than modelled.
    $commandStart = '(?:^|[;&|({!]|\b(?:if|elif|then|else|while|until|do|time|builtin|command))\s*(?:[A-Za-z_]\w*=\S*\s+)*'
    foreach ($line in $lines) {
        # `eval`, `source` and `.` run commands that are not on the line, a `set --` included.
        if ($line -match "${commandStart}(?:shift\b|(?:eval|source|\.)\s)") { return $false }
        foreach ($set in [regex]::Matches($line, "${commandStart}set\b(?<args>[^;&|)]*)")) {
            $optionArgument = $false
            foreach ($word in @(Get-ShellWords $set.Groups['args'].Value)) {
                # The rest of the line is a comment.
                if ($word.StartsWith('#')) { break }
                if ($optionArgument) { $optionArgument = $false; continue }
                # `--`, a lone `-` and any non-option word all start the new positional list.
                if ($word -notmatch '^[-+][A-Za-z]+$') { return $false }
                $optionArgument = $word.Contains('o')
            }
        }
    }
    # Positions the CALL gave the tagged SHA and FETCH_HEAD.
    $callWords = @(Get-ShellWords $callArguments)
    $wanted = @{ sha = @(); fetch = @() }
    for ($k = 0; $k -lt $callWords.Count; $k++) {
        if ($callWords[$k] -match "^$TaggedSha$") { $wanted.sha += "pos$($k + 1)" }
        if ($callWords[$k] -ceq 'FETCH_HEAD') { $wanted.fetch += "pos$($k + 1)" }
    }
    # Single-assignment variables only; a reassigned name is unresolvable.
    $assigned = @{}
    $literal = @{}
    foreach ($line in $lines) {
        if ($line -notmatch '^(?:local\s+|readonly\s+|declare\s+)?(?<n>[A-Za-z_]\w*)=(?<v>.*)$') { continue }
        $name = $Matches.n; $value = $Matches.v
        if ($assigned.ContainsKey($name)) { $assigned[$name] = $null; $literal[$name] = $null; continue }
        $assigned[$name] = $value
        $literal[$name] = if ($value -match '^"?(?<d>\d+)"?$') { [int] $Matches.d } else { $null }
    }
    $boundTo = {
        param($a, $b)
        $ra = Resolve-ShellOperand $a $assigned; $rb = Resolve-ShellOperand $b $assigned
        ($ra -eq 'sha' -or ($ra -and $wanted.sha -contains $ra)) -and ($rb -eq 'fetch' -or ($rb -and $wanted.fetch -contains $rb))
    }
    # Function scopes, so a bare check or a `return` is attributed to its function.
    $owner = @{}; $current = $null; $depth = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if (-not $current -and $lines[$i] -match '^(?:function\s+)?(?<f>[A-Za-z_][\w-]*)\s*(?:\(\))?\s*\{$') { $current = $Matches.f; $depth = 1; $owner[$i] = $current; continue }
        if ($current) {
            $owner[$i] = $current
            $depth += ([regex]::Matches($lines[$i], '(?<![$])\{').Count - [regex]::Matches($lines[$i], '\}').Count)
            if ($depth -le 0) { $current = $null }
        }
    }
    # Called at top level with the script's own arguments unchanged (`f`, `f "$@"` or
    # `f "$1" "$2" ...` in order), so the function's $1/$2 are the script's.
    $calledAtTop = {
        param($f)
        foreach ($k in 0..($lines.Count - 1)) {
            if ($owner.ContainsKey($k) -or $lines[$k] -notmatch ('^' + [regex]::Escape($f) + '(?<rest>(?:\s.*)?)$')) { continue }
            $rest = $Matches.rest.Trim()
            if (-not $rest -or $rest -ceq '"$@"') { return $true }
            $words = @(Get-ShellWords $rest)
            $inOrder = $true
            for ($n = 0; $n -lt $words.Count; $n++) { if ($words[$n] -notmatch ('^"\$\{?' + ($n + 1) + '\}?"$')) { $inOrder = $false } }
            if ($inOrder) { return $true }
        }
        $false
    }
    $operandPattern = '(?<a>"[^"]*"|\S+)\s+(?<b>"[^"]*"|\S+)'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^git merge-base --is-ancestor $operandPattern$") {
            if (-not $owner.ContainsKey($i) -and (& $boundTo $Matches.a $Matches.b)) { return $true }
            continue
        }
        if ($lines[$i] -notmatch "^if ! git merge-base --is-ancestor $operandPattern; then$") { continue }
        if (-not (& $boundTo $Matches.a $Matches.b)) { continue }
        # A function body runs only when called, so every failure form inside one needs the call.
        if ($owner.ContainsKey($i) -and -not (& $calledAtTop $owner[$i])) { continue }
        for ($j = $i + 1; $j -lt $lines.Count -and $lines[$j] -ne 'fi'; $j++) {
            $statement = $lines[$j]
            if ($statement -match '^exit [1-9]\d*$' -or $statement -ceq 'false') { return $true }
            if ($statement -match '^exit "?\$\{?(?<v>[A-Za-z_]\w*)\}?"?$' -and $literal[$Matches.v] -gt 0) { return $true }
            if ($statement -match '^return [1-9]\d*$' -and $owner.ContainsKey($i)) { return $true }
        }
    }
    $false
}
# Which ancestry form a step uses, or $null when it carries none:
#   inline - the canonical `if ! git merge-base ...; then ... exit 1; fi` block;
#   single - a run: that is exactly `git merge-base --is-ancestor <sha> origin/<mainline>`,
#            whose exit status is the step's (fixatdl-wpf);
#   script - a repository script given the tagged SHA and FETCH_HEAD after the fetch.
function Get-AncestryForm([string] $step, [string] $mainline) {
    $commands = @(Get-StepCommands $step)
    if (@($commands | Where-Object { $_ -match '^if ! git merge-base --is-ancestor\s+' }).Count) { return 'inline' }
    if ($commands.Count -eq 1 -and $commands[0] -match ("^git merge-base --is-ancestor $TaggedSha origin/" + [regex]::Escape($mainline) + '$')) { return 'single' }
    foreach ($command in $commands) {
        if ($command -notmatch $ScriptAncestry) { continue }
        # Copied out first: each later -match overwrites $Matches.
        $arguments = $Matches.args
        if ($arguments -match $TaggedSha -and $arguments -match '(?:^|\s)FETCH_HEAD(?:\s|$)') { return 'script' }
    }
    $null
}

function Test-HighPath([string] $path) {
    foreach ($glob in @($policy.high)) {
        # Mirrors glob_to_regex in the review-policy hook (review-policy.md).
        $pattern = '^' + (([regex]::Escape([string] $glob)) -replace '\\\*\\\*/', '(.*/)?' -replace '\\\*\\\*', '.*' -replace '\\\*', '[^/]*' -replace '\\\?', '[^/]') + '$'
        if ($path -cmatch $pattern) { return $true }
    }
    $false
}

function Assert-AncestryComplete([string] $step, [string] $mainline, [string] $jobId, [string] $workflowName, [string[]] $priorSteps) {
    $form = Get-AncestryForm $step $mainline
    $where = "Tag-fired job '$jobId' in '$workflowName'"
    # origin/<mainline> exists only when the checkout fetched every branch; the default
    # depth-1 checkout of a tag has no such ref, so the step would fail every release. It is
    # the LAST checkout before this step that supplies the tree, so that one must be full.
    if ($form -eq 'single') {
        $checkout = @($priorSteps | Where-Object { $_ -match '(?m)^\s*(?:-\s*)?uses:\s*actions/checkout@' }) | Select-Object -Last 1
        if (-not $checkout -or $checkout -notmatch '(?m)^\s+fetch-depth:\s*0\s*(?:#.*)?$') { throw "$where compares against origin/$mainline without a fetch-depth: 0 checkout, so the ref does not exist on a tag run." }
        return
    }
    $commands = @(Get-StepCommands $step)
    if ($form -eq 'script') {
        $line = @($commands | Where-Object { $_ -match $ScriptAncestry -and $_ -match $TaggedSha -and $_ -match '(?:^|\s)FETCH_HEAD(?:\s|$)' }) | Select-Object -First 1
        $null = $line -match $ScriptAncestry
        $script = $Matches.script -replace '^\./', ''
        # Fail closed on anything that could mask the script's exit status.
        if ($line -match '\|\||&&|;|\||&') { throw "$where masks its ancestry script's exit status: $line" }
        # With errexit off at the call, any later command's status replaces the script's. GitHub's
        # bash and sh shells start with -e; only a `set` before the call can turn it off.
        $callAt = [array]::IndexOf($commands, $line)
        $errexit = $true
        for ($k = 0; $k -lt $callAt; $k++) {
            foreach ($set in [regex]::Matches($commands[$k], '(?:^|[;&|(]\s*)set\s+(?<args>[^;&|)]*)')) {
                foreach ($flag in [regex]::Matches($set.Groups['args'].Value, '(?<![^\s])(?<sign>[-+])(?:[a-z]*e[a-z]*|o\s+errexit)(?![^\s])')) { $errexit = $flag.Groups['sign'].Value -eq '-' }
            }
        }
        if (-not $errexit -and $callAt -lt $commands.Count - 1) { throw "$where turns errexit off before its ancestry script and runs more commands after it, so their status masks the script's: $line" }
        $scriptPath = Join-Path $repository $script
        if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw "$where calls ancestry script '$script', which is not in the repository." }
        $null = & git --no-optional-locks -C $repository ls-files --error-unmatch -- $script 2>$null
        if ($LASTEXITCODE -ne 0) { throw "$where relies on ancestry script '$script', which is not tracked, so CI would not have it." }
        if (-not (Test-HighPath $script)) { throw "$where relies on ancestry script '$script', which is not HIGH in .claude/review-policy.json." }
        if (-not (Test-AncestryScriptBody (Get-Content -LiteralPath $scriptPath -Raw) ($line -replace '^.*?\.(?:sh|bash)\s+', ''))) { throw "$where relies on ancestry script '$script', which never runs git merge-base --is-ancestor fail-closed (errexit on, no ||, not only in a comment or echo)." }
        $ancestryScripts.Add($script)
        $tokens = @([regex]::Escape('set -euo pipefail'), [regex]::Escape("git fetch --no-tags origin $mainline"), [regex]::Escape($line))
    }
    else {
        $tokens = @([regex]::Escape('set -euo pipefail'), [regex]::Escape("git fetch --no-tags origin $mainline"), $InlineAncestry, '^exit 1$', '^fi$')
    }
    # In order, one command each, so the fetch precedes the assertion it feeds.
    $position = 0
    foreach ($token in $tokens) {
        $found = -1
        for ($i = $position; $i -lt $commands.Count; $i++) { if ($commands[$i] -match $token) { $found = $i; break } }
        if ($found -lt 0) { throw "$where has an incomplete ancestry assertion: $($token.Trim('^', '$') -replace '\\(.)', '$1')" }
        $position = $found + 1
    }
}

function Get-Needs([string[]] $job) {
    for ($i = 1; $i -lt $job.Count; $i++) {
        if ($job[$i] -match '^    needs:\s*\[(?<items>[^]]*)\]') {
            return @($Matches.items.Split(',') | ForEach-Object { $_.Trim().Trim("'").Trim('"') } | Where-Object { $_ })
        }
        # The SCALAR form. `needs: build` is valid and common on a single-dependency job,
        # and returning @() for it did not fail loudly here - it produced an empty
        # required-job list that later hit a mandatory parameter, so the operator was
        # told the evidence was malformed rather than that this parser cannot read a
        # scalar. Fails closed either way; the defect was the diagnosis, not the safety.
        if ($job[$i] -match '^    needs:\s*(?<id>["'']?)(?<value>[A-Za-z_][A-Za-z0-9_-]*)\k<id>\s*(?:#.*)?$') {
            return @($Matches.value)
        }
        if ($job[$i] -match '^    needs:\s*(?:#.*)?$') {
            $items = [Collections.Generic.List[string]]::new()
            for ($j = $i + 1; $j -lt $job.Count -and $job[$j] -match '^\s{6,}-\s*(?<id>[A-Za-z_][A-Za-z0-9_-]*)'; $j++) {
                $items.Add($Matches.id)
            }
            return @($items)
        }
    }
    @()
}

function Test-ReusableWorkflowJob([string[]] $job) {
    [bool] (@($job) -join "`n" -match '(?m)^    uses:\s*\S')
}

function Get-Timeout([string[]] $job, [string] $jobId) {
    # GitHub's schema forbids timeout-minutes on a job that calls a reusable workflow
    # (`jobs.<id>.uses`), and the house deploy pattern prescribes exactly that shape --
    # so demanding it made the reference's own deploy job permanently unsatisfiable.
    # The timeout belongs inside the called workflow; $null means "not applicable here".
    if (Test-ReusableWorkflowJob $job) { return $null }
    # `(?:#.*)?` because a trailing comment is in-house style in this estate's own
    # workflows, and `timeout-minutes: 15 # matches the budget` then read as NO timeout
    # at all - the audit reporting a missing control that is right there on the line.
    $line = $job | Where-Object { $_ -match '^    timeout-minutes:\s*(?<minutes>\d+)\s*(?:#.*)?$' } | Select-Object -First 1
    if (-not $line) { throw "Substantive job '$jobId' has no timeout-minutes." }
    [int] ([regex]::Match($line, '^\s*timeout-minutes:\s*(?<minutes>\d+)').Groups['minutes'].Value)
}

function Get-JobName([string[]] $job, [string] $jobId) {
    $line = $job | Where-Object { $_ -match '^    name:\s*(?<name>.+?)\s*$' } | Select-Object -First 1
    if (-not $line) { return $jobId }
    $value = [regex]::Match($line, '^    name:\s*(?<name>.+?)\s*$').Groups['name'].Value
    # A YAML plain scalar ends at an unquoted ` #`, so `name: Backend # legacy lane` names
    # the job "Backend". Folding the comment into the name made that job unmatchable
    # against measured evidence, and the audit then reported the job as absent - while
    # inline comments are exactly what this repo's own workflow fixtures use.
    if ($value -notmatch '^["'']') { $value = ($value -replace '\s+#.*$', '') }
    $value.Trim().Trim("'").Trim('"')
}

function Assert-DotNetJob([string[]] $job, [string] $jobId, [int] $testSeconds) {
    $steps = @(Get-Steps $job)
    $setupAt = [array]::FindIndex($steps, [Predicate[string]] { param($step) $step -match 'uses:\s*actions/setup-dotnet@' })
    $toolAt = [array]::FindIndex($steps, [Predicate[string]] { param($step) @(Get-StepCommands $step | Where-Object { $_ -match '^dotnet tool restore\s*$' }).Count -gt 0 })
    $formatAt = [array]::FindIndex($steps, [Predicate[string]] { param($step) @(Get-StepCommands $step | Where-Object { $_ -match '^dotnet csharpier check \.\s*$' }).Count -gt 0 })
    $restoreAt = [array]::FindIndex($steps, [Predicate[string]] { param($step) @(Get-StepCommands $step | Where-Object { $_ -match '^dotnet restore\s+' }).Count -gt 0 })
    if ($setupAt -lt 0 -or $toolAt -ne ($setupAt + 1) -or $formatAt -ne ($toolAt + 1) -or $restoreAt -le $formatAt) {
        throw ".NET backend job '$jobId' must set up .NET, restore tools, run CSharpier, then restore packages."
    }
    # `--blame-hang-timeout` is VSTest-only, and the reference directs MTP-runner repos to
    # keep operation-local deadlines and the ten-minute job cap INSTEAD -- so requiring
    # that flag unconditionally left an MTP repo with no compliant state, while the audit
    # forbids working around a failure. Accept either runner's enforcement, and name both
    # when neither is present: no command silently skips the requirement.
    # A repository whose global.json selects Microsoft.Testing.Platform runs every
    # `dotnet test` under MTP, where ci-workflow.md has no per-test flag to require: MTP's
    # `--timeout` bounds the whole session and its hang timeout measures inactivity, so the
    # reference relies on operation-local deadlines plus the job cap, which Get-Timeout
    # already enforces. Demanding a flag there only got a 9-minute session limit added to
    # satisfy the audit (observed on a consuming repository). Reported as unmeasured, not clean.
    if ($script:mtpRunner) {
        $script:mtpUnmeasured.Add($jobId)
        return
    }
    foreach ($command in $steps | ForEach-Object { Get-StepCommands $_ } | Where-Object { $_ -match '^dotnet test\s+' }) {
        $hasVsTestTimeout = $command -match [regex]::Escape("--blame-hang-timeout ${testSeconds}s")
        $hasMtpTimeout = $command -match '(?<![\w-])--hangdump-timeout\s+\S' -or $command -match '(?<![\w-])--timeout\s+\S'
        if (-not ($hasVsTestTimeout -or $hasMtpTimeout)) {
            throw ".NET test step in '$jobId' has no per-test timeout: expected VSTest '--blame-hang-timeout ${testSeconds}s' or an MTP '--hangdump-timeout'/'--timeout'."
        }
    }
}

if (-not (Test-Path -LiteralPath $ciPath)) { throw "Missing primary workflow: $primaryWorkflow (declared HIGH in .claude/review-policy.json)" }
$ci = Get-Content -LiteralPath $ciPath -Raw
$jobs = Get-JobBlocks $ci
# Derived here rather than at the ancestry loop, because the guard's byte-comparison
# needs it too.
$ciPushBlock = [regex]::Match($ci, '(?m)^  push:\s*\r?\n(?<body>(?:^ {4,}.*(?:\r?\n|$))*)').Groups['body'].Value
$mainlineBranch = [regex]::Match($ciPushBlock, '(?m)^    branches:\s*\[(?<branch>[^],]+)').Groups['branch'].Value.Trim().Trim("'").Trim('"')

# Everything above is a prerequisite: without a policy, a primary workflow and its jobs
# nothing below can be evaluated, so those still throw at once. Every check below is
# independent and records into $failures instead, so one run reports every defect rather
# than the first; the script still throws (non-zero exit) at the end if any were found.
$failures = [Collections.Generic.List[string]]::new()

# `dotnet test` runs under Microsoft.Testing.Platform when global.json says so (.NET 10 SDK).
# An unreadable global.json reads as VSTest, the stricter requirement.
$mtpRunner = $false
$mtpUnmeasured = [Collections.Generic.List[string]]::new()
$globalJsonPath = Join-Path $repository 'global.json'
if (Test-Path -LiteralPath $globalJsonPath -PathType Leaf) {
    try { $mtpRunner = (Get-Content -LiteralPath $globalJsonPath -Raw | ConvertFrom-Json).test.runner -ceq 'Microsoft.Testing.Platform' } catch { $mtpRunner = $false }
}

$python = if (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'python' }

try { Assert-CanonicalFile '.github/scripts/assert_gate_coverage.py' 'assert_gate_coverage.py' } catch { $failures.Add($_.Exception.Message) }
try { Assert-CanonicalFile '.github/scripts/assert_workflow_hygiene.py' 'assert_workflow_hygiene.py' } catch { $failures.Add($_.Exception.Message) }
$guardDifferences = @()
if ($mainlineBranch -and $mainlineBranch -cne 'main') { $guardDifferences += "main=>$mainlineBranch" }
$guardDifferences += "ci.yml=>$([IO.Path]::GetFileName($primaryWorkflow))"
# The inventory records the guard `verbatim: false`, so a sanctioned local superset passes.
try { Assert-CanonicalFile '.github/workflows/review-policy-guard.yml' 'review-policy-guard.yml' $guardDifferences -AllowSanctionedSuperset } catch { $failures.Add($_.Exception.Message) }
$gateCoverage = @($jobs['gate-coverage']) -join "`n"
$gateCoverageCommands = @(Get-RunSteps $jobs['gate-coverage'] | ForEach-Object { Get-StepCommands $_ })

# assert_gate_coverage.py reads its exemptions from the PROCESS ENVIRONMENT
# (split_env("GATE_EXEMPT") / split_env("GATE_CONDITIONAL_EXEMPT")), and the in-repo job
# supplies them as step `env:` -- the skeleton itself ships `GATE_EXEMPT: docker`. Running
# the checker with an empty environment therefore scored every publishing or deploying
# repo as structurally failing a control it satisfies, and the audit forbids falling back
# to the prose checklist. Where the reference grants an adaptation, the checker must take
# that adaptation as INPUT rather than re-deriving it from the canonical asset.
$gateExemptions = @{}
# The step-level variables too: the house secrets job's event-split range scans need
# GATE_STEP_IF_EXEMPT, so reading only the job-level two failed every conforming repo.
$gateExemptionNames = 'GATE_EXEMPT', 'GATE_CONDITIONAL_EXEMPT', 'GATE_STEP_EXEMPT', 'GATE_STEP_IF_EXEMPT'
# Read from what the checker's process actually receives: the step that runs it, then the
# job-level env above `steps:`. Matching anywhere in the job forwarded another step's value
# the checker never sees in CI (code review).
$gateJob = @($jobs['gate-coverage'])
$checkerSteps = @(Get-Steps $gateJob | Where-Object { @(Get-StepCommands $_ | Where-Object { $_ -match '^python3?\s+\.github/scripts/assert_gate_coverage\.py\b' }).Count })
$stepsAt = @(for ($i = 0; $i -lt $gateJob.Count; $i++) { if ($gateJob[$i] -match '^    steps:\s*(?:#.*)?$') { $i } }) | Select-Object -First 1
$jobHead = if ($null -ne $stepsAt) { @($gateJob[0..([Math]::Max(0, $stepsAt - 1))]) -join "`n" } else { '' }
foreach ($name in $gateExemptionNames) {
    foreach ($source in @($checkerSteps | Select-Object -First 1) + $jobHead) {
        $match = [regex]::Match($source, "(?m)^\s+$name\s*:\s*(?<value>.*?)\s*$")
        if ($match.Success) { $gateExemptions[$name] = ConvertFrom-YamlInlineValue $match.Groups['value'].Value; break }
    }
}
$previousExemptions = @{}
foreach ($name in $gateExemptionNames) {
    $previousExemptions[$name] = [Environment]::GetEnvironmentVariable($name)
    [Environment]::SetEnvironmentVariable($name, $gateExemptions[$name])
}
try {
    # The SCAFFOLD's checker, never the audited repository's copy. The canonical compare
    # above records drift instead of throwing, so running the repo's own file executed
    # whatever a drifted (or hostile) repository put there inside the auditor's
    # environment. A canonical copy is byte-identical, so nothing is lost.
    $gateOutput = @(& $python (Join-Path $scaffold 'assets/assert_gate_coverage.py') $ciPath 2>&1)
    if ($LASTEXITCODE -ne 0) {
        $declared = ($gateExemptions.GetEnumerator() | ForEach-Object { "$($_.Key)='$($_.Value)'" }) -join ' '
        $detail = (@($gateOutput | Select-Object -Last 5) | ForEach-Object { "$_" }) -join ' | '
        $failures.Add("CI Gate coverage or semantics failed (repo exemptions: $(if ($declared) { $declared } else { 'none declared' })): $detail")
    }
}
catch { $failures.Add($_.Exception.Message) }
finally {
    foreach ($name in $gateExemptionNames) {
        [Environment]::SetEnvironmentVariable($name, $previousExemptions[$name])
    }
}

if ($gateCoverageCommands -notcontains "python3 .github/scripts/assert_gate_coverage.py $primaryWorkflow") {
    $failures.Add('Gate coverage does not execute the shipped checker.')
}
$gate = @($jobs['ci-gate']) -join "`n"
if ($gate -notmatch '(?m)^    permissions:\s*\{\}\s*$') { $failures.Add('CI Gate must have zero permissions.') }

try {
$guardText = Get-Content -LiteralPath (Join-Path $repository '.github/workflows/review-policy-guard.yml') -Raw

# The hygiene checker reads its opt-ins from the PROCESS ENVIRONMENT, and the guard
# supplies them as step `env:` on the step that runs it -- the canonical asset ships
# `PRIVILEGED_TRIGGER_NO_CHECKOUT: review-tier.yml` there. This used to run with
# whatever the gate-coverage block had set, restored by then, so every repo carrying
# review-tier.yml read as "Workflow hygiene failed" -- and the caller's own environment
# leaked in. Read the inputs from the step that runs the checker, same as gate coverage.
$hygieneStep = @(foreach ($guardJob in (Get-JobBlocks $guardText).Values) {
        # The COMMAND, not a mention: the policy step's required-file loop names the
        # script too, and matching that step read no env at all.
        Get-Steps $guardJob | Where-Object { @(Get-StepCommands $_ | Where-Object { $_ -match '^python3?\s+\.github/scripts/assert_workflow_hygiene\.py\b' }).Count }
    })
if ($hygieneStep.Count -ne 1) { throw "The review-policy guard must run assert_workflow_hygiene.py in exactly one step, found $($hygieneStep.Count)." }
$hygieneStep = $hygieneStep[0]
$hygieneNames = 'PRIVILEGED_TRIGGER_NO_CHECKOUT', 'TRUSTED_THIRD_PARTY_ACTIONS'
$previousHygiene = @{}
foreach ($name in $hygieneNames) {
    $previousHygiene[$name] = [Environment]::GetEnvironmentVariable($name)
    $match = [regex]::Match($hygieneStep, "(?m)^\s+$name\s*:\s*(?<value>.*?)\s*$")
    [Environment]::SetEnvironmentVariable($name, $(if ($match.Success) { $match.Groups['value'].Value.Trim("'", '"') } else { $null }))
}
Push-Location $repository
try {
    # The scaffold's checker, run from the repository root it reads (see gate coverage above).
    $hygieneOutput = @(& $python (Join-Path $scaffold 'assets/assert_workflow_hygiene.py') 2>&1)
    if ($LASTEXITCODE -ne 0) {
        # A crash prints a traceback with no ::error line, which left the message empty
        #. Fall back to the output's last lines.
        $hygieneErrors = @($hygieneOutput | Where-Object { "$_" -match '::error' })
        if (-not $hygieneErrors.Count) { $hygieneErrors = @($hygieneOutput | Select-Object -Last 5) }
        if (-not $hygieneErrors.Count) { $hygieneErrors = @("exit code $LASTEXITCODE with no output") }
        throw "Workflow hygiene failed: $($hygieneErrors -join ' | ')"
    }
}
finally {
    Pop-Location
    foreach ($name in $hygieneNames) { [Environment]::SetEnvironmentVariable($name, $previousHygiene[$name]) }
}
}
catch { $failures.Add($_.Exception.Message) }
# A missing guard file was already recorded above; there is nothing more to derive from it.
if ($guardText) {
$requiredLoop = [regex]::Match($guardText, '(?s)for required in (?<paths>.*?)\s*; do')
$requiredHigh = @([regex]::Matches($requiredLoop.Groups['paths'].Value, '\.github/[^\s\\]+|\.claude/[^\s\\]+|\.coderabbit\.yaml') |
    ForEach-Object Value | Select-Object -Unique)
if (-not $requiredLoop.Success -or -not $requiredHigh.Count) { $failures.Add('Cannot derive required HIGH paths from the guard workflow.') }
foreach ($path in $requiredHigh) {
    # The canonical prose names `ci.yml`; a repo that renamed its primary workflow needs
    # the entry for the file it actually has. Substitute, then assert the HIGH glob
    # resolves to a tracked file -- nothing did that before, so a HIGH entry could name
    # a path that did not exist and read as protection.
    $expected = if ($path -eq '.github/workflows/ci.yml') { $primaryWorkflow } else { $path }
    if (@($policy.high) -notcontains $expected) { $failures.Add("Merge-barrier path is not HIGH: $expected"); continue }
    if ($expected -notmatch '[*?]' -and -not (Test-Path -LiteralPath (Join-Path $repository $expected))) {
        $failures.Add("HIGH merge-barrier path does not exist in the repository: $expected")
    }
}
}

$requiredTimeout = [int] [regex]::Match($ciContract, 'each substantive required job gets `timeout-minutes: (?<minutes>\d+)`').Groups['minutes'].Value
$aggregateBudget = [int] [regex]::Match($ciContract, '(?<minutes>\d+) aggregate runner-minutes').Groups['minutes'].Value
$testSeconds = [int] [regex]::Match($ciContract, 'One test gets a (?<seconds>\d+)-second hard\s+ceiling').Groups['seconds'].Value
if (-not $requiredTimeout -or -not $aggregateBudget -or -not $testSeconds) { throw 'Cannot derive executable CI time limits from scaffold-ci.' }
$requiredJobs = @(Get-Needs $jobs['ci-gate'] | Where-Object { $_ -ne 'gate-coverage' })
$controlJobs = @('ci-gate', 'gate-coverage')
foreach ($entry in $jobs.GetEnumerator() | Where-Object { $_.Key -notin $controlJobs -and $_.Key -notin $requiredJobs }) {
    try { Get-Timeout $entry.Value $entry.Key | Out-Null } catch { $failures.Add($_.Exception.Message) }
}
$unknownRequired = $false
foreach ($jobId in $requiredJobs) {
    if (-not $jobs.Contains($jobId)) { $failures.Add("CI Gate needs unknown job '$jobId'."); $unknownRequired = $true; continue }
    try {
        $timeout = Get-Timeout $jobs[$jobId] $jobId
        if ($null -ne $timeout -and $timeout -gt $requiredTimeout) { $failures.Add("Required job '$jobId' exceeds $requiredTimeout minutes.") }
    }
    catch { $failures.Add($_.Exception.Message) }
    $jobCommands = @(Get-RunSteps $jobs[$jobId] | ForEach-Object { Get-StepCommands $_ })
    if ($jobCommands | Where-Object { $_ -match '^dotnet (?:restore|build|test)\s+' }) {
        try { Assert-DotNetJob $jobs[$jobId] $jobId $testSeconds } catch { $failures.Add($_.Exception.Message) }
    }
}

$costEvidence = $null
# The measured cost check is defined for a .NET required lane (evaluation.md, review-policy.md
# "The cost envelope binds everywhere; the executable check does not"). A required lane with
# no .NET job (a JS lane such as a StrykerJS or Vitest repo) has nothing it can measure, so
# missing evidence there is reported as unmeasured rather than as a missing control. Supplied
# evidence is still checked.
$dotnetRequired = @($requiredJobs | Where-Object { $jobs.Contains($_) -and @(Get-RunSteps $jobs[$_] | ForEach-Object { Get-StepCommands $_ } | Where-Object { $_ -match '^dotnet\s+' }).Count }).Count -gt 0
if ([string]::IsNullOrWhiteSpace($ActionsEvidencePath) -and -not $dotnetRequired) {
    $costEvidence = [pscustomobject]@{ Status = 'NOT_MEASURED'; Reason = 'no .NET job in the required lane, so the measured cost check cannot run; the envelope is a target read from the workflow, not a pass' }
}
elseif ([string]::IsNullOrWhiteSpace($ActionsEvidencePath)) { $failures.Add('Required-lane Actions cost evidence is missing.') }
elseif ([string]::IsNullOrWhiteSpace($ExpectedHeadSha)) { $failures.Add('Required-lane expected head SHA is missing.') }
elseif (-not $unknownRequired) {
    try {
        $requiredJobNames = @($requiredJobs | ForEach-Object { Get-JobName $jobs[$_] $_ })
        $costEvidence = & (Join-Path $PSScriptRoot 'test-required-lane-cost.ps1') -EvidencePath $ActionsEvidencePath `
            -ExpectedHeadSha $ExpectedHeadSha -RequiredJobNames $requiredJobNames -BudgetMinutes $aggregateBudget `
            -RepositoryRoot $repository -ApprovalRunEvidencePath $ApprovalRunEvidencePath
    }
    catch { $failures.Add($_.Exception.Message) }
}

$extendedLimit = [int] [regex]::Match($ciContract, 'weekly/manual jobs capped at (?<minutes>\d+) minutes').Groups['minutes'].Value
if (-not $extendedLimit) { $extendedLimit = [int] [regex]::Match($ciContract, 'timeout-minutes: (?<minutes>45)').Groups['minutes'].Value }
foreach ($workflow in Get-ChildItem -LiteralPath (Join-Path $repository '.github/workflows') -File | Where-Object { $_.FullName -ne $ciPath -and $_.Extension -in '.yml', '.yaml' }) {
    $text = Get-Content -LiteralPath $workflow.FullName -Raw
    if ($text -notmatch '(?im)^name:\s*Extended tests\s*$') { continue }
    try {
        foreach ($entry in (Get-JobBlocks $text).GetEnumerator()) {
            try {
                $timeout = Get-Timeout $entry.Value $entry.Key
                if ($null -ne $timeout -and $timeout -gt $extendedLimit) { $failures.Add("Extended job '$($entry.Key)' exceeds $extendedLimit minutes.") }
            }
            catch { $failures.Add($_.Exception.Message) }
        }
    }
    catch { $failures.Add("$($workflow.Name): $($_.Exception.Message)") }
}

# Reused, not re-derived. This was a second copy of the extraction above, feeding the
# ancestry loop while the first fed guard normalisation - two copies of a load-bearing
# regex that are always equal until one is edited. (code review.)
$mainline = $mainlineBranch
$workflowFiles = @(Get-ChildItem -LiteralPath (Join-Path $repository '.github/workflows') -File | Where-Object { $_.Extension -in '.yml', '.yaml' })
$workflowQueue = [Collections.Generic.List[object]]::new()
$queuedTagWorkflows = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($file in $workflowFiles) {
    $workflowQueue.Add([pscustomobject]@{ File = $file; InheritedTag = $false })
}
for ($workflowIndex = 0; $workflowIndex -lt $workflowQueue.Count; $workflowIndex++) {
    $workflowItem = $workflowQueue[$workflowIndex]
    $workflow = $workflowItem.File
    $workflowText = Get-Content -LiteralPath $workflow.FullName -Raw
    $push = [regex]::Match($workflowText, '(?m)^  push:\s*\r?\n(?<body>(?:^ {4,}.*(?:\r?\n|$))*)').Groups['body'].Value
    # Tag-reachable is broader than `push.tags`. A bare `push:` with no filters fires on
    # every tag; `release: types: [published]` runs with github.ref = refs/tags/<tag>; and
    # the flow form `on: [push]` is invisible to the block regex above. All three used to
    # `continue` past the entire ancestry inspection, leaving the control fail-open for
    # the two most common publish trigger shapes.
    #
    # Only a BRANCH or TAG filter narrows the refs a push block fires for. GitHub does not
    # evaluate paths/paths-ignore for tag pushes, so a block carrying only a path filter
    # fires on every tag exactly as a bare one does -- it used to read as "filtered" and
    # skip the inspection. (code review.)
    $hasTagFilter = $push -match '(?m)^    tags(?:-ignore)?:\s*(?:\[.*\]\s*|)$'
    $bareBlockPush = [regex]::IsMatch($workflowText, '(?m)^  push:\s*(?:#.*)?$') -and
        $push -notmatch '(?m)^    (?:branches|branches-ignore|tags|tags-ignore):'
    $flowPush = [regex]::IsMatch($workflowText, '(?m)^on:\s*\[[^\]]*\bpush\b[^\]]*\]\s*$')
    $releaseTrigger = [regex]::IsMatch($workflowText, '(?m)^  release:\s*(?:#.*)?$') -or
        [regex]::IsMatch($workflowText, '(?m)^on:\s*\[[^\]]*\brelease\b[^\]]*\]\s*$')
    $tagReachable = $workflowItem.InheritedTag -or $hasTagFilter -or $bareBlockPush -or $flowPush -or $releaseTrigger
    if (-not $tagReachable) { continue }
    if (-not $mainline) { $failures.Add('Cannot derive the default branch for tag ancestry.'); break }
    try { $workflowJobs = Get-JobBlocks $workflowText } catch { $failures.Add("$($workflow.Name): $($_.Exception.Message)"); continue }
    foreach ($entry in $workflowJobs.GetEnumerator()) {
      try {
        $jobText = @($entry.Value) -join "`n"
        # A job gated to the mainline branch cannot run on a tag ref, so requiring a tag
        # ancestry assertion on it fails a workflow that is already correct -- the
        # false-positive half of this control.
        #
        # Anchored at JOB scope (four spaces), not `^\s+`. `$jobText` is the whole job
        # block, so `^\s+if:` also matched a STEP-level condition: one unrelated step
        # carrying `if: github.ref == 'refs/heads/main'` made the loop `continue`, and
        # every publish step in that job then escaped the publish detector, the ordering
        # check, the continue-on-error check and Assert-AncestryRunsOnTag. Fail-open, and
        # reachable by adding one guard to one step. (code review.)
        #
        # The branch comparison proves nothing on its own: `github.ref == 'refs/heads/main'
        # || always()` is true on every tag. The skip needs the WHOLE job condition to be
        # a conjunction containing the comparison -- any `||` means some other disjunct
        # may admit a tag, so the job stays under inspection. (CodeRabbit, public mirror
        # PR #124.)
        # A NEGATED group defeats the comparison too: `!(github.ref == 'refs/heads/main')`
        # has no `||` and is true on every tag, so any `!(` keeps the job under inspection
        #. `!cancelled()` and `!=` are not groups and still pass.
        # `github.ref_name == '<mainline>'` alone is ALSO true for a tag named after the
        # mainline, so it counts only beside `github.ref_type == 'branch'`.
        # PARSED, not scanned: the comparison must be a TOP-LEVEL conjunct of the condition,
        # so it holds whatever the other conjuncts say. A `||` scan also rejected
        # `github.ref == 'refs/heads/main' && (event == 'push' || event == 'workflow_dispatch')`,
        # whose disjunction is inside a conjunct and cannot admit a tag (found in code review). A
        # top-level `||` and a negated group still keep the job under inspection, because
        # neither leaves the comparison as a conjunct.
        $branchTypeGate = "github\.ref_type\s*==\s*['`"]branch['`"]"
        $jobCondition = [regex]::Match($jobText, '(?m)^    if:\s*(?<condition>.*?)\s*$').Groups['condition'].Value
        $conjuncts = @(Get-TopLevelConjuncts $jobCondition)
        $refGate = @($conjuncts | Where-Object { $_ -match "^github\.ref\s*==\s*['`"]refs/heads/[^'`"]+['`"]$" }).Count -gt 0
        $mainlineNameGate = $mainline -and @($conjuncts | Where-Object { $_ -match "^$branchTypeGate$" }).Count -gt 0 -and
            @($conjuncts | Where-Object { $_ -match ("^github\.ref_name\s*==\s*['`"]" + [regex]::Escape($mainline) + "['`"]$") }).Count -gt 0
        if (($refGate -or $mainlineNameGate) -and
            ($jobText -replace $branchTypeGate, '') -notmatch '(?i)refs/tags|ref_type|startsWith\s*\(\s*github\.ref') { continue }
        # Queued only from a job that can still run on a tag. Queuing before the mainline
        # skip marked a main-gated caller's callee tag-reachable, and it then failed for
        # lacking an ancestry assertion it never needs. This sits AFTER the negation and ref_name
        # predicate on purpose: moved ahead of a loose predicate, it would spread a bypass.
        $localCall = [regex]::Match($jobText, '(?m)^    uses:\s*(?:\./|\$/)\.github/workflows/(?<file>[^@\s]+)')
        if ($localCall.Success) {
            $calledPath = Join-Path $repository ('.github/workflows/' + $localCall.Groups['file'].Value)
            if (-not (Test-Path -LiteralPath $calledPath -PathType Leaf)) { throw "Tag-fired reusable workflow '$($workflow.Name)' calls missing local workflow '$calledPath'." }
            $calledFile = Get-Item -LiteralPath $calledPath
            if ($queuedTagWorkflows.Add($calledFile.FullName)) {
                $workflowQueue.Add([pscustomobject]@{ File = $calledFile; InheritedTag = $true })
            }
        }
        # A `uses:` job calls a reusable workflow and has no steps of its own, so neither
        # the publish detector nor the ancestry check can see anything. Requiring the
        # assertion inside the called workflow is the only place it can live.
        if ($jobText -match '(?m)^    uses:\s*\S') { continue }
        $steps = @(Get-Steps $entry.Value)
        $publishAt = @()
        for ($i = 0; $i -lt $steps.Count; $i++) {
            if (Test-PublishDeployStep $steps[$i]) { $publishAt += $i }
        }
        if (-not $publishAt.Count) { continue }
        $ancestryAt = @()
        for ($i = 0; $i -lt $steps.Count; $i++) {
            if (Get-AncestryForm $steps[$i] $mainline) { $ancestryAt += $i }
        }
        # At least one: a repository may keep a script gate and the inline form side by side
        # (one release repository carries both). Every recognised
        # step is validated below, and the earliest one must precede the first publish.
        if ($ancestryAt.Count -lt 1) { throw "Tag-fired publish/deploy path in job '$($entry.Key)' in '$($workflow.Name)' must have at least one ancestry assertion step." }
        # STRICTLY before, and the assertion step must not itself publish: a publish
        # command inside the ancestry step shares its index, and `-gt` on equal indexes
        # passed the ordering check while the publish ran regardless of the assertion.
        foreach ($index in $ancestryAt) {
            if ($publishAt -contains $index) {
                throw "Tag-fired job '$($entry.Key)' in '$($workflow.Name)' publishes inside its own ancestry assertion step."
            }
        }
        if ($ancestryAt[0] -gt ($publishAt | Measure-Object -Minimum).Minimum) {
            throw "Tag-fired publish/deploy path in job '$($entry.Key)' in '$($workflow.Name)' runs before ancestry is proven."
        }
        # `if: always()` (or `!cancelled()`) on a publish step means a failing ancestry
        # assertion does not stop it, so ordering proves nothing.
        foreach ($publishIndex in $publishAt) {
            if (Test-UnconditionalPublishStep $steps[$publishIndex]) {
                throw "Tag-fired job '$($entry.Key)' in '$($workflow.Name)' has a publish/deploy step that runs regardless of the ancestry assertion."
            }
        }
        for ($i = 0; $i -lt $ancestryAt[0]; $i++) {
            if (@(Get-StepCommands $steps[$i] | Where-Object { $_ -match '^dotnet restore\s+' }).Count) {
                throw "Tag-fired job '$($entry.Key)' in '$($workflow.Name)' restores before ancestry is proven."
            }
        }
        foreach ($index in $ancestryAt) {
            $command = $steps[$index]
            Assert-AncestryRunsOnTag $entry.Value $command $entry.Key $workflow.Name
            Assert-AncestryComplete $command $mainline $entry.Key $workflow.Name @($steps | Select-Object -First $index)
        }
      }
      catch { $failures.Add($_.Exception.Message) }
    }
}

$secretJobId = [regex]::Match($securityContract, 'One `(?<id>[A-Za-z0-9_-]+)` job in `ci\.yml`').Groups['id'].Value
$canonicalGitleaks = @([regex]::Matches($securityContract, '(?m)^\s*(?<command>"\$RUNNER_TEMP/gitleaks"\s+(?:git|dir)\s+.+)$') |
    ForEach-Object { $_.Groups['command'].Value.Trim() } | Select-Object -Unique)
# The secret job is the PRIVATE-repository contract (dependencies-and-security.md: "private
# repositories only"), so a public repository without one is conformant. Visibility comes
# from -Visibility or `gh`, never from a guess: unknown visibility keeps the requirement.
$secretJobStatus = 'checked'
if (-not $Visibility -and (Get-Command gh -ErrorAction SilentlyContinue)) {
    Push-Location $repository
    try {
        # Named explicitly from the audited checkout's own origin: a bare `gh repo view` reads
        # GH_REPO first, which can name a different, public repository.
        $origin = (& git --no-optional-locks -C $repository remote get-url origin 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $origin -match '^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)(?<slug>[\w.-]+/[\w.-]+?)(?:\.git)?/?$') {
            $reported = (& gh repo view $Matches.slug --json visibility --jq .visibility 2>$null | Out-String).Trim().ToLowerInvariant()
            if ($LASTEXITCODE -eq 0 -and $reported -in 'public', 'private', 'internal') { $Visibility = $reported }
        }
    }
    catch { $reported = $null } # gh failed: visibility stays unknown, which keeps the requirement
    finally { Pop-Location }
}
if ($secretJobId -and -not $jobs.Contains($secretJobId) -and $Visibility -eq 'public') { $secretJobStatus = 'not applicable: public repository' }
elseif (-not $secretJobId -or -not $jobs.Contains($secretJobId)) {
    $failures.Add("Cannot locate the scaffold-ci private secret job (repository visibility: $(if ($Visibility) { $Visibility } else { 'unknown; pass -Visibility or make gh available' })).")
}
# Three now: the pull_request range, the push range, and the checked-out tree. The
# range scan was one command reading `github.event.pull_request.base.sha`, which renders
# empty on every non-pull_request event and collapsed to a zero-commit scan that exited
# 0. Deriving the count from the reference keeps this honest if the set changes again.
elseif ($canonicalGitleaks.Count -ne 3) { $failures.Add("Expected three canonical Gitleaks invocations in scaffold-ci, derived $($canonicalGitleaks.Count).") }
else {
    $secretRuns = @(Get-RunSteps $jobs[$secretJobId])
    foreach ($command in $canonicalGitleaks) {
        $invocation = '(?m)^\s*(?:-\s*run:\s*)?' + [regex]::Escape($command) + '\s*$'
        if (-not ($secretRuns | Where-Object { $_ -match $invocation })) { $failures.Add("Private secret job is missing canonical scan: $command") }
    }
    # The pull request's own ignore files are replaced by the base branch's before any scan reads
    # them. Compared as commands, so a copy's comments and blank lines may differ.
    $restore = @([regex]::Match($securityContract, '(?ms)^ +base_tip=.*?^ +done\r?$').Value -split '\r?\n' | ForEach-Object { $_.Trim() }) -join "`n"
    if (-not $restore) { $failures.Add('scaffold-ci no longer carries the step that restores the base ignore files.') }
    else {
        $prScan = $canonicalGitleaks | Where-Object { $_.Contains('${BASE_SHA}') }
        $scripts = @($secretRuns | ForEach-Object { @($_ -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') }) -join "`n" })
        $restoreAt = [array]::FindIndex([string[]] $scripts, [Predicate[string]] { $args[0].Contains("$restore`n$prScan") })
        $treeAt = [array]::FindIndex([string[]] $scripts, [Predicate[string]] { $args[0] -match 'gitleaks"\s+dir\s' })
        if ($restoreAt -lt 0) { $failures.Add("Private secret job must restore the base branch's ignore files directly before the pull-request range scan; otherwise a pull request can exempt its own secret.") }
        elseif ($treeAt -ge 0 -and $treeAt -lt $restoreAt) { $failures.Add("Private secret job scans the tree before the base branch's ignore files are restored.") }
    }
}
# The weekly verified full-history sweep is the other half of the private secret contract
# (dependencies-and-security.md, "The sweep"). Same visibility rule: only a repository known
# to be public is waived. Presence only: its cron is per-repository by design.
$secretSweepStatus = 'checked'
if ($Visibility -eq 'public') { $secretSweepStatus = 'not applicable: public repository' }
elseif (-not (Test-Path -LiteralPath (Join-Path $repository '.github/workflows/secret-sweep.yml') -PathType Leaf)) {
    $failures.Add("Private repository is missing .github/workflows/secret-sweep.yml, the weekly verified secret sweep (copy scaffold-ci assets/secret-sweep.yml; repository visibility: $(if ($Visibility) { $Visibility } else { 'unknown' })).")
}

# Everything above read the WORKING TREE, so a matching CheckoutHeadSha proves nothing about
# staged, unstaged or untracked workflow/policy changes. Require them clean (or audit an
# isolated checkout of the SHA). A non-git directory has no HEAD to compare and is skipped;
# a git checkout whose status cannot be read fails, since its tree was never compared.
if (-not $AllowDirtyCheckout) {
    $null = & git --no-optional-locks -C $repository rev-parse --is-inside-work-tree 2>$null
    if ($LASTEXITCODE -eq 0) {
        # global.json decides the test runner and the ancestry scripts stand in for an inline
        # assertion, so both are audit inputs as much as the workflows are.
        $extraInputs = @('global.json') + @($ancestryScripts | Select-Object -Unique)
        $auditedPaths = @('.github', '.claude', '.coderabbit.yaml') + $extraInputs
        $dirty = @(& git --no-optional-locks -C $repository status --porcelain --untracked-files=all -- @auditedPaths 2>$null)
        $statusExit = $LASTEXITCODE
        # Ignored files are listed only for the paths the audit reads: a gitignored workflow
        # is read like any other, while .claude also holds ignored local state it never reads.
        # Bytecode caches from a local run of .github/scripts are never read.
        $ignored = @(& git --no-optional-locks -C $repository status --porcelain --ignored --untracked-files=all -- .github .coderabbit.yaml .claude/review-policy.json .claude/ci-budget-approval.json @extraInputs 2>$null |
            Where-Object { $_.StartsWith('!! ') -and $_ -notmatch '(^|/)__pycache__/' })
        $ignoredExit = $LASTEXITCODE
        # git status reports nothing for a path flagged assume-unchanged (lower-case tag) or
        # skip-worktree (S), whatever its working-tree content.
        $flagged = @(& git --no-optional-locks -C $repository ls-files -v -- @auditedPaths 2>$null |
            Where-Object { $_ -cmatch '^(?:[a-z]|S) ' })
        $flagExit = $LASTEXITCODE
        if ($statusExit -ne 0 -or $ignoredExit -ne 0 -or $flagExit -ne 0) {
            $failures.Add("git status failed in the audited checkout (exit $statusExit/$ignoredExit/$flagExit), so its working tree could not be compared with HEAD.")
        }
        elseif ($dirty.Count -or $ignored.Count -or $flagged.Count) {
            $failures.Add("Audited files differ from the checkout HEAD (staged, unstaged, untracked, ignored, or flagged assume-unchanged/skip-worktree): $((@($dirty) + @($ignored) + @($flagged) | Select-Object -First 5) -join '; '). Commit or stash them, clear the index flags, or audit an isolated checkout.")
        }
    }
}

# Same contract as before for callers: a failing audit throws (non-zero exit under
# -File), a passing one returns the status object. The message now lists EVERY failure,
# one per line, instead of only the first.
if ($failures.Count) {
    throw "Scaffold contract failed $($failures.Count) check(s):`n" + (($failures | ForEach-Object { "  - $_" }) -join "`n")
}
# Required job NAMES are read from this checkout while the evidence measures
# ExpectedHeadSha, so the checkout's own HEAD is recorded beside them.
$checkoutHead = (& git -C $repository rev-parse HEAD 2>$null)
[pscustomobject]@{
    Status = $costEvidence.Status
    Repository = $repository
    CheckoutHeadSha = if ($LASTEXITCODE -eq 0 -and $checkoutHead) { ([string] $checkoutHead).Trim() } else { $null }
    CostEvidence = $costEvidence
    # Read by a person, not a gate. ExtendedAssets and a not-applicable SecretJob are passes that
    # rest on less than a full check; MtpJobsWithoutPerTestCeiling, like a NOT_MEASURED
    # CostEvidence, is a coverage gap to report as unmeasured, not clean.
    ExtendedAssets = @($extendedAssets)
    SecretJob = $secretJobStatus
    SecretSweep = $secretSweepStatus
    MtpJobsWithoutPerTestCeiling = @($mtpUnmeasured)
}
