#!/usr/bin/env bash
# Compare every hand-pinned tool version in this repository against the version
# its vendor currently ships, and report the ones that have drifted.
#
# These pins are the one corner of the supply chain nothing watches. Dependabot
# reads each Dockerfile's `ARG BASE_IMAGE` and nothing else, so every tool below
# moves only when a human moves it -- and a manual audit found six of them
# behind at once, one of them (Rust, since fixed by other means) twelve releases
# back. This script is that audit, automated.
#
#   ./scripts/check-pins.sh                 # human-readable table
#   ./scripts/check-pins.sh --format json   # machine-readable, for the workflow
#   ./scripts/check-pins.sh --only trivy    # one tool, for a quick check
#
# Exit codes:
#   0  every pin is current
#   1  no drift, but a vendor endpoint was unreachable -- a broken checker
#   2  bad usage
#   3  drift found -- a normal, expected outcome, not an error
#
# 3 outranks 1: drift is actionable and must still reach the tracking issue even
# when one resolver is broken. Unresolved tools appear in the report with
# state "unresolved" so they are never silently dropped.
#
# Read-only: it fetches version metadata and never writes to the repository or
# to any vendor. The caller (the pin-drift workflow) is what opens an issue.
set -euo pipefail

readonly EXIT_DRIFT=3
readonly TIMEOUT=25
readonly RETRIES=2

format=table
only=""
log_level=info

usage() {
  cat <<'EOF'
usage: check-pins.sh [--format table|json] [--only TOOL] [--quiet]

  --format   output shape on stdout (default: table)
  --only     check a single tool by name, e.g. --only kubectl
  --quiet    suppress progress logging on stderr

Exit: 0 current, 1 runtime failure, 2 usage, 3 drift found.
EOF
}

# --- logging: stderr only, so stdout stays a clean, pipeable report ----------
log() {
  local level="$1"; shift
  [ "$log_level" = quiet ] && [ "$level" = info ] && return 0
  printf '%s [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$*" >&2
}

# --- argument parsing, before any network call ------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --format) [ $# -ge 2 ] || { echo "error: --format needs a value" >&2; usage >&2; exit 2; }
              format="$2"; shift 2 ;;
    --only)   [ $# -ge 2 ] || { echo "error: --only needs a value" >&2; usage >&2; exit 2; }
              only="$2"; shift 2 ;;
    --quiet)  log_level=quiet; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$format" in
  table|json) ;;
  *) echo "error: --format must be 'table' or 'json', got '$format'" >&2; exit 2 ;;
esac

for cmd in curl jq sort grep sed; do
  command -v "$cmd" >/dev/null || { echo "error: required command not found: $cmd" >&2; exit 1; }
done

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root" || { echo "error: cannot enter repo root" >&2; exit 1; }

tmp=$(mktemp -d)
# Trap rather than a tidy-up at the end of the happy path: an early exit from a
# failed fetch must not leave the directory behind. Inlined rather than calling
# a cleanup function, which shellcheck flags as uninvoked (SC2329) because it
# cannot see through the trap.
trap 'rm -rf "$tmp"' EXIT INT TERM

