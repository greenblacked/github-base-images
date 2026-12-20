# 0011 — Migrate the Noble images to Resolute under a new tag; freeze the old one

**Status:** accepted (2026-12-20); supersedes the "existing images are not migrated" part of
[0005](0005-new-images-current-distro-retire-at-eol.md) for these four images, as
[0010](0010-migrate-bookworm-images-to-trixie.md) did for the Bookworm ones

## Context

[0005](0005-new-images-current-distro-retire-at-eol.md) said existing images are not migrated:
each carries its own `version` line and moves on its own schedule. [0010](0010-migrate-bookworm-images-to-trixie.md)
made the first exception, for Bookworm. Four images were still on Ubuntu 24.04 Noble, the only
Debian-or-Ubuntu release they had ever been built on, because Temurin and the .NET 10 SDK on MCR
publish no Debian image:

- `ci-java17`, `ci-java21`, `ci-java25`: `eclipse-temurin:{17,21,25}-jdk-noble`;
- `ci-dotnet10`: `mcr.microsoft.com/dotnet/sdk:10.0-noble`.

Ubuntu 26.04 Resolute is now the newest LTS, `ci-dotnet11` is already built on it
(`resolute-v1`), and the upstream tags exist for all four on both architectures:
`eclipse-temurin:17-jdk-resolute`, `21-jdk-resolute`, `25-jdk-resolute` on Docker Hub and
`mcr.microsoft.com/dotnet/sdk:10.0-resolute` on MCR. The owner decided to move them, as with
Trixie, for a newer base with fewer unfixed OS-package CVEs.

## Decision

Each of the four images moves to its `-resolute` upstream tag and changes its version line from
`noble-v1` to `resolute-v1`:

- `ci-java17`, `ci-java21`, `ci-java25`: `eclipse-temurin:17-jdk-noble`, `21-jdk-noble` and
  `25-jdk-noble` to `eclipse-temurin:17-jdk-resolute`, `21-jdk-resolute` and `25-jdk-resolute`;
- `ci-dotnet10`: `mcr.microsoft.com/dotnet/sdk:10.0-noble` to
  `mcr.microsoft.com/dotnet/sdk:10.0-resolute`.

Nothing else about the images changes: the same JDK and SDK majors, the same added packages (the
set `ci-dotnet11` already installs on Resolute), the same smoke tests.

The old `noble-v1` tag of each moved image is **frozen**: it keeps pointing at its last digest and
stays pullable, but nothing rebuilds, re-scans or re-tags it again.

## Why

- **A newer base clears OS-package CVEs the daily rebuild cannot.** `apt-get upgrade` brings in
  the fixes Ubuntu publishes for a release; findings that Noble does not fix, or fixes later,
  stay open until the base is a release that carries the fix. Resolute is the newer release.
- **A new tag, not the old one moved underneath consumers.** The same argument as 0010: a
  distribution change changes the image's contents (versions of glibc, OpenSSL, git and every
  other system package), and a job that installs extra packages or depends on one can break.
  Moving `noble-v1` in place would do that on a daily rebuild, unannounced; a new tag makes it a
  change each consumer makes deliberately.
- **Frozen rather than kept building.** Rebuilding both lines would double the build, the scans
  and the exceptions to maintain for each moved image. A frozen tag still works for anyone who
  has not switched yet, and the README, `docs/images.md` and SECURITY.md say it is no longer
  patched.

## Consequences

- `images.json` carries `resolute-v1` for the four images, so publishing tags only `resolute-v1`;
  `noble-v1` is never pushed for them again. No image is left on `noble-v1`; the lines in use are
  `bookworm-v1` (`ci-dotnet8`, `ci-dotnet9` until they retire), `trixie-v1` and `resolute-v1`.
- The first publish of each image on `resolute-v1` has no published image to compare with, so the
  vulnerability gate runs strictly against an empty baseline for it (a new tag, as the build's
  notice says): any fixable HIGH or CRITICAL finding in the new build blocks the publish, and
  only findings the upstream base also carries are excused by the base-image baseline.
- Until that first publish, `published-audit.yml` and `scripts/check-published.sh`, which read
  `images.json`, cannot pull `<image>:resolute-v1` and report it. That is the state a new tag is
  always in; it clears with the first publish after merge.
- There are no vulnerability exceptions for these four images in `.github/vuln-exceptions.json`,
  so none carry over and none are added.
- `noble-v1` consumers move to `resolute-v1`. To **roll back**, point the workflow at the frozen
  `noble-v1` tag (or its digest) of the image: it keeps working but receives no further fixes. To
  roll back in this repository, revert the commit that did this migration; `images.json` returns
  to `noble-v1`, and the next build of the image republishes `noble-v1` from the Noble base.

## Revisit if

Ubuntu 28.04 becomes the newest LTS, which raises the same question for every `resolute-v1`
image, or Temurin or Microsoft publishes a Debian image for these runtimes, which would move the
rule in [0009](0009-image-lifecycle.md) back to Debian first.
