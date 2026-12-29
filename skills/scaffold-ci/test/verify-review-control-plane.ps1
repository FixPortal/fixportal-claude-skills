$ErrorActionPreference = 'Stop'
$root = Resolve-Path (Join-Path $PSScriptRoot '..')
$text = @(
    Get-Content (Join-Path $root 'SKILL.md') -Raw
    Get-ChildItem (Join-Path $root 'references') -Filter '*.md' | ForEach-Object { Get-Content $_.FullName -Raw }
) -join "`n"

# .gitignore was removed from the review-policy `high` list on 2026-08-02 and replaced
# by a CI guard. scaffold-ci/assets/review-policy.example.json says verbatim:
# "Do NOT re-add .gitignore here without first checking whether that CI guard is
# present in the repo." Scaffolding it HIGH reintroduces a superseded rule and bills a
# metered CodeRabbit review for every trivial ignore edit.
if ($text -match '`\.claude/review-policy\.json`\s*\r?\n?\s*itself, `\.coderabbit\.yaml`, and `\.gitignore`') {
    throw "SKILL.md still mandates .gitignore in the review control plane's HIGH list"
}

# The guard workflow that replaced it must be scaffolded as its own control surface.
foreach ($needle in 'review-policy-guard.yml',
                    'git check-ignore --no-index',
                    'review-tier.yml') {
    if ($text -notmatch [regex]::Escape($needle)) {
        throw "SKILL.md missing the review-policy guard: $needle"
    }
}

# The guard and the policy example must SHIP with the skill, at the cross-CLI canonical
# path. They previously lived only under ~/.claude/resources/, which no non-Claude runtime
# can resolve - so a Codex/Kimi/Antigravity caller following this skill got an ad-hoc
# policy or none, and a repo with no policy tiers every PR NORMAL: the exact failure the
# section exists to prevent. ci-workflow.md already states the rule ("not any single
# runtime's skills root"); this holds the assets to it.
$assets = Join-Path $root 'assets'
foreach ($asset in 'review-policy-guard.yml', 'review-policy.example.json', 'review-tier.yml', 'assert_gate_coverage.py', 'assert_workflow_hygiene.py') {
    if (-not (Test-Path -LiteralPath (Join-Path $assets $asset) -PathType Leaf)) {
        throw "scaffold-ci must ship $asset under assets/, not reference a runtime-specific path"
    }
}
# Repository files are read from the nearest directory above the skill that holds `.github`:
# one level up here, two in the public mirror's skills/<skill> layout (R-D L12).
$repoRoot = $root.Path
while ($repoRoot -and -not (Test-Path -LiteralPath (Join-Path $repoRoot '.github') -PathType Container)) { $repoRoot = Split-Path $repoRoot -Parent }
if (-not $repoRoot) { throw "no directory above $root holds .github; cannot locate the repository root" }
$republished = $repoRoot -ne (Split-Path $root.Path -Parent)
$repoCodeRabbit = Get-Content (Join-Path $repoRoot '.coderabbit.yaml') -Raw
if (-not $repoCodeRabbit.Contains('labels: ["review-high", "review-high-manual"]')) {
    throw 'the repository CodeRabbit config must enable both the tier label and manual HIGH override'
}
if ($text -match [regex]::Escape('~/.claude/resources/')) {
    throw 'scaffold-ci cites a Claude-only asset path; use ~/.agents/skills/scaffold-ci/assets/'
}

# The guard must be COPIED, not paraphrased. An inlined snippet drifted from the asset and
# silently lost four of its checks; these are the ones that were missing.
$guard = Get-Content (Join-Path $assets 'review-policy-guard.yml') -Raw
$tierWorkflow = Get-Content (Join-Path $assets 'review-tier.yml') -Raw
if ($tierWorkflow -notmatch '\.previous_filename') {
    throw 'review-tier.yml must include previous_filename so renames retain HIGH coverage'
}
# Each type is an event after which the label can be wrong: without `unlabeled`, taking review-high
# off a HIGH pull request sticks; `labeled` stays out because this workflow applies the label.
$tierTypes = [regex]::Match($tierWorkflow, '(?m)^  pull_request_target:\r?\n    types: \[(?<types>[^\]]*)\]').Groups['types'].Value
$tierTypeSet = @($tierTypes -split ',' | ForEach-Object { $_.Trim() } | Sort-Object) -join ' '
if ($tierTypeSet -cne 'edited opened ready_for_review reopened synchronize unlabeled') {
    throw "review-tier.yml must run on opened, reopened, synchronize, edited, unlabeled and ready_for_review; got '$tierTypeSet'"
}
# That a leading **/ also matches repository-root files is asserted by EXECUTING the match
# block below ('**/secrets.json' vs 'secrets.json', and the doubled '**/**/' cases), not by
# grepping for one spelling of the suffix strip.
# That renames keep HIGH, and that the completeness count is of FILES rather than of names,
# is asserted by executing the enumeration and match blocks below, not by grepping for a
# particular jq spelling.
foreach ($needle in 'cancel-in-progress: false', 'trap tier_high_on_failure ERR', 'tier_high_on_failure', 'review-high-manual', 'Could not enumerate the complete changed-file list') {
    if ($tierWorkflow -notmatch [regex]::Escape($needle)) {
        throw "review-tier.yml is missing fail-high control: $needle"
    }
}

