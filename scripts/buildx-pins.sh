#!/usr/bin/env bash
# The BuildKit daemon and SBOM-generator images the workflows' docker buildx
# steps use, as digest-pinned references, from .github/tool-pins.env:
#
#   ./scripts/buildx-pins.sh >> "$GITHUB_OUTPUT"
#
# prints two `key=value` lines:
#
#   buildkit_image=moby/buildkit:v<BUILDKIT_VERSION>@sha256:<BUILDKIT_SHA256>
#   sbom_generator=docker/buildkit-syft-scanner:<SBOM_SCANNER_VERSION>@sha256:<SBOM_SCANNER_SHA256>
#
# for docker/setup-buildx-action's `driver-opts: image=...` and build-push-action's
# `attests: type=sbom,generator=...`. The tag stays in the reference for the
# reader; with a digest present the registry resolves by the digest alone.
#
# tool-pins.env is data, never sourced: exactly one strict `KEY=value` line per
# key, a dotted version or 64 hex digits and nothing else (no quotes, spaces,
# comment or carriage return), or this exits 1 before anything is printed --
# the same reading the other workflow steps that use a pin do inline.
# The pin-bump bot moves each version together with its digest (scripts/
# bump-pins.sh, units buildkit and sbom-scanner).
#
# BUILDX_PINS_FILE overrides the file, for scripts/test-buildx-pins.sh.
# Exit: 0 ok; 1 a pin missing or malformed; 2 usage.
set -euo pipefail

[ "$#" -eq 0 ] || { echo "usage: ${0##*/}   (reads .github/tool-pins.env; prints key=value lines)" >&2; exit 2; }
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
file=${BUILDX_PINS_FILE:-$here/../.github/tool-pins.env}

pin() { # KEY ERE WHAT -- the value on KEY's one line
  local lines
  lines=$(grep -E "^$1=" "$file" || true)
  if [ -z "$lines" ] || [ "$(printf '%s\n' "$lines" | wc -l)" -ne 1 ]; then
    echo "::error::$file must have exactly one $1= line" >&2; return 1
  fi
  printf '%s\n' "$lines" | grep -qxE "$1=$2" \
    || { echo "::error::$1 in $file is not $3" >&2; return 1; }
  printf '%s' "${lines#"$1="}"
}

bk_v=$(pin BUILDKIT_VERSION '[0-9]+(\.[0-9]+)+' 'a dotted version')
bk_d=$(pin BUILDKIT_SHA256 '[0-9a-f]{64}' 'a sha256')
sb_v=$(pin SBOM_SCANNER_VERSION '[0-9]+(\.[0-9]+)+' 'a dotted version')
sb_d=$(pin SBOM_SCANNER_SHA256 '[0-9a-f]{64}' 'a sha256')

printf 'buildkit_image=moby/buildkit:v%s@sha256:%s\n' "$bk_v" "$bk_d"
printf 'sbom_generator=docker/buildkit-syft-scanner:%s@sha256:%s\n' "$sb_v" "$sb_d"
