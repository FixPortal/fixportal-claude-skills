$ErrorActionPreference = 'Stop'
$root = Resolve-Path (Join-Path $PSScriptRoot '..')
$main = Get-Content (Join-Path $root 'SKILL.md') -Raw
$ci = Get-Content (Join-Path $root 'references' 'ci-workflow.md') -Raw
$mutation = Get-Content (Join-Path $root 'references' 'mutation.md') -Raw
$all = @(
    $main
    Get-ChildItem (Join-Path $root 'references') -Filter '*.md' | ForEach-Object { Get-Content $_.FullName -Raw }
) -join "`n"
$gate = Get-Content (Join-Path $root 'assets' 'assert_gate_coverage.py') -Raw

$words = ([regex]::Matches($main, '\b[\p{L}\p{N}][\p{L}\p{N}''.-]*\b')).Count
if ($words -gt 500) { throw "SKILL.md is $words words; detailed contracts belong in references" }

foreach ($name in 'ci-workflow.md','mutation.md','dependencies-and-security.md','review-policy.md','common-mistakes.md') {
    if (-not (Test-Path (Join-Path $root "references" "$name"))) { throw "missing reference: $name" }
}

if ($all -match '(?i)actionlint is the first validation step of every job') { throw 'actionlint still claims gate-control jobs' }
foreach ($needle in 'substantive build, test, publish', 'gate-control jobs', 'weekly UTC schedule') {
    if ($all -notmatch [regex]::Escape($needle)) { throw "missing contract: $needle" }
}

foreach ($needle in 'timeout-minutes: 10', '--blame-hang-timeout 30s', '--blame-hang-dump-type none', '15 aggregate runner-minutes', 'timeout-minutes: 45') {
    if ($ci -notmatch [regex]::Escape($needle)) { throw "missing CI cost contract: $needle" }
}
if ($mutation -notmatch 'timeout-minutes: 30') { throw 'mutation jobs are not capped at 30 minutes' }
if ($ci -notmatch '(?is)end-to-end.*stress.*load.*soak') { throw 'extended test kinds are not routed out of PR CI' }
if ($ci -notmatch '(?is)workflow_dispatch.*schedule:') { throw 'extended tests are not both manually runnable and weekly' }
if ($ci -notmatch '(?i)never (?:a )?required PR gate') { throw 'extended tests can still become a hidden PR gate' }
if ($ci -notmatch '(?i)compatibility matrices.*weekly') { throw 'broad compatibility fan-out is still allowed on every PR' }
if ($ci -notmatch '(?i)never retry|not retry') { throw 'timeout retries can still hide budget failures' }

# Usage form: the YAML step block with its run: line, Format ahead of Lint (cheapest first).
# Anchored at the Node job's own `npm ci` step and barred from crossing a job header, so a
# Lint pair in another job cannot satisfy it.
# The format line's newline is a lookahead, not consumed: the header guard below starts with a newline, so consuming it let the next job's Lint step satisfy the pattern.
$formatBeforeLint = '(?s)run: npm ci\r?\n(?:[ \t]*#[^\r\n]*\r?\n)*[ \t]*- name: Format \(read-only\)\r?\n\s+run: npm run format(?=\r?\n)(?:(?!\r?\n  [A-Za-z0-9_-]+:[ \t]*(?:#[^\r\n]*)?\r?\n).)*?- name: Lint\r?\n\s+run: npm run lint'
if ($ci -notmatch $formatBeforeLint) { throw 'Node job must run "npm run format" in a Format (read-only) step before the Lint step' }
$nodeJobNoLint = "  node:`n    steps:`n      - run: npm ci`n      - name: Format (read-only)`n        run: npm run format`n  other:`n    steps:`n      - name: Lint`n        run: npm run lint`n"
if ($nodeJobNoLint -match $formatBeforeLint) { throw 'a Lint step in the next job satisfied the Node job Format-before-Lint pattern' }
# A job header may carry an inline comment (code review).
if ($nodeJobNoLint.Replace("  other:`n", "  other: # next job`n") -match $formatBeforeLint) { throw 'a Lint step in a commented next job header satisfied the Node job Format-before-Lint pattern' }
if ($nodeJobNoLint.Replace("  other:`n    steps:`n", '') -notmatch $formatBeforeLint) { throw 'the Format-before-Lint pattern rejects a Lint step in the same job' }

# `npm run format` is read-only only while the repo's script is `prettier --check .`; the
# common-mistakes row must say to confirm it (R-C CX13).
$prettierRow = @($all -split '\r?\n' | Where-Object { $_ -match '^\| Node job has no read-only Prettier gate' })
if ($prettierRow.Count -ne 1 -or $prettierRow[0] -notmatch '(?i)confirm[^|]*`format` script is exactly `prettier --check \.`') {
    throw 'the Prettier common-mistakes row must tell the reader to confirm the format script is prettier --check .'
}