# The completeness check, EXECUTED rather than grepped: the shipped enumeration block runs
# under bash with `gh` stubbed to return a chosen changed_files and file count. The files
# endpoint stops at 3000, and whether changed_files is capped there too is unverified, so
# an enumeration that reaches 3000 must tier HIGH even when the two counts agree.
$bash = Get-Command bash -ErrorAction SilentlyContinue
$block = [regex]::Match($tierWorkflow, '(?ms)^(?<i>[ ]+)if ! expected=\$\(gh api.*?^\k<i>fi\r?$')
if (-not $block.Success) { throw 'review-tier.yml: could not locate the changed-file enumeration block' }
if (-not $bash) {
    Write-Host 'SKIP: no bash on this host; review-tier enumeration block not executed'
}
else {
    $indent = $block.Groups['i'].Value.Length
    $body = ($block.Value -split '\r?\n' | ForEach-Object { if ($_.Length -ge $indent) { $_.Substring($indent) } else { $_.TrimStart() } }) -join "`n"
    foreach ($case in @(
        @{ Expected = 0;    Retrieved = 0;    High = 'false'; Why = 'a PR with no changed files' },
        @{ Expected = 2;    Retrieved = 2;    High = 'false'; Why = 'a small, complete list' },
        @{ Expected = 5;    Retrieved = 4;    High = 'true';  Why = 'a short enumeration' },
        @{ Expected = 3000; Retrieved = 3000; High = 'true';  Why = 'an enumeration at the 3000-file ceiling with matching counts' },
        @{ Expected = 3500; Retrieved = 3000; High = 'true';  Why = 'an enumeration capped below changed_files' },
        # `[ 1 -ne null ]` returns 2,
        # which inside `if` counts as FALSE -- the completeness check silently did
        # nothing. The case guard tiers HIGH on any non-numeric count instead.
        @{ Expected = 'null'; Retrieved = 1; High = 'true'; Why = 'a non-numeric changed_files (null)' }
    )) {
        $script = @"
set -euo pipefail
GITHUB_REPOSITORY=o/r PR_NUMBER=1 high=false
gh() { case "`$*" in *'/files'*) seq 1 $($case.Retrieved) | sed 's/^/f/' ;; *) echo $($case.Expected) ;; esac; }
$body
echo "HIGH=`$high"
"@
        $out = ($script -replace "`r", '') | & $bash.Source -s 2>&1 | Out-String
        if ($out -notmatch "HIGH=$($case.High)\b") {
            throw "review-tier.yml tiered $($case.Why) wrong (expected high=$($case.High)):`n$out"
        }
    }
    # A RENAME is one file with two names: the count must not double (which would force every
    # rename HIGH), while the match list must carry the vacated path (so moving a HIGH file
    # out of its tier still tiers HIGH). Enumeration and match run together here.
    if (-not $match) { $match = [regex]::Match($tierWorkflow, '(?ms)^(?<i>[ ]+)if ! \$high; then.*?^\k<i>fi\r?$') }
    $rIndent = $match.Groups['i'].Value.Length
    $rMatch = ($match.Value -split '\r?\n' | ForEach-Object { if ($_.Length -ge $rIndent) { $_.Substring($rIndent) } else { $_.TrimStart() } }) -join "`n"
    foreach ($case in @(
        @{ Records = 'moved/policy.json\t.claude/review-policy.json'; High = 'true';  Why = 'a rename out of a HIGH path' },
        @{ Records = 'src/b.cs\tsrc/a.cs';                             High = 'false'; Why = 'a rename between NORMAL paths, counted once' }
    )) {
        $script = @"
set -euo pipefail
GITHUB_REPOSITORY=o/r PR_NUMBER=1 high=false
patterns='.claude/review-policy.json'
gh() { case "`$*" in *'/files'*) printf '$($case.Records)\n' ;; *) echo 1 ;; esac; }
$body
$rMatch
echo "HIGH=`$high"
"@
        $out = ($script -replace "`r", '') | & $bash.Source -s 2>&1 | Out-String
        if ($out -notmatch "HIGH=$($case.High)\b") {
            throw "review-tier.yml tiered $($case.Why) wrong (expected high=$($case.High)):`n$out"
        }
    }

    # The changed-file list is enumerated ONCE: a second paginated call doubled the API
    # cost and let the count and the list disagree mid-run.
    $filesCalls = [regex]::Matches($block.Value, 'pulls/\$PR_NUMBER/files').Count
    if ($filesCalls -ne 1) {
        throw "review-tier.yml must enumerate the changed files once; found $filesCalls /files call(s)"
    }

    # The pattern match, EXECUTED: the block translates each glob with the hook's
    # glob_to_regex (copied verbatim), so a mid-pattern `**/` matches zero directories
    # as well as many and a lone `*`/`?` matches WITHIN one path segment.
    # A lone `*` must stop at `/`; the `infra/*` case below checks that boundary
    # so the server, hook and checker agree.
    $match = [regex]::Match($tierWorkflow, '(?ms)^(?<i>[ ]+)if ! \$high; then.*?^\k<i>fi\r?$')
    if (-not $match.Success) { throw 'review-tier.yml: could not locate the pattern-match block' }
    $mIndent = $match.Groups['i'].Value.Length
    $mBody = ($match.Value -split '\r?\n' | ForEach-Object { if ($_.Length -ge $mIndent) { $_.Substring($mIndent) } else { $_.TrimStart() } }) -join "`n"
    foreach ($case in @(
        @{ Pattern = 'deploy/**/certs/**'; File = 'deploy/certs/a.pem';         High = 'true';  Why = 'mid-pattern ** at zero depth' },
        @{ Pattern = 'deploy/**/certs/**'; File = 'deploy/prod/eu/certs/a.pem'; High = 'true';  Why = 'mid-pattern ** at depth' },
        @{ Pattern = '**/secrets.json';    File = 'secrets.json';               High = 'true';  Why = 'leading ** at the root' },
        @{ Pattern = 'infra/*';            File = 'infra/a/b.bicep';            High = 'false'; Why = 'a lone * no longer crosses /' },
        @{ Pattern = 'tools/*.ps1';        File = 'tools/sub/x.ps1';            High = 'false'; Why = 'a single * must stop at the next /' },
        @{ Pattern = 'deploy/**/certs/**'; File = 'deploy/foocerts/a.pem';      High = 'false'; Why = 'a sibling directory whose name merely ends in certs' },
        @{ Pattern = 'a/**/b/**/c';        File = 'a/b/x/c';                    High = 'true';  Why = 'two embedded ** segments, one at zero depth' },
        @{ Pattern = '**/scripts/**/*.py'; File = 'scripts/foo.py';             High = 'true';  Why = 'leading AND mid ** both at zero depth' },
        @{ Pattern = '**/scripts/**/*.py'; File = 'a/scripts/foo.py';           High = 'true';  Why = 'leading ** at depth, mid ** at zero depth' },
        @{ Pattern = '**/scripts/**/*.py'; File = 'xscripts/foo.py';            High = 'false'; Why = 'a sibling of the combined pattern' },
        @{ Pattern = '**/**/secrets.yml';  File = 'secrets.yml';                High = 'true';  Why = 'a doubled leading **/ at the root' },
        @{ Pattern = '**/**/secrets.yml';  File = 'a/secrets.yml';              High = 'true';  Why = 'a doubled leading **/ at depth one' },
        @{ Pattern = 'deploy/**/certs/**'; File = 'docs/readme.md';             High = 'false'; Why = 'an unrelated path' }
    )) {
        $script = @"
set -euo pipefail
high=false
patterns='$($case.Pattern)'
files='$($case.File)'
$mBody
echo "HIGH=`$high"
"@
        $out = ($script -replace "`r", '') | & $bash.Source -s 2>&1 | Out-String
        if ($out -notmatch "HIGH=$($case.High)\b") {
            throw "review-tier.yml matched $($case.Why) wrong ($($case.Pattern) vs $($case.File), expected high=$($case.High)):`n$out"
        }
    }

    # A label-read failure on a NORMAL PR keeps HIGH coverage AND fails the job, like
    # every other failure path.
    $label = [regex]::Match($tierWorkflow, '(?ms)^(?<i>[ ]+)if \$high; then.*?^\k<i>fi\r?$')
    if (-not $label.Success) { throw 'review-tier.yml: could not locate the label block' }
    $lIndent = $label.Groups['i'].Value.Length
    $lBody = ($label.Value -split '\r?\n' | ForEach-Object { if ($_.Length -ge $lIndent) { $_.Substring($lIndent) } else { $_.TrimStart() } }) -join "`n"
    $script = @"
set -euo pipefail
GITHUB_REPOSITORY=o/r PR_NUMBER=1 high=false
tier_high_on_failure() { echo TIERED_HIGH; }
gh() { case "`$*" in 'pr view'*) return 1 ;; *) return 0 ;; esac; }
$lBody
echo REACHED_END
"@
    $out = ($script -replace "`r", '') | & $bash.Source -s 2>&1 | Out-String
    $code = $LASTEXITCODE
    if ($out -notmatch 'TIERED_HIGH' -or $code -eq 0 -or $out -match 'REACHED_END') {
        throw "a label-read failure must apply HIGH and fail the job (exit $code):`n$out"
    }

    # --- matcher cost, bot skip, bracket globs --------------------------------------------
    function Get-Block([string] $Text, [string] $StartPattern) {
        $m = [regex]::Match($Text, "(?ms)^(?<i>[ ]+)$StartPattern.*?^\k<i>fi\r?$")
        if (-not $m.Success) { throw "review-tier.yml: could not locate the block starting /$StartPattern/" }
        $n = $m.Groups['i'].Value.Length
        return ($m.Value -split '\r?\n' | ForEach-Object { if ($_.Length -ge $n) { $_.Substring($n) } else { $_.TrimStart() } }) -join "`n"
    }
    function Invoke-Bash([string] $Script) { ($Script -replace "`r", '') | & $bash.Source -s 2>&1 | Out-String }

    # M5: the matcher greps the whole path list once per GLOB, not once per path x glob pair.
    # 200 paths x 20 globs was 4,000 greps (and 4,000 seds); it must stay at one per glob.
    $counted = @'
set -euo pipefail
high=false
CALLS=$(mktemp)
grep() { echo g >> "$CALLS"; command grep "$@"; }
files=$(seq 1 200 | sed 's#^#src/dir/f#; s#$#.cs#')
patterns=__PATTERNS__
__BODY__
echo "HIGH=$high"
echo "GREPS=$(wc -l < "$CALLS" | tr -d ' ')"
'@
    $none = "`$(seq 1 20 | sed 's#^#zzz#; s#`$#/**#')"
    $out = Invoke-Bash $counted.Replace('__PATTERNS__', $none).Replace('__BODY__', $mBody)
    if ($out -notmatch 'HIGH=false\b') { throw "M5: 20 globs matching none of 200 paths must stay NORMAL:`n$out" }
    $greps = [int]([regex]::Match($out, 'GREPS=(\d+)').Groups[1].Value)
    if ($greps -gt 20) { throw "M5: the matcher ran $greps greps for 20 globs over 200 paths; it must run one per glob:`n$out" }
    $last = "`$(printf 'zzz/**\nsrc/dir/f200.cs\n')"
    if ((Invoke-Bash $counted.Replace('__PATTERNS__', $last).Replace('__BODY__', $mBody)) -notmatch 'HIGH=true\b') { throw 'M5: a glob matching only the LAST path must still tier HIGH' }

    # A grep error (exit 2: a regex it cannot compile) is not "no match": it fails closed to HIGH.
    $grepError = @'
