#!/usr/bin/env bash
# The lint battery. This script IS the `lint` job -- CI checks out the repo and
# runs it, so local-clean means CI-lint-clean by construction rather than by
# convention:
#
#   make lint
#
# It did not always work that way. CI used to run hadolint and actionlint via
# marketplace actions while this script ran its own pinned copies, and keeping
# the two in step was left to whoever noticed. Twice it was not noticed, both
# times a Dependabot bump of hadolint-action -- which bundles a hadolint binary
# -- putting local and CI on different linters while CI stayed green, because
# nothing in that job read this file. There is now one version of each engine,
# here.
#
# Engines are downloaded once into .lint-cache/ (git-ignored) as pinned,
# checksum-verified release binaries -- the same pattern as the ci-tools
# binaries, Composer, and gitleaks in security.yml.
#
# zizmor runs at the end, at the version and hashes
# .github/zizmor-requirements.txt pins for CI (installed hash-checked on
# Linux, or a zizmor of that version on PATH elsewhere). Its findings are
# reported, not gating -- the same posture as CI -- except the supply-chain
# audits scripts/zizmor-gate.sh names, which gate here as they do in CI.
set -euo pipefail

# These two are now the only place either engine's version is set: CI runs this
# script, so there is no second copy to keep in step. Bumping one is a one-line
# change plus its checksums below, both copied from the vendor's own published
# checksums file, and nothing else in the repository has to move with it.
#
# Neither is tracked by Dependabot -- they are plain shell variables, not action
# pins -- but both are in scripts/check-pins.sh, and scripts/bump-pins.sh moves
# each version together with its checksums below. That is why every digest is a
# named variable in `KEY=value` form next to its version, rather than inline in
# the download call: one spelling, rewritten by one rule, the same as a
# Dockerfile `ARG`.
HADOLINT_VERSION=2.17.0
HADOLINT_SHA256_LINUX_X86_64=f6b18723466c74b16396a3d9a7018a7822592978a7246ddb6f4e2de1357706b3
HADOLINT_SHA256_LINUX_ARM64=10253e832d05a2a0abeae267260d2b046517b7e6249340f55672b6eb300f6ecf
HADOLINT_SHA256_MACOS_ARM64=bb33421eb8104943f62039656aeb8396a2fbc129a3f83f658217c54ca10c04f2
HADOLINT_SHA256_MACOS_X86_64=e72f0589bdc81a19cc83e4f5ca2f8c74be812fc6c158aacc04a3b56cfe944dc4
ACTIONLINT_VERSION=1.7.12
ACTIONLINT_SHA256_LINUX_AMD64=8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8
ACTIONLINT_SHA256_LINUX_ARM64=325e971b6ba9bfa504672e29be93c24981eeb1c07576d730e9f7c8805afff0c6
ACTIONLINT_SHA256_DARWIN_AMD64=5b44c3bc2255115c9b69e30efc0fecdf498fdb63c5d58e17084fd5f16324c644
ACTIONLINT_SHA256_DARWIN_ARM64=aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE="$ROOT/.lint-cache"
mkdir -p "$CACHE"
cd "$ROOT"

os="$(uname -s)" arch="$(uname -m)"
fail=0

note()  { printf '\n== %s\n' "$*"; }
die()   { printf 'error: %s\n' "$*" >&2; exit 2; }

# fetch <url> <dest> <sha256> -- cached download with mandatory verification.
fetch() {
  local url="$1" dest="$2" sum="$3"
  if [ -f "$dest" ] && echo "$sum  $dest" | sha256sum --check --status - 2>/dev/null; then
    return 0
  fi
  curl -fsSL --retry 3 -o "$dest.tmp" "$url"
  echo "$sum  $dest.tmp" > "$dest.sum"
  sha256sum --check --status "$dest.sum" || die "checksum mismatch for $url"
  rm -f "$dest.sum"
  mv "$dest.tmp" "$dest"
}

# --- hadolint: pinned release binary on every platform.
#
# These digests are the vendor's, not ours. hadolint publishes
#   releases/download/v<version>/checksums.sha256
# covering all five assets, so a bump means copying two lines out of that file
# rather than hashing a download and hoping it was the right one. This script
# used to say upstream published nothing and carried self-observed hashes
# instead; that was wrong. A hash you computed from your own download attests
# only to what you happened to fetch -- if the fetch was tampered with, you
# faithfully record the tampered digest and every later check passes.
#
# macOS was a PATH fallback for the same mistaken reason, with a warning when
# brew's hadolint differed from the pinned one. The vendor publishes macOS
# digests too, so it now gets the same pinned, verified binary as Linux and the
# skew it warned about cannot happen.
hadolint_bin=""
case "$os-$arch" in
  Linux-x86_64)
    fetch "https://github.com/hadolint/hadolint/releases/download/v${HADOLINT_VERSION}/hadolint-Linux-x86_64" \
      "$CACHE/hadolint" "$HADOLINT_SHA256_LINUX_X86_64" ;;
  Linux-aarch64|Linux-arm64)
    fetch "https://github.com/hadolint/hadolint/releases/download/v${HADOLINT_VERSION}/hadolint-Linux-arm64" \
      "$CACHE/hadolint" "$HADOLINT_SHA256_LINUX_ARM64" ;;
  Darwin-arm64)
    fetch "https://github.com/hadolint/hadolint/releases/download/v${HADOLINT_VERSION}/hadolint-macos-arm64" \
      "$CACHE/hadolint" "$HADOLINT_SHA256_MACOS_ARM64" ;;
  Darwin-x86_64)
    fetch "https://github.com/hadolint/hadolint/releases/download/v${HADOLINT_VERSION}/hadolint-macos-x86_64" \
      "$CACHE/hadolint" "$HADOLINT_SHA256_MACOS_X86_64" ;;
  *) die "unsupported platform $os-$arch" ;;
esac
chmod +x "$CACHE/hadolint"; hadolint_bin="$CACHE/hadolint"

# --- actionlint: pinned on all four platforms.
case "$os-$arch" in
  Linux-x86_64)  al_asset=linux_amd64  al_sum="$ACTIONLINT_SHA256_LINUX_AMD64" ;;
  Linux-aarch64|Linux-arm64) al_asset=linux_arm64 al_sum="$ACTIONLINT_SHA256_LINUX_ARM64" ;;
  Darwin-x86_64) al_asset=darwin_amd64 al_sum="$ACTIONLINT_SHA256_DARWIN_AMD64" ;;
  Darwin-arm64)  al_asset=darwin_arm64 al_sum="$ACTIONLINT_SHA256_DARWIN_ARM64" ;;
