# Security policy

## Reporting a vulnerability

Please report suspected vulnerabilities privately via
[GitHub Security Advisories](https://github.com/greenblacked/github-base-images/security/advisories/new)
rather than opening a public issue.

Include the image and tag (ideally the digest — `docker buildx imagetools inspect
ghcr.io/greenblacked/<image>:trixie-v1`), the architecture, and how to reproduce.

## Scope

These are **CI images**: they run build and test commands in GitHub Actions container jobs. They
are not runtime images and are not intended to be exposed to untrusted network input.

In scope:

- A credential, token, or private key baked into a published image. The secret scan gates on this
  at any severity, in every file Trivy reads — test, example, vendored and library paths included,
  since its built-in allow rules are switched off. It does not read what Trivy skips in code
  (`node_modules`, lock files, archives, binaries), and it excuses a short list of reviewed,
  published upstream test fixtures ([docs/security.md](docs/security.md#tests-and-security-scanning)
  lists both). A live credential in a published image is in scope wherever it sits, skipped path,
  excused fixture or not.
- A fixable HIGH/CRITICAL vulnerability that a build added and the gate should have caught — in an
  OS package, or in a library or binary in the image (a pinned tool, or a package the runtime's
  upstream image bundles). The gate covers both. A released fix that still has not reached the
  image a few days after the seven-day update cooldown is in scope too: the daily rebuild and the
  automated updates should have picked it up.
- A supply-chain problem with how images are built or published — an unexpected base, a tag
  pointing at a digest this repo did not build, or a published digest whose cosign signature or
  GitHub attestation does not verify under the identity documented in the README's
  [Verifying an image](README.md#verifying-an-image) section. The pipeline checks both right after
  signing, so one that does not verify is a real escape.

Out of scope:

- Unfixed vulnerabilities with no patched version available upstream, whether in an OS package or
  in the language runtimes' own bundled dependencies (npm's transitive packages, Python wheels
  shipped in the upstream base, and so on). These are reported by the scan but do not gate; the
  gate uses `ignore-unfixed` deliberately — see
  [Tests and security scanning](docs/security.md#tests-and-security-scanning).
- Known upstream findings: a vulnerability whose advisory names a fixed version that no release of
  the upstream software contains yet (pip's vendored urllib3, say), and which the published image
  already carried. These ship until upstream releases the fix, and are listed in every build's
  gate summary and in the alerts report
  ([ADR 0008](docs/adr/0008-self-updating.md)).
- Findings from the Dockerfile misconfiguration scan (missing `USER`, and similar). These images
  need root to run `apt`, and the scan is reported rather than gating for that reason.

## Supported versions

Only each image's current rolling tag (`<codename>-v1`, such as `trixie-v1` — see the
[image catalog](README.md#image-catalog) in the README) is supported. It is rebuilt daily,
picking up distribution security updates; older digests are never patched in place. Pin a digest
for reproducibility, but expect to move it forward to receive fixes.

A tag an image has migrated off is not supported. The images that moved from Debian Bookworm to
Trixie in October 2026 left their `bookworm-v1` tags frozen at their last digest: still pullable,
never rebuilt, re-scanned or patched again. Move to `trixie-v1`
([The Trixie migration](docs/images.md#the-trixie-migration)).

The same holds for the Java images and `ci-dotnet10`, which moved from Ubuntu 24.04 Noble to
Ubuntu 26.04 Resolute in December 2026: their `noble-v1` tags are frozen. Move to `resolute-v1`
([The Resolute migration](docs/images.md#the-resolute-migration)).

An image is supported until its runtime's upstream end of support, and retired after it
([ADR 0009](docs/adr/0009-image-lifecycle.md)); the deprecation is announced here, and in the
catalog, 120 days ahead.
<!-- lifecycle:deprecated:begin -->

`ci-node22` is deprecated: Node.js 22 reaches end of support on 2027-04-30, and the image is
retired after that date. Use `ci-node26`.
<!-- lifecycle:deprecated:end -->