# 2026-11-29 canonical round: each line pins a doc statement a consumer or audit-ci acts on.
$reviewPolicy = Get-Content (Join-Path $root 'references' 'review-policy.md') -Raw
$guard = Get-Content (Join-Path $root 'assets' 'review-policy-guard.yml') -Raw
$syncScript = Get-Content (Join-Path $root 'scripts' 'sync-canonical-asset-manifest.ps1') -Raw
# C1: the first-party pin table names every first-party action the estate pins.
if ($ci -notmatch '(?m)^\| `actions/download-artifact` \| `v8` \|$') { throw 'the pin table lacks actions/download-artifact v8' }
# C2: a private repository's ancestry fetch is authenticated through step-scoped GIT_CONFIG_*.
if ($ci -notmatch [regex]::Escape('export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.https://github.com/.extraheader" GIT_CONFIG_VALUE_0="$auth_header"')) { throw 'the ancestry snippet has no auth story for a private repository' }
# Both ancestry snippets keep the literal lines audit-ci reads.
foreach ($line in 'set -euo pipefail', 'git fetch --no-tags origin main', 'if ! git merge-base --is-ancestor "$GITHUB_SHA" FETCH_HEAD; then', 'exit 1', 'fi') {
    if (@([regex]::Matches($ci, '(?m)^\s+' + [regex]::Escape($line) + '\r?$')).Count -lt 2) { throw "an ancestry snippet lost the literal line audit-ci reads: $line" }
}
# B8: a tag-only ancestry step in a gated job is named in GATE_STEP_IF_EXEMPT.
if ($ci -notmatch '(?s)id: tag-ancestry.*`<job>/tag-ancestry`.*GATE_STEP_IF_EXEMPT') { throw 'the ancestry snippet does not say a tag-only step needs a GATE_STEP_IF_EXEMPT entry' }
# B8: the MTP rule says what audit-ci does with an MTP repository.
if ($ci -notmatch '"test": \{ "runner": "Microsoft\.Testing\.Platform" \}' -or $ci -notmatch 'MtpJobsWithoutPerTestCeiling') { throw 'ci-workflow.md does not say how audit-ci treats an MTP repository' }
# C3: the guard is never re-pointed at a private interpreter, which audit-ci cannot recognise.
if ($reviewPolicy -match 'review-parser') { throw 'review-policy.md still offers the vendored-PyYAML guard variant audit-ci refuses' }
# C4: the documented local invocation uses the guard's own exemption value.
$guardExempt = [regex]::Match($guard, '(?m)^\s+PRIVILEGED_TRIGGER_NO_CHECKOUT:\s*(\S+)\s*$').Groups[1].Value
if (-not $guardExempt -or $reviewPolicy -notmatch [regex]::Escape("PRIVILEGED_TRIGGER_NO_CHECKOUT=$guardExempt python3 .github/scripts/assert_workflow_hygiene.py")) { throw 'review-policy.md does not document the local hygiene invocation with the guard value' }
# C5: JS/TS mutation lanes have a rule, capped like the .NET lane.
if ($mutation -notmatch '(?s)### StrykerJS \(JS/TS\) lanes.*`timeout-minutes: 30`.*stryker\.conf\.json.*--mutate') { throw 'mutation.md has no StrykerJS rule with config, shard and cap' }
# C5b: the StrykerJS failure policy is stated inside that section, not elsewhere in the file.
$stryker = [regex]::Match($mutation, '(?s)### StrykerJS \(JS/TS\) lanes.*?(?=\r?\n#{1,3} |\z)').Value
if ($stryker -notmatch [regex]::Escape('`thresholds.break: null`')) { throw 'the StrykerJS section does not set thresholds.break: null' }
if ($stryker -notmatch [regex]::Escape('`if-no-files-found: error`')) { throw 'the StrykerJS section does not require if-no-files-found: error' }
if ($stryker -notmatch 'no `continue-on-error`') { throw 'the StrykerJS section does not forbid continue-on-error' }
# C6: the manifest stamp is the checkout HEAD, and both the script and the reference say so.
if ($syncScript -notmatch 'NOT the last commit that touched the asset' -or $ci -notmatch 'not the last commit\s+that touched each asset') { throw 'the manifest commit stamp is not described the same way in the script and ci-workflow.md' }

# The checker reads workflow structure through PyYAML, like assert_workflow_hygiene.py, so the
# dependency must be declared where the skill describes the job, and a missing PyYAML must fail
# loudly instead of falling back to a weaker line scan.
if ($main -match 'stdlib-only' -or $main -notmatch '`Gate coverage` runs the shipped asset on system `python3` with PyYAML') {
    throw 'scaffold-ci SKILL.md must declare that Gate coverage needs PyYAML on system python3'
}
if ($gate -match '(?m)^\s*import yaml\b' -and $gate -notmatch 'python3 cannot import yaml') {
    throw 'gate coverage imports PyYAML but no longer fails loudly when it is missing'
}

"scaffold-ci layout OK — $words words; focused references and declared gate dependency present"
