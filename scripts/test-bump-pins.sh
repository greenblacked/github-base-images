#!/usr/bin/env bash
# Offline tests for scripts/bump-pins.sh, and for scripts/pin-bump-prs.sh on top
# of it (case 6). No network: every vendor response is a fixture written below,
# in the vendor's real file format, and bump-pins.sh refuses to fall through to
# the network for a URL that has no fixture. The pin-bump-prs.sh cases push to a
# local bare repository and answer GitHub from canned files and a fake gh.
#
#   ./scripts/test-bump-pins.sh        # run by scripts/lint.sh, so CI runs it too
#
# Each case runs against a scratch copy of the files bump-pins.sh edits, with
# the pins first forced to a fixed baseline -- so the tests do not start
# failing the day the real pins move past the fixture versions.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$here/.." && pwd)
bump="$here/bump-pins.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

# --- fixtures ----------------------------------------------------------------
fx="$work/fixtures"
mkdir -p "$fx"
: > "$fx/urls"
# serve URL FILE -- FILE's content (written by the caller) answers URL.
serve() { printf '%s %s\n' "$1" "$2" >> "$fx/urls"; }
# reserve URL FILE -- URL answers FILE from now on, whatever it answered before.
reserve() { awk -v u="$1" '$1 != u' "$fx/urls" > "$fx/urls.new"; mv "$fx/urls.new" "$fx/urls"; serve "$1" "$2"; }
# The vendors' official key URLs (bump-pins.sh's KEYS table), which every gpg
# row refreshes its key from first: unreachable unless a case says otherwise,
# so the committed (test) key is used as it is.
AWSDOC=https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html
serve "$AWSDOC" @404
serve https://www.hashicorp.com/.well-known/pgp-key.txt @404
serve https://download.docker.com/linux/debian/gpg @404
# A stand-in vendor digest: distinct per label, and plainly not a real one.
fake() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
gh_release() { # REPO TAG DATE
  local f; f="rel-$(printf '%s' "$1-$2" | tr '/' '_').json"
  printf '{"tag_name":"%s","published_at":"%s"}\n' "$2" "$3" > "$fx/$f"
  serve "https://api.github.com/repos/$1/releases/tags/$2" "$f"
}
G=https://github.com

# A fake cosign, first on PATH for every case (pin-bump-prs.sh's included), so
# no test depends on a real one, or on Sigstore being reachable. It decides
# what the real one decides on:
#   verify-blob --bundle             the bundle is over this file's exact
#                                    bytes, by exactly the identity and issuer
#   verify-blob --signature --certificate
#                                    the certificate is PEM (cosign is handed
#                                    the decoded file), names exactly the
#                                    identity and issuer, and the signature is
#                                    over this file's bytes
#   verify-blob-attestation          the bundle's predicate is the --type, the
#                                    --digest is one of its subjects, and the
#                                    identity, issuer and every GitHub
#                                    workflow binding asked for match
# Its "bundles", signatures and certificates are written by the helpers
# below. Any flag it does not know (--insecure-ignore-tlog, say) is refused.
# Every call is logged.
mkdir -p "$work/cosign-bin"
cat > "$work/cosign-bin/cosign" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_COSIGN_LOG"
cmd="${1:-}"; shift
case "$cmd" in
  verify-blob|verify-blob-attestation) ;;
  *) echo "cosign (fake): only verify-blob and verify-blob-attestation" >&2; exit 2 ;;
esac
bundle="" id="" iss="" file="" sig="" cert="" type="" digest="" alg="" repo="" ref="" trigger=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bundle) bundle="$2"; shift 2 ;;
    --certificate-identity) id="$2"; shift 2 ;;
    --certificate-oidc-issuer) iss="$2"; shift 2 ;;
    --signature) sig="$2"; shift 2 ;;
    --certificate) cert="$2"; shift 2 ;;
    --type) type="$2"; shift 2 ;;
    --digest) digest="$2"; shift 2 ;;
    --digestAlg) alg="$2"; shift 2 ;;
    --certificate-github-workflow-repository) repo="$2"; shift 2 ;;
    --certificate-github-workflow-ref) ref="$2"; shift 2 ;;
    --certificate-github-workflow-trigger) trigger="$2"; shift 2 ;;
    -*) echo "cosign (fake): unexpected flag $1" >&2; exit 2 ;;
    *) file="$1"; shift ;;
  esac
done
if [ -z "$id" ] || [ -z "$iss" ]; then echo "Error: no identity to verify against" >&2; exit 1; fi
if [ "$cmd" = verify-blob-attestation ]; then
  if [ -z "$bundle" ] || [ -z "$type" ] || [ -z "$digest" ] || [ "$alg" != sha256 ] || [ -n "$file" ]; then
    echo "Error: incomplete verify-blob-attestation call" >&2; exit 1
  fi
  jq -e '.fake == "attestation"' "$bundle" >/dev/null 2>&1 || { echo "Error: not a bundle" >&2; exit 1; }
  jq -e --arg t "$type" '.type == $t' "$bundle" >/dev/null || { echo "Error: invalid predicate type" >&2; exit 1; }
  jq -e --arg d "$digest" '.subjects | index($d)' "$bundle" >/dev/null \
    || { echo "Error: provided artifact digest does not match any digest in statement" >&2; exit 1; }
  jq -e --arg i "$id" --arg o "$iss" '.identity == $i and .issuer == $o' "$bundle" >/dev/null \
    || { echo "Error: no matching CertificateIdentity found" >&2; exit 1; }
  jq -e --arg r "$repo" '$r == "" or .repository == $r' "$bundle" >/dev/null \
    || { echo "Error: expected GithubWorkflowRepository to be \"$repo\"" >&2; exit 1; }
  jq -e --arg f "$ref" '$f == "" or .ref == $f' "$bundle" >/dev/null \
    || { echo "Error: expected GithubWorkflowRef to be \"$ref\"" >&2; exit 1; }
  jq -e --arg g "$trigger" '$g == "" or .trigger == $g' "$bundle" >/dev/null \
    || { echo "Error: expected GithubWorkflowTrigger to be \"$trigger\"" >&2; exit 1; }
  echo "Verified OK" >&2; exit 0
fi
[ -f "$file" ] || { echo "Error: no blob" >&2; exit 1; }
h=$(sha256sum "$file" | cut -d' ' -f1)
if [ -n "$bundle" ]; then
  if [ -n "$sig" ] || [ -n "$cert" ]; then echo "Error: bundle and signature both given" >&2; exit 1; fi
  jq -e --arg h "$h" '.fake == "sigstore" and .sha256 == $h' "$bundle" >/dev/null 2>&1 \
    || { echo "Error: failed to verify signature" >&2; exit 1; }
  claims=$(cat "$bundle")
else
  if [ -z "$sig" ] || [ -z "$cert" ]; then echo "Error: incomplete verify-blob call" >&2; exit 1; fi
  head -1 "$cert" | grep -qx -- '-----BEGIN CERTIFICATE-----' \
    || { echo "Error: loading cert: error during PEM decoding" >&2; exit 1; }
  claims=$(sed '1d;$d' "$cert" | base64 -d 2>/dev/null)
  [ "$(cat "$sig")" = "$h" ] || { echo "Error: failed to verify signature" >&2; exit 1; }
fi
jq -e --arg i "$id" --arg o "$iss" '.identity == $i and .issuer == $o' <<<"$claims" >/dev/null 2>&1 \
  || { echo "Error: no matching CertificateIdentity found" >&2; exit 1; }
echo "Verified OK" >&2
EOF
chmod +x "$work/cosign-bin/cosign"
export PATH="$work/cosign-bin:$PATH" FAKE_COSIGN_LOG="$work/cosign.log"
: > "$FAKE_COSIGN_LOG"
# sign_sigstore URL FILE IDENTITY [ISSUER] -- serve URL.sigstore.json, a fake
# bundle over fixture FILE's bytes as IDENTITY.
sign_sigstore() {
  jq -n --arg h "$(sha256sum "$fx/$2" | cut -d' ' -f1)" --arg i "$3" --arg o "${4:-https://token.actions.githubusercontent.com}" \
    '{fake: "sigstore", sha256: $h, identity: $i, issuer: $o}' > "$fx/$2.sigstore.json"
  serve "$1.sigstore.json" "$2.sigstore.json"
}
# fake_attestation OUT TYPE IDENTITY REPO REF ISSUER DIGEST... -- a fake
# attestation bundle in fixture OUT: TYPE provenance for those subjects,
# signed as IDENTITY from REPO at REF (pushed), by ISSUER.
fake_attestation() {
  local out="$1" type="$2" id="$3" repo="$4" ref="$5" iss="$6"; shift 6
  printf '%s\n' "$@" | jq -R . | jq -sc --arg t "$type" --arg i "$id" --arg r "$repo" --arg f "$ref" --arg o "$iss" \
    '{fake: "attestation", type: $t, identity: $i, issuer: $o, repository: $r, ref: $f, trigger: "push", subjects: .}' > "$fx/$out"
}
# gh_attest REPO BUNDLE DIGEST... -- the attestations API of REPO lists
# fixture BUNDLE, inline, for each DIGEST.
gh_attest() {
  local repo="$1" b="$2" d f; shift 2
  for d in "$@"; do
    f="att-$(printf '%s' "$repo $d $b" | cksum | cut -d' ' -f1).json"
    jq -c '{attestations: [{repository_id: 1, bundle: ., bundle_url: null}]}' "$fx/$b" > "$fx/$f"
    serve "https://api.github.com/repos/$repo/attestations/sha256:$d?per_page=100" "$f"
  done
}
# k8s_signed VERSION ARCH CONTENT IDENTITY ISSUER [plain] -- serve a kubectl
# binary holding CONTENT, signed as IDENTITY by ISSUER: its .sig and its
# .cert, base64-wrapped PEM as dl.k8s.io serves it (or plain PEM).
k8s_signed() {
  local base="https://dl.k8s.io/release/v$1/bin/linux/$2/kubectl" f="k8s-$1-$2" pem
  printf '%s' "$3" > "$fx/$f"
  sha256sum "$fx/$f" | cut -d' ' -f1 > "$fx/$f.sig"
  pem=$(printf '%s\n%s\n%s\n' '-----BEGIN CERTIFICATE-----' \
    "$(jq -nc --arg i "$4" --arg o "$5" '{identity: $i, issuer: $o}' | base64 | tr -d '\n')" '-----END CERTIFICATE-----')
  if [ "${6:-}" = plain ]; then printf '%s\n' "$pem" > "$fx/$f.cert"
  else printf '%s\n' "$pem" | base64 | tr -d '\n' > "$fx/$f.cert"; fi
  serve "$base" "$f"; serve "$base.sig" "$f.sig"; serve "$base.cert" "$f.cert"
}
TRIVY_ID="$G/aquasecurity/trivy/.github/workflows/reusable-release.yaml@refs/tags/v"   # + the version
SYFT_ID="$G/anchore/syft/.github/workflows/release.yaml@refs/heads/main"
HL_ID="$G/hadolint/hadolint/.github/workflows/release.yml@refs/heads/master"
K8S_ID=krel-staging@k8s-releng-prod.iam.gserviceaccount.com
GHA=https://token.actions.githubusercontent.com

OLD='2026-09-01T12:00:00Z'      # 27 days before NOW: past the cooldown
FRESH='2026-09-26T09:30:00.123Z' # 2 days before NOW: inside it
NOW=1790553600                  # 2026-09-28T00:00:00Z

# trivy 0.75.0: an ordinary auto bump from a goreleaser-style checksums file.
cat > "$fx/trivy.txt" <<EOF
$(fake trivy-32)  trivy_0.75.0_Linux-32bit.tar.gz
$(fake trivy-amd64)  trivy_0.75.0_Linux-64bit.tar.gz
$(fake trivy-arm)  trivy_0.75.0_Linux-ARM.tar.gz
$(fake trivy-arm64)  trivy_0.75.0_Linux-ARM64.tar.gz
EOF
serve "$G/aquasecurity/trivy/releases/download/v0.75.0/trivy_0.75.0_checksums.txt" trivy.txt
sign_sigstore "$G/aquasecurity/trivy/releases/download/v0.75.0/trivy_0.75.0_checksums.txt" trivy.txt "${TRIVY_ID}0.75.0"
gh_release aquasecurity/trivy v0.75.0 "$OLD"

# kubectl 1.38.0: one bare-hash file per artifact, pinned in two images.
printf '%s' "$(fake kubectl-amd64)" > "$fx/kubectl-amd64"   # no trailing newline, as dl.k8s.io serves it
printf '%s\n' "$(fake kubectl-arm64)" > "$fx/kubectl-arm64"
serve "https://dl.k8s.io/release/v1.38.0/bin/linux/amd64/kubectl.sha256" kubectl-amd64
serve "https://dl.k8s.io/release/v1.38.0/bin/linux/arm64/kubectl.sha256" kubectl-arm64
# Each binary signed by Kubernetes' release identity, and hashing to its .sha256.
k8s_signed 1.38.0 amd64 kubectl-amd64 "$K8S_ID" https://accounts.google.com
k8s_signed 1.38.0 arm64 kubectl-arm64 "$K8S_ID" https://accounts.google.com
gh_release kubernetes/kubernetes v1.38.0 "$OLD"

# syft 2.0.0: checksums published, but a major version -> review.
cat > "$fx/syft.txt" <<EOF
$(fake syft-amd64)  syft_2.0.0_linux_amd64.tar.gz
$(fake syft-arm64)  syft_2.0.0_linux_arm64.tar.gz
EOF
serve "$G/anchore/syft/releases/download/v2.0.0/syft_2.0.0_checksums.txt" syft.txt
sign_sigstore "$G/anchore/syft/releases/download/v2.0.0/syft_2.0.0_checksums.txt" syft.txt "$SYFT_ID"
gh_release anchore/syft v2.0.0 "$OLD"

# grype 0.120.0: the checksums file 404s -> this unit fails, others carry on.
serve "$G/anchore/grype/releases/download/v0.120.0/grype_0.120.0_checksums.txt" @404
gh_release anchore/grype v0.120.0 "$OLD"

# migrate 4.20.2: succeeds alongside grype's failure, in a different file.
cat > "$fx/migrate.txt" <<EOF
$(fake migrate-amd64)  migrate.linux-amd64.tar.gz
$(fake migrate-arm64)  migrate.linux-arm64.tar.gz
EOF
serve "$G/golang-migrate/migrate/releases/download/v4.20.2/sha256sum.txt" migrate.txt
gh_release golang-migrate/migrate v4.20.2 "$OLD"

# gitleaks 8.31.0: paired across ci-security and tool-pins.env (security.yml's copy).
cat > "$fx/gitleaks.txt" <<EOF
$(fake gitleaks-darwin)  gitleaks_8.31.0_darwin_arm64.tar.gz
$(fake gitleaks-arm64)  gitleaks_8.31.0_linux_arm64.tar.gz
$(fake gitleaks-x64)  gitleaks_8.31.0_linux_x64.tar.gz
EOF
serve "$G/gitleaks/gitleaks/releases/download/v8.31.0/gitleaks_8.31.0_checksums.txt" gitleaks.txt
gh_release gitleaks/gitleaks v8.31.0 "$OLD"

# cosign 3.2.0: released two days ago -> deferred, nothing edited.
gh_release sigstore/cosign v3.2.0 "$FRESH"

# hadolint 2.15.2: `*` binary-mode markers and CRLF line ends, into lint.sh.
{
  printf '%s *hadolint-linux-arm64\r\n' "$(fake hl-linux-arm64)"
  printf '%s *hadolint-linux-x86_64\r\n' "$(fake hl-linux-x86_64)"
  printf '%s *hadolint-macos-arm64\r\n' "$(fake hl-macos-arm64)"
  printf '%s *hadolint-macos-x86_64\r\n' "$(fake hl-macos-x86_64)"
} > "$fx/hadolint.txt"
serve "$G/hadolint/hadolint/releases/download/v2.15.2/checksums.sha256" hadolint.txt
# GitHub artifact attestations, from hadolint's release workflow on master.
fake_attestation hadolint-2152.att slsaprovenance1 "$HL_ID" hadolint/hadolint refs/heads/master "$GHA" \
  "$(fake hl-linux-arm64)" "$(fake hl-linux-x86_64)" "$(fake hl-macos-arm64)" "$(fake hl-macos-x86_64)"
gh_attest hadolint/hadolint hadolint-2152.att \
  "$(fake hl-linux-arm64)" "$(fake hl-linux-x86_64)" "$(fake hl-macos-arm64)" "$(fake hl-macos-x86_64)"
gh_release hadolint/hadolint v2.15.2 "$OLD"

# npm 12.2.0: registry integrity, both node images. 13.0.0 is a major (review class), for the
# pin-bump-prs.sh cases of a shared pin.
cat > "$fx/npm.json" <<'EOF'
{"dist-tags":{"latest":"12.2.0"},
 "versions":{"12.1.0":{"dist":{"integrity":"sha512-old"}},"12.2.0":{"dist":{"integrity":"sha512-Zm9vYmFy"}},
             "13.0.0":{"dist":{"integrity":"sha512-bWFqb3I="}}},
 "time":{"12.1.0":"2026-08-01T00:00:00.000Z","12.2.0":"2026-09-10T08:00:00.000Z","13.0.0":"2026-09-10T09:00:00.000Z"}}
EOF
serve "https://registry.npmjs.org/npm" npm.json

# undici 6.29.1: a within-major registry bump of the copy swapped into npm's
# tree; 8.12.1, a newer major, is what the latest tag says.
cat > "$fx/undici.json" <<'EOF'
{"dist-tags":{"latest":"8.12.1","six":"6.29.1"},
 "versions":{"6.29.0":{"dist":{"integrity":"sha512-old"}},"6.29.1":{"dist":{"integrity":"sha512-dW5kaWNp"}},
             "8.12.1":{"dist":{"integrity":"sha512-bmV3"}}},
 "time":{"6.29.0":"2026-09-01T00:00:00.000Z","6.29.1":"2026-09-10T08:00:00.000Z","8.12.1":"2026-09-12T00:00:00.000Z"}}
EOF
serve "https://registry.npmjs.org/undici" undici.json

# osv-scanner 2.6.1: the file exists but lacks the one asset we need.
printf '%s  osv-scanner_darwin_arm64\n' "$(fake osv-darwin)" > "$fx/osv.txt"
serve "$G/google/osv-scanner/releases/download/v2.6.1/osv-scanner_SHA256SUMS" osv.txt
gh_release google/osv-scanner v2.6.1 "$OLD"

# json 2.20.0: rubygems sha, with a -java build of the same number beside it.
cat > "$fx/json.json" <<EOF
[{"number":"2.20.0","platform":"java","prerelease":false,"created_at":"2026-09-05T00:00:00.000Z","sha":"$(fake json-java)"},
 {"number":"2.20.0","platform":"ruby","prerelease":false,"created_at":"2026-09-05T00:00:00.000Z","sha":"$(fake json-ruby)"}]
EOF
serve "https://rubygems.org/api/v1/versions/json.json" json.json

# --- a scratch tree with pins at a fixed baseline -------------------------------
# The images that carry a runtime's shared pins are read from images.json, the
# way bump-pins.sh and check-pins.sh read them, so an image the lifecycle
# workflow adds or retires changes nothing here. carriers KEY -> their
# Dockerfiles, one per line.
carriers() {
  local img
  for img in $(jq -r '.[].image' "$repo/.github/images.json"); do
    grep -q "^ARG $1=" "$repo/$img/Dockerfile.ci" && printf '%s\n' "$img/Dockerfile.ci"
  done
  return 0
}
NODE_FILES=$(carriers NPM_VERSION); PHP_FILES=$(carriers COMPOSER_VERSION); JSON_FILES=$(carriers JSON_VERSION)
UNDICI_FILES=$(carriers NPM_UNDICI_VERSION)
if [ -z "$NODE_FILES" ] || [ -z "$PHP_FILES" ]; then
  echo "no image pins npm or Composer; these tests need one of each" >&2; exit 1
fi
# shellcheck disable=SC2206  # one path per word
files=(
  ci-tools/Dockerfile.ci ci-cloud/Dockerfile.ci ci-security/Dockerfile.ci ci-db/Dockerfile.ci
  $NODE_FILES $PHP_FILES $JSON_FILES .github/tool-pins.env
  scripts/lint.sh .github/images.json ci-cloud/az-overrides.txt .github/zizmor-requirements.txt
  scripts/keys/aws-cli.asc scripts/keys/hashicorp.asc scripts/keys/docker.asc scripts/keys/composer.asc
)
force() { # FILE KEY VALUE -- set a baseline, whichever spelling the pin uses
  # Not `sed -i`, whose syntax differs between GNU and BSD sed; cat keeps the mode.
  sed -E "s/^(ARG )?($2)=[^[:space:]]*/\\1\\2=$3/; s/^([[:space:]]+$2:[[:space:]]+)[^[:space:]]*/\\1$3/" "$1" > "$1.tmp"
  cat "$1.tmp" > "$1"; rm -f "$1.tmp"
}
new_tree() {
  local t="$work/$1" f
  rm -rf "$t"; mkdir -p "$t"
  for f in "${files[@]}"; do mkdir -p "$t/$(dirname "$f")"; cp -p "$repo/$f" "$t/$f"; done
  force "$t/ci-security/Dockerfile.ci" TRIVY_VERSION 0.74.0
  force "$t/ci-security/Dockerfile.ci" SYFT_VERSION 1.52.0
  force "$t/ci-security/Dockerfile.ci" GRYPE_VERSION 0.119.0
  force "$t/ci-security/Dockerfile.ci" COSIGN_VERSION 3.1.3
  force "$t/ci-security/Dockerfile.ci" GITLEAKS_VERSION 8.30.1
  force "$t/.github/tool-pins.env" GITLEAKS_VERSION 8.30.1
  force "$t/ci-tools/Dockerfile.ci" KUBECTL_VERSION 1.37.0
  force "$t/ci-cloud/Dockerfile.ci" KUBECTL_VERSION 1.37.0
  force "$t/ci-tools/Dockerfile.ci" DOCKER_CLI_VERSION '5:29.8.1-1~debian.13~trixie'
  force "$t/ci-cloud/Dockerfile.ci" GCLOUD_VERSION 588.0.0
  force "$t/ci-db/Dockerfile.ci" MIGRATE_VERSION 4.20.1
  force "$t/scripts/lint.sh" HADOLINT_VERSION 2.15.1
  for f in $NODE_FILES; do force "$t/$f" NPM_VERSION 12.1.0; done
  for f in $PHP_FILES; do force "$t/$f" COMPOSER_VERSION 2.10.3; done
  force "$t/.github/tool-pins.env" OSV_SCANNER_VERSION 2.6.0
  for f in $JSON_FILES; do force "$t/$f" JSON_VERSION 2.19.9; done
  for f in $UNDICI_FILES; do force "$t/$f" NPM_UNDICI_VERSION 6.29.0; done
  force "$t/ci-tools/Dockerfile.ci" AWSCLI_VERSION 2.38.1
  # A requirements pin: `name==version`, the hash lines after it untouched.
  sed -E 's/^urllib3==[^ ]+/urllib3==2.8.0/; s/^cryptography==[^ ]+/cryptography==50.0.2/' \
    "$t/ci-cloud/az-overrides.txt" > "$t/x" && cat "$t/x" > "$t/ci-cloud/az-overrides.txt" && rm "$t/x"
  printf '%s' "$t"
}
pin() { # FILE KEY
  grep -m1 -E "^(ARG )?$2=|^[[:space:]]+$2:[[:space:]]" "$1" | sed -E "s/^ARG //;s/^$2=//;s/^[[:space:]]+$2:[[:space:]]*//"
}
expect_pin() { # TREE FILE KEY VALUE
  local got; got=$(pin "$1/$2" "$3")
  if [ "$got" = "$4" ]; then ok "$2 $3 = $4"; else bad "$2 $3: expected $4, got $got"; fi
}
field() { # RESULTS UNIT FIELD
  jq -r --arg u "$2" --arg f "$3" '.[] | select(.unit == $u) | .[$f] // "null"' "$1"
}
expect_field() { # RESULTS UNIT FIELD VALUE
  local got; got=$(field "$1" "$2" "$3")
  if [ "$got" = "$4" ]; then ok "$2 $3 = $4"; else bad "$2 $3: expected $4, got $got"; fi
}
# The two parity checks scripts/lint.sh gates on, run over the scratch tree.
parity() { # TREE A B KEY...
  local t="$1" a="$2" b="$3"; shift 3
  local key x y
  for key in "$@"; do
    x=$(grep -m1 "^ARG $key=" "$t/$a" || true); y=$(grep -m1 "^ARG $key=" "$t/$b" || true)
    [ -n "$x" ] && [ "$x" = "$y" ] || return 1
  done
}
changed_files() { # TREE SNAPSHOT
  (cd "$1" && find . -type f | sort | while read -r f; do cmp -s "$f" "$2/$f" || printf '%s\n' "${f#./}"; done)
}

drift() { # rows as "tool latest [pinned]" -> a check-pins JSON report on stdout
  local rows="" tool latest pinned
  while read -r tool latest pinned; do
    rows="$rows$(jq -nc --arg t "$tool" --arg l "$latest" --arg p "${pinned:-x}" '{tool:$t, pinned:$p, latest:$l, file:"x", key:"x", state:"behind"}')"
  done
  printf '%s' "$rows" | jq -s '{drift: length, failed: 0, tools: .}'
}

export BUMP_PINS_FIXTURES="$fx" BUMP_PINS_NOW="$NOW"
unset GITHUB_TOKEN