# --- the registry -----------------------------------------------------------
# name | file holding the pin | ARG (or env) key | resolver | resolver argument
#
# The pinned value is read from the file rather than duplicated here, so this
# script cannot disagree with what actually builds.
#
# kubectl is pinned in two Dockerfiles (ci-tools, ci-cloud) but listed once,
# and so are composer (every PHP image), npm and playwright (every Node image):
# scripts/lint.sh fails if the copies of a pin ever differ, so checking one
# checks all, and scripts/bump-pins.sh moves them all.
#
# A file written `*/Dockerfile.ci` is the first image in .github/images.json
# whose Dockerfile.ci pins the key, so no image name is spelled here for the
# pins a runtime's images share: an image the lifecycle workflow adds or
# retires (scripts/image-lifecycle.sh) needs no change here.
#
# No image carrying the key is an error -- a typo in this table, or a pin a
# runtime's images lost, must not quietly drop a tool from the drift report --
# except for a row written `*?/Dockerfile.ci`: a workaround pin that is meant
# to go away with the image that needs it (the json gem replacement in
# ci-ruby40), or once upstream ships the fix (the debug bundled gem ci-ruby34
# and ci-ruby40 replace, the brace-expansion, undici and tar copies the Node
# images swap into npm's own tree). That one is skipped once no image carries it.
#
# An npm argument written `<package>@<major>` resolves to the newest release on
# that major rather than to the `latest` dist-tag: the copies swapped into
# npm's tree have to stay on the major npm itself depends on. A rubygems
# argument written `<gem>@<major>.<minor>` likewise stays on that line: debug
# 1.13 needs an irb newer than the images that replace it ship.
#
# gitleaks is the exception, listed twice: the copy security.yml runs over the
# git history (pinned in .github/tool-pins.env) is a separate pin that nothing
# forces to agree with the image's, so it is checked in its own right rather
# than assumed to follow.
#
# A tool a workflow step downloads itself (that gitleaks, osv-scanner) is
# pinned in .github/tool-pins.env, never in the workflow file: the pin-bump
# bot cannot push a change under .github/workflows/ (scripts/bump-pins.sh).
#
# A `.txt` file is a pip requirements file, and its key the project name as
# written there (`cryptography==50.0.2`): the libraries ci-cloud swaps into
# the Azure CLI's bundled Python, the pip ci-python313 puts over its base
# image's, and the zizmor security.yml installs. All
# are hash-pinned, and scripts/bump-pins.sh rewrites the hashes from PyPI.
readonly PINS='
terraform  | ci-tools/Dockerfile.ci               | TERRAFORM_VERSION  | hashicorp | terraform
kubectl    | ci-tools/Dockerfile.ci               | KUBECTL_VERSION    | k8s       | -
awscli     | ci-tools/Dockerfile.ci               | AWSCLI_VERSION     | githubtag | aws/aws-cli
docker     | ci-tools/Dockerfile.ci               | DOCKER_CLI_VERSION | dockerapt | -
gcloud     | ci-cloud/Dockerfile.ci               | GCLOUD_VERSION     | gcs       | -
playwright | */Dockerfile.ci                      | PLAYWRIGHT_VERSION | npm       | playwright
composer   | */Dockerfile.ci                      | COMPOSER_VERSION   | github    | composer/composer
trivy      | ci-security/Dockerfile.ci            | TRIVY_VERSION      | github    | aquasecurity/trivy
syft       | ci-security/Dockerfile.ci            | SYFT_VERSION       | github    | anchore/syft
grype      | ci-security/Dockerfile.ci            | GRYPE_VERSION      | github    | anchore/grype
cosign     | ci-security/Dockerfile.ci            | COSIGN_VERSION     | github    | sigstore/cosign
gitleaks   | ci-security/Dockerfile.ci            | GITLEAKS_VERSION   | github    | gitleaks/gitleaks
migrate    | ci-db/Dockerfile.ci                  | MIGRATE_VERSION    | github    | golang-migrate/migrate
osv-scanner | .github/tool-pins.env               | OSV_SCANNER_VERSION | github   | google/osv-scanner
npm        | */Dockerfile.ci                      | NPM_VERSION        | npm       | npm
npm-brace-expansion | *?/Dockerfile.ci            | NPM_BRACE_EXPANSION_VERSION | npm | brace-expansion@5
npm-undici | *?/Dockerfile.ci                     | NPM_UNDICI_VERSION | npm       | undici@6
npm-tar    | *?/Dockerfile.ci                     | NPM_TAR_VERSION    | npm       | tar@7
json       | *?/Dockerfile.ci                     | JSON_VERSION       | rubygems  | json
debug      | *?/Dockerfile.ci                     | DEBUG_VERSION      | rubygems  | debug@1.11
hadolint   | scripts/lint.sh                      | HADOLINT_VERSION   | github    | hadolint/hadolint
actionlint | scripts/lint.sh                      | ACTIONLINT_VERSION | github    | rhysd/actionlint
gitleaks-workflow | .github/tool-pins.env          | GITLEAKS_VERSION  | github    | gitleaks/gitleaks
buildkit   | .github/tool-pins.env                | BUILDKIT_VERSION   | dockerhub | moby/buildkit
sbom-scanner | .github/tool-pins.env              | SBOM_SCANNER_VERSION | dockerhub | docker/buildkit-syft-scanner
az-pyjwt   | ci-cloud/az-overrides.txt            | pyjwt              | pypi      | PyJWT
az-cryptography | ci-cloud/az-overrides.txt       | cryptography       | pypi      | cryptography
az-pyopenssl | ci-cloud/az-overrides.txt          | pyopenssl          | pypi      | pyOpenSSL
az-urllib3 | ci-cloud/az-overrides.txt            | urllib3            | pypi      | urllib3
az-oauthlib | ci-cloud/az-overrides.txt           | oauthlib           | pypi      | oauthlib
az-semver  | ci-cloud/az-overrides.txt            | semver             | pypi      | semver
py313-pip  | ci-python313/pip-override.txt        | pip                | pypi      | pip
zizmor     | .github/zizmor-requirements.txt      | zizmor             | pypi      | zizmor
'

