# Review policy contract

## Contents

- [`.gitignore` — keep the review policy addable](#gitignore--keep-the-review-policy-addable)
- [`review-policy-guard.yml` — the control plane must not delete itself](#review-policy-guardyml--the-control-plane-must-not-delete-itself)
- [Workflow hygiene, asserted rather than reviewed](#workflow-hygiene-asserted-rather-than-reviewed)
- [PR review policy — `.claude/review-policy.json` + `.coderabbit.yaml`](#pr-review-policy--claudereview-policyjson--coderabbityaml)
- [`.claude/review-policy.json`](#claudereview-policyjson)
- [The cost envelope binds everywhere; the executable check does not](#the-cost-envelope-binds-everywhere-the-executable-check-does-not)
- [Rolling this contract out across the estate](#rolling-this-contract-out-across-the-estate)
- [`.coderabbit.yaml`](#coderabbityaml)


Read this reference for `.gitignore`, review-policy guard, risk tiering, or CodeRabbit spend controls.

## `.gitignore` — keep the review policy addable

Ignore Claude's local scratch with a file glob, not a directory exclusion. Git cannot
re-include a file whose parent directory is excluded:

```gitignore
.claude/*
!.claude/review-policy.json
```

Verify addability rather than trusting the text:

```text
git add --dry-run .claude/review-policy.json
```

Success means the policy is addable. If it fails as ignored, then run
`git check-ignore -v .claude/review-policy.json` to identify the rule. Do not use verbose
`check-ignore` as the pass/fail test: for an untracked but re-included file it can print the
matching `!` rule even though the file is addable.

Agent tooling writes per-machine state into the repo it is pointed at, and every such
directory belongs in `.gitignore` or it surfaces as untracked work in a status sweep:

```gitignore
.semgrep/
```

`semgrep-guardian` writes `.semgrep/guardian.yml` into whichever repo it scans. It is
local config, regenerated on demand, never project source. Ignore the whole directory —
`.semgrep/guardian.yml` alone leaves the cache behind.

## `review-policy-guard.yml` — the control plane must not delete itself

`git add --dry-run` above verifies addability **once, at scaffold time**. The invariant
has to hold on every later commit too, because one `.gitignore` line re-excluding
`.claude/` makes the policy file vanish and silently reverts the whole repo to NORMAL —
and the PR making that change would be the last one reviewed properly.

**Copy the shipped asset; do not retype it from this page.**

```bash
mkdir -p .github/workflows
cp ~/.agents/skills/scaffold-ci/assets/review-policy-guard.yml .github/workflows/
```

The path is `~/.agents/skills/`, the canonical cross-CLI home — not any single runtime's
skills root, which would resolve only under that runtime.

The shipped asset also rejects an empty/invalid policy, a missing `high` array, and
dropped review-control paths. Copy it rather than reviving the obsolete inline guard;
the rollout incident is recorded in [provenance.md](provenance.md).

Two details worth knowing rather than rediscovering:

- `--no-index` on `git check-ignore` is load-bearing. Without it `check-ignore` consults
  the index and never reports a **tracked** file as ignored, so that check passes
  unconditionally and guards nothing.
- The workflow runs on pushes to mainline and pull requests targeting mainline. Branch
  pushes are omitted because the pull-request event already covers them.

Where this workflow exists, `.gitignore` is NORMAL — do not also tier it HIGH.

### Workflow hygiene, asserted rather than reviewed

These assertions replaced `.github/workflows/**` in the policy's `high` list on 2026-08-19
(rationale under *`.claude/review-policy.json`* below). They live in a second shipped asset,
invoked by the guard:

```bash
cp ~/.agents/skills/scaffold-ci/assets/assert_workflow_hygiene.py .github/scripts/
```

The checker parses workflow structure rather than grepping text; the failed grep rollout
and covered edge cases are recorded in [provenance.md](provenance.md).

The union also folds in what seven repos had each added locally and separately — container and
`services:` images (an image runs code exactly as an action does, including the
`services: {db: postgres}` shorthand that names the image as a bare string), `workflow_run`
alongside `pull_request_target`, refs inside a local composite action's own `action.yml`, bare
`sha256:` digests as a valid pin, and a notice when a workflow omits `permissions:` entirely.

An **opt-in** stricter mode is available: set `TRUSTED_THIRD_PARTY_ACTIONS` to a
space-separated `owner/repo` list and every third-party action must be named there as well as
pinned. It is off unless set, deliberately — the pin check validates a ref's *shape*, so the
allowlist is the only thing that catches a *new* third-party dependency, but defaulting it on
with any short list fails most repos in this estate, and a gate that reddens on adoption gets
reverted rather than fixed.

**The guard runs the checker on the runner image's system `python3`, which carries
PyYAML.** Never add `actions/setup-python` (its tool-cache interpreter has no PyYAML), and do
not swap in a private interpreter: a vendored-PyYAML virtual environment replaces the
canonical `run: python3 .github/scripts/assert_workflow_hygiene.py` line, so the drift sweep
reports the guard as drifted and `audit-ci` finds no hygiene step to run. This page used to
offer that as an opt-in, while the checker refused it, and the one consuming repository
that took it dropped it again. A guard may still ADD steps: a sanctioned local
superset (every canonical line kept, the copy's hash recorded in
`.github/canonical-assets.json`) passes both the sweep and `audit-ci`.

**Running the checker locally.** It refuses `pull_request_target` unless the workflow is
named in `PRIVILEGED_TRIGGER_NO_CHECKOUT`, and the guard sets that for `review-tier.yml`. Run
bare, it therefore fails on `review-tier.yml`. Pass the guard's value, from the repository root:

```bash
PRIVILEGED_TRIGGER_NO_CHECKOUT=review-tier.yml python3 .github/scripts/assert_workflow_hygiene.py
```

That is the guard's own input, not a weakening: the checker still fails an exempted workflow
that checks out code. `ci-workflow.md` has a recipe that runs any checker with its step's env.

**Repository-specific checks go in an extension, never in the checker.**
`assert_workflow_hygiene.py` ships verbatim, so a pasted-in check makes the copy diverge
forever (one consuming repository carried 560 such lines before it moved them out). Put them in
`.github/scripts/workflow_hygiene_extension.py` instead, defining `repository_violations()`
(returns `(file, message)` pairs) and/or `workflow_violations(path, document)` (returns
messages for one parsed workflow). The checker loads it only after its own checks are decided,
so an extension can add failures but cannot clear one, and an extension that fails to load,
raises or exits makes the run exit 2. The guard requires the file HIGH when it is tracked, so
list it in `.claude/review-policy.json` in the same PR that adds it.

The HIGH-list loops sit in their own step, `Policy-controlled paths must remain HIGH`
(`shell: bash`, `set -euo pipefail`), so a consumer's contract checker can pin that step's
whole body. Keep the name exact; scaffold-ci's tests fail if it disappears.

What is asserted:

- **Third-party actions must be pinned to a full 40-character commit SHA** — a hard failure.
  A tag is mutable: whoever owns the action can change what `@v4` resolves to after review.
- **Unpinned `actions/*` is reported, not failed.** Scoping matters here, and the scope came
  from measuring rather than taste. Across 28 estate repos there were **319 unpinned refs and
  only one fully pinned repo**, so a gate on all owners would have reddened 27 repos on their
  next PR — while **third-party unpinned was exactly zero**, making the narrower gate free to
  enforce immediately. `actions/*` is GitHub's own namespace, where a mutable tag means
  trusting GitHub, which every workflow already does by running on their runners. Flip it to
  a failure once a pinning sweep lands.
- **No `pull_request_target`, no `workflow_run`, no `permissions: write-all`** — hard
  failures, at workflow *and* job scope for the token, and all three were at zero occurrences
  estate-wide when introduced. Both triggers run in the base repository's context with its
  secrets and a write-scoped token while able to reach untrusted head code.
- **The checker fails closed.** An unparsable workflow, a document whose top level is not a
  mapping, a `.github/workflows` that does not exist, and a run that scanned nothing all exit
  non-zero rather than printing a pass. A document carrying both `on:` and the YAML-1.1
  boolean `True:` key is refused outright: which one GitHub honours depends on the parser, so
  a trigger could hide in the one the checker does not read.

**The job name `Review policy intact` is load-bearing.** It is a *required* status check on
mainline in nearly every estate repo, which is also what makes deleting this workflow safe to
leave un-reviewed: the required check simply never reports and the PR cannot merge. Renaming
the job silently detaches that requirement — the rule waits for a context that no longer
arrives — so rename it only alongside a deliberate ruleset update everywhere.

## PR review policy — `.claude/review-policy.json` + `.coderabbit.yaml`

Public repositories receive GitHub's free deterministic CodeQL and Code Quality coverage;
Code Quality is a separate paid product on private/internal repositories. The two AI reviewers are
separate products, and each is metered against one developer identity — which is why the repo
declares a risk policy instead of every PR getting identical ceremony:

- **CodeRabbit** meters reviews **per developer identity across every repo**, rolling 7-day
  window, degrading from 30 reviews/7d with no bypass once degraded. A review spent on a
  zero-risk PR is taken from the pool available to the next migration.
- **Gitar** has a monthly review allowance per PR author and does not publish the number. At
  the limit it replies "Monthly PR review limit reached for this author" with a reset date
  instead of reviewing (observed 2026-12-20, after 307 PRs opened from 1 to 19 December). It
  is **opt-in** (owner decision 2027-01-02): the organisation's *Automatic processing* setting
  is off, and a `Gitar review` comment starts a review. Its docs say that, once asked, "it
  follows later pushes and CI failures" on that PR.

Either vendor can run out mid-month, so neither is the routine reviewer. The routine control
is a **local review**: one review of the PR's diff, run on the author's machine before the
push. It spends no vendor allowance. The allocation (owner decision 2026-12-29):

| PR | Local review | CodeRabbit | Gitar |
|---|---|---|---|
| HIGH | required | required | not requested; one manual request if CodeRabbit is rate limited |
| NORMAL | required | not requested | requested once by the hook, best-effort |
| LOW | not required | not requested | not requested |
| Mechanical sync, under `review-override.ps1` | not required | not requested | not requested |

The `pr-review-gate.sh` / `pr-review-watch.sh` hooks enforce the three tier rows; they read the
tier from the repo's committed policy file. They apply the fourth row only while
`review-override.ps1` is set. Without it a mechanical sync is gated as its tier, and a sweep
the hook detects on its own (three PR creates within an hour) is kept off CodeRabbit and
Gitar, but still owes the local review.

Those hooks, `review-override.ps1` and the script that records a local review belong to the
author's own runtime configuration and are not published here. Without them, apply the table
by hand.

**Do not rely on the `gitar-skip` label to keep Gitar off a PR.** Gitar starts within seconds of
the PR opening. Measured 2027-01-02 over the 48 PRs labelled since 2026-12-29: it started on all
41 whose label landed 10 seconds or more after the open, and on 3 of the 7 labelled within 2
seconds. The setting is what keeps it off. The hook still adds the label where it requests
nothing, to keep a fallback review from repeating on later pushes. UNVERIFIED: the label does
that. Refuted if a labelled HIGH PR that had a fallback review gets another one after a push.

The gate never requires a Gitar verdict. A capacity notice, or no verdict within 15 minutes,
releases it with a coverage-gap notice, as a rate-limited CodeRabbit does. A blocking Gitar
review still holds the PR. Before 2026-12-29 Gitar was required at HIGH and NORMAL, and once
its allowance was exhausted each of those PRs waited 120 minutes for a verdict that was not
coming.

### `.claude/review-policy.json`

Copy `~/.agents/skills/scaffold-ci/assets/review-policy.example.json` and **edit it for this repo**. Rules:
any changed file matching `high` ⇒ HIGH; *every* changed file matching `low` ⇒ LOW;
anything else ⇒ NORMAL. Omitting the file is safe and means everything is NORMAL.

The asymmetry is deliberate — HIGH needs one match, LOW needs unanimity — because an
unrecognised path is unknown risk, and unknown risk is not low risk.

- **`high`** is broadly portable: migrations, `infra/**`, `**/*.bicep`,
  auth paths and money-ledger writes. Still trim it to globs the
  repo actually has.
- **`.github/workflows/**` is deliberately NOT HIGH, and must not be re-added.** Workflow
  hygiene is asserted mechanically; the measured review-budget rationale is in
  [provenance.md](provenance.md). `.github/dependabot.yml` is NORMAL, not HIGH (owner
  decision 2026-11-16): it changes monthly and costs almost nothing to review.
- **Dependency manifests do NOT belong in `high`** — not `package.json`,
  `package-lock.json`, `Directory.Packages.props`, `**/*.csproj`. **Reversed 2026-07-29**;
  this list used to include them on supply-chain grounds. Dependency PRs are now out of AI
  code review on both vendors, so classing a manifest HIGH demands a reviewer that can never
  run — coverage on paper, none in fact. Registry, SDK and analyzer config stays HIGH
  (`nuget.config`, `global.json`, `.npmrc`, `Directory.Build.props`): a bot does not edit
  those, and a change to one redirects where dependencies come from. The guard requires an
  exact entry for every tracked `.npmrc` at any depth, so list `web/.npmrc` as well as the
  root file; a glob does not satisfy it.
- **The review control plane must be HIGH in every repo** — `.claude/review-policy.json`
  itself and `.coderabbit.yaml`. Unlisted they classify as NORMAL, which means the
  single edit capable of disabling review across the repo would itself receive the
  lighter review.
- **So must the merge barrier** — `.github/workflows/ci.yml`, `.claude/ci-budget-approval.json`,
  `.github/workflows/review-policy-guard.yml`, `.github/workflows/review-tier.yml`,
  `.github/scripts/assert_gate_coverage.py`,
  `.github/scripts/assert_workflow_hygiene.py`.
  These are named paths, not a re-added broad workflow glob. Adjust `ci.yml` when
  the main workflow has another name; a HIGH path that does not exist protects nothing.
- **The canonical-asset manifest is HIGH wherever a repo has adopted the divergence gate** —
  `.github/canonical-assets.json` records which canonical-asset content the repo runs, and
  regenerating it is the act that makes a local divergence deliberate, so it is exactly the
  judgement HIGH exists for. It is deliberately NOT in the merge-barrier path list above:
  that list is mechanically derived and asserted estate-wide, and a required HIGH entry for
  a file a not-yet-adopted repo does not have would fail its guard for nothing. The rollout
  adds the entry per repo at adoption. The gate's verifier script needs no named entry here
  at all — it is a script a gated job runs, so the derived requirement below covers it (and
  the rollout adds it by name where a repo lists its scripts individually).
- **And so must any script the merge barrier RUNS — this one is derived, not listed.**
  A gated job executes the pull request's own checkout, so a checker it invokes decides
  what can merge exactly as the workflow does. The named-path list above cannot cover a
  checker one repository authored later: a hard-coded path would red every repository
  that does not have that file. So `assert_gate_coverage.py` derives the requirement
  instead, and fails when a derived script is not covered by a `high` glob. Nothing to
  maintain per repo: a gate script added years after scaffolding is covered the day it is
  wired in, and a repository that runs no repo-local scripts from a gated job is unaffected.

  **The derivation is a word rule.** Every word in a gated run body, or in a package script
  that body runs, that names a tracked repository script must be HIGH. There is no shell
  parser and no table of interpreter options.

  - A word is split on whitespace, quotes, backticks and `; | & ( ) < > = ,`. It is read
    from the repository root and from every working directory that applies to the body.
  - A script is a file ending `.ps1 .psm1 .py .sh .bash .mjs .cjs .js` anywhere, or `.ts`
    under a `scripts`, `build` or `tools` directory.
  - A prefixed spelling (`$PWD/ci/gate.sh`) falls back to its longest path suffix of two or
    more segments. `$GITHUB_WORKSPACE/` reads from the root only.
  - A glob word with a slash requires every script it matches. A directory word under a
    script root requires every script beneath it.
  - On a `unittest`, `pytest` or `py.test` line, a directory word requires the `.py` files
    beneath it, narrowed by a bare pattern word such as `test_*.py`. pytest also requires
    each `conftest.py` above a target.
  - `-m pkg.mod` requires `pkg/mod.py` or `pkg/mod/__main__.py`, and each `__init__.py` on
    the package path.
  - `npm run <name>` follows that script and its pre/post hooks. `npm test`, `start`,
    `stop` and `restart` follow their lifecycle script. `npm ci` and `npm install` follow
    `preinstall`, `install`, `postinstall` and `prepare`. Any other npm, npx, pnpm or yarn
    spelling puts every script of the package in play. A workspace or prefix option puts
    every tracked `package.json` in play.

  **It over-approximates.** A script named in a comment, an `echo` or an argument is
  required HIGH too. That is the accepted cost: more scripts required HIGH, never fewer.

  It is scoped to jobs the gate depends on, and to tracked files that exist. A script in a
  non-gated job cannot neuter the barrier, and a name that resolves to no file cannot be
  edited to neuter anything.

  A body, or a package script, that changes directory and names or may run a script is
  refused. Use `working-directory:`. A directory command (`cd`, `pushd`, `Set-Location` and
  their aliases) counts at command position only: at line start, after `; & | ( {` or a
  backtick, after a shell keyword there, or opening a `-c` string. Quotes and comments are
  not read, so `echo "a; cd b"` counts, while `echo "running CD gate"` does not. A quoted
  command string that only a pipe runs (`echo "cd x; ..." | bash`) is not detected.

  **Its limits.** A script reached only through a variable, a dynamic launch, or code a
  gate script itself imports is not derived. List such a script in `high` by hand.

  **Rolling the asset into a repo whose gate scripts are unlisted reds its next PR, so
  land both edits together.** `CI Gate` is a required check, and a red required check on an
  unrelated pull request is what gets a control reverted rather than fixed. Add the script
  paths (or a covering glob) to `.claude/review-policy.json` in the SAME commit that syncs
  the asset. Measured 2026-09-09 across 26 repos with both a workflow and a policy, six
  needed that paired edit. Check each consumer rather than relying on that dated sample.

  The glob matcher mirrors `glob_to_regex` in the `pr-review-policy` hook exactly
  (`**/` → `(.*/)?`, `**` → `.*`, `*` → `[^/]*`, `?` → `[^/]`), so a repository covering
  its checkers with `scripts/**` satisfies the check just as it satisfies the hook.
  Mirrored rather than approximated: a checker stricter than the hook reds a repository
  the hook already tiers HIGH, and a false RED on a required check is how a working
  control gets deleted to make CI green.

  Why it exists: one estate repo added `scripts/assert-coverage-floor.ps1` as a merge
  gate on 2026-08-24 and it sat outside both the policy and the guard until an adversarial
  review found it on 2026-09-08 — the **third** recurrence of this class in that repository,
  three weeks after the same hole was closed for the two Python checkers. Enumeration had
  already failed twice there; derivation is the fix.
- **`.gitignore` is deliberately NOT HIGH, and must not be re-added.** The guard asserts
  its review-policy invariant directly without spending a review on every ignore edit.
  `~/.agents/skills/scaffold-ci/assets/review-policy.example.json` carries the same instruction —
  do not re-add `.gitignore` to `high` without first removing the guard.
- **`low` is the dangerous list and is repo-specific fact.** A path belongs there only if
  it is provably unreachable from **every deploy path in this repo** — which a generic hook
  cannot determine. Worked example: a `.dockerignore` is LOW in a repo whose frontend ships
  via npm + `static-web-apps-deploy` and whose CI only pulls a postgres service container,
  because nothing deployed is built from a Dockerfile. In a repo that ships a container
  image, the same file is NORMAL. **Never copy a `low` list between repos** without
  re-checking it against that repo's actual deploy jobs.
- Markdown is the usual `low` trap: `**/*.md` is genuinely low-risk in a service repo, but
  NOT in a repo that *publishes* its markdown (docs sites, content-driven frontends,
  skill/prompt repos where a `.md` file is the shipped artefact).

The file is committed, so classification rules get scrutinised once in a PR rather than
re-argued per PR by an agent. Agents must never self-classify or work around a tier.

### The cost envelope binds everywhere; the executable check does not

SKILL.md step 6 states one envelope for every repository — 30s per test, 10 minutes per
substantive required job, a 15 aggregate runner-minute target. The mechanical check behind
it is narrower: `audit-ci`'s cost test reads measured Actions job durations for a private
.NET lane, and on a public repository or a non-.NET stack it cannot run at all.

So on those repos the envelope is a target enforced by READING the workflow — job counts,
declared `timeout-minutes`, what the required lane contains — and an audit must report it
as unmeasured rather than clean. An envelope nothing measured is a coverage gap, never a
pass, and the difference matters most exactly where the check is absent: standard
GitHub-hosted runner minutes are free on public repositories, so the bill never flags an
over-budget lane there — the envelope is a runtime and capacity limit, not a cost one.
Larger runners are charged at every visibility.

### Rolling this contract out across the estate

Every rule above makes `.claude/review-policy.json` and the merge-barrier paths HIGH, and
HIGH requires CodeRabbit. Rolling the contract into twenty-odd repositories therefore
proposes twenty-odd HIGH PRs, against an allowance [provenance.md](provenance.md) records
degrading at 30 reviews in seven days on this account. The rollout as written cannot all
be reviewed under the budget it exists to protect — many of those PRs will be throttled
out — so what an asset-parity PR's coverage rests on is stated here rather than decided
quietly per repo.

**Mechanical-sync exception.** This is a coverage claim, not a tier change.
`review-tier.yml` still labels the PR HIGH — it labels any PR touching a HIGH path and
re-applies a removed label. That label is the CodeRabbit trigger, so CodeRabbit still runs
on the PR unless its body opens with `@coderabbitai ignore` (see *Keep a sweep off both
vendors* below). What the exception governs is what the PR's review coverage rests on: a
byte comparison rather than a reviewer's verdict, so a throttled or absent CodeRabbit
review, an absent Gitar review and an absent local review are not coverage gaps for the
PR. It holds only when ALL of these hold — each checkable from the diff:

1. Every changed path is the `relative` path of an entry in
   `~/.agents/skills/scaffold-ci/scripts/canonical-assets.json` (read the inventory; do not
   work from a list restated here), or `.github/canonical-assets.json` itself, in which only
   the `sha256`, `commit` and `syncedAt` of the synced entries and the top-level `canonical`
   stamp change. A repo that has adopted the divergence gate must regenerate that manifest
   in the same PR as any sync, so the manifest is part of a mechanical sync, not an
   exception to it. `.claude/review-policy.json` and `.coderabbit.yaml` have no canonical
   copy, so an edit to either is never covered.
2. Each synced file is identical, line endings aside, to the canonical file that inventory
   names for it (its `canonical` path, relative to `~/.agents/skills/scaffold-ci/`: under
   `assets/` for most, `templates/summarize-stryker.ps1` for the Stryker summariser, and
   outside the skill for the few shared with another skill) — proved per file with
   `audit-ci/scripts/compare-canonical-file.ps1 -IgnoreLineEndings`, output pasted into
   the PR body. Line endings are excluded because git rewrites them per checkout, so
   raw byte identity is not a condition a copy can reliably meet; every other byte must
   match.
3. The PR changes nothing else. One repo-specific glob edited alongside the copy voids
   the exception for the whole PR.

The reasoning: there is nothing here for a reviewer to find. The content was reviewed
once where it is authored, and this PR asserts only that a copy matches it — which a byte
comparison settles better than a language model can. CI and the guard still run; the
exception changes what the coverage rests on.

The exception does NOT cover a repo-specific tier edit, a `low` list, or a change to a
canonical asset itself; those are the judgement HIGH exists for. A PR claiming the
exception without the comparison output is an ordinary HIGH PR whose coverage rests on
the local review and CodeRabbit's verdict, because the claim is the thing being trusted
and an unevidenced one is worth nothing.

**Keep a sweep off both vendors.** A sweep of mechanical-sync PRs is the load neither
allowance can carry. Of the 838 PRs opened in November 2026, 521 were sweep PRs (one title
in three or more repositories); 479 of those were HIGH, and 94 still drew a CodeRabbit
review. Every PR of a sweep:

- opens its body with `@coderabbitai ignore`, so the server-side `review-high` label cannot
  trigger a review;
- gets no `Gitar review` comment;
- owes no local review, because the byte comparison is its coverage.

From an agent session, set `review-override.ps1 -Reason '<the sweep>'` before the first
PR. Under it the PR-create hook adds the ignore line to a HIGH PR, requests no Gitar
review, demands no local review and records the override on the PR. Without the
override the gate demands a local review on each PR of the sweep.

A script that opens its own PRs must put the ignore line first in the body itself: the hook
matches a `gh pr create` the agent runs, and does not fire for a script that calls it. Gitar
needs nothing from the script, because a PR nobody requests gets no Gitar review.

Batch canonical re-syncs into about one round a week, not one per canonical change.

### `.coderabbit.yaml`

Minimum house content — this is spend control, not review configuration:

```yaml
reviews:
  auto_review:
    # LABEL-TRIGGERED, not automatic. `enabled: false` WITH a `labels` list means a
    # positive label match still triggers a review — the label is the TRIGGER, not an
    # exclusion filter. The workflow applies `review-high`; `review-high-manual` is a
    # durable manual override for an otherwise NORMAL PR and is never removed.
    enabled: false
    labels: ["review-high", "review-high-manual"]
    drafts: false
    # Still load-bearing under label triggering: once a PR carries the label, every
    # later push re-reviews it. Default 5; CodeRabbit's own docs suggest 1-2.
    auto_pause_after_reviewed_commits: 2
    # Dependency PRs are out of AI code review on both vendors; Gitar's bot review is
    # switched off too. CodeRabbit already declines bot authors ("Review skipped: bot
    # user not eligible for review"), so this states the intent rather than leaving it
    # incidental to a vendor behaviour that can change.
    ignore_usernames:
      - "dependabot[bot]"
      - "renovate[bot]"
```

**`enabled: false` on its own is NOT the house standard, and is worse than leaving
auto-review on.** Without the `labels` list the `review-high` and `review-high-manual`
labels are inert, so no CodeRabbit check ever registers — and `pr-review-watch.sh` reads
a persistently absent check as "CodeRabbit is not installed in this repo" and stops gating
on it. A HIGH-tier PR then merges unreviewed while every signal looks clean. The two
settings go together or not at all.

- **Keep `auto_pause_after_reviewed_commits: 2`.** It is *not* dead config under label
  triggering: a labelled PR re-reviews on every subsequent push, and each one spends from
  the same pool.
- **`ignore_title_keywords` is a trap, not a saving.** `"chore:"` looks harmless and
  matches this estate's Dependabot titles verbatim (`chore: Bump X from 1.0 to 1.1`) —
  several repos were silently skipping every dependency PR through it without meaning to.
  Decide what gets skipped by **path** (`review-policy.json`) and by **author**
  (`ignore_usernames`), never by a title, which can lie about what a PR touches.
- **`ignore_usernames` was the opposite before 2026-07-29** — an explicit instruction NOT
  to ignore the dependency bots, on supply-chain grounds. Normalizing an older repo you
  will find that comment; replace it, or the file keeps arguing against its own settings.
- The matching Gitar setting is dashboard-only: Settings → Scope → **Allowed bots**, which
  must be **empty**.
- Keep `base_branches` in a repo whose mainline is not the GitHub default branch (a fork):
  it defaults to the default branch only, which in such a repo is never PR'd into.