# --- case 1: one run over a mixed drift report -----------------------------------
echo "case 1: a mixed drift report"
t=$(new_tree one)
snap="$work/one.snap"; cp -a "$t" "$snap"
drift > "$work/drift1.json" <<'EOF'
trivy 0.75.0
kubectl 1.38.0
syft 2.0.0
grype 0.120.0
migrate 4.20.2
gitleaks 8.31.0
gitleaks-workflow 8.31.0
cosign 3.2.0
hadolint 2.15.2
npm 12.2.0
osv-scanner 2.6.1
json 2.20.0
EOF
rc=0
"$bump" --root "$t" --drift "$work/drift1.json" --format json --quiet > "$work/r1.json" 2> "$work/r1.err" || rc=$?
check "exit 1, because grype and osv-scanner failed" [ "$rc" -eq 1 ]
check "one result per unit, gitleaks rows merged" [ "$(jq length "$work/r1.json")" -eq 11 ]

echo " normal bump (trivy)"
expect_field "$work/r1.json" trivy status bumped
expect_field "$work/r1.json" trivy class auto
expect_pin "$t" ci-security/Dockerfile.ci TRIVY_VERSION 0.75.0
expect_pin "$t" ci-security/Dockerfile.ci TRIVY_SHA256_AMD64 "$(fake trivy-amd64)"
expect_pin "$t" ci-security/Dockerfile.ci TRIVY_SHA256_ARM64 "$(fake trivy-arm64)"
check "  its checksums file's Sigstore bundle is listed as an integrity source" \
  bash -c "jq -e '.[] | select(.unit == \"trivy\") | .integrity_urls | index(\"$G/aquasecurity/trivy/releases/download/v0.75.0/trivy_0.75.0_checksums.txt.sigstore.json\")' '$work/r1.json' >/dev/null"
check "  cosign was asked for trivy's own release identity at that tag, and GitHub's issuer" \
  grep -qF -- "--certificate-identity ${TRIVY_ID}0.75.0 --certificate-oidc-issuer https://token.actions.githubusercontent.com" "$FAKE_COSIGN_LOG"
check "  and the reason says the signature verified" \
  bash -c "jq -r '.[] | select(.unit == \"trivy\") | .reason' '$work/r1.json' | grep -q 'Sigstore signature verified'"

echo " paired bump (kubectl in ci-tools and ci-cloud)"
expect_field "$work/r1.json" kubectl class auto
for f in ci-tools/Dockerfile.ci ci-cloud/Dockerfile.ci; do
  expect_pin "$t" "$f" KUBECTL_VERSION 1.38.0
  expect_pin "$t" "$f" KUBECTL_SHA256_AMD64 "$(fake kubectl-amd64)"
  expect_pin "$t" "$f" KUBECTL_SHA256_ARM64 "$(fake kubectl-arm64)"
done
check "lint.sh kubectl parity holds" parity "$t" ci-tools/Dockerfile.ci ci-cloud/Dockerfile.ci KUBECTL_VERSION KUBECTL_SHA256_AMD64 KUBECTL_SHA256_ARM64
check "  each kubectl binary verified once, though two images pin it" \
  [ "$(grep -c '^verify-blob --signature .* --certificate-identity krel-staging@k8s-releng-prod.iam.gserviceaccount.com ' "$FAKE_COSIGN_LOG")" -eq 2 ]
check "  and the reason says so" \
  bash -c "jq -r '.[] | select(.unit == \"kubectl\") | .reason' '$work/r1.json' | grep -q 'Sigstore signature verified under the vendor.s pinned identity, and its sha256 matched'"

echo " paired bump (gitleaks in ci-security and tool-pins.env)"
expect_pin "$t" ci-security/Dockerfile.ci GITLEAKS_VERSION 8.31.0
expect_pin "$t" ci-security/Dockerfile.ci GITLEAKS_SHA256_AMD64 "$(fake gitleaks-x64)"
expect_pin "$t" ci-security/Dockerfile.ci GITLEAKS_SHA256_ARM64 "$(fake gitleaks-arm64)"
expect_pin "$t" .github/tool-pins.env GITLEAKS_VERSION 8.31.0
expect_pin "$t" .github/tool-pins.env GITLEAKS_SHA256 "$(fake gitleaks-x64)"
check "  tool-pins.env's gitleaks lines are still strict KEY=value" \
  [ "$(grep -cxE 'GITLEAKS_VERSION=[0-9.]+|GITLEAKS_SHA256=[0-9a-f]{64}' "$t/.github/tool-pins.env")" -eq 2 ]

echo " major version -> review (syft); a minor from the registry -> auto (json)"
expect_field "$work/r1.json" syft status bumped
expect_field "$work/r1.json" syft class review
expect_pin "$t" ci-security/Dockerfile.ci SYFT_SHA256_AMD64 "$(fake syft-amd64)"
if [ -n "$JSON_FILES" ]; then
  expect_field "$work/r1.json" json class auto
  for f in $JSON_FILES; do expect_pin "$t" "$f" JSON_VERSION 2.20.0; done
else
  # No image replaces the json gem any more (it was ci-ruby40's workaround):
  # the unit has no pin to move, and says so rather than inventing one.
  expect_field "$work/r1.json" json status error
fi

echo " registry integrity (npm, both images) and lint.sh digests (hadolint, CRLF + '*')"
expect_field "$work/r1.json" npm class auto
for f in $NODE_FILES; do expect_pin "$t" "$f" NPM_VERSION 12.2.0; done
expect_pin "$t" scripts/lint.sh HADOLINT_VERSION 2.15.2
expect_pin "$t" scripts/lint.sh HADOLINT_SHA256_LINUX_X86_64 "$(fake hl-linux-x86_64)"
expect_pin "$t" scripts/lint.sh HADOLINT_SHA256_MACOS_ARM64 "$(fake hl-macos-arm64)"
check "lint.sh is still executable" [ -x "$t/scripts/lint.sh" ]
check "lint.sh still parses" bash -n "$t/scripts/lint.sh"
check "  each of hadolint's four digests checked against its GitHub attestation, as release.yml on master from hadolint/hadolint" \
  [ "$(grep -c -- "^verify-blob-attestation --bundle .* --type slsaprovenance1 --certificate-identity $HL_ID --certificate-oidc-issuer $GHA --certificate-github-workflow-repository hadolint/hadolint --digest [0-9a-f]* --digestAlg sha256$" "$FAKE_COSIGN_LOG")" -eq 4 ]

echo " cooldown (cosign released 2 days ago) -> deferred, untouched"
expect_field "$work/r1.json" cosign status deferred
expect_pin "$t" ci-security/Dockerfile.ci COSIGN_VERSION 3.1.3

echo " resolver failure for one unit while others succeed"
expect_field "$work/r1.json" grype status error
expect_pin "$t" ci-security/Dockerfile.ci GRYPE_VERSION 0.119.0
check "grype checksum lines untouched" \
  [ "$(grep '^ARG GRYPE_' "$t/ci-security/Dockerfile.ci")" = "$(grep '^ARG GRYPE_' "$snap/ci-security/Dockerfile.ci")" ]
expect_field "$work/r1.json" migrate status bumped
expect_pin "$t" ci-db/Dockerfile.ci MIGRATE_SHA256_ARM64 "$(fake migrate-arm64)"
expect_field "$work/r1.json" osv-scanner status error
check "a checksum file missing the asset leaves osv-scanner's pins untouched" \
  [ "$(grep '^OSV_SCANNER_' "$t/.github/tool-pins.env")" = "$(grep '^OSV_SCANNER_' "$snap/.github/tool-pins.env")" ]

echo " nothing outside the expected files changed"
# shellcheck disable=SC2086  # one path per word
expected=$(printf '%s\n' .github/tool-pins.env ci-cloud/Dockerfile.ci ci-db/Dockerfile.ci \
  $NODE_FILES $JSON_FILES ci-security/Dockerfile.ci ci-tools/Dockerfile.ci scripts/lint.sh | sort)
check "changed files are exactly the bumped units' files" [ "$(changed_files "$t" "$snap")" = "$expected" ]
check "every changed line is a pin line" \
  bash -c "cd '$work' && diff -r one.snap one | grep -E '^[<>]' | grep -vE '^[<>] (ARG )?[A-Z0-9_]+=|^[<>] +[A-Z0-9_]+: ' | { ! grep -q .; }"

# --- case 2: re-running on the bumped tree is a no-op ------------------------------
echo "case 2: re-run on an already-bumped tree"
cp -a "$t" "$work/one.after"
drift > "$work/drift2.json" <<'EOF'
trivy 0.75.0
kubectl 1.38.0
syft 2.0.0
migrate 4.20.2
gitleaks 8.31.0
hadolint 2.15.2
npm 12.2.0
json 2.20.0
EOF
# Without an image that pins json, its unit has nothing to be current at.
if [ -z "$JSON_FILES" ]; then
  jq '.tools |= map(select(.tool != "json"))' "$work/drift2.json" > "$work/d2" && mv "$work/d2" "$work/drift2.json"
fi
rc=0
"$bump" --root "$t" --drift "$work/drift2.json" --format json --quiet > "$work/r2.json" 2>/dev/null || rc=$?
check "exit 0" [ "$rc" -eq 0 ]
check "every unit reports current" [ "$(jq '[.[] | select(.status != "current")] | length' "$work/r2.json")" -eq 0 ]
check "the tree is byte-identical" [ -z "$(changed_files "$t" "$work/one.after")" ]

# --- case 3: standalone, one unit, and the guard rails ----------------------------
echo "case 3: standalone --unit, and refusals"
t=$(new_tree three)
rc=0; "$bump" --root "$t" --unit kubectl --to 1.38.0 --format json --quiet > "$work/r3.json" 2>/dev/null || rc=$?
check "--unit kubectl --to 1.38.0 exits 0" [ "$rc" -eq 0 ]
check "and moves both copies" parity "$t" ci-tools/Dockerfile.ci ci-cloud/Dockerfile.ci KUBECTL_VERSION KUBECTL_SHA256_AMD64 KUBECTL_SHA256_ARM64
expect_pin "$t" ci-cloud/Dockerfile.ci KUBECTL_VERSION 1.38.0

cp -a "$t" "$work/three.snap"
rc=0; "$bump" --root "$t" --unit trivy --to 9.9.9 --quiet --format json > "$work/r3b.json" 2>"$work/r3b.err" || rc=$?
check "a URL with no fixture fails the unit instead of reaching the network" [ "$rc" -eq 1 ]
check "  and says why" grep -q 'no fixture for' "$work/r3b.err"
check "  and edits nothing" [ -z "$(changed_files "$t" "$work/three.snap")" ]

rc=0; "$bump" --root "$t" --unit kubectl --to 1.36.0 --quiet --format json >/dev/null 2>&1 || rc=$?
check "a target older than the pin is refused" [ "$rc" -eq 1 ]
rc=0; "$bump" --root "$t" --unit nosuchtool --to 1.0.0 >/dev/null 2>&1 || rc=$?
check "an unknown unit is a usage error" [ "$rc" -eq 2 ]
rc=0; "$bump" --root "$t" --drift "$work/drift1.json" --unit trivy >/dev/null 2>&1 || rc=$?
check "--drift with --unit is a usage error" [ "$rc" -eq 2 ]

echo "case 4: --plan lists units without editing"
t=$(new_tree four); cp -a "$t" "$work/four.snap"
rc=0; "$bump" --root "$t" --plan --drift "$work/drift1.json" > "$work/plan.jsonl" 2>/dev/null || rc=$?
check "exit 0" [ "$rc" -eq 0 ]
check "11 units, gitleaks once" [ "$(jq -s length "$work/plan.jsonl")" -eq 11 ]
check "no file touched" [ -z "$(changed_files "$t" "$work/four.snap")" ]
printf '{"drift":1,"failed":0,"tools":[{"tool":"brand-new-tool","pinned":"1","latest":"2","file":"x","key":"x","state":"behind"}]}' > "$work/drift4.json"
rc=0; "$bump" --root "$t" --plan --drift "$work/drift4.json" > "$work/plan4.jsonl" 2>/dev/null || rc=$?
plan4_status=$(jq -r .status "$work/plan4.jsonl" 2>/dev/null || true)
check "a tool check-pins knows but bump-pins does not is an error, not a skip" \
  [ "$rc:$plan4_status" = "1:error" ]

echo "case 5: checksum files in an unexpected shape fail the unit, not pick a line"
t=$(new_tree five); cp -a "$t" "$work/five.snap"
# trivy 0.75.1: the amd64 asset listed twice, with different digests.
cat > "$fx/trivy-dup.txt" <<EOF
$(fake trivy-dup-a)  trivy_0.75.1_Linux-64bit.tar.gz
$(fake trivy-arm64)  trivy_0.75.1_Linux-ARM64.tar.gz
$(fake trivy-dup-b)  trivy_0.75.1_Linux-64bit.tar.gz
EOF
serve "$G/aquasecurity/trivy/releases/download/v0.75.1/trivy_0.75.1_checksums.txt" trivy-dup.txt
sign_sigstore "$G/aquasecurity/trivy/releases/download/v0.75.1/trivy_0.75.1_checksums.txt" trivy-dup.txt "${TRIVY_ID}0.75.1"
gh_release aquasecurity/trivy v0.75.1 "$OLD"
rc=0; "$bump" --root "$t" --unit trivy --to 0.75.1 --quiet --format json > "$work/r5a.json" 2> "$work/r5a.err" || rc=$?
check "an asset listed twice is an error (exit 1), not the first match" [ "$rc:$(field "$work/r5a.json" trivy status)" = "1:error" ]
check "  and says it found 2" grep -q 'found 2' "$work/r5a.err"
# trivy 0.75.2: the amd64 line has a third field, and a well-formed duplicate
# below it that a lenient parser would take.
cat > "$fx/trivy-3f.txt" <<EOF
$(fake trivy-3f-a)  trivy_0.75.2_Linux-64bit.tar.gz  extra
$(fake trivy-arm64)  trivy_0.75.2_Linux-ARM64.tar.gz
$(fake trivy-3f-b)  trivy_0.75.2_Linux-64bit.tar.gz
EOF
serve "$G/aquasecurity/trivy/releases/download/v0.75.2/trivy_0.75.2_checksums.txt" trivy-3f.txt
sign_sigstore "$G/aquasecurity/trivy/releases/download/v0.75.2/trivy_0.75.2_checksums.txt" trivy-3f.txt "${TRIVY_ID}0.75.2"
gh_release aquasecurity/trivy v0.75.2 "$OLD"
rc=0; "$bump" --root "$t" --unit trivy --to 0.75.2 --quiet --format json > "$work/r5b.json" 2> "$work/r5b.err" || rc=$?
check "a line with three fields is an error (exit 1)" [ "$rc:$(field "$work/r5b.json" trivy status)" = "1:error" ]
check "  and names the line" grep -q 'line 1 of .* is not in the expected checksum format' "$work/r5b.err"
# kubectl 1.38.1: the bare-hash file carries a name after the hash.
printf '%s  kubectl\n' "$(fake kubectl-amd64-2)" > "$fx/kubectl-2f"
printf '%s\n' "$(fake kubectl-arm64-2)" > "$fx/kubectl-arm64-2"
serve "https://dl.k8s.io/release/v1.38.1/bin/linux/amd64/kubectl.sha256" kubectl-2f
serve "https://dl.k8s.io/release/v1.38.1/bin/linux/arm64/kubectl.sha256" kubectl-arm64-2
gh_release kubernetes/kubernetes v1.38.1 "$OLD"
rc=0; "$bump" --root "$t" --unit kubectl --to 1.38.1 --quiet --format json > "$work/r5c.json" 2>/dev/null || rc=$?
check "a bare-hash file with a second field is an error (exit 1)" [ "$rc:$(field "$work/r5c.json" kubectl status)" = "1:error" ]
check "none of the three edited anything" [ -z "$(changed_files "$t" "$work/five.snap")" ]

echo "case 5b: which images carry a shared pin is read from images.json"
t=$(new_tree fiveb)
# An image added by the lifecycle: a third Node image, pinning npm like the others.
first_node=$(printf '%s\n' "$NODE_FILES" | head -1)
mkdir -p "$t/ci-node99"; cp "$t/$first_node" "$t/ci-node99/Dockerfile.ci"
jq '. + [{image: "ci-node99", version: "trixie-v1", mirror: "mirror-node:99-trixie-slim", upstream: "node:99-trixie-slim"}]' \
  "$t/.github/images.json" > "$t/i.json" && mv "$t/i.json" "$t/.github/images.json"
# And one retired: every image that pinned json leaves images.json.
# shellcheck disable=SC2086  # one path per word
jq --arg drop "$(printf '%s\n' $JSON_FILES | sed 's|/.*||')" 'map(select(.image as $i | $drop | split("\n") | index($i) | not))' \
  "$t/.github/images.json" > "$t/i.json" && mv "$t/i.json" "$t/.github/images.json"
rc=0; "$bump" --root "$t" --unit npm --to 12.2.0 --quiet --format json > "$work/r5d.json" 2>/dev/null || rc=$?
check "an added image's copy of the pin moves with the others" [ "$rc:$(pin "$t/ci-node99/Dockerfile.ci" NPM_VERSION)" = "0:12.2.0" ]
for f in $NODE_FILES; do expect_pin "$t" "$f" NPM_VERSION 12.2.0; done
rc=0; "$bump" --root "$t" --unit json --to 2.20.0 --quiet --format json > "$work/r5e.json" 2>/dev/null || rc=$?
check "a pin no image in images.json carries is an error, not a guess" [ "$rc:$(field "$work/r5e.json" json status)" = "1:error" ]
check "  and says so" bash -c "jq -r '.[0].error' '$work/r5e.json' | grep -q 'no image in .github/images.json pins'"
if [ -n "$JSON_FILES" ]; then
  for f in $JSON_FILES; do expect_pin "$t" "$f" JSON_VERSION 2.19.9; done
fi

echo "case 5c: check-pins -- a key no image carries is an error, unless the row is optional"
# Offline: both paths end before any vendor is asked. check-pins reads the
# tree it sits in, so it runs from a copy of itself inside the scratch tree.
t=$(new_tree fivec)
cp -p "$here/check-pins.sh" "$t/scripts/check-pins.sh"
sed 's/| NPM_VERSION  /| NPM_VERISON  /' "$here/check-pins.sh" > "$t/scripts/check-pins-typo.sh"; chmod +x "$t/scripts/check-pins-typo.sh"
check "  (the typo was planted)" grep -q 'NPM_VERISON' "$t/scripts/check-pins-typo.sh"
rc=0; "$t/scripts/check-pins-typo.sh" --only npm --format json > "$work/c5c.json" 2> "$work/c5c.err" || rc=$?
check "a typo'd key: exit 1, not a silent skip" [ "$rc" -eq 1 ]
check "  reported unresolved, so pin-bump turns it into an error row" \
  [ "$(jq -r '.tools[0].state + " " + .tools[0].key' "$work/c5c.json")" = "unresolved NPM_VERISON" ]
check "  and the log says why" grep -q 'no image in .github/images.json pins NPM_VERISON' "$work/c5c.err"
# The optional json row, once no image carries the replacement any more.
for f in $JSON_FILES; do sed '/^ARG JSON_VERSION=/d' "$t/$f" > "$t/x" && mv "$t/x" "$t/$f"; done
rc=0; "$t/scripts/check-pins.sh" --only json --format json > "$work/c5d.json" 2> "$work/c5d.err" || rc=$?
check "an optional key no image carries: exit 0, skipped" [ "$rc:$(jq '.tools | length' "$work/c5d.json")" = "0:0" ]
check "  and the log says so" grep -q 'json: no image in .github/images.json pins JSON_VERSION any more, and it is optional; skipped' "$work/c5d.err"
rc=0; "$t/scripts/check-pins.sh" --only nosuch > /dev/null 2>&1 || rc=$?
check "an unknown --only is still a usage error" [ "$rc" -eq 2 ]

echo "case 5c2: check-pins -- the Docker CLI drifts by upstream version and Debian revision"
# Offline: a fake curl on PATH answers Docker's amd64 Packages index from a
# fixture, and every other URL with curl -f's exit 22.
mkdir -p "$work/curl-bin"
cat > "$work/curl-bin/curl" <<'EOF2'
#!/usr/bin/env bash
for url in "$@"; do :; done
[ "$url" = https://download.docker.com/linux/debian/dists/trixie/stable/binary-amd64/Packages ] || exit 22
cat "$FAKE_CURL_PACKAGES"
EOF2
chmod +x "$work/curl-bin/curl"
cp_packages() { # OUT VERSION... -- docker-ce-cli at each, and a newer docker-ce
  local out="$1" v; shift
  : > "$out"
  for v in "$@"; do printf 'Package: docker-ce-cli\r\nArchitecture: amd64\r\nVersion: %s\r\n\r\n' "$v" >> "$out"; done
  printf 'Package: docker-ce\nArchitecture: amd64\nVersion: 5:29.99.0-1~debian.13~trixie\n\n' >> "$out"
}
# What check-pins does not parse is left out, never guessed at: a prerelease
# upstream (~rc1) and a revision empty once its distro suffix is cut.
cp_packages "$work/cp-rev.txt" 5:29.8.1-1~debian.13~trixie 5:29.9.1-1~debian.13~trixie 5:29.9.1-2~debian.13~trixie \
  5:29.99.0~rc1-1~debian.13~trixie 5:29.99.1-~debian.13~trixie
cp_packages "$work/cp-minor.txt" 5:29.9.1-2~debian.13~trixie 5:29.9.1-10~debian.13~trixie 5:29.10.0-1~debian.13~trixie
check_docker() { # PIN PACKAGES -- check-pins --only docker in the scratch tree; sets rc
  force "$t/ci-tools/Dockerfile.ci" DOCKER_CLI_VERSION "$1"
  rc=0; PATH="$work/curl-bin:$PATH" FAKE_CURL_PACKAGES="$2" "$t/scripts/check-pins.sh" --only docker --format json \
    > "$work/c5c2.json" 2> "$work/c5c2.err" || rc=$?
}
cp_state() { jq -r '.tools[0] | "\(.pinned) \(.latest) \(.state)"' "$work/c5c2.json"; }
check_docker '5:29.9.1-1~debian.13~trixie' "$work/cp-rev.txt"
check "a revision-only drift, 29.9.1-1 behind 29.9.1-2: exit 3, behind" [ "$rc:$(cp_state)" = "3:29.9.1-1 29.9.1-2 behind" ]
check_docker '5:29.9.1-2~debian.13~trixie' "$work/cp-rev.txt"
check "the newest revision pinned is current" [ "$rc:$(cp_state)" = "0:29.9.1-2 29.9.1-2 current" ]
check_docker '5:29.9.1-2~debian.13~trixie' "$work/cp-minor.txt"
check "  29.9.1-2 < 29.9.1-10 < 29.10.0-1, so the latest is 29.10.0-1" [ "$rc:$(cp_state)" = "3:29.9.1-2 29.10.0-1 behind" ]
check_docker '5:29.9.1-3~debian.13~trixie' "$work/cp-rev.txt"
check "a pinned revision newer than the index's is ahead, not behind" [ "$rc:$(cp_state)" = "0:29.9.1-3 29.9.1-2 ahead" ]
check_docker '5:29.9.1-~debian.13~trixie' "$work/cp-rev.txt"
check "a pin whose revision is empty once its distro suffix is cut: exit 1" [ "$rc" -eq 1 ]
check "  and the log says why" grep -qF "is '5:29.9.1-~debian.13~trixie', not <upstream>-<revision>" "$work/c5c2.err"
check_docker '29.9.1' "$work/cp-rev.txt"
check "a bare upstream version is no Debian version string: exit 1" [ "$rc" -eq 1 ]
check "the coreutils sort -V here orders unit versions as dpkg does" \
  [ "$(printf '%s\n' 29.10.0-1 29.9.0-10 29.9.0-2 29.9.1-1 29.9.0-1 | sort -V | paste -sd' ' -)" = "29.9.0-1 29.9.0-2 29.9.0-10 29.9.1-1 29.10.0-1" ]

echo "case 5d: npm's swapped-in undici moves in every Node image"
if [ -n "$UNDICI_FILES" ]; then
  t=$(new_tree fived)
  rc=0; "$bump" --root "$t" --unit npm-undici --to 6.29.1 --quiet --format json > "$work/r5f.json" 2>/dev/null || rc=$?
  check "exit 0" [ "$rc" -eq 0 ]
  expect_field "$work/r5f.json" npm-undici status bumped
  expect_field "$work/r5f.json" npm-undici class auto
  for f in $UNDICI_FILES; do expect_pin "$t" "$f" NPM_UNDICI_VERSION 6.29.1; done
  check "every Node image carries the pin, so the move is not vacuous" \
    [ "$(printf '%s\n' "$UNDICI_FILES" | wc -l)" -eq "$(printf '%s\n' "$NODE_FILES" | wc -l)" ]
  # check-pins resolves this pin within its major, but a hand-run --to that
  # crosses one is still only ever a review bump.
  rc=0; "$bump" --root "$t" --unit npm-undici --to 8.12.1 --quiet --format json > "$work/r5g.json" 2>/dev/null || rc=$?
  expect_field "$work/r5g.json" npm-undici class review
else
  # The replacement retired (npm bundles a fixed undici): nothing to move.
  ok "no image swaps undici into npm any more; skipped"
fi

echo "case 5e: the cooldown fails closed, and an asset uploaded late restarts it"
t=$(new_tree fivee); cp -a "$t" "$work/fivee.snap"
# trivy 0.76.0: its checksums are published, but the release record 404s.
printf '%s  trivy_0.76.0_Linux-64bit.tar.gz\n%s  trivy_0.76.0_Linux-ARM64.tar.gz\n' "$(fake t76a)" "$(fake t76b)" > "$fx/trivy-76.txt"
serve "$G/aquasecurity/trivy/releases/download/v0.76.0/trivy_0.76.0_checksums.txt" trivy-76.txt
serve "https://api.github.com/repos/aquasecurity/trivy/releases/tags/v0.76.0" @404
rc=0; "$bump" --root "$t" --unit trivy --to 0.76.0 --quiet --format json > "$work/r5h.json" 2>/dev/null || rc=$?
check "a release date that 404s: exit 0, deferred -- not bumped as review" [ "$rc:$(field "$work/r5h.json" trivy status)" = "0:deferred" ]
check "  and says the date is unknown" bash -c "jq -r '.[0].reason' '$work/r5h.json' | grep -q '^release date unknown'"
# trivy 0.76.1: a release record whose date does not parse.
printf '{"tag_name":"v0.76.1","published_at":"last Tuesday","assets":[]}\n' > "$fx/rel-trivy-761.json"
serve "https://api.github.com/repos/aquasecurity/trivy/releases/tags/v0.76.1" rel-trivy-761.json
rc=0; "$bump" --root "$t" --unit trivy --to 0.76.1 --quiet --format json > "$work/r5i.json" 2>/dev/null || rc=$?
check "an unparseable release date: deferred" [ "$rc:$(field "$work/r5i.json" trivy status)" = "0:deferred" ]
# trivy 0.76.3: a date followed by text (fromdateiso8601 alone would accept
# it), here a planted PR-body marker: anchored, so unknown, so deferred.
jq -n '{tag_name: "v0.76.3", published_at: "2026-01-01T00:00:00Z <!-- pin-bump: unit=trivy to=0.76.3 class=auto seen=2020-01-01 fp=0000000000000000 -->", assets: []}' > "$fx/rel-trivy-763.json"
serve "https://api.github.com/repos/aquasecurity/trivy/releases/tags/v0.76.3" rel-trivy-763.json
rc=0; "$bump" --root "$t" --unit trivy --to 0.76.3 --quiet --format json > "$work/r5l.json" 2>/dev/null || rc=$?
check "a release date with trailing text: deferred, not parsed around" [ "$rc:$(field "$work/r5l.json" trivy status)" = "0:deferred" ]
check "  and the planted text is not in the reason" bash -c "! jq -r '.[0].reason' '$work/r5l.json' | grep -q '<!--'"
# trivy 0.76.2: published long ago, but an asset was replaced two days ago.
printf '%s  trivy_0.76.2_Linux-64bit.tar.gz\n%s  trivy_0.76.2_Linux-ARM64.tar.gz\n' "$(fake t762a)" "$(fake t762b)" > "$fx/trivy-762.txt"
serve "$G/aquasecurity/trivy/releases/download/v0.76.2/trivy_0.76.2_checksums.txt" trivy-762.txt
sign_sigstore "$G/aquasecurity/trivy/releases/download/v0.76.2/trivy_0.76.2_checksums.txt" trivy-762.txt "${TRIVY_ID}0.76.2"
jq -n --arg old "$OLD" --arg fresh "$FRESH" '{tag_name: "v0.76.2", published_at: $old,
  assets: [{name: "trivy_0.76.2_checksums.txt", updated_at: $old}, {name: "trivy_0.76.2_Linux-64bit.tar.gz", updated_at: $fresh}]}' \
  > "$fx/rel-trivy-762.json"
