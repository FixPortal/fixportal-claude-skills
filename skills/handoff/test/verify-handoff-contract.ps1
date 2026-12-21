$ErrorActionPreference = 'Stop'
$skill = Get-Content -Raw -LiteralPath (Join-Path (Join-Path $PSScriptRoot '..') 'SKILL.md')

$required = @(
    '/handoff kimi',
    '/handoff copilot',
    "git log '@{u}..HEAD' --oneline",
    '`mechanical`',
    '`workhorse`',
    '`frontier`',
    '`estate`',
    '`low`',
    '`medium`',
    '`high`',
    'model-registry/resolve.py --tier',
    'model-routing-traps.md',
    'No repository is in scope',
    'Join-Path',
    '[System.IO.File]::Move',
    'unique per request',
    'is ever overwritten'
)
$forbidden = @(
    '| cheapest |',
    '| mid |',
    '| top |',
    'models_cache.json',
    'grep for `slug`'
)

foreach ($value in $required) {
    if (-not $skill.Contains($value)) { throw "Missing handoff contract: $value" }
}
foreach ($value in $forbidden) {
    if ($skill.Contains($value)) { throw "Stale handoff contract: $value" }
}
if ($skill -match '(?<![\w-])medium-high(?![\w-])') {
    throw 'Invalid handoff reasoning effort: medium-high'
}
# Mount claims name roots that exist only where the runtime is installed: PI is recorded as
# uninstalled and the Antigravity skill roots are absent on this box, so a hard-coded list
# (including ~/.pi/...) asserts junctions that are not there.
if (($skill -replace '\s+', ' ') -notmatch [regex]::Escape('junctioned into ~/.claude/skills/ and into each other runtime''s skills root where that runtime is installed')) {
    throw 'handoff mount claim must say "where that runtime is installed" instead of naming roots that may not exist'
}
if ($skill -match '~/\.pi/') {
    throw 'handoff names a ~/.pi skills root, but PI is recorded as uninstalled'
}

# Antigravity loads global rule files cumulatively, and workspace rules apply beside user rules.
$skillFlat = $skill -replace '\s+', ' '
if ($skillFlat -notmatch [regex]::Escape('both `AGENTS.md` and `GEMINI.md`, each when present')) {
    throw 'handoff Antigravity row must read both AGENTS.md and GEMINI.md when present, not one or the other'
}
if ($skillFlat -match [regex]::Escape('`AGENTS.md` or `GEMINI.md` under')) {
    throw 'handoff Antigravity row still treats AGENTS.md and GEMINI.md as alternatives'
}
if ($skillFlat -notmatch [regex]::Escape('Always check for applicable workspace instructions as well, whether or not user instruction sources exist')) {
    throw 'handoff must check workspace instructions unconditionally'
}
if ($skillFlat -match [regex]::Escape('If none of its user instruction sources exist')) {
    throw 'handoff still gates the workspace instruction check on missing user sources'
}

$step2Start = $skill.IndexOf('### 2. Gather git state')
$step3Start = $skill.IndexOf('### 3. Establish the task')
if ($step2Start -lt 0 -or $step3Start -le $step2Start) {
    throw 'Handoff procedure is missing ordered steps 2 and 3'
}
$step2 = $skill.Substring($step2Start, $step3Start - $step2Start)
foreach ($value in @(
    'If no repository is in scope',
    'skip Git and PR discovery',
    'Repository: `estate`',
    'Branch: `none`',
    'Worktree: `none`',
    'Working tree: `N/A`',
    'Unpushed commits: `N/A`',
    'Open PR: `N/A`'
)) {
    if (-not $step2.Contains($value)) { throw "Estate handoff branch is missing: $value" }
}

$step6Start = $skill.IndexOf('### 6. Write the brief and hand off')
$ignoredCheckStart = $skill.IndexOf('Briefs are session ephemera', $step6Start)
if ($step6Start -lt 0 -or $ignoredCheckStart -le $step6Start) {
    throw 'Handoff procedure is missing the bounded publication step'
}
$publication = $skill.Substring($step6Start, $ignoredCheckStart - $step6Start)
$lastIndex = -1
foreach ($value in @(
    '$token = [guid]::NewGuid()',
    '$briefFile = Join-Path',
    '$briefTemp = Join-Path',
    'Set-Content -LiteralPath $briefTemp',
    '[System.IO.File]::Move($briefTemp, $briefFile)',
    'File.Move` throw IS the never-overwrite guard'
)) {
    $index = $publication.IndexOf($value)
    if ($index -le $lastIndex) { throw "Handoff publication is missing or out of order: $value" }
    $lastIndex = $index
}
foreach ($value in @(
    'Join-Path $estateHome (Join-Path',
    'Join-Path $repoRoot (Join-Path'
)) {
    if (-not $publication.Contains($value)) { throw "Handoff path join is not PowerShell 5.1 portable: $value" }
}

