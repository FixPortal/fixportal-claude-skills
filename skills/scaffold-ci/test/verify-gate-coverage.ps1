$ErrorActionPreference = 'Stop'

$script = Resolve-Path (Join-Path $PSScriptRoot '..' 'assets' 'assert_gate_coverage.py')
# This mirror nests the skill under skills/, one level deeper than the canonical home.
$repoCopy = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '.github' 'scripts' 'assert_gate_coverage.py')
if (([IO.File]::ReadAllText($script) -replace "\r\n?", "`n") -cne ([IO.File]::ReadAllText($repoCopy) -replace "\r\n?", "`n")) {
    throw '.github/scripts/assert_gate_coverage.py has drifted from the canonical scaffold-ci asset'
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('gate-coverage-' + [guid]::NewGuid().ToString('N'))
# Interpreter discovery comes BEFORE the environment is touched. The skip below is a
# bare `return`, which does not run the restoring `finally` further down, so clearing
# the exemption variables first left GATE_EXEMPT / GATE_CONDITIONAL_EXEMPT /
# GATE_FILE_EXEMPT emptied for the rest of the session on any host without python -
# and an emptied exemption list is the fail-RED direction for every later caller.
#
# python3 first: the generated workflows invoke the shipped asset as `python3`, and
# `python` does not exist on a stock ubuntu runner. Bare `& python` made this test
# unrunnable on the very platform the asset ships to.
$python = @('python3', 'python') |
    ForEach-Object { Get-Command $_ -ErrorAction SilentlyContinue } |
    Select-Object -First 1
if (-not $python) {
    Write-Host 'SKIP: no python3/python on this host; gate-coverage parser not exercised'
    return
}

$oldExempt = $env:GATE_EXEMPT
$oldConditionalExempt = $env:GATE_CONDITIONAL_EXEMPT
$oldFileExempt = $env:GATE_FILE_EXEMPT
$oldStepExempt = $env:GATE_STEP_EXEMPT
$oldStepIfExempt = $env:GATE_STEP_IF_EXEMPT
$env:GATE_STEP_IF_EXEMPT = ''
$env:GATE_EXEMPT = ''
$env:GATE_CONDITIONAL_EXEMPT = ''
$env:GATE_FILE_EXEMPT = ''
$env:GATE_STEP_EXEMPT = ''

function Invoke-Gate([string] $yaml, [switch] $Bom) {
    $workflow = Join-Path $root 'ci.yml'
    $output = Join-Path $root 'output.txt'
    # -Bom writes the SAME text with a leading UTF-8 BOM. PowerShell 7's `utf8` is
    # BOM-less and `utf8BOM` is the only way to get one, so no existing case could have
    # produced a BOM by accident -- which is how the defect survived.
    $encoding = if ($Bom) { 'utf8BOM' } else { 'utf8' }
    $yaml | Set-Content -LiteralPath $workflow -Encoding $encoding
    & $python.Source -S $script $workflow *> $output
    [pscustomobject]@{
        Code = $LASTEXITCODE
        Output = Get-Content -LiteralPath $output -Raw
    }
}

function Invoke-GateFile([string] $Repo) {
    $workflow = Join-Path $Repo '.github/workflows/ci.yml'
    $output = Join-Path $Repo 'output.txt'
    & $python.Source -S $script $workflow *> $output
    [pscustomobject]@{ Code = $LASTEXITCODE; Output = Get-Content -LiteralPath $output -Raw }
}

try {
    New-Item -ItemType Directory -Path $root | Out-Null

    $emptyFlowJobs = Invoke-Gate 'jobs: {}'
    if ($emptyFlowJobs.Code -eq 0 -or $emptyFlowJobs.Output -notmatch 'flow-style or empty') {
        throw "a flow-style jobs mapping must fail closed instead of being skipped:`n$($emptyFlowJobs.Output)"
    }

    $flow = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  lint:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build, lint]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($flow.Code -ne 0) { throw "flow needs should pass without site packages:`n$($flow.Output)" }

    $block = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  lint:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs:
      - build
      - lint
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($block.Code -ne 0) { throw "block needs should pass without site packages:`n$($block.Output)" }

    $missing = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  lint:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: build
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($missing.Code -eq 0 -or $missing.Output -notmatch "not gated by 'ci-gate': lint") {
        throw "an omitted job must fail clearly:`n$($missing.Output)"
    }

    # --- Fail-open regression: a QUOTED job key is valid Actions syntax. It used to be
    #     invisible to the job scan, so it could never appear in missing-set arithmetic
    #     and the gate printed "all N job(s) accounted for" over an ungated quality job.
    $quotedUngated = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  "security-scan":
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($quotedUngated.Code -eq 0 -or $quotedUngated.Output -notmatch "not gated by 'ci-gate': security-scan") {
        throw "a quoted ungated job must be caught, not silently accounted for:`n$($quotedUngated.Output)"
    }

    $quotedGated = Invoke-Gate @'
jobs:
  'build':
    runs-on: ubuntu-latest
  "security-scan":
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: ['build', "security-scan"]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($quotedGated.Code -ne 0) { throw "quoted job keys and quoted flow needs must pass:`n$($quotedGated.Output)" }

    # --- Fail-closed regressions: four valid YAML forms that used to misparse into an
    #     empty or short `needs` list, reddening a correct workflow.
    $fourSpaceSeq = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  lint:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs:
    - build
    - lint
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($fourSpaceSeq.Code -ne 0) { throw "a 4-space block sequence is valid YAML and must pass:`n$($fourSpaceSeq.Output)" }

    $commentedSeq = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  lint:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs:
      - build
    # lint is the slow one
      - lint
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($commentedSeq.Code -ne 0) { throw "a comment inside the needs sequence must not truncate it:`n$($commentedSeq.Output)" }

    $quotedSeqItems = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  lint:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs:
      - "build"
      - 'lint'
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($quotedSeqItems.Code -ne 0) { throw "quoted block sequence items must be read:`n$($quotedSeqItems.Output)" }

    $commentedJobsKey = Invoke-Gate @'
jobs: # every job in this workflow
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($commentedJobsKey.Code -ne 0) { throw "a trailing comment on 'jobs:' must not hide every job:`n$($commentedJobsKey.Output)" }

    # --- The parser must refuse to report coverage it cannot verify.
    $unparsable = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  <<: *shared
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($unparsable.Code -eq 0 -or $unparsable.Output -notmatch 'unparsable line at job indentation') {
        throw "an unclassifiable line at job indentation must fail closed:`n$($unparsable.Output)"
    }

    # --- A conditional job feeding the gate reports green while checking nothing,
    #     because the gate counts `skipped` as a pass.
    $conditionalFeeder = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  secrets:
    if: github.event_name == 'pull_request'
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build, secrets]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($conditionalFeeder.Code -eq 0 -or $conditionalFeeder.Output -notmatch "job-level 'if:' on job\(s\) feeding 'ci-gate': secrets") {
        throw "a conditional job feeding the gate must fail:`n$($conditionalFeeder.Output)"
    }

    $env:GATE_CONDITIONAL_EXEMPT = 'secrets'
    $conditionalExempted = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  secrets:
    if: github.event_name == 'pull_request'
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build, secrets]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    $env:GATE_CONDITIONAL_EXEMPT = ''
    if ($conditionalExempted.Code -ne 0) {
        throw "a named GATE_CONDITIONAL_EXEMPT job must pass:`n$($conditionalExempted.Output)"
    }

    # X3 (adversarial review 20260929T030431Z): a block-scalar job-level `if:` is still
    # a condition. `if: >` carrying `always()` on its continuation lines used to mark
    # the job CONDITIONAL on the bare header -- a false RED on an unconditional feeder.
    $blockScalarIf = Invoke-Gate @'
jobs:
  build:
    if: >
      always()
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($blockScalarIf.Code -ne 0) {
        throw "a block-scalar ``if: >`` folding to always() must not mark the feeder conditional:`n$($blockScalarIf.Output)"
    }

    # ...and the same unfold decides whether a feeder over a conditional/exempt
    # dependency RUNS REGARDLESS: the folded always() stops the skip propagating.
    $env:GATE_CONDITIONAL_EXEMPT = 'secrets'
    $blockScalarRunsRegardless = Invoke-Gate @'
jobs:
  secrets:
    if: github.event_name == 'pull_request'
    runs-on: ubuntu-latest
  build:
    needs: [secrets]
    if: >
      always()
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build, secrets]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    $env:GATE_CONDITIONAL_EXEMPT = ''
    if ($blockScalarRunsRegardless.Code -ne 0) {
        throw "a feeder whose block-scalar ``if: >`` folds to always() runs regardless of an exempt dependency:`n$($blockScalarRunsRegardless.Output)"
    }

    # --- The gate's OWN semantics. Both of these keep the job, its name and its needs:
    #     list intact, so neither is visible as a coverage change in a diff -- and both
    #     leave the required context reporting green while deciding nothing.
    $noAlways = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($noAlways.Code -eq 0 -or $noAlways.Output -notmatch "must carry ``if: always\(\)`` -- found no job-level 'if:'") {
        throw "a gate without always() must fail: it is skipped exactly when it was needed:`n$($noAlways.Output)"
    }

    $narrowedCondition = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always() && github.event_name == 'push'
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($narrowedCondition.Code -eq 0 -or $narrowedCondition.Output -notmatch 'must carry') {
        throw "a compound gate condition must fail -- a gate that runs only sometimes is the defect:`n$($narrowedCondition.Output)"
    }

    $noAggregation = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - run: echo "all good"
'@
    if ($noAggregation.Code -eq 0 -or $noAggregation.Output -notmatch 'has no step whose `if:` references a') {
        throw "a gate that aggregates nothing must fail:`n$($noAggregation.Output)"
    }

    # THE DIAGNOSTIC ECHO MUST NOT SATISFY THE AGGREGATION CHECK. The house skeleton shipped
    # `echo "Upstream results: ${{ join(needs.*.result, ', ') }}"` in the SAME step as the
    # gating `if:` (it now passes the expression through `env:`, see below). While this assertion searched the whole job block, deleting the `if:` --
    # so the step runs unconditionally and never fails -- still passed, because the echo
    # matched. That is exactly the "guts only the aggregation step" neuter the checker
    # exists to catch, so it was blind to its own subject.
    $echoOnly = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Fail if any upstream job did not succeed
        run: |
          echo "Upstream results: ${{ join(needs.*.result, ', ') }}"
'@
    if ($echoOnly.Code -eq 0 -or $echoOnly.Output -notmatch 'has no step whose `if:` references a') {
        throw "a needs.*.result in a run: body must not satisfy the aggregation check:`n$($echoOnly.Output)"
    }

    # The real shape -- gating condition AND diagnostic echo together -- must still pass,
    # or the tightening would red every gate the scaffold ships.
    #
    # The expression lives in `env:`, not in the body. The checker refuses any `${{ }}`
    # inside a gate `run:` body, because GitHub substitutes it textually before the shell
    # parses the line and it can splice a separator or an early exit into an otherwise
    # inert message. This fixture carried the pre-hoist spelling and so began failing the
    # moment the hardened checker became canonical -- the house shape it exists to protect
    # had moved, and the fixture had not.
    $conditionAndEcho = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Fail if any upstream job did not succeed
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        env:
          RESULTS: ${{ join(needs.*.result, ', ') }}
        run: |
          echo "Upstream results: $RESULTS"
          exit 1
'@
    if ($conditionAndEcho.Code -ne 0) {
        throw "the shipped gate shape (step if: plus diagnostic echo) must pass:`n$($conditionAndEcho.Output)"
    }

    # And the PRE-HOIST spelling must now be REFUSED, which is the property the migration
    # rests on. Without this, the fixture above could be hoisted to make the suite green
    # while the checker quietly went back to accepting an interpolated body.
    $inlineInterpolation = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Fail if any upstream job did not succeed
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: |
          echo "Upstream results: ${{ join(needs.*.result, ', ') }}"
          exit 1
'@
    if ($inlineInterpolation.Code -eq 0) {
        throw "a `${{ }} interpolation inside a gate run: body must be refused:`n$($inlineInterpolation.Output)"
    }

    # --- ordinary failing spellings must be ACCEPTED --------------------------------
    # The allowlist is fail-closed, so a rejection here is a PERMANENTLY RED required
    # check on a correct gate - in every repository this asset is installed into.
    # The `||`/`&&` guard spellings were briefly here and have
    # moved to the rejection list below: they exit ZERO when their test passes, and the
    # gate step's own `if:` has already decided that an upstream job failed.
    $failableBodies = [ordered]@{
        'exit with redirection'    = 'exit 1 >&2'
        # `echo` cannot fail, so `&&` here always fires -- unlike the guard forms below,
        # where the left side is a real test that decides whether the exit runs at all.
        'message then exit'        = 'echo "::error::bad" >&2 && exit 1'
    }
    foreach ($failable in $failableBodies.GetEnumerator()) {
        $body = $failable.Value
        $failableGate = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Fail if any upstream job did not succeed
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: $body
"@
        if ($failableGate.Code -ne 0) {
            throw "a valid failing form was rejected ($($failable.Key)): $body`n$($failableGate.Output)"
        }
    }

    # --- inert text must not read as a failing command ------------------------------
    # Four independent escapes were found in the old separator-splitting heuristic, each
    # producing a step that exits 0 while reading as failable. The checker now recognises
    # a small set of verified forms instead of parsing arbitrary shell, so each of these
    # must be REJECTED.
    $inertBodies = [ordered]@{
        'a multi-line echo whose string contains exit 1' = 'echo "\n exit 1 \n"'
        'echo with then as an argument'                  = 'echo then exit 1'
        'a piped exit'                                   = 'exit 1 | true'
        'a short-circuited false'                        = 'false || true'
        'a successful exit guarding a failing one'        = 'exit 0 || exit 1'
        # A substituted exit code is deliberately still rejected: its value cannot be
        # read from the file, which is the whole basis on which this checker vouches.
        'a substituted exit code'                        = 'exit "$code"'
        # --- the round-1 widening, reverted. Each of these EXITS ZERO on the branch it
        #     actually takes, so accepting them let a gate stay green over a failed lane.
        #     The gate step's own `if:` has already decided that an upstream job failed;
        #     a second test inside the body can only re-decide it the wrong way.
        # Quoted: a bare leading `[` is a YAML flow sequence, so the file would not parse at all.
        'a test guarding the exit with ||'               = '''[ -z "$x" ] || exit 1'''
        'a test guarding the exit with &&'               = 'test -n "$x" && exit 1'
        # The `if <test>; then exit 1; fi` house forms were carried as a stated residual
        # for exactly as long as a repo still shipped one. They exit ZERO when the test
        # fails, which is the same fail-open as the `||`/`&&` spellings above.
        'a test guarding the exit with if'               = 'if [ -z "$x" ]; then exit 1; fi'
        # mask_quoted blanks the message, so a `.*` throw tail normalised this to
        # `throw || true` and fullmatched -- while bash `-e` does not fire on a command
        # whose status `||` consumes, so the step exits 0.
        'a guarded pwsh throw'                           = 'throw "upstream failed" || true'
        # `\S+` as the redirect target swallowed the separator, so this fullmatched the
        # `false` arm while the step exits 0 on `true`.
        'a redirect target hiding a separator'           = 'false >/tmp/gate;true'
        # A conditional pwsh throw does not throw when its condition is false.
        'a conditional pwsh throw'                       = 'if ($false) { throw "failed" }'
        # THIS ASSERTION WAS REVERSED (adversarial review,
        # X2), and the reversal is recorded rather than quietly applied. This body sat
        # in $failableBodies above as 'unconditional pwsh throw': with no `shell:` key
        # the runner default is bash off Windows, and under bash `throw` is not a
        # keyword -- it resolves through PATH, which an earlier step in the same job
        # can write via GITHUB_PATH. A committed executable named `throw` that exits 0
        # then turns the gate green over a failed dependency. `throw` is accepted only
        # when the effective shell resolves to pwsh (step `shell:` or
        # `defaults.run.shell`) -- those cases are pinned below.
        'an unconditional pwsh throw with no shell key'  = 'throw "upstream failed"'
        # THE MIRROR REVERSAL, recorded the same way:
        # 'false with redirection' sat in $failableBodies above, spelled with no
        # `shell:` key. `false` is a builtin only under bash; with no shell key the
        # runner may be pwsh on Windows, where `false` resolves through PATH, which
        # an earlier step in the same job can write via GITHUB_PATH -- a committed
        # executable named `false` that exits 0 then turns the gate green over a
        # failed dependency, exactly the `throw`-under-bash shape above with the
        # shells swapped. `false` is accepted only when the effective shell resolves
        # POSIX (step `shell:` or `defaults.run.shell`) -- those cases are pinned
        # below.
        'an unconditional false with no shell key'       = 'false'
        'a false with redirection and no shell key'      = 'false 2>/dev/null'
    }
    foreach ($inert in $inertBodies.GetEnumerator()) {
        $body = $inert.Value
        $inertGate = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Fail if any upstream job did not succeed
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: $body
"@
        if ($inertGate.Code -eq 0) {
            throw "inert gate body accepted as failable ($($inert.Key)): $body"
        }
        if ($inertGate.Output -notmatch 'not a recognised failing form') {
            throw "rejection of '$($inert.Key)' must name the supported forms:`n$($inertGate.Output)"
        }
    }

    # --- `false` IS accepted once the shell is declared POSIX -------------------------
    # Step-level `shell: bash` first, then the job-level default -- the two spellings
    # the allowlist resolves. `exit` needs no such fixture because it is a builtin
    # under both candidate shells and is accepted with no shell key at all.
    $bashFalse = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Fail if any upstream job did not succeed
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: bash
        run: false 2>/dev/null
'@
    if ($bashFalse.Code -ne 0) {
        throw "a declared-bash ``false`` gate body must pass:`n$($bashFalse.Output)"
    }

    $defaultBashFalse = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    defaults:
      run:
        shell: bash
    steps:
      - name: Fail if any upstream job did not succeed
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: false
'@
    if ($defaultBashFalse.Code -ne 0) {
        throw "a defaults.run.shell bash ``false`` gate body must pass:`n$($defaultBashFalse.Output)"
    }

    # A pwsh DEFAULT refuses `false` through the pwsh arm's own message, without ever
    # reaching the bash reader.
    $defaultPwshFalse = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    defaults:
      run:
        shell: pwsh
    steps:
      - name: Fail if any upstream job did not succeed
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: false
'@
    if ($defaultPwshFalse.Code -eq 0) {
        throw "a defaults.run.shell pwsh ``false`` gate body must be refused:`n$($defaultPwshFalse.Output)"
    }
    if ($defaultPwshFalse.Output -notmatch 'only inert Write-Host') {
        throw "the pwsh refusal must name the supported pwsh forms:`n$($defaultPwshFalse.Output)"
    }

    # A per-job gate: one step neutered, another still failable. Breaking on the first
    # failable step accepted the whole gate on that one survivor, so `lint` could fail
    # while the required context stayed green.
    $partiallyNeutered = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  lint:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build, lint]
    runs-on: ubuntu-latest
    steps:
      - name: Fail on build
        if: always() && (needs.build.result != 'success')
        run: exit 1
      - name: Fail on lint
        if: always() && (needs.lint.result != 'success')
        continue-on-error: true
        run: exit 1
'@
    if ($partiallyNeutered.Code -eq 0) {
        throw "a dependency referenced only by a step that cannot fail must not count as gated:`n$($partiallyNeutered.Output)"
    }
    if ($partiallyNeutered.Output -notmatch 'referenced only by steps that cannot') {
        throw "the partial-gate rejection must name the unenforced dependency:`n$($partiallyNeutered.Output)"
    }

    # A BLOCK-SCALAR condition is still a condition. `if: >` carries its value on the
    # following, more-indented lines; a checker that reads only the `if:` line itself sees
    # an empty value and reports a spurious failure on correct configuration.
    $blockScalarCondition = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Fail if any upstream job did not succeed
        if: >
          always() && (contains(needs.*.result, 'failure') ||
          contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($blockScalarCondition.Code -ne 0) {
        throw "a block-scalar step condition must be read:`n$($blockScalarCondition.Output)"
    }

    # ...including the forms carrying an explicit INDENTATION INDICATOR. `>2`, `|2-` and
    # `|-2` are all valid YAML headers; a header regex of only [|>][+-]? treats `>2` as an
    # ordinary truthy value, never reads the continuation, and reds a correct gate.
    $blockScalarIndented = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Fail if any upstream job did not succeed
        if: >2
          always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($blockScalarIndented.Code -ne 0) {
        throw "a block scalar with an indentation indicator must be read:`n$($blockScalarIndented.Output)"
    }

    # A folded condition on a DASH-form step must end at the `if:` key's column. Measuring
    # the line instead put the bar at the dash, so the sibling `run:` and its whole body
    # were absorbed into the condition -- and the gate's own diagnostic echo of
    # `join(needs.*.result, ', ')` inside that body then satisfied the aggregation check
    # for a step whose condition is literally `false`. Fail-open, reached by way of a fix
    # for the dash form.
    $dashFoldedFalsy = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: >-
          false
        run: |
          echo "Upstream results: ${{ join(needs.*.result, ', ') }}"
          exit 1
'@
    if ($dashFoldedFalsy.Code -eq 0 -or $dashFoldedFalsy.Output -notmatch 'has no step whose ') {
        throw "a folded condition must not absorb the sibling run: body:`n$($dashFoldedFalsy.Output)"
    }

    # The same shape with a real condition still has to pass, or the rule above bought its
    # strictness by reddening a correct gate.
    $dashFolded = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: >-
          always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($dashFolded.Code -ne 0) {
        throw "a folded condition on a dash-form step must be read:`n$($dashFolded.Output)"
    }

    # A comment naming the expression must not satisfy the aggregation check.
    $commentedAggregation = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      # this used to check needs.*.result
      - run: echo "all good"
'@
    if ($commentedAggregation.Code -eq 0 -or $commentedAggregation.Output -notmatch 'has no step whose `if:` references a') {
        throw "a commented-out aggregation must not count as aggregation:`n$($commentedAggregation.Output)"
    }

    # Three valid spellings of the same condition, and per-job result references.
    $spellings = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: ${{ always() }}
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (needs.build.result != 'success')
        run: exit 1
'@
    if ($spellings.Code -ne 0) {
        throw "`${{ always() }}` and a per-job result reference are both valid and must pass:`n$($spellings.Output)"
    }

    $quotedAlways = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    'if': "always()"
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($quotedAlways.Code -ne 0) {
        throw "a quoted 'if' key and quoted always() value must pass:`n$($quotedAlways.Output)"
    }

    # A `run:` BLOCK-SCALAR BODY containing text shaped like a real step `if:` line must
    # not be mistaken for one. Here the gate's actual step-level `if:` has been deleted
    # (the step runs unconditionally and never fails), but an earlier diagnostic step's
    # `run: |` payload prints a line that LOOKS like `if: contains(needs.*.result, ...)`
    # at step-body indentation. A checker that scans every line for the STEP_IF_VALUE
    # shape, blind to whether it sits inside a preceding block scalar, reads that printed
    # text as the real condition and reports the gate as aggregating -- fail-open on a
    # gate that aggregates nothing.
    $conditionInRunBody = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Explain the gate shape
        run: |
          cat <<'EOF'
          if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
          EOF
      - name: Fail if any upstream job did not succeed
        run: exit 1
'@
    if ($conditionInRunBody.Code -eq 0 -or $conditionInRunBody.Output -notmatch 'has no step whose `if:` references a') {
        throw "if:-shaped text inside a preceding run: body must not count as a real step condition:`n$($conditionInRunBody.Output)"
    }

    $conditionInQuotedRunBody = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Explain the gate shape
        'run': |
          cat <<'EOF'
          if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
          EOF
      - name: Fail if any upstream job did not succeed
        run: exit 1
'@
    if ($conditionInQuotedRunBody.Code -eq 0 -or $conditionInQuotedRunBody.Output -notmatch 'has no step whose `if:` references a') {
        throw "if:-shaped text inside a quoted run: body must not count as a real step condition:`n$($conditionInQuotedRunBody.Output)"
    }

    # The same shape but with a GENUINE step-level `if:` after the look-alike run: body
    # must still pass, or the fix above bought its strictness by reddening a correct gate.
    $conditionAfterRunBody = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - name: Explain the gate shape
        run: |
          echo "This gate is wired like:"
          echo "  if: contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled')"
      - name: Fail if any upstream job did not succeed
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($conditionAfterRunBody.Code -ne 0) {
        throw "a real step if: after a look-alike run: body must still be read:`n$($conditionAfterRunBody.Output)"
    }

    $workflowDir = Join-Path $root 'workflows'
    New-Item -ItemType Directory -Path $workflowDir | Out-Null
    @'
name: Metadata only
'@ | Set-Content -LiteralPath (Join-Path $workflowDir 'metadata.yml') -Encoding utf8
    @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@ | Set-Content -LiteralPath (Join-Path $workflowDir 'ci.yml') -Encoding utf8
    $directoryOutput = Join-Path $root 'directory-output.txt'
    & $python.Source -S $script $workflowDir *> $directoryOutput
    if ($LASTEXITCODE -ne 0 -or (Get-Content -LiteralPath $directoryOutput -Raw) -notmatch 'no jobs -- not a workflow, skipped') {
        throw "directory mode must skip a jobs-less YAML file while checking real workflows:`n$(Get-Content -LiteralPath $directoryOutput -Raw)"
    }

    $emptyFile = Invoke-Gate "name: Metadata only"
    if ($emptyFile.Code -eq 0 -or $emptyFile.Output -notmatch 'no jobs found') {
        throw "file mode must fail closed when its named workflow has no jobs:`n$($emptyFile.Output)"
    }

    # Historical FX8: a jobs-bearing file without the aggregate must fail closed.
    $missingGate = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
'@
    if ($missingGate.Code -eq 0 -or $missingGate.Output -notmatch "no 'ci-gate' job") {
        throw "a jobs-bearing file without ci-gate must be refused:`n$($missingGate.Output)"
    }

    $env:GATE_EXEMPT = 'removed-job'
    try {
        $staleExemption = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    }
    finally { $env:GATE_EXEMPT = '' }
    if ($staleExemption.Code -eq 0 -or $staleExemption.Output -notmatch 'name jobs that do not exist: removed-job') {
        throw "a stale exemption must name its nonexistent job and fail:`n$($staleExemption.Output)"
    }

    # ── Gate scripts must be tiered HIGH ────────────────────────────────────────
    # A script a merge-blocking job runs from the PR's own checkout decides what can
    # merge. The guard's named-path list cannot cover a checker one repository authored
    # later, so this is derived from what the workflow actually invokes.
    #
    # Every case builds a MINI REPO in temp -- .claude/review-policy.json, the script,
    # and .github/workflows/ci.yml -- because the assertion resolves the policy by
    # walking up from the workflow file. The cases above deliberately have no policy in
    # scope, which is what keeps them asserting only what they were written to assert.
    # MULTI-SEGMENT Join-Path throughout, and the script paths are split on '/' rather
    # than pasted in: an embedded '\' is not a directory separator on POSIX, so a fixture
    # built that way creates one file whose NAME contains backslashes. The check then
    # finds no policy, asserts nothing, and every case here passes on Linux while
    # proving nothing -- the exact inert-test shape this check exists to catch, and the
    # same trap already recorded in run-tests/test/verify-contract.ps1. Green on ubuntu is
    # therefore not evidence these fixtures are sound; only the separators are.
    function New-GateRepo([string] $policyJson, [string[]] $scriptPaths, [string] $yaml) {
        $repo = Join-Path $root ('repo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $repo '.claude') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $repo '.github' 'workflows') -Force | Out-Null
        if ($null -ne $policyJson) {
            $policyJson | Set-Content -LiteralPath (Join-Path $repo '.claude' 'review-policy.json') -Encoding utf8
        }
        foreach ($relative in $scriptPaths) {
            $full = $repo
            foreach ($segment in ($relative -split '/')) { $full = Join-Path $full $segment }
            New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force | Out-Null
            '# probe' | Set-Content -LiteralPath $full -Encoding utf8
        }
        $workflow = Join-Path $repo '.github' 'workflows' 'ci.yml'
        $yaml | Set-Content -LiteralPath $workflow -Encoding utf8
        $output = Join-Path $repo 'output.txt'
        & $python.Source -S $script $workflow *> $output
        [pscustomobject]@{
            Code = $LASTEXITCODE
            Output = Get-Content -LiteralPath $output -Raw
        }
    }

    $gatedYaml = @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - shell: pwsh
        run: ./scripts/assert-coverage-floor.ps1 -MinimumLineRate 70
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@

    # 1. Gated step runs a repo-local script that no high glob covers -> FAIL.
    $unprotected = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml"],"low":[]}' `
        @('scripts/assert-coverage-floor.ps1') $gatedYaml
    if ($unprotected.Code -eq 0 -or $unprotected.Output -notmatch 'not tiered\s+HIGH') {
        throw "a gate script outside the high list must fail:`n$($unprotected.Output)"
    }
    if ($unprotected.Output -notmatch 'assert-coverage-floor\.ps1') {
        throw "the failure must name the offending script:`n$($unprotected.Output)"
    }

    # 2. Same workflow, script named exactly in the high list -> PASS.
    $protected = New-GateRepo '{"version":1,"high":["scripts/assert-coverage-floor.ps1"],"low":[]}' `
        @('scripts/assert-coverage-floor.ps1') $gatedYaml
    if ($protected.Code -ne 0) {
        throw "a gate script named in the high list must pass:`n$($protected.Output)"
    }

    # 3. Covered by a GLOB rather than an exact path -> PASS. The hook tiers this
    # repository HIGH, so a checker that rejected it would be a false RED — the
    # divergence glob_to_regex is mirrored to prevent.
    $globbed = New-GateRepo '{"version":1,"high":["scripts/**","actions/**"],"low":[]}' `
        @('scripts/assert-coverage-floor.ps1') $gatedYaml
    if ($globbed.Code -ne 0) {
        throw "a high glob covering the script must pass:`n$($globbed.Output)"
    }

    # 4. No repo-local scripts in any gated step -> PASS, silently. Most repos.
    $noScripts = New-GateRepo '{"version":1,"high":[],"low":[]}' @() @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: dotnet build
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($noScripts.Code -ne 0) {
        throw "a workflow invoking no repo-local scripts must pass:`n$($noScripts.Output)"
    }
    if ($noScripts.Output -match 'gate script') {
        throw "with no gate scripts the check must say nothing:`n$($noScripts.Output)"
    }

    # 5. A script named in a gated step but ABSENT from the repo -> PASS. The candidate
    # cannot be edited to neuter anything, and reddening a repo over a file it does not
    # have is the false-RED direction.
    $missingFile = New-GateRepo '{"version":1,"high":[],"low":[]}' @() $gatedYaml
    if ($missingFile.Code -ne 0) {
        throw "a script that does not exist on disk must not be asserted about:`n$($missingFile.Output)"
    }

    # 6. Script run only by a job that does NOT feed the gate -> PASS. It cannot fail
    # the merge barrier, so requiring it HIGH would be cost without a control.
    $env:GATE_EXEMPT = 'docs'
    try {
        $ungated = New-GateRepo '{"version":1,"high":[],"low":[]}' `
            @('scripts/publish-docs.ps1') @'
jobs:
  build:
    runs-on: ubuntu-latest
  docs:
    runs-on: ubuntu-latest
    steps:
      - shell: pwsh
        run: ./scripts/publish-docs.ps1
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
        if ($ungated.Code -ne 0) {
            throw "a script run only by a non-gated job must not be required HIGH:`n$($ungated.Output)"
        }
    }
    finally { $env:GATE_EXEMPT = '' }

    # 7. A block-scalar run: body, which is how the house shape writes a multi-line
    # step. The body lines are read through continuation_lines, not the inline value.
    $blockScalar = New-GateRepo '{"version":1,"high":[],"low":[]}' `
        @('scripts/assert-coverage-floor.ps1') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - shell: pwsh
        run: |
          dotnet build
          ./scripts/assert-coverage-floor.ps1 -MinimumLineRate 70
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($blockScalar.Code -eq 0 -or $blockScalar.Output -notmatch 'assert-coverage-floor\.ps1') {
        throw "a script invoked inside a block-scalar run: body must be seen:`n$($blockScalar.Output)"
    }
    $workingDirectoryYaml = @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - working-directory: src/your-ui
        run: python scripts/assert-coverage-floor.ps1
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    $workingDirectory = New-GateRepo '{"version":1,"high":["src/your-ui/scripts/assert-coverage-floor.ps1"],"low":[]}' `
        @('src/your-ui/scripts/assert-coverage-floor.ps1') $workingDirectoryYaml
    if ($workingDirectory.Code -ne 0) {
        throw "a gate script must be resolved under its working-directory:`n$($workingDirectory.Output)"
    }

    $siblingWorkingDirectory = New-GateRepo '{"version":1,"high":[],"low":[]}' @('scripts/assert-coverage-floor.ps1') @'
