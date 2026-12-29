# Dependencies and GitHub security contract

## Contents

- [`dependabot.yml`](#dependabotyml)
- [GitHub security surfaces — visibility policy](#github-security-surfaces--visibility-policy)
- [Secret scanning in CI](#secret-scanning-in-ci)
- [Use the release binary, not the action](#use-the-release-binary-not-the-action)
- [The gate](#the-gate)
- [Pre-existing findings](#pre-existing-findings)
- [The sweep](#the-sweep)
- [Dependabot security settings](#dependabot-security-settings)
- [Public CodeQL gating and triage policy](#public-codeql-gating-and-triage-policy)
- [Reading public alert state needs the `security_events` scope](#reading-public-alert-state-needs-the-security_events-scope)


Read this reference for Dependabot or repository security-surface work.

## `dependabot.yml`

Canonical = the richer house variant: monthly, 06:00 Europe/London, PR limits, commit
prefixes (`chore` for deps, `ci` for actions, `include: scope`), and fine-grained nuget
groups. Include the ecosystems the repo actually uses. The cadence is monthly because each
Dependabot PR triggers full CI, so monthly batching cuts runner minutes; security updates
are unaffected by the schedule. Do not add `day:`, which applies only to weekly.

```yaml
version: 2

updates:
  - package-ecosystem: nuget
    directory: /
    schedule:
      interval: monthly
      time: "06:00"
      timezone: Europe/London
    open-pull-requests-limit: 10
    commit-message:
      prefix: chore
      include: scope
    groups:
      microsoft-extensions:
        patterns: ["Microsoft.Extensions.*"]
      aspnetcore:
        patterns: ["Microsoft.AspNetCore.*"]
      ef-core:
        patterns: ["Microsoft.EntityFrameworkCore", "Microsoft.EntityFrameworkCore.*"]
      xunit:
        patterns: ["xunit", "xunit.*", "xunit.v3", "xunit.v3.*"]
      testing:
        patterns: ["NSubstitute", "NSubstitute.*", "AwesomeAssertions", "AwesomeAssertions.*", "Microsoft.NET.Test.Sdk", "coverlet.*"]
      nodatime:
        patterns: ["NodaTime", "NodaTime.*"]
      serilog:
        patterns: ["Serilog", "Serilog.*"]
      azure-sdk:
        patterns: ["Azure.*", "Microsoft.Azure.*"]

  # npm: only if the repo has a frontend. The directory MUST point at the
  # folder containing package.json (often a subfolder, NOT repo root).
  - package-ecosystem: npm
    directory: /src/your-ui
    schedule:
      interval: monthly
      time: "06:00"
      timezone: Europe/London
    open-pull-requests-limit: 10
    commit-message:
      prefix: chore
      include: scope
    groups:
      # Peer-locked toolchains must move together. This group is deliberately
      # above the minor/patch catch-all because first match wins.
      vite-toolchain:
        patterns: ["vite", "@vitejs/*", "vitest", "@vitest/*"]
        update-types: [major, minor, patch]
      npm-minor-and-patch:
        update-types: [minor, patch]

  # uv: only if the repo has Python (scaffold-python layout). uv, not pip: the
  # project locks with uv.lock and CI installs with `uv sync --frozen`, so a bump
  # must move the lock, not only pyproject.toml.
  - package-ecosystem: uv
    directory: /
    schedule:
      interval: monthly
      time: "06:00"
      timezone: Europe/London
    open-pull-requests-limit: 10
    commit-message:
      prefix: chore
      include: scope
    groups:
      uv-minor-and-patch:
        update-types: [minor, patch]

  - package-ecosystem: github-actions
    directory: /
    schedule:
      interval: monthly
      time: "06:00"
      timezone: Europe/London
    open-pull-requests-limit: 5
    commit-message:
      prefix: ci
      include: scope
    groups:
      actions:
        patterns: ["*"]
```

Keep the full nuget group set even if some families (serilog, nodatime, azure-sdk…) aren't
yet dependencies — Dependabot ignores empty groups, and the file won't need editing when
those packages appear later.

Lighter fallback (smaller repositories): a single grouped `nuget-minor-and-patch` /
`npm-minor-and-patch` group + `github-actions`, monthly, no time/limit/prefix detail. Use the
richer variant by default.

**The synced AI-smell lock files are not the consumer's to bump.** A repository that carries
`.github/ai-smells/` holds `requirements.txt` and `jscpd/package*.json` as verbatim canonical
assets, so a bump opened there diverges from the manifest and fails Gate coverage. Bumps happen
upstream in `audit-ai-quality` and arrive by re-sync. Add these entries:

```yaml
  - package-ecosystem: pip
    directory: /.github/ai-smells
    schedule:
      interval: monthly
    ignore:
      - dependency-name: "*"
  - package-ecosystem: npm
    directory: /.github/ai-smells/jscpd
    schedule:
      interval: monthly
    ignore:
      - dependency-name: "*"
```

Alerts are still raised; only the pull requests are meant to stop. UNVERIFIED: that `ignore`
also stops security-update pull requests; refuted if one opens against these directories.

**Peer-locked toolchains:** when packages constrain each other through peer ranges, give the
family its own group above the minor/patch catch-all and admit `major`. For Vite that family
is `vite`, `@vitejs/*`, `vitest`, and `@vitest/*`; raising them separately can produce PRs
that cannot install.

**Private GitHub Packages:** Dependabot cannot read Actions secrets or NuGet credentials
from `nuget.config`. Add the token separately under *Settings → Secrets → Dependabot*, then
declare and reference the registry. `YourOrg` is the GitHub owner of the feed, as in
`scaffold-dotnet`'s `nuget.config`; use the secret name the organisation already uses
for this token rather than inventing one per repo:

```powershell
gh secret set YOURORG_PACKAGES_TOKEN --app dependabot
```

```yaml
registries:
  your-github-packages:
    type: nuget-feed
    url: https://nuget.pkg.github.com/YourOrg/index.json
    username: YourOrg
    password: ${{secrets.YOURORG_PACKAGES_TOKEN}}

updates:
  - package-ecosystem: nuget
    directory: /
    registries:
      - your-github-packages
```

**CI restore from the private feed — the step that bites every new repo.** A workflow
restore authenticates with `GITHUB_PACKAGES_TOKEN: ${{ secrets.GITHUB_TOKEN }}` plus
`packages: read` on the job, but that token can read a package owned by a *different* repo
only when the package has explicitly granted the consuming repo access. The grant is
**web-UI only** (no API): package page → *Settings → Manage Actions access* → Add
Repository → the consuming repo, Role: **Read** (Role: **Write** on the package's own repo
when it publishes). Without it the first CI run fails restore with
`NU1301 … 403 (Forbidden)` from `nuget.pkg.github.com`. When scaffolding CI for any repo
that restores `YourOrg.*` packages, grant it on **<YourOrg.CodeStyle>** (every consumer
needs that one) plus any other `YourOrg.*` package it restores, *before* the first push.
See `~/.agents/notes/deploy-and-ci-traps.md` ("Private GitHub Packages NuGet 403").

## GitHub security surfaces — visibility policy

These are server settings, not committed workflows. Apply the same visibility policy as
`audit-github-estate`; resolve organization configurations live by name because IDs are not
durable policy.

| Visibility | Required state |
|---|---|
| Public | Enable free Code Security and CodeQL default setup, secret scanning, and push protection. Enable Code Quality with AI findings disabled under the estate's accepted policy and dated pricing observations below. |
| Private or internal | Disable paid Code Security and all secret scanning. Do not attach a paid security configuration. Keep paid Code Quality disabled. Keep Dependabot alerts and automated security fixes enabled. |

For a public repository, prefer attaching the existing public security configuration over
duplicating settings repository by repository. Configure CodeQL default setup headlessly:

```powershell
$repo = gh repo view --json nameWithOwner --jq .nameWithOwner
```

```powershell
gh api -X PATCH "repos/$repo/code-scanning/default-setup" -f state=configured
```

The estate's accepted policy enables Code Quality on public repositories and keeps it
off on private/internal repositories. Visibility is the policy input, not a new
approval requirement for public findings reads. The pricing premise below is based
on dated estate observations rather than a verified universal public exemption.

UNVERIFIED: that public Code Quality has a universal pricing exemption. The maintainer observed no charge against the organization's
own billing and UI on 2026-09-09, and the estate has run it on all eight public
repositories since 2026-08-14 with `ai_findings_option: disabled`. GitHub's published docs
do NOT state a public exemption — its changelog calls Code Quality a purchasable product
from GA on 2026-07-20, billed as a base subscription plus metered per-committer usage, and
its enablement flow shows a costs dialog. Refuted if GitHub's billing documentation, or
the organization's own bill, shows a charge attributable to Code Quality on a public
repository; in that case restore the charge-approval gate at every visibility.
Re-observed 2026-10-11: the organization's Licensing page showed 0 consumed Code Quality
licenses and $0.00 estimated, while `dynamic/github-code-quality/codeql` ran that day on
one of the estate's public repositories. The billing docs page (checked the same day)
still lists no public exemption, so the observation, not the docs, carries this premise.

Before any Code Quality change, inspect the organization's Code Quality **Repository
access** selection and enforcement. A repository-level setup call does not configure
access. Use **Selected repositories** containing exactly the public repositories with
**Enforce access** on, or **All repositories** where every repository in the organization
is public (All repositories enables it org-wide, including private repositories outside
the audit scope); otherwise **Selected repositories**. Treat `Let repositories decide`,
enforcement off, or any private/internal repository in the selection as drift. Keep Code Quality disabled on private/internal repositories:

```powershell
$repo = gh repo view --json nameWithOwner --jq .nameWithOwner
```

```powershell
gh api -X PATCH "repos/$repo/code-quality/setup" -f state=not-configured
```

On a public repository, enable it with Code Quality AI findings disabled, and create no
automatic Copilot review ruleset. AI findings stay disabled at every visibility: they are
Copilot-generated review comments with no dismissal API, which is why `ai-findings-ledger`
exists, and the accepted public coverage policy is not a reason to turn them on:

```powershell
$repo = gh repo view --json nameWithOwner --jq .nameWithOwner
```

```powershell
gh api -X PATCH "repos/$repo/code-quality/setup" -f state=configured -f ai_findings_option=disabled
```

For a private/internal repository, leave CodeQL unconfigured. Detach any paid security
configuration before disabling the effective repository Code Security setting; an attached
configuration can otherwise override the repository.

Never create a `codeql.yml` advanced-setup workflow merely to bypass the private paid-product
policy. Never create the generated `Code Quality Copilot review for default branch` ruleset.
If normalizing an existing repository, remove that ruleset only after verifying it contains
exactly the single `copilot_code_review` rule.

Verify the organization access control and effective server state after every mutation.
Expected `403`/`404` responses from
private CodeQL or secret-scanning endpoints are not missing evidence: those surfaces are not
applicable by policy and should not be queried. Public repositories must show current,
successful CodeQL default-branch analyses before they are treated as configured.

## Secret scanning in CI

Applies to **private repositories only**. For a public repository, verify the live
`security_and_analysis.secret_scanning_push_protection.status` value is `enabled`; do not
infer it from visibility or policy. Enabled push protection blocks at push time — strictly
earlier than any CI gate — so scaffolding gitleaks then duplicates a control and doubles
the noise for no new coverage. A disabled or unavailable value is drift, not proof of
coverage.

```powershell
$repo = gh repo view --json nameWithOwner --jq .nameWithOwner
```

```powershell
gh api "repos/$repo" --jq '.security_and_analysis.secret_scanning_push_protection.status'
```

The visibility policy above disables secret scanning on private repositories as a cost
decision. That leaves those repositories with no secret detection of any kind. This section
is the compensating control.

### Use the release binary, not the action

Scaffold the **gitleaks release binary**. Do **not** use the gitleaks GitHub Action: it
requires a licence key for organizations, and its licence changed from MIT at v2.0.0. The
key is free, but obtaining it means a sign-up form and storing an encrypted organization
secret — creating a credential in order to hunt credentials. The CLI itself remains MIT.

Pin the version and verify the archive against a **reviewed sha256 hardcoded in the
workflow**, never against the release's own checksums file — a replaced release could swap
the archive and its `gitleaks_8.30.1_checksums.txt` together, and the check would still
pass. Bump version and hash in the same edit. Never fetch "latest" at run time.

### The gate

One `secrets` job in `ci.yml`, added to `ci-gate`'s `needs` like every other quality job.
**The gate blocks.** It is never scaffolded as advisory and never "flipped to blocking
later" — an advisory gate becomes permanently decorative.

Scan the pull request's commit range, not full history; history belongs to the sweep.
The one exception is a push with no predecessor: a new `v*` tag arrives with an all-zero
`before` and walks everything reachable from HEAD (the push-range step below), so the
baseline under *Pre-existing findings* must come from that same walk.
`--log-opts` is passed through to `git log -p`.

**The checkout must be unshallowed.** `actions/checkout` fetches a shallow clone by
default, which does not contain `base.sha`, so the range cannot be resolved and the scan
errors or silently examines nothing — a gate that passes because it scanned no commits is
worse than no gate. `fetch-depth: 0` is required and is not optional tuning:

```yaml
  secrets:
    name: Secrets
    runs-on: ubuntu-latest
    timeout-minutes: 10
    env:
      GITLEAKS_VERSION: 8.30.1
      # Reviewed sha256 of gitleaks_8.30.1_linux_x64.tar.gz — hardcoded, NOT the
      # release's own checksums file (a replaced release could swap both together).
      GITLEAKS_SHA256: 551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb
    steps:
      - uses: actions/checkout@v7
        with:
          # Required: base.sha..head.sha cannot resolve in the default shallow clone.
          fetch-depth: 0
          persist-credentials: false

      - name: Lint workflows (actionlint)
        uses: raven-actions/actionlint@b2c081142d48083ced1b35912160cab58b91b816 # v2
        with:
          shellcheck: true

      - name: Install gitleaks
        run: |
          set -euo pipefail
          archive="gitleaks_${GITLEAKS_VERSION}_linux_x64.tar.gz"
          curl --fail --silent --show-error --location --remote-name "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/${archive}"
          echo "${GITLEAKS_SHA256}  ${archive}" | sha256sum --check --strict
          tar --extract --gzip --file "${archive}" gitleaks
          install -m 0755 gitleaks "$RUNNER_TEMP/gitleaks"

      # The range is EVENT-DEPENDENT, and the step condition is what makes it honest.
      # `github.event.pull_request.base.sha` renders EMPTY on push, tag push and
      # workflow_dispatch; `set -u` does not fire on empty-but-set, so the range
      # collapsed to `HEAD..<sha>` -- zero commits, exit 0 -- and this gate passed every
      # non-pull_request run having scanned nothing. That is the state this document
      # calls worse than no gate, shipped as the default. The `secrets` job cannot carry
      # a job-level `if:` (assert_gate_coverage.py refuses one), so the split is at step
      # level -- and a runtime step `if:` on a gate feeder is refused too unless the
      # gate-coverage step names it in GATE_STEP_IF_EXEMPT. Hence the two `id:`s, listed
      # there as `secrets/scan-pr-range secrets/scan-push-range` (see ci-workflow.md).
      - name: Scan the PR commit range for secrets
        id: scan-pr-range
        if: github.event_name == 'pull_request'
        env:
          BASE_REF: ${{ github.base_ref }}
          BASE_SHA: ${{ github.event.pull_request.base.sha }}
          HEAD_SHA: ${{ github.sha }}
        run: |
          set -euo pipefail
          # Fail CLOSED: on a pull_request an empty BASE_SHA means the range could not be
          # resolved, never "nothing to scan".
          if [ -z "${BASE_SHA}" ]; then
            echo "::error::pull_request base sha did not resolve; the range scan cannot run."
            exit 1
          fi
          if ! git cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
            echo "::error::pull_request base sha ${BASE_SHA} is not in this clone; the range scan cannot run."
            exit 1
          fi
          # remerge covers two parents only, so an octopus merge's own content would go unseen.
          octopus=$(git rev-list --min-parents=3 "${BASE_SHA}..${HEAD_SHA}")
          if [ -n "$octopus" ]; then
            echo "::error::octopus merge in the range, which cannot be scanned: ${octopus//$'\n'/ }"
            exit 1
          fi
          # A pull request must not decide what its own scan ignores. Gitleaks loads
          # .gitleaksignore and .gitleaks.toml from the folder it scans whatever -i says, so
          # the files are replaced by the base branch's copies, for this scan and for the tree
          # scan below. origin/<base> is what the checkout above has just fetched, on a re-run
          # too; BASE_SHA stays at the original event and would miss an entry merged since.
          base_tip="refs/remotes/origin/${BASE_REF}"
          if ! git rev-parse --verify --quiet "${base_tip}^{commit}" >/dev/null; then
            echo "::error::base branch '${BASE_REF}' is not in this clone, so its ignore files cannot be read."
            exit 1
          fi
          for file in .gitleaksignore .gitleaksignore-tree .gitleaks.toml; do
            rm -rf -- "${file}"
            if git cat-file -e "${base_tip}:${file}" 2>/dev/null; then
              git show "${base_tip}:${file}" > "${file}"
            fi
          done
          "$RUNNER_TEMP/gitleaks" git -v --redact --ignore-gitleaks-allow --log-opts="--text --diff-merges=remerge ${BASE_SHA}..${HEAD_SHA}" .

      - name: Scan the pushed commit range for secrets
        id: scan-push-range
        if: github.event_name == 'push'
        env:
          BEFORE_SHA: ${{ github.event.before }}
          HEAD_SHA: ${{ github.sha }}
        run: |
          set -euo pipefail
          # An all-zero `before` is a new branch or tag with no predecessor. Scan all
          # history reachable from HEAD rather than none: a new v* tag can carry a
          # secret added and removed in commits the tree scan never sees.
          range="${BEFORE_SHA}..${HEAD_SHA}"
          if [ -z "${BEFORE_SHA}" ] || [ "${BEFORE_SHA}" = "0000000000000000000000000000000000000000" ]; then
            range="${HEAD_SHA}"
          elif ! git cat-file -e "${BEFORE_SHA}^{commit}" 2>/dev/null; then
            # A force-moved tag's old target can be absent from the clone, and git then
            # cannot resolve the range. Widen to everything reachable from HEAD, never
            # narrow: the new commit is still scanned.
            echo "::notice::push 'before' ${BEFORE_SHA} is not in this clone; scanning all history reachable from HEAD."
            range="${HEAD_SHA}"
          fi
          octopus=$(git rev-list --min-parents=3 "${range}")
          if [ -n "$octopus" ]; then
            echo "::error::octopus merge in the range, which cannot be scanned: ${octopus//$'\n'/ }"
            exit 1
          fi
          # --text: a `-diff` attribute in .gitattributes would otherwise emit no patch to scan.
          "$RUNNER_TEMP/gitleaks" git -v --redact --ignore-gitleaks-allow --log-opts="--text --diff-merges=remerge ${range}" .

      # --diff-merges=remerge, NOT --no-merges. `git log -p` emits no merge-commit diff
      # by default, so content written during a CONFLICT RESOLUTION exists only in the
      # merge commit and is never presented to gitleaks. The tree scan catches it only
      # while it is still in the tree: resolve a conflict with a secret, remove it in the
      # next commit, and --no-merges, dropping --no-merges, and the tree scan all find
      # nothing. remerge emits what the resolution changed relative to git's own
      # automatic merge -- not the merged-in side -- so it adds the hole and no noise.
      # Observed 2026-09-26, gitleaks 8.30.1, throwaway repo: --no-merges and the tree
      # scan found nothing, remerge found it.
      #
      # BOTH SCANS ARE LOAD-BEARING. The range scans see a secret committed and removed
      # within the range; the tree scan is the floor on events that have no range.
      - name: Scan the checked-out tree for secrets
        run: |
          set -euo pipefail
          "$RUNNER_TEMP/gitleaks" dir -v --redact --ignore-gitleaks-allow -i .gitleaksignore-tree .
```

**What covers which event.** Two of the three steps are conditional, so read the coverage
per event rather than per step — the conditions are what keep each range honest, and each
one leaves a gap that another step fills:

| Event | PR-range step | Push-range step | Tree scan |
|---|---|---|---|
| `pull_request` | runs | skipped | runs |
| `push` (branch or tag) | **skipped** | runs; an all-zero `before`, or one absent from the clone (a force-moved tag), walks all history reachable from HEAD | runs |
| `workflow_dispatch`, `schedule` | **skipped** | **skipped** | runs |

The skips are correct: outside a pull request `github.event.pull_request.base.sha` renders
EMPTY, and a range built from an empty base scans zero commits and exits 0, which is a gate
that passes having examined nothing. Skipping it says so. What holds the floor on every
event is the UNCONDITIONAL tree scan, so no event is ever unscanned — but on the bottom row
only the current tree is examined, and a secret committed and then removed earlier in the
branch is invisible there. That is the accepted limit of a dispatch or scheduled run, not
an oversight; the range scans are what close it on the paths that have a range.

`gitleaks dir` is the current spelling of what older versions called `detect --no-git`.
It exists in 8.30.1; on an older pin, check before copying. Observed running clean on
the PR path in `your-repo`
(`Scan the checked-out tree for secrets -> success`), which is also the reason the step
is worth having: that repo's `Secrets` job is `if: github.event_name == 'pull_request'`,
so a green push build says nothing about whether either scan works.

### Pre-existing findings

Commit a `.gitleaksignore` holding one fingerprint per line for what already exists in the
repository. Generate it once, review it, commit it.

Generate it from the scans the gate runs, not from one of them. The first `v*` tag walks all
history with `--diff-merges=remerge`, and a `git`-mode fingerprint carries the commit
(`<commit>:<file>:<rule>:<line>`) while a `dir`-mode one does not (`<file>:<rule>:<line>`),
observed with gitleaks 8.30.1. A baseline taken from the tree scan alone, or from a default
`gitleaks git` run without `remerge`, therefore misses fingerprints that tag path emits, and
the first release tag after adoption fails `Secrets` on old history. Collect both:

- `gitleaks git -v --redact --ignore-gitleaks-allow --log-opts="--diff-merges=remerge HEAD" --report-format json --report-path git.json .`
- `gitleaks dir -v --redact --ignore-gitleaks-allow --report-format json --report-path dir.json .`

Take the `Fingerprint` of every finding you accept from both reports, but keep them in
two files. Gitleaks 8.30.1 checks a finding's `<file>:<rule>:<line>` form against every
loaded ignore entry, git findings included (`detect/detect.go`, `AddFinding`), and a
`git` scan always loads `<source>/.gitleaksignore`. A dir-mode fingerprint in that file
would therefore also excuse a NEW secret on the same line in a later commit. So:

- `.gitleaksignore` holds only the commit-qualified `git`-mode fingerprints.
  Never put a `<file>:<rule>:<line>` entry in it.
- `.gitleaksignore-tree` holds the `dir`-mode fingerprints and is passed only to the tree
  scan with `-i .gitleaksignore-tree`; no `git` scan references it.

**A pull request cannot exempt its own findings.** Both ignore files and `.gitleaks.toml`
are read from the base branch, and `--ignore-gitleaks-allow` turns off inline
`gitleaks:allow` comments. Without this, a pull request could add a credential and its own
exemption together and pass. To accept a false positive:

1. Merge a pull request that adds only the ignore entry. A line change in a file with a
   `.gitleaksignore-tree` entry needs the same, because that fingerprint carries the line.
2. Re-run the failed job on the original pull request. Do not rebase it first: a rebase
   changes the commit, and a `.gitleaksignore` fingerprint names the commit.

Two merges still get an exempted secret in. What this buys is that the exemption stands
alone in its own pull request, where a reader sees it.

Use `.gitleaksignore` (`-i, --gitleaks-ignore-path`), **not** `--baseline-path`. They are
different mechanisms and not interchangeable: `--baseline-path` takes a JSON report, while
`.gitleaksignore` is one fingerprint per line and therefore diffs in a pull request. The
whole point of a baseline is that a reviewer can see what was accepted and when.

Do not remediate all findings before enabling the gate. That is unbounded work standing
between the repository and any protection at all. The sweep prioritises instead, by
reporting which pre-existing secrets are actually live.

### The sweep

Copy `assets/secret-sweep.yml`. It runs full history through trufflehog with
`--results=verified`, so a finding is a credential that works right now rather than a
string that looks like one. Its reviewed `--include-detectors` allowlist is the complete
default; do not replace it with TruffleHog's unconstrained detector set or an exclusion for
one known-bad detector. Add a provider only after reviewing that detector's matching and
verification behavior.

Triggers are `workflow_dispatch` plus one **staggered weekly UTC schedule**, the same rule
mutation workflows follow: choose a repository-specific weekday and time, and do not copy
one cron value across the estate.

**What none of these controls sees, at any interval.** A secret pushed and then
force-pushed away leaves an UNREACHABLE commit. It is not in the pushed range (the range
is computed from the new history), not in the tree, and not in the sweep either — "full
history" means every commit reachable from a ref, and this one is reachable from none.
Waiting for the next weekly run does not help: the gap is not a window, it is the object
graph. The commit stays fetchable by SHA on GitHub, from forks, and from anyone who
cloned in between, so the exposure is real while the detection is nil.

Nothing here closes that. Treat a force-push over a suspected secret as a ROTATION event
under the owner/action/record rule below, not as a cleanup — the credential is
compromised the moment it is pushed, and removing it from history changes who can find
it, never whether it works.

Verification tries each candidate to test whether it is live. That is outbound traffic
carrying suspected secrets out of a private repository. For an API key or token it goes to
the issuing provider's API. For a connection string it does not: the Postgres and SQLServer
detectors log in to whatever host the string names, with the username and password found
beside it (TruffleHog `pkg/detectors/postgres/postgres.go` builds the connection from the
matched host; checked at v3.100.1). That host is repository content, so whoever commits the
string chooses the server that receives the credential. It is how verification works at
all, and it is an accepted trade-off rather than an oversight — but say so when scaffolding
it, rather than letting a repository acquire the behaviour silently.

**A verified hit has an owner, an action and a record.** Everything above specifies how the
sweep finds a live credential and nothing specified what happens next, so the only artefact
a hit produced was a failed workflow run and a default failure email — a working credential
becoming known-exposed and recorded nowhere, which is a worse evidentiary position than not
scanning at all.

- **Owner:** the repository owner, on the day the run fails. A red scheduled sweep is not a
  flaky test to be re-run.
- **Action:** *rotate first, then fingerprint.* Revoke and reissue the credential at the
  provider, then add its fingerprint so the now-dead string stops failing the gate: the
  commit-qualified `git`-mode one to `.gitleaksignore`, and the `dir`-mode one to
  `.gitleaksignore-tree` if the string is still in the checked-out tree. Fingerprinting without rotating hides a live credential behind an
  accepted baseline, which is the one outcome this file must never make convenient.
  Rewriting history is not rotation: the credential is compromised the moment it is
  verified, and forks, clones and caches keep it reachable.
- **Record:** the rotation goes in the repository's own durable record — the AI-findings
  ledger where the repo keeps one, otherwise a dated note in the repo — with the date, the
  provider, and the commit the fingerprint was added in. A rotation nobody can find later
  is indistinguishable from one that never happened.

`state-of-play` surfaces a failed `secret-sweep` run in its punch list, so an unactioned
hit stays visible past the day the email arrives.

## Dependabot security settings

Enable both repository settings; a correct `dependabot.yml` does not imply either is on:

```powershell
$repo = gh repo view --json nameWithOwner --jq .nameWithOwner
```

```powershell
gh api -X PUT "repos/$repo/vulnerability-alerts"
```

```powershell
gh api -X PUT "repos/$repo/automated-security-fixes"
```

Verify `GET repos/{owner}/{repo}/vulnerability-alerts` returns HTTP 204; HTTP 404 means
disabled. Verify `GET repos/{owner}/{repo}/automated-security-fixes` returns HTTP 200 with
`enabled: true` and `paused: false`; HTTP 404, `enabled: false`, or `paused: true` is
non-compliant. Record an explicit exception when a repository has no dependency ecosystem
rather than silently skipping the check.

### Public CodeQL gating and triage policy

Enabling the scan is half the job; the other half is deciding what blocks merge and how
alerts get triaged. Apply this only where CodeQL is enabled by the visibility policy:

- **Make the CodeQL check required, but gate only on error + high/critical severity.**
  Repo → Settings → Code security → "Protection rules" / "Check failures": set the
  PR-blocking threshold to **high or higher**. Medium/low stay advisory (visible, not
  blocking). Gating *every* severity on day one just trains rubber-stamp dismissals.
- **Every alert gets a decision before merge:** fix it (push to the same branch — the alert
  auto-resolves when the dataflow path is gone), or **dismiss with a reason**
  (false positive / used in tests / won't fix) and a one-line justification. A dismissal
  with no rationale is worthless to future-you.

  **Who does this, and how it is observable.** Nothing enforces it: medium/low alerts are
  advisory by the bullet above, so an untriaged one blocks nothing and leaves no trace.
  The actor is the **PR author**, at PR time, and the evidence is the alert's own state —
  every alert on the PR's head SHA must be `fixed` or `dismissed` **with** a
  `dismissed_reason` and a non-empty `dismissed_comment`. Check it, rather than believing
  the check row:

  ```powershell
  $repo = gh repo view --json nameWithOwner --jq .nameWithOwner
  ```

  ```powershell
  $pr = gh pr view --json number --jq .number
  ```

  ```powershell
  gh api "repos/$repo/code-scanning/alerts?ref=refs/pull/$pr/head&state=open" --jq '.[] | "\(.number) \(.rule.security_severity_level // .rule.severity) \(.rule.id)"'
  ```

  A non-empty result is the untriaged set. If you are not going to enforce that, say the
  triage is advisory too — a mandatory-sounding rule that nothing observes is unfalsifiable
  compliance, and it teaches the reader that the other rules here are optional as well.
- **Prefer dashboard dismissal over inline `// codeql[rule-id]` suppression.** Reserve inline
  suppression for structural false positives that will recur.
- **Don't merge with "fix it later" intentions** — once merged, the alert detaches from PR
  context and rots in the backlog. Triage at PR time.

### Reading public alert state needs the `security_events` scope

The default `gh auth login` token (`repo, workflow, read:org, gist`) **cannot read the
Code Scanning API** — `gh api .../code-scanning/alerts` 403s and the repo looks like CodeQL
is *disabled* even when it's scanning fine (see `deploy-and-ci-traps.md`). To list/triage
alerts from the CLI, the user must add the scope:

```powershell
gh auth refresh -h github.com -s security_events
```

Hand this to the user to run (it's an interactive browser flow). Verify free CodeQL default
setup through its own endpoint; Code Quality uses the same `CodeQL` workflow name, so an
Actions workflow entry is ambiguous. `GET repos/{owner}/{repo}/code-scanning/default-setup`
must return `state: configured`:

```powershell
$repo = gh repo view --json nameWithOwner --jq .nameWithOwner
```

```powershell
gh api "repos/$repo/code-scanning/default-setup" --jq '{state,languages,query_suite,updated_at}'
```
