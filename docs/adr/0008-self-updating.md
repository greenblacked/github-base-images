# 0008 — Self-updating: a regression gate, a daily cadence, and merge-when-green

**Status:** accepted; supersedes the absolute vulnerability gate and the failing alerts report of
[0006](0006-gate-on-fixable-library-vulnerabilities.md), and the auto-merge, review and
publishing parts of [0007](0007-automatic-updates.md); how the merge bot is started is corrected by
[0009](0009-image-lifecycle.md#merge-bot-trigger); the gate gains the base image as a second
baseline in the [2026-10-14 amendment](#amendment-2026-10-14-the-base-image-is-a-second-baseline);
`review` pin bumps wait a first-seen cooldown before they merge, and the cooldown fails closed, in
the [2026-10-17 amendment](#amendment-2026-10-17-the-cooldown-fails-closed-and-has-a-clock-of-its-own);
the tool pins the workflows read move out of `.github/workflows/` in the
[2026-10-19 amendment](#amendment-2026-10-19-no-bump-managed-pin-lives-in-a-workflow-file);
the update branches are pushed with a GitHub App token, when one is configured, in the
[2026-12-11 amendment](#amendment-2026-12-11-the-update-branches-are-pushed-with-a-github-app-token)

**Date:** 2026-10-06

## Context

The owner uses these images in other repositories and wants to spend no time on them: the
repository should keep itself current, for security fixes and for new versions, with nobody
watching it.

It did not. Since 2026-10-05 the vulnerability gate failed on five images, on both architectures,
over findings no release could fix: urllib3 2.7.0 vendored in pip (`ci-python313`,
`ci-python314`), brace-expansion and undici bundled in every current npm (`ci-node22`,
`ci-node24`), and PyJWT and urllib3 inside the Azure CLI (`ci-cloud`). The advisories name fixed
versions, so `ignore-unfixed` did not apply, but no upstream artifact contains them. The effects:

- the scheduled rebuild published nothing for those images, so they also stopped receiving the
  Debian security updates the rebuild exists to deliver;
- every pull request that rebuilt them was red, automated updates included;
- the alerts report failed every run on the same findings, so `main` was red with nothing to do.

Exceptions ([0006](0006-gate-on-fixable-library-vulnerabilities.md)) could cover each finding, but
only by hand, one CVE at a time, renewed every 90 days. That is the time the owner does not want
to spend.

The update path had gaps too. Dependabot and the pin bumps ran weekly. Only minor and patch
updates with a vendor checksum merged themselves, everything else waited for a person. Merging
relied on GitHub auto-merge, which only waits for the checks the `main` ruleset requires. The
ruleset is not active and the setting is probably off, so nothing merged. A merged update then
waited up to a week for the next rebuild to publish it.

## Decision

### 1. The vulnerability gate blocks only what a build introduces

For each image and architecture, `build-image.yml` scans the candidate image and the image
currently published for the same tag (its per-arch manifest digest), with the same Trivy binary,
the same on-disk database, the same flags (HIGH/CRITICAL, `ignore-unfixed`, `os,library`) and the
same exceptions. [scripts/vuln-gate.sh](../../scripts/vuln-gate.sh) compares the two reports by
(vulnerability id, package name, package type), where the type is Trivy's result type (`debian`,
`node-pkg`, `python-pkg`, `gobinary`, …):

- **new** (candidate only): blocks the publish;
- **known upstream** (both): listed, does not block;
- **fixed by this build** (published only): listed.

It fails closed. A new image or a new tag has no published image, so the comparison runs against
an empty baseline and every finding blocks, the same as the old gate. The same strict comparison
runs when the published image cannot be resolved or scanned for any reason, and the summary says
which reason it was. Registry reads are retried three times (5s, 15s, 45s) before that, so one
hiccup does not make the gate strict. The reads are authenticated with the job's own token in
every context, pull requests included, through a throwaway Docker config deleted straight after,
so private packages have a baseline too. An unreadable report is a failure, never "no findings". The summary is a
small table, never the full Trivy output, which had exceeded the 1 MiB step-summary limit.

The alerts report still lists every open fixable alert, but open fixable alerts are now a warning,
not a failure. It still fails when it could not read the alerts.

### 2. Everything runs daily

Dependabot (every ecosystem), pin drift, pin bump, the image rebuild, the repository security
scans and the alerts report run daily. The seven-day cooldown is unchanged everywhere: a version
is still adopted no sooner than seven days after release, just on the day it qualifies instead of
up to a week later.

Base images do not reach the images through Dependabot. Each `ARG BASE_IMAGE` is a floating tag
(`python:3.13-slim-bookworm`, `node:22-bookworm-slim`, `golang:1-bookworm`), and the daily rebuild
re-resolves it through the mirror, so upstream's patch releases arrive that way. On tags of that
shape the only versions Dependabot can propose are a different runtime line (Python 3.14, Node 24,
Go 2), so in practice its docker entries propose nothing. They ignore semver-major and
semver-minor updates anyway, as a safety net: no update may change what an image is. Dependabot's
real work here is the action pins.

A dispatched build on any branch other than `main` is planned like a pull request: it builds only
the images the branch changes, compared with `main`. A dispatch on `main` stays a full rebuild.

### 3. Green pull requests merge themselves, through our own workflow

[merge-bot-prs.yml](../../.github/workflows/merge-bot-prs.yml) runs when Build and Push or Security
finishes, hourly, and on demand. (Corrected in [0009](0009-image-lifecycle.md#merge-bot-trigger):
"when Build and Push or Security finishes" did not hold for bot PRs. GitHub starts no
`workflow_run` for a run that a `GITHUB_TOKEN` dispatch started, so those two workflows now
dispatch the merge bot themselves when they finish on a bot branch, and three daily jobs dispatch
it as a backstop.) It merges every open `dependabot/*` PR by Dependabot and every
`pin-bump/*` PR by `github-actions[bot]` (or by the configured GitHub App, see the
[2026-12-11 amendment](#amendment-2026-12-11-the-update-branches-are-pushed-with-a-github-app-token))
when all of these hold:

- every commit is the bot's own, by author and committer;
- `CI result`, `Repository secret scan`, `CodeQL (workflows)` and `Dependency review` each have
  their latest GitHub Actions run on the PR's head SHA completed with success;
- the PR merges cleanly;
- it has no `hold` label.

The merge is `gh pr merge --squash --match-head-commit <sha>`. This includes majors and the bumps
labelled `needs-review` (AWS CLI, Docker client, gcloud, and any major) — those once their
first-seen cooldown is over ([2026-10-17 amendment](#amendment-2026-10-17-the-cooldown-fails-closed-and-has-a-clock-of-its-own)).
The full build, smoke tests and gate are the safety net, and the label is information only. After a merge it dispatches
Build and Push and Security on `main`, which publishes the update the same hour.

`hold` and the head SHA are read from the PR itself, and read again right before the merge.

A red Dependabot PR that merges cleanly, is behind `main` and changes nothing under `.github/` is
brought up to date: at most once per `main` commit and twice in all. The bot posts a marker
comment, calls `update-branch` leased to the head it read, and dispatches CI on the branch. A PR
that changes anything under `.github/` (every action bump) is never refreshed and never
dispatched on. A dispatched run executes the branch's own workflow files with write tokens
(`packages`, `id-token`, `attestations`, `security-events`). For an action bump that would run
the proposed, not-yet-merged action version with more access than Dependabot's own read-only
`pull_request` run gives it, which defeats the point of the cooldown. Such a PR is marked stale
when it is red; it still merges when its `pull_request` CI is green. The only merge commit the authorship check
accepts is one whose parents match a marker written by `github-actions[bot]`. After a refresh,
Dependabot treats the PR as edited and stops rebasing it. If it stays red after two refreshes it
is marked stale and waits for Dependabot's next version of the update, which opens a new PR that
supersedes it. Pin-bump branches are never updated this way, because `pin-bump-prs.sh` rebuilds
them from `main` itself when they conflict with it or when a fresh bump on `main` no longer gives
the tree merging them gives (a shared pin that must now reach an image added since), and otherwise
leaves their head commit alone.

The workflow uses `GITHUB_TOKEN` only, with `contents`, `pull-requests` and `actions` write and
`checks` read. It needs no PAT, no ruleset and no auto-merge setting, and it never holds the
GitHub App of the 2026-12-11 amendment (it only reads that App's login). One limit is
expected but not yet seen either way: `GITHUB_TOKEN` can never hold the `workflows` permission,
and GitHub may refuse to merge a PR that changes `.github/workflows/*` without it (Dependabot's
action bumps; the gitleaks and osv-scanner pin bumps no longer touch a workflow file, see the
[2026-10-19 amendment](#amendment-2026-10-19-no-bump-managed-pin-lives-in-a-workflow-file)). GitHub's documented Dependabot recipe
merges action bumps with this token, so it is expected to work. The first action bump will show
whether it does. If GitHub refuses, the bot marks that PR skipped with a warning (merge it by
hand, or give the workflow a token with `workflows: write`), and the run stays green.

## Why

- **The gate's job is to stop this repository from making things worse.** A finding the published
  image already carries is not made worse by publishing a rebuild that still carries it. Blocking
  that rebuild only withholds the fixes it does carry. A finding a build *adds* is the one decision
  this repository actually makes, and that one still blocks.
- **Identity is (id, package, type), not version or path.** The same CVE in the same package at a
  new patch version is upstream moving without fixing it, not a regression. The type keeps a CVE
  known in a Debian package from hiding the same id newly reported against an npm, PyPI or Go
  package of the same name. The cost is that one more copy of an already-known vulnerable package,
  of the same type, in a new path does not block. That is accepted.
- **Strict on any failure.** Telling "not published yet" from "registry error" is done only for
  the message. Both run strict, and strict can only fail a build that a successful comparison
  would have passed. It can never pass one that the comparison would have failed.
- **Daily** because fixes should reach consumers the day they are installable, and because the
  build cache is already scoped per day. The cooldown, not the cadence, is the supply-chain
  control.
- **Our own merge step** because GitHub auto-merge is only as strict as the ruleset, which is
  inactive, and it needs a setting no workflow can turn on. Reading the checks on the exact SHA
  and merging with `--match-head-commit` gives the same guarantee without depending on either.
- **Majors merge too** because a person was the only thing between a green major and `main`. The
  owner chose zero touch, and a major that builds, passes every smoke test and adds no
  vulnerability is what the pipeline was built to accept.
- **Refreshing red Dependabot PRs** because Dependabot rebases only on a conflict. A PR that went
  red under an old `main` (for example the strict gate this record replaces) would otherwise stay
  red forever. `main` moves with every merge, and a refresh can be a full build of every image, so
  it is bounded twice: once per `main` commit, recorded before the attempt, and two in all. Two
  tries against two different `main`s is enough to tell `main`'s fault from the update's.

## Consequences

- **Known upstream vulnerabilities ship until upstream fixes them.** They are listed in every
  gate summary as *known upstream* and in the alerts report, and close on their own when the daily
  rebuild or an automated bump picks up the fixed release. A green publish now means *no fixable
  HIGH/CRITICAL vulnerability that the previous published image did not already have*. It no
  longer means *none at all*.
- Exceptions ([0006](0006-gate-on-fixable-library-vulnerabilities.md)) remain, applied to both
  scans, but they are needed only for a finding a build *adds* that no release fixes. An expired
  exception for a known finding breaks nothing.
- Every automated update merges without a person. The `hold` label stops one PR, and disabling
  *Merge bot* stops all of them. A PR the token is not allowed to merge (workflow files) is left
  with a warning for a person.
- A refreshed Dependabot PR is no longer Dependabot's to rebase. If it conflicts later, it waits
  for Dependabot's next version, which supersedes it.
- PRs are merged one after another on CI results from their own base. Two updates that each pass
  alone but fail together would turn the post-merge publish on `main` red. Nothing broken
  publishes, and the next update or a person fixes `main`.
- Dispatching CI on a refreshed Dependabot branch runs that branch's workflows with the dispatch
  token. That is why it is done only for branches that change nothing under `.github/`, so the
  workflows that run are `main`'s. The authorship check limits the rest of the branch to
  Dependabot's verified commits and this workflow's own merge commit. Pin-bump branches are
  dispatched on too, but their content is made by this repository's own script from vendor
  checksums, not proposed by a third party.
- A red action bump is never re-run here. If its red was `main`'s fault, it waits for Dependabot to
  rebase it (on a conflict) or for the next version, which supersedes it.
- More runner time: a full rebuild every day. A dispatched bump PR now builds only the images it
  touches, which offsets part of it.

## Revisit if

- An inherited finding stays open for months with a fixed release available. That means the
  rebuild or bump path is not picking it up, and the cause is a pipeline bug, not a reason to
  return to the absolute gate.
- A merged update breaks a consumer in a way CI could have caught. Then add that check to
  `test.sh` or the gate before narrowing what merges.
- GitHub lets `GITHUB_TOKEN` merges trigger push workflows, which would make the publish dispatch
  unnecessary, or the ruleset becomes active, which would make GitHub auto-merge an equivalent
  option.
- The daily cadence costs more runner time than this repository can use.

## Amendment (2026-10-14): the base image is a second baseline

**Context.** Comparing with the published image alone still blocked on findings a *newer base*
brings. Two failures showed it:

- `ci-dotnet8`: the .NET SDK 8.0.426 image ships its own copies of `Microsoft.Build.Tasks.Core`
  and `System.Security.Cryptography.Xml` under `usr/share/dotnet/sdk/8.0.426/`, with fixable
  advisories against them. The published `ci-dotnet8`, built on the previous SDK, did not have
  them, so the gate called them new and blocked — including the daily rebuild on `main`, which
  carried twelve runtime fixes, two of them CRITICAL.
- `ci-python315`, a new image: with nothing published, the gate ran strict and blocked on findings
  that come from the upstream `python` image itself.

Nothing in this repository can change what Microsoft or Docker put in a base image. Blocking on it
holds back exactly the fixes the rebuild does carry, which is the failure this ADR set out to end.

**Decision.** For each image and architecture, `build-image.yml` also scans the base image the
build is `FROM`, with the same Trivy, database, flags and exceptions as the other two scans. The
reference is the `BASE_IMAGE` build arg the build used, defined once in the job (the mirror on
`main`, the `images.json` `upstream` elsewhere), resolved to its per-arch digest by
`scripts/vuln-baseline.sh --upstream`. [scripts/vuln-gate.sh](../../scripts/vuln-gate.sh) takes it
as `--upstream`, and a fourth class joins the three above:

- **inherited from the base image** (candidate and base image, not the published image): listed,
  does not block.

So what blocks is the candidate minus the published image minus the base image. The identity is
unchanged: (vulnerability id, package name, package type). A finding both the published image and
the base image carry stays *known upstream*, so the inherited list is exactly what the base image
alone excuses. The base-image baseline works with the strict comparison too: a new image is
blocked only for what it adds on top of its base. The gate result JSON gains an `inherited` list
and the base image's reference.

It is additive and best-effort. If the base cannot be resolved or scanned, the gate runs as it
did before this amendment (published comparison, or strict), with a notice saying why; an
unreadable base report that *was* handed to the gate is still a failure, never "no findings". No
new credential: on `main` the mirror is read with the job's existing registry login, elsewhere
the public upstream is read anonymously, and the job token is never offered to another registry.

**Consequences.**

- Whatever a base image ships at a fixed version ships here too, until upstream publishes a fixed
  base. The daily rebuild re-mirrors the base, so the fix arrives the day upstream ships it. It is
  listed as inherited in every gate summary and stays an alert in code scanning meanwhile.
- What the build adds on top of the base (a tool, a pin, a package the Dockerfile installs) is
  judged exactly as before. Since the identity ignores the path, a package the build installs
  that matches one the base already carries with the same advisory is excused too. That is the
  same trade-off as for *known upstream*, and it is accepted for the same reason.
- The base is read after the build, not recorded by it. On `main` the mirror tag was written by
  the same run's mirror job; on a pull request the upstream tag could move in between. That can
  make one run compare with a slightly newer base than it built on, which is a re-run, not a hole.
- Pull requests read the upstream base from Docker Hub or MCR once more per architecture. A rate
  limit there costs the base-image baseline for that run, not the gate.

**Revisit if** a base image's inherited list grows and stays for weeks with fixed releases
available upstream: then the base is not being refreshed, which is a pipeline bug.

## Amendment (2026-10-17): the cooldown fails closed, and has a clock of its own

**Context.** The seven-day cooldown on pin bumps was only as good as the release date it measured
from, and two gaps let a version through on the day it shipped:

- When the date lookup failed — a 404, an API that did not answer, a date that did not parse —
  `bump-pins.sh` logged it and went on, classing the bump `review`. The merge bot does not read
  the class, so a green `review` PR merged the same day. The cooldown failed open.
- The AWS CLI, the Docker static client and gcloud have no release date to measure from at all,
  so they never had a cooldown. They were also the three downloads with no checksum.

A vendor date is also the vendor's to set: whoever controls the download channel controls it, and
a GitHub release whose asset is replaced after publication keeps its old `published_at`.

**Decision.**

- **Unknown is deferred.** A release whose date cannot be established is `deferred` ("release
  date unknown"), every day until it can be read, with a warning annotation on the pin-bump run
  so a broken lookup does not freeze a pin unnoticed.
- **A GitHub release is as old as its newest asset**: the date is the later of `published_at` and
  every asset's `updated_at`, so a re-upload restarts the cooldown. A PyPI release is as old as
  its newest file.
- **A first-seen clock for what has no date.** The pin-bump PR body ends in a marker,
  `<!-- pin-bump: unit=… to=… class=… seen=YYYY-MM-DD fp=… -->`. `seen` is the day pin bump first
  proposed that exact version; `fp` is a digest of every value the bump wrote, the version and
  every sum. The daily rebuild of the branch keeps `seen` while the version and `fp` are
  unchanged, and restarts it when either changes — so an artifact replaced under the same version
  (a different trust-on-first-use hash) starts the week again. While the clock runs the PR keeps
  its version even when the vendor ships a newer one (the AWS CLI releases almost daily; chasing
  each would restart the clock forever), unless the newer one is lower or the base already has
  it. [scripts/merge-bot-prs.sh](../../scripts/merge-bot-prs.sh) will not merge a pin-bump PR
  whose marker is missing or unreadable, and will not merge one not marked `class=auto` before
  `seen` plus seven days. After that it merges on its next run. No step needs a human. Majors wait
  this clock too, on top of their vendor date.
- **Trust on first use for the three with no checksum.** `bump-pins.sh` downloads each
  architecture's artifact when it moves the version and records its sha256 as an `ARG` beside it;
  every build checks the download with `sha256sum --check --strict`. For the AWS CLI it first
  checks AWS's detached signature against the "AWS CLI Team" key in `scripts/keys/aws-cli.asc`,
  which must be exactly the key with AWS's documented fingerprint
  `FB5DB77FD5C118B80511ADA8A6310ACC4672475C`; an expired key is accepted (AWS lets its expiry lapse
  between renewals), a revoked one or any other key is not.
- **The other unhashed installs are hash-pinned too.** The libraries `ci-cloud` swaps into the
  Azure CLI's bundled Python were `>=` floors fetched fresh on every rebuild; they are now exact
  versions with every linux wheel's sha256 in `ci-cloud/az-overrides.txt`, installed with
  `--require-hashes --no-deps --only-binary :all:`, each a pin with PyPI's upload time as its
  release date. zizmor, which ran as `uvx zizmor` in a job that writes to the Security tab, is
  pinned the same way in `.github/zizmor-requirements.txt`.

**Consequences.**

- A tool with no vendor date reaches the images a week after this repository first saw it,
  instead of the same day. A major waits up to two weeks: seven days by its vendor date before it
  is proposed, then seven on its PR.
- A trust-on-first-use sum cannot prove the first download was genuine (except for the AWS CLI,
  whose signature is checked). What it does is pin it: a file substituted after the bump fails
  every build instead of being installed, and a rebuild of the PR's branch inside the cooldown
  that hashes a different file restarts its clock, where the PR shows it.
- An AWS CLI signed by a new key fails its bump, for a person to check the new key and pin it.
- A security fix in one of the Azure CLI's libraries now arrives a week after its release, through
  a pin-bump PR, rather than with the next daily rebuild.

**Revisit if** a vendor starts publishing a checksum or a trustworthy release date for one of the
three: move it to `sums` and its vendor date, and drop the trust-on-first-use row.

## Amendment (2026-10-17): vendor signatures on checksums files, and exceptions narrowed to a path

**Context.** Two things an automated merge relies on were weaker than they read.

- A `sums` bump takes its checksums from the vendor's checksums file, read from the same release
  as the artifact. That proves only that the two were published together: whoever can replace a
  release asset can replace both, and the bump would pin the substitute and merge it. Only the
  AWS CLI's signature was checked, because it was a trust-on-first-use download.
- An exception narrowed only by `purls` matches that package and version anywhere in the image.
  Trivy ANDs `paths` and `purls`, so with a path the entry excuses the copy it was written for;
  without one, the entry for urllib3 vendored inside pip would also excuse a fixable urllib3 of
  the same version installed next to it, with nothing in the gate to say so.

**Decision.**

- **Every vendor signature the bump can check is checked, before any checksum is read.** The
  `SIGS` table in `scripts/bump-pins.sh` pins, per signed file, the signature's URL and either a
  GPG key (file in `scripts/keys/`, primary fingerprint) or a Sigstore identity and OIDC issuer,
  exact rather than a pattern. terraform's `SHA256SUMS` is verified with `gpgv` under HashiCorp's
  key `C874011F0AB405110D02105534365D9472D7468F`; the `.sigstore.json` bundles on trivy's, syft's,
  grype's and cosign's checksums files with `cosign verify-blob`, as trivy's
  `reusable-release.yaml` at the release's own tag, anchore's `release.yaml` on `main` (which is
  where anchore releases from), and cosign's `keyless@projectsigstore.iam.gserviceaccount.com`
  (issuer `https://accounts.google.com`). Each identity was read from a current release's
  certificate and verified end to end before it was pinned. A missing, bad or wrong-identity
  signature fails the unit: an error row, nothing edited, no PR, nothing merged.
  `bump-pins.sh --check` (in lint) rejects an identity that is not exact, and a signed tool that
  reads any file with no signature row.
- **cosign comes from the action that already signs the images.** The pin-bump workflow installs
  it with `sigstore/cosign-installer`, at the same SHA and default cosign release as
  `build-image.yml` — no new action, and the installer checks that cosign against digests pinned
  in the action itself. It is never the cosign release a bump is moving to, and nothing the bump
  verifies is executed.
- **Exceptions with `purls` carry `paths`, or say why they cannot.** Where Trivy reports a path,
  the entry lists it: the .NET SDK 8.0.426 `deps.json` files in `ci-dotnet8`. Where it reports
  none — pip's vendored packages, read from `pip/_vendor/bom.cdx.json` under the aggregate
  `Python` target that site-packages shares — the entry keeps `purls` alone and must say so in
  `no_path`. `scripts/lint.sh` and `build-image.yml`'s exception step both reject `purls` with
  neither; the ignore file Trivy reads is unchanged apart from the added paths.

**Consequences.**

- A release whose checksums file was replaced, or re-signed by anyone but the vendor's pipeline,
  is not bumped; the error row says which signature failed. A vendor that changes its release
  workflow or signing identity fails its bumps too, for a person to check and update the row.
- kubectl, gitleaks, golang-migrate, osv-scanner, hadolint, actionlint and Composer are still
  taken on the strength of their checksums file alone: their vendors sign nothing the bump reads
  in a form it can check (docs/security.md, *Supply-chain pins*, has the reason for each).
- A purl-only entry still cannot tell pip's vendored copy from a site-packages copy of the same
  version: Trivy gives neither a distinguishing path. `no_path` makes that a reviewed decision, and
  for `ci-cloud`'s urllib3 it records that `az-overrides.txt` is what keeps the site-packages copy
  fixed.
- `ci-dotnet8`'s entries stop applying when an SDK patch release moves `sdk/<version>/`; the gate
  then lists those findings as inherited from the base image, and the entries need new paths.

**Revisit if** kubectl ships Sigstore bundles for its `.sha256` files, or another pinned vendor
starts signing its checksums: add its `SIGS` row. Or if Trivy reports a path for pip's vendored
packages: replace `no_path` with it.

## Amendment (2026-10-18): every vendor signature that exists is checked, per digest where that is what is signed

**Context.** The previous amendment left seven tools taken on their checksums file alone, on the
belief that their vendors signed nothing the bump could check. For four of them that was wrong,
and for a fifth the check was only expensive: osv-scanner publishes SLSA provenance as a Sigstore
bundle (`multiple.intoto.jsonl`) that cosign v3 verifies directly; hadolint, actionlint and
Composer publish GitHub artifact attestations for their release assets; and kubectl signs every
binary (a detached `.sig` and a Fulcio `.cert`), just not its `.sha256` file. What these sign is
the artifact's digest, not the checksums file, so a file-signature check cannot use them.

**Decision.**

- **Digest methods beside the file methods.** The `SIGS` table gains three methods whose check
  runs on each digest the unit would pin, after it is read and before anything is written:
  `slsa` (`cosign verify-blob-attestation --type slsaprovenance --digest`, the SLSA generator's
  identity pinned with the source repository, the tag and the push trigger, since every user of
  the generator shares its identity), `ghattest` (each attestation GitHub's API lists for the
  digest, tried with `cosign verify-blob-attestation --type slsaprovenance1 --digest` under the
  pinned identity and repository; one must verify), and `sigcert` (the binary downloaded,
  `cosign verify-blob --signature --certificate` under the pinned identity, and its sha256 equal
  to the pinned sum). Any digest that fails, an empty or failed API answer, or a missing bundle
  fails the whole unit: an error row, nothing edited.
- **Composer's sum is the attested one.** It was read from getcomposer.org's `sha256sum`, a
  second server's file, while the build downloads the phar from the GitHub release. The bump
  now downloads that phar, verifies its `.asc` under Composer's key (pinned by fingerprint
  `161DFBE342889F01DDAC4E61CBB3D576F2A0946F` in `scripts/keys/composer.asc`) and GitHub's
  attestation for exactly its digest, and pins that digest. This is a new integrity kind,
  `attested`: downloaded and hashed like trust on first use, but classified like `sums`, and
  `--check` refuses an `attested` download that has no digest row.
- **No new secret or permission.** The attestations API is read with the workflow's existing
  `GITHUB_TOKEN`, already in the bump step's environment for release dates; for public
  repositories it needs no permission, so the jobs keep theirs.
- **The Docker CLI comes from Docker's signed apt repository, not the static tarball.**
  `ci-tools` installs `docker-ce-cli` at an exact version (`DOCKER_CLI_VERSION`, the full
  `5:<v>-<rev>~debian.12~bookworm` string) from `download.docker.com/linux/debian bookworm stable`,
  trusted through a keyring whose fingerprint the build checks against `DOCKER_KEY_FINGERPRINT`
  (`9DC858229FC7DD38854AE2D88D81803C0EBFCD88`), as ci-cloud does Microsoft's; the trust-on-first-use
  sums go. Its bump unit is a new integrity kind, `apt`: the version string is read only after
  `InRelease` verifies with `gpgv` under that key (committed as `scripts/keys/docker.asc`, a gpg
  `SIGS` row with an inline signature) and each architecture's `Packages` matches the SHA-256 the
  signed file lists; a bad signature, a mismatched `Packages` or a missing architecture is an
  error row. The index carries no release date, so the unit keeps the first-seen cooldown and
  its bumps stay `review`: an `auto` bump merges with no clock of its own, which here would be no
  cooldown at all. The unit's version — what `check-pins.sh` reports, the drift and `--to` ask
  for, and the PR title and marker carry — is the upstream version and the Debian revision,
  without the epoch or the distro suffix (`5:29.9.0-1~debian.12~bookworm` is `29.9.0-1`). An
  upstream version alone would call `29.9.0-1` current with `29.9.0-2` published, and a packaging or
  security fix Docker ships only as a new revision would never be taken; so the bump reads exactly
  the revision asked for from the signed index, refuses an older one, and writes the full string.
- **The GPG keys are refreshed from their vendors, and an expired one no longer passes** (added
  2026-10-19, superseding the 2026-10-17 amendment's "an expired key is accepted"). Each key in
  `scripts/keys` has a row in a `KEYS` table naming its vendor's official copy (AWS's install
  guide, HashiCorp's `.well-known/pgp-key.txt`, Docker's `linux/debian/gpg`; `-` for Composer,
  which publishes none). Before it verifies anything, `bump-pins.sh` fetches that copy, requires
  exactly the pinned primary key, merges it into the committed key with gpg (only what the key
  itself signed can be added) and verifies against the merge; a revocation is an error row, and an
  unreachable vendor a warning. `EXPKEYSIG` and `EXPSIG` then fail every gpg row, detached as well
  as inline, so a lapsed key fails closed while a renewed one verifies. A merged key with anything
  new is written back to `scripts/keys` by the bump that used it, and otherwise by a daily
  `signing-keys` pull request (*Refresh vendor signing keys*, `bump-pins.sh --refresh-keys`), so
  the committed copies follow renewals and revocations without a person.

**Consequences.**

- Of the pinned release binaries, only gitleaks and golang-migrate are still taken on their
  checksums file alone (no signature asset, no attestation), and the AWS CLI (signed, but no
  checksum) and gcloud stay trust on first use. The Docker CLI is no longer among them.
  docs/security.md, *Supply-chain pins*, has each reason; the previous amendment's list is
  superseded.
- A kubectl bump downloads both binaries (about 120 MB) and needs Rekor and Sigstore's TUF root
  online, as the GitHub runners have; elsewhere it fails closed.
- A vendor that moves to another release workflow, another SLSA generator version or another
  signing key fails its bumps, for a person to check and update the row. hadolint's identity is
  its workflow on `master`, so its attestations prove the build came from that branch, not from
  the release tag.
- The `bundle_url` form of an attestation is snappy-compressed; it is decoded with `python3`, so
  a runner without it can still use inline bundles but not those.

**Revisit if** gitleaks or golang-migrate start attesting their releases (add `ghattest` rows),
kubectl ships bundles for its binaries or `.sha256` files, or GitHub stops returning inline
bundles and python3 is not on the runner.

## Amendment (2026-10-19): no bump-managed pin lives in a workflow file

**Context.** The limit the merge bot only expected turned out to bite one step earlier, in the
pin-bump bot. It pushes its `pin-bump/<tool>` branches with `GITHUB_TOKEN`, and GitHub refuses any
push made with that token that changes a file under `.github/workflows/`, since the token can never
hold the `workflows` permission. Two hand-pinned tools were pinned in a workflow step's `env:`:
osv-scanner (`OSV_SCANNER_VERSION`, `OSV_SCANNER_SHA256` in `build-image.yml`) and the gitleaks
copy of the git history scan (`GITLEAKS_VERSION`, `GITLEAKS_SHA256` in `security.yml`). The daily
run found the osv-scanner bump, verified it, and then failed with "push refused (exit 1)". The
gitleaks bump would have failed the same way.

**Decision.**

- **The pins move to `.github/tool-pins.env`,** one plain `KEY=value` line per key, under a header
  saying what the file is and that the pin-bump bot maintains it. `bump-pins.sh` and
  `check-pins.sh` read and write it as they do a shell `KEY=` pin.
- **Each step reads the file as data from its checkout, never by sourcing it.** It takes exactly
  one `KEY=` line per key, the whole line matching `KEY=<value>` with the value a dotted version or
  64 hex digits, into plain shell variables (not `$GITHUB_ENV`), and fails before any download if
  a key is missing, repeated or malformed. Both jobs already check out the repository.
- **`bump-pins.sh --check` refuses a pin under `.github/workflows/`,** for every kind of row
  (version, checksum, download, apt), so a tool cannot be pinned back into a workflow where its
  bump could never be pushed. Lint runs the check on every PR. GitHub Action SHA pins stay with
  Dependabot and are not affected.
- **`tool-pins.env` is a pipeline input of `build-and-push.yml`:** in its push path filter and in
  the plan's full-rebuild list, as the secret gate's two files are, since `build-image.yml` reads
  osv-scanner's pins from it on every image. `security.yml` has no path filter, so it runs on
  every change anyway.

**Consequences.**

- The osv-scanner and gitleaks bumps reach a pull request like any other, and none of the pin
  bumps changes a workflow file, so the merge bot's `workflows` limit concerns only Dependabot's
  action bumps.
- A change to `tool-pins.env`, gitleaks's included, rebuilds every image, as a change to
  `build-image.yml` did for osv-scanner before. A gitleaks bump rebuilt `ci-security` already; it
  now rebuilds the rest too.
- The two workflow steps carry the same few lines of reader; a third tool pinned this way copies
  them.

## Amendment (2026-12-11): the update branches are pushed with a GitHub App token

**Context.** Pin bump and the image lifecycle pushed their branches and opened their PRs with the
workflow's `GITHUB_TOKEN`. GitHub starts no workflow for what that token does, so both dispatched
CI by hand (`workflow_dispatch`), and the base branch policy does not count a dispatched run as the
required check of a pull request. The `pull_request` runs that were started instead were held as
*action required* for a maintainer to approve, once per head commit, and until someone clicked, the
merge bot reported "base branch policy" and merged nothing. The approval was a manual step in a
workflow meant to need none, and a daily rebuild of a branch voided it again.

**Decision.**

- **A GitHub App's installation token pushes and opens PRs, when one is configured.**
  `pin-bump.yml` and `image-lifecycle.yml` mint it with `actions/create-github-app-token`, pinned
  to a commit SHA like every action here, in the job that pushes. It is scoped to this repository
  alone (the action's default when `owner` and `repositories` are unset), to `contents: write` and
  `pull-requests: write` (Metadata read is implicit), lives for that job and is revoked at its end.
  What an App token pushes or opens starts workflows like a person's, so the `pull_request`
  runs of Build and Push and Security start by themselves and are not held for approval.
- **Nothing is dispatched in that mode, after a push or ever.** The branch's CI is the PR's own,
  started by the push, and a dispatch too would run all of it twice. The scripts
  take `GH_TOKEN_IS_APP=1` from the workflow and skip it; `GH_TOKEN` is the App token for the push,
  the PR create and edit, and the label.
- **The heal re-pushes in App mode, and dispatches only in the fallback.** A dispatched run does
  not satisfy the ruleset's required checks, so dispatching a head that has none of its own would
  leave the merge held on its `pull_request` runs. In App mode a head commit that has, for Build
  and Push or for Security, no `pull_request` run that is neither cancelled nor *action required*
  (listed through `actions/runs?head_sha=<sha>&event=pull_request`, whatever the check runs say) is
  not healed: its branch is rebuilt from `main` and pushed with the App token, which starts those
  runs. The first-seen date and values digest carry over, so a review bump's cooldown does not
  restart. That covers a head pushed with `GITHUB_TOKEN` before the App existed (every open PR on
  the day this was adopted: its dispatched check runs are present, its `pull_request` runs are
  absent or held), and one pushed by the App whose `pull_request` run was cancelled or never
  started. A head whose `pull_request` runs exist, red or still running, is left alone. In the
  fallback mode the heal is unchanged: the workflows whose check runs never reported are
  dispatched again. The `pull_request` run reads and the dispatch use the workflow's own token,
  passed as `GH_WORKFLOW_TOKEN`, so the App needs neither `actions` nor `checks`.
- **Fallback, exactly as before.** With the repository variable `BOT_APP_ID` or the secret
  `BOT_APP_PRIVATE_KEY` empty, no token is minted and the scripts run with `GITHUB_TOKEN` and
  dispatch after each push, and heal by dispatching. A configured App whose token cannot be minted fails the run before
  anything is written; it never falls back silently, because a fallback that quietly
  reintroduces the approval wait would look like a working pipeline.
- **The merge bot also accepts that App's PRs, and only that App's.** The author of a PR opened
  with the token is `<app-slug>[bot]` (account type `Bot`), not `github-actions[bot]`. The
  repository variable `BOT_APP_SLUG` names it; when set, `merge-bot-prs.sh` takes a `pin-bump/*` or
  `lifecycle/*` PR by that exact login with type `Bot`, next to those by `github-actions[bot]`. No
  wildcard, no other login, no `dependabot/*` branch, no malformed slug. The two update jobs check
  that `BOT_APP_SLUG` equals the slug the token action reports, and fail before pushing otherwise,
  so a typo cannot open PRs nobody merges. `image-lifecycle.sh` applies the same login when it
  closes a lifecycle PR that is no longer due. The refresh-marker comments stay trusted only from
  `github-actions[bot]`: the merge bot posts them with its own token, and neither script that
  uses the App writes one.
- **Commit identity does not change.** Every commit is still authored and committed as
  `github-actions[bot]` (`BOT_NAME`, `BOT_EMAIL`), so the foreign-commit guards in the three
  scripts, which read that email, are unaffected, and so is the rule that a commit by anyone
  else makes a branch hands-off. Open PRs authored by `github-actions[bot]` keep merging and are
  updated by the App from the next run on: writing to another bot's PR needs only `pull-requests:
  write`.
- **The App is never given `workflows`,** and the existing rule stands that no bump-managed pin
  lives in a workflow file ([2026-10-19](#amendment-2026-10-19-no-bump-managed-pin-lives-in-a-workflow-file)):
  a push that changed `.github/workflows/` is refused as before, and `image-lifecycle.sh` still
  stops before one. Nor is the merge bot given the App: it merges with `GITHUB_TOKEN`, as it did.

**Consequences.**

- Bot PRs run their required checks as `pull_request` runs with no click, so the merge bot's
  "base branch policy" wait ([pipeline.md](../pipeline.md#automatic-updates)) should not occur for
  them. If it still does, the App's runs are being held for another reason: look at the PR's
  Checks tab.
- One more credential exists: the App's private key, a repository secret read by two jobs that run
  from `main` only. Its blast radius is this repository's contents and pull requests, for as long
  as the key is valid; rotate it on the App's page. Setup, verification and rollback (delete the
  variable or the secret) are in [pipeline.md](../pipeline.md#the-github-app-for-bot-branches).
- A bump branch gets one CI run per push instead of one dispatch, and its checks are those of a
  pull request, so `Dependency review` runs as itself and not as the dispatch variant.
- The PR body says which way CI was started, according to the mode of the run that wrote it.

**Revisit if** GitHub stops holding runs that `GITHUB_TOKEN` starts, or lets the workflow token's
events trigger workflows; the App and the second token can then go.