jobs:
  earlier:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: unrelated
  build:
    runs-on: ubuntu-latest
    steps:
      - run: python scripts/assert-coverage-floor.ps1
  ci-gate:
    if: always()
    needs: [earlier, build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($siblingWorkingDirectory.Code -eq 0 -or $siblingWorkingDirectory.Output -notmatch 'scripts/assert-coverage-floor.ps1') {
        throw "a sibling job's working-directory must not hide this gate script:`n$($siblingWorkingDirectory.Output)"
    }

    $multiLineCd = New-GateRepo '{"version":1,"high":[],"low":[]}' @('scripts/assert-coverage-floor.ps1') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: |
          cd subdir
          python scripts/assert-coverage-floor.ps1
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($multiLineCd.Code -eq 0 -or $multiLineCd.Output -notmatch 'after a directory change') {
        throw "a gate script after a multi-line directory change must fail closed:`n$($multiLineCd.Output)"
    }

    # 8. No review policy in scope -> PASS, asserting nothing. review-policy-guard.yml
    # owns a missing policy; duplicating it here would make THIS check fail on a
    # repository whose actual problem is elsewhere.
    $noPolicy = New-GateRepo $null @('scripts/assert-coverage-floor.ps1') $gatedYaml
    if ($noPolicy.Code -ne 0) {
        throw "with no review policy in scope nothing must be asserted:`n$($noPolicy.Output)"
    }

    # 8b. A second JSON document is not "no policy": the policy exists and cannot be read.
    $twoDocuments = New-GateRepo ('{"high":[]}' + "`n" + '{"high":[]}') @('scripts/assert-coverage-floor.ps1') $gatedYaml
    if ($twoDocuments.Code -eq 0 -or $twoDocuments.Output -notmatch 'not one JSON document') {
        throw "a two-document review policy must fail closed:`n$($twoDocuments.Output)"
    }

    # 9. EVERY directory root GATE_SCRIPT admits, not just the one the cases above use.
    # The cases above all place their script under `scripts/`, so the other three
    # alternatives were unexercised: an edit tightening or loosening one of them would
    # have regressed detection for that root with the suite still green. That is the same
    # "verified only by cases that cannot fail" class this whole check exists to close, so
    # it is worth the twelve lines. `build/` and `tools/` are admitted but unused across
    # the estate today (checked, 2026-09-09, 26 repos); they stay in the pattern because a
    # gate script the check does not SEE is the fail-open direction, and are pinned here so
    # they cannot rot unnoticed.
    foreach ($prefix in @('.github/scripts', 'build', 'tools', 'src/scripts')) {
        $rooted = New-GateRepo '{"version":1,"high":[],"low":[]}' @("$prefix/probe.py") @"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: python $prefix/probe.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        if ($rooted.Code -eq 0 -or $rooted.Output -notmatch 'probe\.py') {
            throw "a gate script under $prefix/ must be detected:`n$($rooted.Output)"
        }
    }

    # A resolved full path must not also require an unrelated root suffix HIGH.
    foreach ($prefix in @('src/scripts', '.github/scripts')) {
        $fullPath = New-GateRepo "{`"version`":1,`"high`":[`"$prefix/gate.py`"],`"low`":[]}" @("$prefix/gate.py", 'scripts/gate.py') @"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: python $prefix/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        if ($fullPath.Code -ne 0) {
            throw "a resolved $prefix/gate.py must not require the unrelated scripts/gate.py HIGH:`n$($fullPath.Output)"
        }
    }

    # A COMMENTED block-scalar opener is a real spelling, and the scan tested the RAW
    # value against an anchored BLOCK_SCALAR, so `run: | # build log` matched neither
    # branch properly: the else arm yielded the bare `|` and advanced one line, skipping
    # the whole payload. The script inside was then invisible and escaped the HIGH-tier
    # requirement -- fail-open on the control this check exists to be.
    $commentedScalar = New-GateRepo '{"version":1,"high":[],"low":[]}' @('.github/scripts/probe.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: | # build log
          python .github/scripts/probe.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($commentedScalar.Code -eq 0 -or $commentedScalar.Output -notmatch 'probe\.py') {
        throw "a gate script inside a commented block scalar must be detected:`n$($commentedScalar.Output)"
    }

    # ── Windows path spellings reach the same gate script ──────────────
    # Windows resolves a path separator- and case-insensitively, so a gate job on a
    # windows-latest runner executes `.\scripts\probe.ps1` exactly as it executes the
    # POSIX spelling. GATE_SCRIPT admitted only `/` and lowercase extensions, so neither
    # Windows form was seen and assert_gate_scripts asserted NOTHING -- a repo-authored
    # gate script left editable in a NORMAL-tier pull request, reached by punctuation
    # rather than by deleting anything. Probed before the fix: both spellings exited 0.
    #
    # Each spelling is pinned in BOTH directions. Detection alone would pass with the
    # path captured in a form no policy glob can ever match, which reports every such
    # script as untiered forever -- correct-looking and permanently red.
    foreach ($spelling in @('.\scripts\probe.ps1', './scripts/probe.PS1', '.\scripts\probe.PS1')) {
        $windowsYaml = @"
jobs:
  build:
    runs-on: windows-latest
    steps:
      - shell: pwsh
        run: $spelling
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        $windowsUntiered = New-GateRepo '{"version":1,"high":[],"low":[]}' @('scripts/probe.ps1') $windowsYaml
        if ($windowsUntiered.Code -eq 0) {
            throw "the Windows spelling '$spelling' must be detected as a gate script:`n$($windowsUntiered.Output)"
        }
        # The COMMITTED spelling must be reported, not the one the workflow typed.
        # This is the assertion that is not inert on Windows: there a mixed-case
        # `probe.PS1` resolves through the case-insensitive filesystem, so a checker
        # that skipped the resolution would still detect the script and still fail --
        # correctly, but reporting `probe.PS1`, a key no exact policy entry can match.
        # On Linux the same missing resolution fails the line above instead. One
        # fixture, both platforms, and it cannot pass while the resolution is absent.
        if ($windowsUntiered.Output -cnotmatch 'scripts/probe\.ps1') {
            throw "the committed spelling must be reported for '$spelling', not the typed one:`n$($windowsUntiered.Output)"
        }
        # The captured path must be normalised to `/`, or the policy glob below -- which
        # every repository writes with `/` -- could never cover it.
        $windowsTiered = New-GateRepo '{"version":1,"high":["scripts/**","actions/**"],"low":[]}' @('scripts/probe.ps1') $windowsYaml
        if ($windowsTiered.Code -ne 0) {
            throw "a high glob must cover the Windows spelling '$spelling':`n$($windowsTiered.Output)"
        }
    }

    # A path-shaped token that is NOT a gate script must stay unmatched. The widening
    # above touched the separator and extension classes, which is exactly where an
    # over-broad pattern would start claiming ordinary arguments.
    $notAScript = New-GateRepo '{"version":1,"high":[],"low":[]}' @() @'
jobs:
  build:
    runs-on: windows-latest
    steps:
      - shell: pwsh
        run: dotnet test --results-directory .\artifacts\results
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($notAScript.Code -ne 0) {
        throw "a Windows-spelled non-script argument must not be claimed as a gate script:`n$($notAScript.Output)"
    }

    # ── A BOM'd workflow is still a workflow ──────────────────────────
    # `JOBS_KEY` is anchored at `^`, so a plain utf-8 read left the BOM in front of
    # `jobs:` and the line never matched. In FILE mode -- how the estate wires this --
    # that exited 1 with "no jobs found": a permanently red required check over a valid
    # workflow, triggered by nothing more than a Windows editor saving the file. In
    # DIRECTORY mode it was written off as "not a workflow, skipped" and every job in it
    # escaped coverage instead. Pinned as an EQUIVALENCE to its BOM-less twin, because
    # the defect is precisely that the two behaved differently.
    $bomYaml = @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    $plain = Invoke-Gate $bomYaml
    $bom = Invoke-Gate $bomYaml -Bom
    if ($plain.Code -ne 0) { throw "the BOM control workflow must pass without a BOM:`n$($plain.Output)" }
    if ($bom.Code -ne $plain.Code) {
        throw "a BOM must not change the verdict (plain=$($plain.Code) bom=$($bom.Code)):`n$($bom.Output)"
    }
    if ($bom.Output -match 'no jobs') {
        throw "a BOM'd workflow must not read as having no jobs:`n$($bom.Output)"
    }

    # ── pwsh `throw` with a trailing comment ──────────────────────────
    # The pwsh arm fullmatched the joined block-scalar body with no comment handling,
    # while its bash sibling masks then strips them. So `exit 1 # note` was accepted and
    # the identical pwsh `throw "..." # note` was refused -- a false RED on a gate that
    # does fail, and only in the block-scalar form, since the inline form goes through
    # strip_inline_comment.
    $pwshCases = @(
        @{ Name = 'trailing comment';      Body = 'throw "an upstream job did not succeed" # keep the message greppable' }
        @{ Name = 'hash inside message';   Body = 'throw "an upstream job did not succeed # see the runbook"' }
        @{ Name = 'backtick-escaped quote'; Body = 'throw "an escaped quote `" then # still inside message" # trailing comment' }
        @{ Name = 'doubled single quote'; Body = "throw 'it''s # still inside message' # trailing comment" }
        @{ Name = 'comment on its own line'; Body = "# the gate`n          throw `"an upstream job did not succeed`"" }
    )
    foreach ($case in $pwshCases) {
        $pwshGate = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: pwsh
        run: |
          $($case.Body)
"@
        if ($pwshGate.Code -ne 0) {
            throw "a pwsh throw with a $($case.Name) must be accepted:`n$($pwshGate.Output)"
        }
    }

    foreach ($shellCase in @(
        @{ Shell = 'bash --noprofile --norc -eo pipefail {0}'; Run = 'exit 1' },
        @{ Shell = 'pwsh -command ". ''{0}''"'; Run = 'throw "upstream failed"' }
    )) {
        $defaultShell = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: $($shellCase.Shell)
        run: $($shellCase.Run)
"@
        if ($defaultShell.Code -ne 0) {
            throw "the documented default shell template '$($shellCase.Shell)' must be recognized:`n$($defaultShell.Output)"
        }
    }
    $customShell = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: bash -x {0}
        run: exit 1
'@
    if ($customShell.Code -eq 0 -or $customShell.Output -notmatch 'unsupported shell') {
        throw "an unreviewed custom shell template must remain refused:`n$($customShell.Output)"
    }

    # Stripping comments must not have widened what the pwsh arm ACCEPTS. A body that is
    # more than an unconditional throw stays refused: the preceding command can decide
    # the exit status, which is the whole reason this arm is a fullmatch and not a search.
    $pwshNotBare = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: pwsh
        run: |
          Write-Host "upstream failed" # note
          if ($env:OK) { exit 0 }
          throw "an upstream job did not succeed"
'@
    if ($pwshNotBare.Code -eq 0) {
        throw "a pwsh body that is more than an unconditional throw must stay refused:`n$($pwshNotBare.Output)"
    }

    # ── Dot components in a gate-script path (CodeRabbit, on the review of this change) ──
    # `iterdir()` never yields `.` or `..`, so resolve_committed_paths walking them
    # literally matches nothing and drops the candidate -- fail-open. The exact
    # `is_file()` the walk replaced collapsed a single dot for free, via pathlib, so
    # omitting this was a REGRESSION and not an unchanged gap. Both spellings resolve to
    # the same committed file and must be required HIGH exactly as the plain spelling is.
    foreach ($dotted in @('./scripts/./probe.ps1', './scripts/sub/../probe.ps1')) {
        $dottedYaml = @"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: $dotted
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        $dottedRepo = New-GateRepo '{"version":1,"high":[],"low":[]}' @('scripts/probe.ps1', 'scripts/sub/keep.txt') $dottedYaml
        if ($dottedRepo.Code -eq 0) {
            throw "a gate script spelled '$dotted' must be detected:`n$($dottedRepo.Output)"
        }
        if ($dottedRepo.Output -cnotmatch 'scripts/probe\.ps1') {
            throw "'$dotted' must report the normalised committed path:`n$($dottedRepo.Output)"
        }
    }

    # A path climbing above the repository root is refused rather than clamped: nothing
    # outside the checkout is a repo-local gate script, and clamping would resolve it to
    # one that is.
    $escaping = New-GateRepo '{"version":1,"high":[],"low":[]}' @('scripts/probe.ps1') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: scripts/../../scripts/probe.ps1
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($escaping.Code -ne 0) {
        throw "a path escaping the repository must not be asserted about:`n$($escaping.Output)"
    }

    # J1 (adversarial review): a gate script referenced through a checkout-root
    # VARIABLE or an absolute runner path was captured WITH its prefix -- GATE_SCRIPT's
    # prefix classes are greedy and finditer never retries inside a consumed match -- so
    # the prefixed spelling resolved to nothing and the script went untiered. The suffix
    # starting at the recognised segment is a candidate now. A prefix that CLIMBS stays
    # excluded ($escaping above): its suffix is a different file at run time.
    foreach ($spelling in @('$GITHUB_WORKSPACE/scripts/gate.py', '$PWD/scripts/gate.py', '/home/runner/work/repo/repo/scripts/gate.py')) {
        $prefixedYaml = @"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: python3 $spelling
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        $prefixed = New-GateRepo '{"version":1,"high":[],"low":[]}' @('scripts/gate.py') $prefixedYaml
        if ($prefixed.Code -eq 0 -or $prefixed.Output -notmatch 'scripts/gate\.py') {
            throw "a gate script spelled through a root variable/absolute prefix ($spelling) must be detected:`n$($prefixed.Output)"
        }
        $prefixedTiered = New-GateRepo '{"version":1,"high":["scripts/**"],"low":[]}' @('scripts/gate.py') $prefixedYaml
        if ($prefixedTiered.Code -ne 0) {
            throw "a tiered gate script spelled $spelling must pass:`n$($prefixedTiered.Output)"
        }
    }

    # J8 (adversarial review): `working-directory: sub` plus
    # `run: python3 ../scripts/gate.py` runs the REPO's scripts/gate.py -- the qualified
    # candidate reduces lexically to it -- while the bare candidate resolves OUTSIDE the
    # checkout, to the sibling scripts/ the wrapper holds. The bare candidate's
    # outside-repository exit is suspended only when a working-directory-qualified
    # candidate exists; without one the exit still fires. Hand-rolled like the symlink
    # fixture below: the wrapper holds repo/ AND a sibling scripts/gate.py, and neither
    # comes from New-GateRepo. The sibling sits beside the repo, NEVER at
    # $root/scripts -- the $escaping fixture above depends on that not existing.
    $j8Wrapper = Join-Path $root ('wrapper-' + [guid]::NewGuid().ToString('N'))
    $j8Repo = Join-Path $j8Wrapper 'repo'
    New-Item -ItemType Directory -Path (Join-Path $j8Repo '.claude') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $j8Repo '.github' 'workflows') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $j8Repo 'scripts') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $j8Wrapper 'scripts') -Force | Out-Null
    '# probe' | Set-Content -LiteralPath (Join-Path $j8Repo 'scripts' 'gate.py') -Encoding utf8
    '# outside' | Set-Content -LiteralPath (Join-Path $j8Wrapper 'scripts' 'gate.py') -Encoding utf8
    '{"version":1,"high":["scripts/**"],"low":[]}' |
        Set-Content -LiteralPath (Join-Path $j8Repo '.claude' 'review-policy.json') -Encoding utf8

    # With the working directory: the repo's own (tiered) script is what runs -> PASS.
    @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - working-directory: sub
        run: python3 ../scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@ | Set-Content -LiteralPath (Join-Path $j8Repo '.github' 'workflows' 'ci.yml') -Encoding utf8
    $j8Anchored = Invoke-GateFile -Repo $j8Repo
    if ($j8Anchored.Code -ne 0) {
        throw "a working-directory-anchored ../ spelling of a tiered repo script must pass:`n$($j8Anchored.Output)"
    }

    # Without it: the bare ../ spelling is the only evidence, and it resolves to the
    # sibling OUTSIDE the checkout -> the outside-repository exit still fires.
    @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: python3 ../scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@ | Set-Content -LiteralPath (Join-Path $j8Repo '.github' 'workflows' 'ci.yml') -Encoding utf8
    $j8Bare = Invoke-GateFile -Repo $j8Repo
    if ($j8Bare.Code -eq 0 -or $j8Bare.Output -notmatch 'outside the repository') {
        throw "a bare ../ gate script resolving outside the checkout must still fail closed:`n$($j8Bare.Output)"
    }

    # H1 (adversarial review): a JavaScript gate script matched nothing in
    # GATE_SCRIPT, so it stayed editable in a NORMAL-tier pull request. `.mjs`/`.js` are
    # gate-script extensions now; `.jsx` stays OUT -- the trailing `\b` never matches
    # `js` followed by a word character.
    foreach ($case in @(@('scripts/gate.mjs', $true), @('scripts/gate.js', $true), @('scripts/gate.jsx', $false))) {
        $jsYaml = @"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: node $($case[0])
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        $jsUntiered = New-GateRepo '{"version":1,"high":[],"low":[]}' @($case[0]) $jsYaml
        if ($case[1]) {
            if ($jsUntiered.Code -eq 0 -or $jsUntiered.Output -notmatch [regex]::Escape($case[0])) {
                throw "a $($case[0]) gate script must be detected and required HIGH:`n$($jsUntiered.Output)"
            }
            $jsTiered = New-GateRepo '{"version":1,"high":["scripts/**"],"low":[]}' @($case[0]) $jsYaml
            if ($jsTiered.Code -ne 0) {
                throw "a tiered $($case[0]) gate script must pass:`n$($jsTiered.Output)"
            }
        }
        elseif ($jsUntiered.Code -ne 0) {
            throw "a .jsx file is not a gate script and must not be asserted about:`n$($jsUntiered.Output)"
        }
    }

    # A `..` AFTER A SYMLINK does not reduce the way the runner resolves it: the OS
    # follows `link` first and then climbs from the TARGET's parent, so
    # `scripts/link/../gate.ps1` executes a file the lexical reduction never names.
    # Vouching for the lexical answer alone would require HIGH on a path the gate does
    # not run while the one it does run stays untiered -- fail-open. Both spellings must
    # be required. (CodeRabbit, on the review of this change.)
    #
    # Creating a directory symlink needs either Developer Mode or elevation on Windows,
    # so the case SKIPS with a stated reason where it cannot be built rather than passing
    # vacuously -- a silent pass here is indistinguishable from coverage.
    $symlinkRepo = Join-Path $root ('repo-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $symlinkRepo '.claude') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $symlinkRepo '.github' 'workflows') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $symlinkRepo 'scripts') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $symlinkRepo 'elsewhere') -Force | Out-Null
    # ONLY the file the symlink actually reaches. The first version of this fixture also
    # created the LEXICAL target at scripts/gate.ps1, and that is what hid a fail-open:
    # with both present the component walk always succeeded, so it never took the
    # empty-candidate path and the filesystem resolution below was never the thing under
    # test. With the lexical target absent the walk finds nothing, which is exactly the
    # case that used to abandon the path before resolving it. (CodeRabbit.)
    '# real target' | Set-Content -LiteralPath (Join-Path $symlinkRepo 'gate.ps1') -Encoding utf8
    # SymbolicLink first; a JUNCTION where that is refused. A plain symlink needs
    # Developer Mode or elevation on Windows, while a junction needs neither and is a
    # reparse point that `Path.resolve()` follows identically -- so the fallback
    # exercises the same code path rather than skipping it. Without it this case was
    # SKIPPED on the authoring host and ran only on the runner, which is the inert-fixture
    # shape this file keeps warning about.
    $linkMade = $true
    foreach ($kind in @('SymbolicLink', 'Junction')) {
        try {
            New-Item -ItemType $kind -Path (Join-Path $symlinkRepo 'scripts' 'link') -Target (Join-Path $symlinkRepo 'elsewhere') -ErrorAction Stop | Out-Null
            $linkMade = $true
            break
        }
        catch { $linkMade = $false }
    }

    if (-not $linkMade) {
        Write-Host 'SKIP: cannot create a directory symlink or junction on this host; the symlink-plus-dotdot case was NOT checked'
    }
    else {
        # Only `scripts/gate.ps1` is tiered. The file the runner actually reaches through
        # the link is the repository-root `gate.ps1`, which is NOT tiered -- so a checker
        # that trusted the lexical reduction alone would report this repository clean.
        '{"version":1,"high":["scripts/gate.ps1"],"low":[]}' |
            Set-Content -LiteralPath (Join-Path $symlinkRepo '.claude' 'review-policy.json') -Encoding utf8
        @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - shell: pwsh
        run: scripts/link/../gate.ps1
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@ | Set-Content -LiteralPath (Join-Path $symlinkRepo '.github' 'workflows' 'ci.yml') -Encoding utf8
        $symlinkOutput = Join-Path $symlinkRepo 'output.txt'
        & $python.Source -S $script (Join-Path $symlinkRepo '.github' 'workflows' 'ci.yml') *> $symlinkOutput
        $symlinkCode = $LASTEXITCODE
        $symlinkText = Get-Content -LiteralPath $symlinkOutput -Raw

        # WHAT THE RUNNER EXECUTES DIFFERS BY PLATFORM, and that is the whole point of
        # this case: the checker must agree with its own runner, not with a rule someone
        # wrote down. POSIX follows `link` and then climbs from the TARGET's parent, so an
        # untiered file runs. Windows normalises `..` lexically ITSELF, so the tiered file
        # runs and there is no divergence to catch. Asking the same interpreter is the
        # only way to state the expectation without hardcoding one platform's answer --
        # and hardcoding POSIX here is exactly what made the first version of this fixture
        # fail on the authoring host for the wrong reason.
        $probe = @'
import sys
from pathlib import Path
root = Path(sys.argv[1])
real = (root / "scripts/link/../gate.ps1").resolve()
print(real.relative_to(root.resolve()).as_posix())
'@
        $probeFile = Join-Path $symlinkRepo 'probe.py'
        $probe | Set-Content -LiteralPath $probeFile -Encoding utf8
        $executed = (& $python.Source -S $probeFile $symlinkRepo).Trim()

        if ($executed -eq 'scripts/gate.ps1') {
            # This platform normalises `..` lexically, so the path the runner reaches is
            # scripts/gate.ps1 -- which this fixture deliberately does NOT create. A
            # candidate that resolves to no file is not asserted about, so the gate passes.
            if ($symlinkCode -ne 0) {
                throw "on this platform '..' normalises lexically to a file that does not exist, so nothing is asserted and the gate must pass:`n$symlinkText"
            }
        }
        else {
            # An untiered file runs. Vouching for the lexical reduction alone would be
            # fail-open, so the checker must refuse AND name what actually runs.
            if ($symlinkCode -eq 0) {
                throw "a '..' through a symlink reaches '$executed', which no policy tiers -- the gate must refuse it:`n$symlinkText"
            }
            if ($symlinkText -notmatch ([regex]::Escape($executed))) {
                throw "the refusal must name the file the symlink actually reaches ('$executed'):`n$symlinkText"
            }
        }

        # A LEXICAL OVER-CLIMB is not proof the path leaves the checkout.
        # `scripts/link/../../../gate.ps1` removes every component on paper, but when
        # `link` targets a sufficiently deep in-checkout directory the OS lands back
        # INSIDE the repository -- so refusing on the lexical reading alone would omit a
        # gate script that really runs. Containment is decided by the filesystem answer,
        # not the arithmetic. (CodeRabbit, on the review of this change.)
        New-Item -ItemType Directory -Path (Join-Path $symlinkRepo 'elsewhere' 'a' 'b') -Force | Out-Null
        $deepLink = Join-Path $symlinkRepo 'scripts' 'deep'
        $deepMade = $true
        foreach ($kind in @('SymbolicLink', 'Junction')) {
            try {
                New-Item -ItemType $kind -Path $deepLink -Target (Join-Path $symlinkRepo 'elsewhere' 'a' 'b') -ErrorAction Stop | Out-Null
                $deepMade = $true
                break
            }
            catch { $deepMade = $false }
        }

        if (-not $deepMade) {
            Write-Host 'SKIP: cannot create the deep link on this host; the lexical-over-climb case was NOT checked'
        }
        else {
            $overProbe = @'
import sys
from pathlib import Path
root = Path(sys.argv[1])
real = (root / "scripts/deep/../../../gate.ps1").resolve()
try:
    print(real.relative_to(root.resolve()).as_posix())
except ValueError:
    print("<outside>")
'@
            $overProbeFile = Join-Path $symlinkRepo 'overprobe.py'
            $overProbe | Set-Content -LiteralPath $overProbeFile -Encoding utf8
            $overExecuted = (& $python.Source -S $overProbeFile $symlinkRepo).Trim()

            @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - shell: pwsh
        run: scripts/deep/../../../gate.ps1
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@ | Set-Content -LiteralPath (Join-Path $symlinkRepo '.github' 'workflows' 'ci.yml') -Encoding utf8
            $overOutput = Join-Path $symlinkRepo 'over-output.txt'
            & $python.Source -S $script (Join-Path $symlinkRepo '.github' 'workflows' 'ci.yml') *> $overOutput
            $overCode = $LASTEXITCODE
            $overText = Get-Content -LiteralPath $overOutput -Raw

            if ($overExecuted -eq '<outside>') {
                # The path really does leave the checkout here; nothing in-repo runs, so
                # nothing is asserted about it.
                if ($overCode -ne 0) {
                    throw "an over-climb that genuinely leaves the checkout must not be asserted about:`n$overText"
                }
            }
            else {
                # It lands back inside. The file that runs is untiered, so the gate must
                # refuse and name it -- returning early on the lexical over-climb would
                # have passed here.
                if ($overCode -eq 0) {
                    throw "an over-climb resolving back into the checkout reaches '$overExecuted', which no policy tiers -- the gate must refuse it:`n$overText"
                }
                if ($overText -notmatch ([regex]::Escape($overExecuted))) {
                    throw "the refusal must name the over-climbed file actually reached ('$overExecuted'):`n$overText"
                }
            }
        }
    }

    # A gate script reached through a directory symlink also needs its physical target
    # tiered. The lexical alias is HIGH here; only the real path is intentionally left
    # uncovered, so a checker resolving links cannot pass on the alias alone.
    $realDirectory = Join-Path $symlinkRepo 'scripts' 'real'
    New-Item -ItemType Directory -Path $realDirectory -Force | Out-Null
    '# target' | Set-Content -LiteralPath (Join-Path $realDirectory 'probe.py') -Encoding utf8
    $directoryLinkMade = $false
    foreach ($kind in @('SymbolicLink', 'Junction')) {
        try {
            New-Item -ItemType $kind -Path (Join-Path $symlinkRepo 'scripts' 'alias') -Target $realDirectory -ErrorAction Stop | Out-Null
            $directoryLinkMade = $true
            break
        }
        catch { $directoryLinkMade = $false }
    }
    if (-not $directoryLinkMade) {
        Write-Host 'SKIP: cannot create a directory symlink or junction on this host; the direct symlink target case was NOT checked'
    }
    else {
        '{"version":1,"high":["scripts/alias/**"],"low":[]}' | Set-Content -LiteralPath (Join-Path $symlinkRepo '.claude' 'review-policy.json') -Encoding utf8
        @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: python scripts/alias/probe.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@ | Set-Content -LiteralPath (Join-Path $symlinkRepo '.github' 'workflows' 'ci.yml') -Encoding utf8
        $targetText = Join-Path $symlinkRepo 'target-output.txt'
        & $python.Source -S $script (Join-Path $symlinkRepo '.github' 'workflows' 'ci.yml') *> $targetText
        $targetCode = $LASTEXITCODE
        $targetOutput = Get-Content -LiteralPath $targetText -Raw
        if ($targetCode -eq 0 -or $targetOutput -notmatch 'scripts/real/probe\.py') {
            throw "a gate script symlink's physical target must be tiered independently of the HIGH alias:`n$targetOutput"
        }
    }

    # ── The OTHER two BOM read paths, and BOM in DIRECTORY mode ─────────────────────
    # Three reads changed to utf-8-sig, and only the workflow one had a fixture. The
    # untested two are the review policy (where json.loads RAISES on a BOM and the
    # surrounding except swallows it as "no policy", silently disabling the HIGH-tier
    # assertion) and the delegated local-action manifest. Directory mode is the third
    # gap and the worst-directioned of them: there a BOM'd workflow was written off as
    # "not a workflow, skipped" and every job in it escaped coverage, which is fail-open
    # where file mode was merely red. (Gitar and CodeRabbit, on the review of this change.)
    function New-BomGateRepo([string] $policyJson, [string[]] $scriptPaths, [string] $yaml, [switch] $BomPolicy, [switch] $BomWorkflow, [string] $Target) {
        $repo = Join-Path $root ('repo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $repo '.claude') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $repo '.github' 'workflows') -Force | Out-Null
        $policyJson | Set-Content -LiteralPath (Join-Path $repo '.claude' 'review-policy.json') -Encoding ($BomPolicy ? 'utf8BOM' : 'utf8')
        foreach ($relative in $scriptPaths) {
            $full = $repo
            foreach ($segment in ($relative -split '/')) { $full = Join-Path $full $segment }
            New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force | Out-Null
            '# probe' | Set-Content -LiteralPath $full -Encoding utf8
        }
        $yaml | Set-Content -LiteralPath (Join-Path $repo '.github' 'workflows' 'ci.yml') -Encoding ($BomWorkflow ? 'utf8BOM' : 'utf8')
        $output = Join-Path $repo 'output.txt'
        $argument = if ($Target) { Join-Path $repo $Target } else { Join-Path $repo '.github' 'workflows' 'ci.yml' }
        & $python.Source -S $script $argument *> $output
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = Get-Content -LiteralPath $output -Raw }
    }

    # A BOM'd review policy must still be READ, so an untiered gate script is still
    # refused. Before utf-8-sig this exited 0: the policy looked absent, so nothing was
    # asserted -- the fail-open direction, and silent.
    $bomPolicy = New-BomGateRepo '{"version":1,"high":[],"low":[]}' @('scripts/assert-coverage-floor.ps1') $gatedYaml -BomPolicy
    if ($bomPolicy.Code -eq 0 -or $bomPolicy.Output -notmatch 'not tiered\s+HIGH') {
        throw "a BOM'd review policy must still refuse an untiered gate script:`n$($bomPolicy.Output)"
    }

    # DIRECTORY mode over a BOM'd workflow: the gate job must still be found. Before
    # utf-8-sig the file was skipped as "not a workflow" and its jobs escaped entirely.
    $bomDirectory = New-BomGateRepo '{"version":1,"high":[],"low":[]}' @() @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@ -BomWorkflow -Target '.github/workflows'
    if ($bomDirectory.Code -ne 0) {
        throw "directory mode must accept a BOM'd workflow:`n$($bomDirectory.Output)"
    }
    if ($bomDirectory.Output -match 'not a workflow') {
        throw "a BOM'd workflow must not be skipped as 'not a workflow' in directory mode:`n$($bomDirectory.Output)"
    }

    # ── A local action's runs.using is resolved INSIDE the runs: mapping ────────────
    # The whole-file search this pins against matched the first `using:`-shaped line
    # ANYWHERE in the action file, which is wrong in both directions: a block scalar
    # holding an indented `'using': javascript` line matched BEFORE the real runs:
    # mapping and reddened a valid COMPOSITE action (CodeRabbit composite-action review),
    # and a flow-style `runs: {using: node20, ...}` never matched the line-anchored
    # pattern at all, so the non-composite guard was silently skipped -- fail-open.
    #
    # A composite action needs REAL metadata, so the '# probe' placeholder New-GateRepo
    # writes cannot stand in for it; this variant writes the action content it is given.
    # The workflow is always the same: a gate-fed job that uses the local action.
    function New-GateActionRepo([string] $actionContent, [string] $workflowYaml, [string] $policy = '{"version":1,"high":["scripts/**","actions/**"],"low":[]}') {
        # [string] parameters coerce an omitted argument to "" rather than $null, so a
        # null test never fires and the default workflow never writes -- an empty ci.yml
        # then fails every caller with "no jobs found". IsNullOrEmpty covers both forms.
        $repo = Join-Path $root ('repo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $repo '.claude') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $repo '.github' 'workflows') -Force | Out-Null
        $policy |
            Set-Content -LiteralPath (Join-Path $repo '.claude' 'review-policy.json') -Encoding utf8
        New-Item -ItemType Directory -Path (Join-Path $repo 'actions' 'probe') -Force | Out-Null
        $actionContent | Set-Content -LiteralPath (Join-Path $repo 'actions' 'probe' 'action.yml') -Encoding utf8
        New-Item -ItemType Directory -Path (Join-Path $repo 'scripts') -Force | Out-Null
        '# probe' | Set-Content -LiteralPath (Join-Path $repo 'scripts' 'probe.py') -Encoding utf8
        $workflow = Join-Path $repo '.github' 'workflows' 'ci.yml'
        if ([string]::IsNullOrEmpty($workflowYaml)) {
            $workflowYaml = @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: ./actions/probe
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
        }
        $workflowYaml | Set-Content -LiteralPath $workflow -Encoding utf8
        $output = Join-Path $repo 'output.txt'
        & $python.Source -S $script $workflow *> $output
        [pscustomobject]@{
            Code = $LASTEXITCODE
            Output = Get-Content -LiteralPath $output -Raw
            Repo = $repo
        }
    }

    $localActionUntiered = New-GateActionRepo "name: Probe`nruns: {using: composite, steps: []}" $null '{"version":1,"high":["scripts/**"],"low":[]}'
    if ($localActionUntiered.Code -eq 0 -or $localActionUntiered.Output -notmatch 'actions/probe/action\.yml') {
        throw "a local action feeding the gate must itself be tiered HIGH:`n$($localActionUntiered.Output)"
    }

    # 1. The block-scalar false match. The description's payload holds an indented
    #    'using': javascript line BEFORE the real runs: mapping; the whole-file search
    #    matched it first and raised on a valid composite action -- a false RED on a
    #    healthy action. (CodeRabbit composite-action review.) The composite body invokes
    #    a HIGH-tiered script, so passing ALSO proves the body was followed rather than
    #    the action being silently skipped.
    $blockScalarUsing = New-GateActionRepo @'
name: Probe
description: |
  Explains the metadata shape, for example:
    'using': javascript
runs:
  using: composite
  steps:
    - shell: bash
      run: python scripts/probe.py
'@
    if ($blockScalarUsing.Code -ne 0 -or $blockScalarUsing.Output -notmatch 'scripts/probe\.py') {
        throw "a composite action whose earlier block scalar mentions 'using': must pass, its body followed:`n$($blockScalarUsing.Output)"
    }

    # 2. A flow-style runs: mapping. The line-anchored search could never see `using`
    #    inside `runs: {using: ...}`, so the composite spelling must be
    #    recognised -- not raise, and not silently skip the guard.
    $flowComposite = New-GateActionRepo @'
name: Probe
runs: {using: composite, steps: []}
'@
    if ($flowComposite.Code -ne 0) {
        throw "a flow-style runs: {using: composite, ...} must be recognised as composite:`n$($flowComposite.Output)"
    }

    # 2b. The same flow mapping written across SEVERAL LINES, which YAML allows. Reading
    #     only the `runs:` line saw `{` and nothing else, so a valid composite action
    #     raised -- the same false-RED class as fixture 1, one parser branch over.
    $multilineFlowComposite = New-GateActionRepo @'
name: Probe
runs: {
    using: composite,
    steps: [] }
'@
    if ($multilineFlowComposite.Code -ne 0) {
        throw "a multiline flow runs: mapping must be recognised as composite:`n$($multilineFlowComposite.Output)"
    }

    # 2c. A quoted VALUE carrying a false `using` must not be read as the mapping's own
    #     entry. Searching the joined text matched `{using: composite}` inside the string
    #     and vouched composite for a DOCKER action -- fail-open, the dangerous direction.
    #     Extraction counts a key only OUTSIDE quotes and at depth ONE.
    $quotedFalseUsing = New-GateActionRepo @'
name: Probe
runs: {note: "{using: composite}", using: docker, main: index.js}
'@
    if ($quotedFalseUsing.Code -eq 0 -or $quotedFalseUsing.Output -notmatch 'runs\.using docker') {
        throw "a quoted false using must not mask the real runs.using docker:`n$($quotedFalseUsing.Output)"
    }

    # 2d. ...and a `#` inside a QUOTED flow value is data, not a comment. Truncating
    #     there first broke the mapping mid-scan and reddened a valid composite action --
    #     the quoted-hash rule strip_inline_comment documents, one parser over. A comment
    #     AFTER the mapping is the ordinary case and must keep working.
    foreach ($hashRuns in @(
        'runs: {description: "a # b", using: composite}',
        'runs: {using: composite, steps: []} # tail'
    )) {
        $quotedHashFlow = New-GateActionRepo "name: Probe`n$hashRuns"
        if ($quotedHashFlow.Code -ne 0) {
            throw "a quoted # inside a flow mapping (or a real trailing comment) must not break runs.using resolution:`n$hashRuns`n---`n$($quotedHashFlow.Output)"
        }
    }

    # 2e. A QUOTED key is still a key: {'using': composite} must parse exactly as the
    #     bare spelling does -- key_pattern admits quoted keys in block style, and the
    #     flow parser must agree. Pinned because a quote-aware rewrite of the flow scan
    #    is precisely where a quoted key could drop out.
    $quotedKeyFlow = New-GateActionRepo @'
name: Probe
runs: {'using': composite, steps: []}
'@
    if ($quotedKeyFlow.Code -ne 0) {
        throw "a quoted 'using' key in a flow mapping must be recognised:`n$($quotedKeyFlow.Output)"
    }

    # 3. A runs: mapping with NO readable using: entry must RAISE -- fail closed rather
    #    than skip the guard and follow a body whose kind cannot be verified. The flow
    #    form (a typo'd key), the block form (no using: child at all), the multiline
    #    flow form -- reading more lines must not read PAST the mapping's closing brace --
    #    and a `using` inside a NESTED flow collection, which is not the mapping's own
    #    entry (depth one only).
    foreach ($badRuns in @(
        'runs: {usign: composite, steps: []}',
        "runs:`n  steps:`n    - shell: bash`n      run: echo hi",
        "runs: {`n    usign: composite,`n    steps: [] }",
        'runs: {steps: [{using: composite}]}'
    )) {
        $noUsing = New-GateActionRepo "name: Probe`n$badRuns"
        if ($noUsing.Code -eq 0 -or $noUsing.Output -notmatch 'no readable') {
            throw "a runs: mapping with no readable using: entry must fail closed:`n$badRuns`n---`n$($noUsing.Output)"
        }
    }

    # --- Tolerance folding and run-payload traversal (back-ported from the mirror's
    #     mirror checker review fixes; the two level-consistency findings are from
    #     the 2026-09-21 unit review) ---

    # 4. A STATICALLY FALSE continue-on-error tolerates nothing, at EITHER level, but
    #    the bare membership test read the surviving compound as tolerant -- a false RED
    #    on a legitimate feeder. Both levels now consult static_truth.
    $staticFalseJob = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    continue-on-error: ${{ false && inputs.allow_failure }}
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($staticFalseJob.Code -ne 0) {
        throw "a statically false job-level continue-on-error must not read as tolerant:`n$($staticFalseJob.Output)"
    }

    # 5. The same expression at STEP level, on the gate's own aggregation step: the step
    #    tolerates nothing, so it CAN still fail the job and the gate stands.
    $staticFalseStep = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        continue-on-error: ${{ false && inputs.allow_failure }}
        run: exit 1
'@
    if ($staticFalseStep.Code -ne 0) {
        throw "a statically false step-level continue-on-error must not read as cannot-fail:`n$($staticFalseStep.Output)"
    }

    # ... and both levels still refuse a genuinely tolerant or unfoldable spelling.
    foreach ($case in @('true', '${{ inputs.allow_failure }}')) {
        $jobTolerant = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
    continue-on-error: $case
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        if ($jobTolerant.Code -eq 0 -or $jobTolerant.Output -notmatch 'continue-on-error') {
            throw "a tolerant or unfoldable job-level continue-on-error must be refused ($case):`n$($jobTolerant.Output)"
        }
        $stepTolerant = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        continue-on-error: $case
        run: exit 1
"@
        if ($stepTolerant.Code -eq 0 -or $stepTolerant.Output -notmatch 'continue-on-error') {
            throw "a tolerant or unfoldable step-level continue-on-error must be refused ($case):`n$($stepTolerant.Output)"
        }
    }

    # 6. A block-scalar job-level spelling (`continue-on-error: >` then `false`) folds
    #    to the literal false and tolerates nothing; the key-line-only read saw the
    #    bare `>` header and counted the job tolerant -- a false RED.
    $blockScalarTolerance = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    continue-on-error: >
      false
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($blockScalarTolerance.Code -ne 0) {
        throw "a block-scalar continue-on-error folding to false must not read as tolerant:`n$($blockScalarTolerance.Output)"
    }

    # 7. A `uses:` line inside a run: payload is SHELL TEXT, not a delegation. The
    #    LOCAL_USES scan ran over physical lines, so the heredoc below matched -- and
    #    with the target on disk and non-composite, the traversal raised its ValueError:
    #    a false RED on a workflow that never delegates. Payload lines are now excluded
    #    from both LOCAL_USES scans (mirror mirror checker review).
    $nonCompositeAction = @'
name: Probe
runs:
  using: node20
  main: index.js
'@
    $payloadUsesYaml = @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - shell: pwsh
        run: |
          cat > actions/probe/action.yml <<'EOF'
          name: probe
          runs:
            using: composite
          EOF
          uses: ./actions/probe
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    $payloadUses = New-GateActionRepo $nonCompositeAction $payloadUsesYaml '{"version":1,"high":["scripts/**"],"low":[]}'
    if ($payloadUses.Code -ne 0) {
        throw "a uses: line inside a run: payload must not be followed as a delegation:`n$($payloadUses.Output)"
    }

    # ... while a GENUINE step-level delegation to the same non-composite action is
    #    still refused -- the exclusion covers run payloads, not the steps list.
    $genuineUses = New-GateActionRepo $nonCompositeAction
    if ($genuineUses.Code -eq 0 -or $genuineUses.Output -notmatch 'gate coverage only follows composite') {
        throw "a genuine non-composite local action must still be refused:`n$($genuineUses.Output)"
    }

    # Composite run bodies keep their complete context. A preceding `cd` must still
    # fail closed, and action-level working-directory must locate nested gate scripts.
    $compositeDirectory = New-GateActionRepo @'
name: Probe
runs:
  using: composite
  steps:
    - shell: bash
      working-directory: sub
      run: python scripts/probe.py
'@ $null '{"version":1,"high":["actions/**"],"low":[]}'
    New-Item -ItemType Directory -Path (Join-Path $compositeDirectory.Repo 'sub/scripts') -Force | Out-Null
    '# probe' | Set-Content -LiteralPath (Join-Path $compositeDirectory.Repo 'sub/scripts/probe.py')
    $compositeDirectoryResult = Invoke-GateFile -Repo $compositeDirectory.Repo
    if ($compositeDirectoryResult.Code -eq 0 -or $compositeDirectoryResult.Output -notmatch 'sub/scripts/probe\.py') {
        throw "a composite action's working-directory must be applied when tiering its gate script:`n$($compositeDirectoryResult.Output)"
    }

    $compositeCd = New-GateActionRepo @'
name: Probe
runs:
  using: composite
  steps:
    - shell: bash
      run: |
        cd sub
        python scripts/probe.py
'@ $null '{"version":1,"high":["actions/**"],"low":[]}'
    $compositeCdResult = Invoke-GateFile -Repo $compositeCd.Repo
    if ($compositeCdResult.Code -eq 0 -or $compositeCdResult.Output -notmatch 'directory change') {
        throw "a directory change earlier in a composite run body must fail closed:`n$($compositeCdResult.Output)"
    }

    # --- canonical checker review ----------------------------------------------------

    # a composite action that runs its OWN script through the action path. The
    # script sits beside action.yml, not at the repository root, and runs from the PR
    # checkout, so it must be tiered HIGH like any other gate script.
    foreach ($spelling in '"${{ github.action_path }}/scripts/gate.sh"', '"$GITHUB_ACTION_PATH/scripts/gate.sh"') {
        $actionPath = New-GateActionRepo @"
name: Probe
runs:
  using: composite
  steps:
    - shell: bash
      run: $spelling
"@ $null '{"version":1,"high":["actions/probe/action.yml"],"low":[]}'
        New-Item -ItemType Directory -Path (Join-Path $actionPath.Repo 'actions/probe/scripts') -Force | Out-Null
        '# probe' | Set-Content -LiteralPath (Join-Path $actionPath.Repo 'actions/probe/scripts/gate.sh')
        $actionPathResult = Invoke-GateFile -Repo $actionPath.Repo
        if ($actionPathResult.Code -eq 0 -or $actionPathResult.Output -notmatch 'actions/probe/scripts/gate\.sh') {
            throw "a script run through the action path ($spelling) must be tiered HIGH:`n$($actionPathResult.Output)"
        }
    }

    # a flush `- working-directory:` as the step's FIRST key still sets the
    # directory the gate script runs from.
    $flushWorkdir = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}' @('sub/scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
    - working-directory: sub
      run: python3 scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($flushWorkdir.Code -eq 0 -or $flushWorkdir.Output -notmatch 'sub/scripts/gate\.py') {
        throw "a dash-form working-directory must locate the gate script it scopes:`n$($flushWorkdir.Output)"
    }

    # a SIBLING step's working-directory does not apply to this step, so it must
    # not add a candidate path (here: other/scripts/gate.py, which exists but never runs).
    $siblingWorkdir = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}' @('scripts/gate.py', 'other/scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: unrelated
        working-directory: other
        run: ls
      - run: python3 scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($siblingWorkdir.Code -ne 0) {
        throw "a sibling step's working-directory must not require an unrelated file HIGH:`n$($siblingWorkdir.Output)"
    }
    # ...while a JOB-level defaults.run.working-directory still applies to every step.
    $jobDefaults = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}' @('app/scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: app
    steps:
      - run: python3 scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($jobDefaults.Code -eq 0 -or $jobDefaults.Output -notmatch 'app/scripts/gate\.py') {
        throw "a job-level defaults.run.working-directory must still apply to its steps:`n$($jobDefaults.Output)"
    }

    $workspaceWorkdir = New-GateRepo '{"version":1,"high":["app dir/scripts/**"],"low":[]}' @('app dir/scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: "${{ github.workspace }}/app dir"
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($workspaceWorkdir.Code -ne 0) {
        throw "a quoted github.workspace working-directory with spaces must resolve to the full repo-relative path:`n$($workspaceWorkdir.Output)"
    }
    $blockWorkdir = New-GateRepo '{"version":1,"high":["sub/scripts/**"],"low":[]}' @('sub/scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: >-
          ${{ github.workspace }}/sub
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($blockWorkdir.Code -ne 0) {
        throw "a block-scalar working-directory must expand github.workspace and resolve the script:`n$($blockWorkdir.Output)"
    }
    $unknownWorkdir = New-GateRepo '{"version":1,"high":[],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: ${{ inputs.path }}
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($unknownWorkdir.Code -eq 0 -or $unknownWorkdir.Output -notmatch 'unsupported working-directory expression') {
        throw "an unknown working-directory expression must fail closed:`n$($unknownWorkdir.Output)"
    }
    $dynamicWorkdirWithoutGateScript = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: ${{ matrix.path }}
    steps:
      - run: echo build
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($dynamicWorkdirWithoutGateScript.Code -ne 0) {
        throw "an unresolved directory must not fail when no gate script path needs resolution:`n$($dynamicWorkdirWithoutGateScript.Output)"
    }
    $absoluteWorkdir = New-GateRepo '{"version":1,"high":[],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: /tmp/build
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($absoluteWorkdir.Code -eq 0 -or $absoluteWorkdir.Output -notmatch 'unsupported absolute working-directory') {
        throw "an absolute working-directory must be refused before it can escape the repository root:`n$($absoluteWorkdir.Output)"
    }

    # X4 (adversarial review): the workspace expression is honoured only at the
    # START of the value. A mid-string occurrence is left for the generic expression
    # refusal, and a rooted value whose `..` climbs above the workspace root gets its own
    # -- gate_script_paths joins directories to script candidates lexically, and above
    # the root nothing can be tiered HIGH.
    $climbingWorkdir = New-GateRepo '{"version":1,"high":["scripts/**"],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: ${{ github.workspace }}/../other
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($climbingWorkdir.Code -eq 0 -or $climbingWorkdir.Output -notmatch 'climbing above the workspace root') {
        throw "a workspace-rooted working-directory climbing above the root must fail closed:`n$($climbingWorkdir.Output)"
    }

    # An INTERIOR `..` never climbs past the root: sub/../other is just other/.
    $interiorWorkdir = New-GateRepo '{"version":1,"high":["other/scripts/**"],"low":[]}' @('other/scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: ${{ github.workspace }}/sub/../other
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($interiorWorkdir.Code -ne 0) {
        throw "an interior .. under the workspace root must stay allowed:`n$($interiorWorkdir.Output)"
    }

    # CodeRabbit Minor on control-plane review: the climb check ran
    # only for workspace-rooted values. A PLAIN relative `..` resolves against the
    # workspace and escapes the checkout the same way -- resolve_committed_paths
    # finds no file outside the checkout, and the bare-candidate suspension lets the
    # script that runs go unchecked. The depth walk now covers every relative value.
    $plainClimb = New-GateRepo '{"version":1,"high":["scripts/**"],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: ..
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($plainClimb.Code -eq 0 -or $plainClimb.Output -notmatch 'climbing above the workspace root') {
        throw "a plain relative working-directory climbing above the root must fail closed:`n$($plainClimb.Output)"
    }

    # ...and a plain INTERIOR `..` stays allowed, like the workspace-rooted spelling.
    $plainInterior = New-GateRepo '{"version":1,"high":["other/scripts/**"],"low":[]}' @('other/scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: sub/../other
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($plainInterior.Code -ne 0) {
        throw "a plain interior .. working-directory must stay allowed:`n$($plainInterior.Output)"
    }

    # The widened workflow-level slice feeds working directories too: a workflow-level
    # defaults.run.working-directory AFTER `jobs:` qualifies every no-key step.
    $trailingWorkdir = New-GateRepo '{"version":1,"high":["sub/scripts/**"],"low":[]}' @('sub/scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
defaults:
  run:
    working-directory: sub
'@
    if ($trailingWorkdir.Code -ne 0) {
        throw "a trailing workflow-level working-directory default must qualify gate scripts:`n$($trailingWorkdir.Output)"
    }

    $midStringWorkspace = New-GateRepo '{"version":1,"high":["scripts/**"],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: sub/${{ github.workspace }}
    steps:
      - run: python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($midStringWorkspace.Code -eq 0 -or $midStringWorkspace.Output -notmatch 'unsupported working-directory expression') {
        throw "a mid-string github.workspace must fall to the generic expression refusal:`n$($midStringWorkspace.Output)"
    }

    # J7 (adversarial review): a `working-directory:` line inside a run:
    # block-scalar payload is SHELL TEXT (here a heredoc writing a workflow), not a YAML
    # key. It was read as one, and the expression there produced the hard-exit
    # `!unsupported` sentinel -- a false RED on a correct workflow. Payload lines are now
    # skipped via run_payload_indexes, the same distinction the LOCAL_USES scans draw.
    $payloadWorkdir = New-GateRepo '{"version":1,"high":["scripts/**"],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: |
          cat > generated.yml <<'EOF'
          defaults:
            run:
              working-directory: ${{ inputs.dir }}
          EOF
          python3 scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($payloadWorkdir.Code -ne 0) {
        throw "a working-directory line inside a run: payload must not be read as a real key:`n$($payloadWorkdir.Output)"
    }

    # the directory-change test is not quote-aware, so a `; cd` inside a quoted message
    # is at command position and is refused beside a gate script. That over-approximation is accepted.
    $quotedCd = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: |
          echo "step1; cd scripts is deprecated"
          python3 scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($quotedCd.Code -eq 0 -or $quotedCd.Output -notmatch 'directory change') {
        throw "a ; cd in message text beside a gate script must be refused:`n$($quotedCd.Output)"
    }
    # ...but a quoted command string that changes directory AND runs the gate script is.
    $quotedCdScript = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: bash -c "cd sub; python3 scripts/gate.py"
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($quotedCdScript.Code -eq 0 -or $quotedCdScript.Output -notmatch 'directory change') {
        throw "a quoted command string that changes directory before a gate script must fail closed:`n$($quotedCdScript.Output)"
    }
    # The quoted command may span lines of a block-scalar body: the `cd` and the script it
    # precedes are in ONE quoted string even though they are on different lines.
    $quotedCdMultiline = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: |
          bash -c "cd sub;
            python3 scripts/gate.py"
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($quotedCdMultiline.Code -eq 0 -or $quotedCdMultiline.Output -notmatch 'directory change') {
        throw "a quoted command string spanning lines must still fail closed on its cd:`n$($quotedCdMultiline.Output)"
    }
    # Adjacent quoted spans are ONE shell argument, and a command substitution runs even
    # inside a printed string: both still change directory before the gate script.
    foreach ($spelling in '(cd sub && python3 scripts/gate.py)',
                          '{ cd sub; python3 scripts/gate.py; }',
                          'if cd sub; then python3 scripts/gate.py; fi',
                          '! cd sub || python3 scripts/gate.py',
                          'bash -c "cd sub; "''python3 scripts/gate.py''',
                          'echo "$(cd sub; python3 scripts/gate.py)"',
                          'echo $(bash -c "cd sub; python3 scripts/gate.py")',
                          'if ! cd sub; then python3 scripts/x.py; fi',
                          '$(cd sub && npm run gate)',
                          'cd$SUB; python3 scripts/gate.py',
                          'echo `cd sub; python3 scripts/gate.py`',
                          'cd>cd.log; python3 scripts/gate.py',
                          'cd$X; python3 scripts/gate.py',
                          'cd${SUB}; python3 scripts/gate.py',
                          'cd$(printf " sub"); python3 scripts/gate.py',
                          'command cd sub; python3 scripts/gate.py',
                          'builtin cd sub; python3 scripts/gate.py',
                          'X=1 cd sub; python3 scripts/gate.py',
                          'X="1 2" cd sub; python3 scripts/gate.py',
                          # J6: a quoted assignment BEFORE a bare one. mask_quoted
                          # blanks the value to spaces, and the masked line must still
                          # parse the prefix chain (`A=      B=1 cd sub`).
                          'A="x y" B=1 cd sub; python3 scripts/gate.py',
                          'B=1 A="x y" cd sub; python3 scripts/gate.py',
                          'Push-Location sub; python3 scripts/gate.py') {
        $quotedSpelling = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}' @('scripts/gate.py', 'sub/scripts/gate.py') @"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: |
          $spelling
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        if ($quotedSpelling.Code -eq 0 -or $quotedSpelling.Output -notmatch 'directory change') {
            throw "a directory change in ($spelling) must fail closed:`n$($quotedSpelling.Output)"
        }
    }
    # A cd that is not at command position (line start, after ; & | ( { or a backtick, after a
    # shell keyword there, or opening a -c string) is message text, beside a gate script or not.
    # Not quote-aware: a closing backtick before ` cd` counts, so those spellings are refused.
    foreach ($message in 'echo "cd scripts is deprecated" && python3 scripts/gate.py',
                         'echo "cd scripts/gate.py is required for setup"',
                         'echo "$(date)"; echo "cd scripts/gate.py is deprecated"',
                         'echo then cd sub; python3 scripts/gate.py',
                         'echo hi! cd sub; python3 scripts/gate.py',
                         'echo ${cd:-x}; python3 scripts/gate.py',
                         'echo ${cd}; python3 scripts/gate.py',
                         'echo {cd,ls}; python3 scripts/gate.py',
                         'echo abcd sub; python3 scripts/gate.py',
                         'bash -c "echo then cd sub; python3 scripts/gate.py"',
                         'printf "cd scripts is deprecated, use scripts/gate.py instead\n"',
                         'Write-Host "next: cd into web"',
                         # Limit: a quoted command string that only a pipe runs is not read as one.
                         'echo "cd sub; python3 scripts/gate.py" | bash',
                         "echo `"cd sub;`n          python3 scripts/gate.py`" | bash") {
        $messageCd = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}' @('scripts/gate.py') @"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: |
          $message
          python3 scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        if ($messageCd.Code -ne 0) {
            throw "a cd outside command position must not read as a directory change ($message):`n$($messageCd.Output)"
        }
    }

    # J3 (adversarial review): pwsh does NOT treat `\"` as an escape, so
    # `Write-Host "cache: scratch\"` is a CLOSED string and the `Set-Location` after it is a
    # real directory change. Bash masking never closes that string and hid the change;
    # the body is now read under both quoting disciplines and either verdict counts.
    $pwshQuotedCd = New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}' @('scripts/gate.py') @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - shell: pwsh
        run: |
          Write-Host "cache: scratch\" ; Set-Location sub
          python scripts/gate.py
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($pwshQuotedCd.Code -eq 0 -or $pwshQuotedCd.Output -notmatch 'directory change') {
        throw "a pwsh backslash-quote-terminated string must not hide the directory change after it:`n$($pwshQuotedCd.Output)"
    }

    # a `BASH_ENV:` line inside a run body is shell text, not an env key...
    $bashEnvPayload = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: |
          cat <<'EOF' > notes.yml
          BASH_ENV: documented-here-only
          EOF
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvPayload.Code -ne 0) {
        throw "a BASH_ENV: line inside a run body must not trip the env-key guard:`n$($bashEnvPayload.Output)"
    }
    # ...while a real env key on the gate job still fails.
    $bashEnvKey = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo build
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    env:
      BASH_ENV: /tmp/override
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvKey.Code -eq 0 -or $bashEnvKey.Output -notmatch 'BASH_ENV') {
        throw "a real BASH_ENV env key must still fail:`n$($bashEnvKey.Output)"
    }
    # A feeder job's env does not reach the gate job's shell, so it must not turn the gate red.
    $bashEnvFeeder = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    env:
      BASH_ENV: /tmp/override
    steps:
      - run: echo build
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvFeeder.Code -ne 0) {
        throw "a feeder-only BASH_ENV must not fail the gate:`n$($bashEnvFeeder.Output)"
    }
    # A QUOTED env key is the same key -- every other key this checker reads admits quotes.
    # It sits on the gate job: a feeder job's env does not reach the gate's shell (R-D M7).
    foreach ($key in '"BASH_ENV"', "'BASH_ENV'") {
        $quotedBashEnv = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo build
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    env:
      ${key}: /tmp/override
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        if ($quotedBashEnv.Code -eq 0 -or $quotedBashEnv.Output -notmatch 'BASH_ENV') {
            throw "a quoted BASH_ENV env key ($key) must fail like the bare one:`n$($quotedBashEnv.Output)"
        }
    }

    $bashEnvFlow = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    env: { BASH_ENV: /tmp/override }
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvFlow.Code -eq 0 -or $bashEnvFlow.Output -notmatch 'BASH_ENV') {
        throw "an inline flow-mapping BASH_ENV must fail like its block-mapping form:`n$($bashEnvFlow.Output)"
    }

    # X2 (adversarial review): `- env:` as a step's FIRST key -- the dash form --
    # never matched the env scan, so this inline mapping was not read at all.
    $bashEnvDash = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - env: { BASH_ENV: /tmp/override }
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvDash.Code -eq 0 -or $bashEnvDash.Output -notmatch 'BASH_ENV') {
        throw "a dash-form `- env: {BASH_ENV: ...}` must fail like the plain key:`n$($bashEnvDash.Output)"
    }

    # ...and the dash form in BLOCK mapping shape is the same env block.
    $bashEnvDashBlock = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - env:
          BASH_ENV: /tmp/override
        if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvDashBlock.Code -eq 0 -or $bashEnvDashBlock.Output -notmatch 'BASH_ENV') {
        throw "a dash-form block `- env:` with a BASH_ENV child must fail:`n$($bashEnvDashBlock.Output)"
    }

    # F7b (adversarial review 20260929T030431Z): the env-key guard matches a BASH_ENV:
    # line only INSIDE an env: block. A `with:` input of the same name is an action
    # input -- the file-wide match this replaced reddened a workflow that sets no
    # environment variable at all.
    $bashEnvWithInput = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/setup-node@v4
        with:
          BASH_ENV: /tmp/documented-input-only
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvWithInput.Code -ne 0) {
        throw "a ``with:`` input named BASH_ENV is not an env key and must not trip the guard:`n$($bashEnvWithInput.Output)"
    }

    # ...and a BASH_ENV:-shaped line inside a block-scalar env VALUE is string content,
    # not a key.
    $bashEnvScalarValue = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    env:
      SCRIPT: |
        BASH_ENV: not-a-key
    steps:
      - run: echo build
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvScalarValue.Code -ne 0) {
        throw "a BASH_ENV:-shaped line inside a block-scalar env value must not trip the guard:`n$($bashEnvScalarValue.Output)"
    }

    # X3: the flow mapping is read off the RAW line and PARSED, so a quoted `#`
    # is data. The comment strip this replaced cut the value below at the `#`, left an
    # unterminated fragment, and exited over valid YAML carrying no BASH_ENV at all -- a
    # false RED. (A refusal carrying 'cannot parse' also mentions BASH_ENV, so only a
    # PASS distinguishes the fix.)
    $noBashEnvQuotedHash = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    env: { NOTE: "x # y" }
    steps:
      - run: echo build
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($noBashEnvQuotedHash.Code -ne 0) {
        throw "a quoted # in an unrelated flow env value must parse cleanly:`n$($noBashEnvQuotedHash.Output)"
    }

    # A flow mapping may SPAN LINES; the parser is handed the rest of the file, exactly as
    # resolve_runs_using already does for `runs:`.
    $bashEnvMultilineFlow = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo build
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    env: { PATH: /tmp/bin,
           BASH_ENV: /tmp/override }
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvMultilineFlow.Code -eq 0 -or $bashEnvMultilineFlow.Output -notmatch 'BASH_ENV') {
        throw "a flow env mapping spanning lines must still be read:`n$($bashEnvMultilineFlow.Output)"
    }
    # J2 (adversarial review): the run-body scan is scoped to the GATE JOB and
    # refuses the bare token. GITHUB_ENV is per-JOB, so a feeder job's BASH_ENV write
    # never reaches the gate job's shell -- refusing it reddened harmless text, and the
    # old assignment-plus-redirection-plus-$GITHUB_ENV conjunction missed real spellings
    # (the two below). Both fixtures used to write from `build` and pin the file-wide
    # scan; they now write from the gate job itself.
    $bashEnvWrite = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - run: echo "BASH_ENV=/tmp/override" >> "$GITHUB_ENV"
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvWrite.Code -eq 0 -or $bashEnvWrite.Output -notmatch 'BASH_ENV') {
        throw "writing BASH_ENV into GITHUB_ENV from the gate job must fail:`n$($bashEnvWrite.Output)"
    }

    # No `BASH_ENV=` anywhere in the workflow: the heredoc syntax is written THROUGH the
    # env file and GitHub applies it there. The conjunction missed this spelling.
    $bashEnvHeredocThroughEnv = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - run: echo "BASH_ENV<<EOF" >> "$GITHUB_ENV"
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvHeredocThroughEnv.Code -eq 0 -or $bashEnvHeredocThroughEnv.Output -notmatch 'BASH_ENV') {
        throw "a BASH_ENV heredoc opened through GITHUB_ENV must fail:`n$($bashEnvHeredocThroughEnv.Output)"
    }

    # pwsh: neither a shell redirection nor a `$GITHUB_ENV` spelling -- `$env:GITHUB_ENV`
    # matched neither conjunct.
    $bashEnvPwsh = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: windows-latest
    steps:
      - shell: pwsh
        run: '"BASH_ENV=/tmp/override" | Out-File -FilePath $env:GITHUB_ENV -Append'
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: pwsh
        run: throw "upstream failed"
