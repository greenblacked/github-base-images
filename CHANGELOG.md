# Changelog

Notable changes to the published images: what a consumer has to act on. Routine rebuilds and
automated pin bumps are not listed; the commit history and each run's `digests.json` cover those.

## 2026-12-31: `gcloud` in `ci-cloud` runs on its bundled Python

`gcloud`, `gsutil` and `bq` in `ci-cloud` now run on the Python that Google ships inside the Google
Cloud CLI (3.14, under `/opt/google-cloud-sdk/platform/bundledpythonunix`) instead of Debian's
`/usr/bin/python3`, and the image no longer sets `CLOUDSDK_PYTHON`. Google's 596.0.0 release notes
say the CLI will use only its own interpreter from February 2027. The image grows by roughly 90 to
98 MB unpacked. `python3` is still installed for your own scripts.

**Action needed** only if a job does one of these:

- sets `CLOUDSDK_PYTHON`, `CLOUDSDK_BQ_PYTHON` or `CLOUDSDK_GSUTIL_PYTHON`: remove it. The current
  version still honours it, but Google says it will be ignored from February 2027.
- installed Python packages for gcloud (for example `numpy` for IAP tunnels) into the system
  Python: gcloud no longer sees them. Install them into gcloud's interpreter instead, in the job,
  with `"$(gcloud info --format='value(basic.python_location)')" -m pip install numpy`.
  `CLOUDSDK_PYTHON_SITEPACKAGES` does not need to be set for that interpreter.

## 2026-12-31: `debug` is 1.11.2 in the Ruby images

`ci-ruby34` and `ci-ruby40` replace the bundled `debug` gem (1.11.0 and 1.11.1, CVE-2026-162279
and CVE-2026-162280) with 1.11.2.

**Action needed** only if a project's `Gemfile.lock` locks `debug` 1.11.0 or 1.11.1: run
`bundle update --conservative --patch debug` (without `--patch` it may move to 1.13, which also
needs a newer `irb`). Left as it is, `bundle install` no longer finds that version in the image and
installs the vulnerable one from rubygems.org, which needs a compiler for its C extension.

## 2026-12-21: Release tools are owned by root

In `ci-security` (trivy, syft, grype, gitleaks), `ci-db` (migrate) and `ci-cloud` (the Google Cloud
CLI under `/opt/google-cloud-sdk`), the tools were installed from release tarballs extracted as
root, which kept the owner recorded in the archive: `/usr/local/bin/syft` and `migrate` were owned
by uid 1001, `gitleaks` by uid 501. They are now owned by root, with the archive's permission bits
cut down by the build's umask. A job that runs one of these images as an ordinary user could
previously overwrite those tools; it can no longer. No action is needed unless a job relied on
writing to them. The build now fails if it adds a file owned by a non-root user under
`/usr/local` or `/opt` ([docs/security.md](docs/security.md#image-hardening-checks)).

## 2026-12-20: Noble images move to Ubuntu 26.04 Resolute (`resolute-v1`)

The four images that were built on Ubuntu 24.04 Noble now build on Ubuntu 26.04 Resolute and
publish the `resolute-v1` tag:

- `ci-java17`, `ci-java21`, `ci-java25`: `eclipse-temurin:17-jdk-resolute`,
  `eclipse-temurin:21-jdk-resolute`, `eclipse-temurin:25-jdk-resolute`
- `ci-dotnet10`: `mcr.microsoft.com/dotnet/sdk:10.0-resolute`

**Action needed:** change `:noble-v1` to `:resolute-v1` for these images. Their `noble-v1` tags
are **frozen** at their last digest. They still pull, but they are no longer rebuilt, re-scanned
or patched. A digest pin needs a new digest from a `resolute-v1` build.

- The JDK and .NET SDK versions are unchanged; the system libraries and packaged tools underneath
  are Ubuntu 26.04's. Jobs that `apt-get install` extra packages or depend on a specific system
  library version should be tried against `resolute-v1` first.
- `ci-dotnet11` was already on `resolute-v1`.

Details: [docs/images.md](docs/images.md#the-resolute-migration) and
[ADR 0011](docs/adr/0011-migrate-noble-images-to-resolute.md).

## 2026-10-19: Bookworm images move to Debian 13 Trixie (`trixie-v1`)

Every image that was built on Debian 12 Bookworm, except `ci-dotnet8` and `ci-dotnet9`, now
builds on Debian 13 Trixie and publishes the `trixie-v1` tag:

- `ci-tools`, `ci-cloud`, `ci-security`, `ci-db`: `debian:trixie-slim`
- `ci-node22`, `ci-node24`: `node:22-trixie-slim`, `node:24-trixie-slim`
- `ci-python312`, `ci-python313`: `python:3.12-slim-trixie`, `python:3.13-slim-trixie`
- `ci-ruby34`: `ruby:3.4-slim-trixie`
- `ci-php84`: `php:8.4-cli-trixie`
- `ci-go`, `ci-rust`: `golang:1-trixie`, `rust:1-trixie` (full variants, as before)

**Action needed:** change `:bookworm-v1` to `:trixie-v1` for these images. Their `bookworm-v1`
tags are **frozen** at their last digest. They still pull, but they are no longer rebuilt,
re-scanned or patched. A digest pin needs a new digest from a `trixie-v1` build.

- Trixie renamed some libraries in its 64-bit `time_t` transition (`libasound2` is now
  `libasound2t64`, and so on). Jobs that `apt-get install` extra packages by their Bookworm
  names may need the new names.
- Tool versions are unchanged. The Docker CLI in `ci-tools` now comes from Docker's `trixie`
  suite. The Azure CLI in `ci-cloud` still comes from Microsoft's `bookworm` suite, because
  Microsoft publishes no `trixie` build yet.
- `ci-dotnet8` and `ci-dotnet9` stay on `bookworm-v1` until they retire after 2026-11-10.
  Move to `ci-dotnet10` (`noble-v1` when this was written; `resolute-v1` since 2026-12-20).
- Each build's job summary now has a line per image and architecture with Trivy's finding counts
  by severity, split into fixable and unfixed.

Details: [docs/images.md](docs/images.md#the-trixie-migration) and
[ADR 0010](docs/adr/0010-migrate-bookworm-images-to-trixie.md).
