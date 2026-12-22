#!/usr/bin/env bash
# Offline tests for scripts/trivy-db-fresh.sh, the freshness check on the Trivy
# vulnerability and Java databases. No Trivy, no network: every input is a
# small `trivy version --format json` file written below, and the clock is
# pinned with --now so the result never depends on the day it runs.
#
#   ./scripts/test-trivy-db-fresh.sh        # run by scripts/lint.sh, so CI runs it too
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
tool="$here/trivy-db-fresh.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad() { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }

# 2026-12-21T12:00:00Z, the pinned "now".
NOW=1797854400

# run ARGS... -- sets rc and out (stdout+stderr).
run() { rc=0; out=$("$tool" "$@" 2>&1) || rc=$?; }
# expect WHAT WANT_RC [PATTERN] -- compare the last run().
expect() {
  local what=$1 want=$2 pat=${3:-}
  if [ "$rc" -ne "$want" ]; then bad "$what (exit $rc, want $want): $out"
  elif [ -n "$pat" ] && ! grep -qF -- "$pat" <<< "$out"; then bad "$what (output lacks '$pat'): $out"
  else ok "$what"; fi
}
# version_json FILE KEY UPDATED -- a `trivy version --format json` with one database.
version_json() {
  jq -n --arg key "$2" --arg u "$3" \
    '{Version: "0.70.0"} + {($key): {Version: 2, NextUpdate: "2099-01-01T00:00:00Z", UpdatedAt: $u, DownloadedAt: "2026-12-21T11:59:00.5Z"}}' > "$1"
}

echo "case 1: a database updated 6 hours ago -> fresh"
version_json "$work/a.json" VulnerabilityDB "2026-12-21T06:00:00Z"
run "$work/a.json" VulnerabilityDB 72 --now "$NOW"
expect "fresh vulnerability DB passes" 0 "VulnerabilityDB fresh"

echo "case 2: fractional seconds, as Go writes them"
version_json "$work/b.json" VulnerabilityDB "2026-12-21T06:12:41.123456789Z"
run "$work/b.json" VulnerabilityDB 72 --now "$NOW"
expect "fractional seconds parse" 0 "fresh"

echo "case 3: a +00:00 offset is read as UTC; any other offset is refused"
version_json "$work/c.json" VulnerabilityDB "2026-12-21T06:00:00+00:00"
run "$work/c.json" VulnerabilityDB 72 --now "$NOW"
expect "+00:00 passes" 0
version_json "$work/c2.json" VulnerabilityDB "2026-12-21T08:00:00+02:00"
run "$work/c2.json" VulnerabilityDB 72 --now "$NOW"
expect "a non-UTC offset fails closed" 1 "not a UTC RFC 3339 time"

echo "case 4: stale"
version_json "$work/d.json" VulnerabilityDB "2026-12-10T06:00:00Z"
run "$work/d.json" VulnerabilityDB 72 --now "$NOW"
expect "an 11-day-old DB fails" 1 "stale"
version_json "$work/d2.json" VulnerabilityDB "2026-12-18T11:59:00Z"
run "$work/d2.json" VulnerabilityDB 72 --now "$NOW"
expect "just over the limit fails" 1 "stale"
version_json "$work/d3.json" VulnerabilityDB "2026-12-18T12:01:00Z"
run "$work/d3.json" VulnerabilityDB 72 --now "$NOW"
expect "just under the limit passes" 0
run "$work/d3.json" VulnerabilityDB 24 --now "$NOW"
expect "the limit is the caller's" 1 "limit 24 h"

echo "case 5: the Java DB is read from its own section"
version_json "$work/e.json" JavaDB "2026-12-21T00:00:00Z"
run "$work/e.json" JavaDB 72 --now "$NOW"
expect "fresh Java DB passes" 0 "JavaDB fresh"
run "$work/e.json" VulnerabilityDB 72 --now "$NOW"
expect "a Java-only file does not satisfy the vulnerability DB" 1 "not in the version output"
jq -n '{Version: "0.70.0", VulnerabilityDB: {UpdatedAt: "2026-12-21T06:00:00Z"}, JavaDB: {UpdatedAt: "2026-01-01T00:00:00Z"}}' > "$work/e2.json"
run "$work/e2.json" JavaDB 72 --now "$NOW"
expect "a fresh vulnerability DB does not excuse a stale Java DB" 1 "JavaDB is stale"