'@
    if ($bashEnvPwsh.Code -eq 0 -or $bashEnvPwsh.Output -notmatch 'BASH_ENV') {
        throw "a BASH_ENV write via pwsh Out-File must fail:`n$($bashEnvPwsh.Output)"
    }

    $bashEnvHeredoc = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - run: |
          cat >> "$GITHUB_ENV" <<'EOF'
          BASH_ENV=/tmp/override
          EOF
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvHeredoc.Code -eq 0 -or $bashEnvHeredoc.Output -notmatch 'BASH_ENV') {
        throw "a BASH_ENV heredoc written into GITHUB_ENV must fail closed:`n$($bashEnvHeredoc.Output)"
    }

    # ...while the SAME write from a FEEDER job is out of scope: GITHUB_ENV is per-job,
    # so the override never reaches the gate job's shell. Refusing it was a false RED on
    # a harmless spelling. (J2, adversarial review.)
    $bashEnvFeeder = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo "BASH_ENV=/tmp/override" >> "$GITHUB_ENV"
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($bashEnvFeeder.Code -ne 0) {
        throw "a BASH_ENV write in a FEEDER job is out of scope (GITHUB_ENV is per-job):`n$($bashEnvFeeder.Output)"
    }

    # in DIRECTORY mode, a file-exempt workflow with no gate job is not subject to
    # the gate's BASH_ENV rule -- its jobs never feed the gate.
    $dirMode = Join-Path $root ('dir-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dirMode | Out-Null
    @'
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo build
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@ | Set-Content -LiteralPath (Join-Path $dirMode 'ci.yml') -Encoding utf8
    @'
jobs:
  release:
    runs-on: ubuntu-latest
    env:
      BASH_ENV: /tmp/release-env
    steps:
      - run: echo release
'@ | Set-Content -LiteralPath (Join-Path $dirMode 'release.yml') -Encoding utf8
    $env:GATE_FILE_EXEMPT = ((Join-Path $dirMode 'release.yml') -replace '\\', '/')
    try {
        $dirOut = & $python.Source -S $script ($dirMode -replace '\\', '/') 2>&1 | Out-String
        $dirCode = $LASTEXITCODE
    }
    finally { $env:GATE_FILE_EXEMPT = '' }
    if ($dirCode -ne 0) {
        throw "directory mode must not fail a file-exempt, non-gated workflow on BASH_ENV:`n$dirOut"
    }

    # an intermediate dependency that runs `if: always()` stops the skip from
    # propagating, so the feeder behind it is not "reachable" from the exempt job.
    $env:GATE_EXEMPT = 'optional'
    try {
        $alwaysMid = Invoke-Gate @'
jobs:
  optional:
    runs-on: ubuntu-latest
  mid:
    if: always()
    needs: [optional]
    runs-on: ubuntu-latest
  quality:
    needs: [mid]
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [mid, quality]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    }
    finally { $env:GATE_EXEMPT = '' }
    if ($alwaysMid.Code -ne 0) {
        throw "an always() intermediate must stop feeder-chain traversal:`n$($alwaysMid.Output)"
    }

    $reusable = New-GateActionRepo '# unused' $null '{"version":1,"high":[".github/workflows/**"],"low":[]}'
    $reusableWorkflowPath = Join-Path $reusable.Repo '.github/workflows/reusable.yml'
    @'
name: Reusable
on: workflow_call
defaults:
  run:
    working-directory: ${{ github.workspace }}/app
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: ./actions/probe
      - run: python scripts/workflow-default.py
  job-default:
    runs-on: ubuntu-latest
    defaults:
      run:
        working-directory: nested
    steps:
      - run: python scripts/job-default.py
'@ | Set-Content -LiteralPath $reusableWorkflowPath -Encoding utf8
    New-Item -ItemType Directory -Path (Join-Path $reusable.Repo 'app/scripts'), (Join-Path $reusable.Repo 'nested/scripts') -Force | Out-Null
    '# probe' | Set-Content -LiteralPath (Join-Path $reusable.Repo 'app/scripts/workflow-default.py')
    '# probe' | Set-Content -LiteralPath (Join-Path $reusable.Repo 'nested/scripts/job-default.py')
    @'
jobs:
  build:
    uses: $/.github/workflows/reusable.yml
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@ | Set-Content -LiteralPath (Join-Path $reusable.Repo '.github/workflows/ci.yml') -Encoding utf8
    $reusableResult = Invoke-GateFile -Repo $reusable.Repo
    if ($reusableResult.Code -eq 0 -or $reusableResult.Output -notmatch 'actions/probe/action\.yml') {
        throw "a local action nested in a gate-fed reusable workflow must be tiered HIGH:`n$($reusableResult.Output)"
    }
    if ($reusableResult.Output -notmatch 'app/scripts/workflow-default\.py' -or $reusableResult.Output -notmatch 'nested/scripts/job-default\.py') {
        throw "workflow- and job-level working-directory defaults inside a called reusable workflow must locate its scripts:`n$($reusableResult.Output)"
    }

    # `always()` is unconditionally true, so `always() && <coverage>` gates exactly what the
    # coverage atom gates. Leaving it UNKNOWN kept it as a residual conjunct and reported a
    # correct gate as referencing no needs.<job>.result at all -- a false RED on the very
    # shape the gate's own job-level condition uses.
    foreach ($shape in @(
        "always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))",
        "always() && contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled')"
    )) {
        $alwaysGate = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: $shape
        run: exit 1
"@
        if ($alwaysGate.Code -ne 0) {
            throw "always() must fold to true in a step condition:`n$($alwaysGate.Output)"
        }
    }

    # success(), failure() and cancelled() read the GATE JOB'S OWN status -- its earlier
    # steps -- not the upstream results, so they must NOT fold: on a healthy gate job
    # success() is true and this step does run. It is refused because the coverage must
    # hold whatever the gate job's own status is (status_reachable_atoms): with the gate
    # job cancelled, or an earlier gate step failed, `success() && <coverage>` skips and
    # the upstream failure is masked.
    $successGate = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: success() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($successGate.Code -eq 0) {
        throw "success() must not fold to true -- it is false exactly when the gate must fail:`n$($successGate.Output)"
    }

    # Block-scalar-ness is a property of the RAW header, not of the decoded command. A
    # quoted inline scalar whose command OPENS with a redirection decodes to a string
    # starting with `>`, and testing the decoded text read it as a folded body: the step
    # supplied no coverage and the gate went red over a command that does fail.
    $leadingRedirect = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: ">&2 echo upstream failed; exit 1"
'@
    if ($leadingRedirect.Code -ne 0) {
        throw "a quoted body opening with a redirection is inline, not folded:`n$($leadingRedirect.Output)"
    }

    # A CONDITIONAL feeder's house shape: the job may legitimately skip, so skipping must
    # not fail the gate, and `!= 'skipped'` NARROWS the `!= 'success'` atom about the SAME
    # job rather than adding a condition this checker cannot read. Refusing every residual
    # conjunction rejected <repo>'s correct gate as "aggregates nothing" --
    # found by running the reconciled checker over all 26 repositories BEFORE syncing it to
    # any of them, which is the only reason it was not shipped estate-wide.
    $conditionalFeeder = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  secrets:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build, secrets]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (needs.build.result != 'success' || (needs.secrets.result != 'success' && needs.secrets.result != 'skipped'))
        run: exit 1
