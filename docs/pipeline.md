# Build pipeline

How an image gets from a `Dockerfile.ci` to `ghcr.io`: where the base comes from, what a pull
request runs, which images a run builds, how the multi-arch index is assembled, what the tags
mean, and how pinned versions are kept current. The security checks along the way are in
[security.md](security.md); the reasoning is recorded in the [ADRs](adr/README.md).

- [Overview](#overview)
- [Mirrored upstream base](#mirrored-upstream-base)
- [PR validation and linting](#pr-validation-and-linting)
- [Which images a run builds](#which-images-a-run-builds)
- [Architectures](#architectures)
- [Tags and rebuilds](#tags-and-rebuilds)
- [Digests and `digests.json`](#digests-and-digestsjson)
- [Pin drift](#pin-drift)
- [Automatic updates](#automatic-updates)
- [Image lifecycle](#image-lifecycle)

## Overview

The image list lives in one place: [.github/images.json](../.github/images.json), an array of
`{image, version, mirror, upstream}` entries.
[build-and-push.yml](../.github/workflows/build-and-push.yml) reads it and calls the reusable
per-image pipeline in [build-image.yml](../.github/workflows/build-image.yml) once per entry
([ADR 0002](adr/0002-images-json-reusable-workflow.md)). For each image a run builds: mirror the
base (on `main`), build and smoke-test each architecture on a native runner, scan and gate, push
each architecture and check that what was pushed is layer for layer the image that was tested,
merge the per-arch digests into one multi-arch index, sign and attest it, and verify the result. Adding an image is covered in
[CONTRIBUTING.md](../CONTRIBUTING.md#adding-another-image).

## Mirrored upstream base

The workflow copies the upstream base into `ghcr.io` before building
([ADR 0001](adr/0001-mirror-upstream-bases.md)):

Each [images.json](../.github/images.json) entry names both: `upstream` is the base on Docker Hub
or MCR, and `mirror` is its copy under `ghcr.io/greenblacked`, one `mirror-*` package per upstream
repository with the upstream tag unchanged. For example:

| Mirror | Upstream |
|---|---|
| `ghcr.io/greenblacked/mirror-node:22-trixie-slim` | `node:22-trixie-slim` (Docker Hub) |
| `ghcr.io/greenblacked/mirror-debian:trixie-slim` | `debian:trixie-slim` (Docker Hub) |
| `ghcr.io/greenblacked/mirror-dotnet:10.0-noble` | `mcr.microsoft.com/dotnet/sdk:10.0-noble` (MCR) |

`scripts/image-lifecycle.sh check` (run by `scripts/lint.sh`) fails if a mirror does not carry its
upstream's tag, or a `Dockerfile.ci`'s `ARG BASE_IMAGE` default is not the entry's `upstream`.

Builds then use the mirror, so they do not depend on Docker Hub availability or rate limits. The
Dockerfile takes a `BASE_IMAGE` build arg that defaults to upstream, so local builds still work
without authenticating to `ghcr.io`; CI overrides it with the mirror.

**The copy is by digest, not by tag.** The `mirror` job resolves each upstream tag to a digest
first, mirrors that exact digest (not the tag a second time), and then verifies the mirror
resolves back to it — failing the run rather than publishing on an unverified copy. This closes
the one integrity gap the rest of the pipeline doesn't have: every action is SHA-pinned and every
downloaded binary — including each lint engine — is checksum-verified, but until this check
existed the base image itself was copied purely by trusting whatever a mutable tag happened to
resolve to at copy time, with no record of which bytes were actually mirrored. Every publish run
records one `{upstream, tag, digest}` object per distinct base — into the run summary and into a
machine-readable **`bases` artifact** (`bases.json`), the mirror-boundary counterpart to
[`digests.json`](#digests-and-digestsjson) — so "were we affected by an upstream compromise during
window X" is answerable later without a rebuild.

This is deliberately scoped to the mirror boundary only. The Dockerfiles' `ARG BASE_IMAGE`
defaults (`python:3.13`, `node:22`, `golang:1`, …) stay tag-based on purpose — that's what lets
the daily rebuild pick up upstream patches — freezing those to a digest would break the update
mechanism this repo depends on.

The `mirror-*` packages are kept public like the `ci-*` images: they are byte-identical copies of
images already public on Docker Hub, so privacy buys nothing. A new one comes out public like any
new package ([Visibility and authentication](images.md#visibility-and-authentication)), and the
mirror job checks each one anonymously after mirroring. That check is a warning, not a gate, and
it is time-boxed to four minutes: only this repository's build jobs pull the mirrors, and they log
in first, so a private mirror breaks nothing, and failing would hold back every image's publish.
If a build ever fails to pull a private mirror, grant this repository Read on the package via
*Manage Actions access*.

Pull requests never touch the mirrors: PR builds use the upstream base directly, so a PR run
cannot mutate registry state — and the first PR adding a new image does not need its mirror to
exist yet.

The base a build used is also the vulnerability gate's second baseline. After the build,
`build-image.yml` resolves that same reference (one job-level `BUILD_BASE_IMAGE` value feeds both
the `BASE_IMAGE` build arg and the gate) to its per-arch digest with `scripts/vuln-baseline.sh
--upstream`, scans it like the published image, and hands it to `scripts/vuln-gate.sh`: findings
the base image carries are *inherited from the base image* and never block
([security.md](security.md#tests-and-security-scanning), [ADR 0008](adr/0008-self-updating.md#amendment-2026-10-14-the-base-image-is-a-second-baseline)).
On `main` that is the mirror, read with the build job's registry login; elsewhere the public
upstream, read anonymously. If it cannot be read or scanned, the gate runs without it.

## PR validation and linting

A PR runs the full per-image pipeline — build both architectures natively, smoke test, all five
Trivy scans, both gates, the OSV report — for **every image the `plan` job selects** (the changed
ones, or all of them when the pipeline itself changed; see
[Which images a run builds](#which-images-a-run-builds)), with every registry write skipped.
Publishing (mirror push, digest push, manifest tagging) happens only on `main`. A run dispatched
on another branch builds the images that branch changes, from upstream bases, with no registry
writes.

A `lint` job runs first and cheaply, so a typo never spends runner minutes on multi-arch builds:
**hadolint** on every `*/Dockerfile.ci` (DL3008 is ignored inline — apt pins would go stale and
break the daily rebuild, which is the actual update mechanism; DL3006 is ignored inline on the
`FROM ${BASE_IMAGE}` lines — the ARG default is tagged, hadolint just can't resolve it),
**actionlint** on the workflows, and **shellcheck** on every `*/test.sh` (SC2016 is ignored per
file — check strings are deliberately single-quoted so they expand inside the container, not on
the host). `make lint` runs the same battery locally; see
[Building and testing an image locally](images.md#building-and-testing-an-image-locally).

**Dependabot** ([.github/dependabot.yml](../.github/dependabot.yml)) keeps the workflow's action
pins current with daily PRs. It also watches each image's `ARG BASE_IMAGE`, but on these tags it
can only propose a different runtime line, which it is told to ignore, so base images move with
the daily rebuild instead ([Automatic updates](#automatic-updates)). Because PR validation runs
the full build/test/scan stack, a Dependabot bump arrives pre-verified, and it then merges itself.

Which four checks a pull request is merged on, and why `CI result` stands in for every per-image
job, is in [Required checks](security.md#required-checks).

## Which images a run builds

A push or pull request builds **only the images whose directories changed** (a pull request that
changes none, and no pipeline file, builds nothing) — a one-line fix to `ci-ruby34` does not
rebuild every other image or move `latest` on them. Changing the pipeline itself (either
workflow file, `images.json`, the seven scripts `build-image.yml` runs, or the secret gate's two config files) rebuilds everything; a
change to `.github/vuln-exceptions.json` rebuilds the images whose entries changed. A
`workflow_dispatch` on a branch other than `main` is planned the same way as a pull request,
against where the branch left `main`. That is how the automated update PRs get their checks
([Automatic updates](#automatic-updates)), so a kubectl bump builds `ci-tools` and `ci-cloud` and
nothing else. An [image lifecycle](#image-lifecycle) pull request that adds or retires an image
changes `images.json`, so it builds everything; one that only announces a deprecation changes no
image and builds nothing. The daily schedule and a `workflow_dispatch` on `main` always rebuild everything —
the rebuild is the security-update mechanism and is never narrowed. Every ambiguous case (force-push, missing diff base) falls back
to the full list: over-building costs minutes, under-building leaves a stale published image
nobody notices. The chosen set is printed in the `plan` job's summary.

Pushes to `main` are path-filtered: the `paths:` filter is the glob `ci-*/**` (plus the pipeline
files). Pull requests are not path-filtered, so that the required `CI result` check always
reports.

## Architectures

The tag is a multi-arch manifest list, so `docker pull` and `container:` resolve the right
architecture automatically — including natively on an Apple Silicon machine, with no
`--platform linux/amd64` and no emulation.

Each architecture is built, smoke-tested, and scanned on a **native runner** (`ubuntu-latest` for
amd64, `ubuntu-24.04-arm` for arm64), then a `merge` job assembles the manifest list from the
per-arch digests. Nothing is tagged until every architecture has passed its own gate.

This is deliberately not a QEMU build. Emulating the larger images' apt layers would be
extremely slow — `ci-node22`'s Playwright dependency expansion alone pulls in around 99 packages
on top of the 11-package shared baseline — and multi-platform builds cannot `load:` into the
Docker daemon, so the arm64 image could not be smoke-tested or scanned before publishing. arm64
runners are free for public repositories, which makes the native path both faster and better
tested.

Each published index is also asserted to contain **both** platforms before the merge job goes
green — a one-architecture manifest is exactly the failure nobody notices until an Apple Silicon
machine pulls it.

Pinning a digest still works normally: pin the manifest-list digest from the run summary, and it
stays correct on both architectures.

## Tags and rebuilds

- **`<codename>-v1`** — `bookworm-v1`, `trixie-v1`, `noble-v1`, and `resolute-v1` once an image
  is built on Ubuntu 26.04 — is a rolling contract line; each image carries exactly one, per the
  [image catalog](../README.md#image-catalog). The daily
  rebuild moves it to a fresh digest carrying distribution security updates, plus whatever the
  upstream runtime base picked up. It is bumped to `v2` only when the *contents* of the image
  change — a tool added or removed. Determinism in production comes from pinning a digest, not
  from the tag.
  - A **distribution migration** moves an image to a new line instead of changing the old one
    under it. The old line is then frozen at its last digest: it stays pullable, and nothing
    rebuilds, re-scans or re-tags it. The images that moved from Bookworm to Trixie in October
    2026 left `bookworm-v1` that way ([The Trixie migration](images.md#the-trixie-migration)).
  - For `ci-rust` and `ci-go` the line is rolling in one extra respect: the **language toolchain
    minor moves too**, because those images track `rust:1-trixie` and `golang:1-trixie`
    ([why](images.md#go-and-rust)). That is a deliberate exception to "contents change ⇒ bump to
    v2" — under the strict reading every upstream Rust release would need a new tag, which would
    make the contract line meaningless for exactly the two images whose upstreams have no support
    lines. The guarantee those two carry is *current stable of a 1.x-compatible language*, not a
    fixed minor. If you need a fixed minor, pin a digest, or pin the toolchain per project with a
    `rust-toolchain.toml` or a `toolchain` directive in `go.mod`.
- **`latest`** exists for testing. Never use it in a protected deployment job.
- **Renamed or removed images keep their old package.** GHCR does not delete a package when this
  repository stops building it, and nothing in the pipeline can: the package simply drops out of
  the daily rebuild and the Trivy re-scan while staying published and pullable. It then quietly
  accumulates unpatched CVEs, and a consumer still pointing at it sees a working pull and no
  signal at all. **Deleting the old package is therefore part of a rename, not an optional
  tidy-up.** `ci-rust185` and `ci-go125` were retired this way and should be deleted from the
  package settings. The same applies to images retired at end of support, such as
  [`ci-dotnet8` and `ci-dotnet9`](images.md#deprecated-ci-dotnet8-and-ci-dotnet9), and to every
  image the [image lifecycle](#image-lifecycle) retires: its pull request says so.
- **`<commit-sha>`** identifies the exact build.

Every image rebuilds on every push to `main` touching any image directory, daily on a schedule,
and on demand via *Run workflow*. A merge made by automation triggers no push build, so the merge
bot dispatches a full rebuild on `main` after merging
([Automatic updates](#automatic-updates)).

**Why the rebuild actually refreshes anything.** "The rebuild carries Debian security updates"
holds only if `apt-get update && apt-get upgrade` genuinely re-runs, and a build cache will happily
reuse that layer forever. It did: for a period every rebuild re-tagged images whose packages were
installed whenever the cache was first written, and the repository's central claim was quietly
false until the vulnerability gate caught fixable postgresql CVEs in `ci-db` that an upgrade would
have fixed had it run at all. The gate was right; the cache was hiding the fix.

The GHA layer cache is therefore scoped per **UTC day**, so the apt layer cannot outlive a day.
Weekly scoping was the first attempt and proved too coarse: Trivy's database refreshes daily, so
between one rebuild and the next the gate could learn about a fix the cached layer was unable to
fetch — which is exactly what happened when Debian published `linux-libc-dev` 6.1.187-1 mid-week
and every pull request failed on 63 findings nobody could act on. Matching the cache epoch to the
database cadence closes that window. The cost is one cold build per image on each day anything
builds, which on a normal day is the scheduled rebuild — and that one wants to be cold.

> **Watch out:** GitHub disables scheduled workflows after 60 days with no repository activity.
> The automated updates normally count as activity, but if they stop, the daily rebuild then stops
> silently while the image goes stale. If the last run is old, trigger the workflow manually to
> re-enable the schedule.

## Digests and `digests.json`

Each build prints the digest to pin, in its run summary under the Actions tab — and every publish
run also uploads a machine-readable **`digests` artifact** (`digests.json`, an array of
`{image, version, digest}`), so pinning can be automated instead of copied by hand:

```bash
run=$(gh api 'repos/greenblacked/github-base-images/actions/workflows/build-and-push.yml/runs?branch=main&status=success&per_page=1' \
  --jq '.workflow_runs[0].id')
gh run download "$run" -R greenblacked/github-base-images -n digests
jq -r '.[] | select(.image == "ci-node22") | .digest' digests.json
```

A change-detection run's `digests.json` covers only the images that run rebuilt; a scheduled run,
or one dispatched on `main`, always covers all of them. A run in which some image failed still
aggregates the ones that published and verified — its summary says how many of the planned images
that is — but the run is red, so the `status=success` query above will not pick it.

The digest is the manifest-list digest, so one pin covers both architectures. Having pinned it,
verify it before running it: see [Verifying a signature](security.md#verifying-a-signature).

## Pin drift

Most of this repository's supply chain is watched by something: Dependabot tracks the action
pins, the daily rebuild re-resolves each Dockerfile's floating `ARG BASE_IMAGE` tag, and the
rebuild plus the Trivy gate cover the OS packages and the libraries the images carry. Its config carries a seven-day `cooldown` on every
ecosystem — nothing is adopted the day it ships, since the window between publication and
discovery is exactly when a same-day bump would pull in a compromised release — and one `groups`
rule for `github/codeql-action`, whose `init`, `analyze` and `upload-sarif` subpaths are one action
on one SHA. Without the grouping Dependabot opens a PR per subpath, and since CodeQL rejects `init`
and `analyze` on different versions, two of the three fail by construction while the third passes
as a third of a change.

The tools installed as pinned release binaries — Terraform, kubectl, the AWS CLI, the Docker
client, gcloud, Composer, Playwright, npm, the json gem in `ci-ruby40`, the five scanners in
`ci-security` (and the second gitleaks in `security.yml`), the osv-scanner binary the pipeline
itself runs (those two pinned in `.github/tool-pins.env`, which the workflows read), and the
hadolint and actionlint engines in `scripts/lint.sh` — were the gap: nothing
read them, so they moved only when a human remembered. An audit found six behind at once.

[pin-drift.yml](../.github/workflows/pin-drift.yml) closes that gap. Daily, it compares every
pinned version against the version its vendor currently ships and maintains **one** tracking issue
— opened when something falls behind, updated while it stays behind, closed automatically once
every pin is current.

It reports rather than gates. Drift is not a broken build; it is a bump to make through the
normal PR path, with a fresh checksum. Failing builds over it would just teach people to ignore a
permanently red repository. Since [automatic updates](#automatic-updates), the bump is made for
you, and the issue is mainly a record of what is still open.

The issue is only as fresh as its last daily run, so re-dispatch the workflow before working
from the table by hand — more than once a bump has been prepared against a version already
superseded. The lint engines are in it too: `HADOLINT_VERSION` and `ACTIONLINT_VERSION` in
`scripts/lint.sh`, each with its per-platform checksums as named variables beside it. They used to
be worse. CI ran `hadolint-action`, which bundles its own hadolint binary, so its version was
coupled to `HADOLINT_VERSION` with nothing enforcing it, and twice a Dependabot PR moving only the
action was green while putting local and CI on different linters. The `lint` job now runs
`scripts/lint.sh` itself, so there is one pinned version of each engine, in one file; the comments
above the pins and above the `lint` job in `build-and-push.yml` record that history.

```bash
./scripts/check-pins.sh              # the same check, locally
```

How to bump a pin, including its checksums, is in
[CONTRIBUTING.md](../CONTRIBUTING.md#what-does-not-belong-in-an-image).

## Automatic updates

Each image stays current without anyone watching it ([ADR 0007](adr/0007-automatic-updates.md),
[ADR 0008](adr/0008-self-updating.md)). Every update arrives as a pull request that runs the full
pipeline and the four [required checks](security.md#required-checks). It merges itself once all
four are green, and is published the same hour. Nothing merges red.

**Where the updates come from.** Base images come from the daily rebuild, not from Dependabot.
Each `ARG BASE_IMAGE` is a floating tag (`python:3.13-slim-trixie`, `golang:1-trixie`), and
the rebuild re-resolves it through the [mirror](#mirrored-upstream-base) every day, so upstream's
patch releases arrive that way. On tags of that shape the only versions Dependabot could propose
are a different runtime line (Python 3.14, Node 25, Go 2), which its docker entries ignore, so in
practice they propose nothing. They stay as a safety net: no update may change what an image is,
and a new line is a new image. Dependabot, daily, keeps the action pins current. And
[pin-bump.yml](../.github/workflows/pin-bump.yml), daily after pin drift, for the hand-pinned tools.
For each tool that is behind, it opens (or refreshes) one PR on a `pin-bump/<tool>` branch, with
the version and its checksums rewritten by `scripts/bump-pins.sh`. Pins kept in more than one
place move together: kubectl in `ci-tools` and `ci-cloud`, Composer in every PHP image, gitleaks
in `ci-security` and `.github/tool-pins.env` (the copy `security.yml` runs), npm and Playwright in
every Node image. No bump-managed pin lives under `.github/workflows/`: the bot's token, the
workflow token or the App's (never granted `workflows`), cannot push a change to a workflow file, so a tool a workflow step
downloads itself (gitleaks in `security.yml`, osv-scanner in `build-image.yml`) is pinned in
`.github/tool-pins.env` as plain `KEY=value` lines, and the step reads it from its checkout: exactly
one line per key, a value of the right shape, or the step fails. `bump-pins.sh --check` (run by
lint) refuses a pin under `.github/workflows/`. Which images carry a
pin is read from the Dockerfiles of the images in `images.json`, so an image the lifecycle adds or
retires needs no change to the pin tooling. Wherever the vendor publishes one, every checksum is
read from the vendor's own checksums file or registry record for that version (for the Python
libraries in `ci-cloud/az-overrides.txt` and the zizmor in `.github/zizmor-requirements.txt`,
PyPI's sha256 for every linux wheel, installed with `pip --require-hashes`). Where the vendor signs
that checksums file — terraform (HashiCorp's GPG key), trivy, syft, grype and cosign (Sigstore
bundles, verified with cosign against each vendor's pinned release identity) — the signature is
verified first. Where the vendor signs the artifacts instead, each digest is verified before it is
written: osv-scanner's against its SLSA provenance, hadolint's, actionlint's and Composer's
against their GitHub artifact attestations (Composer's sha256 is hashed from the release phar and
pinned only once its attestation and GPG signature verify), and kubectl's by verifying each
binary's signature and matching its sha256. A missing or wrong signature or attestation fails the
bump ([Supply-chain pins](security.md#supply-chain-pins)). The Docker CLI is pinned by its
exact package version in Docker's signed apt repository — drift and bumps compare its upstream
version and Debian revision (`29.9.0-1` for `5:29.9.0-1~debian.13~trixie`), so a fix shipped only
as a new revision is not missed — which the bump reads only from the
signed index: `InRelease` verified with `gpgv` under Docker's key, pinned by fingerprint, then each
architecture's `Packages` against the hash the signed file lists. apt checks the same chain, and
each `.deb`, at build time. The two vendors that
publish none — the AWS CLI and gcloud — get a **trust-on-first-use**
sha256 instead: `bump-pins.sh` downloads each architecture's artifact and records the hash of what
it got, after checking AWS's detached signature against AWS's key, pinned by fingerprint in
`scripts/keys/`, for the AWS CLI. Every build, the daily rebuilds included, then checks the
download against that sum with `sha256sum --check --strict`, so a file substituted later fails the
build instead of being installed. Every GPG key in `scripts/keys/` is refreshed from its vendor's
official copy before it is used (so a renewed key verifies and an expired or revoked one fails),
and a refreshed key is committed by the bump that used it, or by a daily *Refresh vendor signing
keys* PR (`pin-bump/signing-keys`, `auto`) when no bump is due
([Supply-chain pins](security.md#supply-chain-pins)).

Nothing is adopted the day it ships. A release with a vendor date (a GitHub release, HashiCorp,
npm, RubyGems, PyPI) is not bumped until it is seven days old; for a GitHub release that date is
the later of its publication and the newest upload of any of its assets, so an asset replaced
after publication restarts the wait. A release date that cannot be established — a 404, an API
that does not answer, a date that does not parse — defers the bump too: the cooldown fails closed.
The tools with no vendor date to measure from use the PR's own **first-seen clock**: the marker
at the end of the PR body records `seen=YYYY-MM-DD`, the day pin-bump first proposed that exact
version, and a digest of every value the bump wrote. The daily rebuild of the branch keeps the
date while the version and those values are unchanged, and restarts it when either changes (a new
version, or an artifact re-uploaded under the same version, whose hash then differs). While its
clock runs, the PR stays on its version even if the vendor ships a newer one, so a vendor that
releases daily cannot keep resetting it; the newer version follows once it has merged. The merge
bot will not merge a `review` PR before `seen` plus seven days, and merges it on its first run
after that with no human step. Someone who controls the vendor's download channel can set any
release date they like, but not the day this repository first saw the release.

| Pin-bump class | When | Outcome |
|---|---|---|
| `auto` | vendor checksum, signed apt index or registry integrity, not a major version, released 7+ days ago by its vendor date | merges itself once green |
| `review` | no vendor checksum (AWS CLI, gcloud: trust-on-first-use), no vendor release date (the Docker CLI's apt index carries none), or a major version | labelled `needs-review` as information; merges itself once green **and** 7 days after its PR first carried that version |
| deferred | released less than 7 days ago, or its release date could not be established | no PR until it is 7 days old by a date that can be read |

**How CI starts on a bot branch** depends on the token that pushes it
([ADR 0008](adr/0008-self-updating.md#amendment-2026-12-11-the-update-branches-are-pushed-with-a-github-app-token)):

- **With the GitHub App configured** ([setup below](#the-github-app-for-bot-branches)), pin bump and
  image lifecycle push their branches and open and edit their PRs with a short-lived installation
  token of that App, which is scoped to this repository and to contents and pull requests
  write. What an App token pushes or opens starts workflows like anyone's, so the `pull_request`
  runs of Build and Push and Security start by themselves, with no maintainer's click, and
  nothing is dispatched after a push (a dispatch too would run CI twice). The PR's author is then
  `<app-slug>[bot]`. The commits stay `github-actions[bot]`'s.
- **Without it** (the variable or the secret is empty), the workflow token is used, as before the
  App existed. A push made with it starts no workflow, and a `pull_request` run it does start
  can wait as *action required* for a maintainer's click, which the base branch policy then holds
  the merge on. So pin bump and the lifecycle dispatch *Build and Push to GHCR* and *Security* on
  the branch, and their check runs land on the PR's head commit. The dispatched build is planned like a pull
  request and builds only the images the bump touches
  ([Which images a run builds](#which-images-a-run-builds)). For the same reason, `Dependency
  review` also runs on a dispatch from any branch but `main`, comparing it with `main`
  ([Repository security checks](security.md#repository-security-checks)).

The heal below depends on the mode too, because a dispatched run does not satisfy the branch
ruleset's required checks ([Security](security.md#required-checks)). Without the App, it dispatches
CI for a head commit whose required checks never reported (a lost dispatch, say). With the App it
never dispatches: a head with no `pull_request` run of Build and Push or of Security that is
neither cancelled, stale nor *action required* is rebuilt and pushed with the App token, which
starts them. That includes a PR that was already open when the App was adopted, pushed with the
workflow token, whose dispatched checks are green but whose `pull_request` runs are held or
missing. An up-to-date head is rebuilt as of the day it was built, so a re-push changes no dated
field (a deprecation's announcement date, a retirement's date). A run that failed to start
(`startup_failure`) counts as present, so it is not re-pushed every day, but the row says so. A
head that was already pushed with the App token (recorded in the PR body) and still has no usable
run is not pushed again: the row is an error saying App pushes appear to be held. The
reads and the dispatch use the workflow's own token: the App is given neither `actions` nor
`checks`.

**Merging.** [merge-bot-prs.yml](../.github/workflows/merge-bot-prs.yml) is started by:

- **the bot branch's own CI.** Build and Push and Security end with a `request-merge` job that
  dispatches the merge bot when they ran on a `pin-bump/*`, `lifecycle/*` or `dependabot/*`
  branch by dispatch. GitHub starts no `workflow_run` for a run that a `GITHUB_TOKEN` dispatch
  started, which is how every bot branch's CI is started, so the `workflow_run` trigger never
  sees these. A dispatch made with `GITHUB_TOKEN` does start a run. Whichever of the two finishes
  second finds all four checks complete. (A branch pushed with the App token has `pull_request`
  runs instead, which `workflow_run` does follow, so the merge bot hears of them without this.)
- **daily backstops:** the scheduled rebuild on `main`, pin bump and image lifecycle each dispatch
  it at their end;
- **`workflow_run`**, when Build and Push or Security finishes on a pull request or on `main`
  (not for a run Dependabot started, whose token is read-only);
- **the hourly schedule**, a backstop only: GitHub delays and drops scheduled runs under load;
- **a person**, from *Actions*.

Dependabot PRs rely on the hourly schedule and the daily backstops: their own CI runs with a
read-only token and cannot dispatch anything. For every open `dependabot/*` PR by
Dependabot, and every `pin-bump/*` and `lifecycle/*` PR by `github-actions[bot]` or by the one
App named in the repository variable `BOT_APP_SLUG` (login `<slug>[bot]`, account type `Bot`, and
only on those two branch prefixes; an unset or malformed variable accepts no App), it merges
(squash, leased to the head commit it checked) when:

- every commit on the branch is the bot's own, by author and committer;
- the latest run of `CI result`, `Repository secret scan`, `CodeQL (workflows)` and
  `Dependency review` on the head commit each completed with success;
- the branch merges cleanly. GitHub answers that as yes, no, or not computed yet (`mergeable:
  null`), and every merge moves `main`, which sends every other open PR back to "not computed
  yet". So a green PR whose answer is not computed yet is read again after 2, 4, 8 and 16
  seconds, about 30 seconds in all, so that one run merges every green PR rather than one an
  hour. Still not computed after that, it waits for the next run; it is never taken as a yes;
- for a `pin-bump/*` PR, its body's marker is there and names the branch's tool, and unless it
  says `class=auto` its first-seen date (`seen=`) is at least seven days old. A `review` PR inside
  that window is waiting; one with no readable marker or date is not merged at all. Pin bump
  rewrites the marker on its next daily run;
- the PR is not labelled `hold`, read from the PR itself, and again together with the head commit
  right before the merge.

After merging it dispatches *Build and Push to GHCR* and *Security* on `main`, which rebuilds and
publishes every image. It needs no ruleset, no *Allow auto-merge* setting and no PAT, and it never
holds the GitHub App: it merges with the workflow token and only reads the App's login from
`BOT_APP_SLUG`. Its run summary has one row per PR: merged, waiting (and on what), red, stale, or left alone (and
why). A red, stale or unreadable PR is a warning there; a merge or dispatch that failed turns the
run red.

One limit is expected but unverified until the first action bump: the workflow token can never
hold the `workflows` permission, and GitHub may refuse to merge a PR that changes
`.github/workflows/*` without it. That covers Dependabot's action bumps; no pin bump changes a
workflow file (their pins are in `.github/tool-pins.env`, since the bot could not even push one
that did). GitHub's documented Dependabot recipe merges action bumps with this token,
so it is expected to work. If GitHub refuses, the PR is reported as skipped with a warning, and the
run stays green. Merge it by hand, or give the workflow a token with `workflows: write`.

A red Dependabot PR that merges cleanly, whose branch is behind `main`, and that changes nothing
under `.github/` gets a fresh try against `main`. The bot records the attempt in a PR comment,
merges `main` into the branch with GitHub's *update branch*, and dispatches CI on it. A
dispatched run executes the branch's own workflow files with write tokens, so a PR that touches
`.github/` (every action bump) is never refreshed or dispatched on. It would run the proposed
action version with more access than Dependabot's read-only `pull_request` run. Such a PR, when
red, is reported *stale*: Dependabot rebases it on a conflict or supersedes it with its next
version, and it merges whenever its own CI is green. This happens at most once per `main` commit and twice in
all; after that the PR is *stale*. From the first refresh on, Dependabot treats the PR as edited
and no longer rebases it, so a stale or conflicting refreshed PR waits for Dependabot's next
version of the update, which opens a new PR that supersedes it, or for a person. Pin-bump and
lifecycle branches are not updated this way: their daily run leaves a branch that fell behind
`main` as it is while it still merges cleanly and to exactly the tree a rebuild would make (a
pin-bump branch is compared with the bump run again on `main`, so a shared pin reaches an image
the lifecycle added since; a lifecycle branch against a rebuild, since sibling lifecycle PRs
rewrite the same count and docs lines), and rebuilds it from scratch otherwise.

**Stopping it.** Label a PR `hold` and it is never merged. To stop all merging, disable the
*Merge bot* workflow under *Actions*. Every PR still runs its checks.

**Runs are idempotent.** A pin-bump PR at an older version is rebuilt from `main` and updated in
place. One already at the target version is not rebuilt, but if its required checks never
reported on its head commit, the workflows whose checks are missing are dispatched again (with the
App: if it has no usable `pull_request` run, the branch is rebuilt and pushed instead, keeping
its first-seen date). That
holds for a branch that is merely behind `main` too, as long as `git merge-tree` says it merges
cleanly and the merge gives exactly the tree a fresh run from `main` would. For a pin-bump branch
that run is the bump itself, again, on `main` as it is now (a review unit already re-runs it; an
auto unit runs it only on this behind-and-clean path, and a rebuild reuses it), since a pin kept
in several images, bumped before the lifecycle added one, merges cleanly and leaves the new
image's copy behind. For a lifecycle branch it is the rebuild, since a clean merge of the README
count or the rendered docs can still be a wrong total; the rebuild for that comparison uses the
day the branch was built, so retire and deprecate branches, which stay open for days, still
match. A behind branch is edited and checked first, failing safe with an error row and nothing
pushed. The reason: the ruleset does not require branches to be up to date, and a new head
commit would void the maintainer's *Approve and run* for the bot's workflow runs, which the base
branch policy needs before the merge bot can merge, so a daily rebuild of every behind branch
meant no approval ever survived to the merge. Only a branch that would conflict with `main`, or
merge into a different tree than that run makes, is rebuilt, as of today. A check that ran red
stays red; it is not re-dispatched. A PR closed unmerged is not reopened for the same version.
The pin-bump run summary has one row per tool: old and new version, class, PR, and what was
done; a failed dispatch or an unreadable check-run list is an error there, and the run goes red.

A pin-bump branch with a commit by anyone else, as author or as committer, is not touched at all:
not rebuilt, not re-dispatched, and not merged. That includes the merge commit GitHub's *Update
branch* button makes, so don't use it on these PRs. If it was used, either merge the PR by hand
once it is green, or give the branch back by dropping the merge commit, after which the next run
rebuilds it:

```bash
git fetch origin
git push --force-with-lease origin origin/pin-bump/<tool>^1:refs/heads/pin-bump/<tool>
```

Deleting the branch instead closes the PR, and a closed PR is not reopened for that version; the
next version gets a new one.

The jobs that push and merge run from `main` only. Dispatching pin-bump from any other branch runs
a read-only `preview` job instead, which prints what the branch's scripts would do; the merge bot
has a `dry_run` input for the same purpose.

**Settings the repository needs.** *Settings → Actions → General → Workflow permissions*: **Allow
GitHub Actions to create and approve pull requests** (without it, no pin-bump PR can be opened
with the workflow token; it is also the fallback's), and *Settings → General → Pull Requests*:
**Allow squash merging**. The GitHub App below is optional, and recommended. Nothing else, unless
GitHub turns out to refuse workflow-file merges with the workflow token (above).

### The GitHub App for bot branches

With no App, a bot's PRs are made with `GITHUB_TOKEN`, which GitHub treats as a reason to hold their
`pull_request` runs for a maintainer's approval, one click per head commit. The base branch policy
then blocks the merge until someone clicks. An App's token has no such limit, so pin bump and image
lifecycle use one when it is configured, and need no click. One-time setup, by a repository owner
(about five minutes; GitHub renames settings pages now and then, so check
[GitHub's guide](https://docs.github.com/en/apps/creating-github-apps) if a step differs):

1. *Settings → Developer settings → GitHub Apps → New GitHub App* (on the account that owns the
   repository). Any name; the **slug** GitHub derives from it (lowercase, hyphens) is the login
   `<slug>[bot]`. Homepage URL: the repository. **Uncheck Webhook → Active** (no webhook).
2. **Repository permissions**: *Contents* **Read and write**, *Pull requests* **Read and write**,
   *Metadata* **Read-only** (mandatory, set automatically). Nothing else: not *Workflows*
   (a bump must never change a workflow file), and not *Actions* or *Checks*, since the dispatch
   and the check-run and workflow-run reads use the workflow's own token. *Where can this App be installed*:
   **Only on this account**.
3. *Create GitHub App*. On its page note the **Client ID** (preferred; the numeric **App ID** works as
   well: the token action hands either to GitHub as the App's identity), and under *Private keys*
   **Generate a private key**. A `.pem` file downloads.
4. *Install App* → the account → **Only select repositories** → `greenblacked/github-base-images`
   only, and keep it that way: the installation stays on this one repository. Do not add the App
   to the bypass list of the `main` ruleset: it needs no bypass, and the required checks must apply
   to its PRs like anyone's.
5. In the repository, *Settings → Secrets and variables → Actions*:
   - *Variables* → `BOT_APP_ID` = the Client ID (preferred; the App ID also works);
   - *Variables* → `BOT_APP_SLUG` = the App's slug, without `[bot]`;
   - *Secrets* → `BOT_APP_PRIVATE_KEY` = the whole `.pem` file, header and footer lines included.
   Then delete the downloaded `.pem`.
6. Run *Actions → Pin bump → Run workflow* on `main`, with `dry_run` ticked: its job log shows
   *Create GitHub App token* and *Check BOT_APP_SLUG names this App* succeeding. Nothing is pushed.
   If *Settings → Actions → General* restricts actions to an allow-list, add
   `actions/create-github-app-token` to it **before merging**: otherwise the two jobs fail at
   startup, even in the fallback mode.

What it does, and how to check or undo it:

- **Fallback.** If `BOT_APP_ID` or `BOT_APP_PRIVATE_KEY` is empty or unset, nothing here applies and
  the workflows behave exactly as they did before the App. Delete either to switch back. If both
  are set but the token cannot be minted (a wrong key, an App not installed on this repository), the
  run fails at that step, writing nothing: it does not fall back silently.
- **`BOT_APP_SLUG` must name that App.** The merge bot merges only PRs by the login it is told. The
  jobs compare it with the slug the token action reports, and fail before pushing if they differ,
  so a typo cannot open PRs nobody merges. The merge bot reads the same variable, so `BOT_APP_SLUG`
  must name the one App that both jobs mint their token for.
- **Existing PRs** opened by `github-actions[bot]` keep merging: the merge bot accepts both logins.
  The next daily run re-pushes with the App's token every one whose head has no usable
  `pull_request` run (one pushed with the workflow token has dispatched checks only, which the
  ruleset does not count), and the new head's `pull_request` runs start by themselves. A PR's author
  never changes; a branch that is rebuilt is simply pushed by the App from then on. A PR whose
  `pull_request` runs a maintainer already approved and that are green is left as it is.
- **Blast radius.** The token lives for the one job (it is revoked when the job ends, and
  expires within an hour regardless), is limited to this repository, to contents and pull
  requests write, and is passed to the script through the environment only. The private key is a
  repository secret, readable by any workflow a writer can push to a branch: the two jobs run
  from `main` only (a dispatch from another branch runs the read-only `preview` job, which has no
  App), but that does not stop a new workflow file on a branch from reading it. Optional
  hardening: store the key as an *environment* secret on an environment restricted to `main`
  and name that environment in the two jobs. This is unverified with the jobs' job-level `env`
  check (`BOT_APP_CONFIGURED` reads the secret there): try it with `dry_run` before relying on it.
  Rotate the key by generating a new one on the App page and replacing the secret.
- **Labels.** The App is not granted *Issues* write, so it cannot create a label. If the
  `needs-review` or `lifecycle-superseded` label is deleted, recreate it by hand (*Issues →
  Labels*); until then the run notes that it could not set it.
- **Verify** after the first real run: the bump PRs' *Checks* tab shows `pull_request` runs of Build
  and Push and Security, started by `<slug>[bot]`, with no *Approve and run* button, and
  `Actions → Pin bump` shows no `workflow_dispatch` runs of them for that branch. Then check one
  PR that was already open before the App, after the run that re-pushed it: its new head commit
  is by the bot, keeps the same dates and the same changes on top of main, and shows `pull_request`
  runs. If
  a row says *App pushes appear to be held*, or a run *failed to start*, look at the App's
  installation and the Actions settings before the next daily run.

```bash
./scripts/bump-pins.sh --unit kubectl          # bump one tool in your working tree
./scripts/check-pins.sh --format json > drift.json
./scripts/bump-pins.sh --drift drift.json      # bump everything that is behind
./scripts/test-bump-pins.sh                    # offline tests of both scripts; scripts/lint.sh runs them
./scripts/test-merge-bot-prs.sh                # offline tests of the merge bot
GITHUB_REPOSITORY=greenblacked/github-base-images DRY_RUN=1 ./scripts/merge-bot-prs.sh   # what it would merge now
```

## Image lifecycle

[image-lifecycle.yml](../.github/workflows/image-lifecycle.yml) runs daily at 09:07 UTC, after
pin bump, and keeps the set of images in step with upstream's support lines
([ADR 0009](adr/0009-image-lifecycle.md); the rules are in
[Image lifecycle](images.md#image-lifecycle)). The work is in `scripts/image-lifecycle.sh`:

- **Reads** each runtime's releases from the [endoflife.date](https://endoflife.date) API (v1),
  and which tags exist from Docker Hub's tag API or MCR's tag list. Debian's and Ubuntu's releases
  come from endoflife.date too, to choose the distribution of a new image. Anything it cannot read
  means no action on what depended on it, and a warning in the run summary: never an add or a
  retirement on a guess. "Not yet" (an RC tag only, an LTS date not reached) is not a warning;
  a line that is GA but has no tag on either distribution yet is a `::notice::` and a "Waiting"
  entry in the summary, every day until the tag appears.
- **Opens one pull request per action**, on `lifecycle/add-<image>`, `lifecycle/deprecate-<image>`
  or `lifecycle/retire-<image>`, the same way pin bump does: rebuilt from `main`, one commit by
  `github-actions[bot]`, pushed leased to the SHA it saw, CI started on the branch (by the push
  itself with the [App token](#the-github-app-for-bot-branches), by a dispatch without it), healed
  on the next run if CI never started, never pushed over a commit someone else made, and never
  reopened once a person closed it unmerged. The merge bot merges it when green, as above.
- **Closes what is no longer due.** An open lifecycle PR whose change is not in today's plan (a
  retirement whose end of support moved into the future upstream, an add whose line was
  withdrawn) is closed with a comment saying why, labelled `lifecycle-superseded`, and its branch
  deleted. Only when that runtime's plan was complete: if endoflife.date or a registry could not be
  read, or anything else raised a warning for it, nothing is closed. A PR someone else committed
  to is left open with a warning. A PR closed this way is not a veto, so a fresh one opens if the
  change becomes due again; one a person closed is a veto. And because the merge bot could merge a
  retirement in the hours before the next daily run closes it, it merges a `lifecycle/retire-*`
  PR only while the end-of-support date in the PR's marker has passed and `main`'s
  `.github/lifecycle.json` still records the image deprecated with that date; a missing marker or
  an unreadable record is never merged.
- **Adds** copy the family's newest image directory (skipping one that carries a line-specific
  workaround, such as `ci-ruby40`'s json gem replacement), with the version, base, description,
  distribution and version assertions moved, and add the `images.json` entry, the Dependabot
  entry, the catalog row and the docs bullet. The sibling's unexpired package-scoped
  [vulnerability exceptions](security.md#vulnerability-exceptions) are copied with the same
  expiry, since a new image is gated against an empty baseline (less only what its base image
  already ships).
- **Deprecations** record the image in [.github/lifecycle.json](../.github/lifecycle.json), from
  which the catalog marker, the README and SECURITY.md notices and the docs section are generated.
  `.github/lifecycle.json` is not a pipeline file, so such a pull request builds nothing.
- **Retirements** remove the directory, the `images.json`, Dependabot and vulnerability-exception
  entries and the catalog row, point usage examples that pull the image at its successor, and
  keep a *Retired* note under the anchor the deprecation notice had.
- **Never changes `.github/workflows/`**: the workflow token cannot push workflow files, and the
  script refuses a commit that touches one. `images.json` and `dependabot.yml` are ordinary files
  for `contents: write`.

`scripts/image-lifecycle.sh check`, run by `scripts/lint.sh`, keeps the hand-maintained and
generated parts honest: the Dependabot docker directories, the README catalog rows (with their
base and tag) and the `docs/images.md` bullets are each exactly the `images.json` images, every
`ARG BASE_IMAGE` default is its entry's `upstream`, the README count is right, and the generated
deprecation markers and notices are what `.github/lifecycle.json` says.

A dispatch from any branch other than `main` runs a read-only `preview` job instead, which prints
what that branch's script would do.

```bash
./scripts/image-lifecycle.sh plan                  # what is due today, as JSON lines
./scripts/image-lifecycle.sh apply add --image ci-python315 --upstream python:3.15-slim-trixie
./scripts/image-lifecycle.sh check                 # the consistency checks lint runs
./scripts/test-image-lifecycle.sh                  # offline tests; scripts/lint.sh runs them
GITHUB_REPOSITORY=greenblacked/github-base-images DRY_RUN=1 ./scripts/image-lifecycle.sh prs
```