fetch() {
  # Every call bounded: without --max-time a hung vendor endpoint would stall
  # the scheduled job until the job timeout and report as "timed out" rather
  # than naming the vendor that hung.
  curl -fsSL --retry "$RETRIES" --retry-all-errors --max-time "$TIMEOUT" "$@"
}

# --- resolvers: each prints the vendor's current version, bare (no leading v) -
resolve_github() {
  local repo="$1" auth=()
  # GITHUB_TOKEN is read from the environment, never taken as an argument, and
  # never echoed. Unauthenticated calls work but are rate limited to 60/hour,
  # which a dozen tools would exhaust quickly on a shared runner.
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  fi
  fetch "${auth[@]}" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$repo/releases/latest" \
    | jq -r '.tag_name // empty' | sed 's/^v//'
}

# aws/aws-cli publishes git TAGS but no GitHub Releases, so releases/latest
# 404s there. Read the tag list instead and take the highest semver -- tags come
# back newest-first rather than sorted, so `sort -V` does the ordering.
resolve_githubtag() {
  local repo="$1" auth=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  fi
  fetch "${auth[@]}" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$repo/tags?per_page=100" \
    | jq -r '.[].name // empty' | sed 's/^v//' \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1
}

# A container image on Docker Hub: the newest tag that is a plain release,
# <major>.<minor>.<patch> with an optional leading `v` (moby/buildkit tags
# v0.35.2, docker/buildkit-syft-scanner 1.13.0), bare. No -rc, -ubuntu or
# -rootless variant, and none of the moving tags (latest, master, nightly,
# stable-1). The most recently updated 100 tags are enough: a release is
# found within days of its push.
resolve_dockerhub() {
  fetch "https://hub.docker.com/v2/repositories/$1/tags?page_size=100&ordering=last_updated" \
    | jq -r '.results[]?.name // empty' | grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' | sed 's/^v//' | sort -V | tail -1
}

