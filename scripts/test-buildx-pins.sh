#!/usr/bin/env bash
# Offline tests for scripts/buildx-pins.sh, which reads the BuildKit and
# SBOM-generator pins out of .github/tool-pins.env, and for the wiring that
# makes every docker buildx step in the workflows use them: no builder from the
# action's floating default image, no `sbom: true` (whose generator image is
# a floating tag too). The wiring check runs over the real workflows, and over
# copies with one defect planted each, which it must refuse.
#
#   ./scripts/test-buildx-pins.sh       # run by scripts/lint.sh, so CI runs it too
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$here/.." && pwd)
reader="$here/buildx-pins.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

D1=$(printf 'a%.0s' $(seq 64)); D2=$(printf 'b%.0s' $(seq 64))
good() {
  printf '%s\n' '# a comment' 'GITLEAKS_VERSION=8.30.1' "BUILDKIT_VERSION=0.35.2" "BUILDKIT_SHA256=$D1" \
    "SBOM_SCANNER_VERSION=1.13.0" "SBOM_SCANNER_SHA256=$D2"
}
# read_pins FILE -- sets rc and out.
read_pins() { rc=0; out=$(BUILDX_PINS_FILE="$1" "$reader" 2>&1) || rc=$?; }

good > "$work/ok.env"
read_pins "$work/ok.env"
check "a good file: exit 0" [ "$rc" -eq 0 ]
check "  the builder image, tag and digest" grep -qx "buildkit_image=moby/buildkit:v0.35.2@sha256:$D1" <<<"$out"
check "  the SBOM generator image, tag and digest" grep -qx "sbom_generator=docker/buildkit-syft-scanner:1.13.0@sha256:$D2" <<<"$out"
check "  exactly those two lines" [ "$(wc -l <<<"$out" | tr -d ' ')" -eq 2 ]

# Every key is required, exactly once, and strictly shaped.
for key in BUILDKIT_VERSION BUILDKIT_SHA256 SBOM_SCANNER_VERSION SBOM_SCANNER_SHA256; do
  good | grep -v "^$key=" > "$work/missing.env"
  read_pins "$work/missing.env"
  check "$key missing: exit 1" [ "$rc" -eq 1 ]
  check "  and it is named" grep -q "exactly one $key=" <<<"$out"
  { good; grep "^$key=" "$work/ok.env"; } > "$work/twice.env"
  read_pins "$work/twice.env"
  check "$key twice: exit 1" [ "$rc" -eq 1 ]
done
good | sed "s/^BUILDKIT_VERSION=.*/BUILDKIT_VERSION=latest/" > "$work/v.env";               read_pins "$work/v.env";  check "a version that is not dotted numbers: exit 1" [ "$rc" -eq 1 ]
good | sed "s/^BUILDKIT_VERSION=.*/BUILDKIT_VERSION=0.35.2 # pinned/" > "$work/c.env";      read_pins "$work/c.env";  check "a trailing comment: exit 1" [ "$rc" -eq 1 ]
good | sed 's/^BUILDKIT_VERSION=.*/BUILDKIT_VERSION="0.35.2"/' > "$work/q.env";             read_pins "$work/q.env";  check "a quoted value: exit 1" [ "$rc" -eq 1 ]
good | sed "s/^BUILDKIT_SHA256=.*/BUILDKIT_SHA256=sha256:$D1/" > "$work/p.env";             read_pins "$work/p.env";  check "a digest with its sha256: prefix: exit 1" [ "$rc" -eq 1 ]
good | sed "s/^BUILDKIT_SHA256=.*/BUILDKIT_SHA256=${D1:1}/" > "$work/s.env";                read_pins "$work/s.env";  check "a 63-digit digest: exit 1" [ "$rc" -eq 1 ]
good | sed "s/^SBOM_SCANNER_SHA256=.*/SBOM_SCANNER_SHA256=$(printf 'A%.0s' $(seq 64))/" > "$work/u.env"; read_pins "$work/u.env"; check "an upper-case digest: exit 1" [ "$rc" -eq 1 ]
good | sed "s/\$/\r/" > "$work/crlf.env";                                                    read_pins "$work/crlf.env"; check "carriage returns: exit 1" [ "$rc" -eq 1 ]
read_pins "$work/absent.env"
check "no file: exit 1" [ "$rc" -eq 1 ]
rc=0; "$reader" extra >/dev/null 2>&1 || rc=$?
check "an argument: exit 2" [ "$rc" -eq 2 ]

# The real file.
rc=0; out=$("$reader" 2>&1) || rc=$?
check "the repository's tool-pins.env reads" [ "$rc" -eq 0 ]

