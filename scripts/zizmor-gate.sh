#!/usr/bin/env bash
# The gate on zizmor's supply-chain audits, over zizmor's JSON output
# (`zizmor --format json`). security.yml's "Supply-chain audit (gate)" step runs
# it after zizmor has completed online; scripts/lint.sh runs it over the
# offline audits of the local tree.
#
#   zizmor --no-exit-codes --format json . > zizmor.json
#   ./scripts/zizmor-gate.sh zizmor.json
#
# Prints one line per finding of a gated audit and exits 1 when there is any.
# Every other finding is ignored here: zizmor's wider policy is reported, not
# gating (docs/adr/0003). The gated audits are the ones that say which
# repository and which release a pinned action really is:
#
#   impostor-commit           the SHA is in the named repository, not a fork's
#   ref-version-mismatch      the SHA is the commit of the `# vX` comment's tag
#   known-vulnerable-actions  the action version has a published advisory
#   unpinned-uses             every `uses:` is pinned by commit SHA
#   forbidden-uses            the owner is on .github/zizmor.yml's allowlist
#
# Only a complete audit passes: an input that is not zizmor's JSON array of
# findings is exit 2, never "no findings". (Whether the online audits ran at
# all is the caller's job: zizmor aborts on an API error and skips them without
# a token. security.yml insists on both.)
#
# Exit: 0 no gated finding; 1 at least one; 2 usage, or unreadable input.
set -euo pipefail

readonly GATED='["impostor-commit","ref-version-mismatch","known-vulnerable-actions","unpinned-uses","forbidden-uses"]'

usage() { echo "usage: ${0##*/} <zizmor-json-file>" >&2; exit 2; }
case "${1:-}" in -h|--help) usage ;; esac
[ "$#" -eq 1 ] || usage
[ -r "$1" ] || { echo "error: cannot read $1" >&2; exit 2; }

if ! jq -e 'type == "array" and all(.[]; type == "object" and (.ident | type) == "string")' "$1" >/dev/null 2>&1; then
  echo "error: $1 is not zizmor's JSON output (an array of findings)" >&2
  exit 2
fi

found=$(jq -r --argjson gated "$GATED" '
  .[] | select(.ident as $i | $gated | index($i))
  | "\(.ident): \(.locations[0].symbolic.key.Local.verbatim_path // "?"):\((.locations[0].concrete.location.start_point.row // -1) + 1): \(.desc // "")"
    + (if .url then " (\(.url))" else "" end)' "$1")

if [ -n "$found" ]; then
  while IFS= read -r line; do echo "::error::$line"; done <<<"$found"
  echo "error: $(grep -c . <<<"$found") supply-chain finding(s) from zizmor; fix by re-pinning the action or reverting the bump" >&2
  exit 1
fi
echo "zizmor supply-chain audits: no findings (${GATED//[\[\]\"]/})"
