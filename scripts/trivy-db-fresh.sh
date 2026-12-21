#!/usr/bin/env bash
# Is a Trivy database recent enough to scan with? Fails closed.
#
#   trivy version --format json --cache-dir DIR > version.json
#   ./scripts/trivy-db-fresh.sh version.json VulnerabilityDB 72
#   ./scripts/trivy-db-fresh.sh version.json JavaDB 72 [--now EPOCH_SECONDS]
#
# Reads the `UpdatedAt` of one database section of `trivy version --format
# json` (VulnerabilityDB or JavaDB) -- the time Aqua built that database, not
# the time it was downloaded -- and compares it with MAX_HOURS. build-image.yml
# runs it after every download attempt, so a registry that serves an old
# snapshot (a pull-through cache that stopped refreshing) is treated like one
# that could not be reached: the next repository is tried, and when none is
# fresh the job fails before any scan runs. Without it a scan against a
# months-old database passes with "no findings" and publishes.
#
# Exit status: 0 fresh (one line on stdout: version, updated, next update,
# downloaded, age in hours), 1 stale, missing, unreadable or unparsable (the
# reason on stderr), 2 usage. Nothing is ever read as "fresh" by default.
#
# Timestamps are Go RFC 3339, e.g. 2026-11-24T06:12:41.123456789Z. jq's
# fromdateiso8601 rejects fractional seconds, so they are stripped, and a
# "+00:00" offset is read as Z; any other offset is refused rather than
# guessed at. A time more than five minutes in the future is refused too (a
# wrong clock or a corrupt file must not read as fresh).
set -Eeuo pipefail

die() { printf 'trivy-db-fresh: %s\n' "$*" >&2; exit 1; }
usage() { printf 'usage: %s VERSION_JSON {VulnerabilityDB|JavaDB} MAX_HOURS [--now EPOCH]\n' "${0##*/}" >&2; exit 2; }

[ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ] && { sed -n '2,/^set /p' "$0" | sed '$d;s/^# \{0,1\}//'; exit 0; }
[ "$#" -eq 3 ] || [ "$#" -eq 5 ] || usage
file=$1 key=$2 max_hours=$3; shift 3
now=""
if [ "$#" -gt 0 ]; then
  [ "$1" = "--now" ] || usage
  now=$2
  [[ "$now" =~ ^[0-9]+$ ]] || usage
fi
case "$key" in VulnerabilityDB | JavaDB) ;; *) usage ;; esac
[[ "$max_hours" =~ ^[1-9][0-9]{0,5}$ ]] || { printf 'trivy-db-fresh: MAX_HOURS must be a positive integer, got "%s"\n' "$max_hours" >&2; exit 2; }
command -v jq >/dev/null || die "jq not found"
[ -r "$file" ] || die "cannot read $file"

# One jq program: requires exactly one JSON document (read through `inputs`;
# jq runs a filter once per document and exits 0 if a later one prints, so
# several documents could hide an error), validates the section and the
# timestamp, and prints a tab-separated line (version, updated, next,
# downloaded, age in hours) or fails with the reason as its error text.
if ! line=$(jq -ner --arg key "$key" --argjson max "$max_hours" \
    --argjson now "${now:-null}" '
  def ts($v):
    if ($v | type) != "string" then error("\($key).UpdatedAt is missing") else . end
    | ($v | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z")) as $s
    | if ($s | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")) then ($s | fromdateiso8601)
      else error("\($key).UpdatedAt is not a UTC RFC 3339 time: \($v)") end;
  ([inputs] | if length != 1 then error("\(length) JSON documents in the version output, want exactly one") else .[0] end) as $doc
  | ($doc | if type == "object" then .[$key] else null end) as $db
  | if ($db | type) != "object" then error("\($key) is not in the version output (no database on disk?)") else . end
  | ts($db.UpdatedAt) as $u
  | (if $now == null then (now | floor) else $now end) as $n
  | (($n - $u) / 3600) as $age
  | if $u < 1000000000 then error("\($key).UpdatedAt is the zero time")
    elif $age < -0.0834 then error("\($key).UpdatedAt \($db.UpdatedAt) is in the future")
    elif $age > $max then error("\($key) is stale: updated \($db.UpdatedAt), \($age | floor) h old, limit \($max) h (next update was due \($db.NextUpdate // "unknown"))")
    else [($db.Version // "?" | tostring), $db.UpdatedAt, ($db.NextUpdate // "?"), ($db.DownloadedAt // "?"), ($age * 10 | floor / 10 | tostring)] | @tsv end
  ' "$file" 2>&1); then
  line=${line#jq: error*: }
  die "${line%% at <*}"
fi
IFS=$'\t' read -r version updated next downloaded age <<< "$line"
printf '%s fresh: version %s, updated %s (%s h ago, limit %s h), next update %s, downloaded %s\n' \
  "$key" "$version" "$updated" "$age" "$max_hours" "$next" "$downloaded"