# --- the wiring ------------------------------------------------------------------
# wiring DIR -- every workflow in DIR/.github/workflows: each job that runs
# docker/setup-buildx-action first reads the pins and gives the action
# `driver-opts: image=<the pinned builder>`; no `sbom:` input; every
# `attests:` that asks for an SBOM names the pinned generator. Prints each
# problem; exit 1 when there is one.
wiring() {
  local f
  for f in "$1"/.github/workflows/*.yml; do
    awk -v f="$(basename "$f")" '
      function endstep() {
        if (setup && !opts) { printf "%s:%d: setup-buildx-action without driver-opts: image=${{ steps.pins.outputs.buildkit_image }}\n", f, setup; bad = 1 }
        if (setup && !pins) { printf "%s:%d: setup-buildx-action before the job read the BuildKit pins\n", f, setup; bad = 1 }
        if (att && !gen)    { printf "%s:%d: an SBOM attestation without the pinned generator\n", f, att; bad = 1 }
        setup = 0; opts = 0; att = 0; gen = 0
      }
      /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { endstep(); pins = 0 }
      /^      - name:/ { endstep() }
      /\.\/scripts\/buildx-pins\.sh >> "\$GITHUB_OUTPUT"/ { pins = 1 }
      /uses: docker\/setup-buildx-action@/ { setup = NR }
      /driver-opts: image=\$\{\{ steps\.pins\.outputs\.buildkit_image \}\}$/ { opts = 1 }
      /^[[:space:]]+sbom:/ { printf "%s:%d: sbom: runs the generator image'"'"'s floating default; use attests: type=sbom,generator=<pinned>\n", f, NR; bad = 1 }
      /^[[:space:]]+attests:.*type=sbom/ { att = NR }
      /generator=\$\{\{ steps\.pins\.outputs\.sbom_generator \}\}/ { gen = 1 }
      END { endstep(); exit bad }' "$f" || return 1
  done
}
uses=$(grep -l 'docker/setup-buildx-action@' "$repo"/.github/workflows/*.yml | wc -l | tr -d ' ')
check "the workflows that set up buildx are found ($uses files)" [ "$uses" -ge 3 ]
rc=0; out=$(wiring "$repo" 2>&1) || rc=$?
check "every setup-buildx-action uses the pinned builder, after reading the pins" [ "$rc" -eq 0 ]
[ "$rc" -eq 0 ] || printf '%s\n' "$out"
# shellcheck disable=SC2016  # a literal ${{ }} expression, not a shell variable
check "  the push attaches an SBOM from the pinned generator" grep -q 'generator=${{ steps.pins.outputs.sbom_generator }}' "$repo/.github/workflows/build-image.yml"

# plant NAME SED-EXPRESSION FILE -- a copy of the workflows with one defect.
plant() {
  rm -rf "$work/plant"; mkdir -p "$work/plant/.github"
  cp -R "$repo/.github/workflows" "$work/plant/.github/workflows"
  sed -E -i.bak "$2" "$work/plant/.github/workflows/$3"
  rm -f "$work/plant/.github/workflows/"*.bak
  rc=0; out=$(wiring "$work/plant" 2>&1) || rc=$?
  check "$1: refused" [ "$rc" -eq 1 ]
}
plant "a setup-buildx-action with its driver-opts removed" '/driver-opts: image=/d' build-and-push.yml
check "  and the file and the reason are named" grep -q 'build-and-push.yml:[0-9]*: setup-buildx-action without driver-opts' <<<"$out"
plant "a builder image that is not the pinned one" 's|driver-opts: image=.*|driver-opts: image=moby/buildkit:latest|' published-audit.yml
# shellcheck disable=SC2016  # sed patterns, not shell variables
plant "pins read after the builder is set up" 's|\./scripts/buildx-pins\.sh >> "\$GITHUB_OUTPUT"|true|' published-audit.yml
check "  the order is named" grep -q 'before the job read the BuildKit pins' <<<"$out"
plant "sbom: true back on the push" 's|^( +)attests: type=sbom,generator=.*|\1sbom: true|' build-image.yml
check "  names the floating default" grep -q 'sbom: runs the generator' <<<"$out"
plant "an SBOM attestation with a generator that is not the pinned one" 's|generator=\$\{\{ steps\.pins\.outputs\.sbom_generator \}\}|generator=docker/buildkit-syft-scanner:stable-1|' build-image.yml

printf '\n%d passed, %d failed\n' "$pass" "$failures"
[ "$failures" -eq 0 ]