'@
    if ($conditionalFeeder.Code -ne 0) {
        throw "a conditional feeder narrowed by != 'skipped' must be accepted:`n$($conditionalFeeder.Output)"
    }

    # A skipped exempt dependency also skips its ordinary dependent. The gate counts
    # that skipped feeder as success, so the checker must require an always-running
    # condition on the dependent.
    $env:GATE_EXEMPT = 'optional'
    $skippedDependency = Invoke-Gate @'
jobs:
  optional:
    runs-on: ubuntu-latest
  quality:
    needs: [optional]
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [quality]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    $env:GATE_EXEMPT = ''
    if ($skippedDependency.Code -eq 0 -or $skippedDependency.Output -notmatch 'dependency chain') {
        throw "a feeder skipped through an exempt needs dependency must fail closed:`n$($skippedDependency.Output)"
    }
    # The remediation text is copied straight into workflows, so it must be valid YAML:
    # a bare `if: !cancelled()` is read as a YAML tag, not an expression.
    if ($skippedDependency.Output -match '`if: !cancelled\(\)`' -or
        $skippedDependency.Output -notmatch [regex]::Escape('`if: ${{ !cancelled() }}`')) {
        throw "the dependency-chain remediation must recommend a valid YAML spelling of !cancelled():`n$($skippedDependency.Output)"
    }

    # A gate naming a job that does not exist (a typo in needs:) must fail with a
    # message, not a Python traceback from the feeder lookup.
    $undefinedNeed = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build, biuld]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