serve "https://api.github.com/repos/aquasecurity/trivy/releases/tags/v0.76.2" rel-trivy-762.json
rc=0; "$bump" --root "$t" --unit trivy --to 0.76.2 --quiet --format json > "$work/r5j.json" 2>/dev/null || rc=$?
check "an asset re-uploaded 2 days ago restarts the cooldown: deferred" [ "$rc:$(field "$work/r5j.json" trivy status)" = "0:deferred" ]
check "  measured from the upload, not the publication" bash -c "jq -r '.[0].reason' '$work/r5j.json' | grep -q '^released 2026-09-26T09:30:00.123Z, 1d ago'"
check "none of the three edited anything" [ -z "$(changed_files "$t" "$work/fivee.snap")" ]
# The same release a week on: the asset's date is past the cooldown too.
rc=0; BUMP_PINS_NOW=$((NOW + 7 * 86400)) "$bump" --root "$t" --unit trivy --to 0.76.2 --quiet --format json > "$work/r5k.json" 2>/dev/null || rc=$?
check "  and a week later it is bumped" [ "$rc:$(field "$work/r5k.json" trivy status)" = "0:bumped" ]

echo "case 5f: requirements-file pins take every linux wheel's hash from PyPI"
t=$(new_tree fivef); cp -a "$t" "$work/fivef.snap"
pypi_file() { # FILENAME SHA256-LABEL UPLOADED [YANKED]
  jq -nc --arg f "$1" --arg h "$(fake "$2")" --arg u "$3" --argjson y "${4:-false}" \
    '{filename: $f, packagetype: (if ($f | endswith(".whl")) then "bdist_wheel" else "sdist" end),
      digests: {sha256: $h}, upload_time_iso_8601: $u, yanked: $y}'
}
{ pypi_file urllib3-2.8.1-py3-none-any.whl u281-whl "$OLD"; pypi_file urllib3-2.8.1.tar.gz u281-sdist "$OLD"; } \
  | jq -s '{info: {version: "2.8.1"}, urls: .}' > "$fx/pypi-urllib3.json"
serve "https://pypi.org/pypi/urllib3/2.8.1/json" pypi-urllib3.json
rc=0; "$bump" --root "$t" --unit az-urllib3 --to 2.8.1 --quiet --format json > "$work/r5l.json" 2>/dev/null || rc=$?
check "a pure-Python wheel: exit 0, auto" [ "$rc:$(field "$work/r5l.json" az-urllib3 status):$(field "$work/r5l.json" az-urllib3 class)" = "0:bumped:auto" ]
check "  version and the one wheel's hash written together, the sdist left out" \
  bash -c "awk '/^urllib3==/ { p = 1 } p { print } p && !/\\\\\$/ { exit }' '$t/ci-cloud/az-overrides.txt' | tr -d ' \\\\' | paste -sd' ' - | grep -qx 'urllib3==2.8.1 --hash=sha256:$(fake u281-whl)'"
check "  the other requirements untouched" \
  [ "$(grep -v -A1 '^urllib3==' "$t/ci-cloud/az-overrides.txt" | grep -c 'hash=')" -eq "$(grep -v -A1 '^urllib3==' "$work/fivef.snap/ci-cloud/az-overrides.txt" | grep -c 'hash=')" ]
check "  and the result still passes --check" "$bump" --root "$t" --check --quiet
# cryptography 50.0.3: x86_64 wheels only -- an arm64 build would fail.
{ pypi_file cryptography-50.0.3-cp311-abi3-manylinux_2_34_x86_64.whl c503-x "$OLD"
  pypi_file cryptography-50.0.3-cp311-abi3-musllinux_1_2_aarch64.whl c503-m "$OLD"; } \
  | jq -s '{urls: .}' > "$fx/pypi-crypto.json"
serve "https://pypi.org/pypi/cryptography/50.0.3/json" pypi-crypto.json
rc=0; "$bump" --root "$t" --unit az-cryptography --to 50.0.3 --quiet --format json > "$work/r5m.json" 2>/dev/null || rc=$?
check "no glibc aarch64 wheel: exit 1, error" [ "$rc:$(field "$work/r5m.json" az-cryptography status)" = "1:error" ]
# cryptography 50.0.4: both, but one is yanked.
{ pypi_file cryptography-50.0.4-cp311-abi3-manylinux_2_34_x86_64.whl c504-x "$OLD"
  pypi_file cryptography-50.0.4-cp311-abi3-manylinux_2_34_aarch64.whl c504-a "$OLD" true; } \
  | jq -s '{urls: .}' > "$fx/pypi-crypto4.json"
serve "https://pypi.org/pypi/cryptography/50.0.4/json" pypi-crypto4.json
rc=0; "$bump" --root "$t" --unit az-cryptography --to 50.0.4 --quiet --format json > "$work/r5n.json" 2>/dev/null || rc=$?
check "a yanked wheel: exit 1, error" [ "$rc:$(field "$work/r5n.json" az-cryptography status)" = "1:error" ]
check "  cryptography untouched" [ "$(grep -A12 '^cryptography==' "$t/ci-cloud/az-overrides.txt")" = "$(grep -A12 '^cryptography==' "$work/fivef.snap/ci-cloud/az-overrides.txt")" ]