esac
# Cached per version. A bare `.lint-cache/actionlint` survived a version bump:
# the binary was only fetched when absent, so after a bump this script kept
# running the old engine locally while announcing the new version number.
actionlint_bin="$CACHE/actionlint-$ACTIONLINT_VERSION"
if [ ! -x "$actionlint_bin" ]; then
  fetch "https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_VERSION}/actionlint_${ACTIONLINT_VERSION}_${al_asset}.tar.gz" \
    "$CACHE/actionlint.tgz" "$al_sum"
  tar -xzf "$CACHE/actionlint.tgz" -C "$CACHE" actionlint
  mv "$CACHE/actionlint" "$actionlint_bin"
  rm -f "$CACHE/actionlint.tgz"
fi

command -v shellcheck >/dev/null || die "shellcheck not found (apt-get install shellcheck / brew install shellcheck)"
command -v jq >/dev/null || die "jq not found (apt-get install jq / brew install jq)"
# jq is whatever the runner ships (ubuntu-latest moved from 1.7 to 1.8 without
# notice, and 1.8 parses `X and (E) as $p | F` differently from 1.7, which broke
# the merge-bot self-test). Print the version so a failure can be matched to a
# jq change, and refuse one older than the 1.7 the filters are written for.
jq_version=$(jq --version)
note "$jq_version"
jq_v=${jq_version#jq-}
case "$jq_v" in
  1.[0-6]|1.[0-6].*|0.*) die "$jq_version is too old: the scripts need jq 1.7 or newer" ;;
esac

# --- 1. shellcheck: what CI runs, plus this repo's own scripts.
note "shellcheck (test scripts + scripts/)"
shellcheck ./*/test.sh scripts/*.sh || fail=1

# --- 2. hadolint, exactly as the CI lint job invokes it.
note "hadolint $HADOLINT_VERSION (failure-threshold: warning)"
"$hadolint_bin" --failure-threshold warning ./*/Dockerfile.ci || fail=1

# --- 3. actionlint: workflow validity, including the workflow_call structure
# --- and shellcheck over every run: block.
note "actionlint $ACTIONLINT_VERSION"
"$actionlint_bin" || fail=1

# --- 4. images.json validation -- the same checks as the CI lint job, kept in
# --- sync by hand: if you change one, change the other.
note "images.json cross-check"
{
  jq -e 'type == "array" and length > 0 and
         all(.[]; (.image | test("^ci-[a-z0-9]+$")) and
                  (.version | length > 0) and
                  (.mirror | length > 0) and
                  (.upstream | length > 0))' \
    .github/images.json >/dev/null
  for img in $(jq -r '.[].image' .github/images.json); do
    test -f "$img/Dockerfile.ci" || { echo "error: $img in images.json but $img/Dockerfile.ci missing"; exit 1; }
    test -x "$img/test.sh"       || { echo "error: $img/test.sh missing or not executable"; exit 1; }
  done
  for d in ci-*/; do
    jq -e --arg i "${d%/}" 'any(.[]; .image == $i)' .github/images.json >/dev/null \
      || { echo "error: directory $d has no images.json entry"; exit 1; }
  done

  # kubectl is pinned in two Dockerfiles -- ci-tools and ci-cloud -- so a
  # cluster deploy behaves identically whichever image runs it. Nothing made
  # that true except a comment, so assert it: a bump that updates one and not
  # the other is caught here rather than by someone debugging a version skew.
  for key in KUBECTL_VERSION KUBECTL_SHA256_AMD64 KUBECTL_SHA256_ARM64; do
    # `|| true` because this block runs with errexit suppressed (it sits inside
    # `{ ... } || fail=1`), so a non-matching grep must not look like a match.
    a=$(grep -m1 "^ARG $key=" ci-tools/Dockerfile.ci || true)
    b=$(grep -m1 "^ARG $key=" ci-cloud/Dockerfile.ci || true)
    # An ARG missing from BOTH files would otherwise compare "" = "" and pass,
    # so a rename or deletion would silently disable this check.
    if [ -z "$a" ] || [ -z "$b" ]; then
      echo "error: $key not found in ci-tools and/or ci-cloud Dockerfile.ci"
      exit 1
    fi
    if [ "$a" != "$b" ]; then
      echo "error: $key differs between ci-tools and ci-cloud"
      echo "  ci-tools: $a"
      echo "  ci-cloud: $b"
      exit 1
    fi
  done

  # Every other pin that more than one image carries must agree everywhere:
  # Composer in every PHP image, npm and Playwright in every Node image.
  # scripts/check-pins.sh reads the first copy and scripts/bump-pins.sh moves
  # all of them, so a copy that disagreed would be invisible to the drift
  # report. The set is read from the Dockerfiles of the images.json images,
  # not listed here, so an image the lifecycle workflow adds or retires
  # (scripts/image-lifecycle.sh) changes nothing in this check.
  shared=$(for img in $(jq -r '.[].image' .github/images.json); do
             sed -nE 's/^ARG ([A-Z0-9_]+)=.*/\1/p' "$img/Dockerfile.ci" | sort -u
           done | grep -vxE 'BASE_IMAGE|TARGETARCH' | sort | uniq -d)
  for key in $shared; do
    values=$(for img in $(jq -r '.[].image' .github/images.json); do
               grep -m1 "^ARG $key=" "$img/Dockerfile.ci" | sed "s|^|$img: |" || true
             done)
    if [ "$(printf '%s\n' "$values" | sed 's/^[^:]*: //' | sort -u | wc -l)" -ne 1 ]; then
      echo "error: $key differs between the images that pin it:"
      printf '%s\n' "$values" | sed 's/^/  /'
      exit 1
    fi
  done
  # And a runtime's shared pins are in every image of it, so a new line (or a
  # hand edit) cannot drop one: Composer in every ci-php*, npm and Playwright
  # in every ci-node*.
  for rule in node:NPM_VERSION node:PLAYWRIGHT_VERSION php:COMPOSER_VERSION php:COMPOSER_SHA256; do
    for img in $(jq -r --arg f "${rule%%:*}" '.[].image | select(test("^ci-" + $f + "[0-9]+$"))' .github/images.json); do
      grep -q "^ARG ${rule#*:}=" "$img/Dockerfile.ci" \
        || { echo "error: $img/Dockerfile.ci does not pin ${rule#*:}, which every ci-${rule%%:*} image does"; exit 1; }
    done
  done
} || fail=1