resolve_k8s() { fetch https://dl.k8s.io/release/stable.txt | sed 's/^v//'; }

resolve_hashicorp() {
  fetch "https://releases.hashicorp.com/$1/" \
    | grep -oE "$1"'_[0-9]+\.[0-9]+\.[0-9]+<' | sed "s/$1"'_//;s/<//' \
    | sort -V | tail -1
}

# An apt pin is a package's whole version string; it is compared, and
# reported, as its unit version: the upstream version and the Debian revision,
# without the epoch or the distro suffix the revision carries after its first
# `~` (5:29.9.0-1~debian.13~trixie is 29.9.0-1). The revision is kept: a
# packaging or security fix Docker ships only as a new revision (29.9.0-2) is
# drift like any release. Exactly <dotted upstream>-<dotted revision>, or
# nothing and a failure: sort -V orders those as dpkg does (29.9.0-1 <
# 29.9.0-2 < 29.9.0-10 < 29.10.0-1), and nothing else is guessed at.
# The same helper is in scripts/bump-pins.sh.
apt_unit_version() {
  local v="$1" up rev re_deb='^([0-9]+:)?[0-9][A-Za-z0-9.+~]*-[A-Za-z0-9.+~]+$' re_num='^[0-9]+(\.[0-9]+)*$'
  [[ $v =~ $re_deb ]] || return 1
  v=${v#*:}   # the epoch: the only place a Debian version string has a colon
  up=${v%-*}; rev=${v##*-}; rev=${rev%%~*}
  if ! [[ $up =~ $re_num ]] || ! [[ $rev =~ $re_num ]]; then return 1; fi
  printf '%s-%s\n' "$up" "$rev"
}

# The Docker CLI is installed from Docker's apt repository, so the newest
# docker-ce-cli in the trixie stable index is what counts, as its unit
# version (5:29.9.1-2~debian.13~trixie is 29.9.1-2). Read unverified: this
# is a drift report. scripts/bump-pins.sh reads it again only from the signed
# index (InRelease's signature, then each Packages file's hash) before it
# writes anything.
resolve_dockerapt() {
  local v
  fetch https://download.docker.com/linux/debian/dists/trixie/stable/binary-amd64/Packages \
    | awk '{ sub(/\r$/, "") } /^Package: / { p = $2 } /^Version: / && p == "docker-ce-cli" { print $2 }' \
    | while IFS= read -r v; do apt_unit_version "$v" || true; done \
    | sort -V | tail -1
}

resolve_npm() {
  local pkg="$1" major=""
  # `name@major`, and not a scoped `@scope/name` with no major after it.
  case "$pkg" in
    ?*@*) major=${pkg##*@}; pkg=${pkg%@*} ;;
  esac
  if [ -z "$major" ]; then
    fetch "https://registry.npmjs.org/$pkg" | jq -r '."dist-tags".latest // empty'
    return
  fi
  # Stable releases only, as the `latest` tag is: no prerelease suffix.
  fetch "https://registry.npmjs.org/$pkg" \
    | jq -r '.versions // {} | keys[]' \
    | grep -E "^${major}\.[0-9]+\.[0-9]+$" | sort -V | tail -1
}

# The ruby platform only: json also ships -java builds, which carry the same
# number and would otherwise count twice. Prereleases are excluded, as they
# are by every other resolver here, which all read a "latest stable" channel.
resolve_rubygems() {
  local gem="$1" line='[0-9]+\.[0-9]+'
  case "$gem" in
    *@*) line=${gem##*@}; line=${line//./\\.}; gem=${gem%@*} ;;
  esac
  fetch "https://rubygems.org/api/v1/versions/$gem.json" \
    | jq -r '.[] | select(.prerelease == false and .platform == "ruby") | .number // empty' \
    | grep -E "^${line}\.[0-9]+$" | sort -V | tail -1
}

# The newest stable release with at least one file not yanked: prereleases
# (1.30.0rc1) and dev builds are excluded, as every resolver here reads a
# "latest stable" channel.
resolve_pypi() {
  fetch "https://pypi.org/pypi/$1/json" \
    | jq -r '.releases // {} | to_entries[] | select(any(.value[]; .yanked | not)) | .key' \
    | grep -E '^[0-9]+(\.[0-9]+)*$' | sort -V | tail -1
}

resolve_gcs() {
  fetch 'https://storage.googleapis.com/cloud-sdk-release?prefix=google-cloud-cli-&max-keys=8000' \
    | grep -oE '<Key>google-cloud-cli-[0-9]+\.[0-9]+\.[0-9]+-linux-x86_64\.tar\.gz</Key>' \
    | sed 's/.*google-cloud-cli-//;s/-linux-x86_64.*//' | sort -V | tail -1
}

# Three spellings of a pin: a Dockerfile `ARG KEY=v`, a shell or env-file
# `KEY=v` (.github/tool-pins.env), and an indented YAML entry, `    KEY: v`.
# The YAML form must be indented, which keeps a `${KEY}` reference or a
# comment mentioning the key from matching first.
#
# And a fourth, for a pip requirements file (`.txt`): `KEY==v`.
current_pin() {
  local file="$1" key="$2" value
  case "$file" in
    *.txt)
      grep -m1 -E "^${key}==" "$file" 2>/dev/null | sed -E "s/^${key}==//;s/[[:space:]].*$//" || true
      return 0 ;;
  esac
  value=$(grep -m1 -E "^(ARG )?${key}=|^[[:space:]]+${key}:[[:space:]]" "$file" 2>/dev/null \
    | sed -E "s/^ARG //;s/^${key}=//;s/^[[:space:]]+${key}:[[:space:]]*//;s/^[\"']//;s/[\"'][[:space:]]*$//;s/[[:space:]]+$//" || true)
  printf '%s' "$value"
}

# --- main loop --------------------------------------------------------------
drift=0; failed=0; checked=0; matched=0
: > "$tmp/rows.jsonl"

while IFS='|' read -r name file key resolver arg; do
  name=$(printf '%s' "$name" | tr -d ' '); [ -n "$name" ] || continue
  file=$(printf '%s' "$file" | tr -d ' ')
  key=$(printf '%s' "$key" | tr -d ' ')
  resolver=$(printf '%s' "$resolver" | tr -d ' ')
  arg=$(printf '%s' "$arg" | tr -d ' ')

  [ -n "$only" ] && [ "$only" != "$name" ] && continue
  matched=$((matched + 1))
  if [ "$file" = '*/Dockerfile.ci' ] || [ "$file" = '*?/Dockerfile.ci' ]; then
    spec=$file; file=""
    for img in $(jq -r '.[].image' .github/images.json); do
      if grep -q "^ARG $key=" "$img/Dockerfile.ci" 2>/dev/null; then file="$img/Dockerfile.ci"; break; fi
    done
    if [ -z "$file" ] && [ "$spec" = '*?/Dockerfile.ci' ]; then
      log info "$name: no image in .github/images.json pins $key any more, and it is optional; skipped"
      continue
    fi
    if [ -z "$file" ]; then
      log error "$name: no image in .github/images.json pins $key (a typo in this table, or a pin an image lost)"
      failed=$((failed + 1)); checked=$((checked + 1))
      jq -nc --arg tool "$name" --arg key "$key" \
        '{tool:$tool, pinned:"", latest:null, file:"*/Dockerfile.ci", key:$key, state:"unresolved"}' >> "$tmp/rows.jsonl"
      continue
    fi
  fi
  checked=$((checked + 1))

  if [ ! -f "$file" ]; then
    log error "$name: pinned file $file does not exist (renamed image?)"
    failed=$((failed + 1)); continue
  fi

  pinned=$(current_pin "$file" "$key")
  if [ -z "$pinned" ]; then
    log error "$name: no $key found in $file"
    failed=$((failed + 1)); continue
  fi

  case "$resolver" in
    dockerapt)
      if ! printf '%s' "$pinned" | grep -qxE '([0-9]+:)?[0-9]+(\.[0-9]+)*-[A-Za-z0-9.+~]+'; then
        log error "$name: $key in $file is '$pinned', not a Debian version string"
        failed=$((failed + 1)); continue
      fi
      raw=$pinned
      if ! pinned=$(apt_unit_version "$raw"); then
        log error "$name: $key in $file is '$raw', not <upstream>-<revision> once its epoch and distro suffix are cut"
        failed=$((failed + 1)); continue
      fi ;;
  esac

  log info "checking $name (pinned $pinned)"
  latest=""
  case "$resolver" in
    github)       latest=$(resolve_github "$arg" || true) ;;
    dockerhub)    latest=$(resolve_dockerhub "$arg" || true) ;;
    githubtag)    latest=$(resolve_githubtag "$arg" || true) ;;
    k8s)          latest=$(resolve_k8s || true) ;;
    hashicorp)    latest=$(resolve_hashicorp "$arg" || true) ;;
    dockerapt)    latest=$(resolve_dockerapt || true) ;;
    npm)          latest=$(resolve_npm "$arg" || true) ;;
    rubygems)     latest=$(resolve_rubygems "$arg" || true) ;;
    gcs)          latest=$(resolve_gcs || true) ;;
    pypi)         latest=$(resolve_pypi "$arg" || true) ;;
    *) log error "$name: unknown resolver '$resolver'"; failed=$((failed + 1)); continue ;;
  esac

  if [ -z "$latest" ]; then
    # Deliberately not fatal for the whole run: one unreachable vendor should
    # not hide drift in all the others. Counted, reported, and reflected in
    # the exit code.
    log error "$name: could not resolve current version from vendor"
    failed=$((failed + 1))
    jq -nc --arg tool "$name" --arg pinned "$pinned" --arg file "$file" \
           --arg key "$key" \
      '{tool:$tool, pinned:$pinned, latest:null, file:$file, key:$key, state:"unresolved"}' \
      >> "$tmp/rows.jsonl"
    continue
  fi

  if [ "$pinned" = "$latest" ]; then
    state=current
  elif [ "$(printf '%s\n%s\n' "$pinned" "$latest" | sort -V | tail -1)" = "$pinned" ]; then
    # Pinned is NEWER than what the vendor advertises as latest -- a yanked
    # release, or a resolver reading the wrong channel. Worth surfacing.
    state=ahead
  else
    state=behind
    drift=$((drift + 1))
  fi

  # Advisory only: never hide drift or cap the vendor resolver. The bundle
  # can change independently of the pin; re-evaluate before retrying.
  compatibility=""
  if [ "$name" = az-cryptography ] && [ "$state" = behind ] && [ "${latest%%.*}" -ge 51 ]; then
    compatibility="Last tested MSAL 1.39.0 requires cryptography<51 (PR #206); recheck bundled MSAL before retrying"
  fi
  jq -nc --arg tool "$name" --arg pinned "$pinned" --arg latest "$latest" \
         --arg file "$file" --arg key "$key" --arg state "$state" --arg compatibility "$compatibility" \
    '{tool:$tool, pinned:$pinned, latest:$latest, file:$file, key:$key, state:$state} + (if $compatibility == "" then {} else {compatibility:$compatibility} end)' \
    >> "$tmp/rows.jsonl"