'@
    if ($undefinedNeed.Code -eq 0 -or $undefinedNeed.Output -match 'Traceback' -or
        $undefinedNeed.Output -notmatch "needs undefined job\(s\): biuld") {
        throw "an undefined needs id must fail clearly, not crash:`n$($undefinedNeed.Output)"
    }

    # ...but the refinement must name the SAME job, and an unreadable conjunct is still
    # refused: both make the step depend on state the atom does not describe, so the
    # outcomes it appears to cover are not the outcomes that fail the gate.
    foreach ($case in @(
        @{ Name = 'a refinement about a different job'; Condition = "needs.build.result != 'success' && needs.secrets.result != 'skipped'" },
        @{ Name = 'an unreadable residual conjunct'; Condition = "needs.build.result != 'success' && inputs.deep" }
    )) {
        $refused = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  secrets:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build, secrets]
    runs-on: ubuntu-latest
    steps:
      - if: always() && ($($case.Condition))
        run: exit 1
"@
        if ($refused.Code -eq 0) {
            throw "$($case.Name) must not count as coverage:`n$($refused.Output)"
        }
    }
    # THIS ASSERTION WAS REVERSED ON 2026-09-29, and the reversal is recorded rather than
    # quietly applied (the `${{ ... }}` reversal below is the precedent). It used to read:
    # "a positive PowerShell exit code above 255 must remain valid on a literal Windows
    # runner". The premise was that the checker can know the runner: a literal
    # `runs-on: windows-latest` line decided which exit range pwsh was held to.
    #
    # It is reversed because the runner read was untrustworthy in both directions --
    # `runs-on: ${{ matrix.os }}` is invisible to a literal scan, and a `runs-on:` line
    # inside a `run:` payload is shell text, not a YAML key -- and because the range
    # matters: under pwsh on Linux `exit 256` exits ZERO (the status truncates to 8
    # bits), and pwsh on ubuntu-latest is an ordinary, supported spelling. A body
    # vouched for on a Windows assumption can succeed on the runner that executes it.
    # The accepted range is now 1-255 on EVERY job -- nonzero under pwsh on every OS.
    # (J4/J5, adversarial review.)
    $windowsPwshExit = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: windows-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: pwsh
        run: exit 256
'@
    if ($windowsPwshExit.Code -eq 0 -or $windowsPwshExit.Output -notmatch 'pwsh') {
        throw "exit 256 exits ZERO under pwsh on Linux, so it must be refused on every runner:`n$($windowsPwshExit.Output)"
    }

    # A `#` inside a QUOTED YAML scalar is data, not a comment. Truncating there hid the
    # script that follows it, so the script escaped the HIGH-tier requirement -- fail-open
    # on this control. Both quote styles, because the escape rules differ.
    $quotedHash = @{
        'double-quoted' = '      - run: "printf ''tag # audit''; python .github/scripts/probe.py"'
        'single-quoted' = "      - run: 'printf \`"tag # audit\`"; python .github/scripts/probe.py'"
    }
    foreach ($style in $quotedHash.Keys) {
        $hashed = New-GateRepo '{"version":1,"high":[],"low":[]}' @('.github/scripts/probe.py') @"
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
$($quotedHash[$style])
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
"@
        if ($hashed.Code -eq 0 -or $hashed.Output -notmatch 'probe\.py') {
            throw "a gate script after a literal # in a $style run: scalar must be detected:`n$($hashed.Output)"
        }
    }

    # The same bug seen from the other side: a quoted body carrying a literal `#`, with a
    # genuine YAML comment after the closing quote. Truncating at the inner hash left an
    # unterminated fragment, so a gate that DOES fail read as one that cannot -- a false
    # RED.
    $quotedBody = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: 'echo " # progress"; exit 1' # gate
'@
    if ($quotedBody.Code -ne 0) {
        throw "a quoted run: body carrying a literal # must still be read as failing:`n$($quotedBody.Output)"
    }

    # ...and the PLAIN-scalar case must keep behaving the opposite way. YAML itself ends
    # an unquoted value at ` #`, so the shell never receives what follows: treating shell
    # quotes as protection there would vouch for a command the runner does not run.
    $plainHash = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: echo 'tag # audit'; exit 1
'@
    if ($plainHash.Code -eq 0) {
        throw "an unquoted run: value is truncated by YAML at ` #, so it must not be vouched for:`n$($plainHash.Output)"
    }

    # The rules this asset absorbed from the <repo> and <repo>
    # copies, which had each hardened independently while canonical carried neither. They
    # are pinned HERE, in the canonical suite, because the three-way divergence they close
    # was invisible until all three test files were run against one file: a rule owned only
    # by a downstream copy is a rule canonical can silently regress.
    $both = "always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))"
    $absorbed = @(
        # condition suffix, run body, must pass, description
        @('', 'exit 255', $true, 'exit 255 is the top of the shell nonzero range'),
        # `exit 256` exits ZERO -- the shell takes the status modulo 256 -- so a gate body
        # spelt that way reports success over a failed dependency.
        @('', 'exit 256', $false, 'exit 256 exits zero and must not be vouched for'),
        @('', 'exit 300', $false, 'a status above the range exits zero'),
        # A quoted YAML scalar is the same command as its unquoted form.
        @('', '"exit 1"', $true, 'a quoted run: scalar is decoded before inspection'),
        # A trailing redirection does not change whether the command fails.
        @('', 'echo "blocked" >&2; exit 1 >&2', $true, 'compound forms may carry a redirection'),
        # A conjunct that is statically TRUE cannot change whether the step runs, and
        # GitHub's `==` is case-insensitive.
        @(" && 'VALUE' == 'value'", 'exit 1', $true, 'a statically-true conjunct is dropped'),
        @(' && 2 > 1', 'exit 1', $true, 'a true numeric comparison is dropped'),
        # ...but one that is statically FALSE means the step never runs, and one whose
        # value cannot be read means the atoms' outcomes are not the gate's outcomes.
        @(" && 'left' == 'right'", 'exit 1', $false, 'a statically-false conjunct gates nothing'),
        @(' && inputs.deep', 'exit 1', $false, 'an unreadable residual conjunct is refused')
    )
    foreach ($case in $absorbed) {
        $probe = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: $both$($case[0])
        run: $($case[1])
"@
        if (($probe.Code -eq 0) -ne $case[2]) {
            throw "$($case[3]):`n$($probe.Output)"
        }
    }

    # Every dependency must make the gate fail for CANCELLATION as well as failure. A
    # cancelled job is not a passing one, and a gate keyed on 'failure' alone reports
    # green over it.
    $failureOnly = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure'))
        run: exit 1
'@
    if ($failureOnly.Code -eq 0 -or $failureOnly.Output -notmatch 'build:cancelled') {
        throw "a gate that ignores cancellation must be rejected by name:`n$($failureOnly.Output)"
    }

    # `!= 'success'` covers both terminal results in one atom, and is the spelling the
    # rejection above recommends -- so it has to be accepted.
    $notSuccess = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (needs.build.result != 'success')
        run: exit 1
'@
    if ($notSuccess.Code -ne 0) {
        throw "`!= 'success' covers both terminal results and must be accepted:`n$($notSuccess.Output)"
    }

    # A FOLDED body joins its lines with spaces at run time, so the command that actually
    # executes is not any line in the file.
    $folded = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: >
          exit 1
'@
    if ($folded.Code -eq 0 -or $folded.Output -notmatch 'folded') {
        throw "a folded run: body must be refused by name:`n$($folded.Output)"
    }

    # `${#x}` is a shell parameter expansion, not a comment. Stripping from the bare `#`
    # truncated the command and reported a correct gate as unfailable.
    $parameterLength = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: echo len=${#x} && exit 1
'@
    if ($parameterLength.Code -ne 0) {
        throw "a shell parameter length must not be stripped as a comment:`n$($parameterLength.Output)"
    }

    # --- the verdict is over the WHOLE body, not its first matching line ---------------
    # Accepting any matching segment vouched for an `exit 1` the step never reaches: it
    # exits ZERO on the earlier line while the checker reads the later one. Only MESSAGE
    # lines may precede the failing command, because a message cannot re-decide the
    # step's exit status.
    $unreachable = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: |
          exit 0
          exit 1
'@
    if ($unreachable.Code -eq 0) {
        throw "an unreachable exit 1 behind exit 0 must not be vouched for:`n$($unreachable.Output)"
    }

    $messagePrefix = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: |
          echo "::error::an upstream job did not succeed"
          exit 1
'@
    if ($messagePrefix.Code -ne 0) {
        throw "message lines before the failing command must stay accepted:`n$($messagePrefix.Output)"
    }

    # EVERY preceding line is tested, not just the first, and _MESSAGE admits the whole
    # message vocabulary: `printf` as well as `echo`, and a leading redirection as well as
    # a trailing one. A regression narrowing the prefix loop to its first line, or the
    # pattern to bare `echo`, passes the single-message case above.
    $messagePrefixes = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: |
          echo "::error::an upstream job did not succeed"
          printf '%s\n' "collecting upstream results"
          >&2 echo "see the job summary"
          exit 1
'@
    if ($messagePrefixes.Code -ne 0) {
        throw "consecutive echo/printf/redirected message lines must stay accepted:`n$($messagePrefixes.Output)"
    }

    # The prefix rule is what makes the whole-body verdict mean anything: a non-message
    # line before the failing command can re-decide the exit status, so it must be
    # refused however ordinary it looks.
    $nonMessagePrefix = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: |
          echo "::error::an upstream job did not succeed"
          trap 'exit 0' EXIT
          exit 1
'@
    if ($nonMessagePrefix.Code -eq 0) {
        throw "a non-message line before the failing command must be refused:`n$($nonMessagePrefix.Output)"
    }

    # `set -euo pipefail` is the house prefix on run: blocks here, and it cannot decide
    # the exit status -- the final line still has to be an accepted failing form. The
    # message-prefix rule refused it, which is a false RED on a gate that does fail.
    $shellOptionPrefix = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: |
          set -euo pipefail
          echo "::error::an upstream job did not succeed"
          exit 1
'@
    if ($shellOptionPrefix.Code -ne 0) {
        throw "a set -euo pipefail prefix must stay accepted:`n$($shellOptionPrefix.Output)"
    }

    # NOT EVERY SHELL OPTION IS INERT. `set -n` (noexec) and `set -t` (onecmd) stop the
    # shell before the final command, so the `exit 1` the checker can see never runs and
    # the step exits ZERO. Both arms are pinned: the unsafe options refused, the safe
    # ones accepted -- an allowlist narrowed by accident would pass the first half of
    # this alone.
    foreach ($case in @(
        @('set -n', $false),
        @('set -o noexec', $false),
        @('set -t', $false),
        @('set -o onecmd', $false),
        @('set -e', $true),
        @('set -x', $true),
        @('set -o nounset', $true),
        @('set -o errexit', $true)
    )) {
        $option, $accepted = $case
        $optionGate = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: |
          $option
          echo "::error::an upstream job did not succeed"
          exit 1
"@
        if ($accepted -and $optionGate.Code -ne 0) {
            throw "an inert shell option must stay accepted ($option):`n$($optionGate.Output)"
        }
        if (-not $accepted -and $optionGate.Code -eq 0) {
            throw "an execution-disabling shell option must be refused ($option):`n$($optionGate.Output)"
        }
    }

    # A command subexpression exits the step before the failing command under pwsh, and
    # mask_quoted blanks it to a bare `echo` that reads as an ordinary message. Refused
    # quoted and unquoted -- what it does cannot be read from the file. This one is
    # older than the whole-body rule: the any-line rule vouched for the same body on its
    # `throw` alone.
    foreach ($subexpression in @('echo "$(exit 0)"', 'echo $(exit 0)')) {
        $subexpressionGate = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: pwsh
        run: |
          $subexpression
          throw "upstream failed"
"@
        if ($subexpressionGate.Code -eq 0) {
            throw "a command subexpression must be refused ($subexpression):`n$($subexpressionGate.Output)"
        }
    }

    # The multi-line bodies are PARENTHESISED. Inside `@(...)` the comma binds tighter
    # than `+`, so `@('a' + "`n" + 'b', $true)` read as `'a' + "`n" + ('b', $true)` -- one
    # string, "a`nb True" -- and every such row collapsed to a single element whose
    # expected result was $null. The refused body `exit 1 True` then satisfied the
    # refusal branch, so the suite stayed green with the positive pwsh cases never run.
    # The Count assertion is what makes a
    # collapsed row fail instead of pass.
    foreach ($case in @(
        @('exit 1', $true),
        @(('Write-Host "upstream failed"' + "`n" + 'exit 1'), $true),
        @(('exit 0' + "`n" + 'throw "unreachable"'), $false),
        @('exit 0', $false),
        @('exit 256', $false)
    )) {
        if ($case.Count -ne 2) { throw "pwsh failure-form fixture row collapsed to $($case.Count) element(s): $case" }
        $pwshFailure = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: pwsh
        run: |
          $($case[0] -replace "`n", "`n          ")
"@
        if ($case[1] -and $pwshFailure.Code -ne 0) {
            throw "a pwsh nonzero exit/throw must prove failure:`n$($pwshFailure.Output)"
        }
        if (-not $case[1] -and $pwshFailure.Code -eq 0) {
            throw "a pwsh success or unreachable failure must not prove failure:`n$($pwshFailure.Output)"
        }
    }

    # X5 (adversarial review): with NO `shell:` key and no resolvable
    # `defaults.run.shell` the runner default is bash off Windows and pwsh on Windows,
    # and `runs-on:` cannot be read reliably -- so the body is vouched under EITHER
    # shell's rules. These pin the acceptance and its floor. Measured before accepting
    # (Git Bash, `bash --noprofile --norc -eo pipefail`, the runner's bash wrapper):
    # every pwsh form accepted below fails under bash too -- Write-Host/Write-Output/
    # Write-Information are `command not found` (127) and `-e` ends the step there, and
    # a bare `exit N` exits N. An accept here is never a body bash would pass.
    #
    # ONE ASSERTION HERE WAS REVERSED LATER (adversarial review,
    # X2): `throw "upstream failed"` was accepted with the others, on
    # the same measurement -- `throw` is `command not found` (127) under a PRISTINE
    # bash. But PATH is not pristine: an earlier step in the same job can write it via
    # GITHUB_PATH, and a committed executable named `throw` that exits 0 turns the gate
    # green over a failed dependency. `throw` is a keyword only under pwsh, so it is
    # accepted only when the effective shell resolves there -- the `shell: pwsh` cases
    # above and the defaults.run.shell cases below.
    foreach ($case in @(
        @(('Write-Host "upstream failed"' + "`n" + 'exit 1'), 'windows-latest', $true),
        @('throw "upstream failed"', 'windows-latest', $false),
        @('throw "upstream failed"', 'ubuntu-latest', $false),
        @(('Write-Output "x"' + "`n" + 'exit 255'), 'windows-latest', $true),
        @(('Write-Host "upstream failed"' + "`n" + 'exit 1'), 'ubuntu-latest', $true),
        @('Write-Host "all is well"', 'windows-latest', $false)
    )) {
        if ($case.Count -ne 3) { throw "no-shell fixture row collapsed to $($case.Count) element(s): $case" }
        $noShell = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: $($case[1])
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: |
          $($case[0] -replace "`n", "`n          ")
"@
        if ($case[2] -and $noShell.Code -ne 0) {
            throw "a no-shell-key body in a recognised pwsh failing form must be accepted ($($case[0])):`n$($noShell.Output)"
        }
        if (-not $case[2] -and $noShell.Code -eq 0) {
            throw "a no-shell-key body with no failing form must stay refused ($($case[0])):`n$($noShell.Output)"
        }
    }

    # X2 (adversarial review 20260929T030431Z): an EXPLICIT `shell: bash` gives `throw`
    # the same PATH-lookup reading as the no-key case -- refused for the same reason.
    $bashThrow = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        shell: bash
        run: throw "upstream failed"
'@
    if ($bashThrow.Code -eq 0) {
        throw "a throw under explicit ``shell: bash`` must be refused (PATH lookup):`n$($bashThrow.Output)"
    }

    # X1 (adversarial review 20260929T030431Z): `defaults.run.shell` IS the effective
    # shell of a step that carries no `shell:` of its own, and is held to the same
    # allowlist a step-level spelling is. Job-level first, then workflow-level; a
    # default this checker does not recognise is refused, not assumed away.
    foreach ($case in @(
        # (defaults children, run body, expected pass, note)
        @("      run:`n        shell: pwsh", 'throw "upstream failed"', $true, 'job defaults pwsh accepts a pwsh throw'),
        @("      run:`n        shell: bash", 'exit 1', $true, 'job defaults bash accepts exit 1'),
        @("      run:`n        shell: bash", 'throw "upstream failed"', $false, 'job defaults bash still refuses throw'),
        @("      run:`n        shell: bash -n {0}", 'exit 1', $false, 'a noexec default is refused, not assumed away')
    )) {
        $jobDefaults = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    defaults:
$($case[0])
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: $($case[1])
"@
        if (($jobDefaults.Code -eq 0) -ne $case[2]) {
            throw "defaults.run.shell case failed -- $($case[3]):`n$($jobDefaults.Output)"
        }
        if ($case[3] -match 'noexec' -and $jobDefaults.Output -notmatch 'unsupported shell.*defaults\.run\.shell') {
            throw "a refused defaults.run.shell must name where the shell came from:`n$($jobDefaults.Output)"
        }
    }

    # Workflow-level defaults apply when the job has none; the job's own win over the
    # workflow's; the flow spelling resolves too. An environment variable NAMED shell
    # is not a defaults.run.shell and must not be read as one.
    $workflowDefaults = Invoke-Gate @'
defaults:
  run:
    shell: pwsh
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: throw "upstream failed"
'@
    if ($workflowDefaults.Code -ne 0) {
        throw "a workflow-level defaults.run.shell pwsh must apply to a no-key step:`n$($workflowDefaults.Output)"
    }

    $jobOverridesWorkflow = Invoke-Gate @'
defaults:
  run:
    shell: bash
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    defaults:
      run:
        shell: pwsh
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: throw "upstream failed"
'@
    if ($jobOverridesWorkflow.Code -ne 0) {
        throw "a job-level defaults.run.shell must override the workflow's:`n$($jobOverridesWorkflow.Output)"
    }

    $flowDefaults = Invoke-Gate @'
defaults: {run: {shell: pwsh}}
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: throw "upstream failed"
'@
    if ($flowDefaults.Code -ne 0) {
        throw "the flow spelling ``defaults: {run: {shell: pwsh}}`` must resolve:`n$($flowDefaults.Output)"
    }

    $envNamedShell = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    env:
      shell: pwsh
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: throw "upstream failed"
'@
    if ($envNamedShell.Code -eq 0) {
        throw "an env variable named ``shell`` is not defaults.run.shell and must not vouch for pwsh forms:`n$($envNamedShell.Output)"
    }

    # CodeRabbit review of the control plane: YAML does not fix the
    # order of top-level keys, and GitHub accepts a `defaults:` block AFTER `jobs:`.
    # Slicing workflow-level lines at the first job dropped that block, so the X1
    # noexec shell moved one key lower and passed -- default_shell stayed None, both
    # shell arms accepted `exit 1`, and the runner's `bash -n` exited 0 over it. The
    # workflow-level slice is now every top-level line outside the jobs mapping.
    $trailingNoexec = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
defaults:
  run:
    shell: bash -n {0}
'@
    if ($trailingNoexec.Code -eq 0 -or $trailingNoexec.Output -notmatch 'unsupported shell.*defaults\.run\.shell') {
        throw "a trailing workflow-level noexec default must be refused like the leading spelling:`n$($trailingNoexec.Output)"
    }

    # The same trailing slice must also VOUCH: a real bash default after `jobs:` makes
    # the no-key step's `exit 1` the accepted builtin spelling, not an unknown shell.
    $trailingBash = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        run: exit 1
defaults:
  run:
    shell: bash
'@
    if ($trailingBash.Code -ne 0) {
        throw "a trailing workflow-level bash default must vouch for the gate step:`n$($trailingBash.Output)"
    }

    # THIS ASSERTION WAS REVERSED ON 2026-09-20, and the reversal is recorded rather than
    # quietly applied. It used to read: "`${{ ... }}` is not `$(`, and refusing it would
    # red every house gate" -- and it was right about the consequence. Measured when the
    # hardened checker became canonical: 18 of the 28 repositories that passed went red,
    # every one of them on this spelling and none of them actually exploitable.
    #
    # It is reversed anyway, because the reasoning behind the old assertion was about the
    # EXPRESSION being harmless while the checker's problem is that it cannot know that.
    # GitHub substitutes `${{ ... }}` textually before the shell parses the line, so the
    # question is not whether `join` over job results is safe -- it is -- but whether this
    # checker can tell a safe expansion from one that splices in a separator or an early
    # exit. Answering that means evaluating GitHub expressions here, and widening this
    # file's accepted forms on that kind of reasoning has already shipped a fail-open rule
    # once.
    #
    # The house gate moved to `env:` instead, across the estate, which costs nothing and
    # needs no judgement call at all. The old spelling is asserted as REFUSED above.
    $githubExpression = Invoke-Gate @'
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))
        env:
          RESULTS: ${{ join(needs.*.result, ', ') }}
        run: |
          echo "Upstream results: $RESULTS"
          exit 1