# --- 5. vuln-exceptions.json: the vulnerability gate's expiring, per-image,
# --- per-CVE exceptions (docs/adr/0006). build-image.yml and
# --- scripts/alerts-report.sh each re-check the fields they depend on and
# --- refuse to run on a malformed entry; this is where a bad entry is caught
# --- before it reaches either, and where the rules that only matter at review
# --- time are enforced: a real image, an id in the form Trivy prints, no
# --- duplicates, and no expiry more than 90 days out, so an exception cannot
# --- be parked and forgotten. Renewing one is a new PR with a new date.
# ---
# --- Every entry must also be narrowed to `paths` (literal Trivy paths: no
# --- leading "/", no glob characters) and/or `purls` (pkg:<type>/<name>@<version>
# --- as Trivy prints it). An entry with neither would excuse its id in every
# --- package of the image, which is not what an exception is for. And an
# --- entry with `purls` needs `paths` too: Trivy ANDs the two, so the paths
# --- keep the exception on the vendored copy it was written for, where purls
# --- alone would also excuse the same package and version added anywhere
# --- else. Where Trivy reports the finding with no path at all (pip's
# --- vendored packages, which it reads from pip/_vendor/bom.cdx.json under
# --- the aggregate target "Python"), the entry says so in `no_path`, so
# --- purl-only is a choice a reviewer saw rather than an omission. Trivy's
# --- ignore file never sees `no_path`.
# ---
# --- An entry that has already expired is a warning, not a failure: an expiry
# --- date passing must not break lint for every unrelated PR. Nor does it
# --- break the gate: the gate scans the published image with the same
# --- exceptions, so a finding the published image already carries is "known
# --- upstream" whether or not its entry has expired (docs/adr/0008); only a
# --- build that adds it anew is blocked. The alerts report lists expired
# --- entries for removal or renewal. "Expired" starts ON the `expires` date,
# --- the same boundary Trivy applies to the `expired_at` it is turned into.
# ---
# --- A subshell rather than the { } used above, so an `exit 1` here fails
# --- this check without skipping the rest of the battery.
note "vuln-exceptions.json"
(
  exc=.github/vuln-exceptions.json
  today=$(date -u +%Y-%m-%d)
  # errexit is off in here (this is the left side of `||`), so every jq call
  # checks its own status: a file that is not JSON must fail, not pass empty.
  if ! jq -e 'type == "array"' "$exc" >/dev/null; then
    echo "error: $exc is not a JSON array"
    exit 1
  fi
  if ! problems=$(jq -r --slurpfile images .github/images.json --arg today "$today" '
      def text: type == "string" and length > 0;
      def valid_date: type == "string"
        and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")
        and ((try (strptime("%Y-%m-%d") | mktime | strftime("%Y-%m-%d")) catch null) == .);
      ($images[0] | map(.image)) as $known
      | ($today | strptime("%Y-%m-%d") | mktime + 90 * 86400 | strftime("%Y-%m-%d")) as $limit
      | to_entries[]
      | .key as $n | .value as $e
      | "entry \($n) (\($e.image? // "?") \($e.id? // "?"))" as $at
      | if ($e | type) != "object" then "\($at): not an object"
        else
          ( ["image", "id", "package", "installed", "reason", "upstream", "expires"][]
            | select(($e[.] | text) | not) | "\($at): missing or empty \"\(.)\"" ),
          ( select(($e.image | text) and (any($known[]; . == $e.image) | not))
            | "\($at): image is not in .github/images.json" ),
          ( select(($e.id | text)
                   and ($e.id | test("^(CVE-[0-9]{4}-[0-9]+|GHSA-[a-z0-9]{4}-[a-z0-9]{4}-[a-z0-9]{4})$") | not))
            | "\($at): id is not a CVE-YYYY-N or GHSA-xxxx-xxxx-xxxx id as Trivy prints it" ),
          ( select(($e.expires | text) and ($e.expires | valid_date | not))
            | "\($at): expires \($e.expires) is not a valid YYYY-MM-DD date" ),
          ( select(($e.expires | valid_date) and $e.expires > $limit)
            | "\($at): expires \($e.expires) is more than 90 days after today (\($today)); the latest allowed is \($limit)" ),
          ( select(($e | has("paths") | not) and ($e | has("purls") | not))
            | "\($at): needs \"paths\" or \"purls\" (or both); an entry with neither would excuse the id in every package of the image" ),
          ( select($e | has("paths"))
            | select(($e.paths | type) != "array" or ($e.paths | length) == 0
                     or any($e.paths[]; text | not))
            | "\($at): paths, when present, must be a non-empty array of non-empty strings" ),
          ( select(($e.paths | type) == "array")
            | $e.paths[] | strings
            | select(startswith("/") or test("[*?\\[]"))
            | "\($at): path \(tojson) must be written as Trivy reports it: no leading \"/\" and no glob characters (*, ?, [)" ),
          ( select($e | has("purls"))
            | select(($e.purls | type) != "array" or ($e.purls | length) == 0
                     or any($e.purls[]; text | not))
            | "\($at): purls, when present, must be a non-empty array of non-empty strings" ),
          ( select(($e.purls | type) == "array")
            | $e.purls[] | strings
            | select(test("^pkg:[a-z]+/[^@\\s]+@[^\\s]+$") | not)
            | "\($at): purl \(tojson) is not pkg:<type>/<name>@<version>, the form Trivy prints (e.g. pkg:pypi/msgpack@1.1.2)" ),
          ( select(($e | has("purls")) and ($e | has("paths") | not) and ($e | has("no_path") | not))
            | "\($at): purls without paths would excuse the same package and version anywhere in the image; add the \"paths\" Trivy reports it at, or, where Trivy reports none, \"no_path\" saying why" ),
          ( select($e | has("no_path"))
            | select(($e.no_path | text | not) or ($e | has("paths")) or ($e | has("purls") | not))
            | "\($at): no_path, when present, must be a non-empty string, on an entry with purls and no paths" )
        end
    ' "$exc"); then
    echo "error: could not check $exc"
    exit 1
  fi
  if ! dups=$(jq -r '[.[] | select(type == "object") | "\(.image) \(.id)"] | group_by(.)[]
                     | select(length > 1) | "\(.[0]) appears \(length) times"' "$exc"); then
    echo "error: could not check $exc for duplicates"
    exit 1
  fi
  if [ -n "$dups" ]; then
    while IFS= read -r line; do
      problems="${problems}${problems:+$'\n'}duplicate (image, id): $line"
    done <<< "$dups"
  fi
  if [ -n "$problems" ]; then
    while IFS= read -r line; do echo "error: $exc: $line"; done <<< "$problems"
    exit 1
  fi
  if ! expired=$(jq -r --arg today "$today" \
      '.[] | select(.expires <= $today) | "\(.image) \(.id) (expires \(.expires))"' "$exc"); then
    echo "error: could not check $exc for expired entries"
    exit 1
  fi
  if [ -n "$expired" ]; then
    while IFS= read -r line; do
      echo "warning: $exc: expired, so it no longer excuses the finding in a build that adds it anew -- remove or renew it: $line"
    done <<< "$expired"
  fi
  echo "$(jq length "$exc") exception(s) checked"
) || fail=1

# --- 6. scripts/bump-pins.sh, tested offline against fixtures in the vendors'
# --- own file formats. It writes the checksums an automated bump can merge
# --- without a human reading them (docs/adr/0007), so a regression in it has
# --- to fail here, before it writes a wrong pin, not in the bump PR after.
# --- The same suite drives scripts/pin-bump-prs.sh against a local origin,
# --- since what it pushes over and dispatches is just as unwatched.
note "bump-pins and pin-bump-prs offline tests"
if ./scripts/test-bump-pins.sh > "$CACHE/test-bump-pins.log" 2>&1; then
  tail -1 "$CACHE/test-bump-pins.log"
else
  cat "$CACHE/test-bump-pins.log"; fail=1
fi

# --- 7. scripts/vuln-gate.sh, tested offline against small Trivy JSON
# --- reports. It decides whether an image publishes (docs/adr/0008), so a
# --- regression in it -- a comparison that lets a new finding through, or a
# --- report it cannot read passing as "no findings" -- must fail here.
note "vuln-gate offline tests"
if ./scripts/test-vuln-gate.sh > "$CACHE/test-vuln-gate.log" 2>&1; then
  tail -1 "$CACHE/test-vuln-gate.log"
else
  cat "$CACHE/test-vuln-gate.log"; fail=1
fi

# --- 7b. scripts/trivy-db-fresh.sh, tested offline against small `trivy
# --- version --format json` files. It is what stops a scan from running
# --- against a stale vulnerability or Java database, so a check that reads a
# --- stale, missing or unparsable timestamp as fresh must fail here.
note "trivy-db-fresh offline tests"
if ./scripts/test-trivy-db-fresh.sh > "$CACHE/test-trivy-db-fresh.log" 2>&1; then
  tail -1 "$CACHE/test-trivy-db-fresh.log"
else
  cat "$CACHE/test-trivy-db-fresh.log"; fail=1
fi

# --- 8. scripts/merge-bot-prs.sh, tested offline against canned API answers
# --- and a fake gh. It merges without a human (docs/adr/0008), so what it
# --- merges, refreshes and refuses is checked here, before it runs on main.
note "merge-bot-prs offline tests"
if ./scripts/test-merge-bot-prs.sh > "$CACHE/test-merge-bot-prs.log" 2>&1; then
  tail -1 "$CACHE/test-merge-bot-prs.log"
else
  cat "$CACHE/test-merge-bot-prs.log"; fail=1
fi

# --- 9. The image lifecycle (docs/adr/0009). `check` holds the files an
# --- image is spread across to images.json: the Dependabot docker
# --- directories, every ARG BASE_IMAGE default, the README catalog rows (base
# --- and tag) and count, the docs/images.md bullets, and the deprecation
# --- markers and notices generated from .github/lifecycle.json. The offline
# --- suite then drives scripts/image-lifecycle.sh -- which adds and retires
# --- images without a human -- against endoflife.date and registry fixtures,
# --- a fake gh and a local git origin, and scaffolds one image per family.
note "image lifecycle: consistency check and offline tests"
./scripts/image-lifecycle.sh check || fail=1
if ./scripts/test-image-lifecycle.sh > "$CACHE/test-image-lifecycle.log" 2>&1; then
  tail -1 "$CACHE/test-image-lifecycle.log"
else
  cat "$CACHE/test-image-lifecycle.log"; fail=1
fi

# --- 9b. scripts/strip-footers.sh, which edits pull request and issue
# --- descriptions with a write token, against a fake gh: it must remove a
# --- trailing footer and nothing else, from nobody else's text.
note "strip-footers offline tests"
if ./scripts/test-strip-footers.sh > "$CACHE/test-strip-footers.log" 2>&1; then
  tail -1 "$CACHE/test-strip-footers.log"
else
  cat "$CACHE/test-strip-footers.log"; fail=1
fi

# --- 10. scripts/verify-ref.sh, the bounded retry around build-image.yml's
# --- post-sign verification, tested offline with a fake check-published.sh
# --- and a fake sleep. It decides whether a just-published image's
# --- verification passes, so a retry that swallows a real failure, retries
# --- what it should not, or waits the wrong amount must fail here.
note "verify-ref offline tests"
if ./scripts/test-verify-ref.sh > "$CACHE/test-verify-ref.log" 2>&1; then
  tail -1 "$CACHE/test-verify-ref.log"
else
  cat "$CACHE/test-verify-ref.log"; fail=1
fi

# --- 11. scripts/check-public.sh, the anonymous-pull check run after every
# --- publish and by the published-image audit, tested offline with a fake
# --- curl and a fake sleep. It must call a private package private, retry
# --- what may be lag, and never use a credential, so each is checked here.
note "check-public offline tests"
if ./scripts/test-check-public.sh > "$CACHE/test-check-public.log" 2>&1; then
  tail -1 "$CACHE/test-check-public.log"
else
  cat "$CACHE/test-check-public.log"; fail=1
fi

# --- 12. The anonymous-pull part of scripts/check-published.sh, the
# --- published-image audit, tested offline with fake docker, cosign and
# --- curl: a private package is an issue, a missing one is not told to go
# --- public, and the time budget stops a hanging registry from running the
# --- audit past its timeout.
note "check-published offline tests"
if ./scripts/test-check-published.sh > "$CACHE/test-check-published.log" 2>&1; then
  tail -1 "$CACHE/test-check-published.log"
else
  cat "$CACHE/test-check-published.log"; fail=1
fi

# --- 13. scripts/osv-scan-sbom.sh, tested offline with a fake osv-scanner.
# --- Its upload SARIF must stay an empty run -- that is what keeps every
# --- osv-<image>-<arch> code-scanning category closed (docs/adr/0003,
# --- amendment of 2026-10-14) -- and a scan that did not complete must leave
# --- nothing behind to upload as a clean one.
note "osv-scan-sbom offline tests"
if ./scripts/test-osv-scan-sbom.sh > "$CACHE/test-osv-scan-sbom.log" 2>&1; then
  tail -1 "$CACHE/test-osv-scan-sbom.log"
else
  cat "$CACHE/test-osv-scan-sbom.log"; fail=1
fi

# --- 14. scripts/alerts-report.sh, tested offline against small copies of
# --- the code-scanning and Dependabot API output: what is fixable, excepted
# --- or not actionable, the exit code, and the capped list it prints to the
# --- job log.
note "alerts-report offline tests"
if ./scripts/test-alerts-report.sh > "$CACHE/test-alerts-report.log" 2>&1; then
  tail -1 "$CACHE/test-alerts-report.log"
else
  cat "$CACHE/test-alerts-report.log"; fail=1
fi

# --- 15. scripts/filter-scorecard-sarif.sh, tested offline against a
# --- Scorecard-shaped SARIF: an accepted line is dropped, a new unpinned line
# --- in the same file is not, an unresolvable location is never dropped, and
# --- a bad .github/scorecard-accepted.json writes nothing. The same suite
# --- validates the real list and runs it against this tree, so a
# --- Dockerfile.ci whose FROM ${BASE_IMAGE} it no longer covers fails here,
# --- not on the next Scorecard run on main (the only place it runs).
note "filter-scorecard-sarif offline tests"
if ./scripts/test-filter-scorecard-sarif.sh > "$CACHE/test-filter-scorecard-sarif.log" 2>&1; then
  tail -1 "$CACHE/test-filter-scorecard-sarif.log"
else
  cat "$CACHE/test-filter-scorecard-sarif.log"; fail=1
fi

# --- 16. scripts/verify-published-layers.sh, tested offline with a fake
# --- docker: the pushed image passes only when its layers and run config
# --- equal the tested image's, attestations are not mistaken for the image,
# --- and a registry that cannot be read is a failure, never a pass. The same
# --- suite checks build-image.yml's wiring: the check sits between the push
# --- and "Export digest", the test build and the push get the same inputs,
# --- the one push retry is a copy of the push, and the digest verified and
# --- exported is that of the push that succeeded.
note "verify-published-layers offline tests"
if ./scripts/test-verify-published-layers.sh > "$CACHE/test-verify-published-layers.log" 2>&1; then
  tail -1 "$CACHE/test-verify-published-layers.log"
else
  cat "$CACHE/test-verify-published-layers.log"; fail=1
fi

# --- 17. The secret scans' configuration. .github/trivy-secret.yaml turns
# --- Trivy's built-in allow rules off for every secret scan, and Trivy reads
# --- a missing or unreferenced config as "no config" -- every allow rule
# --- back on -- without a word. So: the file disables exactly the built-in
# --- allow-rule IDs of the Trivy release it names (copied from
# --- pkg/fanal/secret/builtin-allow-rules.go at that tag; update this list,
# --- the file and its `# trivy-version:` line together), every Trivy secret
# --- scan in the workflows points TRIVY_SECRET_CONFIG at it, and the image
# --- gate's fixture exceptions (.github/trivy-secret-ignore.yaml) stay in
# --- the narrow form that file's header describes: one rule ID per entry,
# --- exact image paths, `*` for a version segment only, a statement each.
# --- Line-based, like the file format it checks: there is no YAML parser
# --- here, and the files are written to be read this way.
note "secret scan configuration"
(
  cfg=.github/trivy-secret.yaml
  ign=.github/trivy-secret-ignore.yaml
  builtin_allow_ids="anaconda-log dist-info examples golang locale-dir markdown node.js python rubygems tests usr-dirs vendor wordpress"
  bad=0
  err() { echo "error: $*"; bad=1; }
  for f in "$cfg" "$ign"; do
    [ -s "$f" ] || { echo "error: $f is missing or empty"; exit 1; }
  done
  ver=$(sed -nE 's/^# trivy-version: ([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' "$cfg")
  [ -n "$ver" ] || err "$cfg has no '# trivy-version: X.Y.Z' line"
  # The disable-allow-rules list: from its key to the next top-level key.
  ids=$(awk '/^disable-allow-rules:/ { on = 1; next }
             on && /^[^[:space:]#]/ { on = 0 }
             on && /^  - / { print $2 }' "$cfg" | sort)
  dups=$(printf '%s\n' "$ids" | uniq -d)
  [ -z "$dups" ] || err "$cfg disables an allow rule twice: $dups"
  if [ "$(printf '%s\n' "$ids" | sort -u | paste -sd' ' -)" != "$builtin_allow_ids" ]; then
    err "$cfg disable-allow-rules is not exactly Trivy $ver's built-in allow rules"
    echo "  file:     $(printf '%s\n' "$ids" | sort -u | paste -sd' ' -)"
    echo "  expected: $builtin_allow_ids"
  fi
  if grep -qE '^(enable-builtin-rules|disable-rules):' "$cfg"; then
    err "$cfg turns built-in detection rules off; it is meant to change the allow rules only"
  fi
  # A custom allow rule may only match content: one with a path would skip
  # whole files for every rule. File fixtures belong in $ign.
  awk '/^allow-rules:/ { on = 1; next } on && /^[^[:space:]#]/ { on = 0 }
       on && /^[[:space:]]+path:/ { print FILENAME ":" NR ": " $0 }' "$cfg" | while IFS= read -r line; do
    echo "error: a path allow rule skips the whole file for every rule; excuse a file fixture in $ign instead: $line"
    exit 1
  done || bad=1
  while IFS= read -r id; do
    case " $builtin_allow_ids " in
      *" $id "*) err "$cfg: custom allow rule '$id' reuses a built-in ID, so disable-allow-rules disables it too" ;;
    esac
  done < <(awk '/^allow-rules:/ { on = 1; next } on && /^[^[:space:]#]/ { on = 0 }
                on && /^  - id:/ { print $3 }' "$cfg")

  # Every Trivy secret scan in the workflows uses the config: within each
  # step that says `scanners: secret`, a TRIVY_SECRET_CONFIG line naming it.
  for wf in .github/workflows/*.yml; do
    awk -v cfg="$cfg" -v wf="$wf" '
      function done_step() {
        if (secret && !conf) { printf "error: %s:%d: a Trivy secret scan without TRIVY_SECRET_CONFIG: %s\n", wf, start, cfg; bad = 1 }
        secret = 0; conf = 0
      }
      /^      - name:/ { done_step(); start = NR }
      /^[[:space:]]+scanners:.*secret/ { secret = 1 }
      $0 ~ "^[[:space:]]+TRIVY_SECRET_CONFIG: " cfg "$" { conf = 1 }
      END { done_step(); exit bad }' "$wf" || bad=1
  done
  grep -q "trivyignores: $ign\$" .github/workflows/build-image.yml \
    || err "build-image.yml's Secret gate does not pass $ign as trivyignores"

  # The exceptions file. Paths are what an image scan reports: absolute, no
  # `**`, `?`, `[` or `{`; a `*` only as part of one segment.
  entries=$(grep -c '^  - id: ' "$ign" || true)
  statements=$(grep -c '^    statement: "' "$ign" || true)
  [ "$entries" -gt 0 ] || err "$ign has no entries"
  [ "$entries" = "$statements" ] || err "$ign: $entries entries but $statements statements; every entry needs one"
  if grep -nE '^[^ #]' "$ign" | grep -vqE '^[0-9]+:secrets:$'; then
    err "$ign: only a top-level 'secrets:' list is allowed (vulnerabilities belong in .github/vuln-exceptions.json)"
  fi
  awk '/^  - id: / { id = $3; paths = 0; next }
       /^    paths:/ { inpaths = 1; next }
       inpaths && /^      - / { paths++; next }
       { inpaths = 0 }
       /^    statement:/ { if (!paths) { print "error: entry " id " has no paths"; bad = 1 } }
       END { exit bad }' "$ign" || bad=1
  while IFS= read -r p; do
    case "$p" in
      /*) ;;
      *) err "$ign: path \"$p\" must be absolute, as an image scan reports it" ;;
    esac
    case "$p" in
      *'**'*|*'?'*|*'['*|*'{'*) err "$ign: path \"$p\" may use only '*', within one segment" ;;
    esac
  done < <(sed -nE 's/^      - "(.*)"$/\1/p' "$ign")
  if grep -nE '^      - ' "$ign" | grep -vqE '^[0-9]+:      - "[^"]+"$'; then
    err "$ign: every path must be one double-quoted string"
  fi
  [ "$bad" -eq 0 ] || exit 1
  echo "Trivy $ver: $(printf '%s\n' "$ids" | grep -c .) built-in allow rules disabled; $entries fixture exception(s), $(sed -nE 's/^      - "(.*)"$/\1/p' "$ign" | grep -c .) path(s)"
) || fail=1

# --- 18. The zizmor supply-chain gate (docs/adr/0003, amendment of
# --- 2026-12-21). security.yml's "Supply-chain audit (gate)" runs zizmor online
# --- and fails the job on impostor-commit, ref-version-mismatch,
# --- known-vulnerable-actions, unpinned-uses and forbidden-uses, through
# --- scripts/zizmor-gate.sh, which is tested offline here. Two things only
# --- this script can check, because they are about the diff and not the
# --- result: that the zizmor config is the one every run reads, and that no PR
# --- can make the gate green by silencing the finding in the same diff -- with
# --- an inline `# zizmor: ignore[<gated audit>]` or an `ignore:` in the
# --- config. (Ignores of other audits are untouched.)
note "zizmor supply-chain gate: offline tests and configuration"
(
  gated='impostor-commit|ref-version-mismatch|known-vulnerable-actions|unpinned-uses|forbidden-uses'
  bad=0
  err() { echo "error: $*"; bad=1; }
  [ -s .github/zizmor.yml ] || err ".github/zizmor.yml is missing or empty"
  # No ignore of a gated audit: inline, or in the config.
  if grep -rnE "zizmor:[[:space:]]*ignore\[([^]]*[^a-z-])?($gated)([^a-z-][^]]*)?\]" .github; then
    err "a zizmor ignore comment names an audit the supply-chain gate runs; fix the finding instead"
  fi
  if grep -nE '^[[:space:]]*ignore:' .github/zizmor.yml; then
    err ".github/zizmor.yml ignores findings; the gate's audits are not to be silenced there"
  fi
  # The gate and the report read the same config, explicitly.
  for wf in .github/workflows/*.yml; do
    while IFS= read -r line; do
      case "$line" in
        *'--config .github/zizmor.yml'*|*'--version'*) ;;
        *) err "$wf: zizmor run without --config .github/zizmor.yml: $line" ;;
      esac
    done < <(grep -E '^[[:space:]]+(if .*; then )?zizmor ' "$wf" | sed -E 's/^[[:space:]]+//' || true)
  done
  # Both gate runs (CI online, lint offline) are strict about collection: a
  # workflow zizmor cannot validate is a failure, not a skipped file.
  for f in .github/workflows/security.yml scripts/lint.sh; do
    # shellcheck disable=SC2016 # a literal "$zizmor_bin" in the pattern
    if grep -E '(^|[[:space:]"])(zizmor|"\$zizmor_bin") .*--no-exit-codes' "$f" | grep -vq -- '--strict-collection'; then
      err "$f: a gate zizmor run (--no-exit-codes) without --strict-collection"
    fi
  done
  # The gate step cannot silently become a report: no continue-on-error, and
  # it still runs the gate script.
  awk '/^      - name: Supply-chain audit \(gate\)/ { on = 1; next }
       on && /^      - name:/ { on = 0 }
       on && /continue-on-error/ { print "error: the supply-chain gate step has continue-on-error"; bad = 1 }
       on && /scripts\/zizmor-gate\.sh/ { seen = 1 }
       END { if (!seen) { print "error: security.yml has no Supply-chain audit (gate) step that runs scripts/zizmor-gate.sh"; bad = 1 } exit bad }' \
    .github/workflows/security.yml || bad=1
  [ "$bad" -eq 0 ] || exit 1
  if ./scripts/test-zizmor-gate.sh > "$CACHE/test-zizmor-gate.log" 2>&1; then
    tail -1 "$CACHE/test-zizmor-gate.log"
  else
    cat "$CACHE/test-zizmor-gate.log"; exit 1
  fi
) || fail=1

# --- 19. The supply chain of the build itself (docs/security.md, "Pinned tool
# --- versions"; docs/adr/0001, "Digest control"). Three things the signing
# --- build trusts that nothing else checked, each wired through a few lines of
# --- workflow that a later edit could undo without any test noticing:
# --- the BuildKit daemon and the SBOM generator image (pinned by digest in
# --- .github/tool-pins.env, read by scripts/buildx-pins.sh, tested offline here
# --- along with the wiring in every workflow); and, on main, the base image
# --- the build is FROM, which is the mirror ref by the digest the mirror job
# --- verified, never the mirror tag the build job would resolve again.
note "BuildKit and SBOM generator pins; the build's base is the verified mirror digest"
if ./scripts/test-buildx-pins.sh > "$CACHE/test-buildx-pins.log" 2>&1; then
  tail -1 "$CACHE/test-buildx-pins.log"
else
  cat "$CACHE/test-buildx-pins.log"; fail=1
fi
(
  bad=0
  err() { echo "error: $*"; bad=1; }
  bi=.github/workflows/build-image.yml bp=.github/workflows/build-and-push.yml
  base=$(grep -E '^      BUILD_BASE_IMAGE:' "$bi" || true)
  case "$base" in
    *'inputs.base_ref'*) ;;
    *) err "$bi: BUILD_BASE_IMAGE on main is not inputs.base_ref, the mirror ref by the digest the mirror job verified" ;;
  esac
  case "$base" in
    *'inputs.mirror'*|*format*) err "$bi: BUILD_BASE_IMAGE builds the mirror ref from its tag; on main it must be the digest the mirror job verified (inputs.base_ref)" ;;
  esac
  grep -qE '^      refs: [$][{][{] steps[.]mirror[.]outputs[.]refs [}][}]' "$bp" \
    || err "$bp: the mirror job does not output the verified refs (steps.mirror.outputs.refs)"
  grep -qE '^      base_ref: [$][{][{] fromJSON[(]needs[.]mirror[.]outputs[.]refs' "$bp" \
    || err "$bp: the image job does not pass base_ref from the mirror job's outputs"
  awk '/^      - name: Check the base is the digest the mirror job verified/ { on = 1; next }
       on && /^      - name:/ { on = 0 }
       on && /^        if: github.event_name != .pull_request. && github.ref == .refs\/heads\/main./ { seen = 1 }
       END { exit !seen }' "$bi" \
    || err "$bi: no main-only 'Check the base is the digest the mirror job verified' step"
  [ "$bad" -eq 0 ]
) || fail=1

# --- 20. scripts/check-ruleset.sh, tested offline against hand-written rule
# --- lists: what main's ruleset must enforce lives in
# --- .github/ruleset-expected.json (every required check bound to GitHub
# --- Actions, squash the only merge method), and security.yml reports any
# --- difference as a warning -- report only, since a repository setting is
# --- not part of a pull request. The same suite checks the expected file.
note "check-ruleset offline tests"
if ./scripts/test-check-ruleset.sh > "$CACHE/test-check-ruleset.log" 2>&1; then
  tail -1 "$CACHE/test-check-ruleset.log"
else
  cat "$CACHE/test-check-ruleset.log"; fail=1
fi

# --- 21. scripts/check-dockerfiles.sh over every ci-*/Dockerfile.ci, and its
# --- offline tests. Gating. Every `tar` extraction must pass --no-same-owner and
# --- --no-same-permissions (a release tarball extracted as root keeps the
# --- archive's uid/gid and modes, which leaves a tool root runs owned by an
# --- ordinary uid or world-writable), and no instruction may
# --- turn TLS verification or apt/package signing off or change the trusted
# --- CAs (curl -k, trusted=1/Trusted: yes, NODE_TLS_REJECT_UNAUTHORIZED, ...) without a
# --- reviewed `# lint: allow-tls <reason>`. hadolint has no rule for either.
# --- The tests also run it over a copy of the real Dockerfiles with the flag
# --- stripped, so the check cannot quietly stop matching.
note "Dockerfile tar ownership and TLS denylist"
./scripts/check-dockerfiles.sh || fail=1
if ./scripts/test-check-dockerfiles.sh > "$CACHE/test-check-dockerfiles.log" 2>&1; then
  tail -1 "$CACHE/test-check-dockerfiles.log"
else
  cat "$CACHE/test-check-dockerfiles.log"; fail=1
fi

# --- 22. scripts/check-fs-delta.sh, tested offline against hand-written
# --- `find` listings. It decides whether the image build passes the "files
# --- owned by a non-root user" gate in build-image.yml (the part that needs
# --- Docker runs only in CI), so a comparison that lets an added path through,
# --- or a listing it cannot read passing as "nothing", must fail here. The
# --- same suite checks the step's wiring in the workflow.
note "check-fs-delta offline tests"
if ./scripts/test-check-fs-delta.sh > "$CACHE/test-check-fs-delta.log" 2>&1; then
  tail -1 "$CACHE/test-check-fs-delta.log"
else
  cat "$CACHE/test-check-fs-delta.log"; fail=1
fi

# --- 22b. scripts/imagetools-create.sh, the bounded retry around `imagetools
# --- create`, tested offline with a fake docker. The two steps that call it
# --- run only on main, so no pull request executes them: the suite takes their
# --- run: blocks out of the workflows and runs them, and checks that a
# --- persistent failure still fails the step, that the mirror comparison stays
# --- strict, and that the script rebuilds everything when it changes.
note "imagetools-create offline tests"
if ./scripts/test-imagetools-create.sh > "$CACHE/test-imagetools-create.log" 2>&1; then
  tail -1 "$CACHE/test-imagetools-create.log"
else
  cat "$CACHE/test-imagetools-create.log"; fail=1
fi

# --- 23. zizmor, reported -- the same posture as CI, where
# --- its findings surface through code scanning rather than a red job. The
# --- exception is the offline half of the supply-chain gate (unpinned-uses and
# --- forbidden-uses; the online audits need a GitHub token and run in CI only).
# --- The version, and the hash of each linux wheel, are the ones CI installs:
# --- .github/zizmor-requirements.txt, which the pin-bump bot moves. On Linux it
# --- is installed the way CI installs it, into a venv cached per version, by
# --- pip with --require-hashes, so nothing unverified runs. `uvx zizmor`
# --- would take whatever PyPI calls latest, unhashed. Elsewhere (macOS: the
# --- file lists linux wheels only) a zizmor already on PATH is used, but only
# --- when it is that version.
zizmor_version=$(sed -nE 's/^zizmor==([^[:space:]]+).*/\1/p' .github/zizmor-requirements.txt)
note "zizmor $zizmor_version (reported; the supply-chain audits gate)"
zizmor_bin=""
if [ -z "$zizmor_version" ]; then
  echo "error: no zizmor== pin in .github/zizmor-requirements.txt"; fail=1
elif [ -n "${GITHUB_ACTIONS:-}" ]; then
  # The CI lint job: security.yml installs this same zizmor and runs it as
  # its own job, with SARIF. Installing it here as well would only add a
  # PyPI download to every lint run.
  echo "skipped in CI: security.yml runs zizmor $zizmor_version as its own job"
  zizmor_version=""
elif [ "$os" = Linux ] && command -v python3 >/dev/null; then
  zizmor_venv="$CACHE/zizmor-$zizmor_version"
  if [ ! -x "$zizmor_venv/bin/zizmor" ]; then
    rm -rf "$zizmor_venv"
    if python3 -m venv "$zizmor_venv" >/dev/null 2>&1 \
       && "$zizmor_venv/bin/python" -m pip install --quiet --disable-pip-version-check --no-cache-dir \
            --require-hashes --no-deps --only-binary :all: -r .github/zizmor-requirements.txt; then
      :
    else
      rm -rf "$zizmor_venv"
    fi
  fi
  if [ -x "$zizmor_venv/bin/zizmor" ]; then zizmor_bin="$zizmor_venv/bin/zizmor"; fi
fi
if [ -z "$zizmor_bin" ] && [ -n "$zizmor_version" ] && command -v zizmor >/dev/null \
   && [ "$(zizmor --version 2>/dev/null | awk '{ print $2 }')" = "$zizmor_version" ]; then
  zizmor_bin=$(command -v zizmor)
fi
if [ -n "$zizmor_bin" ]; then
  "$zizmor_bin" --no-progress --offline --config .github/zizmor.yml . || true
  # --no-exit-codes: a finding is not an exit status here, only a run that
  # could not finish is, and that fails the check. --strict-collection: a
  # workflow zizmor cannot validate is a failed run, not a warning and a file
  # that no audit looked at. Logs go to stderr, JSON to stdout.
  if "$zizmor_bin" --no-progress --offline --no-exit-codes --strict-collection --config .github/zizmor.yml --format json . \
       > "$CACHE/zizmor-offline.json" 2> "$CACHE/zizmor-offline.err"; then
    ./scripts/zizmor-gate.sh "$CACHE/zizmor-offline.json" || fail=1
  else
    cat "$CACHE/zizmor-offline.err"; echo "error: zizmor did not complete"; fail=1
  fi
  # Planted defect: next to a valid workflow, one zizmor cannot validate (a
  # value the schema rejects, plus an unpinned action) must make only
  # --strict-collection fail. Without the flag zizmor skips that file with a
  # warning and audits the clean valid one: exit 0 (the control run keeps
  # zizmor's own exit codes, so any finding in it would also fail). That proves
  # the strict run below is what rejects the file, not some other failure.
  zizmor_plant=$(mktemp -d "$CACHE/zizmor-plant.XXXXXX")
  mkdir -p "$zizmor_plant/.github/workflows"
  printf '%s\n' 'on: push' 'permissions: {}' 'jobs:' '  j:' '    runs-on: ubuntu-latest' \
    '    steps:' '      - run: echo ok' \
    > "$zizmor_plant/.github/workflows/valid.yml"
  printf '%s\n' 'on: push' 'jobs:' '  j:' '    runs-on: ubuntu-latest' '    timeout-minutes: abc' \
    '    steps:' '      - uses: evil/thing@v1' > "$zizmor_plant/.github/workflows/planted.yml"
  if ! "$zizmor_bin" --no-progress --offline --config .github/zizmor.yml \
       --format json "$zizmor_plant" > "$zizmor_plant/lax.json" 2> "$zizmor_plant/lax.txt"; then
    echo "error: zizmor self-test control run (no --strict-collection) failed; the planted check proves nothing"; fail=1
  elif "$zizmor_bin" --no-progress --offline --no-exit-codes --strict-collection --config .github/zizmor.yml \
       --format json "$zizmor_plant" > "$zizmor_plant/out.json" 2> "$zizmor_plant/err.txt"; then
    echo "error: zizmor --strict-collection passed a workflow it could not validate; the gate would skip such files"; fail=1
  elif ! grep -q 'failed to load .*planted\.yml as workflow' "$zizmor_plant/err.txt"; then
    cat "$zizmor_plant/err.txt"; echo "error: zizmor --strict-collection failed, but not on the planted workflow"; fail=1
  else
    echo "zizmor --strict-collection rejects an unvalidatable workflow the default run skips (planted defect)"
  fi
  rm -rf "$zizmor_plant"
elif [ -n "$zizmor_version" ]; then
  echo "zizmor $zizmor_version not available -- skipped (Linux: python3 with venv and pip; elsewhere: zizmor $zizmor_version on PATH)"
fi

echo
if [ "$fail" -ne 0 ]; then
  echo "LINT FAILED -- one or more gating checks above reported problems"
  exit 1
fi
echo "LINT PASSED -- this is the CI lint job; a green run here is a green run there"