set -euo pipefail
high=false
grep() { return 2; }
files='src/a.cs'
patterns='docs/**'
__BODY__
echo "HIGH=$high"
'@
    $out = Invoke-Bash $grepError.Replace('__BODY__', $mBody)
    if ($out -notmatch 'HIGH=true\b' -or $out -notmatch 'failing closed') { throw "a grep error in the matcher must fail closed to HIGH with a warning:`n$out" }

    # M5: the 3000 guard counts paths after rename expansion. 1,600 renames are 1,600 records
    # (under the ceiling) but 3,200 paths for the matcher to walk.
    $renames = @'
set -euo pipefail
GITHUB_REPOSITORY=o/r PR_NUMBER=1 high=false
gh() { case "$*" in *'/files'*) for i in $(seq 1 __N__); do printf 'n%s\to%s\n' "$i" "$i"; done ;; *) echo __N__ ;; esac; }
__BODY__
echo "HIGH=$high"
'@
    foreach ($case in @(@{ N = 1600; High = 'true' }, @{ N = 100; High = 'false' })) {
        $out = Invoke-Bash $renames.Replace('__N__', [string]$case.N).Replace('__BODY__', $body)
        if ($out -notmatch "HIGH=$($case.High)\b") { throw "M5: $($case.N) renames should give high=$($case.High) (the guard counts paths, not records):`n$out" }
    }

    # L5 + XL9: a dependency-bot PR skips classification AND sheds a stale review-high label --
    # but only while every commit is the bot's. A maintainer commit on a bot branch (a pinned
    # toolchain bump that needs a HIGH-tier script edit) was skipped too, so it merged
    # untiered (consumer review run 20261121T000254Z, D2-AR-1). An unreadable commit list,
    # or a commit with no linked login, counts as not the bot's: classification fails closed.
    if ($tierWorkflow -notmatch '(?m)^\s+bot_author_mixed=false\s*$' -or $tierWorkflow -notmatch '(?m)^\s+commits_unreadable=false\s*$') {
        throw 'D2-AR-1: review-tier.yml must initialise bot_author_mixed=false and commits_unreadable=false before the bot-author check'
    }
    $skip = Get-Block $tierWorkflow 'if \[ "\$PR_AUTHOR" ='
    foreach ($case in @(
        @{ Author = 'dependabot[bot]'; Commits = 'dependabot[bot]', 'dependabot[bot]'; Skipped = $true;  Mixed = 'false'; Why = 'an all-bot Dependabot PR' },
        @{ Author = 'renovate[bot]';   Commits = 'renovate[bot]';                      Skipped = $true;  Mixed = 'false'; Why = 'an all-bot Renovate PR' },
        @{ Author = 'dependabot[bot]'; Commits = 'dependabot[bot]', 'octocat';         Skipped = $false; Mixed = 'true';  Why = 'a Dependabot PR carrying a maintainer commit' },
        @{ Author = 'dependabot[bot]'; Commits = 'dependabot[bot]', '<unknown>';       Skipped = $false; Mixed = 'true';  Why = 'a Dependabot PR with a commit that has no linked login' },
        @{ Author = 'dependabot[bot]'; Fail = $true;                                   Skipped = $false; Mixed = 'true';  Why = 'a Dependabot PR whose commit list cannot be read' },
        # The commits endpoint stops at 250 even under --paginate, so a list shorter than the
        # PR's own commit count is not evidence that the rest are the bot's (code
        # review). Not "unreadable" either: a re-run returns the same truncated list.
        @{ Author = 'dependabot[bot]'; Commits = 'dependabot[bot]', 'dependabot[bot]'; Total = '3'; Skipped = $false; Mixed = 'true'; Why = 'a Dependabot PR whose commit list is truncated' },
        @{ Author = 'dependabot[bot]'; Commits = 'dependabot[bot]'; TotalFail = $true; Unreadable = 'true'; Skipped = $false; Mixed = 'true'; Why = 'a Dependabot PR whose commit count cannot be read' },
        @{ Author = 'octocat';         Commits = 'octocat';                            Skipped = $false; Mixed = 'false'; Why = 'a human-authored PR' }
    )) {
        $commitsArm = if ($case.Fail) { 'return 1' } else { "printf '%s\n' $(($case.Commits | ForEach-Object { "'$_'" }) -join ' ')" }
        $total = if ($case.Total) { $case.Total } elseif ($case.Commits) { [string]@($case.Commits).Count } else { '0' }
        $totalArm = if ($case.TotalFail) { 'return 1' } else { "echo $total" }
        $out = Invoke-Bash @"
set -euo pipefail
PR_AUTHOR='$($case.Author)' GITHUB_REPOSITORY=o/r PR_NUMBER=1 bot_author_mixed=false commits_unreadable=false
LOG=`$(mktemp); trap 'cat "`$LOG"' EXIT
gh() { echo "GH:`$*" >> "`$LOG"; case "`$*" in *'/commits'*) $commitsArm ;; *'--jq .commits') $totalArm ;; esac; }
$skip
echo "AFTER MIXED=`$bot_author_mixed UNREADABLE=`$commits_unreadable"
"@
        $removed = $out -match 'GH:pr edit 1 --repo o/r --remove-label review-high'
        $reached = $out -match 'AFTER'
        if ($case.Skipped -and (-not $removed -or $reached)) { throw "L5/XL9: $($case.Why) must skip classification and remove review-high:`n$out" }
        if (-not $case.Skipped -and ($removed -or -not $reached)) { throw "L5/XL9/D2-AR-1: $($case.Why) must fall through to classification:`n$out" }
        $unreadable = if ($case.Fail) { 'true' } elseif ($case.Unreadable) { $case.Unreadable } else { 'false' }
        if ($reached -and $out -notmatch "AFTER MIXED=$($case.Mixed) UNREADABLE=$unreadable\b") { throw "D2-AR-1: $($case.Why) must leave bot_author_mixed=$($case.Mixed) commits_unreadable=${unreadable}:`n$out" }
    }

    # D2-AR-1, the HIGH half: a mixed-author bot PR that touches a HIGH path cannot get the
    # review HIGH requires (CodeRabbit refuses bot-authored PRs), so the job fails, naming the
    # remedy, instead of pinning a label no reviewer will honour. A human PR is labelled as before.
    $hb = Get-Block $tierWorkflow 'if \$high; then'
    # A commit list that could not be read is not evidence of a maintainer commit: that case
    # fails too (it cannot be shown to be bot-only), but asks for a re-run instead.
    foreach ($case in @(
        @{ Mixed = 'true';  Unreadable = 'false'; Fails = $true;  Remedy = 'pull request a maintainer opens'; Why = 'a mixed-author bot PR on a HIGH path' },
        @{ Mixed = 'true';  Unreadable = 'true';  Fails = $true;  Remedy = 'Re-run this job';                 Why = 'a bot PR whose commits could not be read, on a HIGH path' },
        @{ Mixed = 'false'; Unreadable = 'false'; Fails = $false; Remedy = '';                                Why = 'a human PR on a HIGH path' }
    )) {
        $out = Invoke-Bash @"
set -euo pipefail
GITHUB_REPOSITORY=o/r PR_NUMBER=1 PR_AUTHOR='dependabot[bot]' high=true bot_author_mixed=$($case.Mixed) commits_unreadable=$($case.Unreadable)
tier_high_on_failure() { echo TIERED_HIGH; }
gh() { echo "GH:`$*"; }
$hb
echo REACHED_END
"@
        $code = $LASTEXITCODE
        $labelled = $out -match 'GH:pr edit 1 --repo o/r --add-label review-high'
        if ($case.Fails -and ($code -eq 0 -or $labelled -or $out -notmatch [regex]::Escape($case.Remedy))) {
            throw "D2-AR-1: $($case.Why) must fail without labelling and name the remedy (exit $code):`n$out"
        }
        if (-not $case.Fails -and ($code -ne 0 -or -not $labelled -or $out -notmatch 'REACHED_END')) {
            throw "D2-AR-1: $($case.Why) must be labelled review-high as before (exit $code):`n$out"
        }
    }

    # L7 (server half): a bracket or brace entry on the base ref fails closed, loudly.
    $bracket = Get-Block $tierWorkflow "if grep -q '\[\[\{\]' <<< `"\`$patterns`"; then"
    foreach ($case in @(@{ P = 'src/[ab].cs'; Fails = $true }, @{ P = 'src/{a,b}.cs'; Fails = $true }, @{ P = 'src/**/*.cs'; Fails = $false })) {
        $out = Invoke-Bash @"
set -euo pipefail
BASE_REF=main
tier_high_on_failure() { echo TIERED_HIGH; }
patterns='$($case.P)'
$bracket
echo REACHED_END
"@
        if ($case.Fails -and ($out -notmatch 'TIERED_HIGH' -or $out -match 'REACHED_END')) { throw "L7: policy entry '$($case.P)' must fail closed:`n$out" }
        if (-not $case.Fails -and $out -notmatch 'REACHED_END') { throw "L7: policy entry '$($case.P)' is valid and must not fail:`n$out" }
    }
}

