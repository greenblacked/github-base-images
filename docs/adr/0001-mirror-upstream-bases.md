# 0001 — Mirror upstream base images into GHCR

**Status:** accepted

## Decision

Every image builds `FROM` a copy of its upstream base mirrored into
`ghcr.io/greenblacked/mirror-*`, refreshed by the `mirror` job on every publish run.
`docker buildx imagetools create` performs the copy registry-to-registry, preserving the
multi-arch manifest list. Each `Dockerfile.ci` keeps its `ARG BASE_IMAGE` **defaulting to the
real upstream ref** — CI overrides it with the mirror on `main` only.

## Why

- **Availability and rate limits.** Publish runs must not depend on Docker Hub being up or on its
  anonymous pull quota from shared runner IPs. (MCR, used by `ci-dotnet9`, has no such limits —
  it is mirrored anyway so builds depend on one registry rather than two.)
- **Digest control.** The `mirror` job resolves each upstream tag to a digest once, copies that
  exact digest rather than the tag a second time, and verifies the copy resolves back to the same
  digest before the run continues — closing the race where resolving and copying a tag can each
  observe different bytes. Every distinct base's `{upstream, tag, digest}` is recorded into the
  run summary and into a `bases.json` artifact, so a publish builds from a base whose exact digest
  is both fixed and known, not merely whatever the tag happened to point at mid-run. See
  [0003](0003-gates-vs-reports.md) for why an unverified mirror gates the run.
  **The build uses that digest** (amendment of 2026-12-21): the `mirror` job outputs
  `ghcr.io/<owner>/mirror-…@sha256:<verified digest>` per mirror tag, `build-and-push.yml` passes
  it to `build-image.yml` as `base_ref`, and on `main` the build is `FROM` exactly that reference,
  with a step that fails the job if it is not one — no re-resolving of the mirror tag, which
  concurrent runs on `main` can re-mirror, and no fallback to the floating tag. Before this the
  verified digest was only recorded: the build looked the tag up again, and "the mirror step
  verifies the digest it copies" was true of the mirror but not of what was built on. Pull
  requests and other branches still build from the upstream tag and never touch the mirror.
- **The upstream default is load-bearing twice.** Local builds and PR builds work with no
  `ghcr.io` login, and Dependabot reads that default to propose base bumps — pointing it at the
  mirror would break both.

## Consequences

- PR runs never touch mirrors: validation cannot mutate registry state, and a brand-new image's
  first PR needs no existing mirror.
- A `docker pull/tag/push` mirror would flatten the manifest list to one architecture —
  `imagetools create` is not an implementation detail but the reason multi-arch survives.
- Each `mirror-*` package must be made public once, by hand, after first publish — `GITHUB_TOKEN`
  cannot change package visibility.

## Revisit if

GHCR gains upstream pull-through caching with digest pinning, or the repo stops publishing from
shared runners.