'@
    if ($githubExpression.Code -ne 0) {
        throw "a GitHub expression hoisted into env: must stay accepted:`n$($githubExpression.Output)"
    }

    foreach ($case in @(
        @("needs['build'].result != 'success'", '', $true),
        @('needs["build"].result != "success"', '', $true),
        @("needs['build'].result != 'success' && needs['build'].result != 'skipped'", '', $true),
        @("needs['build'].result != 'success' && github.ref == 'refs/heads/main'", '', $false),
        @("needs['build'].result != 'success' && needs.other.result != 'skipped'", '', $false),
        @("needs.build.result != 'success'", "continue-on-error:`n          true", $false),
        @("needs.build.result != 'success'", "continue-on-error: >`n          true", $false),
        @("needs.build.result != 'success'", "continue-on-error: >`n          false", $true),
        @("needs.build.result != 'success'", 'continue-on-error: False', $true)
    )) {
        $probe = Invoke-Gate @"
jobs:
  build:
    runs-on: ubuntu-latest
  ci-gate:
    if: Always()
    needs: [build]
    runs-on: ubuntu-latest
    steps:
      - if: always() && ($($case[0]))
        $($case[1])
        run: exit 1
"@
        if (($probe.Code -eq 0) -ne $case[2]) {
            throw "index-access or multiline tolerance regression: $($case[0]) / $($case[1]):`n$($probe.Output)"
        }
    }

    # ── remediation: adversarial reviews 20261031T213036Z (R-D),
    # 20261101T004730Z (S*) and 20261101T004738Z (M*/c02-*). Each case
    # names the finding it pins. The red side of every case was observed on 5a62825 with the
    # same fixture before the fix landed; the recorded direction is in the commit body.
    function New-GateFilesRepo([hashtable] $files, [string] $policyJson, [string] $yaml) {
        $repo = Join-Path $root ('repo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $repo '.claude') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $repo '.github' 'workflows') -Force | Out-Null
        $policyJson | Set-Content -LiteralPath (Join-Path $repo '.claude' 'review-policy.json') -Encoding utf8
        foreach ($relative in $files.Keys) {
            $full = $repo
            foreach ($segment in ($relative -split '/')) { $full = Join-Path $full $segment }
            New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force | Out-Null
            $files[$relative] | Set-Content -LiteralPath $full -Encoding utf8
        }
        $yaml | Set-Content -LiteralPath (Join-Path $repo '.github' 'workflows' 'ci.yml') -Encoding utf8
        Invoke-GateFile -Repo $repo
    }
    function Assert-Gate([pscustomobject] $result, [bool] $accepted, [string] $needle, [string] $why) {
        if (($result.Code -eq 0) -ne $accepted) { throw "${why}:`n$($result.Output)" }
        if ($needle -and $result.Output -notmatch $needle) { throw "${why} (expected '$needle' in the output):`n$($result.Output)" }
    }
    $gateIf = "always() && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))"
    # A gate job whose single step runs $body (indented into a `run: |` block); $jobExtra
    # and $buildExtra are inserted verbatim at the respective job level.
    function New-GateYaml([string] $body, [string] $jobExtra = '', [string] $shell = '', [string] $buildBody = "      - run: echo build`n", [string] $buildExtra = '') {
        $runBlock = ($body -split "`n" | ForEach-Object { '          ' + $_ }) -join "`n"
        $shellLine = if ($shell) { "        shell: $shell`n" } else { '' }
        return "jobs:`n  build:`n    runs-on: ubuntu-latest`n$buildExtra    steps:`n$buildBody  ci-gate:`n    if: always()`n    needs: [build]`n    runs-on: ubuntu-latest`n$jobExtra    steps:`n      - if: $gateIf`n$shellLine        run: |`n$runBlock`n"
    }
    $policyNone = '{"version":1,"high":[".github/workflows/ci.yml"],"low":[]}'
    $policyScripts = '{"version":1,"high":[".github/workflows/ci.yml","scripts/**"],"low":[]}'
    $policyWorkflows = '{"version":1,"high":[".github/workflows/**"],"low":[]}'

    # R-D H1: an EMPTY run: header is a plain multi-line scalar, folded to ONE command.
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "run: \|`n          exit 1", "run:`n          echo upstream failed`n          exit 1")) $false 'plain multi-line' 'R-D H1: a plain multi-line run: body folds to one command and must be refused'
    # ...but ONE line under an empty header is just the command on the next line (code review).
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "run: \|`n          exit 1", "run:`n          exit 1")) $true '' 'R-D H1: a single-line plain run: body is one command and must pass'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "run: \|`n          exit 1", "run:`n          echo upstream failed")) $false 'not a recognised failing form' 'R-D H1: a single-line plain run: body is still checked as a command'

    # R-D H3 / consumer M35: block-scalar text outside run: is TEXT, not structure -- in both directions.
    Assert-Gate (Invoke-Gate ("env:`n  NOTES: |`n    defaults:`n      run:`n        shell: pwsh`n" + (New-GateYaml 'throw "upstream failed"'))) $false 'not a recognised failing form' 'R-D H3: a fake defaults/shell inside an env block scalar must not unlock throw'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - uses: actions/github-script@v7`n        with:`n          script: |`n            env:`n              BASH_ENV: /tmp/x`n")) $true '' 'R-D H3: BASH_ENV text inside a with: block scalar is not an env key'
    Assert-Gate (New-GateRepo $policyScripts @('scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 scripts/gate.py`n" -buildExtra "    env:`n      NOTES: |`n        working-directory: `${{ inputs.dir }}`n")) $true '' 'R-D H3: a working-directory line inside an env block scalar is text, not an unsupported expression'

    # R-D XL2: a defaults: nested under strategy.matrix.include is matrix data, not the job default.
    Assert-Gate (Invoke-Gate (New-GateYaml 'throw "upstream failed"' -jobExtra "    strategy:`n      matrix:`n        include:`n          - os: ubuntu-latest`n            defaults:`n              run:`n                shell: pwsh`n")) $false 'not a recognised failing form' 'R-D XL2: matrix include data must not be read as defaults.run.shell'

    # R-D M4 / S1: anchors and aliases on env:/defaults: are resolved, not skipped.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    env: &shared`n      BASH_ENV: /tmp/x`n")) $false 'BASH_ENV' 'R-D M4: an anchored env: must still surface BASH_ENV'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    env: *shared`n" -buildExtra "    env: &shared`n      BASH_ENV: /tmp/x`n")) $false 'BASH_ENV' 'S1: an aliased env: must still surface BASH_ENV'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    defaults: &d`n      run:`n        shell: `"bash -n {0}`"`n")) $false 'unsupported shell' 'R-D M4: an anchored defaults: must still surface the noexec shell'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    env: &shared`n      HARMLESS: 1`n")) $true '' 'R-D M4: an anchored env: with harmless keys must pass'

    # R-D XM1 / S2: a flow defaults: on the line after its key, at job and workflow scope.
    # Refused structurally, before the shell is read; the needle pins that refusal (code review).
    $nextLineFlow = 'flow-style value for `defaults` must start on the key''s own line'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    defaults:`n      {run: {shell: `"bash -n {0}`"}}`n")) $false $nextLineFlow 'R-D XM1: a next-line flow defaults must not read as no default'
    Assert-Gate (Invoke-Gate ("defaults:`n  {run: {shell: `"bash -n {0}`"}}`n" + (New-GateYaml 'exit 1'))) $false $nextLineFlow 'S2: a next-line flow defaults at workflow scope must not read as no default'

    # S13: an unquoted flow scalar is read to the comma or brace, not the first space.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    defaults: {run: {shell: bash -e}}`n")) $false 'unsupported shell' 'S13: `bash -e` must not truncate to `bash`'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    defaults: {run: {shell: bash}}`n")) $true '' 'S13: a plain flow `bash` default must still pass'

    # R-D M3: a flow-style working-directory default qualifies a feeder script.
    Assert-Gate (New-GateRepo $policyNone @('sub/scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 scripts/gate.py`n" -buildExtra "    defaults: {run: {working-directory: sub}}`n")) $false 'not tiered' 'R-D M3: a flow defaults.run.working-directory must locate the feeder script'

    # R-D M5: flow-style steps carry run: text no line scan reads.
    Assert-Gate (New-GateRepo $policyNone @('scripts/gate.py') "jobs:`n  build:`n    runs-on: ubuntu-latest`n    steps: [{run: python3 scripts/gate.py}]`n  ci-gate:`n    if: always()`n    needs: [build]`n    runs-on: ubuntu-latest`n    steps:`n      - if: $gateIf`n        run: exit 1`n") $false 'flow-style `steps:`' 'R-D M5: a flow-style steps: must fail closed'
    Assert-Gate (New-GateRepo $policyNone @('scripts/gate.py') "jobs:`n  build:`n    runs-on: ubuntu-latest`n    steps:`n      - {run: python3 scripts/gate.py}`n  ci-gate:`n    if: always()`n    needs: [build]`n    runs-on: ubuntu-latest`n    steps:`n      - if: $gateIf`n        run: exit 1`n") $false 'flow-mapping step' 'R-D M5: a flow-mapping step item must fail closed'

    # R-D M6: a flow-style jobs: in a delegated reusable workflow is refused, not skipped.
    $reusableGate = "jobs:`n  build:`n    uses: ./.github/workflows/reuse.yml`n  ci-gate:`n    if: always()`n    needs: [build]`n    runs-on: ubuntu-latest`n    steps:`n      - if: $gateIf`n        run: exit 1`n"
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = "on: workflow_call`njobs: {inner: {runs-on: ubuntu-latest, steps: [{run: python3 scripts/gate.py}]}}`n"; 'scripts/gate.py' = '# probe' } $policyWorkflows $reusableGate) $false "flow-style or empty 'jobs'" 'R-D M6: a flow jobs: mapping in a reusable workflow must fail closed'

    # consumer M13: an escaped double-quoted key is `shell` to GitHub and nothing to a key regex.
    Assert-Gate (Invoke-Gate ("jobs:`n  build:`n    runs-on: ubuntu-latest`n    steps:`n      - run: echo build`n  ci-gate:`n    if: always()`n    needs: [build]`n    runs-on: ubuntu-latest`n    steps:`n      - if: $gateIf`n        `"sh\x65ll`": `"bash -n {0}`"`n        run: exit 1`n")) $false 'escaped double-quoted key' 'consumer M13: an escaped key must fail closed'

    # R-D M1: with no shell key the body must read the same under bash AND pwsh quoting.
    Assert-Gate (Invoke-Gate (New-GateYaml ('echo "foo\`"' + "`nexit 1`n#" + '"'))) $false 'not a recognised failing form|comment that contains a quote' 'R-D M1: a body pwsh reads as one string must be refused with no shell key'
    Assert-Gate (Invoke-Gate (New-GateYaml ('echo "Upstream results: $RESULTS"' + "`nexit 1"))) $true '' 'R-D M1: the house gate body must still pass with no shell key'
    Assert-Gate (Invoke-Gate (New-GateYaml 'echo "::error::upstream failed" >&2 && exit 1')) $true '' 'R-D M1: the house one-liner must still pass with no shell key'

    # consumer M15: message arguments are plain words; an expression argument is refused.
    Assert-Gate (Invoke-Gate (New-GateYaml ("echo ([Environment]::Exit(0))`nexit 1"))) $false 'not a recognised failing form' 'consumer M15: a pwsh expression inside an echo argument must be refused'
    Assert-Gate (Invoke-Gate (New-GateYaml ('echo ::error::upstream failed $RESULTS >&2' + "`nexit 1"))) $true '' 'consumer M15: plain-word echo arguments must still pass'
    # A braced variable NAME is a plain read under both shells; an expanding brace form is not.
    Assert-Gate (Invoke-Gate (New-GateYaml ('echo len=${#x} ${y}' + "`nexit 1"))) $true '' 'consumer M15: ${name} and ${#name} echo arguments must still pass'
    Assert-Gate (Invoke-Gate (New-GateYaml ('echo ${x@P}' + "`nexit 1"))) $false 'not a recognised failing form' 'consumer M15: a ${x@P} prompt expansion in an echo argument must be refused'
    Assert-Gate (Invoke-Gate (New-GateYaml ('echo ${x:-$(id)}' + "`nexit 1"))) $false 'not a recognised failing form|command subexpression' 'consumer M15: a ${x:-...} default expansion in an echo argument must be refused'

    # consumer c02-C5: an explicit pwsh gate may say `echo "..."`; a bare echo argument stays refused.
    Assert-Gate (Invoke-Gate (New-GateYaml ('echo "upstream failed"' + "`nexit 1") -shell pwsh)) $true '' 'consumer c02-C5: a quoted echo under shell: pwsh must be accepted'
    Assert-Gate (Invoke-Gate (New-GateYaml ('echo $x' + "`nexit 1") -shell pwsh)) $false 'uses pwsh; only inert' 'consumer c02-C5: an unquoted echo argument under shell: pwsh stays refused'
    # ...and with NO shell key `echo` is not a pwsh message line: it runs under bash, whose quoting
    # reads this body as messages around an `exit 0` (code review).
    $echoBypass = 'echo "x\"' + "`n" + 'echo " ; exit 0 ; echo "' + "`n" + 'echo "x\"' + "`nexit 1"
    Assert-Gate (Invoke-Gate (New-GateYaml $echoBypass)) $false 'not a recognised failing form' 'consumer c02-C5: echo must not be vouched for by the pwsh reading when no shell is declared'

    # R-D M2 / consumer M16: every start-up route, as env keys and as gate-job body writes.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    env:`n      SHELLOPTS: noexec`n")) $false 'SHELLOPTS' 'R-D M2: SHELLOPTS on the gate job must be refused'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    env:`n      BASH_FUNC_exit%%: '() { return 0; }'`n")) $false 'BASH_FUNC_' 'R-D M2: an imported bash function on the gate job must be refused'
    # consumer review 20261119T121117Z, C1-F9, REVERSES the ENV half of R-D M2: bash reads ENV
    # only when interactive in POSIX mode, and a step never is (observed 2026-11-19, bash 5.3,
    # `ENV=file bash --noprofile --norc -eo pipefail body.sh`: not sourced; BASH_ENV: sourced).
    # Both cases below were refused before, a permanent false red on `env: ENV: prod`.
    Assert-Gate (Invoke-Gate ("env:`n  ENV: prod`n" + (New-GateYaml 'exit 1'))) $true '' 'C1-F9: a workflow-level ENV is not a start-up route and must pass'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "    steps:`n      - if: always\(\)", "    steps:`n      - run: echo `"ENV=/tmp/x`" >> `"`$GITHUB_ENV`"`n      - if: always()")) $true '' 'C1-F9: writing ENV through GITHUB_ENV from the gate job is not a start-up route'
    Assert-Gate (Invoke-Gate ("env:`n  BASH_ENV: /tmp/x`n" + (New-GateYaml 'exit 1'))) $false '(?-i)\bBASH_ENV can neutralise' 'C1-F9: a workflow-level BASH_ENV must still be refused'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "    steps:`n      - if: always\(\)", "    steps:`n      - shell: pwsh`n        run: Add-Content `$PROFILE 'function exit {}'`n      - if: always()")) $false 'PROFILE' 'R-D M2: a pwsh profile write from the gate job must be refused'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -jobExtra "    env:`n      ENVIRONMENT: prod`n")) $true '' 'R-D M2: an env key merely starting with ENV must still pass'

    # R-D M7 / consumer M19: a feeder-only BASH_ENV does not reach the gate; a gate STEP env does.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildExtra "    env:`n      BASH_ENV: /tmp/feeder-only`n")) $true '' 'R-D M7: a feeder-only BASH_ENV must not redden the gate'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "        run: \|", "        env:`n          BASH_ENV: /tmp/x`n        run: |")) $false 'BASH_ENV' 'R-D M7: a gate step-level BASH_ENV must still be refused'

    # R-D M8: a conditional-exempt feeder may depend on a conditional job.
    $env:GATE_EXEMPT = 'prep'
    $env:GATE_CONDITIONAL_EXEMPT = 'secrets'
    try {
        $chainExempt = Invoke-Gate @'
jobs:
  prep:
    if: github.event_name == 'pull_request'
    runs-on: ubuntu-latest
    steps:
      - run: echo prep
  secrets:
    if: github.event_name == 'pull_request'
    needs: [prep]
    runs-on: ubuntu-latest
    steps:
      - run: echo secrets
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo build
  ci-gate:
    if: always()
    needs: [build, secrets]
    runs-on: ubuntu-latest
    steps:
      - if: always() && (needs.build.result != 'success' || (needs.secrets.result != 'success' && needs.secrets.result != 'skipped'))
        run: exit 1
'@
    } finally { $env:GATE_EXEMPT = ''; $env:GATE_CONDITIONAL_EXEMPT = '' }
    Assert-Gate $chainExempt $true '' 'R-D M8: a conditional-exempt feeder depending on a conditional job must pass the chain check'

    # R-D M9: the bare contains() refusal names the policy, not a false "aggregates nothing".
    $bareContains = Invoke-Gate ((New-GateYaml 'exit 1') -replace [regex]::Escape("- if: $gateIf"), "- if: contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled')")
    Assert-Gate $bareContains $false 'refused by policy' 'R-D M9: the bare contains() refusal must say it is policy'
    if ($bareContains.Output -match 'reports success unconditionally') { throw "R-D M9: the refusal must not claim the gate reports success unconditionally:`n$($bareContains.Output)" }

    # consumer M14: `!` binds tighter than a comparison, so `!1 == 2` cannot fold to true.
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace [regex]::Escape("- if: $gateIf"), "- if: always() && !1 == 2 && (contains(needs.*.result, 'failure') || contains(needs.*.result, 'cancelled'))")) $false 'has no step whose `if:` references a reachable' 'consumer M14: a negated comparison must not fold to true and credit coverage'

    # S6 / consumer M17: falsy literals on a feeder step are always-skipped; 1 is not.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ 0 }}`n        run: echo build`n")) $false 'always-skipped' 'S6: if: ${{ 0 }} on a feeder step must be refused'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ null }}`n        run: echo build`n")) $false 'always-skipped' 'S6: if: ${{ null }} on a feeder step must be refused'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ 1 }}`n        run: echo build`n")) $true '' 'S6: if: ${{ 1 }} on a feeder step must pass'

    # A '#' opens a YAML comment only after whitespace, so one inside a string literal is data and must not truncate the expression.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ github.ref == 'refs/heads/ab' && false }}`n        run: echo build`n")) $false 'always-skipped' 'if: an always-false condition without a hash is refused (control)'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ github.ref == 'refs/heads/a#b' && false }}`n        run: echo build`n")) $false 'always-skipped' 'if: a hash inside a string literal must not hide an always-skipped step'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ !'a#b' == 'a#b' && false }}`n        run: echo build`n")) $false 'always-skipped' 'if: a hash inside a negated string comparison must not hide an always-skipped step'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - continue-on-error: `${{ 'a#b' == 'a#b' }}`n        run: echo build`n")) $false 'tolerated' 'continue-on-error: a hash inside a string literal must not hide a tolerated step'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ 1 }} # && false`n        run: echo build`n")) $true '' 'if: a real trailing comment is still stripped'

    # AR-1 (a consumer 20261117T102000Z): a negated literal comparison folds when BOTH precedence
    # readings agree, and is refused on a feeder step when they disagree.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ !1 == 1 }}`n        run: echo build`n")) $false 'always-skipped' 'AR-1: if: ${{ !1 == 1 }} is false under either precedence and must be refused as always-skipped'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ !1 == 2 }}`n        run: echo build`n")) $false 'precedence readings disagree' 'AR-1: if: ${{ !1 == 2 }} is ambiguous and must be refused on a feeder step'
    # A runtime condition now needs GATE_STEP_IF_EXEMPT (C1-D-G2); exempted, it must not be misread as a literal.
    $env:GATE_STEP_IF_EXEMPT = 'build/negated'
    try {
        $negatedNonLiteral = Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - id: negated`n        if: `${{ !contains(github.ref, 'x') }}`n        run: echo build`n")
    } finally { $env:GATE_STEP_IF_EXEMPT = '' }
    Assert-Gate $negatedNonLiteral $true '' 'AR-1: a negated non-literal condition must still pass'
    # Code review on the first AR-1 fix: exponent literals, string coercion,
    # ordered comparisons and nested && / || operands.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ !1e0 == 1e0 }}`n        run: echo build`n")) $false 'always-skipped' 'AR-1: an exponent literal is a number and must fold like its decimal spelling'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ 0e0 }}`n        run: echo build`n")) $false 'always-skipped' 'AR-1: a bare exponent zero is falsy and must be refused as always-skipped'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - continue-on-error: `${{ !' ' == ' ' }}`n        run: echo build`n")) $false 'tolerated' 'AR-1: a negated string comparison must stay unknown, not fold on an unmodelled coercion'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ !1 > 0 }}`n        run: echo build`n")) $false 'always-skipped' 'AR-1: an ordered comparison coerces the negated boolean to a number and must fold'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ always() && !1 == 2 }}`n        run: echo build`n")) $false 'precedence readings disagree' 'AR-1: an ambiguous negated comparison inside a reachable && operand must be refused'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - if: `${{ true || !1 == 2 }}`n        run: echo build`n")) $true '' 'AR-1: an ambiguous comparison in a branch that cannot affect the result must not be refused'

    # Word rule: a script path that is only PRINTED is still a word naming a script, so it is required
    # HIGH, and beside a cd it is refused. This over-approximation replaces the consumer M18 exemption.
    Assert-Gate (New-GateRepo $policyNone @('scripts/report.py', 'sub/Makefile') (New-GateYaml 'exit 1' -buildBody "      - run: |`n          cd sub && make`n          echo `"see scripts/report.py`"`n")) $false 'directory change' 'word rule: an echoed script path beside a cd is refused'
    Assert-Gate (New-GateRepo $policyNone @('scripts/report.py') (New-GateYaml 'exit 1' -buildBody "      - run: echo `"see scripts/report.py`"`n")) $false 'scripts/report\.py' 'word rule: an echoed script path is required HIGH'
    Assert-Gate (New-GateRepo $policyNone @('sub/scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: |`n          cd sub`n          python3 scripts/gate.py`n")) $false 'directory change' 'consumer M18: a real invocation after a cd must still be refused'
    # ...and a grouping or process substitution in the echo arguments EXECUTES the script (code review).
    Assert-Gate (New-GateRepo $policyNone @('scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - shell: pwsh`n        run: Write-Host (python scripts/gate.py)`n")) $false 'not tiered' 'consumer M18: a pwsh Write-Host (...) grouping runs the script and must tier it HIGH'
    Assert-Gate (New-GateRepo $policyNone @('scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: echo <(python scripts/gate.py)`n")) $false 'not tiered' 'consumer M18: a bash echo <(...) process substitution runs the script and must tier it HIGH'

    # R-D L3 / consumer M20: with: inputs named if / continue-on-error are values, not step controls.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - uses: some/action@v1`n        with:`n          if: false`n")) $true '' 'R-D L3: a with: input named if must not read as an always-skipped step'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - uses: some/action@v1`n        with:`n          continue-on-error: true`n")) $true '' 'R-D L3: a with: input named continue-on-error must not read as a tolerated step'

    # S12: a tolerated feeder step is refused unless named in GATE_STEP_EXEMPT; a stale entry is refused.
    $tolerantStep = New-GateYaml 'exit 1' -buildBody "      - id: lint-report`n        continue-on-error: true`n        run: echo build`n"
    Assert-Gate (Invoke-Gate $tolerantStep) $false 'GATE_STEP_EXEMPT' 'S12: a tolerated feeder step must be refused and point at GATE_STEP_EXEMPT'
    $env:GATE_STEP_EXEMPT = 'build/lint-report'
    try {
        $tolerantExempt = Invoke-Gate $tolerantStep
        $staleStepExempt = Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - id: other`n        run: echo build`n")
    } finally { $env:GATE_STEP_EXEMPT = '' }
    Assert-Gate $tolerantExempt $true '' 'S12: a tolerated feeder step named in GATE_STEP_EXEMPT must pass'
    Assert-Gate $staleStepExempt $false 'GATE_STEP_EXEMPT' 'S12: a GATE_STEP_EXEMPT entry naming no tolerated step must be refused'
    # Directory mode judges staleness across every workflow: release.yml's own `build` exempts nothing,
    # and that must not redden an entry ci.yml's `build` uses (code review).
    function Invoke-GateDirectory([string] $ciYaml, [string] $releaseYaml) {
        $repo = Join-Path $root ('repo-' + [guid]::NewGuid().ToString('N'))
        $workflows = Join-Path $repo '.github' 'workflows'
        New-Item -ItemType Directory -Path $workflows -Force | Out-Null
        $ciYaml | Set-Content -LiteralPath (Join-Path $workflows 'ci.yml') -Encoding utf8
        $releaseYaml | Set-Content -LiteralPath (Join-Path $workflows 'release.yml') -Encoding utf8
        $output = Join-Path $repo 'output.txt'
        & $python.Source -S $script $workflows *> $output
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = Get-Content -LiteralPath $output -Raw }
    }
    $env:GATE_STEP_EXEMPT = 'build/lint-report'
    try {
        $sharedFeeder = Invoke-GateDirectory $tolerantStep (New-GateYaml 'exit 1')
        $staleEverywhere = Invoke-GateDirectory (New-GateYaml 'exit 1') (New-GateYaml 'exit 1')
    } finally { $env:GATE_STEP_EXEMPT = '' }
    Assert-Gate $sharedFeeder $true '' 'S12: a GATE_STEP_EXEMPT entry used by one workflow must not be stale in another sharing the feeder name'
    Assert-Gate $staleEverywhere $false 'GATE_STEP_EXEMPT names step' 'S12: a GATE_STEP_EXEMPT entry no workflow uses must still be refused in directory mode'

    # C1-D-G2 (consumer review, owner decision): a runtime feeder step if: is refused unless
    # GATE_STEP_IF_EXEMPT names it; a stale entry is refused.
    $runtimeIf = New-GateYaml 'exit 1' -buildBody "      - id: pr-only`n        if: github.event_name == 'pull_request'`n        run: echo build`n"
    Assert-Gate (Invoke-Gate $runtimeIf) $false 'GATE_STEP_IF_EXEMPT' 'C1-D-G2: a runtime feeder step if: must be refused and point at GATE_STEP_IF_EXEMPT'
    $env:GATE_STEP_IF_EXEMPT = 'build/pr-only'
    try {
        $runtimeIfExempt = Invoke-Gate $runtimeIf
        $staleStepIfExempt = Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - id: pr-only`n        run: echo build`n")
    } finally { $env:GATE_STEP_IF_EXEMPT = '' }
    Assert-Gate $runtimeIfExempt $true '' 'C1-D-G2: a runtime feeder step if: named in GATE_STEP_IF_EXEMPT must pass'
    Assert-Gate $staleStepIfExempt $false 'GATE_STEP_IF_EXEMPT names step' 'C1-D-G2: a GATE_STEP_IF_EXEMPT entry naming no runtime step if: must be refused'

    # consumer M37: a local reusable-workflow feeder gets the feeder checks inside the callee.
    $reuseHead = "on: workflow_call`njobs:`n  inner:`n"
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $reuseHead + "    if: github.event_name == 'pull_request'`n    runs-on: ubuntu-latest`n    steps:`n      - run: echo x`n" } $policyWorkflows $reusableGate) $false "job-level 'if:'" 'consumer M37: a conditional job inside a reusable-workflow feeder must be refused'
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $reuseHead + "    continue-on-error: true`n    runs-on: ubuntu-latest`n    steps:`n      - run: echo x`n" } $policyWorkflows $reusableGate) $false 'continue-on-error' 'consumer M37: a tolerated job inside a reusable-workflow feeder must be refused'
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $reuseHead + "    runs-on: ubuntu-latest`n    steps:`n      - continue-on-error: true`n        run: echo x`n" } $policyWorkflows $reusableGate) $false 'tolerated' 'consumer M37: a tolerated step inside a reusable-workflow feeder must be refused'
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $reuseHead + "    runs-on: ubuntu-latest`n    steps:`n      - run: echo x`n" } $policyWorkflows $reusableGate) $true '' 'consumer M37: an unconditional reusable-workflow feeder must still pass'

    # AR-6 (a consumer 20261117T102000Z): the callee walk recurses, so a job in the callee that
    # itself calls a local reusable workflow gets the same feeder checks one hop down.
    $nestedHead = "on: workflow_call`njobs:`n  inner:`n    uses: ./.github/workflows/nested.yml`n"
    $nestedBody = "on: workflow_call`njobs:`n  deep:`n"
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $nestedHead; '.github/workflows/nested.yml' = $nestedBody + "    if: github.event_name == 'pull_request'`n    runs-on: ubuntu-latest`n    steps:`n      - run: echo x`n" } $policyWorkflows $reusableGate) $false "job-level 'if:'" 'AR-6: a conditional job two reusable-workflow hops down must be refused'
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $nestedHead; '.github/workflows/nested.yml' = $nestedBody + "    continue-on-error: true`n    runs-on: ubuntu-latest`n    steps:`n      - run: echo x`n" } $policyWorkflows $reusableGate) $false 'continue-on-error' 'AR-6: a tolerated job two reusable-workflow hops down must be refused'
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $nestedHead; '.github/workflows/nested.yml' = $nestedBody + "    runs-on: ubuntu-latest`n    steps:`n      - if: `${{ 0 }}`n        run: echo x`n" } $policyWorkflows $reusableGate) $false 'always-skipped' 'AR-6: an always-skipped step two reusable-workflow hops down must be refused'
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $nestedHead; '.github/workflows/nested.yml' = $nestedBody + "    runs-on: ubuntu-latest`n    steps:`n      - run: echo x`n" } $policyWorkflows $reusableGate) $true '' 'AR-6: a clean two-hop reusable-workflow chain must still pass'
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $nestedHead; '.github/workflows/nested.yml' = "on: workflow_call`njobs:`n  back:`n    uses: ./.github/workflows/reuse.yml`n" } $policyWorkflows $reusableGate) $true '' 'AR-6: a reusable-workflow cycle must terminate instead of recursing forever'
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = "on: workflow_call`njobs:`n  inner:`n    uses: >-`n      ./.github/workflows/nested.yml`n"; '.github/workflows/nested.yml' = $nestedBody + "    if: github.event_name == 'pull_request'`n    runs-on: ubuntu-latest`n    steps:`n      - run: echo x`n" } $policyWorkflows $reusableGate) $false 'block scalar' 'AR-6: a block-scalar uses: must be refused, not skipped with its callee unchecked'

    # Code review: only defaults.run.working-directory scopes a step. A callee's
    # `working-directory` INPUT declaration and a matrix key of that name are data.
    $policyWorkflowsScripts = '{"version":1,"high":[".github/workflows/**","scripts/**"],"low":[]}'
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = "on:`n  workflow_call:`n    inputs:`n      working-directory:`n        type: string`njobs:`n  inner:`n    runs-on: ubuntu-latest`n    steps:`n      - run: python3 scripts/gate.py`n"; 'scripts/gate.py' = '# probe' } $policyWorkflowsScripts $reusableGate) $true '' 'a working-directory input on a reusable workflow must not read as a directory'
    Assert-Gate (New-GateRepo $policyScripts @('scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 scripts/gate.py`n" -buildExtra "    strategy:`n      matrix:`n        working-directory: [a, b]`n")) $true '' 'a matrix key named working-directory must not read as a directory'

    # R-D H4: a prefixed path whose `..` is balanced still names the file that runs.
    Assert-Gate (New-GateRepo $policyNone @('scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 `$GITHUB_WORKSPACE/x/../scripts/gate.py`n")) $false 'not tiered' 'R-D H4: a balanced climb must still tier the suffix HIGH'
    Assert-Gate (New-GateRepo $policyNone @('scripts/probe.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 scripts/../../scripts/probe.py`n")) $true '' 'R-D H4: a prefix that escapes the checkout must not recover the suffix'

    # R-D XL1: a bash line continuation inside a path is folded before matching.
    Assert-Gate (New-GateRepo $policyNone @('scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: |`n          python3 scripts/ga\`n          te.py`n")) $false 'not tiered' 'R-D XL1: a continuation-split script path must still be tiered HIGH'

    # S7 (checker half): `npm run <name>` is resolved through package.json scripts.
    $npmFiles = @{ 'package.json' = '{"scripts":{"lint:ratchet":"node scripts/lintRatchet.mjs"}}'; 'scripts/lintRatchet.mjs' = 'process.exit(1)' }
    Assert-Gate (New-GateFilesRepo $npmFiles $policyNone (New-GateYaml 'exit 1' -buildBody "      - run: npm run lint:ratchet`n")) $false 'lintRatchet' 'S7: a script reached through npm run must be tiered HIGH'
    Assert-Gate (New-GateFilesRepo $npmFiles $policyScripts (New-GateYaml 'exit 1' -buildBody "      - run: npm run lint:ratchet`n")) $true '' 'S7: a HIGH-tiered npm run script must pass'
    # Code review: `npm test` / `npm t` run scripts.test; a directory option is refused, not misread as the name.
    $npmTest = @{ 'package.json' = '{"scripts":{"test":"node scripts/gate.mjs","lint":"node scripts/lint.mjs","outer":"npm --prefix sub run lint"}}'; 'scripts/gate.mjs' = 'process.exit(1)'; 'scripts/lint.mjs' = 'process.exit(1)' }
    foreach ($command in 'npm test', 'npm t') {
        Assert-Gate (New-GateFilesRepo $npmTest $policyNone (New-GateYaml 'exit 1' -buildBody "      - run: $command`n")) $false 'gate\.mjs' "S7: a script reached through '$command' must be tiered HIGH"
    }
    Assert-Gate (New-GateFilesRepo $npmTest $policyScripts (New-GateYaml 'exit 1' -buildBody "      - run: npm test`n")) $true '' 'S7: a HIGH-tiered npm test script must pass'
    # A directory option is resolved to the package npm runs in: refusing it outright reddened every
    # consumer whose gate runs `npm test` over workspaces (estate re-sync).
    $npmMono = @{
        'package.json' = '{"workspaces":["packages/*"],"scripts":{"test":"npm run test --workspaces","outer":"npm --prefix packages/app run lint"}}'
        'packages/app/package.json' = '{"name":"@x/app","scripts":{"lint":"node scripts/lint.mjs","test":"node scripts/lint.mjs"}}'
        'packages/app/scripts/lint.mjs' = 'process.exit(1)'
    }
    $policyPackages = '{"version":1,"high":[".github/workflows/ci.yml","packages/**"],"low":[]}'
    foreach ($command in 'npm run --prefix packages/app lint', 'npm --prefix packages/app run lint', 'npm -C packages/app test', 'npm run -w packages/app lint', 'npm run --workspace=@x/app lint', 'npm run lint -w packages', 'npm run lint --ws', 'npm run outer', 'npm test') {
        Assert-Gate (New-GateFilesRepo $npmMono $policyNone (New-GateYaml 'exit 1' -buildBody "      - run: $command`n")) $false 'packages/app/scripts/lint\.mjs' "S7: '$command' runs the workspace script, which must be tiered HIGH"
    }
    foreach ($command in 'npm --prefix packages/app run lint', 'npm test') {
        Assert-Gate (New-GateFilesRepo $npmMono $policyPackages (New-GateYaml 'exit 1' -buildBody "      - run: $command`n")) $true '' "S7: '$command' with its workspace script tiered HIGH must pass"
    }
    # Word rule: a directory option whose target cannot be read statically puts every tracked
    # package.json's scripts in play instead of being refused.
    foreach ($command in 'npm run lint --prefix "$APP_DIR"', 'npm run lint -w missing') {
        Assert-Gate (New-GateFilesRepo $npmMono $policyNone (New-GateYaml 'exit 1' -buildBody "      - run: $command`n")) $false 'packages/app/scripts/lint\.mjs' "word rule: '$command' puts every package.json in play"
        Assert-Gate (New-GateFilesRepo $npmMono $policyPackages (New-GateYaml 'exit 1' -buildBody "      - run: $command`n")) $true '' "word rule: '$command' passes once every package script is HIGH"
    }
    # Code review: `--workspaces=false` runs the root script; `--include-workspace-root`
    # runs it beside the workspaces; a prefix is applied first and its own workspaces are selected.
    $npmNested = $npmMono.Clone()
    $npmNested['package.json'] = '{"workspaces":["packages/*"],"scripts":{"lint":"node scripts/root-lint.mjs"}}'
    $npmNested['scripts/root-lint.mjs'] = 'process.exit(1)'
    $npmNested['frontend/package.json'] = '{"workspaces":["apps/*"]}'
    $npmNested['frontend/apps/web/package.json'] = '{"name":"web","scripts":{"test":"node scripts/web.mjs"}}'
    $npmNested['frontend/apps/web/scripts/web.mjs'] = 'process.exit(1)'
    foreach ($case in @(
        @{ Run = 'npm run lint --workspaces=false'; Needle = 'scripts/root-lint\.mjs' }
        @{ Run = 'npm run lint --ws --include-workspace-root'; Needle = 'scripts/root-lint\.mjs' }
        @{ Run = 'npm run lint --ws --iwr'; Needle = 'scripts/root-lint\.mjs' }
        @{ Run = 'npm --prefix frontend test --workspaces'; Needle = 'frontend/apps/web/scripts/web\.mjs' }
    )) {
        Assert-Gate (New-GateFilesRepo $npmNested $policyPackages (New-GateYaml 'exit 1' -buildBody "      - run: $($case.Run)`n")) $false $case.Needle "S7: '$($case.Run)' runs a script outside packages/**, which must be tiered HIGH"
    }
    Assert-Gate (New-GateFilesRepo $npmTest $policyScripts (New-GateYaml 'exit 1' -buildBody "      - run: npm run lint -- --prefix x`n")) $true '' 'S7: a --prefix after -- is a script argument, not an npm option'
    # Code review: the refusal is for commands that run a package script. An install or
    # audit in another package runs none this reading follows, so it must not fail the gate.
    foreach ($command in 'npm ci --prefix frontend', 'npm install -w app', 'npm --prefix frontend ci', 'npm audit --prefix ui', 'npm --workspace=app install') {
        Assert-Gate (New-GateFilesRepo $npmTest $policyScripts (New-GateYaml 'exit 1' -buildBody "      - run: $command`n")) $true '' "S7: '$command' runs no package script and must not be refused"
    }
    # Code review: `npm restart` runs stop then start when there is no restart script;
    # an option value before or after `run` is not the script name; `--ws` is a workspace alias.
    $npmLife = @{ 'package.json' = '{"scripts":{"stop":"node scripts/stop.mjs","start":"node scripts/start.mjs","lint":"node scripts/lint.mjs"}}'; 'scripts/stop.mjs' = 'process.exit(1)'; 'scripts/start.mjs' = 'process.exit(1)'; 'scripts/lint.mjs' = 'process.exit(1)' }
    Assert-Gate (New-GateFilesRepo $npmLife $policyNone (New-GateYaml 'exit 1' -buildBody "      - run: npm restart`n")) $false 'st(op|art)\.mjs' "S7: a script reached through 'npm restart' must be tiered HIGH"
    foreach ($command in 'npm --loglevel warn run lint', 'npm run --loglevel warn lint') {
        Assert-Gate (New-GateFilesRepo $npmLife $policyNone (New-GateYaml 'exit 1' -buildBody "      - run: $command`n")) $false 'lint\.mjs' "S7: a script reached through '$command' must be tiered HIGH"
    }
    # Code review: with a `restart` script npm runs it and not stop/start,
    # so untiered stop/start scripts must not fail the gate.
    $npmRestart = @{ 'package.json' = '{"scripts":{"restart":"node scripts/restart.mjs","stop":"node tools/stop.mjs","start":"node tools/start.mjs"}}'; 'scripts/restart.mjs' = 'process.exit(1)'; 'tools/stop.mjs' = 'process.exit(1)'; 'tools/start.mjs' = 'process.exit(1)' }
    Assert-Gate (New-GateFilesRepo $npmRestart $policyScripts (New-GateYaml 'exit 1' -buildBody "      - run: npm restart`n")) $true '' "S7: 'npm restart' with a restart script must not require stop/start HIGH"
    # Code review: `install-ci-test` and its `sit` alias run scripts.test as well.
    foreach ($command in 'npm install-ci-test', 'npm sit') {
        Assert-Gate (New-GateFilesRepo $npmTest $policyNone (New-GateYaml 'exit 1' -buildBody "      - run: $command`n")) $false 'gate\.mjs' "S7: a script reached through '$command' must be tiered HIGH"
    }

    # consumer M36 (owner decision): interpreter targets GATE_SCRIPT cannot see are resolved, and an
    # unresolvable repo-local target is refused.
    $discover = "      - run: python3 -m unittest discover -s ci -p 'test_gate.py' -v`n"
    Assert-Gate (New-GateRepo $policyNone @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody $discover)) $false 'ci/test_gate.py' 'M36: unittest discover targets must be tiered HIGH'
    Assert-Gate (New-GateRepo '{"version":1,"high":["ci/**"],"low":[]}' @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody $discover)) $true '' 'M36: HIGH-tiered unittest discover targets must pass'
    # Code review: path-qualified interpreters, Windows-spelled and quoted targets, a cd before a
    # root-level name, and shell redirections.
    $policyCi = '{"version":1,"high":["ci/**"],"low":[]}'
    Assert-Gate (New-GateRepo $policyNone @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: .venv/bin/python -m unittest discover -s ci`n")) $false 'ci/test_gate.py' 'M36: a path-qualified interpreter must still be read'
    Assert-Gate (New-GateRepo $policyNone @('ci/gate.py') (New-GateYaml 'exit 1' -buildBody "      - shell: pwsh`n        run: python .\ci\gate.py`n")) $false 'ci/gate.py' 'M36: a Windows-spelled target must keep its separators'
    Assert-Gate (New-GateRepo $policyNone @('gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: bash -c `"python3 gate.py`"`n")) $false 'gate.py' 'M36: a target inside a quoted bash -c must be read'
    Assert-Gate (New-GateRepo $policyNone @('sub/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: |`n          cd sub`n          python3 gate.py`n")) $false 'directory change' 'M36: a cd before a root-level python target must be refused'
    Assert-Gate (New-GateRepo $policyCi @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m pytest ci 2>&1`n")) $true '' 'M36: a redirection must not be read as a pytest path'
    Assert-Gate (New-GateRepo $policyCi @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m unittest discover -s ci > out.txt`n")) $true '' 'M36: a redirection must not be read as the discover start directory'
    # Code review round 2: a quoted interpreter path, a workspace-rooted target, an unsupported
    # working directory, a bash-escaped space, a trailing comment, and a redirection attached to the target.
    Assert-Gate (New-GateRepo $policyNone @('gate.py') (New-GateYaml 'exit 1' -buildBody "      - shell: pwsh`n        run: '& `"/opt/Python 3/bin/python`" gate.py'`n")) $false 'gate.py' 'M36: a quoted interpreter path must still be read'
    Assert-Gate (New-GateRepo $policyNone @('gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 `"`$GITHUB_WORKSPACE/gate.py`"`n")) $false 'gate.py' 'M36: a workspace-rooted target must resolve at the root'
    Assert-Gate (New-GateRepo $policyNone @('sub/gate.py') (New-GateYaml 'exit 1' -buildBody "      - working-directory: `${{ matrix.path }}`n        run: python3 gate.py`n")) $false 'working-directory expression' 'M36: an unsupported working directory must travel with an interpreter reference'
    Assert-Gate (New-GateRepo $policyCi @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: |`n          python3 -m pytest ci # run tests`n")) $true '' 'M36: a shell comment must not be read as pytest paths'
    Assert-Gate (New-GateRepo $policyNone @('gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 gate.py>out.txt`n")) $false 'gate.py' 'M36: a redirection attached to the target must be split off'
    # Code review: a Windows trailing separator before an option is not a bash escaped space.
    Assert-Gate (New-GateRepo $policyCi @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody "      - shell: pwsh`n        run: python -m pytest ci\ -q`n")) $true '' 'M36: ci\ -q must not join into one path'
    # Code review round 3: a python target behind npm run, a comment inside a package script, and a
    # workspace-rooted target under a working directory.
    $npmPython = @{ 'package.json' = '{"scripts":{"gate":"python3 gate.py"}}'; 'gate.py' = '# probe' }
    Assert-Gate (New-GateFilesRepo $npmPython $policyNone (New-GateYaml 'exit 1' -buildBody "      - run: npm run gate`n")) $false 'gate.py' 'M36: a python target behind npm run must be tiered HIGH'
    $npmComment = @{ 'package.json' = '{"scripts":{"gate":"node x.js # python3 -m pytest ci"}}'; 'ci/test_gate.py' = '# probe' }
    Assert-Gate (New-GateFilesRepo $npmComment $policyNone (New-GateYaml 'exit 1' -buildBody "      - run: npm run gate`n")) $false 'ci/test_gate\.py' 'word rule: a commented-out pytest command in a package script is still read'
    $rootedFiles = @{ 'gate.py' = '# probe'; 'sub/gate.py' = '# probe' }
    Assert-Gate (New-GateFilesRepo $rootedFiles '{"version":1,"high":[".github/workflows/ci.yml","gate.py"],"low":[]}' (New-GateYaml 'exit 1' -buildBody "      - working-directory: sub`n        run: python3 `"`$GITHUB_WORKSPACE/gate.py`"`n")) $true '' 'M36: a workspace-rooted target must not also resolve under working-directory'
    # Code review: unittest's -k value is a filter, not a start directory or a test name.
    Assert-Gate (New-GateRepo '{"version":1,"high":["ci/**"],"low":[]}' @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m unittest discover -s ci -k smoke`n")) $true '' 'M36: discover -k must not be read as the start directory'
    Assert-Gate (New-GateRepo '{"version":1,"high":["ci/**"],"low":[]}' @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m unittest -k smoke ci.test_gate`n")) $true '' 'M36: unittest -k must not be read as a test name'
    Assert-Gate (New-GateRepo $policyNone @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m pytest ci -q`n")) $false 'ci/test_gate.py' 'M36: pytest directory targets must be tiered HIGH'
    Assert-Gate (New-GateRepo $policyNone @('gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 gate.py`n")) $false 'gate.py' 'M36: a root-level python script must be tiered HIGH'
    Assert-Gate (New-GateRepo $policyNone @('ci/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m ci.gate`n")) $false 'ci/gate.py' 'M36: a repo-local -m module must be tiered HIGH'
    Assert-Gate (New-GateRepo $policyNone @('other.txt') (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m pip install --user pyyaml`n")) $true '' 'M36: an installed tool module must pass'
    Assert-Gate (New-GateRepo $policyNone @('ci/test_gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: echo `"python3 -m unittest discover -s missing`"`n")) $true '' 'word rule: a test runner naming no existing directory asserts nothing'

    # R-D L2: pwsh's sl / chdir aliases are directory changes.
    Assert-Gate (New-GateRepo $policyScripts @('scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: |`n          sl sub`n          python3 scripts/gate.py`n")) $false 'directory change' 'R-D L2: `sl` must be detected as a directory change'

    # ── Gate-coverage hardening from an adversarial review. Each case states the
    # invariant it pins; every fixture was run against the unfixed checker first and reproduced.

    # A comment ends at the newline, so a trailing backslash in one continues nothing and a quote in
    # one opens nothing. The checker folds continuations and masks quotes before it drops comments,
    # so a hidden `exit 0` could read as inert comment text. Such a comment is refused.
    Assert-Gate (Invoke-Gate (New-GateYaml "echo `"upstream failed`" # see logs \`nexit 0`nexit 1")) $false 'ends in a backslash' 'a comment ending in a backslash must not hide a following exit 0'
    Assert-Gate (Invoke-Gate (New-GateYaml "echo upstream failed # it's the logs`nexit 0`nexit 1")) $false 'ends in a backslash' 'a quote inside a comment must be refused'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1 # keep the message greppable')) $true '' 'an ordinary trailing comment must still pass'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1 # see the logs \' -shell 'pwsh')) $false 'ends in a backslash' 'the same refusal holds under an explicit pwsh shell'

    # PowerShell closes a string at a typographic quote; an ASCII-only reading does not.
    $curly = [string][char]0x201C
    Assert-Gate (Invoke-Gate (New-GateYaml "Write-Host `"upstream$curly; exit 0; ${curly}failed`"`nexit 1" -shell 'pwsh')) $false 'typographic quote' 'a typographic quote in a gate body must be refused'

    # GitHub compares strings case-insensitively, so a capitalised outcome is a correct gate.
    $capitalised = (New-GateYaml 'exit 1') -replace "'failure'", "'Failure'" -replace "'cancelled'", "'Cancelled'"
    Assert-Gate (Invoke-Gate $capitalised) $true '' 'contains(needs.*.result, ''Failure'') must be accepted'

    # A step's keys start at the first non-space after its dash, however many spaces that is.
    $widerDash = (New-GateYaml 'exit 1') -replace '      - if: ', '      -   if: ' -replace "`n        run: \|`n          exit 1", "`n          run: |`n            exit 1"
    Assert-Gate (Invoke-Gate $widerDash) $true '' 'a step written `-   if:` must be read'

    # Word rule: a cd word in a comment counts like any other. In a literal block so the scan
    # receives the comment: an inline `run:` scalar has it stripped by the YAML reader.
    Assert-Gate (New-GateRepo $policyScripts @('scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: |`n          python3 scripts/gate.py # ; cd sub`n")) $false 'directory change' 'word rule: a directory change spelled only in a comment is refused'
    Assert-Gate (New-GateRepo $policyScripts @('scripts/gate.py') (New-GateYaml 'exit 1' -buildBody "      - run: |`n          cd sub # real`n          python3 scripts/gate.py`n")) $false 'directory change' 'a real directory change followed by a comment must still be refused'

    # GITHUB_PATH can put a fake shell ahead of the real one. The write sits in an EARLIER step of the
    # gate job, the only place it can take effect (a GITHUB_PATH update is visible to later steps), and
    # the refusal must name that token, not just any start-up override.
    $pathWrite = (New-GateYaml 'exit 1') -replace "    steps:`n      - if: ", "    steps:`n      - run: echo `"`$PWD/.x`" >> `"`$GITHUB_PATH`"`n      - if: "
    Assert-Gate (Invoke-Gate $pathWrite) $false 'GITHUB_PATH can neutralise' 'a GITHUB_PATH write in an earlier gate-job step must be refused'

    # A dash that carries only a comment puts the step's keys on the following lines.
    $dashComment = (New-GateYaml 'exit 1') -replace "      - if: ", "      -  # aggregate`n        if: "
    Assert-Gate (Invoke-Gate $dashComment) $true '' 'a step opened by a comment-only dash must still be read'
    # The keys after a comment-only dash may sit deeper than two columns in.
    $dashDeep = (New-GateYaml 'exit 1') -replace "      - if: ", "      -  # aggregate`n         if: " -replace "`n        run: \|`n          exit 1", "`n         run: |`n           exit 1"
    Assert-Gate (Invoke-Gate $dashDeep) $true '' 'keys deeper than two columns after a comment-only dash must still be read'

    # Gate scripts run by bash, sh, pwsh and node are required HIGH like Python ones, at the root or
    # outside scripts/; an argument that is not a committed script of that interpreter adds nothing.
    foreach ($case in @(
        @{ Cmd = 'bash ./gate.sh'; Path = 'gate.sh' },
        @{ Cmd = 'bash ci/gate.sh'; Path = 'ci/gate.sh' },
        @{ Cmd = 'pwsh -NoProfile -File gate.ps1'; Path = 'gate.ps1' },
        @{ Cmd = 'node gate.mjs'; Path = 'gate.mjs' })) {
        Assert-Gate (New-GateRepo $policyNone @($case.Path) (New-GateYaml 'exit 1' -buildBody "      - run: $($case.Cmd)`n")) $false ([regex]::Escape($case.Path)) "a gate script run by '$($case.Cmd)' must be required HIGH"
    }
    Assert-Gate (New-GateRepo '{"version":1,"high":[".github/workflows/ci.yml","gate.sh"],"low":[]}' @('gate.sh') (New-GateYaml 'exit 1' -buildBody "      - run: bash ./gate.sh`n")) $true '' 'a root-level shell gate script named in the high list must pass'
    Assert-Gate (New-GateRepo $policyNone @('gate.sh') (New-GateYaml 'exit 1' -buildBody "      - run: bash --version`n")) $true '' 'an interpreter flag is not a script'
    Assert-Gate (New-GateRepo $policyNone @('gate.sh') (New-GateYaml 'exit 1' -buildBody "      - run: bash -c `"echo hi`"`n")) $true '' 'inline code is not a script'
    Assert-Gate (New-GateRepo $policyNone @('gate.sh') (New-GateYaml 'exit 1' -buildBody "      - run: bash -s gate.sh`n")) $false 'gate\.sh' 'word rule: a script named as an argument to bash -s is still required HIGH'
    Assert-Gate (New-GateRepo $policyNone @('gate.sh') (New-GateYaml 'exit 1' -buildBody "      - run: bash -eo pipefail gate.sh`n")) $false 'gate\.sh' 'a grouped -eo takes pipefail as its option, so gate.sh is still the script'
    # After a directory change the script is resolved from there, which nothing here can verify.
    Assert-Gate (New-GateRepo $policyNone @('sub/gate.sh') (New-GateYaml 'exit 1' -buildBody "      - run: |`n          cd sub`n          bash gate.sh`n")) $false 'directory change' 'a shell gate script run after a directory change must be refused, as a Python one is'

    # C1-F2: a glob target names every file it matches, not the literal text of the glob.
    $globFiles = @{ 'scripts/a.test.mjs' = '// probe'; 'scripts/b.test.mjs' = '// probe'; 'scripts/readme.md' = 'x' }
    Assert-Gate (New-GateFilesRepo $globFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: node --test scripts/*.test.mjs`n")) $false 'scripts/a\.test\.mjs' 'C1-F2: a node --test glob must require each matching test file HIGH'
    Assert-Gate (New-GateFilesRepo $globFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: node --test scripts/*.test.mjs`n")) $false 'scripts/b\.test\.mjs' 'C1-F2: every file the glob matches is named, not only the first'
    Assert-Gate (New-GateFilesRepo $globFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: node --test scripts/*`n")) $false 'scripts/a\.test\.mjs' 'C1-F2 (Gitar): a glob ending in * is judged on the files it matches, not on its text'
    Assert-Gate (New-GateFilesRepo $globFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: node --test scripts/*.{mjs,js}`n")) $false 'scripts/b\.test\.mjs' 'C1-F2 (Gitar): shell braces are expanded'
    # a brace group with no comma is literal, a symlink alias keeps its spelling, and a glob expands even beside a file literally named like it.
    $globEdgeFiles = @{ 'ci/{smoke}/a.mjs' = '// probe'; 'ci/a.mjs' = '// probe'; 'ci/b.mjs' = '// probe'; 'ci/[ab].mjs' = '// probe' }
    Assert-Gate (New-GateFilesRepo $globEdgeFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: node --test ci/{smoke}/*.mjs`n")) $false 'ci/\{smoke\}/a\.mjs' 'braces without a comma are literal'
    Assert-Gate (New-GateFilesRepo $globEdgeFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: node --test ci/[ab].mjs`n")) $false 'ci/b\.mjs' 'the glob is expanded although ci/[ab].mjs exists literally'
    # an ANSI-C string keeps an escaped quote, so the command after it is not a comment.
    $ansiBody = 'label=$''can\''t # note''; python3 scripts/gate.py'
    Assert-Gate (New-GateFilesRepo @{ 'scripts/gate.py' = 'x = 1' } $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - shell: bash`n        run: |`n          $ansiBody`n")) $false 'not tiered HIGH' 'a command after an ANSI-C string with an escaped quote must still be required HIGH'
    $ansiEcho = 'echo $''can\''t''; bash scripts/gate.sh'
    Assert-Gate (New-GateFilesRepo @{ 'scripts/gate.sh' = 'exit 0' } $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - shell: bash`n        run: |`n          $ansiEcho`n")) $false 'not tiered HIGH' 'printed_only must not read an echo before an ANSI-C string as hiding the script after it'
    Assert-Gate (New-GateFilesRepo $globFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: node --test scripts/*.nomatch.mjs`n")) $true '' 'C1-F2: a glob that matches no committed file names nothing'
    Assert-Gate (New-GateFilesRepo $globFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: node --test ../*.test.mjs`n")) $true '' 'C1-F2: a glob that leaves the checkout names nothing'

    # YAML folds a plain multi-line value into one; a line scan reads its first line as the whole.
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "    if: always\(\)`n    needs", "    if: always()`n      && false`n    needs")) $false 'plain multi-line' 'a continued gate-job if: must be refused'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1' -shell 'bash') -replace "shell: bash`n", "shell: bash`n          -n {0}`n")) $false 'plain multi-line' 'a continued shell: must be refused'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'false' -shell 'bash') -replace "run: \|`n          false", "run: false`n          || true")) $false 'plain multi-line' 'a continued run: must be refused'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "'failure'\) \|\| ", "'failure') ||`n          ")) $false 'plain multi-line' 'a wrapped plain if: is refused with a message naming the cause'

    # A step that is an alias carries no run:/uses: line for a scan to examine, wherever its anchor is.
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildBody "      - &probe`n        run: echo build`n      - *probe`n")) $false 'alias of another step' 'an aliased step must be refused'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -buildExtra "    strategy:`n      matrix:`n        include:`n          - &probe`n            run: echo build`n" -buildBody "      - *probe`n")) $false 'alias of another step' 'a step aliased to an anchor in matrix data must be refused'

    # A local composite action's steps are held to the feeder-step rules.
    $composite = "name: q`nruns:`n  using: composite`n  steps:`n    - run: exit 1`n      shell: bash`n"
    $uses = "      - uses: ./.github/actions/quality`n"
    $policyActions = '{"version":1,"high":[".github/**"],"low":[]}'
    Assert-Gate (New-GateFilesRepo @{ '.github/actions/quality/action.yml' = $composite + "      continue-on-error: true`n" } $policyActions (New-GateYaml 'exit 1' -buildBody $uses)) $false 'local action' 'a composite step that swallows its failure must be refused'
    Assert-Gate (New-GateFilesRepo @{ '.github/actions/quality/action.yml' = $composite + "      if: false`n" } $policyActions (New-GateYaml 'exit 1' -buildBody $uses)) $false 'always-skipped' 'a composite step that never runs must be refused'
    Assert-Gate (New-GateFilesRepo @{ '.github/actions/quality/action.yml' = $composite } $policyActions (New-GateYaml 'exit 1' -buildBody $uses)) $true '' 'a plain composite step must pass'
    Assert-Gate (New-GateFilesRepo @{ '.github/actions/quality/action.yml' = $composite + "      if: `${{ !1 == 2 }}`n" } $policyActions (New-GateYaml 'exit 1' -buildBody $uses)) $false 'precedence readings disagree' 'a composite step whose if: negates a literal is ambiguous and must be refused, as on a feeder step'

    # A multi-line quoted value must not supply a fake step if: that the real one then overrides. The
    # closing quote sits on its own line, so the fake condition line is clean: only excluding the
    # quoted continuation lines keeps it from being credited.
    $fakeIf = "jobs:`n  build:`n    runs-on: ubuntu-latest`n    steps:`n      - run: echo build`n  ci-gate:`n    if: always()`n    needs: [build]`n    runs-on: ubuntu-latest`n    steps:`n      - name: `"first`n        if: $gateIf`n        `"`n        if: false`n        run: exit 1`n"
    Assert-Gate (Invoke-Gate $fakeIf) $false 'no step whose' 'a quoted continuation line must not be credited as the step if:'

    # Reusable workflows are followed more than one level down, and a feeder's local composite is
    # followed inside them: the deepest job is unconditional, so the refusal can only come from the
    # composite step's own `if: false`.
    $nestedCi = "jobs:`n  a:`n    uses: ./.github/workflows/a.yml`n  ci-gate:`n    if: always()`n    needs: [a]`n    runs-on: ubuntu-latest`n    steps:`n      - if: $gateIf`n        run: exit 1`n"
    $nestedFiles = @{
        '.github/workflows/a.yml' = "on: workflow_call`njobs:`n  b:`n    uses: ./.github/workflows/b.yml`n"
        '.github/workflows/b.yml' = "on: workflow_call`njobs:`n  x:`n    runs-on: ubuntu-latest`n    steps:`n      - uses: ./.github/actions/quality`n"
        '.github/actions/quality/action.yml' = $composite + "      if: false`n"
    }
    Assert-Gate (New-GateFilesRepo $nestedFiles $policyActions $nestedCi) $false 'always-skipped' 'a composite step two reusable-workflow levels down must be held to the feeder-step rules'

    # consumer review 20261119T121117Z, shell-lexer escapes. Each refused body ran as a
    # step that exits ZERO while the checker vouched for it (red on the pre-fix asset).
    $f1Body = 'exit 2\5\6'
    Assert-Gate (Invoke-Gate (New-GateYaml $f1Body -shell bash)) $false 'not a recognised failing form' 'C1-F1: a backslash in an exit argument is bash `exit 256`, status 0'
    $f3Body = "echo `$'\'';  exit 0 #'`nexit 1"
    Assert-Gate (Invoke-Gate (New-GateYaml $f3Body -shell bash)) $false 'not a recognised failing form' 'C1-F3: an ANSI-C `$''..''` string ends at a different quote than the masker assumes'
    Assert-Gate (Invoke-Gate (New-GateYaml 'echo "`echo done`"; exit 1' -shell bash)) $false 'not a recognised failing form' 'C1-F3: a backtick is command substitution under bash'
    $f4Yaml = (New-GateYaml 'exit 1' -shell pwsh) -replace '(?s)run: \|.*$', ('run: "Write-Host ''x''\fexit 1"' + "`n")
    Assert-Gate (Invoke-Gate $f4Yaml) $false 'only inert Write-Host' 'C1-F4: a form feed is not a pwsh line break; the exit sits inside the message line'
    $cx2Body = "echo `"`n# `"; exit 0; echo `"`n`"`nexit 1"
    Assert-Gate (Invoke-Gate (New-GateYaml $cx2Body -shell bash)) $false '' 'C1-CX2: a # line inside a multi-line quoted string is body text, not a comment'
    # C1-CX6: the word `exit` inside a message is not an exit, so this must NOT be refused.
    Assert-Gate (Invoke-Gate (New-GateYaml 'echo "please do not exit early" >&2 && exit 1' -shell bash)) $true '' 'C1-CX6: exit inside a quoted message must not trip the exit-argument guard'
    Assert-Gate (Invoke-Gate (New-GateYaml 'exit 1' -shell bash)) $true '' 'control: a plain exit 1 still passes'

    # Same review, structural readers. Unless marked "false red", each refused or required-HIGH
    # shape exited 0 on the pre-fix asset.
    $lineSeparator = [string][char]0x2028
    Assert-Gate (Invoke-Gate ("name: `"a${lineSeparator}b`"`n" + (New-GateYaml 'exit 1'))) $false 'line separator' 'C1-F5: PyYAML counts U+2028 as a line break and the line readers do not'
    $runKey = '(?m)^        run: \|'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 0') -replace $runKey, "        name: `"first`n        run: exit 1`n        `"`n        run: |")) $false 'not a recognised failing form' 'C1-F6: a run-shaped line inside a quoted name must not stand in for the real run'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace $runKey, "        name: `"first`n        continue-on-error: true`n        `"`n        run: |")) $true '' 'C1-F6 (false red): continue-on-error text inside a quoted name is not the key'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "    if: always\(\)`n    needs", "    name: `"gate`n    if: always()`n    `"`n    if: github.event_name == 'push'`n    needs")) $false 'must carry' 'C1-F6: an if-shaped line inside a quoted job name must not stand in for the job if'
    $npmFiles = @{ 'frontend/package.json' = '{"scripts":{"gate":"node scripts/check.mjs"}}'; 'frontend/scripts/check.mjs' = '// probe' }
    Assert-Gate (New-GateFilesRepo $npmFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: cd frontend && npm run gate`n")) $false 'directory change' 'C1-F7: cd then npm run resolves a package.json no working-directory names'
    Assert-Gate (New-GateFilesRepo $npmFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: cd frontend && npm ci`n")) $false 'directory change' 'word rule: npm ci runs install hooks, so cd then npm ci is refused too'
    $aliasJob = (New-GateYaml 'exit 1') -replace "  build:`n", "  build:`n    &template`n" -replace '  ci-gate:', "  twin:`n    *template`n  ci-gate:" -replace 'needs: \[build\]', 'needs: [build, twin]'
    Assert-Gate (Invoke-Gate $aliasJob) $false 'alias of another job' 'C1-F13: a job written as an alias on the line after its key reads as an empty job'
    $shFiles = @{ 'scripts/gate.sh' = 'exit 0' }
    $pyFilesEarly = @{ 'scripts/gate.py' = 'x = 1' }
    Assert-Gate (New-GateFilesRepo $shFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo starting`n          scripts/gate.sh`n")) $false 'not tiered HIGH' 'C1-F14: an echo on the line above does not print the script below it'
    Assert-Gate (New-GateFilesRepo $shFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo see scripts/gate.sh`n")) $false 'not tiered HIGH' 'word rule: a script named on an echo line is required HIGH'
    Assert-Gate (New-GateFilesRepo $shFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo `"see`n          scripts/gate.sh`"`n")) $false 'not tiered HIGH' 'word rule: a script inside a multi-line echo string is required HIGH'
    # A backslash continues a line under bash only. With no shell key the body may run under
    # pwsh, where the second line RUNS the script, so the reference is required HIGH
    # (code review; `main` required it too).
    Assert-Gate (New-GateFilesRepo $shFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo see \`n          scripts/gate.sh`n")) $false 'not tiered HIGH' 'C1-F14: a backslash is not a pwsh continuation, so the script on the next line may run'
    Assert-Gate (New-GateFilesRepo $pyFilesEarly $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - shell: pwsh`n        run: |`n          Write-Host `"`n          # `"`n          python3 scripts/gate.py`n")) $false 'not tiered HIGH' 'a # line that closes a multi-line string must not be dropped from a feeder body'
    Assert-Gate (New-GateFilesRepo $pyFilesEarly $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo `"x`n          # y`"; python3 scripts/gate.py`n")) $false 'not tiered HIGH' 'a # inside a string opened on the line above is not a comment'
    $policyWorkflowsAndScripts = '{"version":1,"high":[".github/workflows/**","scripts/**"],"low":[]}'
    Assert-Gate (New-GateFilesRepo @{ 'scripts/gate.py' = 'x = 1' } $policyWorkflowsAndScripts (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo x`n          `"cd sub; python3 scripts/gate.py`"`n")) $true '' 'command position: a line opening with a quoted cd is not a directory change (stated limit)'
    Assert-Gate (Invoke-Gate ((New-GateYaml 'exit 1') -replace "        run: \|`n          exit 1", "        run: exit 1`n        run: exit 0")) $false 'duplicate key' 'C1-F15: a repeated run key must be refused, whichever one the runner honours'
    $reuseCaller = "jobs:`n  build:`n    uses: ./.github/workflows/reuse.yml`n  ci-gate:`n    if: always()`n    needs: [build]`n    runs-on: ubuntu-latest`n    steps:`n      - if: $gateIf`n        run: exit 1`n"
    $phantomCallee = "on: workflow_call`njobs:`n  inner:`n    runs-on: ubuntu-latest`n    env:`n      NOTE: |`n        run: python3 scripts/gate.py`n    steps:`n      - run: echo hi`n"
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $phantomCallee; 'scripts/gate.py' = 'x = 1' } $policyWorkflows $reuseCaller) $true '' 'C1-F18 (false red): run-shaped text inside a callee env block scalar is not a step'
    # Built with [char]92 so the escape is a backslash followed by `u0061` in the YAML, whatever
    # wrote this file: a literal `a` here makes all four cases pass without any decoding.
    $escapedRun = '"python3 scripts/g' + [char]92 + 'u0061te.py"'
    if ($escapedRun -notmatch 'g\\u0061te') { throw 'C1-CX1 fixture must carry a YAML escape, not the decoded letter' }
    $pyFiles = @{ 'scripts/gate.py' = 'x = 1' }
    Assert-Gate (New-GateFilesRepo $pyFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: $escapedRun`n")) $false 'not tiered HIGH' 'C1-CX1: a YAML escape in a quoted run value must be decoded before tiering'
    Assert-Gate (New-GateFilesRepo $pyFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run:`n          $escapedRun`n")) $false 'not tiered HIGH' 'C1-CX1: the same value written on the line after the key'
    $escapedCallee = "on: workflow_call`njobs:`n  inner:`n    runs-on: ubuntu-latest`n    steps:`n      - run: $escapedRun`n"
    Assert-Gate (New-GateFilesRepo @{ '.github/workflows/reuse.yml' = $escapedCallee; 'scripts/gate.py' = 'x = 1' } $policyWorkflows $reuseCaller) $false 'not tiered HIGH' 'C1-CX1: the same value in a reusable workflow'
    # Same review, Lows. "false red" cases exited 1 on the pre-fix asset; the others exited 0.
    Assert-Gate (New-GateFilesRepo $pyFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - shell: pwsh`n        run: |`n          Write-Host `".\out\`"; python3 scripts/gate.py`n")) $false 'not tiered HIGH' 'C1-F8: a pwsh string ending in a backslash closes there; the script after it runs'
    Assert-Gate (New-GateFilesRepo @{ 'build/keep.txt' = 'x' } $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: python -m build`n")) $true '' 'C1-F10 (false red): a build/ directory with no Python is not the module python -m build runs'
    Assert-Gate (Invoke-Gate (New-GateYaml ('echo "Upstream results: ${{ join(needs.*.result, '', '') }}"' + "`nexit 1") -shell bash)) $false 'pass the value through `env:`' 'C1-F12: the refusal of a GitHub expression in a gate body must say where to put it'
    $npmRootFiles = @{ 'package.json' = '{"scripts":{"gate":"node scripts/check.mjs","test":"echo ok"}}'; 'scripts/check.mjs' = '// probe'; 'scripts/report.py' = 'x = 1' }
    Assert-Gate (New-GateFilesRepo $npmRootFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          ls # npm run gate`n")) $false 'scripts/check\.mjs' 'word rule: npm run inside a trailing comment is still followed'
    Assert-Gate (New-GateFilesRepo $npmRootFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          npm test # was scripts/report.py`n")) $false 'scripts/report\.py' 'word rule: a script named in a trailing comment is required HIGH'
    # A quote inside a real comment opens nothing; `main` required this script HIGH and so must this.
    Assert-Gate (New-GateFilesRepo $npmRootFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          # `"`n          echo `"#`"; npm run gate`n")) $false 'not tiered HIGH' 'a quote in a comment line must not hide the npm script run on the next line'
    Assert-Gate (New-GateFilesRepo $npmRootFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          # python3 scripts/report.py`n          echo hi`n")) $false 'scripts/report\.py' 'word rule: a whole-line comment naming a script is required HIGH'
    # Code review: a command substitution runs wherever it sits and its quotes nest,
    # so with one in the text nothing is read as a comment. Both exited 0 on the asset as first merged,
    # and both were required HIGH by the asset before it.
    $substitutionScript = @{ scripts = @{ gate = "# `"`nresult=`"# `$(python3 gate.py;)`"" } } | ConvertTo-Json -Compress
    Assert-Gate (New-GateFilesRepo @{ 'package.json' = $substitutionScript; 'gate.py' = 'x = 1' } $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: npm run gate`n")) $false 'not tiered HIGH' 'a quote in a package-script comment must not hide a script run by a substitution on the next line'
    Assert-Gate (New-GateFilesRepo $pyFiles $policyWorkflows (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo `"`$(echo `" # `"; python3 scripts/gate.py;)`"`n")) $false 'not tiered HIGH' 'a quoted hash inside a nested substitution must not comment out the script after it'
    # Code review: a substitution must not switch comment blanking off, or a quote in a comment hides the
    # `cd` between two of them. The body is read both ways and either reading's directory change counts.
    Assert-Gate (New-GateFilesRepo @{ 'scripts/gate.py' = 'x = 1'; 'sub/scripts/gate.py' = 'x = 1' } $policyWorkflowsAndScripts (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo `"`$(date)`"`n          # `"`n          cd sub`n          # `"`n          python3 scripts/gate.py`n")) $false 'directory change' 'comment quotes beside a substitution must not hide a directory change'
    # Code review: the `cd` is visible only in one reading and the script only in the other.
    Assert-Gate (New-GateFilesRepo @{ 'scripts/gate.py' = 'x = 1'; 'sub/scripts/gate.py' = 'x = 1' } $policyWorkflowsAndScripts (New-GateYaml 'exit 1' -buildBody "      - shell: bash`n        run: |`n          echo `"`$(date)`"`n          # `"`n          cd sub`n          # `"`n          echo `"`$(echo `" # `"; python3 scripts/gate.py;)`"`n")) $false 'directory change' 'a directory change in one reading applies to a script found in the other'
    Assert-Gate (Invoke-Gate (New-GateYaml ("echo @`"`n`" '`n`"@; exit 0 #'`nexit 1"))) $false 'not a recognised failing form' 'C1-CX3: a pwsh here-string ends at its terminator, so the body exits 0 on a Windows runner'
    if ((Get-Content -LiteralPath $script -Raw) -match '\.is_relative_to\(') {
        throw 'C1-CX5: Path.is_relative_to needs Python 3.9; use is_within so 3.8 keeps the fail-closed exit'
    }

    $escapedAction = "runs:`n  using: composite`n  steps:`n    - shell: bash`n      run: $escapedRun`n"
    Assert-Gate (New-GateFilesRepo @{ '.github/actions/a/action.yml' = $escapedAction; 'scripts/gate.py' = 'x = 1' } '{"version":1,"high":[".github/workflows/**",".github/actions/**"],"low":[]}' (New-GateYaml 'exit 1' -buildBody "      - uses: ./.github/actions/a`n")) $false 'not tiered HIGH' 'C1-CX1: the same value in a composite action'

    # ── Word rule: every word in a gated run body, or in a package script it runs, that names a
    # repository script must be HIGH. No interpreter tables; over-approximation is accepted.
    $wordPolicy = '{"version":1,"high":[".github/workflows/**"],"low":[]}'
    Assert-Gate (New-GateFilesRepo @{ 'tests/x.ps1' = '# probe' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - shell: pwsh`n        run: ./tests/x.ps1`n")) $false 'tests/x\.ps1' 'word rule: a script named outside the script roots is required HIGH'
    Assert-Gate (New-GateFilesRepo @{ 'vitest.config.ts' = 'export {}' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: vitest run --config vitest.config.ts`n")) $true '' 'word rule: a .ts file outside the script roots is not a script'
    Assert-Gate (New-GateFilesRepo @{ 'scripts/check.ts' = 'export {}' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: tsx scripts/check.ts`n")) $false 'scripts/check\.ts' 'word rule: a .ts file under a script root is a script'
    Assert-Gate (New-GateFilesRepo @{ 'ci/gate.sh' = 'exit 0' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: `$PWD/ci/gate.sh`n")) $false 'ci/gate\.sh' 'word rule: a prefixed spelling resolves through its path suffix'
    Assert-Gate (New-GateFilesRepo @{ 'ci/a.sh' = 'exit 0'; 'ci/b.sh' = 'exit 0' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: for f in ci/*.sh; do bash `"`$f`"; done`n")) $false 'ci/b\.sh' 'word rule: a glob word requires every script it matches'
    Assert-Gate (New-GateFilesRepo @{ 'scripts/checks/a.mjs' = '// probe'; 'scripts/checks/notes.md' = 'x' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: node --test scripts/checks`n")) $false 'scripts/checks/a\.mjs' 'word rule: a directory under a script root requires every script beneath it'
    $discoverResult = New-GateFilesRepo @{ 'ci/check_a.py' = 'x = 1'; 'ci/helper.py' = 'x = 1' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m unittest discover -s ci -p 'check_*.py'`n")
    Assert-Gate $discoverResult $false 'ci/check_a\.py' 'word rule: unittest discover -s requires the files its -p pattern matches'
    if ($discoverResult.Output -match 'ci/helper\.py') { throw "word rule: a discover -p pattern must exclude files it does not match:`n$($discoverResult.Output)" }
    Assert-Gate (New-GateFilesRepo @{ 'tests/unit/test_a.py' = 'x = 1'; 'tests/conftest.py' = 'x = 1'; 'conftest.py' = 'x = 1' } '{"version":1,"high":[".github/workflows/**","tests/unit/**","conftest.py"],"low":[]}' (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m pytest tests/unit`n")) $false 'tests/conftest\.py' 'word rule: pytest requires the conftest.py files on the target''s ancestor chain'
    Assert-Gate (New-GateFilesRepo @{ 'tools/__init__.py' = ''; 'tools/lint/__init__.py' = ''; 'tools/lint/check.py' = 'x = 1' } '{"version":1,"high":[".github/workflows/**","tools/lint/**"],"low":[]}' (New-GateYaml 'exit 1' -buildBody "      - run: python3 -m tools.lint.check`n")) $false 'tools/__init__\.py' 'word rule: -m requires each __init__.py on the module''s package path'
    $hookFiles = @{ 'package.json' = '{"scripts":{"prelint":"node scripts/pre.mjs","lint":"npm run inner","postlint":"node scripts/post.mjs","inner":"node scripts/inner.mjs","unrelated":"node scripts/other.mjs"}}'; 'scripts/pre.mjs' = '//'; 'scripts/post.mjs' = '//'; 'scripts/inner.mjs' = '//'; 'scripts/other.mjs' = '//' }
    $hookResult = New-GateFilesRepo $hookFiles $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: npm run lint`n")
    foreach ($needle in 'scripts/pre\.mjs', 'scripts/post\.mjs', 'scripts/inner\.mjs') { Assert-Gate $hookResult $false $needle "word rule: npm run follows its pre/post hooks and nested npm run ($needle)" }
    if ($hookResult.Output -match 'scripts/other\.mjs') { throw "word rule: npm run must not follow a script it does not run:`n$($hookResult.Output)" }
    Assert-Gate (New-GateFilesRepo @{ 'package.json' = '{"scripts":{"prepare":"node scripts/prepare.mjs"}}'; 'scripts/prepare.mjs' = '//' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: npm ci`n")) $false 'scripts/prepare\.mjs' 'word rule: npm ci follows the prepare hook'
    Assert-Gate (New-GateFilesRepo @{ 'package.json' = '{"scripts":{"lint":"node scripts/lint.mjs","other":"node scripts/other.mjs"}}'; 'scripts/lint.mjs' = '//'; 'scripts/other.mjs' = '//' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: pnpm lint`n")) $false 'scripts/other\.mjs' 'word rule: an unrecognised package-manager spelling puts every script in play'
    Assert-Gate (New-GateFilesRepo @{ 'package.json' = '{"scripts":{"lint":"echo root"}}'; 'web/package.json' = '{"scripts":{"lint":"node scripts/web.mjs"}}'; 'web/scripts/web.mjs' = '//' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: npm run lint --workspaces`n")) $false 'web/scripts/web\.mjs' 'word rule: a workspace flag puts every package.json in play'
    Assert-Gate (New-GateFilesRepo @{ 'ci/check.py' = 'x = 1' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo run ci/check.py later # ci/check.py`n")) $false 'ci/check\.py' 'word rule: a script named in an echo or comment is required HIGH'
    Assert-Gate (New-GateFilesRepo @{ 'ci/other.py' = 'x = 1' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: python3 ci/missing.py`n")) $true '' 'word rule: a name that resolves to no file asserts nothing'
    Assert-Gate (New-GateFilesRepo @{ 'ci/gate.sh' = 'exit 0' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: |`n          pushd ci`n          bash gate.sh`n")) $false 'directory change' 'word rule: a directory change before a script-shaped word is refused'
    Assert-Gate (New-GateFilesRepo @{ 'package.json' = '{"scripts":{"ci":"echo ok"}}' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: |`n          echo `"running CD gate`"`n          npm ci`n")) $true '' 'command position: a CD word inside a message beside npm ci is not a directory change'
    Assert-Gate (New-GateFilesRepo @{ 'package.json' = '{"scripts":{"gate":"cd sub && node scripts/x.mjs"}}'; 'sub/scripts/x.mjs' = '//' } $wordPolicy (New-GateYaml 'exit 1' -buildBody "      - run: npm run gate`n")) $false 'directory change.*use working-directory' 'word rule: a directory change inside a followed package script is refused'

    # consumer c02-R9: a stale third positional argument is a usage error, not a silent pass.
    $extraArgWorkflow = Join-Path $root 'extra-arg.yml'
    (New-GateYaml 'exit 1') | Set-Content -LiteralPath $extraArgWorkflow -Encoding utf8
    $extraArgOutput = & $python.Source -S $script $extraArgWorkflow ci-gate stale-topology.json 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0 -or $extraArgOutput -notmatch 'usage:') { throw "consumer c02-R9: a third positional argument must be a usage error:`n$extraArgOutput" }

    # consumer c02-R10: the checker's own comment shows the house skeleton WITH its status override.
    if ((Get-Content -LiteralPath $script -Raw) -notmatch [regex]::Escape("if: always() && (contains(needs.*.result, 'failure') || ...)   <- the actual gate")) {
        throw 'consumer c02-R10: the house-skeleton comment in assert_gate_coverage.py must show the always() && (...) shape the checker accepts'
    }

    'assert_gate_coverage.py OK - quoted keys, sequence forms, fail-closed parsing, conditional feeders, the gate''s own always()/aggregation semantics, cancellation coverage, and gate scripts tiered HIGH'
}
finally {
    $env:GATE_EXEMPT = $oldExempt
    $env:GATE_CONDITIONAL_EXEMPT = $oldConditionalExempt
    $env:GATE_FILE_EXEMPT = $oldFileExempt
    $env:GATE_STEP_EXEMPT = $oldStepExempt
    $env:GATE_STEP_IF_EXEMPT = $oldStepIfExempt
    if ($root.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