# L7 (PR-time half): the policy guard rejects a bracket or brace glob where the policy is edited.
$jq = Get-Command jq -ErrorAction SilentlyContinue
$guardJq = [regex]::Match($guard, "if ! jq -e '(?<f>[^']*test\([^']*)' `"\`$policy`"")
if (-not $guardJq.Success) { throw 'review-policy-guard.yml has lost its bracket/brace glob check' }
if (-not $jq) { Write-Host 'SKIP: no jq on this host; the guard bracket check was not executed' }
else {
    foreach ($case in @(
        @{ Policy = '{"high":["a/[ab].cs"]}';                  Ok = $false },
        @{ Policy = '{"high":["a/{x,y}.cs"]}';                 Ok = $false },
        @{ Policy = '{"high":["a/**"],"low":["docs/[x].md"]}'; Ok = $false },
        @{ Policy = '{"high":["a/**","b/*.cs"],"low":["docs/**"]}'; Ok = $true },
        @{ Policy = '{"high":["a/**"]}';                       Ok = $true }
    )) {
        $file = New-TemporaryFile
        try {
            Set-Content -LiteralPath $file -Value $case.Policy -NoNewline
            & $jq.Source -e $guardJq.Groups['f'].Value $file *> $null
            if (($LASTEXITCODE -eq 0) -ne $case.Ok) { throw "L7: the guard's glob check gave exit $LASTEXITCODE for $($case.Policy)" }
        }
        finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    }
}

# review-tier.yml's two jq programs are EXTRACTED from the workflow and run
# here, so what is tested is what ships. jq runs the first on the runner; gh's --jq runs the second.
$highJq = [regex]::Match($tierWorkflow, "if ! patterns=\`$\(jq -r '(?<f>[^']+)' <<< `"\`$policy`" 2>/dev/null\); then")
if (-not $highJq.Success) { throw 'review-tier.yml: could not locate the status-checked extraction of the high patterns' }
$commitJq = [regex]::Match($tierWorkflow, "pulls/\`$PR_NUMBER/commits`" --paginate --jq '(?<f>[^']+)'")
if (-not $commitJq.Success) { throw 'review-tier.yml: could not locate the jq program that reads the pull request commits' }
if (-not $jq) { Write-Host 'SKIP: no jq on this host; the review-tier jq programs were not executed' }
else {
    # `.high[]` exits 0 on an OBJECT and returns its values as patterns, so a malformed
    # policy was tiered against whatever those values were. Only an array may yield patterns;
    # every other shape must make jq fail, which the step turns into a fail-closed exit.
    foreach ($case in @(
        @{ Policy = '{"high":["a/**","b.cs"]}'; Ok = $true; Patterns = 'a/**', 'b.cs' },
        @{ Policy = '{"high":[]}';              Ok = $true; Patterns = @() },
        @{ Policy = '{"high":{"x":"src/**"}}';  Ok = $false },
        @{ Policy = '{"high":"src/**"}';        Ok = $false },
        @{ Policy = '{"high":null}';            Ok = $false },
        @{ Policy = '{"low":[]}';               Ok = $false }
    )) {
        $out = @($case.Policy | & $jq.Source -r $highJq.Groups['f'].Value 2>$null)
        if (($LASTEXITCODE -eq 0) -ne $case.Ok) { throw "The high-pattern filter gave exit $LASTEXITCODE for $($case.Policy); only an array may yield patterns" }
        if ($case.Ok -and ($out -join '|') -cne ($case.Patterns -join '|')) { throw "The high-pattern filter read '$($out -join '|')' from $($case.Policy)" }
    }

    # The bot skip counted a commit as the bot's on author.login alone, which anyone can
    # set and which amending or rebasing a bot commit keeps. The program prints the author's
    # login only for a commit GitHub verified whose committer is that login or web-flow, and
    # one line per commit either way, so the count check against the PR's commits still holds.
    foreach ($case in @(
        @{ Author = 'dependabot[bot]'; Committer = 'web-flow';        Verified = $true;  Own = $true;  Why = 'a Dependabot commit as GitHub records it' },
        @{ Author = 'renovate[bot]';   Committer = 'renovate[bot]';   Verified = $true;  Own = $true;  Why = 'a verified commit the bot also committed' },
        @{ Author = 'dependabot[bot]'; Committer = 'octocat';         Verified = $false; Own = $false; Why = 'a bot commit a maintainer amended or rebased' },
        @{ Author = 'dependabot[bot]'; Committer = 'octocat';         Verified = $true;  Own = $false; Why = 'an amended bot commit the maintainer signed' },
        @{ Author = 'dependabot[bot]'; Committer = 'web-flow';        Verified = $false; Own = $false; Why = 'a forged web-flow committer with no valid signature' },
        @{ Author = 'dependabot[bot]'; Committer = 'dependabot[bot]'; Verified = $false; Own = $false; Why = 'a forged bot committer with no valid signature' },
        @{ Author = 'dependabot[bot]'; Committer = $null;             Verified = $true;  Own = $false; Why = 'a bot commit whose committer has no linked login' },
        @{ Author = $null;             Committer = $null;             Verified = $true;  Own = $false; Why = 'a commit with no linked login at all' }
    )) {
        $commits = ConvertTo-Json -Compress -Depth 4 @(@{
            author    = if ($case.Author) { @{ login = $case.Author } }
            committer = if ($case.Committer) { @{ login = $case.Committer } }
            commit    = @{ verification = @{ verified = $case.Verified } }
        })
        $out = @($commits | & $jq.Source -r $commitJq.Groups['f'].Value)
        if ($LASTEXITCODE -ne 0 -or $out.Count -ne 1 -or -not $out[0]) { throw "The commit program must print one line per commit; got '$($out -join '|')' (exit $LASTEXITCODE) for $($case.Why)" }
        if (($out[0] -ceq $case.Author) -ne $case.Own) { throw "$($case.Why) must $(if ($case.Own) { 'count' } else { 'not count' }) as its author's own commit; the program printed '$($out[0])'" }
    }
}