done <<< "$PINS"

if [ "$matched" -eq 0 ]; then
  echo "error: no tool matched --only '$only'" >&2
  exit 2
fi

# --- report on stdout -------------------------------------------------------
if [ "$format" = json ]; then
  jq -s --argjson drift "$drift" --argjson failed "$failed" \
    '{drift:$drift, failed:$failed, tools:.}' "$tmp/rows.jsonl"
else
  printf '%-18s %-12s %-12s %s\n' TOOL PINNED LATEST STATE
  # `// "-"` because an unresolved row has a null latest, and an empty field
  # between tabs collapses under IFS whitespace splitting, shifting the columns.
  jq -r '[.tool, .pinned, (.latest // "-"), (.state + (if .compatibility then " (" + .compatibility + ")" else "" end))] | @tsv' "$tmp/rows.jsonl" \
    | while IFS=$'\t' read -r t p l s; do printf '%-18s %-12s %-12s %s\n' "$t" "$p" "$l" "$s"; done
  echo
  printf 'checked=%d behind=%d unresolved=%d\n' "$checked" "$drift" "$failed"
fi

[ "$failed" -gt 0 ] && log error "$failed tool(s) could not be resolved"
# Drift takes precedence over an unresolved vendor: drift is actionable and must
# still reach the tracking issue even if one resolver is broken. A run with no
# drift but a failed resolver is a broken checker, and goes red.
[ "$drift" -gt 0 ] && { log info "$drift pin(s) behind"; exit "$EXIT_DRIFT"; }
[ "$failed" -gt 0 ] && exit 1
log info "all $checked pins current"
exit 0
