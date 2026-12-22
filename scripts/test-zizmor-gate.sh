#!/usr/bin/env bash
# Offline tests for scripts/zizmor-gate.sh, the filter behind security.yml's
# "Supply-chain audit (gate)". zizmor's JSON is written by hand here, in the
# shape of `zizmor --format json` (v1): an array of findings, each with an
# `ident`, a `desc` and locations. No network, no zizmor.
#
#   ./scripts/test-zizmor-gate.sh       # run by scripts/lint.sh, so CI runs it too
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
gate="$here/zizmor-gate.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

# finding IDENT -- one finding as zizmor prints it, at row 41 (line 42).
finding() {
  jq -n --arg i "$1" '{ident: $i, desc: "a finding", url: ("https://docs.zizmor.sh/audits/#" + $i),
    locations: [{symbolic: {key: {Local: {verbatim_path: "./.github/workflows/x.yml"}}},
                 concrete: {location: {start_point: {row: 41, column: 3}}}}]}'
}
# run FILE -- sets rc and out.
run() { rc=0; out=$("$gate" "$1" 2>&1) || rc=$?; }
has() { grep -qF -- "$1" <<<"$out"; }

echo '[]' > "$work/empty.json"
run "$work/empty.json"
check "no findings passes" test "$rc" -eq 0

# Findings of audits that are reported, not gated, do not fail.
jq -s '.' <(finding template-injection) <(finding excessive-permissions) <(finding stale-action-refs) <(finding dangerous-triggers) > "$work/other.json"
run "$work/other.json"
check "findings of audits outside the gate pass" test "$rc" -eq 0

# Every gated audit fails on its own, with where it is.
for id in impostor-commit ref-version-mismatch known-vulnerable-actions unpinned-uses forbidden-uses; do
  jq -s '.' <(finding template-injection) <(finding "$id") > "$work/one.json"
  run "$work/one.json"
  check "$id fails" test "$rc" -eq 1
  check "$id is named with its file and line" has "$id: ./.github/workflows/x.yml:42:"
  check "$id is the only finding listed" test "$(grep -c '^::error::' <<<"$out")" -eq 1
done

jq -s '.' <(finding impostor-commit) <(finding unpinned-uses) > "$work/two.json"
run "$work/two.json"
check "two gated findings are both listed" test "$(grep -c '^::error::' <<<"$out")" -eq 2
check "the count is stated" has "2 supply-chain finding(s)"

# A finding with no location still fails, with a placeholder, not a crash.
echo '[{"ident": "impostor-commit", "desc": "d", "locations": []}]' > "$work/noloc.json"
run "$work/noloc.json"
check "a gated finding without a location fails" test "$rc" -eq 1

# Input that is not zizmor's output is never "no findings".
echo 'not json' > "$work/garbage.json"
run "$work/garbage.json"
check "non-JSON is exit 2" test "$rc" -eq 2
echo '{"findings": []}' > "$work/object.json"
run "$work/object.json"
check "a JSON object is exit 2" test "$rc" -eq 2
echo '[{"desc": "no ident"}]' > "$work/noident.json"
run "$work/noident.json"
check "a finding with no ident is exit 2" test "$rc" -eq 2
: > "$work/zero.json"
run "$work/zero.json"
check "an empty file (zizmor killed mid-write) is exit 2" test "$rc" -eq 2
run "$work/missing.json"
check "a missing file is exit 2" test "$rc" -eq 2
rc=0; "$gate" >/dev/null 2>&1 || rc=$?
check "no argument is exit 2" test "$rc" -eq 2

printf '\n%d passed, %d failed\n' "$pass" "$failures"
[ "$failures" -eq 0 ]