# A shared output name is the defect this step exists to prevent: several agents work one
# repository at once and cannot see each other, so any fixed-name artefact is last-writer-
# wins over a brief another session was about to resume from. Assert the ABSENCE of the
# pointer, anchored to the write form - a bare 'latest.md' match would be satisfied by the
# prose that forbids it.
foreach ($pattern in @(
    '\$latest\w*\s*=',
    'Destination\s+\$latest',
    '::Replace\(',
    "Set-Content[^\r\n]*'latest\.md'",
    'Join-Path \$handoffRoot ''(latest|current|handoff)\.md'''
)) {
    if ($skill -match $pattern) { throw "Handoff writes a shared fixed-name output: $pattern" }
}

# The string assertions above cannot see a runtime failure, which is how the publication
# block shipped with a call that threw on every second handoff. So run the documented block
# rather than reading it - twice, with the same date and slug, which is the exact shape of
# two agents handing off the same task in the same repository on the same day.
$blockStart = $publication.IndexOf('New-Item -ItemType Directory -Force -Path $handoffRoot')
$blockEnd = $publication.IndexOf('```', $blockStart)
if ($blockStart -lt 0 -or $blockEnd -le $blockStart) {
    throw 'Handoff publication block could not be located for execution'
}
$publicationBlock = [scriptblock]::Create($publication.Substring($blockStart, $blockEnd - $blockStart))

# The name block is executed too, not reconstructed here: a test that computes its own
# filename proves nothing about the one the skill documents.
$nameStart = $publication.IndexOf('$token = [guid]::NewGuid()')
$nameEnd = $publication.IndexOf('```', $nameStart)
if ($nameStart -lt 0 -or $nameEnd -le $nameStart) {
    throw 'Handoff filename block could not be located for execution'
}
$nameBlock = [scriptblock]::Create($publication.Substring($nameStart, $nameEnd - $nameStart))

$handoffRoot = Join-Path ([System.IO.Path]::GetTempPath()) "handoff-contract-$([guid]::NewGuid().ToString('n'))"
try {
    $date = '2026-01-01'
    $slug = 'same-task'

    $brief = "# Handoff: first`n"
    # Dot-sourced, not called: `& $block` runs in a child scope, so the filename the block
    # computes would never reach this scope and the publication would bind $null.
    . $nameBlock
    & $publicationBlock
    $firstBrief = $briefFile
    if (-not (Test-Path -LiteralPath $firstBrief)) { throw 'Handoff publication did not write the first brief' }

    # Second agent, same date, same slug, no knowledge of the first.
    $brief = "# Handoff: second`n"
    . $nameBlock
    & $publicationBlock
    $secondBrief = $briefFile
    if (-not (Test-Path -LiteralPath $secondBrief)) { throw 'Handoff publication did not write the second brief' }

    if ($firstBrief -eq $secondBrief) {
        throw 'Handoff produced the same path for two requests; concurrent agents would overwrite each other'
    }
    if (-not ((Get-Content -Raw -LiteralPath $firstBrief) -match 'first')) {
        throw 'Handoff publication destroyed the first brief'
    }
    if (-not ((Get-Content -Raw -LiteralPath $secondBrief) -match 'second')) {
        throw 'Handoff publication did not write the second brief content'
    }
    if (@(Get-ChildItem -LiteralPath $handoffRoot -Filter '*.md').Count -ne 2) {
        throw 'Handoff publication did not leave both briefs in place'
    }
    if (Get-ChildItem -LiteralPath $handoffRoot -Force -Filter '*.tmp') {
        throw 'Handoff publication left a temporary file behind'
    }

    # The failure path: a pre-existing destination makes File.Move throw, leaves the existing
    # brief untouched, and leaves the .tmp sibling behind for the documented cleanup.
    $briefFile = $firstBrief
    $briefTemp = Join-Path $handoffRoot '.collision.md.tmp'
    $brief = "# Handoff: collision`n"
    $threw = $false
    try { & $publicationBlock } catch { $threw = $true }
    if (-not $threw) { throw 'Handoff File.Move did not refuse an existing destination' }
    if ((Get-Content -Raw -LiteralPath $firstBrief) -notmatch 'first') {
        throw 'Handoff collision overwrote the existing brief'
    }
    if (-not (Test-Path -LiteralPath $briefTemp)) { throw 'Handoff collision did not leave the .tmp sibling to clean up' }
    # The cleanup targets $briefTemp, which regenerating the token repoints, so the doc must
    # order the cleanup first.
    if ($publication -notmatch 'clean up the current `\$briefTemp`\s+\(below\), then regenerate') {
        throw 'Handoff failure path does not say to clean up the failed temp file before regenerating the token'
    }
}
finally {
    if (Test-Path -LiteralPath $handoffRoot) { Remove-Item -LiteralPath $handoffRoot -Recurse -Force }
}

'handoff contract OK'