echo "case 5g: the AWS CLI is hashed only after AWS's signature verifies"
if command -v gpg >/dev/null && command -v gpgv >/dev/null; then
  t=$(new_tree fiveg); cp -a "$t" "$work/fiveg.snap"
  export GNUPGHOME="$work/gnupg"; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
  gpg --batch --quiet --passphrase '' --quick-gen-key 'Test AWS CLI <t@example.com>' rsa2048 sign never 2>/dev/null
  gpg --batch --quiet --passphrase '' --quick-gen-key 'Someone else <x@example.com>' rsa2048 sign never 2>/dev/null
  fpr=$(gpg --batch --with-colons --list-keys t@example.com 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
  mkdir -p "$work/keys"; gpg --batch --armor --export t@example.com > "$work/keys/aws-cli.asc" 2>/dev/null
  for a in x86_64 aarch64; do
    for v in 2.38.2 2.38.3; do
      printf 'zip %s %s\n' "$a" "$v" > "$fx/aws-$a-$v.zip"
      serve "https://awscli.amazonaws.com/awscli-exe-linux-$a-$v.zip" "aws-$a-$v.zip"
    done
    gpg --batch --quiet --yes --local-user t@example.com --detach-sign -o "$fx/aws-$a-2.38.2.zip.sig" "$fx/aws-$a-2.38.2.zip" 2>/dev/null
    serve "https://awscli.amazonaws.com/awscli-exe-linux-$a-2.38.2.zip.sig" "aws-$a-2.38.2.zip.sig"
  done
  # 2.38.3: the aarch64 signature is by another key.
  gpg --batch --quiet --yes --local-user t@example.com --detach-sign -o "$fx/aws-x86_64-2.38.3.zip.sig" "$fx/aws-x86_64-2.38.3.zip" 2>/dev/null
  gpg --batch --quiet --yes --local-user x@example.com --detach-sign -o "$fx/aws-aarch64-2.38.3.zip.sig" "$fx/aws-aarch64-2.38.3.zip" 2>/dev/null
  serve "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-2.38.3.zip.sig" aws-x86_64-2.38.3.zip.sig
  serve "https://awscli.amazonaws.com/awscli-exe-linux-aarch64-2.38.3.zip.sig" aws-aarch64-2.38.3.zip.sig
  rc=0; BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr" \
    "$bump" --root "$t" --unit awscli --to 2.38.3 --quiet --format json > "$work/r5o.json" 2>/dev/null || rc=$?
  check "a signature by another key: exit 1, error" [ "$rc:$(field "$work/r5o.json" awscli status)" = "1:error" ]
  check "  nothing edited" [ -z "$(changed_files "$t" "$work/fiveg.snap")" ]
  rc=0; BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR=FB5DB77FD5C118B80511ADA8A6310ACC4672475C \
    "$bump" --root "$t" --unit awscli --to 2.38.2 --quiet --format json > "$work/r5p.json" 2>/dev/null || rc=$?
  check "a key file that is not the pinned fingerprint: exit 1, error" [ "$rc:$(field "$work/r5p.json" awscli status)" = "1:error" ]
  rc=0; BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr" \
    "$bump" --root "$t" --unit awscli --to 2.38.2 --quiet --format json > "$work/r5q.json" 2>/dev/null || rc=$?
  check "a good signature: exit 0, bumped, review" [ "$rc:$(field "$work/r5q.json" awscli status):$(field "$work/r5q.json" awscli class)" = "0:bumped:review" ]
  check "  first-seen cooldown" [ "$(field "$work/r5q.json" awscli cooldown)" = first-seen ]
  expect_pin "$t" ci-tools/Dockerfile.ci AWSCLI_VERSION 2.38.2
  expect_pin "$t" ci-tools/Dockerfile.ci AWSCLI_SHA256_AMD64 "$(sha256sum "$fx/aws-x86_64-2.38.2.zip" | cut -d' ' -f1)"
  expect_pin "$t" ci-tools/Dockerfile.ci AWSCLI_SHA256_ARM64 "$(sha256sum "$fx/aws-aarch64-2.38.2.zip" | cut -d' ' -f1)"
  check "  the signatures are listed as the integrity source" \
    [ "$(jq -r '.[0].integrity_urls | map(select(endswith(".sig"))) | length' "$work/r5q.json")" -eq 2 ]

  echo "case 5g2: terraform's SHA256SUMS is read only after HashiCorp's signature verifies"
  t=$(new_tree fiveg2); force "$t/ci-tools/Dockerfile.ci" TERRAFORM_VERSION 1.16.5; cp -a "$t" "$work/fiveg2.snap"
  gpg --batch --armor --export t@example.com > "$work/keys/hashicorp.asc" 2>/dev/null
  hc=https://releases.hashicorp.com/terraform
  for v in 1.16.7 1.16.8 1.16.9; do
    printf '%s  terraform_%s_linux_amd64.zip\n%s  terraform_%s_linux_arm64.zip\n' \
      "$(fake "tf-$v-amd64")" "$v" "$(fake "tf-$v-arm64")" "$v" > "$fx/tf-$v.txt"
    serve "$hc/$v/terraform_${v}_SHA256SUMS" "tf-$v.txt"
    printf '{"timestamp_created":"%s"}\n' "$OLD" > "$fx/tf-$v.json"
    serve "https://api.releases.hashicorp.com/v1/releases/terraform/$v" "tf-$v.json"
  done
  # 1.16.7 signed by the pinned key; 1.16.8 by another; 1.16.9 not at all.
  gpg --batch --quiet --yes --local-user t@example.com --detach-sign -o "$fx/tf-1.16.7.sig" "$fx/tf-1.16.7.txt" 2>/dev/null
  gpg --batch --quiet --yes --local-user x@example.com --detach-sign -o "$fx/tf-1.16.8.sig" "$fx/tf-1.16.8.txt" 2>/dev/null
  serve "$hc/1.16.7/terraform_1.16.7_SHA256SUMS.sig" tf-1.16.7.sig
  serve "$hc/1.16.8/terraform_1.16.8_SHA256SUMS.sig" tf-1.16.8.sig
  serve "$hc/1.16.9/terraform_1.16.9_SHA256SUMS.sig" @404
  rc=0; BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr" \
    "$bump" --root "$t" --unit terraform --to 1.16.8 --quiet --format json > "$work/r5r.json" 2>/dev/null || rc=$?
  check "SHA256SUMS signed by another key: exit 1, error" [ "$rc:$(field "$work/r5r.json" terraform status)" = "1:error" ]
  rc=0; BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr" \
    "$bump" --root "$t" --unit terraform --to 1.16.9 --quiet --format json > "$work/r5s.json" 2>/dev/null || rc=$?
  check "SHA256SUMS with no signature: exit 1, error" [ "$rc:$(field "$work/r5s.json" terraform status)" = "1:error" ]
  check "  neither edited anything" [ -z "$(changed_files "$t" "$work/fiveg2.snap")" ]
  rc=0; BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr" \
    "$bump" --root "$t" --unit terraform --to 1.16.7 --quiet --format json > "$work/r5t.json" 2>/dev/null || rc=$?
  check "a good signature: exit 0, bumped, auto" [ "$rc:$(field "$work/r5t.json" terraform status):$(field "$work/r5t.json" terraform class)" = "0:bumped:auto" ]
  expect_pin "$t" ci-tools/Dockerfile.ci TERRAFORM_SHA256_AMD64 "$(fake tf-1.16.7-amd64)"
  expect_pin "$t" ci-tools/Dockerfile.ci TERRAFORM_SHA256_ARM64 "$(fake tf-1.16.7-arm64)"
  check "  the signature is listed once, beside the SHA256SUMS" \
    [ "$(jq -r '.[0].integrity_urls | join(" ")' "$work/r5t.json")" = "$hc/1.16.7/terraform_1.16.7_SHA256SUMS $hc/1.16.7/terraform_1.16.7_SHA256SUMS.sig" ]

  echo "case 5g3: Composer's phar is pinned only once its attestation and its signature verify"
  t=$(new_tree fiveg3); cp -a "$t" "$work/fiveg3.snap"
  gpg --batch --armor --export t@example.com > "$work/keys/composer.asc" 2>/dev/null
  co=$G/composer/composer/releases/download
  co_id() { printf '%s' "$G/composer/composer/.github/workflows/release.yml@refs/tags/$1"; }
  for v in 2.10.5 2.10.6 2.10.7 2.10.8 2.10.9 2.10.10; do
    printf 'composer phar %s\n' "$v" > "$fx/composer-$v.phar"
    serve "$co/$v/composer.phar" "composer-$v.phar"
    gpg --batch --quiet --yes --local-user t@example.com --detach-sign --armor -o "$fx/composer-$v.phar.asc" "$fx/composer-$v.phar" 2>/dev/null
    gh_release composer/composer "$v" "$OLD"
  done
  # 2.10.6 is signed by another key; 2.10.10 not at all.
  gpg --batch --quiet --yes --local-user x@example.com --detach-sign --armor -o "$fx/composer-2.10.6.phar.asc" "$fx/composer-2.10.6.phar" 2>/dev/null
  for v in 2.10.5 2.10.6 2.10.7 2.10.8 2.10.9; do serve "$co/$v/composer.phar.asc" "composer-$v.phar.asc"; done
  serve "$co/2.10.10/composer.phar.asc" @404
  co_sha() { sha256sum "$fx/composer-$1.phar" | cut -d' ' -f1; }
  for v in 2.10.5 2.10.6 2.10.10; do
    fake_attestation "composer-$v.att" slsaprovenance1 "$(co_id "$v")" composer/composer "refs/tags/$v" "$GHA" "$(co_sha "$v")"
    gh_attest composer/composer "composer-$v.att" "$(co_sha "$v")"
  done
  # 2.10.7: the tag spelled with a `v`, which Composer's tags do not have.
  fake_attestation composer-2.10.7.att slsaprovenance1 "$(co_id v2.10.7)" composer/composer refs/tags/v2.10.7 "$GHA" "$(co_sha 2.10.7)"
  gh_attest composer/composer composer-2.10.7.att "$(co_sha 2.10.7)"
  # 2.10.8: GitHub has no attestation for the digest we downloaded.
  serve "https://api.github.com/repos/composer/composer/attestations/sha256:$(co_sha 2.10.8)?per_page=100" @404
  # 2.10.9: an attestation is listed for our digest, but its subject is another phar.
  fake_attestation composer-2.10.9.att slsaprovenance1 "$(co_id 2.10.9)" composer/composer refs/tags/2.10.9 "$GHA" "$(fake other-phar)"
  gh_attest composer/composer composer-2.10.9.att "$(co_sha 2.10.9)"
  export BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr"
  co_fail() { # VERSION WHAT LOG-MESSAGE
    rc=0; "$bump" --root "$t" --unit composer --to "$1" --quiet --format json > "$work/r5v.json" 2> "$work/r5v.err" || rc=$?
    check "$2: exit 1, error" [ "$rc:$(field "$work/r5v.json" composer status)" = "1:error" ]
    check "  because: $3" grep -qF -- "$3" "$work/r5v.err"
  }
  co_fail 2.10.6 "a phar signed by another key" "does not verify $co/2.10.6/composer.phar under $fpr"
  co_fail 2.10.7 "an attestation by another workflow ref" "no matching CertificateIdentity found"
  co_fail 2.10.8 "no attestation for the digest" "no GitHub attestation listed for sha256:$(co_sha 2.10.8)"
  co_fail 2.10.9 "a digest that is not the attestation's subject" "does not match any digest in statement"
  co_fail 2.10.10 "no .asc signature" "no signature at $co/2.10.10/composer.phar.asc"
  unset BUMP_PINS_KEYS BUMP_PINS_KEY_FPR
  check "  none of them edited anything" [ -z "$(changed_files "$t" "$work/fiveg3.snap")" ]
  : > "$FAKE_COSIGN_LOG"
  rc=0; BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr" \
    "$bump" --root "$t" --unit composer --to 2.10.5 --quiet --format json > "$work/r5v.json" 2>/dev/null || rc=$?
  check "attested and signed: exit 0, bumped, auto" [ "$rc:$(field "$work/r5v.json" composer status):$(field "$work/r5v.json" composer class)" = "0:bumped:auto" ]
  for f in $PHP_FILES; do
    expect_pin "$t" "$f" COMPOSER_VERSION 2.10.5
    expect_pin "$t" "$f" COMPOSER_SHA256 "$(co_sha 2.10.5)"
  done
  check "every PHP image carries Composer, so the parity above is not vacuous" [ "$(printf '%s\n' "$PHP_FILES" | wc -l)" -ge 1 ]
  check "  the attested digest is the one pinned: cosign was asked about exactly it, as release.yml at the bare tag" \
    grep -qF -- "--certificate-identity $(co_id 2.10.5) --certificate-oidc-issuer $GHA --certificate-github-workflow-repository composer/composer --digest $(co_sha 2.10.5) --digestAlg sha256" "$FAKE_COSIGN_LOG"
  check "  the phar, its .asc and the attestations API are the integrity sources" \
    [ "$(jq -r '.[0].integrity_urls | join(" ")' "$work/r5v.json")" = "https://api.github.com/repos/composer/composer/attestations $co/2.10.5/composer.phar $co/2.10.5/composer.phar.asc" ]
  check "  the integrity kind is attested" [ "$(field "$work/r5v.json" composer integrity)" = attested ]

  echo "case 5g4: the Docker CLI's version is read only from its signed apt index"
  t=$(new_tree fiveg4); cp -a "$t" "$work/fiveg4.snap"
  gpg --batch --armor --export t@example.com > "$work/keys/docker.asc" 2>/dev/null
  dk=https://download.docker.com/linux/debian/dists/trixie
  # deb_packages OUT ARCH VERSION... -- a Packages file for ARCH in the
  # repository's format: docker-ce-cli at each VERSION, and docker-ce at a
  # newer one, which is never the package read.
  deb_packages() {
    local out="$1" arch="$2" v; shift 2
    : > "$fx/$out"
    for v in "$@"; do
      printf 'Package: docker-ce-cli\nArchitecture: %s\nVersion: %s\nDepends: libc6 (>= 2.34)\nFilename: dists/trixie/pool/stable/%s/docker-ce-cli_%s_%s.deb\nSHA256: %s\n\n' \
        "$arch" "$v" "$arch" "${v#*:}" "$arch" "$(fake "deb-$arch-$v")" >> "$fx/$out"
    done
    printf 'Package: docker-ce\nArchitecture: %s\nVersion: 5:29.99.0-1~debian.13~trixie\n\n' "$arch" >> "$fx/$out"
  }
  # in_release OUT SIGNER SUITE PATH=FIXTURE... -- an InRelease for SUITE
  # listing each fixture under PATH, clearsigned by SIGNER. Its MD5Sum section
  # lists other hashes for the same paths: only SHA256 may be read.
  in_release() {
    local out="$1" signer="$2" suite="$3" pf; shift 3
    {
      printf 'Architectures: amd64 arm64\nComponents: stable\nDate: Wed, 14 Oct 2026 18:57:24 +0000\nLabel: Docker CE\nOrigin: Docker\nSuite: %s\nMD5Sum:\n' "$suite"
      for pf in "$@"; do printf ' %s %s %s\n' "$(fake "md5-$pf" | cut -c1-32)" "$(wc -c < "$fx/${pf#*=}" | tr -d ' ')" "${pf%%=*}"; done
      printf 'SHA256:\n'
      for pf in "$@"; do printf ' %s %s %s\n' "$(sha256sum "$fx/${pf#*=}" | cut -d' ' -f1)" "$(wc -c < "$fx/${pf#*=}" | tr -d ' ')" "${pf%%=*}"; done
    } > "$fx/$out.txt"
    gpg --batch --quiet --yes --local-user "$signer" --digest-algo SHA512 --clearsign -o "$fx/$out" "$fx/$out.txt" 2>/dev/null
  }
  D() { printf '5:%s~debian.13~trixie' "$1"; }
  deb_packages dk-amd64 amd64 "$(D 29.8.1-1)" "$(D 29.9.1-1)" "$(D 29.9.1-2)" "$(D 29.10.0-1)"
  deb_packages dk-arm64 arm64 "$(D 29.8.1-1)" "$(D 29.9.1-1)" "$(D 29.9.1-2)" "$(D 29.10.0-1)"
  deb_packages dk-arm64-old arm64 "$(D 29.8.1-1)"
  deb_packages dk-arm64-rev1 arm64 "$(D 29.8.1-1)" "$(D 29.9.1-1)"
  # 29.9.1-2 on arm64 too, but under another distro suffix: the same unit
  # version, a different version string.
  deb_packages dk-arm64-suffix arm64 "$(D 29.8.1-1)" "$(D 29.9.1-1)" "5:29.9.1-2~debian.13.1~trixie"
  # And amd64 listing 29.9.1-2 under two suffixes at once: ambiguous.
  deb_packages dk-amd64-twice amd64 "$(D 29.8.1-1)" "$(D 29.9.1-1)" "$(D 29.9.1-2)" "5:29.9.1-2~debian.13.1~trixie"
  cp "$fx/dk-amd64" "$fx/dk-amd64-tampered"
  printf 'Package: docker-ce-cli\nArchitecture: amd64\nVersion: %s\n\n' "$(D 29.9.1-9)" >> "$fx/dk-amd64-tampered"
  in_release dk-good t@example.com trixie stable/binary-amd64/Packages=dk-amd64 stable/binary-arm64/Packages=dk-arm64
  in_release dk-otherkey x@example.com trixie stable/binary-amd64/Packages=dk-amd64 stable/binary-arm64/Packages=dk-arm64
  in_release dk-noarm t@example.com trixie stable/binary-amd64/Packages=dk-amd64
  in_release dk-bookworm t@example.com bookworm stable/binary-amd64/Packages=dk-amd64 stable/binary-arm64/Packages=dk-arm64
  in_release dk-old t@example.com trixie stable/binary-amd64/Packages=dk-amd64 stable/binary-arm64/Packages=dk-arm64-old
  in_release dk-rev1 t@example.com trixie stable/binary-amd64/Packages=dk-amd64 stable/binary-arm64/Packages=dk-arm64-rev1
  in_release dk-suffix t@example.com trixie stable/binary-amd64/Packages=dk-amd64 stable/binary-arm64/Packages=dk-arm64-suffix
  in_release dk-twice t@example.com trixie stable/binary-amd64/Packages=dk-amd64-twice stable/binary-arm64/Packages=dk-arm64
  # Text before the signed block, listing the tampered file's hash: gpgv
  # would verify the block after it, and a parser of the whole file would
  # read the planted line first.
  { printf 'SHA256:\n %s 1 stable/binary-amd64/Packages\n' "$(sha256sum "$fx/dk-amd64-tampered" | cut -d' ' -f1)"; cat "$fx/dk-good"; } > "$fx/dk-prefixed"
  # The good index again, signed by a key that has expired since: gpgv exits 0
  # with EXPKEYSIG beside VALIDSIG, and apt would refuse it. (An expired
  # signature, EXPSIG, gpgv itself already fails.)
  gpg --batch --quiet --passphrase '' --quick-gen-key 'Lapsed <lapsed@example.com>' rsa2048 sign seconds=2 2>/dev/null
  gpg --batch --quiet --yes --local-user lapsed@example.com --digest-algo SHA512 \
    --clearsign -o "$fx/dk-expired" "$fx/dk-good.txt" 2>/dev/null
  mkdir -p "$work/keys-lapsed"
  gpg --batch --armor --export lapsed@example.com > "$work/keys-lapsed/docker.asc" 2>/dev/null
  lapsed_fpr=$(gpg --batch --with-colons --fingerprint lapsed@example.com 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
  sleep 3
  dk_serve() { # INRELEASE AMD64-PACKAGES ARM64-PACKAGES
    reserve "$dk/InRelease" "$1"
    reserve "$dk/stable/binary-amd64/Packages" "$2"
    reserve "$dk/stable/binary-arm64/Packages" "$3"
  }
  export BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr"
  dk_fail() { # WHAT LOG-MESSAGE [VERSION]
    rc=0; "$bump" --root "$t" --unit docker --to "${3:-29.9.1-2}" --quiet --format json > "$work/r5w.json" 2> "$work/r5w.err" || rc=$?
    check "$1: exit 1, error" [ "$rc:$(field "$work/r5w.json" docker status)" = "1:error" ]
    check "  because: $2" grep -qF -- "$2" "$work/r5w.err"
  }
  dk_serve dk-otherkey dk-amd64 dk-arm64
  dk_fail "an InRelease signed by another key" "the vendor signature on $dk/InRelease does not verify"
  dk_serve dk-good dk-amd64-tampered dk-arm64
  dk_fail "a Packages file whose hash is not the signed one" "$dk/stable/binary-amd64/Packages hashes to $(sha256sum "$fx/dk-amd64-tampered" | cut -d' ' -f1), not the $(sha256sum "$fx/dk-amd64" | cut -d' ' -f1)"
  dk_serve dk-noarm dk-amd64 dk-arm64
  dk_fail "an index with no arm64 Packages" "lists no single SHA-256 for stable/binary-arm64/Packages: trixie does not carry arm64"
  dk_serve dk-old dk-amd64 dk-arm64-old
  dk_fail "arm64 Packages without the version" "$dk/stable/binary-arm64/Packages has no docker-ce-cli 29.9.1-2 for arm64"
  dk_serve dk-rev1 dk-amd64 dk-arm64-rev1
  dk_fail "arm64 Packages without that revision, only an older one" "$dk/stable/binary-arm64/Packages has no docker-ce-cli 29.9.1-2 for arm64"
  dk_serve dk-suffix dk-amd64 dk-arm64-suffix
  dk_fail "the architectures on different version strings of one revision" "the architectures disagree: docker-ce-cli 29.9.1-2 is $(D 29.9.1-2) for one and 5:29.9.1-2~debian.13.1~trixie for arm64"
  dk_serve dk-twice dk-amd64-twice dk-arm64
  dk_fail "one architecture with two version strings of the revision" "$dk/stable/binary-amd64/Packages has two docker-ce-cli version strings for 29.9.1-2 on amd64"
  dk_serve dk-good dk-amd64 dk-arm64
  dk_fail "a revision the index does not have" "$dk/stable/binary-amd64/Packages has no docker-ce-cli 29.9.1-3 for amd64" 29.9.1-3
  dk_fail "a bare upstream version, with no revision" "target version '29.9.1' is not <upstream>-<revision>" 29.9.1
  dk_serve dk-bookworm dk-amd64 dk-arm64
  dk_fail "a validly signed InRelease of another suite" "the signed $dk/InRelease does not name the suite trixie"
  dk_serve dk-prefixed dk-amd64-tampered dk-arm64
  dk_fail "unsigned text before the signed block" "$dk/InRelease is not exactly one clearsigned message"
  dk_serve dk-expired dk-amd64 dk-arm64
  BUMP_PINS_KEYS="$work/keys-lapsed" BUMP_PINS_KEY_FPR="$lapsed_fpr" \
    dk_fail "an InRelease signed by a key that has since expired" "$dk/InRelease: signed by an expired key, or the signature has expired"
  reserve "$dk/InRelease" @404
  dk_fail "no InRelease at all" "could not fetch $dk/InRelease"
  check "  none of them edited anything" [ -z "$(changed_files "$t" "$work/fiveg4.snap")" ]

  dk_serve dk-good dk-amd64 dk-arm64
  rc=0; "$bump" --root "$t" --unit docker --to 29.9.1-2 --quiet --format json > "$work/r5w.json" 2>/dev/null || rc=$?
  check "a good signature and matching Packages: exit 0, bumped, review" \
    [ "$rc:$(field "$work/r5w.json" docker status):$(field "$work/r5w.json" docker class)" = "0:bumped:review" ]
  expect_pin "$t" ci-tools/Dockerfile.ci DOCKER_CLI_VERSION "$(D 29.9.1-2)"
  check "  exactly that upstream version and revision, not 29.9.1-1, 29.10.0, nor docker-ce's" [ "$(field "$work/r5w.json" docker new)" = 29.9.1-2 ]
  check "  old and new are unit versions, upstream and revision" [ "$(field "$work/r5w.json" docker old)" = 29.8.1-1 ]
  check "  integrity apt, first-seen cooldown (the index carries no release date)" \
    [ "$(field "$work/r5w.json" docker integrity):$(field "$work/r5w.json" docker cooldown)" = apt:first-seen ]
  check "  InRelease and both Packages files are the integrity sources" \
    [ "$(jq -r '.[0].integrity_urls | join(" ")' "$work/r5w.json")" = "$dk/InRelease $dk/stable/binary-amd64/Packages $dk/stable/binary-arm64/Packages" ]
  check "  the reason names the signed index and the first-seen cooldown" \
    bash -c "jq -r '.[0].reason' '$work/r5w.json' | grep -q \"signed apt index, its GPG signature verified under the vendor's pinned key; each Packages index matched the SHA-256 its signed InRelease lists.*first-seen cooldown\""
  check "  the full version string is what the values digest covers" \
    [ "$(jq -r '.[0].pins | join(" ")' "$work/r5w.json")" = "ci-tools/Dockerfile.ci:DOCKER_CLI_VERSION=$(D 29.9.1-2)" ]
  check "  only that one line changed" \
    [ "$(diff "$work/fiveg4.snap/ci-tools/Dockerfile.ci" "$t/ci-tools/Dockerfile.ci" | grep -c '^[<>]')" -eq 2 ]
  check "  and the result still passes --check" "$bump" --root "$t" --check --quiet
  rc=0; "$bump" --root "$t" --unit docker --to 29.9.1-2 --quiet --format json > "$work/r5w.json" 2>/dev/null || rc=$?
  check "the same version again is current" [ "$rc:$(field "$work/r5w.json" docker status)" = "0:current" ]
  cp "$t/ci-tools/Dockerfile.ci" "$work/fiveg4.at-2"
  rc=0; "$bump" --root "$t" --unit docker --to 29.9.1-1 --quiet --format json > "$work/r5w.json" 2> "$work/r5w.err" || rc=$?
  check "an older revision of the same version is refused: exit 1, error" [ "$rc:$(field "$work/r5w.json" docker status)" = "1:error" ]
  check "  as a downgrade" grep -qF "target 29.9.1-1 is older than the pinned 29.9.1-2" "$work/r5w.err"
  check "  and nothing was written" cmp -s "$work/fiveg4.at-2" "$t/ci-tools/Dockerfile.ci"
  # A revision-only bump: the same upstream version, a newer Debian revision,
  # the packaging or security fix that a comparison of upstream versions alone
  # would never see.
  force "$t/ci-tools/Dockerfile.ci" DOCKER_CLI_VERSION "$(D 29.9.1-1)"
  rc=0; "$bump" --root "$t" --unit docker --to 29.9.1-2 --quiet --format json > "$work/r5w.json" 2>/dev/null || rc=$?
  check "a revision-only bump, 29.9.1-1 to 29.9.1-2: exit 0, bumped, review" \
    [ "$rc:$(field "$work/r5w.json" docker status):$(field "$work/r5w.json" docker class)" = "0:bumped:review" ]
  check "  from 29.9.1-1 to 29.9.1-2" [ "$(field "$work/r5w.json" docker old) $(field "$work/r5w.json" docker new)" = "29.9.1-1 29.9.1-2" ]
  check "  not a major version, and on the first-seen clock" \
    bash -c "jq -r '.[0].reason' '$work/r5w.json' | grep -q 'not a major version; the vendor publishes no release date'"
  expect_pin "$t" ci-tools/Dockerfile.ci DOCKER_CLI_VERSION "$(D 29.9.1-2)"
  drift > "$work/drift5w.json" <<< 'docker 29.10.0-1 29.9.1-2'
  rc=0; "$bump" --root "$t" --drift "$work/drift5w.json" --quiet --format json > "$work/r5w.json" 2>/dev/null || rc=$?
  check "a drift row moves it on, by its unit version" [ "$rc:$(field "$work/r5w.json" docker status)" = "0:bumped" ]
  expect_pin "$t" ci-tools/Dockerfile.ci DOCKER_CLI_VERSION "$(D 29.10.0-1)"
  check "  a major version from the index is review too" bash -c "
    t2=\$(mktemp -d) && cp -a '$t/.' \"\$t2\" && sed -i.b 's/^ARG DOCKER_CLI_VERSION=.*/ARG DOCKER_CLI_VERSION=$(D 28.5.0-1)/' \"\$t2/ci-tools/Dockerfile.ci\" &&
    '$bump' --root \"\$t2\" --unit docker --to 29.9.1-2 --quiet --format json 2>/dev/null | jq -e '.[0].class == \"review\" and (.[0].reason | test(\"^version string from the vendor.s signed apt index, .*major version change \\\\(28 -> 29\\\\); merges only\"))' >/dev/null; rc=\$?; rm -rf \"\$t2\"; exit \$rc"
  unset BUMP_PINS_KEYS BUMP_PINS_KEY_FPR

  echo "case 5g5: a signing key is refreshed from the vendor's official copy before it verifies anything"
  # The AWS case: AWS signed a release with its CLI key after the committed
  # copy's expiry, having renewed the key (same fingerprint, later expiry) on
  # its install guide, where the key is a code block in a web page.
  # page OUT KEYFILE... -- that page, one code block per key, rendered as the
  # docs site renders one: indented, its `+` and `/` written as entities, the
  # first line on the line of the <code> tag, and HTML-escaped text around it.
  page() {
    local out="$1" k; shift
    {
      echo '<!DOCTYPE html><html lang="en-US"><head><title>Installing or updating to the latest version of the AWS CLI - AWS Command Line Interface</title></head><body>'
      echo '<div id="main-col-body"><awsdocs-tabs><dl style="display: none"><dt>Linux</dt><dd tab-id="linux">'
      echo '<p>To verify with <code class="code">gpg</code>, the key&#39;s fingerprint is <code class="code">FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC 4672 475C</code> &amp; must match &lt;exactly&gt;.</p>'
      for k in "$@"; do
        printf '<div class="procedure"><ol><li><p>Create a text file and paste in the following text.</p>\n<pre class="programlisting"><div class="code-btn-container"><div class="btn-copy-code" title="Copy"><awsui-icon name="copy"></awsui-icon></div></div><!--DEBUG: cli ()--><code class="nohighlight">'
        sed 's/^/    /; s/+/\&#43;/g; s|/|\&#x2F;|g' "$k"
        printf '</code></pre></li></ol></div>\n'
      done
      echo '</dd><dt>macOS</dt><dd tab-id="macos"><p>The pkg is signed.</p></dd></dl></awsdocs-tabs></div></body></html>'
    } > "$fx/$out"
  }
  gpg --batch --quiet --passphrase '' --quick-gen-key 'Renewed AWS <renew@example.com>' rsa2048 sign seconds=12 2>/dev/null
  rfpr=$(gpg --batch --with-colons --fingerprint renew@example.com 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
  # The committed copy, every name the KEYS table lists: --refresh-keys reads
  # them all, and in fixture mode every one must be BUMP_PINS_KEY_FPR.
  mkdir -p "$work/keys-renew"
  for k in aws-cli hashicorp docker composer; do
    gpg --batch --armor --export renew@example.com > "$work/keys-renew/$k.asc" 2>/dev/null
  done
  for a in x86_64 aarch64; do
    printf 'zip %s 2.38.4\n' "$a" > "$fx/aws-$a-2.38.4.zip"
    serve "https://awscli.amazonaws.com/awscli-exe-linux-$a-2.38.4.zip" "aws-$a-2.38.4.zip"
    gpg --batch --quiet --yes --local-user renew@example.com --detach-sign -o "$fx/aws-$a-2.38.4.zip.sig" "$fx/aws-$a-2.38.4.zip" 2>/dev/null
    serve "https://awscli.amazonaws.com/awscli-exe-linux-$a-2.38.4.zip.sig" "aws-$a-2.38.4.zip.sig"
  done
  # A key that is revoked after its committed copy was taken: gpg writes each
  # new key's revocation certificate, guarded by a leading ':', on creation.
  gpg --batch --quiet --passphrase '' --quick-gen-key 'Revoked AWS <revoked@example.com>' rsa2048 sign never 2>/dev/null
  vfpr=$(gpg --batch --with-colons --fingerprint revoked@example.com 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
  mkdir -p "$work/keys-rev"
  for k in aws-cli hashicorp docker composer; do
    gpg --batch --armor --export revoked@example.com > "$work/keys-rev/$k.asc" 2>/dev/null
  done
  for a in x86_64 aarch64; do
    printf 'zip %s 2.38.5\n' "$a" > "$fx/aws-$a-2.38.5.zip"
    serve "https://awscli.amazonaws.com/awscli-exe-linux-$a-2.38.5.zip" "aws-$a-2.38.5.zip"
    gpg --batch --quiet --yes --local-user revoked@example.com --detach-sign -o "$fx/aws-$a-2.38.5.zip.sig" "$fx/aws-$a-2.38.5.zip" 2>/dev/null
    serve "https://awscli.amazonaws.com/awscli-exe-linux-$a-2.38.5.zip.sig" "aws-$a-2.38.5.zip.sig"
  done
  sed 's/^:-----BEGIN/-----BEGIN/' "$GNUPGHOME/openpgp-revocs.d/$vfpr.rev" | gpg --batch --quiet --import 2>/dev/null
  gpg --batch --armor --export revoked@example.com > "$fx/revoked.asc" 2>/dev/null
  # HashiCorp's shape: a certify-only primary, one signing subkey long
  # expired (HashiCorp's B0B441097685B676, 2022-04-20) and one valid, which
  # signs. gpgv reports KEYEXPIRED for the old subkey, but the signature is
  # GOODSIG/VALIDSIG by the valid one, with no EXPKEYSIG: not refused.
  gpg --batch --quiet --passphrase '' --quick-gen-key 'HashiCorp-like <hc@example.com>' rsa2048 cert never 2>/dev/null
  hfpr=$(gpg --batch --with-colons --fingerprint hc@example.com 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
  gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-add-key "$hfpr" rsa2048 sign seconds=12 2>/dev/null
  gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-add-key "$hfpr" rsa2048 sign never 2>/dev/null
  hsub=$(gpg --batch --with-colons --fingerprint --fingerprint hc@example.com 2>/dev/null | awk -F: '$1 == "sub" { s++ } $1 == "fpr" && s == 2 { print $10; exit }')
  mkdir -p "$work/keys-hc"
  v=1.16.10
  printf '%s  terraform_%s_linux_amd64.zip\n%s  terraform_%s_linux_arm64.zip\n' \
    "$(fake "tf-$v-amd64")" "$v" "$(fake "tf-$v-arm64")" "$v" > "$fx/tf-$v.txt"
  serve "https://releases.hashicorp.com/terraform/$v/terraform_${v}_SHA256SUMS" "tf-$v.txt"
  printf '{"timestamp_created":"%s"}\n' "$OLD" > "$fx/tf-$v.json"
  serve "https://api.releases.hashicorp.com/v1/releases/terraform/$v" "tf-$v.json"
  gpg --batch --quiet --yes --local-user "$hsub!" --detach-sign -o "$fx/tf-$v.sig" "$fx/tf-$v.txt" 2>/dev/null
  serve "https://releases.hashicorp.com/terraform/$v/terraform_${v}_SHA256SUMS.sig" "tf-$v.sig"
  sleep 13
  gpg --batch --armor --export hc@example.com > "$work/keys-hc/hashicorp.asc" 2>/dev/null
  gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-set-expire "$rfpr" 1y 2>/dev/null
  gpg --batch --armor --export renew@example.com > "$fx/renewed.asc" 2>/dev/null
  gpg --batch --armor --export x@example.com > "$fx/other.asc" 2>/dev/null
  printf '<html><body><p>No key on this page.</p></body></html>\n' > "$fx/aws-nokey.html"
  page aws-renewed.html "$fx/renewed.asc"
  page aws-renewed-twice.html "$fx/renewed.asc" "$fx/renewed.asc"
  page aws-other.html "$fx/other.asc"
  page aws-two.html "$fx/renewed.asc" "$fx/other.asc"
  page aws-revoked.html "$fx/revoked.asc"
  # An unterminated block: the page cut off inside the key.
  sed '/END PGP PUBLIC KEY BLOCK/d' "$fx/aws-renewed.html" > "$fx/aws-cut.html"
  # The markers sharing a line with the page's text once tags are stripped.
  sed -e 's|<code class="nohighlight">    -----BEGIN|<code class="nohighlight">Key: -----BEGIN|' \
      -e 's|-----END PGP PUBLIC KEY BLOCK-----$|-----END PGP PUBLIC KEY BLOCK-----</code></pre><p>Then save the file.</p>|' \
      "$fx/aws-renewed.html" > "$fx/aws-inline.html"
  # The renewed key padded with certifications by unrelated keys (certificate
  # flooding): only what the vendor's key signed itself may be kept.
  gpg --batch --quiet --passphrase '' --quick-gen-key 'Flooder <flood@example.com>' rsa2048 cert never 2>/dev/null
  ffpr=$(gpg --batch --with-colons --fingerprint flood@example.com 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
  gpg --batch --quiet --pinentry-mode loopback --passphrase '' --yes --default-key "$ffpr" --quick-sign-key "$rfpr" > /dev/null 2>&1 < /dev/null
  gpg --batch --armor --export renew@example.com > "$fx/flooded.asc" 2>/dev/null
  # The certifier is removed again, so later exports of the renewed key are
  # the vendor's own self-signatures only, as before.
  gpg --batch --quiet --yes --delete-secret-and-public-keys "$ffpr" > /dev/null 2>&1
  page aws-flooded.html "$fx/flooded.asc"
  validity() { GNUPGHOME="$work/show" gpg --batch --show-keys --with-colons "$1" 2>/dev/null | awk -F: '$1 == "pub" { print $2; exit }'; }
  mkdir -p "$work/show"; chmod 700 "$work/show"
  check "  (the committed copy has expired; the vendor's renewed one has not)" \
    [ "$(validity "$work/keys-renew/aws-cli.asc"):$(validity "$fx/renewed.asc")" = "e:-" ]
  check "  (the page encodes the key as the docs site does)" grep -qF '&#43;' "$fx/aws-renewed.html"

  t=$(new_tree fiveg5); cp -a "$t" "$work/fiveg5.snap"
  export BUMP_PINS_KEYS="$work/keys-renew" BUMP_PINS_KEY_FPR="$rfpr"
  aw_fail() { # PAGE WHAT LOG-MESSAGE [VERSION]
    reserve "$AWSDOC" "$1"
    rc=0; "$bump" --root "$t" --unit awscli --to "${4:-2.38.4}" --quiet --format json > "$work/r5x.json" 2> "$work/r5x.err" || rc=$?
    check "$2: exit 1, error" [ "$rc:$(field "$work/r5x.json" awscli status)" = "1:error" ]
    check "  because: $3" grep -qF -- "$3" "$work/r5x.err"
  }
  aw_fail @404 "the vendor unreachable, and the committed key expired: a detached EXPKEYSIG is refused" \
    "awscli-exe-linux-x86_64-2.38.4.zip.sig: signed by an expired key, or the signature has expired"
  check "  and the failed fetch was a warning first" grep -qF "[warn] aws-cli.asc: could not fetch the vendor's current key from $AWSDOC" "$work/r5x.err"
  aw_fail aws-other.html "the vendor's page serving another key" "aws-cli.asc: the key at $AWSDOC is not exactly the key $rfpr"
  aw_fail aws-nokey.html "a page with no key on it" "aws-cli.asc: $AWSDOC has no PGP PUBLIC KEY BLOCK"
  aw_fail aws-two.html "a page with two different keys on it" "aws-cli.asc: $AWSDOC has more than one different PGP PUBLIC KEY BLOCK"
  aw_fail aws-cut.html "a page whose key block never ends" "aws-cli.asc: $AWSDOC has a PGP PUBLIC KEY BLOCK that is not well formed"
  export BUMP_PINS_KEYS="$work/keys-rev" BUMP_PINS_KEY_FPR="$vfpr"
  aw_fail aws-revoked.html "the vendor's copy revoking the key" "aws-cli.asc: the key $vfpr is revoked" 2.38.5
  check "  and the error row says why, not only the log" \
    bash -c "jq -r '.[0].error' '$work/r5x.json' | grep -qF 'does not verify (aws-cli.asc: the key $vfpr is revoked'"
  t2=$(new_tree fiveg5v); reserve "$AWSDOC" @404
  rc=0; "$bump" --root "$t2" --unit awscli --to 2.38.5 --quiet --format json > "$work/r5x.json" 2>/dev/null || rc=$?
  check "  (the revocation is the only reason: unrefreshed, the same release verifies)" \
    [ "$rc:$(field "$work/r5x.json" awscli status)" = "0:bumped" ]
  export BUMP_PINS_KEYS="$work/keys-renew" BUMP_PINS_KEY_FPR="$rfpr"
  check "  none of them edited anything" [ -z "$(changed_files "$t" "$work/fiveg5.snap")" ]

  reserve "$AWSDOC" aws-renewed.html
  rc=0; "$bump" --root "$t" --unit awscli --to 2.38.4 --quiet --format json > "$work/r5x.json" 2> "$work/r5x.err" || rc=$?
  check "the vendor's renewed key on its page: an EXPKEYSIG signature verifies, exit 0, bumped" \
    [ "$rc:$(field "$work/r5x.json" awscli status)" = "0:bumped" ]
  check "  the refreshed key file is one of the bump's edits" \
    [ "$(jq -r '.[0].files | join(" ")' "$work/r5x.json")" = "ci-tools/Dockerfile.ci scripts/keys/aws-cli.asc" ]
  check "  and only those two files changed" \
    [ "$(changed_files "$t" "$work/fiveg5.snap" | sort | paste -sd' ' -)" = "ci-tools/Dockerfile.ci scripts/keys/aws-cli.asc" ]
  check "  the written key is exactly the pinned key, no longer expired" \
    [ "$(GNUPGHOME="$work/show" gpg --batch --show-keys --with-colons "$t/scripts/keys/aws-cli.asc" 2>/dev/null | awk -F: '$1 == "fpr" { print $10 }' | paste -sd' ' -):$(validity "$t/scripts/keys/aws-cli.asc")" = "$rfpr:-" ]
  check "  and on its own it verifies the release: gpgv, no EXPKEYSIG" bash -c "
    GNUPGHOME='$work/show' gpg --batch --dearmor < '$t/scripts/keys/aws-cli.asc' > '$work/r5x.gpg' 2>/dev/null &&
    s=\$(gpgv --status-fd 1 --keyring '$work/r5x.gpg' '$fx/aws-x86_64-2.38.4.zip.sig' '$fx/aws-x86_64-2.38.4.zip' 2>/dev/null) &&
    printf '%s\n' \"\$s\" | grep -q '^\[GNUPG:\] VALIDSIG ' && ! printf '%s\n' \"\$s\" | grep -q EXPKEYSIG"
  check "  the vendor's page is listed as an integrity source" \
    [ "$(jq -r --arg u "$AWSDOC" '.[0].integrity_urls | index($u) != null' "$work/r5x.json")" = true ]
  check "  and the reason says the key was refreshed" \
    bash -c "jq -r '.[0].reason' '$work/r5x.json' | grep -qF 'the signing key was refreshed first from the vendor'\''s copy at $AWSDOC, which renews or adds to the committed one, so scripts/keys/aws-cli.asc is updated here too'"
  expect_pin "$t" ci-tools/Dockerfile.ci AWSCLI_VERSION 2.38.4

  t=$(new_tree fiveg5c); cp -a "$t" "$work/fiveg5c.snap"
  reserve "$AWSDOC" @404
  rc=0; BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr" \
    "$bump" --root "$t" --unit awscli --to 2.38.2 --quiet --format json > "$work/r5x.json" 2> "$work/r5x.err" || rc=$?
  check "the vendor unreachable, the committed key still valid: exit 0, bumped" [ "$rc:$(field "$work/r5x.json" awscli status)" = "0:bumped" ]
  check "  after a warning that the key could not be refreshed" grep -qF "[warn] aws-cli.asc: could not fetch the vendor's current key from $AWSDOC" "$work/r5x.err"
  check "  and no key file is written" [ "$(changed_files "$t" "$work/fiveg5c.snap")" = ci-tools/Dockerfile.ci ]

  t=$(new_tree fiveg5h); force "$t/ci-tools/Dockerfile.ci" TERRAFORM_VERSION 1.16.5
  check "  (the HashiCorp-like key has one expired signing subkey and one valid)" \
    [ "$(GNUPGHOME="$work/show" gpg --batch --show-keys --with-colons "$work/keys-hc/hashicorp.asc" 2>/dev/null | awk -F: '$1 == "sub" { printf "%s", $2 }')" = "e-" ]
  rc=0; BUMP_PINS_KEYS="$work/keys-hc" BUMP_PINS_KEY_FPR="$hfpr" \
    "$bump" --root "$t" --unit terraform --to 1.16.10 --quiet --format json > "$work/r5x.json" 2> "$work/r5x.err" || rc=$?
  check "a key with an expired subkey, signed by its valid one: exit 0, bumped, auto" \
    [ "$rc:$(field "$work/r5x.json" terraform status):$(field "$work/r5x.json" terraform class)" = "0:bumped:auto" ]
  expect_pin "$t" ci-tools/Dockerfile.ci TERRAFORM_SHA256_AMD64 "$(fake tf-1.16.10-amd64)"

  echo "case 5g6: --refresh-keys, with no version bump"
  rc=0; "$bump" --refresh-keys --unit awscli > /dev/null 2>&1 || rc=$?
  check "--refresh-keys with --unit is a usage error" [ "$rc" -eq 2 ]
  t=$(new_tree fiveg6); cp -a "$t" "$work/fiveg6.snap"
  reserve "$AWSDOC" aws-renewed.html
  rc=0; "$bump" --root "$t" --refresh-keys --plan > "$work/r5y.jsonl" 2>/dev/null || rc=$?
  check "--plan: exit 0, one signing-keys line from one digest to another" \
    [ "$rc:$(jq -sr 'map(select(.unit == "signing-keys" and (.from | test("^[0-9a-f]{16}$")) and (.to | test("^[0-9a-f]{16}$")) and .from != .to)) | length' "$work/r5y.jsonl")" = "0:1" ]
  check "  and writes nothing" [ -z "$(changed_files "$t" "$work/fiveg6.snap")" ]
  reserve "$AWSDOC" aws-renewed-twice.html
  rc=0; "$bump" --root "$t" --refresh-keys --plan > "$work/r5y2.jsonl" 2>/dev/null || rc=$?
  check "  the same key twice on the page is one key, the same plan" [ "$rc" -eq 0 ]
  check "  (the same digests)" cmp -s "$work/r5y.jsonl" "$work/r5y2.jsonl"
  reserve "$AWSDOC" aws-inline.html
  rc=0; "$bump" --root "$t" --refresh-keys --plan > "$work/r5y3.jsonl" 2>/dev/null || rc=$?
  check "  markers sharing a line with the page's text: the same plan" [ "$rc" -eq 0 ]
  check "  (the same digests)" cmp -s "$work/r5y.jsonl" "$work/r5y3.jsonl"
  check "  (the fixture really does put text beside both markers)" \
    bash -c "grep -q 'Key: -----BEGIN' '$fx/aws-inline.html' && grep -q 'END PGP PUBLIC KEY BLOCK-----.*Then save' <(sed 's/<[^>]*>//g' '$fx/aws-inline.html')"
  reserve "$AWSDOC" aws-flooded.html
  rc=0; "$bump" --root "$t" --refresh-keys --plan > "$work/r5y4.jsonl" 2>/dev/null || rc=$?
  check "  a copy padded with third-party certifications: the same plan, nothing of theirs kept" [ "$rc" -eq 0 ]
  check "  (the same digests)" cmp -s "$work/r5y.jsonl" "$work/r5y4.jsonl"
  reserve "$AWSDOC" aws-renewed.html
  rc=0; "$bump" --root "$t" --refresh-keys --format json > "$work/r5y.json" 2>/dev/null || rc=$?
  check "a refresh: exit 0, bumped, auto" \
    [ "$rc:$(field "$work/r5y.json" signing-keys status):$(field "$work/r5y.json" signing-keys class)" = "0:bumped:auto" ]
  check "  only the refreshed key is written" \
    [ "$(jq -r '.[0].files | join(" ")' "$work/r5y.json"):$(changed_files "$t" "$work/fiveg6.snap")" = "scripts/keys/aws-cli.asc:scripts/keys/aws-cli.asc" ]
  check "  the integrity kind is keys, and the vendor's page a source" \
    [ "$(field "$work/r5y.json" signing-keys integrity):$(jq -r --arg u "$AWSDOC" '.[0].integrity_urls | index($u) != null' "$work/r5y.json")" = keys:true ]
  check "  old and new are the plan's digests" \
    [ "$(jq -r '.[0] | .old + " " + .new' "$work/r5y.json")" = "$(jq -r '.from + " " + .to' "$work/r5y.jsonl")" ]
  check "  the key written is the renewed one" [ "$(validity "$t/scripts/keys/aws-cli.asc")" = - ]
  # Committed as refreshed, the next run has nothing to do.
  mkdir -p "$work/keys-renewed"
  for k in aws-cli hashicorp docker composer; do cp "$t/scripts/keys/aws-cli.asc" "$work/keys-renewed/$k.asc"; done
  rc=0; BUMP_PINS_KEYS="$work/keys-renewed" "$bump" --root "$t" --refresh-keys --format json > "$work/r5y.json" 2>/dev/null || rc=$?
  check "once committed, the same page: exit 0, current" [ "$rc:$(field "$work/r5y.json" signing-keys status)" = "0:current" ]
  rc=0; BUMP_PINS_KEYS="$work/keys-renewed" "$bump" --root "$t" --refresh-keys --plan > "$work/r5y.jsonl" 2>/dev/null || rc=$?
  check "  and --plan prints nothing" [ "$rc:$(wc -c < "$work/r5y.jsonl" | tr -d ' ')" = "0:0" ]
  t=$(new_tree fiveg6r); cp -a "$t" "$work/fiveg6r.snap"
  reserve "$AWSDOC" aws-revoked.html
  rc=0; BUMP_PINS_KEYS="$work/keys-rev" BUMP_PINS_KEY_FPR="$vfpr" \
    "$bump" --root "$t" --refresh-keys --format json > "$work/r5y.json" 2>/dev/null || rc=$?
  check "a revocation served: exit 1, an error row, never a bump" [ "$rc:$(field "$work/r5y.json" signing-keys status)" = "1:error" ]
  check "  that says so" bash -c "jq -r '.[0].error' '$work/r5y.json' | grep -qF 'aws-cli.asc: the key $vfpr is revoked'"
  rc=0; BUMP_PINS_KEYS="$work/keys-rev" BUMP_PINS_KEY_FPR="$vfpr" \
    "$bump" --root "$t" --refresh-keys --plan > "$work/r5y.jsonl" 2>/dev/null || rc=$?
  check "  --plan: exit 1, the error row and no plan line" \
    [ "$rc:$(jq -sr 'map(.status // "plan") | join(",")' "$work/r5y.jsonl")" = "1:error" ]
  check "  and nothing written" [ -z "$(changed_files "$t" "$work/fiveg6r.snap")" ]
  reserve "$AWSDOC" @404
  unset BUMP_PINS_KEYS BUMP_PINS_KEY_FPR
  unset GNUPGHOME
else
  ok "gpg/gpgv not installed; signature cases skipped"
fi

echo "case 5i: a checksums file is read only after its Sigstore bundle verifies as the vendor"
t=$(new_tree fivei); cp -a "$t" "$work/fivei.snap"
tr_url() { printf '%s' "$G/aquasecurity/trivy/releases/download/v$1/trivy_$1_checksums.txt"; }
for v in 0.77.0 0.77.1 0.77.2 0.77.3 0.77.4; do
  printf '%s  trivy_%s_Linux-64bit.tar.gz\n%s  trivy_%s_Linux-ARM64.tar.gz\n' "$(fake "t-$v-a")" "$v" "$(fake "t-$v-b")" "$v" > "$fx/trivy-$v.txt"
  serve "$(tr_url "$v")" "trivy-$v.txt"
  gh_release aquasecurity/trivy "v$v" "$OLD"
done
# 0.77.0: no bundle published.
serve "$(tr_url 0.77.0).sigstore.json" @404
# 0.77.1: a bundle over different bytes -- the checksums file was swapped after signing.
printf 'something else\n' > "$fx/trivy-other.txt"
sign_sigstore "$(tr_url 0.77.1)" trivy-other.txt "${TRIVY_ID}0.77.1"
cp "$fx/trivy-other.txt.sigstore.json" "$fx/trivy-0.77.1.txt.sigstore.json"
# 0.77.2: a genuine-looking bundle, but from a fork's copy of the release workflow.
sign_sigstore "$(tr_url 0.77.2)" trivy-0.77.2.txt "$G/attacker/trivy/.github/workflows/reusable-release.yaml@refs/tags/v0.77.2"
# 0.77.3: trivy's own workflow, but the run for another tag.
sign_sigstore "$(tr_url 0.77.3)" trivy-0.77.3.txt "${TRIVY_ID}0.77.2"
# 0.77.4: trivy's workflow at its own tag, but a token from another issuer.
sign_sigstore "$(tr_url 0.77.4)" trivy-0.77.4.txt "${TRIVY_ID}0.77.4" https://accounts.google.com
for c in "0.77.0:no bundle" "0.77.1:a bundle over other bytes" "0.77.2:another repository's identity" \
         "0.77.3:the release run for another tag" "0.77.4:another OIDC issuer"; do
  rc=0; "$bump" --root "$t" --unit trivy --to "${c%%:*}" --quiet --format json > "$work/r5i.json" 2> "$work/r5i.err" || rc=$?
  check "${c#*:}: exit 1, error" [ "$rc:$(field "$work/r5i.json" trivy status)" = "1:error" ]
  check "  blamed on the signature" bash -c "jq -r '.[0].error' '$work/r5i.json' | grep -q 'vendor signature on .* does not verify'"
done
check "  none of them edited anything" [ -z "$(changed_files "$t" "$work/fivei.snap")" ]
# And the good one, so the failures above are the signature and nothing else.
sign_sigstore "$(tr_url 0.77.3)" trivy-0.77.3.txt "${TRIVY_ID}0.77.3"
rc=0; "$bump" --root "$t" --unit trivy --to 0.77.3 --quiet --format json > "$work/r5i.json" 2>/dev/null || rc=$?
check "the right identity at the right tag: exit 0, bumped, auto" [ "$rc:$(field "$work/r5i.json" trivy status):$(field "$work/r5i.json" trivy class)" = "0:bumped:auto" ]
expect_pin "$t" ci-security/Dockerfile.ci TRIVY_SHA256_AMD64 "$(fake t-0.77.3-a)"
# The table carries the same check for every signed unit: syft's bundle is
# checked against anchore's identity, not trivy's.
printf '%s  syft_2.0.1_linux_amd64.tar.gz\n%s  syft_2.0.1_linux_arm64.tar.gz\n' "$(fake s201a)" "$(fake s201b)" > "$fx/syft-201.txt"
serve "$G/anchore/syft/releases/download/v2.0.1/syft_2.0.1_checksums.txt" syft-201.txt
sign_sigstore "$G/anchore/syft/releases/download/v2.0.1/syft_2.0.1_checksums.txt" syft-201.txt "${TRIVY_ID}2.0.1"
gh_release anchore/syft v2.0.1 "$OLD"
rc=0; "$bump" --root "$t" --unit syft --to 2.0.1 --quiet --format json > "$work/r5u.json" 2>/dev/null || rc=$?
check "syft signed as trivy: exit 1, error" [ "$rc:$(field "$work/r5u.json" syft status)" = "1:error" ]

echo "case 5k: osv-scanner -- each pinned digest must be a subject of its SLSA provenance"
t=$(new_tree fivek); cp -a "$t" "$work/fivek.snap"
SLSA_ID="$G/slsa-framework/slsa-github-generator/.github/workflows/generator_generic_slsa3.yml@refs/tags/v2.1.0"
osv_dl=$G/google/osv-scanner/releases/download
for v in 2.7.0 2.7.1 2.7.2 2.7.3 2.7.4 2.7.5 2.7.6; do
  printf '%s  osv-scanner_darwin_arm64\n%s  osv-scanner_linux_amd64\n%s  osv-scanner_linux_arm64\n' \
    "$(fake "osv-$v-d")" "$(fake "osv-$v-a")" "$(fake "osv-$v-r")" > "$fx/osv-$v.txt"
  serve "$osv_dl/v$v/osv-scanner_SHA256SUMS" "osv-$v.txt"
  gh_release google/osv-scanner "v$v" "$OLD"
done
osv_bundle() { # VERSION IDENTITY REPO REF DIGEST...
  local v="$1" id="$2" repo="$3" ref="$4"; shift 4
  fake_attestation "osv-$v.intoto.jsonl" slsaprovenance "$id" "$repo" "$ref" "$GHA" "$@"
  serve "$osv_dl/v$v/multiple.intoto.jsonl" "osv-$v.intoto.jsonl"
}
osv_bundle 2.7.1 "${SLSA_ID%v2.1.0}v2.2.0" google/osv-scanner refs/tags/v2.7.1 "$(fake osv-2.7.1-a)"
osv_bundle 2.7.2 "$SLSA_ID" attacker/osv-scanner refs/tags/v2.7.2 "$(fake osv-2.7.2-a)"
osv_bundle 2.7.3 "$SLSA_ID" google/osv-scanner refs/tags/v2.7.2 "$(fake osv-2.7.3-a)"
serve "$osv_dl/v2.7.4/multiple.intoto.jsonl" @404
osv_bundle 2.7.5 "$SLSA_ID" google/osv-scanner refs/tags/v2.7.5 "$(fake osv-2.7.5-d)" "$(fake osv-2.7.5-r)"
fake_attestation osv-2.7.6.intoto.jsonl slsaprovenance1 "$SLSA_ID" google/osv-scanner refs/tags/v2.7.6 "$GHA" "$(fake osv-2.7.6-a)"
serve "$osv_dl/v2.7.6/multiple.intoto.jsonl" osv-2.7.6.intoto.jsonl
# expect_fail UNIT VERSION WHAT LOG-MESSAGE -- the bump fails the unit (exit
# 1, an error row) and its log says why.
expect_fail() {
  rc=0; "$bump" --root "$t" --unit "$1" --to "$2" --quiet --format json > "$work/ef.json" 2> "$work/ef.err" || rc=$?
  check "$3: exit 1, error" [ "$rc:$(field "$work/ef.json" "$1" status)" = "1:error" ]
  check "  because: $4" grep -qF -- "$4" "$work/ef.err"
}
expect_fail osv-scanner 2.7.1 "provenance from another generator release" "no matching CertificateIdentity found"
expect_fail osv-scanner 2.7.2 "the generator run for another repository" 'expected GithubWorkflowRepository to be "google/osv-scanner"'
expect_fail osv-scanner 2.7.3 "the generator run for another tag" 'expected GithubWorkflowRef to be "refs/tags/v2.7.3"'
expect_fail osv-scanner 2.7.4 "no provenance published" "no provenance at $osv_dl/v2.7.4/multiple.intoto.jsonl"
expect_fail osv-scanner 2.7.5 "a pinned digest that is not among the subjects" "does not match any digest in statement"
expect_fail osv-scanner 2.7.6 "SLSA v1 provenance, not the v0.2 pinned" "invalid predicate type"
check "  and the error row blames the attestation" \
  bash -c "jq -r '.[0].error' '$work/ef.json' | grep -q 'vendor attestation for osv-scanner_linux_amd64 .* does not verify'"
check "  none of them edited anything" [ -z "$(changed_files "$t" "$work/fivek.snap")" ]
osv_bundle 2.7.0 "$SLSA_ID" google/osv-scanner refs/tags/v2.7.0 "$(fake osv-2.7.0-d)" "$(fake osv-2.7.0-a)" "$(fake osv-2.7.0-r)"
: > "$FAKE_COSIGN_LOG"
rc=0; "$bump" --root "$t" --unit osv-scanner --to 2.7.0 --quiet --format json > "$work/r5w.json" 2>/dev/null || rc=$?
check "the generator at v2.1.0, for google/osv-scanner at the tag: exit 0, bumped, auto" \
  [ "$rc:$(field "$work/r5w.json" osv-scanner status):$(field "$work/r5w.json" osv-scanner class)" = "0:bumped:auto" ]
expect_pin "$t" .github/tool-pins.env OSV_SCANNER_SHA256 "$(fake osv-2.7.0-a)"
check "  cosign bound the repository, the tag and the trigger, not just the shared generator identity" \
  grep -qF -- "--type slsaprovenance --certificate-identity $SLSA_ID --certificate-oidc-issuer $GHA --certificate-github-workflow-repository google/osv-scanner --certificate-github-workflow-ref refs/tags/v2.7.0 --certificate-github-workflow-trigger push --digest $(fake osv-2.7.0-a) --digestAlg sha256" "$FAKE_COSIGN_LOG"
check "  the provenance bundle is listed as an integrity source" \
  bash -c "jq -e '.[0].integrity_urls | index(\"$osv_dl/v2.7.0/multiple.intoto.jsonl\")' '$work/r5w.json' >/dev/null"

echo "case 5l: hadolint -- every pinned digest needs a GitHub attestation that verifies"
t=$(new_tree fivel); cp -a "$t" "$work/fivel.snap"
hl_dl=$G/hadolint/hadolint/releases/download
hl_api=https://api.github.com/repos/hadolint/hadolint/attestations
hl_d() { # VERSION -> its four digests, one per line
  local a; for a in linux-arm64 linux-x86_64 macos-arm64 macos-x86_64; do fake "hl-$1-$a"; printf '\n'; done
}
for v in 2.16.0 2.16.1 2.16.2 2.16.3 2.16.4 2.16.5 2.16.6 2.16.7 2.16.8 2.16.9; do
  for a in linux-arm64 linux-x86_64 macos-arm64 macos-x86_64; do printf '%s *hadolint-%s\n' "$(fake "hl-$v-$a")" "$a"; done > "$fx/hl-$v.txt"
  serve "$hl_dl/v$v/checksums.sha256" "hl-$v.txt"
  gh_release hadolint/hadolint "v$v" "$OLD"
done
# hl_bundle VERSION IDENTITY REPO [DIGEST...] -- a bundle over the version's
# four digests (or those given), as IDENTITY from REPO.
hl_bundle() {
  local v="$1" id="$2" repo="$3"; shift 3
  # shellcheck disable=SC2046  # one digest per word
  [ $# -gt 0 ] || set -- $(hl_d "$v")
  fake_attestation "hl-$v.att" slsaprovenance1 "$id" "$repo" refs/heads/master "$GHA" "$@"
}
# 2.16.1: the tag's run, not master's -- another identity.
hl_bundle 2.16.1 "${HL_ID%refs/heads/master}refs/tags/v2.16.1" hadolint/hadolint
# shellcheck disable=SC2046
gh_attest hadolint/hadolint hl-2.16.1.att $(hl_d 2.16.1)
# 2.16.2: hadolint's identity, but a certificate from another repository.
hl_bundle 2.16.2 "$HL_ID" attacker/hadolint
# shellcheck disable=SC2046
gh_attest hadolint/hadolint hl-2.16.2.att $(hl_d 2.16.2)
# 2.16.3: three digests attested, the fourth unknown to the API.
hl_bundle 2.16.3 "$HL_ID" hadolint/hadolint
# shellcheck disable=SC2046
gh_attest hadolint/hadolint hl-2.16.3.att $(hl_d 2.16.3 | head -3)
serve "$hl_api/sha256:$(hl_d 2.16.3 | tail -1)?per_page=100" @404
# 2.16.4: the API answers, with an empty list.
echo '{"attestations":[]}' > "$fx/att-empty.json"
for d in $(hl_d 2.16.4); do serve "$hl_api/sha256:$d?per_page=100" att-empty.json; done
# 2.16.5: one bundle served for all four digests, but its subjects lack one.
# shellcheck disable=SC2046
hl_bundle 2.16.5 "$HL_ID" hadolint/hadolint $(hl_d 2.16.5 | head -3)
# shellcheck disable=SC2046
gh_attest hadolint/hadolint hl-2.16.5.att $(hl_d 2.16.5)
# 2.16.6: no inline bundle, and its bundle_url 404s; 2.16.7: neither at all.
for v in 2.16.6 2.16.7; do
  for d in $(hl_d "$v"); do
    if [ "$v" = 2.16.6 ]; then u="https://blob.example/$d"; serve "$u" @404; else u=""; fi
    jq -nc --arg u "$u" '{attestations: [{repository_id: 1, bundle: null, bundle_url: (if $u == "" then null else $u end)}]}' > "$fx/att-$v-$d.json"
    serve "$hl_api/sha256:$d?per_page=100" "att-$v-$d.json"
  done
done
expect_fail hadolint 2.16.1 "another workflow identity" "no matching CertificateIdentity found"
expect_fail hadolint 2.16.2 "another repository" 'expected GithubWorkflowRepository to be "hadolint/hadolint"'
expect_fail hadolint 2.16.3 "one digest the API does not know" "no GitHub attestation listed for sha256:$(hl_d 2.16.3 | tail -1)"
expect_fail hadolint 2.16.4 "an empty attestations list" "lists no attestation for sha256:"
expect_fail hadolint 2.16.5 "a digest that is not among the subjects" "does not match any digest in statement"
expect_fail hadolint 2.16.6 "a bundle_url that 404s" "could not fetch https://blob.example/"
expect_fail hadolint 2.16.7 "an attestation with no bundle" "none of the 1 attestation(s)"
check "  none of them edited anything" [ -z "$(changed_files "$t" "$work/fivel.snap")" ]
# The per-run verdict cache must be keyed by the digest itself: a short hash
# such as cksum (CRC32) lets a crafted digest collide with a verified one.
check "the digest verdict cache is keyed by the verbatim digest" \
  bash -c "grep -qx '  marker=\"\$tmp/digest.\$(sha256_of \"\$tmp/digest.key\").\$sum\"' '$bump' && ! grep -nE '\| *cksum' '$bump'"
# 2.16.0: each digest lists an SBOM attestation first, then the provenance.
hl_bundle 2.16.0 "$HL_ID" hadolint/hadolint
jq -c '.type = "spdxjson"' "$fx/hl-2.16.0.att" > "$fx/hl-2.16.0.sbom"
for d in $(hl_d 2.16.0); do
  jq -nc --slurpfile s "$fx/hl-2.16.0.sbom" --slurpfile p "$fx/hl-2.16.0.att" \
    '{attestations: [{repository_id: 1, bundle: $s[0]}, {repository_id: 1, bundle: $p[0]}]}' > "$fx/att-2.16.0-$d.json"
  serve "$hl_api/sha256:$d?per_page=100" "att-2.16.0-$d.json"
done
rc=0; "$bump" --root "$t" --unit hadolint --to 2.16.0 --quiet --format json > "$work/r5x.json" 2>/dev/null || rc=$?
check "release.yml on master, from hadolint/hadolint, behind another attestation: exit 0, bumped, auto" \
  [ "$rc:$(field "$work/r5x.json" hadolint status):$(field "$work/r5x.json" hadolint class)" = "0:bumped:auto" ]
expect_pin "$t" scripts/lint.sh HADOLINT_SHA256_MACOS_X86_64 "$(fake hl-2.16.0-macos-x86_64)"
check "  the reason says the attestations verified" \
  bash -c "jq -r '.[0].reason' '$work/r5x.json' | grep -q 'verified against the vendor.s GitHub artifact attestation'"
# 2.16.8: the bundles only behind bundle_url, served plain; 2.16.9 snappy-compressed.
hl_bundle 2.16.8 "$HL_ID" hadolint/hadolint
for d in $(hl_d 2.16.8); do
  serve "https://blob.example/plain/$d" hl-2.16.8.att
  jq -nc --arg u "https://blob.example/plain/$d" '{attestations: [{repository_id: 1, bundle_url: $u}]}' > "$fx/att-2.16.8-$d.json"
  serve "$hl_api/sha256:$d?per_page=100" "att-2.16.8-$d.json"
done
rc=0; "$bump" --root "$t" --unit hadolint --to 2.16.8 --quiet --format json > "$work/r5x.json" 2>/dev/null || rc=$?
check "a bundle fetched from its bundle_url: exit 0, bumped" [ "$rc:$(field "$work/r5x.json" hadolint status)" = "0:bumped" ]
if command -v python3 >/dev/null; then
  hl_bundle 2.16.9 "$HL_ID" hadolint/hadolint
  # A snappy block: the length, one literal of the bundle and a space, then
  # a copy of that space seven times -- both kinds of element the decoder reads.
  python3 -I -c '
import sys
d = open(sys.argv[1], "rb").read().rstrip(b"\n") + b" "
n = len(d) + 7; v = bytearray()
while True:
    b = n & 0x7f; n >>= 7
    v.append(b | (0x80 if n else 0))
    if not n: break
l = len(d) - 1
lit = bytes([l << 2]) if l < 60 else (bytes([61 << 2]) + l.to_bytes(2, "little"))
sys.stdout.buffer.write(bytes(v) + lit + d + bytes([1 | (3 << 2), 1]))
' "$fx/hl-2.16.9.att" > "$fx/hl-2.16.9.snappy"
  for d in $(hl_d 2.16.9); do
    serve "https://blob.example/snappy/$d" hl-2.16.9.snappy
    jq -nc --arg u "https://blob.example/snappy/$d" '{attestations: [{repository_id: 1, bundle: null, bundle_url: $u}]}' > "$fx/att-2.16.9-$d.json"
    serve "$hl_api/sha256:$d?per_page=100" "att-2.16.9-$d.json"
  done
  rc=0; "$bump" --root "$t" --unit hadolint --to 2.16.9 --quiet --format json > "$work/r5x.json" 2>/dev/null || rc=$?
  check "a snappy-compressed bundle from its bundle_url: exit 0, bumped" [ "$rc:$(field "$work/r5x.json" hadolint status)" = "0:bumped" ]
else
  ok "python3 not installed; snappy bundle case skipped"
fi

echo "case 5l2: actionlint -- the same check, as release.yaml at the release's own tag"
t=$(new_tree fivel2)
al_dl=$G/rhysd/actionlint/releases/download
for v in 1.7.13 1.7.14; do
  for a in darwin_amd64 darwin_arm64 linux_amd64 linux_arm64; do
    printf '%s  actionlint_%s_%s.tar.gz\n' "$(fake "al-$v-$a")" "$v" "$a"
  done > "$fx/al-$v.txt"
  serve "$al_dl/v$v/actionlint_${v}_checksums.txt" "al-$v.txt"
  gh_release rhysd/actionlint "v$v" "$OLD"
  # 1.7.14's attestations are 1.7.13's release run.
  case "$v" in 1.7.14) tag=1.7.13 ;; *) tag=$v ;; esac
  fake_attestation "al-$v.att" slsaprovenance1 "$G/rhysd/actionlint/.github/workflows/release.yaml@refs/tags/v$tag" \
    rhysd/actionlint "refs/tags/v$tag" "$GHA" \
    "$(fake "al-$v-darwin_amd64")" "$(fake "al-$v-darwin_arm64")" "$(fake "al-$v-linux_amd64")" "$(fake "al-$v-linux_arm64")"
  gh_attest rhysd/actionlint "al-$v.att" \
    "$(fake "al-$v-darwin_amd64")" "$(fake "al-$v-darwin_arm64")" "$(fake "al-$v-linux_amd64")" "$(fake "al-$v-linux_arm64")"
done
expect_fail actionlint 1.7.14 "attested by another tag's release run" "no matching CertificateIdentity found"
rc=0; "$bump" --root "$t" --unit actionlint --to 1.7.13 --quiet --format json > "$work/r5y.json" 2>/dev/null || rc=$?
check "attested by its own tag's run: exit 0, bumped, auto" \
  [ "$rc:$(field "$work/r5y.json" actionlint status):$(field "$work/r5y.json" actionlint class)" = "0:bumped:auto" ]
expect_pin "$t" scripts/lint.sh ACTIONLINT_SHA256_LINUX_ARM64 "$(fake al-1.7.13-linux_arm64)"

echo "case 5m: kubectl -- each binary's signature verifies, and the binary hashes to the sum pinned"
t=$(new_tree fivem); cp -a "$t" "$work/fivem.snap"
k8s_sums() { # VERSION AMD64-SUM ARM64-SUM
  printf '%s' "$2" > "$fx/k8s-$1-amd64.sha256"; printf '%s\n' "$3" > "$fx/k8s-$1-arm64.sha256"
  serve "https://dl.k8s.io/release/v$1/bin/linux/amd64/kubectl.sha256" "k8s-$1-amd64.sha256"
  serve "https://dl.k8s.io/release/v$1/bin/linux/arm64/kubectl.sha256" "k8s-$1-arm64.sha256"
  gh_release kubernetes/kubernetes "v$1" "$OLD"
}
GOOG=https://accounts.google.com
# 1.39.0: the real thing; arm64's certificate as plain PEM, amd64's base64-wrapped.
k8s_signed 1.39.0 amd64 k-1.39.0-a "$K8S_ID" "$GOOG"; k8s_signed 1.39.0 arm64 k-1.39.0-r "$K8S_ID" "$GOOG" plain
k8s_sums 1.39.0 "$(fake k-1.39.0-a)" "$(fake k-1.39.0-r)"
# 1.39.1: arm64 signed by another service account.
k8s_signed 1.39.1 amd64 k-1.39.1-a "$K8S_ID" "$GOOG"; k8s_signed 1.39.1 arm64 k-1.39.1-r attacker@evil-proj.iam.gserviceaccount.com "$GOOG"
k8s_sums 1.39.1 "$(fake k-1.39.1-a)" "$(fake k-1.39.1-r)"
# 1.39.2: the right account name, through another OIDC issuer.
k8s_signed 1.39.2 amd64 k-1.39.2-a "$K8S_ID" "$GHA"; k8s_signed 1.39.2 arm64 k-1.39.2-r "$K8S_ID" "$GOOG"
k8s_sums 1.39.2 "$(fake k-1.39.2-a)" "$(fake k-1.39.2-r)"
# 1.39.3: no .sig; 1.39.4: a .cert that is not a certificate. (The first
# fixture listed for a URL answers it, so these go before k8s_signed's.)
serve "https://dl.k8s.io/release/v1.39.3/bin/linux/arm64/kubectl.sig" @404
printf 'hello\n' > "$fx/not-a-cert"
serve "https://dl.k8s.io/release/v1.39.4/bin/linux/arm64/kubectl.cert" not-a-cert
k8s_signed 1.39.3 amd64 k-1.39.3-a "$K8S_ID" "$GOOG"; k8s_signed 1.39.3 arm64 k-1.39.3-r "$K8S_ID" "$GOOG"
k8s_sums 1.39.3 "$(fake k-1.39.3-a)" "$(fake k-1.39.3-r)"
k8s_signed 1.39.4 amd64 k-1.39.4-a "$K8S_ID" "$GOOG"; k8s_signed 1.39.4 arm64 k-1.39.4-r "$K8S_ID" "$GOOG"
k8s_sums 1.39.4 "$(fake k-1.39.4-a)" "$(fake k-1.39.4-r)"
# 1.39.5: a validly signed binary, but the .sha256 names another digest.
k8s_signed 1.39.5 amd64 k-1.39.5-a "$K8S_ID" "$GOOG"; k8s_signed 1.39.5 arm64 k-1.39.5-r "$K8S_ID" "$GOOG"
k8s_sums 1.39.5 "$(fake k-1.39.5-a)" "$(fake k-1.39.5-other)"
# 1.39.6: a signature over other bytes than the binary served.
k8s_signed 1.39.6 amd64 k-1.39.6-a "$K8S_ID" "$GOOG"; k8s_signed 1.39.6 arm64 k-1.39.6-r "$K8S_ID" "$GOOG"
k8s_sums 1.39.6 "$(fake k-1.39.6-a)" "$(fake k-1.39.6-r)"
fake k-1.39.6-swapped > "$fx/k8s-1.39.6-arm64.sig"
expect_fail kubectl 1.39.1 "a binary signed by another account" "no matching CertificateIdentity found"
expect_fail kubectl 1.39.2 "another OIDC issuer" "no matching CertificateIdentity found"
expect_fail kubectl 1.39.3 "no .sig" "no signature at https://dl.k8s.io/release/v1.39.3/bin/linux/arm64/kubectl.sig"
expect_fail kubectl 1.39.4 "a .cert that is not a certificate" "kubectl.cert is not a PEM certificate, plain or base64-wrapped"
expect_fail kubectl 1.39.5 "a verified binary whose sha256 is not the one pinned" \
  "verifies as $K8S_ID, but its sha256 is $(fake k-1.39.5-r), not the $(fake k-1.39.5-other) the unit would pin"
expect_fail kubectl 1.39.6 "a signature over other bytes" "failed to verify signature"
check "  none of them edited anything" [ -z "$(changed_files "$t" "$work/fivem.snap")" ]
: > "$FAKE_COSIGN_LOG"
rc=0; "$bump" --root "$t" --unit kubectl --to 1.39.0 --quiet --format json > "$work/r5z.json" 2>/dev/null || rc=$?
check "signed by krel-staging through Google: exit 0, bumped, auto" \
  [ "$rc:$(field "$work/r5z.json" kubectl status):$(field "$work/r5z.json" kubectl class)" = "0:bumped:auto" ]
for f in ci-tools/Dockerfile.ci ci-cloud/Dockerfile.ci; do
  expect_pin "$t" "$f" KUBECTL_SHA256_AMD64 "$(fake k-1.39.0-a)"
  expect_pin "$t" "$f" KUBECTL_SHA256_ARM64 "$(fake k-1.39.0-r)"
done
check "  cosign got the decoded certificate, the identity and issuer, and no tlog bypass" \
  [ "$(grep -c -- "^verify-blob --signature [^ ]*\.sig --certificate [^ ]*\.pem --certificate-identity $K8S_ID --certificate-oidc-issuer $GOOG [^ ]*$" "$FAKE_COSIGN_LOG")" -eq 2 ]
check "  the .sig and .cert files are listed as integrity sources" \
  [ "$(jq -r '.[0].integrity_urls | map(select(endswith("/kubectl.sig") or endswith("/kubectl.cert"))) | length' "$work/r5z.json")" -eq 4 ]

echo "case 5j: --check -- a signed unit must have a signature row for every file it reads"
t=$(new_tree fivej); mkdir -p "$t/scripts/keys"; cp -p "$here"/keys/*.asc "$t/scripts/keys/"
cp -p "$bump" "$t/scripts/bp.sh"
check "  (the unmodified tables pass in this tree)" "$t/scripts/bp.sh" --root "$t" --check --quiet
grep -v '^awscli .*aarch64-{v}\.zip\.sig' "$bump" > "$t/scripts/bp.sh"
check "  (one awscli row was removed)" [ "$(grep -c '^awscli .*\.sig ' "$t/scripts/bp.sh")" -eq 1 ]
rc=0; "$t/scripts/bp.sh" --root "$t" --check > /dev/null 2> "$work/c5j.err" || rc=$?
check "an unsigned file beside a signed one fails --check" [ "$rc" -eq 1 ]
check "  and names it" grep -q 'awscli is signed, but https://awscli.amazonaws.com/awscli-exe-linux-aarch64-{v}.zip has no SIGS row' "$work/c5j.err"
sed 's|reusable-release.yaml@refs/tags/v{v} |reusable-release.yaml@.* |' "$bump" > "$t/scripts/bp.sh"
rc=0; "$t/scripts/bp.sh" --root "$t" --check > /dev/null 2> "$work/c5j.err" || rc=$?
check "an identity that is a pattern, not exact, fails --check" [ "$rc" -eq 1 ]
sed 's|reusable-release.yaml@refs/tags/v{v} |reusable-release.yaml@refs/tags/v.* |' "$bump" > "$t/scripts/bp.sh"
rc=0; "$t/scripts/bp.sh" --root "$t" --check > /dev/null 2> "$work/c5j.err" || rc=$?
check "a pattern inside the ref fails --check" [ "$rc" -eq 1 ]
check "  and names the pattern character" grep -q 'contains a pattern character' "$work/c5j.err"
# bad_tables WHAT EXPECTED-MESSAGE SED-SCRIPT -- the tables with that edit fail --check, saying so.
bad_tables() {
  sed "$3" "$bump" > "$t/scripts/bp.sh"
  if cmp -s "$bump" "$t/scripts/bp.sh"; then bad "$1: (the edit did not apply)"; return; fi
  rc=0; "$t/scripts/bp.sh" --root "$t" --check > /dev/null 2> "$work/c5j.err" || rc=$?
  check "$1 fails --check" [ "$rc" -eq 1 ]
  check "  and says '$2'" grep -qF -- "$2" "$work/c5j.err"
}
bad_tables "a ghattest identity that is a pattern" "contains a pattern character" \
  's|release.yml@refs/heads/master |release.yml@refs/heads/.* |'
bad_tables "a ghattest repository binding that is not the API's" "is not the attestations API of hadolint/other" \
  's/| hadolint\/hadolint$/| hadolint\/other/'
# shellcheck disable=SC2016  # $GH is the table's own text, not this shell's
bad_tables "a ghattest identity outside the bound repository" "is not a workflow of composer/composer" \
  's|\$GH/composer/composer/.github/workflows/release.yml@|$GH/attacker/composer/.github/workflows/release.yml@|'
bad_tables "a ghattest row with Google as the issuer" "is not the issuer this method takes" \
  '/^actionlint .* ghattest /s/| https:\/\/token.actions.githubusercontent.com |/| https:\/\/accounts.google.com |/'
bad_tables "an slsa row with no repository and ref binding" "is not an exact owner/repo@refs/... binding" \
  's/ | google\/osv-scanner@refs\/tags\/v{v}$//'
bad_tables "an slsa row bound to a repository but no ref" "is not an exact owner/repo@refs/... binding" \
  's/| google\/osv-scanner@refs\/tags\/v{v}$/| google\/osv-scanner/'
bad_tables "an attested unit whose download has no digest row" "composer is attested, but" \
  '/^composer .* ghattest /d'
# The bot's own limit: its pushes cannot change .github/workflows/. A pin
# moved back into a workflow, as osv-scanner's and gitleaks's once were, is
# refused for each kind of row, even with the pin line in place there.
mkdir -p "$t/.github/workflows"
printf 'jobs:\n  a:\n    steps:\n      - env:\n          OSV_SCANNER_VERSION: 2.6.0\n          OSV_SCANNER_SHA256: %s\n' \
  "$(fake osv-wf)" > "$t/.github/workflows/build-image.yml"
bad_tables "a version pin under .github/workflows/" "cannot push a change to .github/workflows/" \
  's#^osv-scanner | osv-scanner \( *\)| .github/tool-pins.env:OSV_SCANNER_VERSION #osv-scanner | osv-scanner \1| .github/workflows/build-image.yml:OSV_SCANNER_VERSION #'
check "  and names the pin" grep -qF '.github/workflows/build-image.yml:OSV_SCANNER_VERSION' "$work/c5j.err"
bad_tables "a checksum pin under .github/workflows/" "cannot push a change to .github/workflows/" \
  's#^osv-scanner | .github/tool-pins.env:OSV_SCANNER_SHA256 #osv-scanner | .github/workflows/build-image.yml:OSV_SCANNER_SHA256 #'
check "  and names the pin" grep -qF 'checksum .github/workflows/build-image.yml:OSV_SCANNER_SHA256' "$work/c5j.err"
rm -rf "$t/.github/workflows"
bad_tables "a kubectl row signed as a pattern" "is not an exact workflow or service-account identity" \
  '/^kubectl .*arm64.* sigcert /s/krel-staging@/.*@/'
bad_tables "a kubectl arch with no signature row" "kubectl is signed, but https://dl.k8s.io/release/v{v}/bin/linux/arm64/kubectl.sha256 has no SIGS row" \
  '/^kubectl .*arm64.* sigcert /d'
bad_tables "an apt InRelease with no signature row" \
  "docker reads https://download.docker.com/linux/debian/dists/trixie/InRelease, which has no inline gpg SIGS row" \
  '/^docker .*InRelease | - | gpg /d'
bad_tables "an apt InRelease given a detached signature" "is an InRelease, signed inline, but the row names a detached" \
  's#InRelease | - | gpg #InRelease | https://download.docker.com/linux/debian/dists/trixie/Release.gpg | gpg #'
bad_tables "an inline signature on a file that is not an InRelease" "an inline signature ('-') is only for an APT row's InRelease" \
  's#| https://releases.hashicorp.com/terraform/{v}/terraform_{v}_SHA256SUMS.sig | gpg #| - | gpg #'
bad_tables "an APT row that does not read arm64" "APT row for docker does not read arm64" \
  's/| docker-ce-cli | amd64 arm64$/| docker-ce-cli | amd64/'
bad_tables "an APT row for an architecture the images are not built for" "'armhf' is not an architecture the images are built for" \
  's/| docker-ce-cli | amd64 arm64$/| docker-ce-cli | amd64 arm64 armhf/'
bad_tables "an APT row over plain http" "is not an https repository URL" \
  's#DOCKER_CLI_VERSION | https://download.docker.com/linux/debian |#DOCKER_CLI_VERSION | http://download.docker.com/linux/debian |#'
bad_tables "an apt unit whose version pin no APT row writes" "is a version pin of an apt unit, but no APT row writes it" \
  's#| ci-tools/Dockerfile.ci:DOCKER_CLI_VERSION | apt |#| ci-tools/Dockerfile.ci:DOCKER_CLI_VERSION ci-tools/Dockerfile.ci:AWSCLI_VERSION | apt |#'
bad_tables "an APT row for a unit that is not apt" "APT row for docker, which is not an apt unit" \
  's#| ci-tools/Dockerfile.ci:DOCKER_CLI_VERSION | apt |#| ci-tools/Dockerfile.ci:DOCKER_CLI_VERSION | sums |#'
bad_tables "a key refreshed over plain http" "KEYS row for hashicorp.asc: 'http://www.hashicorp.com/.well-known/pgp-key.txt' is not an https URL" \
  's#| https://www.hashicorp.com/.well-known/pgp-key.txt | armor$#| http://www.hashicorp.com/.well-known/pgp-key.txt | armor#'
bad_tables "a gpg key with no KEYS row" "SIGS row for docker: docker.asc has no KEYS row with the fingerprint 9DC858229FC7DD38854AE2D88D81803C0EBFCD88" \
  '/^docker.asc  *| /d'
bad_tables "  (and the key file, too)" "scripts/keys/docker.asc has no KEYS row (a refresh URL, or '-' for none)" \
  '/^docker.asc  *| /d'
bad_tables "a KEYS row whose fingerprint is not the SIGS row's" "SIGS row for composer: composer.asc has no KEYS row with the fingerprint 161DFBE342889F01DDAC4E61CBB3D576F2A0946F" \
  's/^composer.asc  | 161DFBE342889F01DDAC4E61CBB3D576F2A0946F/composer.asc  | 0000000000000000000000000000000000000000/'
bad_tables "a KEYS row with no URL but a format" "KEYS row for composer.asc: no refresh URL, so its format must be '-', not 'armor'" \
  's/^\(composer.asc  | [0-9A-F]* | - | \)-$/\1armor/'
bad_tables "a KEYS row in an unknown format" "KEYS row for docker.asc: 'pem' is not a key format (armor or html)" \
  's#| https://download.docker.com/linux/debian/gpg | armor$#| https://download.docker.com/linux/debian/gpg | pem#'
if command -v gpg >/dev/null; then
  cp -p "$bump" "$t/scripts/bp.sh"
  cp -p "$t/scripts/keys/composer.asc" "$work/composer.asc.keep"
  cat "$here/keys/composer.asc" "$here/keys/docker.asc" > "$t/scripts/keys/composer.asc"
  rc=0; "$t/scripts/bp.sh" --root "$t" --check > /dev/null 2> "$work/c5j.err" || rc=$?
  check "a committed key file holding a second key fails --check" [ "$rc" -eq 1 ]
  check "  and says so" grep -qF "scripts/keys/composer.asc is not exactly one primary key, 161DFBE342889F01DDAC4E61CBB3D576F2A0946F (it holds: 161DFBE342889F01DDAC4E61CBB3D576F2A0946F 9DC858229FC7DD38854AE2D88D81803C0EBFCD88)" "$work/c5j.err"
  cp -p "$here/keys/docker.asc" "$t/scripts/keys/composer.asc"
  rc=0; "$t/scripts/bp.sh" --root "$t" --check > /dev/null 2> "$work/c5j.err" || rc=$?
  check "a committed key file holding another key fails --check" [ "$rc" -eq 1 ]
  cp -p "$work/composer.asc.keep" "$t/scripts/keys/composer.asc"
else
  ok "gpg not installed; the key file --check cases skipped"
fi
cp -p "$bump" "$t/scripts/bp.sh"
force "$t/ci-tools/Dockerfile.ci" DOCKER_CLI_VERSION 29.9.0
rc=0; "$t/scripts/bp.sh" --root "$t" --check > /dev/null 2> "$work/c5j.err" || rc=$?
check "an apt pin that is a bare version, not the package's version string, fails --check" [ "$rc" -eq 1 ]
check "  and says so" grep -qF "is '29.9.0', not a Debian version string" "$work/c5j.err"
force "$t/ci-tools/Dockerfile.ci" DOCKER_CLI_VERSION '5:29.9.0-~debian.13~trixie'
rc=0; "$t/scripts/bp.sh" --root "$t" --check > /dev/null 2> "$work/c5j.err" || rc=$?
check "an apt pin whose revision is empty once its distro suffix is cut fails --check" [ "$rc" -eq 1 ]
check "  and says so" grep -qF "is '5:29.9.0-~debian.13~trixie', not a Debian version string of <upstream>-<revision>" "$work/c5j.err"

echo "case 5h: --check over the real tree"
check "every pin, checksum, tofu and signature row names exactly one line" "$bump" --check --quiet
check "the AWS key file is exactly the pinned key" \
  bash -c "GNUPGHOME=\$(mktemp -d) gpg --batch --show-keys --with-colons '$here/keys/aws-cli.asc' 2>/dev/null | awk -F: '\$1 == \"fpr\" { print \$10 }' | grep -qx FB5DB77FD5C118B80511ADA8A6310ACC4672475C"
check "the HashiCorp key file's primary key is exactly the pinned key" \
  bash -c "GNUPGHOME=\$(mktemp -d) gpg --batch --show-keys --with-colons '$here/keys/hashicorp.asc' 2>/dev/null | awk -F: '\$1 == \"pub\" { p = 1; next } p && \$1 == \"fpr\" { print \$10; p = 0 }' | grep -qx C874011F0AB405110D02105534365D9472D7468F"
check "the Docker key file holds exactly one primary key, the pinned one" \
  bash -c "GNUPGHOME=\$(mktemp -d) gpg --batch --show-keys --with-colons '$here/keys/docker.asc' 2>/dev/null | awk -F: '\$1 == \"pub\" { p = 1; next } p && \$1 == \"fpr\" { print \$10; p = 0 }' | { read -r a && [ \"\$a\" = 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 ] && ! read -r _; }"
check "  and the Dockerfile pins the same fingerprint" \
  grep -qx 'ARG DOCKER_KEY_FINGERPRINT=9DC858229FC7DD38854AE2D88D81803C0EBFCD88' "$repo/ci-tools/Dockerfile.ci"
check "  as does the InRelease signature row" grep -qE '^docker +\| https://download.docker.com/linux/debian/dists/trixie/InRelease \| - \| gpg \| docker.asc \| 9DC858229FC7DD38854AE2D88D81803C0EBFCD88$' "$bump"
check "  and the bump reads the suite and component the Dockerfile installs from" \
  bash -c "grep -qF 'https://download.docker.com/linux/debian trixie stable\" \\' '$repo/ci-tools/Dockerfile.ci' && grep -qE '^docker +\| ci-tools/Dockerfile.ci:DOCKER_CLI_VERSION \| https://download.docker.com/linux/debian \| trixie \| stable \| docker-ce-cli \| amd64 arm64$' '$bump'"

# --- scripts/pin-bump-prs.sh ---------------------------------------------------
# Real git against a local bare repository as origin, so pushes, leases and
# the foreign-commit check run for real. The read-only gh queries are answered
# from PIN_BUMP_GH_STUB; every write goes to a fake gh on PATH that logs it
# (and fails the calls a case says should fail). No DRY_RUN: a dry run prints
# the writes instead of making them, so it could not show a write failing.
prs="$here/pin-bump-prs.sh"
BOT='41898282+github-actions[bot]@users.noreply.github.com'
# A run's token mode comes from the workflow, never from the caller's shell.
unset GH_TOKEN GH_TOKEN_IS_APP GH_WORKFLOW_TOKEN
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
# The fake: log the call, keep any --body-file, refuse what FAKE_GH_FAIL
# matches, answer `pr create` with a URL, and run FAKE_GH_HOOK once.
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
# And which token each call carried, as "<first two words>|<GH_TOKEN>".
printf '%s|%s\n' "$1 $2" "${GH_TOKEN:-}" >> "$FAKE_GH_LOG.tok"
prev=""
for a in "$@"; do [ "$prev" = --body-file ] && cp "$a" "$FAKE_GH_LOG.body"; prev="$a"; done
if [ -n "${FAKE_GH_HOOK:-}" ] && [ ! -e "$FAKE_GH_LOG.hooked" ]; then
  : > "$FAKE_GH_LOG.hooked"; eval "$FAKE_GH_HOOK"
fi
if [ -n "${FAKE_GH_FAIL:-}" ] && printf '%s\n' "$*" | grep -qE "$FAKE_GH_FAIL"; then
  echo "gh (fake): refused: $*" >&2; exit 1
fi
if [ "$1 $2" = "pr create" ]; then
  echo "https://github.com/o/r/pull/$((100 + $(grep -c '^pr create' "$FAKE_GH_LOG")))"
fi
exit 0
EOF
chmod +x "$work/bin/gh"

# CI result red: present, so it must not be dispatched again.
CHECKS_ALL='{"total_count":4,"check_runs":[{"name":"CI result","conclusion":"failure"},
  {"name":"Repository secret scan","conclusion":"success"},{"name":"CodeQL (workflows)","conclusion":"success"},
  {"name":"Dependency review","conclusion":"success"}]}'
CHECKS_NONE='{"total_count":0,"check_runs":[]}'
# The pull_request runs of Build and Push and Security on a head (App mode):
# one still running and one with a ref suffix on its path, one red, none held.
RUNS_PR='{"workflow_runs":[
  {"event":"pull_request","path":".github/workflows/build-and-push.yml","status":"in_progress","conclusion":null},
  {"event":"pull_request","path":".github/workflows/security.yml@refs/pull/8/merge","status":"completed","conclusion":"failure"}]}'
# What a PR pushed with the workflow token has: runs of a dispatch, which the
# ruleset does not count. The API call filters them out; the script asks again.
RUNS_DISPATCHED='{"workflow_runs":[
  {"event":"workflow_dispatch","path":".github/workflows/build-and-push.yml","status":"completed","conclusion":"success"},
  {"event":"workflow_dispatch","path":".github/workflows/security.yml","status":"completed","conclusion":"success"}]}'

# scenario NAME -- fresh origin (main at the baseline pins), a clean clone to
# run in, a stub directory, and an empty gh log.
scenario() {
  local src
  d="$work/prs-$1"; rm -rf "$d"; mkdir -p "$d/stub"
  src=$(new_tree "prs-$1-src")
  git -C "$src" init -q -b main
  git -C "$src" add -A
  git -C "$src" -c user.name=base -c user.email=base@example.com commit -qm base
  git clone -q --bare "$src" "$d/origin.git"
  git clone -q "$d/origin.git" "$d/clone"
  origin="$d/origin.git"; stub="$d/stub"; log="$d/gh.log"; : > "$log"
  echo '[{"name":"needs-review"}]' > "$stub/labels.json"
}
# seed UNIT AUTHOR_EMAIL COMMITTER_EMAIL -- put pin-bump/UNIT on origin, one
# commit on main by those identities; prints its SHA.
seed() {
  local s="$d/seed-$1"
  rm -rf "$s"; git clone -q "$origin" "$s"
  echo "# seeded" >> "$s/ci-security/Dockerfile.ci"
  git -C "$s" add -A
  GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL="$2" GIT_COMMITTER_NAME=c GIT_COMMITTER_EMAIL="$3" \
    git -C "$s" commit -qm seed
  git -C "$s" push -q origin "HEAD:refs/heads/pin-bump/$1"
  git -C "$s" rev-parse HEAD
}
# seed_bump UNIT TO -- put pin-bump/UNIT on origin as the run itself would
# build it: the bump on main, one commit by the bot. Prints its SHA, and sets
# seed_fp to the digest of the values written, as the PR marker records it.
seed_bump() {
  local s="$d/seed-$1"
  rm -rf "$s"; git clone -q "$origin" "$s"
  "$bump" --root "$s" --unit "$1" --to "$2" --quiet --format json > "$d/seed-$1.json" 2>/dev/null
  seed_fp=$(jq -r '.[0].pins[]' "$d/seed-$1.json" | sha256sum | cut -c1-16)
  git -C "$s" add -u
  GIT_AUTHOR_NAME=bot GIT_AUTHOR_EMAIL="$BOT" GIT_COMMITTER_NAME=bot GIT_COMMITTER_EMAIL="$BOT" \
    git -C "$s" commit -qm "seed bump"
  git -C "$s" push -q origin "HEAD:refs/heads/pin-bump/$1"
  git -C "$s" rev-parse HEAD
}
# pr UNIT NUMBER STATE TO [CLASS [SEEN [FP]]] -- the stubbed `gh pr list`
# answer for UNIT. With a CLASS, the marker also carries the first-seen date
# and values digest (default 2026-09-20 and a fixed digest); SEEN "-" leaves
# both out, as a PR opened before the first-seen clock existed has them.
pr() {
  local extra=""
  if [ -n "${5:-}" ] && [ "${6:-}" != - ]; then extra=" seen=${6:-2026-09-20} fp=${7:-0123456789abcdef}"; fi
  jq -n --arg u "$1" --argjson n "$2" --arg s "$3" --arg to "$4" --arg c "${5:-}" --arg x "$extra" \
    '[{number:$n, state:$s, url:("https://github.com/o/r/pull/" + ($n|tostring)),
       body:("text\n<!-- pin-bump: unit=" + $u + " to=" + $to + (if $c == "" then "" else " class=" + $c end) + $x + " -->"),
       headRefName:("pin-bump/" + $u), isCrossRepository:false, labels:[]}]' > "$stub/pr-$1.json"
}
# run_prs -- drift rows ("tool latest") on stdin; sets rc, out, res.
run_prs() {
  drift > "$d/drift.json"
  out="$d/out"; res="$d/results.jsonl"; rc=0
  (cd "$d/clone" && PATH="$work/bin:$PATH" DRIFT_FILE="$d/drift.json" GITHUB_REPOSITORY=o/r \
     PIN_BUMP_GH_STUB="$stub" PIN_BUMP_RESULTS="$res" FAKE_GH_LOG="$log" PIN_BUMP_TODAY=2026-09-28 "$prs") > "$out" 2>&1 || rc=$?
}
rfield() { jq -r --arg u "$1" --arg f "$2" 'select(.unit == $u) | .[$f]' "$res"; }
expect_row() { # UNIT FIELD VALUE
  local got; got=$(rfield "$1" "$2")
  if [ "$got" = "$3" ]; then ok "$1 $2 = $3"; else bad "$1 $2: expected $3, got $got"; fi
}
logged()     { grep -qxF -- "$1" "$log"; }
not_logged() { ! grep -qE -- "$1" "$log"; }
head_of()    { git -C "$origin" rev-parse -q --verify "refs/heads/$1" || true; }
main_sha()   { git -C "$origin" rev-parse refs/heads/main; }

# advance_main [conflict] -- one commit on origin's main, so a pin-bump branch
# is behind it: a new file, which merges cleanly with the branch, or with
# "conflict" a line appended to the file `seed` appended to too, which does not,
# or with "image" what the lifecycle's `add` lands: a new Node image, at the
# baseline pins, listed in images.json -- which also merges cleanly, and which
# a bump of a pin the images share has to reach.
advance_main() {
  local s="$d/advance"
  rm -rf "$s"; git clone -q "$origin" "$s"
  case "${1:-}" in
    conflict) echo "# moved" >> "$s/ci-security/Dockerfile.ci" ;;
    image)
      mkdir -p "$s/ci-node99"; cp "$s/$(printf '%s\n' "$NODE_FILES" | head -1)" "$s/ci-node99/Dockerfile.ci"
      jq '. + [{image: "ci-node99", version: "trixie-v1", mirror: "mirror-node:99-trixie-slim", upstream: "node:99-trixie-slim"}]' \
        "$s/.github/images.json" > "$s/i.json" && mv "$s/i.json" "$s/.github/images.json" ;;
    *) echo moved > "$s/MOVED" ;;
  esac
  git -C "$s" add -A
  git -C "$s" -c user.name=b -c user.email=b@example.com commit -qm moved
  git -C "$s" push -q origin HEAD:refs/heads/main
}
echo "case 6a: new PRs -- an auto unit and a review unit"
scenario a
run_prs <<'EOF'
trivy 0.75.0
syft 2.0.0
EOF
check "exit 0" [ "$rc" -eq 0 ]
expect_row trivy status ok
expect_row trivy class auto
expect_row trivy pr https://github.com/o/r/pull/101
check "pin-bump/trivy is one commit on main" [ "$(git -C "$origin" rev-parse pin-bump/trivy^)" = "$(main_sha)" ]
check "  authored and committed by the bot" \
  [ "$(git -C "$origin" log -1 --format='%ae %ce' pin-bump/trivy)" = "$BOT $BOT" ]
check "  with the new version" \
  bash -c "git -C '$origin' show pin-bump/trivy:ci-security/Dockerfile.ci | grep -qx 'ARG TRIVY_VERSION=0.75.0'"
check "PR created for pin-bump/trivy" grep -q -- '^pr create .*--head pin-bump/trivy ' "$log"
check "Build and Push dispatched on the branch" logged "workflow run build-and-push.yml --repo o/r --ref pin-bump/trivy"
check "Security dispatched on the branch" logged "workflow run security.yml --repo o/r --ref pin-bump/trivy"
check "the review unit is labelled" logged "pr edit 102 --repo o/r --add-label needs-review"
check "nothing is merged or given auto-merge here: merge-bot-prs.sh merges" not_logged '^pr merge'
check "the body says it merges itself, and how to stop it" grep -q "Add the \`hold\` label to stop it" "$log.body"
check "the review body says the label is information" grep -q "Labelled \`needs-review\` for information" "$log.body"
check "the body records version, class and first-seen date for the next run" \
  grep -qxE '<!-- pin-bump: unit=syft to=2\.0\.0 class=review seen=2026-09-28 fp=[0-9a-f]{16} -->' "$log.body"
check "  and says when the cooldown lets it merge" grep -qF '| First seen | 2026-09-28: merges no earlier than **2026-10-05** |' "$log.body"
check "the body warns against Update branch" grep -q 'do not use \*Update branch\*' "$log.body"

echo "case 6b: an open PR at an older version is rebuilt, and the push is leased"
scenario b
old_sha=$(seed trivy "$BOT" "$BOT")
pr trivy 7 OPEN 0.74.5 auto
run_prs <<< 'trivy 0.75.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row trivy action "updated #7 (was 0.74.5), build-and-push.yml dispatched, security.yml dispatched"
check "the branch moved off the old commit" [ "$(head_of pin-bump/trivy)" != "$old_sha" ]
check "  onto one new commit on main" [ "$(git -C "$origin" rev-parse pin-bump/trivy^)" = "$(main_sha)" ]
check "title and body rewritten" grep -q -- '^pr edit 7 --repo o/r --title Bump trivy from 0.74.0 to 0.75.0 --body-file ' "$log"
# The lease: kubectl is processed first, and its first gh call moves
# pin-bump/trivy on origin after this run fetched it. trivy's push must fail.
scenario b2
seeded=$(seed trivy "$BOT" "$BOT")
pr trivy 7 OPEN 0.74.5 auto
# An explicit identity: a CI runner has no git user configured, and a commit
# that fails there would leave nothing to race against.
export FAKE_GH_HOOK="GIT_AUTHOR_NAME=m GIT_AUTHOR_EMAIL=m@example.com GIT_COMMITTER_NAME=m GIT_COMMITTER_EMAIL=m@example.com git -C '$d/seed-trivy' commit -q --allow-empty -m moved && git -C '$d/seed-trivy' push -q origin HEAD:refs/heads/pin-bump/trivy"
run_prs <<'EOF'
kubectl 1.38.0
trivy 0.75.0
EOF
unset FAKE_GH_HOOK
moved=$(git -C "$d/seed-trivy" rev-parse HEAD)
check "the hook moved the branch, so there was a race to lose" [ "$moved" != "$seeded" ]
check "exit 1" [ "$rc" -eq 1 ]
expect_row kubectl status ok
expect_row trivy status error
check "  the push was refused, so the moved branch survives" [ "$(head_of pin-bump/trivy)" = "$moved" ]
check "  and the PR was not edited" not_logged '^pr edit 7 '

echo "case 6c: same version, up to date, CI never reported -> dispatched again"
scenario c
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
printf '%s' "$CHECKS_NONE" > "$stub/checks-trivy.json"
run_prs <<< 'trivy 0.75.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row trivy status unchanged
check "Build and Push re-dispatched" logged "workflow run build-and-push.yml --repo o/r --ref pin-bump/trivy"
check "Security re-dispatched" logged "workflow run security.yml --repo o/r --ref pin-bump/trivy"
check "the branch was not pushed" [ "$(head_of pin-bump/trivy)" = "$sha" ]
check "the PR was not edited or merged" not_logged '^pr (edit|merge) '
# Only the Security checks missing: only Security is dispatched.
scenario c2
seed trivy "$BOT" "$BOT" > /dev/null
pr trivy 8 OPEN 0.75.0 auto
echo '{"check_runs":[{"name":"CI result","conclusion":"success"}]}' > "$stub/checks-trivy.json"
run_prs <<< 'trivy 0.75.0'
check "only security.yml re-dispatched when only its checks are missing" \
  [ "$(grep '^workflow run' "$log")" = "workflow run security.yml --repo o/r --ref pin-bump/trivy" ]
# The check runs cannot be read: an error, not "all present".
scenario c3
seed trivy "$BOT" "$BOT" > /dev/null
pr trivy 8 OPEN 0.75.0 auto
echo '{"message":"Server Error"}' > "$stub/checks-trivy.json"; echo 1 > "$stub/checks-trivy.exit"
run_prs <<< 'trivy 0.75.0'
check "unreadable check runs: exit 1" [ "$rc" -eq 1 ]
expect_row trivy status error
check "  nothing dispatched on a guess" not_logged '^workflow run'
# CI result was cancelled: no result, so Build and Push is dispatched again.
scenario c4
seed trivy "$BOT" "$BOT" > /dev/null
pr trivy 8 OPEN 0.75.0 auto
jq '(.check_runs[] | select(.name == "CI result") | .conclusion) = "cancelled"' <<<"$CHECKS_ALL" > "$stub/checks-trivy.json"
run_prs <<< 'trivy 0.75.0'
check "a cancelled CI result: only build-and-push.yml re-dispatched" \
  [ "$(grep '^workflow run' "$log")" = "workflow run build-and-push.yml --repo o/r --ref pin-bump/trivy" ]

echo "case 6c2: same version, behind main -- kept only if a fresh bump on main gives the merge's tree; conflict: rebuilt"
scenario c5
sha=$(seed_bump trivy 0.75.0)
advance_main
pr trivy 8 OPEN 0.75.0 auto
echo '{"check_runs":[{"name":"CI result","conclusion":"success"}]}' > "$stub/checks-trivy.json"
run_prs <<< 'trivy 0.75.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row trivy status unchanged
check "an auto PR behind main, merging cleanly into what a fresh bump gives, is not rebuilt: same head commit" [ "$(head_of pin-bump/trivy)" = "$sha" ]
check "  the note says why" bash -c "jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -qF 'behind main, but a fresh bump there gives exactly the tree merging it gives; left as is so approved workflow runs stay valid'"
check "  the PR was not edited or merged" not_logged '^pr (edit|merge) '
check "  the heal still ran: only the missing Security checks were dispatched" \
  [ "$(grep '^workflow run' "$log")" = "workflow run security.yml --repo o/r --ref pin-bump/trivy" ]
scenario c6
sha=$(seed trivy "$BOT" "$BOT")
advance_main conflict
pr trivy 8 OPEN 0.75.0 auto
run_prs <<< 'trivy 0.75.0'
expect_row trivy status ok
check "an auto PR behind main that would conflict is rebuilt onto main" [ "$(git -C "$origin" rev-parse pin-bump/trivy^)" = "$(main_sha)" ]
check "  and says why" bash -c "jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -q 'rebuilt because the branch was behind main'"
# A pin the images share (npm, in every Node image), bumped before the
# lifecycle added an image: the merge is clean, and leaves the new image behind.
scenario c7
seed_bump npm 12.2.0 > /dev/null
advance_main image
pr npm 30 OPEN 12.2.0 auto
echo '{"check_runs":[{"name":"CI result","conclusion":"success"}]}' > "$stub/checks-npm.json"
run_prs <<< 'npm 12.2.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row npm status ok
check "an auto shared-pin PR behind main, which gained an image with the pin, is rebuilt onto main" \
  [ "$(git -C "$origin" rev-parse pin-bump/npm^)" = "$(main_sha)" ]
check "  and the rebuilt branch covers the new image" \
  bash -c "git -C '$origin' show pin-bump/npm:ci-node99/Dockerfile.ci | grep -qx 'ARG NPM_VERSION=12.2.0'"
for f in $NODE_FILES; do
  check "  and every other image: $f" bash -c "git -C '$origin' show 'pin-bump/npm:$f' | grep -qx 'ARG NPM_VERSION=12.2.0'"
done
check "  and says why" bash -c "jq -r 'select(.unit == \"npm\") | .note' '$res' | grep -q 'rebuilt because the branch was behind main and a fresh bump there gives a different tree'"
check "  the PR was edited, and CI dispatched on the new head" \
  bash -c "grep -q '^pr edit 30 ' '$log' && grep -qx 'workflow run build-and-push.yml --repo o/r --ref pin-bump/npm' '$log'"
# The same pin, behind main for an unrelated reason: nothing to add, so kept.
scenario c8
sha=$(seed_bump npm 12.2.0)
advance_main
pr npm 30 OPEN 12.2.0 auto
echo '{"check_runs":[{"name":"CI result","conclusion":"success"}]}' > "$stub/checks-npm.json"
run_prs <<< 'npm 12.2.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row npm status unchanged
check "an auto shared-pin PR behind main for an unrelated change keeps its head commit" [ "$(head_of pin-bump/npm)" = "$sha" ]
check "  nothing is pushed or edited" not_logged '^pr (edit|merge) '
# Up to date with main: no bump is run for an auto PR, as before.
scenario c9
sha=$(seed_bump npm 12.2.0)
pr npm 30 OPEN 12.2.0 auto
echo '{"check_runs":[{"name":"CI result","conclusion":"success"}]}' > "$stub/checks-npm.json"
rm -f "$fx/urls.save"; cp "$fx/urls" "$fx/urls.save"
reserve https://registry.npmjs.org/npm @404
run_prs <<< 'npm 12.2.0'
cp "$fx/urls.save" "$fx/urls"
expect_row npm status unchanged
check "an up-to-date auto PR is healed without running the bump (the registry is unreachable)" [ "$(head_of pin-bump/npm)" = "$sha" ]

echo "case 6d: same version, CI present (red) -> left as it is"
scenario d
seed trivy "$BOT" "$BOT" > /dev/null
pr trivy 9 OPEN 0.75.0 auto
printf '%s' "$CHECKS_ALL" > "$stub/checks-trivy.json"
run_prs <<< 'trivy 0.75.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row trivy status unchanged
check "a red CI result is not dispatched again" not_logged '^workflow run'
check "  and nothing else is written either" not_logged '.'

echo "case 6e: commits not made by this workflow -> skipped, never pushed over"
scenario e
sha=$(seed trivy human@example.com "$BOT")
pr trivy 10 OPEN 0.75.0 auto
printf '%s' "$CHECKS_NONE" > "$stub/checks-trivy.json"
run_prs <<< 'trivy 0.75.0'
check "foreign author: exit 0" [ "$rc" -eq 0 ]
expect_row trivy status skipped
check "  no dispatch, no edit" not_logged '.'
check "  branch untouched" [ "$(head_of pin-bump/trivy)" = "$sha" ]
scenario e2
sha=$(seed trivy "$BOT" maintainer@example.com)
pr trivy 11 OPEN 0.74.5 auto
run_prs <<< 'trivy 0.75.0'
check "foreign committer (bot author, amended by a maintainer): exit 0" [ "$rc" -eq 0 ]
expect_row trivy status skipped
check "  the note names the committer" bash -c "jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -q maintainer@example.com"
check "  branch not force-pushed" [ "$(head_of pin-bump/trivy)" = "$sha" ]
check "  PR not edited" not_logged '.'

echo "case 6f: a PR closed unmerged at the same version is not reopened"
scenario f
pr trivy 12 CLOSED 0.75.0 auto
run_prs <<< 'trivy 0.75.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row trivy status skipped
check "no PR created, no push" [ -z "$(head_of pin-bump/trivy)" ]
check "  and no gh write at all" not_logged '.'

echo "case 6i: an auto PR refreshed to a review version -> labelled, nothing merged"
scenario i
seed syft "$BOT" "$BOT" > /dev/null
pr syft 12 OPEN 1.99.0 auto
run_prs <<< 'syft 2.0.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row syft status ok
check "labelled for review" logged "pr edit 12 --repo o/r --add-label needs-review"
check "  and no merge or auto-merge call of any kind" not_logged '^pr merge'
# The label cannot be set: information lost, not a failed unit.
scenario i2
seed syft "$BOT" "$BOT" > /dev/null
pr syft 12 OPEN 1.99.0 auto
FAKE_GH_FAIL='^pr edit 12 .*--add-label' run_prs <<< 'syft 2.0.0'
check "a refused label: exit 0" [ "$rc" -eq 0 ]
expect_row syft status ok
check "  the note says so" grep -q 'could not set the needs-review label' "$res"
check "  CI was still dispatched" logged "workflow run build-and-push.yml --repo o/r --ref pin-bump/syft"

echo "case 6j: a review bump with no vendor date records its first-seen date"
# gcloud: no vendor checksum and no release date (trust on first use), so
# its first-seen date is the only cooldown it has.
for v in 589 590; do
  printf 'gcloud %s.0.0 x86_64\n' "$v" > "$fx/gcloud-$v-amd64"; printf 'gcloud %s.0.0 arm\n' "$v" > "$fx/gcloud-$v-arm64"
done
serve "https://storage.googleapis.com/cloud-sdk-release/google-cloud-cli-589.0.0-linux-x86_64.tar.gz" gcloud-589-amd64
serve "https://storage.googleapis.com/cloud-sdk-release/google-cloud-cli-589.0.0-linux-arm.tar.gz" gcloud-589-arm64
serve "https://storage.googleapis.com/cloud-sdk-release/google-cloud-cli-590.0.0-linux-x86_64.tar.gz" gcloud-590-amd64
serve "https://storage.googleapis.com/cloud-sdk-release/google-cloud-cli-590.0.0-linux-arm.tar.gz" gcloud-590-arm64
marker_of() { grep -oE '<!-- pin-bump: [^>]* -->' "$log.body" | tail -1; }
scenario j
run_prs <<< 'gcloud 589.0.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row gcloud class review
check "the marker records today as first seen" bash -c "grep -oE '<!-- pin-bump: [^>]* -->' '$log.body' | grep -qE '^<!-- pin-bump: unit=gcloud to=589\.0\.0 class=review seen=2026-09-28 fp=[0-9a-f]{16} -->$'"
check "  the body says it merges itself, no earlier than seven days on" grep -qF 'merges no earlier than **2026-10-05**' "$log.body"
check "  and so does the summary" bash -c "jq -r 'select(.unit == \"gcloud\") | .action' '$res' | grep -qF 'first seen 2026-09-28 (merges from 2026-10-05)'"
fp_gcloud=$(marker_of | sed -E 's/.* fp=([0-9a-f]+) -->/\1/')

echo "case 6k: the first-seen date survives a rebuild of the same version, and only that"
scenario k
seed gcloud "$BOT" "$BOT" > /dev/null
advance_main conflict
pr gcloud 20 OPEN 589.0.0 review 2026-09-25 "$fp_gcloud"
run_prs <<< 'gcloud 589.0.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row gcloud status ok
check "  rebuilt, because the branch was behind main and conflicts with it" bash -c "jq -r 'select(.unit == \"gcloud\") | .note' '$res' | grep -q 'rebuilt because the branch was behind main'"
check "  onto the new main" [ "$(git -C "$origin" rev-parse pin-bump/gcloud^)" = "$(main_sha)" ]
check "  the first-seen date is kept: the daily rebuild does not restart the clock" \
  bash -c "grep -qF 'class=review seen=2026-09-25 fp=$fp_gcloud -->' '$log.body'"
# Same version, but the artifact behind it changed: a new clock. The branch is
# behind main with a clean merge, so it is the changed sums alone that rebuild it.
scenario k2
seed_bump gcloud 589.0.0 > /dev/null
advance_main
pr gcloud 20 OPEN 589.0.0 review 2026-09-25 ffffffffffffffff
run_prs <<< 'gcloud 589.0.0'
expect_row gcloud status ok
check "a review PR behind main with a clean merge is still re-verified, and rebuilt when its sums changed" \
  [ "$(git -C "$origin" rev-parse pin-bump/gcloud^)" = "$(main_sha)" ]
check "a sum that changed under the same version restarts the clock" \
  bash -c "grep -qF 'class=review seen=2026-09-28 fp=$fp_gcloud -->' '$log.body'"
check "  and says so" bash -c "jq -r 'select(.unit == \"gcloud\") | .note' '$res' | grep -q 'first-seen clock restarted'"
# The same, with the branch up to date with main (the heal path): a review
# PR is re-verified, not healed on trust, so a replaced artifact still
# restarts the clock...
scenario k4
seed gcloud "$BOT" "$BOT" > /dev/null
pr gcloud 20 OPEN 589.0.0 review 2026-09-25 ffffffffffffffff
run_prs <<< 'gcloud 589.0.0'
expect_row gcloud status ok
check "an up-to-date review PR whose sums changed is rebuilt with a new clock" \
  bash -c "grep -qF 'class=review seen=2026-09-28 fp=$fp_gcloud -->' '$log.body'"
# ...and one whose values are unchanged is healed, branch untouched.
scenario k5
sha=$(seed gcloud "$BOT" "$BOT")
pr gcloud 20 OPEN 589.0.0 review 2026-09-25 "$fp_gcloud"
printf '%s' "$CHECKS_ALL" > "$stub/checks-gcloud.json"
run_prs <<< 'gcloud 589.0.0'
check "an up-to-date review PR with the same values is healed, not rebuilt" [ "$(head_of pin-bump/gcloud)" = "$sha" ]
expect_row gcloud status unchanged
# Behind main with a clean merge and the same values: healed, head commit kept,
# so the maintainer's approval of the bot's workflow runs stays valid.
scenario k6
sha=$(seed_bump gcloud 589.0.0)
advance_main
pr gcloud 20 OPEN 589.0.0 review 2026-09-25 "$fp_gcloud"
printf '%s' "$CHECKS_ALL" > "$stub/checks-gcloud.json"
run_prs <<< 'gcloud 589.0.0'
expect_row gcloud status unchanged
check "a review PR behind main, merging cleanly, same values: the branch is not pushed" [ "$(head_of pin-bump/gcloud)" = "$sha" ]
check "  the PR is not edited" not_logged '^pr edit '
check "  and the note says why" bash -c "jq -r 'select(.unit == \"gcloud\") | .note' '$res' | grep -qF 'behind main, but a fresh bump there gives exactly the tree merging it gives; left as is so approved workflow runs stay valid'"
# ...and one whose branch would conflict is rebuilt even with the same values.
scenario k7
sha=$(seed gcloud "$BOT" "$BOT")
advance_main conflict
pr gcloud 20 OPEN 589.0.0 review 2026-09-25 "$fp_gcloud"
run_prs <<< 'gcloud 589.0.0'
expect_row gcloud status ok
check "a review PR behind main and conflicting is rebuilt onto main" [ "$(git -C "$origin" rev-parse pin-bump/gcloud^)" = "$(main_sha)" ]
# A review PR on a pin the images share, behind main because the lifecycle added
# an image with that pin: the merge is clean, but the set of values the bump
# writes grew, so it is rebuilt to reach the new image (and, the values being
# different, its first-seen clock starts again)...
scenario k8
seed_bump npm 13.0.0 > /dev/null
fp_npm13=$seed_fp
advance_main image
pr npm 31 OPEN 13.0.0 review 2026-09-25 "$fp_npm13"
printf '%s' "$CHECKS_ALL" > "$stub/checks-npm.json"
run_prs <<< 'npm 13.0.0 12.1.0'
expect_row npm status ok
expect_row npm class review
check "a review shared-pin PR behind main, which gained an image with the pin, is rebuilt onto main" \
  [ "$(git -C "$origin" rev-parse pin-bump/npm^)" = "$(main_sha)" ]
check "  and the rebuilt branch covers the new image" \
  bash -c "git -C '$origin' show pin-bump/npm:ci-node99/Dockerfile.ci | grep -qx 'ARG NPM_VERSION=13.0.0'"
# ...and one behind main for an unrelated change is healed, head commit kept.
scenario k9
sha=$(seed_bump npm 13.0.0)
fp_npm13=$seed_fp
advance_main
pr npm 31 OPEN 13.0.0 review 2026-09-25 "$fp_npm13"
printf '%s' "$CHECKS_ALL" > "$stub/checks-npm.json"
run_prs <<< 'npm 13.0.0 12.1.0'
expect_row npm status unchanged
check "a review shared-pin PR behind main for an unrelated change keeps its head commit" [ "$(head_of pin-bump/npm)" = "$sha" ]
check "  and is not edited" not_logged '^pr edit '
# A PR from before the clock existed: rebuilt, so its marker gets a date.
scenario k3
seed gcloud "$BOT" "$BOT" > /dev/null
pr gcloud 20 OPEN 589.0.0 review -
run_prs <<< 'gcloud 589.0.0'
expect_row gcloud status ok
check "a marker with no first-seen date is rebuilt to record one" \
  bash -c "grep -qF 'class=review seen=2026-09-28 fp=$fp_gcloud -->' '$log.body'"

echo "case 6l: inside its cooldown a review PR keeps its version; after it, it moves on"
scenario l
sha=$(seed gcloud "$BOT" "$BOT")
pr gcloud 21 OPEN 589.0.0 review 2026-09-25 "$fp_gcloud"
printf '%s' "$CHECKS_ALL" > "$stub/checks-gcloud.json"
run_prs <<< 'gcloud 590.0.0 588.0.0'
check "exit 0" [ "$rc" -eq 0 ]
expect_row gcloud status unchanged
expect_row gcloud new 589.0.0
check "  the note says why" bash -c "jq -r 'select(.unit == \"gcloud\") | .note' '$res' | grep -q 'kept at 589.0.0, first seen 2026-09-25, until its cooldown ends on 2026-10-02'"
check "  the branch is not rebuilt, so the clock keeps running" [ "$(head_of pin-bump/gcloud)" = "$sha" ]
# Past its cooldown but inside the grace window: still held, so a day the
# merge bot missed does not restart the clock on a newer version.
scenario l3
sha=$(seed gcloud "$BOT" "$BOT")
pr gcloud 21 OPEN 589.0.0 review 2026-09-18 "$fp_gcloud"
printf '%s' "$CHECKS_ALL" > "$stub/checks-gcloud.json"
run_prs <<< 'gcloud 590.0.0 588.0.0'
expect_row gcloud status unchanged
expect_row gcloud new 589.0.0
check "  past its cooldown, inside the grace window: still held" \
  bash -c "jq -r 'select(.unit == \"gcloud\") | .note' '$res' | grep -q 'mergeable since 2026-09-25, until 2026-10-02 so the merge bot can take it'"
check "  the branch is not rebuilt" [ "$(head_of pin-bump/gcloud)" = "$sha" ]
scenario l2
seed gcloud "$BOT" "$BOT" > /dev/null
pr gcloud 21 OPEN 589.0.0 review 2026-09-01 "$fp_gcloud"
run_prs <<< 'gcloud 590.0.0 588.0.0'
expect_row gcloud status ok
expect_row gcloud new 590.0.0
check "after its cooldown and grace window, the newer version is proposed, with a fresh clock" \
  bash -c "grep -qE 'unit=gcloud to=590\.0\.0 class=review seen=2026-09-28 fp=' '$log.body'"
check "  hashed from its own download" \
  bash -c "git -C '$origin' show pin-bump/gcloud:ci-cloud/Dockerfile.ci | grep -qx 'ARG GCLOUD_SHA256_ARM64=$(sha256sum "$fx/gcloud-590-arm64" | cut -d' ' -f1)'"

echo "case 6m: a Docker CLI bump from the signed apt index is a review PR on the first-seen clock"
if [ -n "${fpr:-}" ] && command -v gpgv >/dev/null; then
  # The fixtures case 5g4 left in place: the good index, which has 29.9.1-2.
  scenario m
  export BUMP_PINS_KEYS="$work/keys" BUMP_PINS_KEY_FPR="$fpr"
  run_prs <<< 'docker 29.9.1-2'
  unset BUMP_PINS_KEYS BUMP_PINS_KEY_FPR
  check "exit 0" [ "$rc" -eq 0 ]
  expect_row docker class review
  check "  the marker records today as first seen" \
    bash -c "grep -oE '<!-- pin-bump: [^>]* -->' '$log.body' | grep -qE '^<!-- pin-bump: unit=docker to=29\.9\.1-2 class=review seen=2026-09-28 fp=[0-9a-f]{16} -->$'"
  check "  the body names the signed index as the source, and lists it" \
    bash -c "grep -qF 'from the vendor'\''s signed apt index' '$log.body' && grep -qxF -- '- $dk/InRelease' '$log.body'"
  check "  the title names the unit versions, upstream and revision" \
    bash -c "grep -q -- '^pr create .* --title Bump docker from 29.8.1-1 to 29.9.1-2 --body-file ' '$log'"
  check "  the branch pins the full version string" \
    bash -c "git -C '$origin' show pin-bump/docker:ci-tools/Dockerfile.ci | grep -qx 'ARG DOCKER_CLI_VERSION=5:29.9.1-2~debian.13~trixie'"
else
  ok "gpg/gpgv not installed; the Docker apt PR case skipped"
fi

echo "case 6n: a vendor's renewed signing key opens a 'Refresh vendor signing keys' PR, with no bump due"
if [ -n "${rfpr:-}" ] && command -v gpgv >/dev/null; then
  # The renewed AWS key of case 5g5, on AWS's page; nothing is behind.
  scenario n
  reserve "$AWSDOC" aws-renewed.html
  export BUMP_PINS_KEYS="$work/keys-renew" BUMP_PINS_KEY_FPR="$rfpr"
  run_prs < /dev/null
  check "exit 0" [ "$rc" -eq 0 ]
  expect_row signing-keys status ok
  expect_row signing-keys class auto
  check "  the PR is titled as a key refresh, on its own branch" \
    bash -c "grep -q -- '^pr create --repo o/r --base main --head pin-bump/signing-keys --title Refresh vendor signing keys --body-file ' '$log'"
  check "  the branch changes only the refreshed key" \
    [ "$(git -C "$origin" diff --name-only main pin-bump/signing-keys)" = scripts/keys/aws-cli.asc ]
  git -C "$origin" show pin-bump/signing-keys:scripts/keys/aws-cli.asc > "$work/r6n.asc"
  check "  to the vendor's renewed copy" [ "$(validity "$work/r6n.asc")" = - ]
  check "  the marker names the unit and the keys' digest, auto" \
    bash -c "grep -oE '<!-- pin-bump: [^>]* -->' '$log.body' | grep -qE '^<!-- pin-bump: unit=signing-keys to=[0-9a-f]{16} class=auto seen=2026-09-28 fp=[0-9a-f]{16} -->$'"
  check "  the body lists the vendor's page as the source" grep -qxF -- "- $AWSDOC" "$log.body"
  check "  CI was dispatched on it" logged "workflow run security.yml --repo o/r --ref pin-bump/signing-keys"
  check "  and it is not labelled needs-review" not_logged 'pr edit .* --add-label needs-review'
  scenario n2
  reserve "$AWSDOC" aws-revoked.html
  export BUMP_PINS_KEYS="$work/keys-rev" BUMP_PINS_KEY_FPR="$vfpr"
  run_prs < /dev/null
  check "a revocation on the vendor's page: exit 1" [ "$rc" -eq 1 ]
  expect_row signing-keys status error
  check "  and no PR" not_logged '^pr create'
  reserve "$AWSDOC" @404
  unset BUMP_PINS_KEYS BUMP_PINS_KEY_FPR
else
  ok "gpg/gpgv not installed; the signing-keys PR case skipped"
fi

echo "case 6h: a failed dispatch errors its unit, after every unit was processed"
scenario h
export FAKE_GH_FAIL='^workflow run build-and-push\.yml .*--ref pin-bump/kubectl$'
run_prs <<'EOF'
kubectl 1.38.0
trivy 0.75.0
EOF
unset FAKE_GH_FAIL
check "exit 1" [ "$rc" -eq 1 ]
expect_row kubectl status error
check "  the note says which dispatch failed" \
  bash -c "jq -r 'select(.unit == \"kubectl\") | .note' '$res' | grep -q 'gh workflow run build-and-push.yml failed (exit 1)'"
check "  its other workflow was still dispatched" logged "workflow run security.yml --repo o/r --ref pin-bump/kubectl"
expect_row trivy status ok
check "the unit after it was fully processed" logged "workflow run security.yml --repo o/r --ref pin-bump/trivy"

# --- the GitHub App token (pin-bump.yml mints it and sets GH_TOKEN_IS_APP=1) ------
# With it, a push and a PR start the pull_request workflows by themselves, so
# nothing is dispatched after one. The workflow's own token is kept for what the
# App is not granted: dispatching, and reading check runs. Every `scenario` starts
# a fresh log, and a fresh token log beside it.
tok_of() { grep -F "$1|" "$log.tok" | cut -d'|' -f2 | sort -u | paste -sd, - || true; } # CALL -> the tokens it carried
app_env() { export GH_TOKEN=app-secret GH_WORKFLOW_TOKEN=wf-secret GH_TOKEN_IS_APP=1; }
app_off() { unset GH_TOKEN GH_WORKFLOW_TOKEN GH_TOKEN_IS_APP; }

echo "case 6o: App token -> new PRs pushed and opened with it, and CI not dispatched"
scenario o
app_env
run_prs <<'EOF'
trivy 0.75.0
syft 2.0.0
EOF
app_off
check "exit 0" [ "$rc" -eq 0 ]
expect_row trivy status ok
expect_row trivy action "opened, CI started by the push"
check "the PR was created with the App token" [ "$(tok_of 'pr create')" = app-secret ]
check "  and the branch is on origin" [ -n "$(head_of pin-bump/trivy)" ]
check "  still authored and committed by github-actions[bot]" \
  [ "$(git -C "$origin" log -1 --format='%ae %ce' pin-bump/trivy)" = "$BOT $BOT" ]
check "nothing was dispatched: the push starts CI, and a dispatch too would run it twice" not_logged '^workflow run'
check "the review unit is still labelled, with the App token" \
  bash -c "grep -qxF 'pr edit 102 --repo o/r --add-label needs-review' '$log' && grep -qxF 'pr edit|app-secret' '$log.tok'"
check "the body says CI starts by itself, not by dispatch" \
  bash -c "grep -q 'CI starts by itself' '$log.body' && ! grep -q 'dispatching' '$log.body'"
check "the body still carries the marker the merge bot reads" \
  grep -qE '^<!-- pin-bump: unit=syft to=2\.0\.0 class=review seen=2026-09-28 fp=[0-9a-f]{16} -->$' "$log.body"

echo "case 6p: App token -> an open PR at an older version is rebuilt and edited with it, still without a dispatch"
scenario p
old_sha=$(seed trivy "$BOT" "$BOT")
pr trivy 7 OPEN 0.74.5 auto
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "exit 0" [ "$rc" -eq 0 ]
expect_row trivy action "updated #7 (was 0.74.5), CI started by the push"
check "the branch moved, pushed leased as before" [ "$(head_of pin-bump/trivy)" != "$old_sha" ]
check "the PR was edited with the App token" [ "$(tok_of 'pr edit')" = app-secret ]
check "no dispatch" not_logged '^workflow run'

echo "case 6q: App token -> a head with no usable pull_request run is rebuilt and pushed with the App token, never dispatched"
# A dispatched run does not satisfy the ruleset's required checks, so the check
# runs below (present, green) are no reason to leave the head alone.
scenario q
old_sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
printf '%s' "$CHECKS_ALL" > "$stub/checks-trivy.json"
printf '%s' "$RUNS_DISPATCHED" > "$stub/runs-trivy.json"
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "exit 0, rebuilt" [ "$rc:$(rfield trivy status)" = "0:ok" ]
expect_row trivy action "updated #8 (was 0.75.0), CI started by the push"
check "the branch was pushed again: a new head commit on main" \
  bash -c "[ '$(head_of pin-bump/trivy)' != '$old_sha' ] && [ '$(git -C "$origin" rev-parse pin-bump/trivy^)' = '$(main_sha)' ]"
check "  and the note says why" bash -c "jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -qF 'rebuilt and pushed with the App token: ${old_sha:0:12} has no pull_request run that counts for build-and-push.yml, security.yml'"
check "the PR was edited with the App token" [ "$(tok_of 'pr edit')" = app-secret ]
check "nothing was dispatched, in either workflow" not_logged '^workflow run'
check "the body still carries the marker the merge bot reads" \
  grep -qE '^<!-- pin-bump: unit=trivy to=0\.75\.0 class=auto seen=[0-9-]{10} fp=[0-9a-f]{16} -->$' "$log.body"
# Every pull_request run is there (one still running, one with a ref suffix on
# its path) or red: a result, or on its way to one. Nothing is written, and the
# check runs are not even read.
scenario q2
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
printf '%s' "$RUNS_PR" > "$stub/runs-trivy.json"; echo 1 > "$stub/checks-trivy.exit"
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "pull_request runs present: unchanged, exit 0" [ "$rc:$(rfield trivy status)" = "0:unchanged" ]
check "  no write at all, no dispatch" [ ! -s "$log" ]
check "  the branch is as it was" [ "$(head_of pin-bump/trivy)" = "$sha" ]
# A pre-App PR whose pull_request runs wait for a maintainer's click.
scenario q3
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
jq '.workflow_runs |= map(.conclusion = "action_required")' <<<"$RUNS_PR" > "$stub/runs-trivy.json"
printf '%s' "$CHECKS_ALL" > "$stub/checks-trivy.json"
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "runs held as action_required: rebuilt, pushed with the App token" \
  bash -c "[ '$(rfield trivy status)' = ok ] && [ '$(head_of pin-bump/trivy)' != '$sha' ] && [ '$(tok_of 'pr edit')' = app-secret ]"
check "  nothing dispatched" not_logged '^workflow run'
scenario q3b
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
jq '.workflow_runs |= map(.status = "action_required" | .conclusion = null)' <<<"$RUNS_PR" > "$stub/runs-trivy.json"
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "runs with status action_required: rebuilt too" [ "$(head_of pin-bump/trivy)" != "$sha" ]
# An App push whose run was cancelled: only that workflow is named.
scenario q4
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
jq '(.workflow_runs[] | select(.path | startswith(".github/workflows/security.yml")) | .conclusion) = "cancelled"' <<<"$RUNS_PR" > "$stub/runs-trivy.json"
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "a cancelled pull_request run: rebuilt, and the note names that workflow only" \
  bash -c "[ '$(head_of pin-bump/trivy)' != '$sha' ] && jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -qF 'that counts for security.yml (a dispatched'"
check "  nothing dispatched" not_logged '^workflow run'
# The runs cannot be read: an error, not a guess either way.
scenario q5
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
echo '{"message":"Server Error"}' > "$stub/runs-trivy.json"; echo 1 > "$stub/runs-trivy.exit"
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "unreadable pull_request runs: exit 1, an error row" [ "$rc:$(rfield trivy status)" = "1:error" ]
check "  nothing pushed, edited or dispatched" bash -c "[ '$(head_of pin-bump/trivy)' = '$sha' ] && [ ! -s '$log' ]"
# A review PR keeps its first-seen date through that rebuild: its sums are unchanged.
scenario q6
sha=$(seed gcloud "$BOT" "$BOT")
pr gcloud 20 OPEN 589.0.0 review 2026-09-25 "$fp_gcloud"
printf '%s' "$RUNS_DISPATCHED" > "$stub/runs-gcloud.json"
app_env; run_prs <<< 'gcloud 589.0.0'; app_off
check "a review PR with no usable pull_request run is rebuilt" [ "$(head_of pin-bump/gcloud)" != "$sha" ]
check "  with the first-seen date kept, so the cooldown does not restart" \
  bash -c "grep -qF 'class=review seen=2026-09-25 fp=$fp_gcloud -->' '$log.body'"
check "  and no dispatch" not_logged '^workflow run'
# Behind main with a clean merge that equals a fresh bump: kept in the fallback
# (6c2), but in App mode still rebuilt when its head has no usable run.
scenario q7
sha=$(seed_bump trivy 0.75.0)
advance_main
pr trivy 8 OPEN 0.75.0 auto
printf '%s' "$RUNS_DISPATCHED" > "$stub/runs-trivy.json"
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "a behind-but-clean head with no usable run is rebuilt onto main" \
  bash -c "[ '$(head_of pin-bump/trivy)' != '$sha' ] && [ '$(git -C "$origin" rev-parse pin-bump/trivy^)' = '$(main_sha)' ]"
check "  without a dispatch" not_logged '^workflow run'
scenario q8
sha=$(seed_bump trivy 0.75.0)
advance_main
pr trivy 8 OPEN 0.75.0 auto
printf '%s' "$RUNS_PR" > "$stub/runs-trivy.json"
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "a behind-but-clean head whose pull_request runs exist is left as it is" \
  bash -c "[ '$(head_of pin-bump/trivy)' = '$sha' ] && [ ! -s '$log' ]"

# The pull_request run states. A stale run has no result and holds the merge,
# like a cancelled one; skipped is a result; a startup_failure is kept (no daily
# re-push loop) but said; another workflow's run does not stand in for them.
runs_as() { jq "$1" <<<"$RUNS_PR" > "$stub/runs-trivy.json"; } # JQ-FILTER -- RUNS_PR changed by it
scenario q9
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
runs_as '.workflow_runs |= map(.status = "completed" | .conclusion = "stale")'
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "stale pull_request runs: rebuilt, and the note names both workflows" \
  bash -c "[ '$(head_of pin-bump/trivy)' != '$sha' ] && jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -qF 'that counts for build-and-push.yml, security.yml'"
check "  nothing dispatched" not_logged '^workflow run'
scenario q10
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
runs_as '.workflow_runs |= map(.status = "completed" | .conclusion = "skipped")'
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "skipped runs are present: unchanged, nothing written, branch as it was" \
  bash -c "[ '$rc:$(rfield trivy status)' = '0:unchanged' ] && [ '$(head_of pin-bump/trivy)' = '$sha' ] && [ ! -s '$log' ]"
check "  and nothing is said about a failure to start" bash -c "! jq -r 'select(.unit == \"trivy\") | .action + .note' '$res' | grep -q 'failed to start'"
scenario q11
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
runs_as '.workflow_runs |= map(.status = "completed" | .conclusion = "startup_failure")'
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "startup_failure is present: unchanged, exit 0, not re-pushed, nothing written" \
  bash -c "[ '$rc:$(rfield trivy status)' = '0:unchanged' ] && [ '$(head_of pin-bump/trivy)' = '$sha' ] && [ ! -s '$log' ]"
check "  but the row says the pull_request run failed to start" \
  bash -c "jq -r 'select(.unit == \"trivy\") | .action' '$res' | grep -qF 'the pull_request run of build-and-push.yml, security.yml failed to start'"
check "  and so does the note" bash -c "jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -qF '(startup_failure); a maintainer should look'"
scenario q11b
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
runs_as '.workflow_runs |= map(if (.path | startswith(".github/workflows/security.yml")) then .status = "completed" | .conclusion = "startup_failure" else . end)'
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "one workflow failed to start, the other ran: only the first is named, nothing re-pushed" \
  bash -c "[ '$(head_of pin-bump/trivy)' = '$sha' ] && jq -r 'select(.unit == \"trivy\") | .action' '$res' | grep -qF 'the pull_request run of security.yml failed to start'"
scenario q12
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
runs_as '.workflow_runs |= map(.path = ".github/workflows/build-image.yml")'
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "pull_request runs of another workflow only: rebuilt, and the note names both" \
  bash -c "[ '$(head_of pin-bump/trivy)' != '$sha' ] && jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -qF 'that counts for build-and-push.yml, security.yml'"
scenario q12b
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
runs_as '.workflow_runs |= map(if (.path | startswith(".github/workflows/build-and-push.yml")) then .path = ".github/workflows/build-image.yml" else . end)'
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "another workflow's run in place of Build and Push: rebuilt, and only that one is named" \
  bash -c "[ '$(head_of pin-bump/trivy)' != '$sha' ] && jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -qF 'that counts for build-and-push.yml (a dispatched'"
# Churn guard: a head the App already pushed (recorded in the PR body) that still
# has no usable run is not pushed again every day.
marked_pr() { # MARKED-SHA -- the PR as the App's run left it
  pr trivy 8 OPEN 0.75.0 auto
  jq --arg m "<!-- app-push: $1 -->" '.[0].body += "\n" + $m' "$stub/pr-trivy.json" > "$stub/x.json" && mv "$stub/x.json" "$stub/pr-trivy.json"
}
scenario q13
app_env; run_prs <<< 'trivy 0.75.0'; app_off
sha=$(head_of pin-bump/trivy)
check "a new PR's body records the App push against its head commit" grep -qxF "<!-- app-push: $sha -->" "$log.body"
check "  before the pin-bump marker, which stays the last line" \
  bash -c "tail -1 '$log.body' | grep -qE '^<!-- pin-bump: unit=trivy to=0\.75\.0 '"
marked_pr "$sha"
printf '%s' "$RUNS_DISPATCHED" > "$stub/runs-trivy.json"
: > "$log"; app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "no usable run on the head the App pushed: exit 1, an error row" [ "$rc:$(rfield trivy status)" = "1:error" ]
check "  the row says App pushes appear to be held, and who should look" \
  bash -c "jq -r 'select(.unit == \"trivy\") | .note' '$res' | grep -qF 'App pushes appear to be held: ${sha:0:12} was already pushed with the App token and still has no pull_request run that counts for build-and-push.yml, security.yml, so it is not pushed again; a maintainer should check the App setup'"
check "  nothing pushed, edited or dispatched" bash -c "[ '$(head_of pin-bump/trivy)' = '$sha' ] && [ ! -s '$log' ]"
marked_pr 0000000000000000000000000000000000000000
: > "$log"; app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "a marker for another head does not stop the re-push" [ "$rc:$(rfield trivy status):$([ "$(head_of pin-bump/trivy)" != "$sha" ] && echo new)" = "0:ok:new" ]
sha=$(head_of pin-bump/trivy); marked_pr "$sha"
printf '%s' "$RUNS_PR" > "$stub/runs-trivy.json"
: > "$log"; app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "the marked head with its runs present: unchanged, exit 0, nothing written" \
  bash -c "[ '$rc:$(rfield trivy status)' = '0:unchanged' ] && [ ! -s '$log' ]"
# The log of a read that failed names it.
scenario q14
sha=$(seed trivy "$BOT" "$BOT")
pr trivy 8 OPEN 0.75.0 auto
echo '{"message":"Server Error"}' > "$stub/runs-trivy.json"; echo 1 > "$stub/runs-trivy.exit"
app_env; run_prs <<< 'trivy 0.75.0'; app_off
check "unreadable pull_request runs: the log names the head and the exit" grep -qF "could not read the pull_request runs on $sha (exit 1)" "$out"

echo "case 6q2: GH_TOKEN_IS_APP is App mode only when it is exactly 1"
for v in true yes 0 ' 1'; do
  scenario q15
  GH_TOKEN=gha-secret GH_WORKFLOW_TOKEN=wf-secret GH_TOKEN_IS_APP="$v" run_prs <<< 'trivy 0.75.0'
  unset GH_TOKEN GH_WORKFLOW_TOKEN GH_TOKEN_IS_APP
  check "GH_TOKEN_IS_APP='$v': the fallback, dispatched after the push" \
    bash -c "[ '$rc' = 0 ] && [ \"\$(grep -c '^workflow run' '$log')\" -eq 2 ] && [ '$(rfield trivy action)' = 'opened, build-and-push.yml dispatched, security.yml dispatched' ]"
  check "  and no app-push marker in the body" bash -c "! grep -q 'app-push' '$log.body'"
done

echo "case 6r: no App (GH_TOKEN_IS_APP empty) -> dispatched after the push as before, with the workflow token when one is given"
scenario r
export GH_TOKEN=gha-secret GH_WORKFLOW_TOKEN=wf-secret
run_prs <<< 'trivy 0.75.0'
unset GH_TOKEN GH_WORKFLOW_TOKEN
expect_row trivy action "opened, build-and-push.yml dispatched, security.yml dispatched"
check "both dispatched" [ "$(grep -c '^workflow run' "$log")" -eq 2 ]
check "  with the workflow token" [ "$(tok_of 'workflow run')" = wf-secret ]
check "  and the PR was created with GH_TOKEN" [ "$(tok_of 'pr create')" = gha-secret ]
check "the body says CI was dispatched" grep -q 'CI was started by dispatching' "$log.body"

echo "case 6s: a dry run in App mode prints no token and no dispatch"
scenario s
app_env; export DRY_RUN=1
run_prs <<< 'trivy 0.75.0'
unset DRY_RUN; app_off
check "exit 0" [ "$rc" -eq 0 ]
check "no secret in the output" bash -c "! grep -q 'app-secret\|wf-secret' '$out'"
check "no dispatch is printed, since none would be made" bash -c "! grep -q 'workflow run' '$out'"
check "nothing was run against GitHub" [ ! -s "$log" ]

echo
echo "$pass passed, $failures failed"
[ "$failures" -eq 0 ]