# XL10: the safety comment must not claim that every read is against the base ref; PR metadata
# (changed files, labels, author) is read through the API too.
if ($tierWorkflow -match 'every read is an API call against the base ref') {
    throw 'XL10: review-tier.yml still claims every read is against the base ref'
}
foreach ($check in '-s "$policy"', 'length == 1 and (.[0] | type) == "object"', 'has("high")', 'permissions:') {
    if ($guard -notmatch [regex]::Escape($check)) {
        throw "the shipped review-policy guard has lost a content check: $check"
    }
}
# The optional-files loop, EXECUTED in a fixture repo. `[ -f NuGet.config ]` is true for a
# tracked lowercase nuget.config on a case-insensitive filesystem (Windows, macOS), so the
# guard demanded a path the repo does not have. The check must be case-exact: it asks git
# what is tracked. The second and third cases keep the guard strict (no weakening).
# Everything from that loop to the step's success line runs, so the nested .npmrc check is included.
$optionalLoop = [regex]::Match($guard, '(?s)for required in \.claude/ci-budget-approval\.json.*?(?=\n\s*echo "Review policy is tracked)')
if (-not $optionalLoop.Success) { throw 'review-policy-guard.yml: could not locate the optional-files checks' }
# Git for Windows bash, not the WSL launcher Get-Command finds first on this box: the fixture
# needs a Windows path and the host's real (case-insensitive) filesystem semantics.
# On Windows there is no fallback: the bash Get-Command finds is the WSL launcher, which
# cannot cd to the Windows path the fixture builds (R-D XL25).
# ProgramFiles is empty off Windows, where Join-Path would throw; there the $bash fallback applies.
$gitBash = @(if ($IsWindows) { Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Git\bin\bash.exe' }) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $gitBash -and $bash -and -not $IsWindows) { $gitBash = $bash.Source }
# This mirror does not publish the run-tests skill, so the cleanup guard ships beside this test.
. (Join-Path $PSScriptRoot 'Remove-OwnedTempTree.ps1')
if (-not $gitBash) { Write-Host 'SKIP: no usable bash on this host; optional-files loop not executed' }
else {
    foreach ($case in @(
        @{ Tracked = 'nuget.config'; High = @('nuget.config');  Ok = $true;  Why = 'tracked nuget.config, listed as nuget.config (the false positive on a case-insensitive fs)' },
        @{ Tracked = 'nuget.config'; High = @();                Ok = $false; Why = 'tracked nuget.config missing from high' },
        @{ Tracked = 'NuGet.config'; High = @();                Ok = $false; Why = 'tracked NuGet.config missing from high' },
        @{ Tracked = 'NuGet.config'; High = @('NuGet.config');  Ok = $true;  Why = 'tracked NuGet.config, listed as NuGet.config' },
        @{ Tracked = '.npmrc';       High = @();                Ok = $false; Why = 'tracked root .npmrc missing from high' },
        @{ Tracked = 'web/.npmrc';   High = @('.npmrc');        Ok = $false; Why = 'tracked web/.npmrc with only the root .npmrc in high' },
        @{ Tracked = 'web/.npmrc';   High = @('web/.npmrc');    Ok = $true;  Why = 'tracked web/.npmrc, listed as web/.npmrc' },
        @{ Tracked = 'a/b c/.npmrc'; High = @();                Ok = $false; Why = 'tracked .npmrc two levels down, in a directory with a space' },
        @{ Tracked = 'web/x.npmrc';  High = @();                Ok = $true;  Why = 'a file whose name only ends in .npmrc' }
    )) {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("guard-case-" + [guid]::NewGuid().ToString('N'))
        # Cleanup is armed only once this run has created the directory (R-D L1), and goes
        # through Remove-OwnedTempTree, which re-checks the path and prints it.
        $created = $false
        try {
            New-Item -ItemType Directory -Path $dir | Out-Null
            $created = $true
            $dirBash = $dir -replace '\\', '/'
            $policyJson = (@{ high = @($case.High) } | ConvertTo-Json -Compress)
            # The loop under test calls jq; a bash without it would make `! jq ...` true and
            # the verdicts meaningless (R-D XL25).
            $script = @"
set -euo pipefail
command -v jq >/dev/null 2>&1 || { echo SKIP_NO_JQ; exit 0; }
cd '$dirBash'
git init -q .
mkdir -p .claude
printf '%s' '$policyJson' > .claude/review-policy.json
mkdir -p "`$(dirname '$($case.Tracked)')"
echo '<configuration/>' > '$($case.Tracked)'
git add -A
policy=.claude/review-policy.json
$($optionalLoop.Value)
echo GUARD_PASSED
"@
            $out = ($script -replace "`r", '') | & $gitBash -s 2>&1 | Out-String
            if ($out -match 'SKIP_NO_JQ') { Write-Host 'SKIP: the bash on this host has no jq; optional-files loop not executed'; break }
            if (($out -match 'GUARD_PASSED') -ne $case.Ok) {
                throw "optional-files loop gave the wrong verdict for $($case.Why) (expected pass=$($case.Ok)):`n$out"
            }
        }
        finally { if ($created) { Remove-OwnedTempTree $dir } }
    }
}

foreach ($needle in '.github/canonical-assets.json', '[ ! -f "$required" ]', 'git ls-files | grep -xF -- "$required" >/dev/null') {
    if ($guard -notmatch [regex]::Escape($needle)) {
        throw "review-policy-guard.yml is missing a control-plane presence/high check: $needle"
    }
}
if ($guard -notmatch '(?s)for required in \.claude/ci-budget-approval\.json \.github/canonical-assets\.json \\\s+\.github/scripts/assert_canonical_assets\.py \.github/scripts/workflow_hygiene_extension\.py \\\s+nuget\.config NuGet\.config global\.json \.config/dotnet-tools\.json \.npmrc Directory\.Build\.props \\\s+\.gitleaks\.toml \.gitleaksignore \.gitleaksignore-tree; do') {
    throw 'the guard must check optional HIGH paths, including the manifest, its checker and the hygiene extension, with both NuGet casings'
}

$widePush = "branches: ['**']"
if ($text -match [regex]::Escape($widePush) -or $guard -match [regex]::Escape($widePush)) {
    throw 'scaffold-ci must not emit duplicate push and pull_request runs for PR branches'
}

# `.github/workflows/**` left the policy's high list on 2026-08-19 and is asserted in the
# guard instead. Scaffolding it HIGH again reinstates a superseded rule and re-spends a
# metered CodeRabbit review on every workflow edit - measured at four actionable comments
# across 27 config-only HIGH PRs in a month, while 45 of 100 HIGH PRs were throttled out
# entirely. The example policy carries the same instruction in its own $comment block.
$policyExample = Get-Content (Join-Path $assets 'review-policy.example.json') -Raw
$policy = $policyExample | ConvertFrom-Json
# The $comment block says the FIRST TWO high entries are the review control plane -- this
# file and .coderabbit.yaml. The order is what the comment points at, so it is pinned.
if ($policy.high[0] -ne '.claude/review-policy.json' -or $policy.high[1] -ne '.coderabbit.yaml') {
    throw "the example policy's first two high entries must be the review control plane; got '$($policy.high[0])', '$($policy.high[1])'"
}
if ($policy.high -notcontains '.claude/ci-budget-approval.json' -or
    $guard -notmatch [regex]::Escape('.claude/ci-budget-approval.json')) {
    throw 'The committed CI-budget approval must be tiered HIGH and required by the guard.'
}
if ($policy.high -contains '.github/workflows/**') {
    throw "the example policy tiers .github/workflows/** HIGH again; the guard's assertions replaced it"
}
if ($policy.high -notcontains '.config/dotnet-tools.json' -or
    $guard -notmatch [regex]::Escape('.config/dotnet-tools.json')) {
    throw '.config/dotnet-tools.json must be HIGH when present and included in the example policy'
}
# The trade only holds while the assertions that replaced the glob are actually shipped.
# They moved OUT of this workflow on 2026-08-24: the two grep steps became one call to
# assert_workflow_hygiene.py, so the assertions are pinned in the script and the guard is
# pinned to invoke it. Checking only the guard would now pass over a deleted checker.
$hygiene = Get-Content (Join-Path $assets 'assert_workflow_hygiene.py') -Raw
if ($guard -notmatch [regex]::Escape('python3 .github/scripts/assert_workflow_hygiene.py')) {
    throw 'the guard no longer invokes assert_workflow_hygiene.py; the hygiene assertions would never run'
}

$driftWorkflowPath = Join-Path $repoRoot '.github' 'workflows' 'canonical-asset-drift.yml'
if (Test-Path -LiteralPath $driftWorkflowPath) {
    $driftWorkflow = Get-Content -LiteralPath $driftWorkflowPath -Raw
    if (-not $driftWorkflow.Contains("steps.mirror_semantics.outcome == 'success'") -or
        -not $driftWorkflow.Contains('absent from the public mirror; nothing compared')) {
        throw 'drift issue closure must require a successful mirror comparison, and missing mirror assets must fail'
    }
    # The issue step runs on the sweep alone (R-D L13): gating it on the mirror left the issue
    # neither updated nor closed while the mirror was broken. Only CLOSING waits for the mirror.
    $issueStep = [regex]::Match($driftWorkflow, '(?ms)^      - name: Update drift tracking issue\r?\n(?<body>.*?)(?=^      - |\z)').Groups['body'].Value
    if (-not $issueStep) { throw "canonical-asset-drift.yml has lost its 'Update drift tracking issue' step" }
    if ($issueStep -notmatch "(?m)^        if: always\(\) && steps\.sweep_json\.outcome == 'success'\s*$") {
        throw 'the drift tracking issue step must run whenever the sweep produced its JSON, not only when the mirror passed'
    }
    if ($issueStep -notmatch '\$existing -and -not \$mirrorOk') {
        throw 'the drift tracking issue must not be closed on a run whose mirror comparison failed'
    }
    # The mirror's review-tier.yml check compares the ORDERED lines (R-D M13); Compare-Object
    # pairs lines anywhere in the file and only prints the difference.
    if (-not $driftWorkflow.Contains('[string]::Equals(($canonicalCode -join "`n"), ($publishedCode -join "`n"), [StringComparison]::Ordinal)')) {
        throw 'the review-tier.yml mirror check must compare the line sequence in order, ordinally'
    }
    # The review-high-manual advisory parses the YAML (R-D L14), not a first-match regex.
    if ($driftWorkflow -match [regex]::Escape("Select-String -LiteralPath `$config -Pattern '^\s*labels:") -or
        -not $driftWorkflow.Contains("yaml.safe_load") -or -not $driftWorkflow.Contains("get('auto_review')")) {
        throw 'the review-high-manual advisory must read reviews.auto_review.labels with a YAML parser'
    }
}
elseif ($republished) {
    Write-Host "SKIP: canonical-asset-drift.yml is not part of this republished tree - $driftWorkflowPath"
}
else {
    throw "canonical-asset-drift.yml is missing from $repoRoot"
}
foreach ($assertion in 'SHA_LEN', 'pull_request_target', 'workflow_run', 'write-all') {
    if ($hygiene -notmatch [regex]::Escape($assertion)) {
        throw "assert_workflow_hygiene.py has lost the assertion that replaced the high glob: $assertion"
    }
}
# Scoped to third-party owners on purpose: a gate on all owners would have failed 27 of 28
# estate repos, since every unpinned ref measured was actions/*.
# Matched on the METHOD CALL, not on the receiver's name. This used to pin the literal
# `ref.startswith("actions/")`, and on 2026-09-05 the receiver legitimately became
# `owner` when comparisons were normalised to lowercase -- GitHub resolves an action's
# owner/repository case-insensitively, so `Actions/checkout@<sha>` was being classified
# third-party and slipping the first-party rule entirely. The behaviour this assertion
# exists to protect was unchanged by that; only the spelling moved. Pinning a spelling
# turns a correct refactor into a red required check, so pin the branch instead.
if ($hygiene -notmatch 'startswith\("actions/"\)') {
    throw 'the hygiene checker must exempt first-party actions/* from the third-party pin FAILURE, or it reddens the estate'
}
# The allowlist must stay OPT-IN. Defaulting it on fails any repo using a third-party
# action not in it, which across this estate is most of them.
if ($hygiene -notmatch [regex]::Escape('os.environ.get("TRUSTED_THIRD_PARTY_ACTIONS", "")')) {
    throw 'the third-party allowlist must be read from the environment, not hardcoded on'
}
# Required status check across the estate; renaming it detaches the branch rule silently.
if ($guard -notmatch [regex]::Escape('name: Review policy intact')) {
    throw 'the guard job must stay named "Review policy intact" - it is a required status check'
}

# THE MERGE BARRIER MUST BE HIGH, and the guard must assert it. Added 2026-08-23 after an
# adversarial-review sweep found the same hole in six estate repos: "CI Gate" is a required
# check produced by the PR's own copy of ci.yml, so a PR that keeps the job, its name and
# its needs: list, and only guts the aggregation step, reports green while gating nothing.
# The policy and the guard have to agree, or the guard fails every repo it is installed
# into (it exits 1 on a required path missing from .high).
$mergeBarrier = @(
    '.github/workflows/ci.yml',
    '.github/workflows/review-policy-guard.yml',
    '.github/workflows/review-tier.yml',
    '.github/scripts/assert_gate_coverage.py',
    '.github/scripts/assert_workflow_hygiene.py'
)
foreach ($path in $mergeBarrier) {
    if ($policy.high -notcontains $path) {
        throw "the example policy no longer tiers the merge barrier HIGH: $path"
    }
    if ($guard -notmatch [regex]::Escape($path)) {
        throw "the guard's required-high loop no longer asserts: $path"
    }
}
if ($policy.high -notcontains '.github/canonical-assets.json' -or
    $guard -notmatch [regex]::Escape('.github/canonical-assets.json')) {
    throw 'the example policy and optional-file guard must keep the canonical-asset manifest HIGH when present'
}

# Keep this contract tied to the guard's actual required list so adding a new
# control path cannot leave the example policy and its test behind.
$requiredLoop = [regex]::Match($guard, '(?s)for required in (?<paths>.*?)\s*; do')
if (-not $requiredLoop.Success) { throw 'review-policy-guard.yml required-high loop was not found' }
# The HIGH-list loops live in their own named bash step (the shape a hardened consumer uses), so a
# consumer contract checker can pin the step's whole body. Losing the name, the shell, the
# strict mode, or moving a loop back out of the step fails here.
$protectedStep = [regex]::Match($guard, '(?ms)^      - name: Policy-controlled paths must remain HIGH\r?\n(?<body>.*?)(?=^      - |\z)')
if (-not $protectedStep.Success) { throw "review-policy-guard.yml has lost its 'Policy-controlled paths must remain HIGH' step" }
$protectedBody = $protectedStep.Groups['body'].Value
if ($protectedBody -notmatch '(?m)^        shell: bash\s*$' -or $protectedBody -notmatch '(?m)^          set -euo pipefail\s*$') {
    throw "the 'Policy-controlled paths must remain HIGH' step must run under shell: bash with set -euo pipefail"
}
if ([regex]::Matches($protectedBody, 'for required in ').Count -ne 2 -or [regex]::Matches($guard, 'for required in ').Count -ne 2) {
    throw "both required-HIGH loops must live in the 'Policy-controlled paths must remain HIGH' step and nowhere else"
}
$requiredPaths = @([regex]::Matches($requiredLoop.Groups['paths'].Value, '\.github/[^\s\\]+|\.claude/[^\s\\]+|\.coderabbit\.yaml') | ForEach-Object Value)
foreach ($path in $requiredPaths) {
    if ($policy.high -notcontains $path) { throw "the example policy omits guard-required HIGH path: $path" }
}

# CodeRabbit is label-triggered when auto-review is off, so the guard must assert the label is
# still wired. The step's own Python is extracted from the guard and run against fixtures, so
# what is tested is what ships.
$labelStep = [regex]::Match($guard, "(?ms)^      - name: CodeRabbit label trigger must stay wired\r?\n(?<body>.*?)(?=^      - |\z)")
if (-not $labelStep.Success) { throw "review-policy-guard.yml has lost its 'CodeRabbit label trigger must stay wired' step" }
$labelPython = [regex]::Match($labelStep.Groups['body'].Value, "(?ms)python3 - <<'PY'\r?\n(?<code>.*?)^          PY\r?$")
if (-not $labelPython.Success) { throw "the 'CodeRabbit label trigger must stay wired' step must carry its Python inline" }
$labelCode = (($labelPython.Groups['code'].Value -split '\r?\n') | ForEach-Object { if ($_.Length -ge 10) { $_.Substring(10) } else { $_.TrimStart() } }) -join "`n"
$labelPy = @('python3', 'python') | Where-Object { Get-Command $_ -ErrorAction SilentlyContinue } | Select-Object -First 1
if ($labelPy) {
    & $labelPy -c 'import yaml' 2>$null
    if ($LASTEXITCODE -ne 0) { $labelPy = $null }
}
if (-not $labelPy) {
    Write-Host 'SKIP: python with PyYAML is not available; the CodeRabbit label step was found but not run'
}
else {
    $labelRoot = Join-Path ([IO.Path]::GetTempPath()) ('coderabbit-label-' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $labelRoot | Out-Null
        [IO.File]::WriteAllText((Join-Path $labelRoot 'step.py'), $labelCode + "`n", [Text.UTF8Encoding]::new($false))
        $labelCases = @(
            @{ Name = 'label trigger with review-high';         Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [`"review-high`", `"review-high-manual`"]`n"; Code = 0 }
            @{ Name = 'auto-review on, no labels';              Yaml = "reviews:`n  auto_review:`n    enabled: true`n"; Code = 0 }
            @{ Name = 'no reviews block at all';                Yaml = "language: en-GB`n"; Code = 0 }
        @{ Name = 'manual override label dropped';          Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [`"review-high`"]`n"; Code = 1; Match = 'review-high-manual' }
            @{ Name = 'review-high dropped from the labels';    Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [`"review-high-manual`"]`n"; Code = 1 }
            @{ Name = 'review-high renamed';                    Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [`"needs-review`"]`n"; Code = 1 }
            @{ Name = 'auto-review off with no labels list';    Yaml = "reviews:`n  auto_review:`n    enabled: false`n"; Code = 1 }
            @{ Name = 'labels is not a list';                   Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: review-high`n"; Code = 1 }
            @{ Name = 'an unparseable file';                    Yaml = "reviews: [`n"; Code = 1 }
            # No top-level mapping means no trigger to verify; every shape check below was skipped.
            @{ Name = 'an empty file';                          Yaml = ""; Code = 1; Match = 'not a mapping' }
            @{ Name = 'a comments-only file';                   Yaml = "# reviews:`n"; Code = 1; Match = 'not a mapping' }
            @{ Name = 'a list document';                        Yaml = "[]`n"; Code = 1; Match = 'not a mapping' }
            @{ Name = 'a scalar document';                      Yaml = "review-high`n"; Code = 1; Match = 'not a mapping' }
            # CodeRabbit lets a `!` entry override the positive match, so these trigger nothing.
            @{ Name = 'review-high negated';                    Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [`"review-high`", `"!review-high`"]`n"; Code = 1 }
            # ANY exclusion fails. A HIGH PR that also carries an excluded label
            # (wip, a glob match, another case) is never reviewed, and the guard cannot see PR labels.
            @{ Name = 'negated glob also excludes';             Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [`"review-high`", `"!review-*`"]`n"; Code = 1; Match = "exclusion" }
            @{ Name = 'negate-everything glob also excludes';   Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [`"review-high`", `"!*`"]`n"; Code = 1; Match = "exclusion" }
            @{ Name = 'negation in another case also excludes'; Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [`"review-high`", `"!Review-High`"]`n"; Code = 1; Match = "exclusion" }
            @{ Name = 'unrelated negation also excludes';       Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [`"review-high`", `"!wip`"]`n"; Code = 1; Match = "'!wip'" }
            # A bare `labels:` parses as null, and CodeRabbit's published schema
            # (coderabbit.ai/integrations/schema.v2.json) types `labels` as an array with no null branch,
            # so a PRESENT null fails in every mode. An omitted key is the only "no filter".
            @{ Name = 'auto-review on, labels null';            Yaml = "reviews:`n  auto_review:`n    enabled: true`n    labels:`n"; Code = 1; Match = 'not a list' }
            @{ Name = 'auto-review unset, labels null';         Yaml = "reviews:`n  auto_review:`n    labels: ~`n"; Code = 1; Match = 'not a list' }
            @{ Name = 'auto-review off, labels null';           Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels:`n"; Code = 1; Match = 'not a list' }
            # A present but non-mapping block cannot be verified, so it fails.
            @{ Name = 'auto_review is not a mapping';           Yaml = "reviews:`n  auto_review: []`n"; Code = 1; Match = 'not a mapping' }
            @{ Name = 'reviews is not a mapping';               Yaml = "reviews: [auto_review]`n"; Code = 1; Match = 'not a mapping' }
            # Present but null is still not a mapping; only an omitted key means defaults (code review).
            @{ Name = 'reviews is null';                        Yaml = "reviews:`n"; Code = 1; Match = 'not a mapping' }
            @{ Name = 'auto_review is null';                    Yaml = "reviews:`n  auto_review:`n"; Code = 1; Match = 'not a mapping' }
            @{ Name = 'reviews without auto_review';            Yaml = "reviews:`n  profile: chill`n"; Code = 0 }
            # CodeRabbit applies the labels filter with auto-review ON too (docs.coderabbit.ai/pr-reviews/when-reviews-run:
            # "A positive label means at least one must be present. A `!` label means none may be present."),
            # so the guard checks the filters in both modes (code review).
            @{ Name = 'auto-review on, review-high excluded';   Yaml = "reviews:`n  auto_review:`n    enabled: true`n    labels: [`"!review-high`"]`n"; Code = 1 }
            @{ Name = 'auto-review unset, review-high excluded'; Yaml = "reviews:`n  auto_review:`n    labels: [`"!review-high`"]`n"; Code = 1 }
            @{ Name = 'auto-review on, restrictive positive list'; Yaml = "reviews:`n  auto_review:`n    enabled: true`n    labels: [`"review-ready`"]`n"; Code = 1 }
            @{ Name = 'auto-review on, labels is not a list';   Yaml = "reviews:`n  auto_review:`n    enabled: true`n    labels: review-ready`n"; Code = 1 }
            @{ Name = 'auto-review on, positive list with review-high'; Yaml = "reviews:`n  auto_review:`n    enabled: true`n    labels: [`"review-high`", `"review-high-manual`", `"review-ready`"]`n"; Code = 0 }
            @{ Name = 'auto-review on, unrelated exclusion only'; Yaml = "reviews:`n  auto_review:`n    enabled: true`n    labels: [`"!wip`"]`n"; Code = 1; Match = "'!wip'" }
            # `is False` alone reads a present null, 0 or "false" as auto-review ON, which passes
            # with no positive label. A present `enabled` must be a boolean and every label a non-empty string.
            @{ Name = 'enabled is null';                        Yaml = "reviews:`n  auto_review:`n    enabled:`n"; Code = 1; Match = 'not a boolean' }
            @{ Name = 'enabled is 0';                           Yaml = "reviews:`n  auto_review:`n    enabled: 0`n"; Code = 1; Match = 'not a boolean' }
            @{ Name = 'enabled is the string "false"';          Yaml = "reviews:`n  auto_review:`n    enabled: `"false`"`n    labels: [`"review-high`"]`n"; Code = 1; Match = 'not a boolean' }
            @{ Name = 'a null label beside review-high';        Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [review-high, null]`n"; Code = 1; Match = 'non-empty string' }
            @{ Name = 'a numeric label beside review-high';     Yaml = "reviews:`n  auto_review:`n    enabled: false`n    labels: [review-high, 7]`n"; Code = 1; Match = 'non-empty string' }
            @{ Name = 'an empty label beside review-high';      Yaml = "reviews:`n  auto_review:`n    enabled: true`n    labels: [review-high, `"`"]`n"; Code = 1; Match = 'non-empty string' }
        )
        foreach ($case in $labelCases) {
            [IO.File]::WriteAllText((Join-Path $labelRoot '.coderabbit.yaml'), $case.Yaml, [Text.UTF8Encoding]::new($false))
            Push-Location $labelRoot
            try { $labelOut = & $labelPy 'step.py' 2>&1 | Out-String; $labelExit = $LASTEXITCODE } finally { Pop-Location }
            if ($labelExit -ne $case.Code) { throw "CodeRabbit label step: $($case.Name) must exit $($case.Code); got ${labelExit}:`n$labelOut" }
            if ($case.Code -eq 1 -and $labelOut -notmatch '::error file=\.coderabbit\.yaml') { throw "CodeRabbit label step: $($case.Name) must raise an annotated error:`n$labelOut" }
            if ($case.Match -and -not $labelOut.Contains($case.Match)) { throw "CodeRabbit label step: $($case.Name) must say '$($case.Match)':`n$labelOut" }
            # Turning auto-review on does not lift a label filter, so the recovery says to repair the filters.
            if ($case.Code -eq 1 -and $labelOut -match 'turn auto-review on') { throw "CodeRabbit label step: $($case.Name) recommends turning auto-review on, which does not lift a label filter:`n$labelOut" }
        }
        # -Force: on Linux a dotfile counts as hidden and Remove-Item refuses it without it.
        Remove-Item -LiteralPath (Join-Path $labelRoot '.coderabbit.yaml') -Force
        Push-Location $labelRoot
        try { $labelOut = & $labelPy 'step.py' 2>&1 | Out-String; $labelExit = $LASTEXITCODE } finally { Pop-Location }
        if ($labelExit -ne 1) { throw "CodeRabbit label step: a missing .coderabbit.yaml must fail closed; got ${labelExit}:`n$labelOut" }
    }
    finally {
        if ($labelRoot.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $labelRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# The gate checker must assert the gate's OWN semantics, not just its needs: membership.
# A gate with no `if: always()` is skipped exactly when an upstream job fails, and a gate
# with no step keyed on a needs.<job>.result aggregates nothing - both report green.
$gateChecker = Get-Content (Join-Path $assets 'assert_gate_coverage.py') -Raw
foreach ($semantic in 'always()', 'GATE_CONDITIONAL_EXEMPT') {
    if ($gateChecker -notmatch [regex]::Escape($semantic)) {
        throw "assert_gate_coverage.py has lost a gate-semantics assertion: $semantic"
    }
}
# The needs.<job>.result pattern is asserted by SHAPE rather than as a literal. It used
# to be pinned as the exact string `needs\.[A-Za-z0-9_*-]+\.result`, and on 2026-09-05 a
# capture group was added around the job id so the checker could require the gate's
# condition to cover EVERY declared dependency rather than merely one of them -- a gate
# declaring `needs: [build, lint]` whose condition named only `build` had been passing
# while a lone lint failure left the required context green. The literal no longer
# matched, so a strictly stronger checker failed the assertion protecting it.
# It has now broken a SECOND time for the same reason, on 2026-09-09: the character
# class moved behind the shared $ID interpolation when the checker absorbed the
# per-outcome coverage rule from <repo>, so the pattern is spelt
# `needs\.({ID}|\*)\.result` and `needs\.({ID})\.result`. Twice is a signal about the
# assertion, not about the checker -- pinning one spelling of a regex fails every time
# that regex gets stronger, which is the wrong direction for a guard.
#
# So this now asserts only that the checker still keys on `needs.<something>.result`,
# and that the constant carrying those semantics is present. What the pattern MEANS is
# owned by scaffold-ci/test/verify-gate-coverage.ps1, which exercises per-job and
# per-outcome coverage against real workflows rather than grepping for a spelling.
if ($gateChecker -notmatch 'needs\\\.[^\\\s]{0,24}\\\.result') {
    throw 'assert_gate_coverage.py has lost the needs.<job>.result gate-semantics assertion'
}
if ($gateChecker -notmatch 'FAILURE_CONDITION_ATOM') {
    throw 'assert_gate_coverage.py has lost the failure/cancellation condition atom'
}

# The old grep self-match probe was dormant: the guard no longer contains those greps.
# Assert the actual parser-based control remains wired instead of looping over zero
# patterns and reporting a vacuous pass.
if ($guard -match 'grep\s+-rEn') {
    throw 'review-policy-guard.yml reintroduced workflow greps; the current parsed hygiene check must own this control'
}
if ($guard -notmatch 'assert_workflow_hygiene\.py') {
    throw 'review-policy-guard.yml no longer runs the parsed workflow hygiene checker'
}

# Standard GitHub-hosted runner minutes are FREE on public repositories (GitHub's Actions
# billing docs), so the bill never flags an over-budget lane there; only larger runners
# are charged at every visibility. review-policy.md used to claim the opposite, which
# turned the envelope's "unmeasured on public repos" gap into a cost claim that was false.
if ($text -match "(?s)public\s+repo's\s+minutes\s+are\s+billed\s+the\s+same") {
    throw "review-policy.md claims public Actions minutes are billed like a private repo's"
}
if ($text -notmatch '(?s)standard\s+GitHub-hosted\s+runner\s+minutes\s+are\s+free\s+on\s+public\s+repositories') {
    throw 'review-policy.md must state that standard runner minutes are free on public repositories'
}

# The mechanical-sync exception used to say an asset-parity PR "is NORMAL, not HIGH".
# review-tier.yml (shipped by this same skill) labels any PR touching a HIGH path and
# re-applies a removed label, so the PR is HIGH and CodeRabbit runs regardless. The
# exception governs what the PR's review COVERAGE rests on (byte parity), not the label
# or the spend, and the doc has to say so or it contradicts the workflow it ships.
$mechanicalSync = [regex]::Match($text, '(?ms)^\*\*Mechanical-sync exception\.\*\*(?<body>.*?)(?=^### )').Groups['body'].Value
if (-not $mechanicalSync) { throw 'review-policy.md has lost the mechanical-sync exception section' }
if ($mechanicalSync -match '(?s)is\s+NORMAL,\s+not\s+HIGH') {
    throw 'the mechanical-sync exception claims a parity PR tiers NORMAL; review-tier.yml labels it HIGH'
}
if ($mechanicalSync -notmatch '(?s)review-tier\.yml`?\s+still\s+labels\s+the\s+PR\s+HIGH' -or
    $mechanicalSync -notmatch '(?s)CodeRabbit\s+still\s+runs') {
    throw 'the mechanical-sync exception must state that the PR stays labelled HIGH and CodeRabbit still runs'
}

# The parity proof must point at what scripts/canonical-assets.json actually names as
# canonical. It used to say "under assets/" for every shipped file, but the Stryker
# summariser's canonical is templates/summarize-stryker.ps1 -- a comparison against a
# path that does not exist proves nothing.
if ($mechanicalSync -match '(?s)canonical\s+asset\s+under\s+`~/\.agents/skills/scaffold-ci/assets/`') {
    throw 'the mechanical-sync exception puts every canonical asset under assets/; the Stryker summariser is under templates/'
}
foreach ($needle in 'scripts/canonical-assets.json', 'templates/summarize-stryker.ps1') {
    if ($mechanicalSync -notmatch [regex]::Escape($needle)) {
        throw "the mechanical-sync exception must locate canonical assets by the inventory: $needle"
    }
}

# The criterion must describe the comparison it cites. It said BYTE-IDENTICAL while the
# required proof is compare-canonical-file.ps1 -IgnoreLineEndings, which accepts files
# differing only in line endings -- so a PR could pass the proof without meeting the
# stated condition.
if ($mechanicalSync -notmatch '-IgnoreLineEndings') {
    throw 'the mechanical-sync exception must name compare-canonical-file.ps1 -IgnoreLineEndings as the proof'
}
if ($mechanicalSync -match 'BYTE-IDENTICAL') {
    throw 'the mechanical-sync exception claims byte identity, but its proof ignores line endings'
}
if ($mechanicalSync -notmatch '(?s)line\s+endings\s+aside') {
    throw 'the mechanical-sync exception must state that parity is judged with line endings aside'
}

# Condition 1 is DERIVED from the inventory (R-D XM2). A restated list named two files the
# inventory has no canonical for, omitted review-tier.yml, and omitted the manifest, which
# every sync in an adopted repo must change -- voiding the exception there.
if ($mechanicalSync -notmatch '(?s)`relative`\s+path\s+of\s+an\s+entry\s+in' -or
    $mechanicalSync -notmatch '(?s)`\.github/canonical-assets\.json`\s+itself') {
    throw 'the mechanical-sync exception must take its paths from the inventory and admit the manifest'
}

# D2-AR-1, ai-smells half: what makes the post step impossible on a Dependabot PR is the
# read-only token GitHub issues when DEPENDABOT triggers the run, and that follows
# github.actor (re-runs keep the original actor's privileges). Keying on the PR author
# also skipped the scan after a maintainer pushed to the bot branch, where the token is
# writable and the maintainer's lines are exactly what needs scanning.
$smellsPath = Join-Path $assets 'ai-smells.yml'
# This mirror holds back ai-smells.yml: it needs audit-ai-quality, which is not published here.
$smells = if (Test-Path -LiteralPath $smellsPath) { Get-Content -LiteralPath $smellsPath -Raw } else { $null }
if ($null -eq $smells) {
    Write-Host "SKIP: ai-smells.yml is not part of this republished tree - $smellsPath"
}
elseif ($smells -match 'pull_request\.user\.login' -or
    $smells -notmatch "github\.actor != 'dependabot\[bot\]'" -or
    $smells -notmatch "github\.actor != 'renovate\[bot\]'") {
    throw "D2-AR-1: ai-smells.yml must skip on github.actor being a dependency bot, not on the PR author"
}

# A committed symlink at the base-checkout path would redirect the trusted detectors into the
# pull request's own tree, so the path is cleared immediately before that checkout.
if ($null -ne $smells -and $smells -notmatch '(?s)run: rm -rf -- \.ai-smells-base\r?\n(?:\s*#[^\n]*\n|\s*\r?\n)*\s*- name: Check out the base commit') {
    throw 'ai-smells.yml must remove .ai-smells-base before checking out the base detectors'
}

'scaffold-ci review control plane OK'