echo "case 6: missing or unusable input fails closed"
run "$work/nope.json" VulnerabilityDB 72 --now "$NOW"
expect "no such file" 1 "cannot read"
: > "$work/empty.json"
run "$work/empty.json" VulnerabilityDB 72 --now "$NOW"
expect "an empty file" 1
echo '{"Version":"0.70.0"}' > "$work/nodb.json"
run "$work/nodb.json" VulnerabilityDB 72 --now "$NOW"
expect "no database section" 1 "not in the version output"
echo '{"VulnerabilityDB":{"Version":2}}' > "$work/nots.json"
run "$work/nots.json" VulnerabilityDB 72 --now "$NOW"
expect "no UpdatedAt" 1 "UpdatedAt is missing"
echo '{"VulnerabilityDB":{"UpdatedAt":null}}' > "$work/null.json"
run "$work/null.json" VulnerabilityDB 72 --now "$NOW"
expect "a null UpdatedAt" 1 "UpdatedAt is missing"
version_json "$work/zero.json" VulnerabilityDB "0001-01-01T00:00:00Z"
run "$work/zero.json" VulnerabilityDB 72 --now "$NOW"
expect "Go's zero time" 1 "zero time"
version_json "$work/junk.json" VulnerabilityDB "yesterday"
run "$work/junk.json" VulnerabilityDB 72 --now "$NOW"
expect "an unparsable time" 1 "not a UTC RFC 3339 time"
echo '[1,2]' > "$work/arr.json"
run "$work/arr.json" VulnerabilityDB 72 --now "$NOW"
expect "a JSON array" 1

echo '{"VulnerabilityDB":{"UpdatedAt":"2020-01-01T00:00:00Z"}}{"VulnerabilityDB":{"UpdatedAt":"2026-12-21T06:00:00Z"}}' > "$work/multi1.json"
run "$work/multi1.json" VulnerabilityDB 72 --now "$NOW"
expect "a stale document followed by a fresh one" 1 "2 JSON documents"
echo '{"Version":"0.70.0"}{"VulnerabilityDB":{"UpdatedAt":"2026-12-21T06:00:00Z"}}' > "$work/multi2.json"
run "$work/multi2.json" VulnerabilityDB 72 --now "$NOW"
expect "a section-less document followed by a fresh one" 1 "2 JSON documents"

echo "case 7: a time in the future is refused"
version_json "$work/f.json" VulnerabilityDB "2026-12-22T12:00:00Z"
run "$work/f.json" VulnerabilityDB 72 --now "$NOW"
expect "a future UpdatedAt" 1 "in the future"
version_json "$work/f2.json" VulnerabilityDB "2026-12-21T12:02:00Z"
run "$work/f2.json" VulnerabilityDB 72 --now "$NOW"
expect "two minutes of clock skew is tolerated" 0

echo "case 8: usage errors exit 2"
run "$work/a.json" VulnerabilityDB
expect "too few arguments" 2
run "$work/a.json" OtherDB 72
expect "unknown database" 2
run "$work/a.json" VulnerabilityDB 0
expect "zero hours" 2
run "$work/a.json" VulnerabilityDB 7x
expect "non-numeric hours" 2
run "$work/a.json" VulnerabilityDB 72 --now soon
expect "a non-numeric --now" 2

echo "case 9: the real clock is used without --now"
real=$(date -u +%Y-%m-%dT%H:%M:%SZ)
version_json "$work/g.json" VulnerabilityDB "$real"
run "$work/g.json" VulnerabilityDB 72
expect "a database updated just now passes" 0

printf '%s checks passed, %s failed\n' "$pass" "$failures"
[ "$failures" -eq 0 ]
