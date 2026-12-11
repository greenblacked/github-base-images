#!/usr/bin/env bash
# Offline tests for scripts/image-lifecycle.sh. No network: endoflife.date's
# v1 API, Docker Hub's tag API and MCR's tag list are answered from fixtures
# in their real shapes, and the script refuses to reach the network for a URL
# with no fixture. The `prs` cases push to a local bare repository with real
# git, answer the read-only gh queries from canned files and log every write
# through a fake gh.
#
#   ./scripts/test-image-lifecycle.sh    # run by scripts/lint.sh, so CI runs it too
#
# The tests run on a copy of this repository as it is, with the lifecycle
# state emptied and a fixed, synthetic "today" (TODAY below). Every version
# is derived from the copy -- the "next" Python line is the newest Python
# image's plus one minor, and so on -- so the tests keep passing as the real
# catalog moves on.
#
# SC2016 throughout: check strings and jq programs are single-quoted on purpose.
# shellcheck disable=SC2016
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$here/.." && pwd)
lc="$here/image-lifecycle.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }
# What a check prints is kept out of the way, and shown only when it fails.
check() {
  local what="$1"; shift
  if "$@" > "$work/check.log" 2>&1; then ok "$what"; else bad "$what"; sed 's/^/       | /' "$work/check.log" | head -20; fi
}

TODAY=2030-06-01
day() { jq -rn --arg d "$TODAY" --argjson n "$1" '$d + "T00:00:00Z" | fromdateiso8601 + $n * 86400 | strftime("%Y-%m-%d")'; }
unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY DRY_RUN BASE_BRANCH LIFECYCLE_GH_STUB LIFECYCLE_RESULTS
# A run's token mode comes from the workflow, never from the caller's shell.
unset GH_TOKEN GH_TOKEN_IS_APP GH_WORKFLOW_TOKEN BOT_APP_SLUG

# --- the base tree --------------------------------------------------------------
base="$work/base"; mkdir -p "$base"
(cd "$repo" && git ls-files -co --exclude-standard | tar cf - -T -) | tar xmf - -C "$base"
echo '[]' > "$base/.github/lifecycle.json"
"$lc" render --root "$base"
"$lc" members --root "$base" > "$work/members.tsv"
new_tree() { rm -rf "${work:?}/$1"; cp -a "$base" "$work/$1"; printf '%s' "$work/$1"; }

# Per family: the newest and oldest image and cycle, and the next lines.
fam_newest() { awk -F'\t' -v f="$1" '$2 == f { c = $3 } END { print c }' "$work/members.tsv"; }
fam_oldest_img() { awk -F'\t' -v f="$1" '$2 == f { print $1; exit }' "$work/members.tsv"; }
fam_newest_img() { awk -F'\t' -v f="$1" '$2 == f { c = $1 } END { print c }' "$work/members.tsv"; }
minor_up() { printf '%s.%s' "${1%%.*}" "$(( ${1#*.} + 1 ))"; }
PY=$(minor_up "$(fam_newest python)");  PY_IMG="ci-python${PY//./}"
PHP=$(minor_up "$(fam_newest php)");    PHP_IMG="ci-php${PHP//./}"
RB=$(minor_up "$(fam_newest ruby)");    RB_IMG="ci-ruby${RB//./}"
NODE=$(( $(fam_newest node) + 2 ));     NODE_IMG="ci-node$NODE"
NODE_ODD=$(( $(fam_newest node) + 1 ))
JAVA=$(( $(fam_newest java) + 4 ));     JAVA_IMG="ci-java$JAVA"
JAVA_NONLTS=$(( $(fam_newest java) + 2 ))
NET=$(( $(fam_newest dotnet) + 1 ));    NET_IMG="ci-dotnet$NET"
OLD_NODE=$(fam_oldest_img node); OLD_NODE_CYC=$(awk -F'\t' -v i="$OLD_NODE" '$1 == i { print $3 }' "$work/members.tsv")
NEW_NODE=$(fam_newest_img node)
for v in PY PHP RB NODE JAVA NET OLD_NODE NEW_NODE; do [ -n "${!v}" ] || { echo "no $v in the tree" >&2; exit 1; }; done
[ "$OLD_NODE" != "$NEW_NODE" ] || { echo "these tests need two Node images" >&2; exit 1; }

# --- fixtures -------------------------------------------------------------------
# fixtures NAME -- a fresh fixture directory: every family's endoflife.date
# product lists one release per image in the tree, supported until 2040;
# Debian 13 (trixie) and Ubuntu 26.04 (resolute) are the newest released.
fixtures() {
  fx="$work/fx-$1"; rm -rf "$fx"; mkdir -p "$fx"; : > "$fx/urls"
  local fam product
  for fam in python node php ruby java dotnet; do
    case "$fam" in node) product=nodejs ;; java) product=eclipse-temurin ;; *) product=$fam ;; esac
    awk -F'\t' -v f="$fam" '$2 == f { print $3 }' "$work/members.tsv" \
      | jq -R --arg fam "$fam" '{name: ., codename: null, label: ., releaseDate: "2020-01-01",
             isLts: (if $fam == "dotnet" then (tonumber % 2 == 0) else true end), ltsFrom: "2020-01-01",
             isEoas: false, eoasFrom: null, isEol: false, eolFrom: "2040-12-31", isMaintained: true,
             latest: {name: (. + ".0"), date: "2020-01-01", link: null}}' | jq -s . > "$fx/rel-$product.json"
  done
  jq -n '[{name: "12", codename: "Bookworm", label: "12 (Bookworm)", releaseDate: "2023-06-10", isLts: false, eolFrom: "2028-06-30", isEol: false},
          {name: "13", codename: "Trixie", label: "13 (Trixie)", releaseDate: "2025-08-09", isLts: false, eolFrom: "2035-06-30", isEol: false},
          {name: "14", codename: "Forky", label: "14 (Forky)", releaseDate: "2099-01-01", isLts: false, eolFrom: null, isEol: false}]' > "$fx/rel-debian.json"
  jq -n '[{name: "24.04", codename: "Noble Numbat", label: "24.04 LTS", releaseDate: "2024-04-25", isLts: true, eolFrom: "2029-05-31", isEol: false},
          {name: "25.10", codename: "Questing Quokka", label: "25.10", releaseDate: "2025-10-09", isLts: false, eolFrom: "2026-07-01", isEol: true},
          {name: "26.04", codename: "Resolute Raccoon", label: "26.04 LTS", releaseDate: "2026-04-23", isLts: true, eolFrom: "2031-05-29", isEol: false},
          {name: "28.04", codename: "Something Else", label: "28.04 LTS", releaseDate: "2099-04-20", isLts: true, eolFrom: null, isEol: false}]' > "$fx/rel-ubuntu.json"
  echo '{"name": "dotnet/sdk", "tags": []}' > "$fx/mcr.json"
  printf '%s %s\n' "https://mcr.microsoft.com/v2/dotnet/sdk/tags/list" mcr.json >> "$fx/urls"
}
serve() { printf '%s %s\n' "$1" "$2" >> "$fx/urls"; }
# release PRODUCT JSON-OBJECT -- add (or replace by name) one release
release() {
  jq --argjson r "$2" 'map(select(.name != $r.name)) + [{codename: null, isLts: false, ltsFrom: null, isEol: false,
     eolFrom: "2040-12-31", latest: null, isMaintained: true} + $r]' "$fx/rel-$1.json" > "$fx/r.tmp" && mv "$fx/r.tmp" "$fx/rel-$1.json"
}
# set_rel PRODUCT NAME FIELD JSON-VALUE
set_rel() {
  jq --arg n "$2" --arg f "$3" --argjson v "$4" 'map(if .name == $n then .[$f] = $v else . end)' "$fx/rel-$1.json" \
    > "$fx/r.tmp" && mv "$fx/r.tmp" "$fx/rel-$1.json"
}
# Finalise: each product in the v1 API's wrapper, served at its URL, unless
# the case has already served that URL (an @fail, a malformed body).
publish_eol() {
  local f p url
  for f in "$fx"/rel-*.json; do
    p=${f##*/rel-}; p=${p%.json}; url="https://endoflife.date/api/v1/products/$p/"
    grep -q "^$url " "$fx/urls" && continue
    jq --arg p "$p" '{schema_version: "1.2.0", generated_at: "2030-06-01T00:00:00+00:00", last_modified: "2030-05-31T00:00:00+00:00",
       result: {name: $p, label: $p, category: "lang", releases: .}}' "$f" > "$fx/eol-$p.json"
    serve "$url" "eol-$p.json"
  done
}
# hub REPO TAG ARCH... -- Docker Hub's tag endpoint for an existing tag.
hub() {
  local repo_="$1" tag="$2" f; shift 2
  f="hub-$repo_-$tag.json"
  printf '%s\n' "$@" | jq -R '{architecture: ., os: "linux", status: "active"}' \
    | jq -s --arg t "$tag" '{name: $t, tag_status: "active", images: .}' > "$fx/$f"
  serve "https://hub.docker.com/v2/repositories/library/$repo_/tags/$tag" "$f"
}
hub404()  { serve "https://hub.docker.com/v2/repositories/library/$1/tags/$2" @404; }
hubfail() { serve "https://hub.docker.com/v2/repositories/library/$1/tags/$2" @fail; }
mcr_tags() { jq '.tags += $ARGS.positional' "$fx/mcr.json" --args "$@" < /dev/null > "$fx/m.tmp" && mv "$fx/m.tmp" "$fx/mcr.json"; }

# plan_run TREE -- sets rc, out (JSON lines), err.
plan_run() {
  publish_eol
  out="$work/plan.out"; err="$work/plan.err"; rc=0
  LIFECYCLE_FIXTURES="$fx" LIFECYCLE_TODAY="$TODAY" "$lc" plan --root "$1" > "$out" 2> "$err" || rc=$?
}
acts() { jq -r '.action + " " + .image' "$out" | sort | paste -sd, -; }
has_act() { jq -e --arg a "$1" --arg i "$2" 'select(.action == $a and .image == $i)' "$out" >/dev/null 2>&1; }
act_field() { jq -r --arg a "$1" --arg i "$2" --arg f "$3" 'select(.action == $a and .image == $i) | .[$f] | tostring' "$out"; }
warned() { grep -q "^warning: .*$1" "$err"; }
no_warnings() { ! grep -q '^warning:' "$err"; }
# state TREE JSON-ARRAY -- the lifecycle record, rendered into the docs.
state() { echo "$2" > "$1/.github/lifecycle.json"; "$lc" render --root "$1"; }
dep_entry() { # IMAGE EOL ANNOUNCED [STATE]
  jq -nc --arg i "$1" --arg e "$2" --arg a "$3" --arg s "${4:-deprecated}" --arg succ "$NEW_NODE" \
    '{image: $i, state: $s, runtime: "Node.js x", eol: $e, announced: $a, successor: $succ, notice: ("deprecated-" + $i)}'
}

# ================================================================================
echo "plan 1: nothing due"
t=$(new_tree p1); fixtures p1
plan_run "$t"
check "exit 0" [ "$rc" -eq 0 ]
check "no action" [ ! -s "$out" ]
check "no warning: go, rust and the tool images are never looked up" no_warnings
check "the exempt images are not family members" bash -c "! grep -qE '^ci-(go|rust|tools|cloud|security|db)	' '$work/members.tsv'"

echo "plan 2: a new Python line, GA on Docker Hub for both architectures -> added"
t=$(new_tree p2); fixtures p2
release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"
hub python "$PY-slim-trixie" amd64 arm64 arm 386
plan_run "$t"
check "exit 0, no warning" bash -c "[ $rc -eq 0 ] && ! grep -q '^warning:' '$err'"
check "add $PY_IMG" [ "$(acts)" = "add $PY_IMG" ]
check "  on python:$PY-slim-trixie (the newest Debian stable)" [ "$(act_field add "$PY_IMG" upstream)" = "python:$PY-slim-trixie" ]
check "  keyed by its upstream" [ "$(act_field add "$PY_IMG" key)" = "python:$PY-slim-trixie" ]

echo "plan 3: only a release candidate tag -> not added, silently"
t=$(new_tree p3); fixtures p3
release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"
hub404 python "$PY-slim-trixie"
plan_run "$t"
check "no action" [ ! -s "$out" ]
check "no warning: not yet is not a problem" no_warnings
check "the log says it is not published yet" grep -q "python:$PY-slim-trixie is not published" "$err"
check "  and a notice says the line is waiting for that tag, so the wait is visible" \
  grep -q "^notice: python $PY is released and supported upstream, but not yet published as python:$PY-slim-trixie for both" "$err"

echo "plan 4: the tag exists for amd64 only -> not added"
t=$(new_tree p4); fixtures p4
release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"
hub python "$PY-slim-trixie" amd64
plan_run "$t"
check "no action" [ ! -s "$out" ]
check "the log says why" grep -q 'not for both linux/amd64 and linux/arm64' "$err"

echo "plan 5: a line endoflife.date lists before its release date -> not added, not even probed"
t=$(new_tree p5); fixtures p5
release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day 10)\"}"
plan_run "$t"
check "no action, and no warning (a probe would have hit a URL with no fixture)" bash -c "[ ! -s '$out' ] && ! grep -q '^warning:' '$err'"

echo "plan 6: a registry error is a warning, never an add"
t=$(new_tree p6); fixtures p6
release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"
hubfail python "$PY-slim-trixie"
plan_run "$t"
check "exit 0, no action" bash -c "[ $rc -eq 0 ] && [ ! -s '$out' ]"
check "a warning names the tag" warned "did not answer for python:$PY-slim-trixie"

echo "plan 7: Node.js -- even majors once LTS; odd majors never"
t=$(new_tree p7); fixtures p7
release nodejs "{\"name\": \"$NODE\", \"releaseDate\": \"$(day -150)\", \"ltsFrom\": \"$(day 1)\"}"
release nodejs "{\"name\": \"$NODE_ODD\", \"releaseDate\": \"$(day -200)\"}"
hub node "$NODE-trixie-slim" amd64 arm64
plan_run "$t"
check "the day before its LTS date: not added" [ ! -s "$out" ]
check "  and nothing probed for the odd major" no_warnings
set_rel nodejs "$NODE" ltsFrom "\"$TODAY\""
sed -i.bak '/endoflife.date/d' "$fx/urls"
plan_run "$t"
check "on its LTS date: add $NODE_IMG" [ "$(acts)" = "add $NODE_IMG" ]
check "  on node:$NODE-trixie-slim" [ "$(act_field add "$NODE_IMG" upstream)" = "node:$NODE-trixie-slim" ]

echo "plan 8: Java -- LTS only, on the newest Ubuntu LTS when Temurin has no Debian tag"
t=$(new_tree p8); fixtures p8
release eclipse-temurin "{\"name\": \"$JAVA_NONLTS\", \"releaseDate\": \"$(day -60)\", \"isLts\": false}"
plan_run "$t"
check "a non-LTS release: not added" [ ! -s "$out" ]
release eclipse-temurin "{\"name\": \"$JAVA\", \"releaseDate\": \"$(day -20)\", \"isLts\": true}"
hub404 eclipse-temurin "$JAVA-jdk-trixie"
hub eclipse-temurin "$JAVA-jdk-resolute" amd64 arm64 ppc64le s390x
sed -i.bak '/endoflife.date/d' "$fx/urls"
plan_run "$t"
check "an LTS release: add $JAVA_IMG" [ "$(acts)" = "add $JAVA_IMG" ]
check "  on eclipse-temurin:$JAVA-jdk-resolute" [ "$(act_field add "$JAVA_IMG" upstream)" = "eclipse-temurin:$JAVA-jdk-resolute" ]
check "  codename resolute, so the line is resolute-v1" [ "$(act_field add "$JAVA_IMG" codename)" = resolute ]
check "  only the two probes it needed (28.04 is not released yet, 25.10 is not LTS)" bash -c "! grep -q 'no fixture' '$err'"
check "  and no waiting notice once it is added" bash -c "! grep -q '^notice:' '$err'"

echo "plan 9: an error on the Debian probe stops there -- Ubuntu is not tried on a guess"
t=$(new_tree p9); fixtures p9
release eclipse-temurin "{\"name\": \"$JAVA\", \"releaseDate\": \"$(day -20)\", \"isLts\": true}"
hubfail eclipse-temurin "$JAVA-jdk-trixie"
plan_run "$t"
check "no action" [ ! -s "$out" ]
check "a warning names the tag" warned "did not answer for eclipse-temurin:$JAVA-jdk-trixie"
check "resolute was not probed (it has no fixture, so a probe would say so)" bash -c "! grep -q 'no fixture' '$err'"

echo "plan 10: .NET -- MCR's floating tag exists from the first preview; only a GA SDK tag counts"
t=$(new_tree p10); fixtures p10
release dotnet "{\"name\": \"$NET\", \"releaseDate\": \"$(day -5)\", \"isLts\": false}"
mcr_tags "$NET.0-resolute" "$NET.0-resolute-amd64" "$NET.0-resolute-arm64v8" "$NET.0.100-rc.2-resolute" "$NET.0.100-preview.7-resolute"
plan_run "$t"
check "RC: not added" [ ! -s "$out" ]
check "  with no warning" no_warnings
check "  but a notice naming both tags it looked for (newest Debian, then newest Ubuntu LTS)" \
  grep -q "^notice: dotnet $NET .* not yet published as mcr.microsoft.com/dotnet/sdk:$NET.0-trixie-slim or mcr.microsoft.com/dotnet/sdk:$NET.0-resolute for" "$err"
mcr_tags "$NET.0.100-resolute"
plan_run "$t"
check "GA: add $NET_IMG" [ "$(acts)" = "add $NET_IMG" ]
check "  on mcr.microsoft.com/dotnet/sdk:$NET.0-resolute (no trixie-slim tag)" \
  [ "$(act_field add "$NET_IMG" upstream)" = "mcr.microsoft.com/dotnet/sdk:$NET.0-resolute" ]
check "  STS" [ "$(act_field add "$NET_IMG" lts)" = false ]
jq '.tags |= map(select(. != "'"$NET"'.0-resolute-arm64v8"))' "$fx/mcr.json" > "$fx/m" && mv "$fx/m" "$fx/mcr.json"
plan_run "$t"
check "no arm64 tag: not added" [ ! -s "$out" ]

echo "plan 11: deprecation from 120 days before end of support"
t=$(new_tree p11); fixtures p11
set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day 121)\""
plan_run "$t"
check "121 days before: nothing" [ ! -s "$out" ]
set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day 120)\""
sed -i.bak '/endoflife.date/d' "$fx/urls"
plan_run "$t"
check "120 days before: deprecate $OLD_NODE" [ "$(acts)" = "deprecate $OLD_NODE" ]
check "  with its end of support" [ "$(act_field deprecate "$OLD_NODE" eol)" = "$(day 120)" ]
check "  and the newest Node image as the successor" [ "$(act_field deprecate "$OLD_NODE" successor)" = "$NEW_NODE" ]

echo "plan 12: an announced deprecation is not announced again; a moved date is"
state "$t" "[$(dep_entry "$OLD_NODE" "$(day 120)" "$(day -3)")]"
plan_run "$t"
check "same date on record: nothing" [ ! -s "$out" ]
state "$t" "[$(dep_entry "$OLD_NODE" "$(day 100)" "$(day -3)")]"
plan_run "$t"
check "a different date on record: deprecate again" [ "$(acts)" = "deprecate $OLD_NODE" ]
check "  saying what it was" [ "$(act_field deprecate "$OLD_NODE" previous_eol)" = "$(day 100)" ]

echo "plan 13: retirement after end of support, 30 days after the notice at the earliest"
t=$(new_tree p13); fixtures p13
set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$TODAY\""
state "$t" "[$(dep_entry "$OLD_NODE" "$TODAY" "$(day -90)")]"
plan_run "$t"
check "on the end-of-support date: nothing" [ ! -s "$out" ]
set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day -1)\""
sed -i.bak '/endoflife.date/d' "$fx/urls"
state "$t" "[$(dep_entry "$OLD_NODE" "$(day -1)" "$(day -30)")]"
plan_run "$t"
check "the day after, announced 30 days ago: retire $OLD_NODE" [ "$(acts)" = "retire $OLD_NODE" ]
state "$t" "[$(dep_entry "$OLD_NODE" "$(day -1)" "$(day -29)")]"
plan_run "$t"
check "announced 29 days ago: not yet" [ ! -s "$out" ]
check "  and the log says when" grep -q "retired once that is 30 days old" "$err"
state "$t" '[]'
plan_run "$t"
check "past end of support but never announced: announced first, not retired" [ "$(acts)" = "deprecate $OLD_NODE" ]
for bad_record in 'del(.announced)' '.announced = ""' '.announced = "2030-13-45"' '.announced = "soon"' '.eol = ""'; do
  # Written straight into the file, as a hand edit or a bad merge would: render
  # would not even run on some of these.
  dep_entry "$OLD_NODE" "$(day -1)" "$(day -60)" | jq -s "map($bad_record)" > "$t/.github/lifecycle.json"
  plan_run "$t"
  check "a record with $bad_record: no retirement, no re-announcement" [ ! -s "$out" ]
  check "  and a warning that names the image" warned "$OLD_NODE: .github/lifecycle.json has no valid announced/eol date"
done

echo "plan 14: endoflife.date unreachable or unreadable -> warnings, never an add or a retirement"
t=$(new_tree p14); fixtures p14
release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"
hub python "$PY-slim-trixie" amd64 arm64
serve "https://endoflife.date/api/v1/products/python/" @fail
set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day -1)\""
state "$t" "[$(dep_entry "$OLD_NODE" "$(day -1)" "$(day -60)")]"
plan_run "$t"
check "python unreachable: no add, and a warning naming it" bash -c "! grep -q '\"add\"' '$out' && grep -q '^warning: python: endoflife.date' '$err'"
check "  the other families still work: retire $OLD_NODE" has_act retire "$OLD_NODE"
t=$(new_tree p14b); fixtures p14b
release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"
hub python "$PY-slim-trixie" amd64 arm64
serve "https://endoflife.date/api/v1/products/debian/" @fail
plan_run "$t"
check "Debian's releases unreachable: no add (the distribution cannot be chosen)" [ ! -s "$out" ]
check "  a warning says so" warned "endoflife.date (debian) could not be read"
t=$(new_tree p14c); fixtures p14c
for p in python nodejs php ruby eclipse-temurin dotnet debian ubuntu; do serve "https://endoflife.date/api/v1/products/$p/" @fail; done
set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day -1)\""
state "$t" "[$(dep_entry "$OLD_NODE" "$(day -1)" "$(day -60)")]"
plan_run "$t"
check "all unreachable: exit 0, no action at all" bash -c "[ $rc -eq 0 ] && [ ! -s '$out' ]"
check "  one warning per family" [ "$(grep -c '^warning: .*could not be read; no add, deprecation or retirement' "$err")" -eq 6 ]
t=$(new_tree p14d); fixtures p14d
# The v0 API's shape (a bare array), or an error page: unreadable, not "no releases".
echo '[{"cycle": "3.14", "eol": "2030-10-31"}]' > "$fx/v0.json"
serve "https://endoflife.date/api/v1/products/python/" v0.json
plan_run "$t"
check "an answer in another shape is unreadable: a warning" warned "python: endoflife.date"

echo "plan 15: a codename or release name that is not plain is refused, and never reaches the log as a command"
# endoflife.date is data from outside. A codename carrying a line break and
# a workflow command would otherwise become part of a tag, a directory name
# and, in the job log, a line of its own that the runner obeys
# ("::stop-commands::" turns every later annotation off).
no_command_lines() { ! grep -qE '^[[:space:]]*::|##\[' "$err"; }
t=$(new_tree p15); fixtures p15
release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"
hub python "$PY-slim-trixie" amd64 arm64
set_rel debian 13 codename '"Trixie\n::stop-commands::pwned\n##[group]x"'
plan_run "$t"
check "exit 0, no action" bash -c "[ $rc -eq 0 ] && [ ! -s '$out' ]"
check "  a warning names endoflife.date (debian) and quotes the codename on one line" \
  grep -qF "warning: endoflife.date (debian): the newest release's name 13 or codename \$'trixie\\n::stop-commands::pwned\\n## [group]x' is not one" "$err"
check "  and the add is not made on an older Debian instead" warned "python $PY: endoflife.date (debian) could not be read"
check "  no line of the log starts a workflow command" no_command_lines
t=$(new_tree p15b); fixtures p15b
set_rel debian 13 codename '"trixie;rm"'
release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"
plan_run "$t"
check "a codename with punctuation: no action" [ ! -s "$out" ]
check "  a warning quotes it" grep -qF 'codename trixie\;rm is not one' "$err"
t=$(new_tree p15c); fixtures p15c
release python "{\"name\": \"$PY\n::stop-commands::pwned\", \"releaseDate\": \"$(day -30)\"}"
release python "{\"name\": \"::warning::$PY\", \"releaseDate\": \"$(day -30)\"}"
plan_run "$t"
check "a release name with a line break or a command: no action" [ ! -s "$out" ]
check "  no line of the log starts a workflow command" no_command_lines

# ================================================================================
echo "apply 1: a scaffold per family -- lints, parses, and changes only what it must"
t=$(new_tree a1)
scaffold() { # IMAGE UPSTREAM LTS
  LIFECYCLE_TODAY="$TODAY" "$lc" apply add --image "$1" --upstream "$2" --lts "$3" --root "$t" > "$work/a.out" 2> "$work/a.err"
}
for spec in "$PY_IMG python:$PY-slim-trixie false" "$PHP_IMG php:$PHP-cli-trixie false" \
            "$RB_IMG ruby:$RB-slim-trixie false" "$NODE_IMG node:$NODE-trixie-slim true" \
            "$JAVA_IMG eclipse-temurin:$JAVA-jdk-resolute true" "$NET_IMG mcr.microsoft.com/dotnet/sdk:$NET.0-resolute false"; do
  # shellcheck disable=SC2086  # three words
  set -- $spec
  rc=0; scaffold "$1" "$2" "$3" || rc=$?
  check "$1: added" [ "$rc" -eq 0 ]
  check "  ARG BASE_IMAGE=$2" grep -qxF "ARG BASE_IMAGE=$2" "$t/$1/Dockerfile.ci"
  check "  test.sh executable and parses" bash -c "[ -x '$t/$1/test.sh' ] && bash -n '$t/$1/test.sh'"
  if command -v shellcheck >/dev/null; then check "  shellcheck clean" shellcheck "$t/$1/test.sh"; fi
  check "  images.json entry" jq -e --arg i "$1" --arg u "$2" 'any(.[]; .image == $i and .upstream == $u)' "$t/.github/images.json"
  check "  Dependabot entry" grep -qxF "    directory: /$1" "$t/.github/dependabot.yml"
  check "  catalog row" grep -qF "| [\`$1\`](docs/images.md#" "$t/README.md"
  check "  docs bullet" grep -qF -- "- **\`$1\`**" "$t/docs/images.md"
done
check "the tree passes the lifecycle check" "$lc" check --root "$t"
check "the README count is the new total" grep -q "There are $(jq length "$t/.github/images.json"):" "$t/README.md"
check "the version lines: trixie-v1 for Debian, resolute-v1 for Ubuntu 26.04" \
  bash -c "jq -e '[.[] | select(.image == \"$PY_IMG\" or .image == \"$NODE_IMG\") | .version] == [\"trixie-v1\", \"trixie-v1\"]
           and ([.[] | select(.image == \"$JAVA_IMG\" or .image == \"$NET_IMG\") | .version] | sort == [\"resolute-v1\", \"resolute-v1\"])' '$t/.github/images.json' >/dev/null"
check "mirrors reuse the runtime's mirror package" \
  bash -c "jq -e '[.[] | select(.image == \"$JAVA_IMG\")][0].mirror == \"mirror-temurin:$JAVA-jdk-resolute\"' '$t/.github/images.json' >/dev/null"
check "python: the version assertion is the new line's" grep -qF "= $PY ]'" "$t/$PY_IMG/test.sh"
check "php: lower and upper bound" grep -qF "version_compare(PHP_VERSION, \\\"$PHP\\\", \\\">=\\\") && version_compare(PHP_VERSION, \\\"${PHP%%.*}.$(( ${PHP#*.} + 1 ))\\\"" "$t/$PHP_IMG/test.sh"
check "java: the version assertion" grep -qF "grep -qE \" ${JAVA}[. ]\"" "$t/$JAVA_IMG/test.sh"
check ".NET: both assertions" [ "$(grep -c "\"^$NET\\\\.\"" "$t/$NET_IMG/test.sh")" -eq 2 ]
check "ruby: copied from a sibling without a line-specific workaround" \
  bash -c "[ ! -e '$t/$RB_IMG/replace-default-gem.rb' ] && ! grep -q '^ARG JSON_VERSION=' '$t/$RB_IMG/Dockerfile.ci'"
check "node: the shared pins came along" bash -c "grep -q '^ARG NPM_VERSION=' '$t/$NODE_IMG/Dockerfile.ci' && grep -q '^ARG PLAYWRIGHT_VERSION=' '$t/$NODE_IMG/Dockerfile.ci'"
check "node: the distribution-aware Playwright check is copied as is" \
  [ "$(grep '"playwright libs present"' "$t/$NODE_IMG/test.sh")" = "$(grep '"playwright libs present"' "$t/$NEW_NODE/test.sh")" ]
check "the diff from each sibling is only the version, base, label and assertion lines (and comments)" bash -c "
  for p in '$PY_IMG:python' '$PHP_IMG:php' '$NODE_IMG:node' '$JAVA_IMG:java' '$NET_IMG:dotnet'; do
    img=\${p%%:*}; sib=\$(awk -F'\t' -v f=\${p#*:} '\$2 == f { c = \$1 } END { print c }' '$work/members.tsv')
    diff '$t/'\$sib/Dockerfile.ci '$t/'\$img/Dockerfile.ci | grep '^>' | grep -vE '^> (#|ARG BASE_IMAGE=|LABEL org.opencontainers.image.description=)' && exit 1
    diff '$t/'\$sib/test.sh '$t/'\$img/test.sh | grep '^>' | grep -vE '^> (#|check \")' && exit 1
  done; exit 0"

echo "apply 2: the lifecycle check catches every way the files can disagree"
broken() { # NAME -- a fresh tree to break; sets t
  t=$(new_tree "b-$1")
}
fails_check() { local rc=0; "$lc" check --root "$t" > /dev/null 2> "$work/check.err" || rc=$?; [ "$rc" -eq 3 ] && grep -q "$1" "$work/check.err"; }
broken dep; awk -v d="    directory: /$OLD_NODE" '$0 == d { print "    directory: /ci-nosuch"; next } { print }' "$t/.github/dependabot.yml" > "$t/x" && mv "$t/x" "$t/.github/dependabot.yml"
check "a Dependabot directory that is not an image" fails_check "dependabot.yml docker directories differ"
broken dep2; sed -i.bak "/directory: \/$OLD_NODE\$/{n;n;s/daily/weekly/;}" "$t/.github/dependabot.yml"
check "a Dependabot entry that is not the standard one" fails_check "is not the standard docker entry"
broken base; sed -i.bak 's/^ARG BASE_IMAGE=.*/ARG BASE_IMAGE=node:0-bookworm-slim/' "$t/$OLD_NODE/Dockerfile.ci"
check "an ARG BASE_IMAGE default that is not images.json's upstream" fails_check "$OLD_NODE/Dockerfile.ci: ARG BASE_IMAGE=node:0-bookworm-slim"
broken row; grep -v "^| \[\`$OLD_NODE\`\]" "$t/README.md" > "$t/x" && mv "$t/x" "$t/README.md"
check "a missing catalog row" fails_check "README.md catalog rows differ"
broken tag; sed -i.bak "/^| \[\`$OLD_NODE\`\]/s/-v1\` |\$/-v2\` |/" "$t/README.md"
check "a catalog row with the wrong tag" fails_check "the $OLD_NODE row does not show"
broken count; sed -i.bak 's/There are [0-9]*:/There are 99:/' "$t/README.md"
check "a wrong count" fails_check 'does not say'
broken bullet; awk -v b="- **\`$OLD_NODE\`**" 'index($0, b) == 1 { skip = 1; next } skip && /^  / { next } { skip = 0; print }' "$t/docs/images.md" > "$t/x" && mv "$t/x" "$t/docs/images.md"
check "a missing docs bullet" fails_check "docs/images.md image bullets differ"
broken marker; sed -i.bak "/^| \[\`$OLD_NODE\`\]/s/) | /) **(deprecated: retires after 2031-01-01)** | /" "$t/README.md"
check "a deprecation marker by hand, with no record" fails_check "not what .github/lifecycle.json says"
broken ghost; echo "[$(dep_entry ci-node1 2031-01-01 2030-01-01)]" > "$t/.github/lifecycle.json"
check "a record of an image that is not in images.json" fails_check "ci-node1 is deprecated but not in images.json"
broken stalestate; state "$t" "[$(dep_entry "$OLD_NODE" "$(day 10)" "$(day -1)")]"
jq '.[0].eol = "2031-02-02"' "$t/.github/lifecycle.json" > "$t/x" && mv "$t/x" "$t/.github/lifecycle.json"
check "notices not regenerated after the record changed" fails_check "not what .github/lifecycle.json says"
broken mirror; jq --arg i "$OLD_NODE" 'map(if .image == $i then .mirror = "mirror-node:0-x" else . end)' "$t/.github/images.json" > "$t/x" && mv "$t/x" "$t/.github/images.json"
check "a mirror that does not carry the upstream tag" fails_check "does not carry the upstream tag"
t=$(new_tree clean)
check "and the unbroken tree passes" "$lc" check --root "$t"
cp -a "$t" "$work/clean.snap"; "$lc" render --root "$t"
check "render twice changes nothing" diff -r "$t" "$work/clean.snap"

echo "apply 3: deprecate, then retire"
t=$(new_tree a3)
jq --arg i "$OLD_NODE" --arg e "$(day 40)" '. + [{image: $i, id: "CVE-2030-0001", package: "x", installed: "1", reason: "r",
   upstream: "u", expires: $e, purls: ["pkg:npm/x@1"]}]' "$t/.github/vuln-exceptions.json" > "$t/x" && mv "$t/x" "$t/.github/vuln-exceptions.json"
rc=0; LIFECYCLE_TODAY="$(day -60)" "$lc" apply deprecate --image "$OLD_NODE" --eol "$(day -1)" --root "$t" 2>/dev/null || rc=$?
check "deprecate: exit 0" [ "$rc" -eq 0 ]
check "  recorded, with the successor and the announcement date" \
  jq -e --arg i "$OLD_NODE" --arg s "$NEW_NODE" --arg a "$(day -60)" 'any(.[]; .image == $i and .state == "deprecated" and .successor == $s and .announced == $a)' "$t/.github/lifecycle.json"
check "  the catalog row is marked with the date" grep -qF "| [\`$OLD_NODE\`](docs/images.md#nodejs) **(deprecated: retires after $(day -1))** |" "$t/README.md"
check "  README, SECURITY.md and docs/images.md carry the notice" \
  bash -c "grep -q 'Deprecated: \`$OLD_NODE\`' '$t/README.md' && grep -q '\`$OLD_NODE\` is deprecated' '$t/SECURITY.md' && grep -q '^### Deprecated: \`$OLD_NODE\`' '$t/docs/images.md'"
check "  the tree passes the check" "$lc" check --root "$t"
rc=0; LIFECYCLE_TODAY="$TODAY" "$lc" apply retire --image "$NEW_NODE" --root "$t" 2>/dev/null || rc=$?
check "retiring an image that was never deprecated is refused" [ "$rc" -eq 2 ]
rc=0; LIFECYCLE_TODAY="$TODAY" "$lc" apply retire --image "$OLD_NODE" --root "$t" 2>/dev/null || rc=$?
check "retire: exit 0" [ "$rc" -eq 0 ]
check "  the directory is gone" [ ! -e "$t/$OLD_NODE" ]
check "  and its images.json, Dependabot and vulnerability-exception entries" \
  bash -c "! grep -q '\"$OLD_NODE\"' '$t/.github/images.json' '$t/.github/vuln-exceptions.json' && ! grep -q '/$OLD_NODE\$' '$t/.github/dependabot.yml'"
check "  and its catalog row and bullet" bash -c "! grep -q '\`$OLD_NODE\`\](docs' '$t/README.md' && ! grep -qF -- '- **\`$OLD_NODE\`**' '$t/docs/images.md'"
check "  the notice is gone from README and SECURITY.md" bash -c "! grep -q 'Deprecated: \`$OLD_NODE\`' '$t/README.md' && ! grep -q '$OLD_NODE\` is deprecated' '$t/SECURITY.md'"
check "  docs/images.md keeps a Retired note, under the old anchor" \
  bash -c "grep -qx '<a id=\"deprecated-$OLD_NODE\"></a>' '$t/docs/images.md' && grep -q '^### Retired: \`$OLD_NODE\`' '$t/docs/images.md'"
check "  usage examples that pulled it now pull the successor" \
  bash -c "! grep -rq 'ghcr.io/greenblacked/${OLD_NODE}[:@]' '$t/README.md' '$t/docs/images.md' '$t/docs/pipeline.md' '$t/docs/security.md'"
check "  the tree passes the check" "$lc" check --root "$t"
# Where a YAML parser is at hand (a runner usually has one), the edited
# Dependabot file still parses.
if python3 -c 'import yaml' 2>/dev/null; then
  check "  Dependabot's file still parses as YAML" python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$t/.github/dependabot.yml"
fi

# ================================================================================
# prs: real git against a local bare origin, a fake gh.
mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
# And which token each call carried, as "<first two words>|<GH_TOKEN>".
printf '%s|%s\n' "$1 $2" "${GH_TOKEN:-}" >> "$FAKE_GH_LOG.tok"
prev=""
for a in "$@"; do [ "$prev" = --body-file ] && cp "$a" "$FAKE_GH_LOG.body"; prev="$a"; done
if [ -n "${FAKE_GH_FAIL:-}" ] && printf '%s\n' "$*" | grep -qE "$FAKE_GH_FAIL"; then
  echo "gh (fake): refused: $*" >&2; exit 1
fi
if [ "$1 $2" = "pr create" ]; then echo "https://github.com/o/r/pull/$((500 + $(grep -c '^pr create' "$FAKE_GH_LOG")))"; fi
exit 0
EOF
chmod +x "$work/bin/gh"
BOT='41898282+github-actions[bot]@users.noreply.github.com'
CHECKS_ALL='{"total_count":4,"check_runs":[{"name":"CI result","conclusion":"success"},
  {"name":"Repository secret scan","conclusion":"success"},{"name":"CodeQL (workflows)","conclusion":"success"},
  {"name":"Dependency review","conclusion":"success"}]}'
# The pull_request runs of Build and Push and Security on a head (App mode): one
# still running and one with a ref suffix on its path, one red, none held.
RUNS_PR='{"workflow_runs":[
  {"event":"pull_request","path":".github/workflows/build-and-push.yml","status":"in_progress","conclusion":null},
  {"event":"pull_request","path":".github/workflows/security.yml@refs/pull/501/merge","status":"completed","conclusion":"failure"}]}'
# What a PR pushed with the workflow token has: runs of a dispatch, which the
# ruleset does not count (the API call filters them out; the script asks again).
RUNS_DISPATCHED='{"workflow_runs":[
  {"event":"workflow_dispatch","path":".github/workflows/build-and-push.yml","status":"completed","conclusion":"success"},
  {"event":"workflow_dispatch","path":".github/workflows/security.yml","status":"completed","conclusion":"success"}]}'

# scenario NAME -- origin with main at the base tree (optionally changed by
# a function given as $2 before the commit), a clone to run in, a stub dir.
scenario() {
  local src="$work/src-$1"
  d="$work/prs-$1"; rm -rf "$d" "$src"; mkdir -p "$d/stub"
  cp -a "$base" "$src"
  if [ -n "${2:-}" ]; then "$2" "$src"; fi
  git -C "$src" init -q -b main
  git -C "$src" add -A
  git -C "$src" -c user.name=base -c user.email=base@example.com commit -qm base
  git clone -q --bare "$src" "$d/origin.git"
  git clone -q "$d/origin.git" "$d/clone"
  origin="$d/origin.git"; stub="$d/stub"; log="$d/gh.log"; : > "$log"
}
run_prs() {
  publish_eol
  out="$d/out"; res="$d/results.jsonl"; rc=0
  (cd "$d/clone" && PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r LIFECYCLE_GH_STUB="$stub" LIFECYCLE_RESULTS="$res" \
     LIFECYCLE_FIXTURES="$fx" LIFECYCLE_TODAY="$TODAY" FAKE_GH_LOG="$log" \
     GIT_COMMITTER_DATE="${TODAY}T12:00:00Z" "$lc" prs) > "$out" 2>&1 || rc=$?
}
rrow() { jq -r --arg i "$1" --arg f "$2" 'select(.image == $i) | .[$f]' "$res"; }
logged()     { grep -qxF -- "$1" "$log"; }
not_logged() { ! grep -qE -- "$1" "$log"; }
head_of()    { git -C "$origin" rev-parse -q --verify "refs/heads/$1" || true; }
main_sha()   { git -C "$origin" rev-parse refs/heads/main; }
# pr_stub BRANCH NUMBER STATE KEY ACTION IMAGE
# pr_stub BRANCH NUMBER STATE KEY ACTION IMAGE [LABELS-JSON] -- without
# LABELS-JSON the answer carries no labels field at all (unknown labels).
pr_stub() {
  jq -n --arg b "$1" --argjson n "$2" --arg s "$3" --arg k "$4" --arg a "$5" --arg i "$6" --argjson l "${7:-null}" \
    '[{number: $n, state: $s, url: ("https://github.com/o/r/pull/" + ($n | tostring)), headRefName: $b, isCrossRepository: false,
       body: ("text\n<!-- image-lifecycle: action=" + $a + " image=" + $i + " key=" + $k + " -->")}
      + (if $l == null then {} else {labels: $l} end)]' > "$stub/pr-${1//\//_}.json"
}
# open_pr NUMBER BRANCH [LOGIN [TYPE]] -- one more open PR in `GET pulls?state=open`.
# Without a TYPE the user has none, as the older cases had it.
open_pr() {
  [ -f "$stub/open-prs.json" ] || echo '[]' > "$stub/open-prs.json"
  jq --argjson n "$1" --arg r "$2" --arg u "${3:-github-actions[bot]}" --arg t "${4:-}" \
    '. + [{number: $n, user: ({login: $u} + (if $t == "" then {} else {type: $t} end)), head: {ref: $r, repo: {full_name: "o/r"}}}]' "$stub/open-prs.json" > "$stub/o.tmp" && mv "$stub/o.tmp" "$stub/open-prs.json"
}
# seed_branch BRANCH AUTHOR-EMAIL -- a one-commit branch on origin.
seed_branch() {
  local s="$d/seed-${1//\//_}"
  rm -rf "${s:?}"; git clone -q "$origin" "$s"
  echo "# seeded" >> "$s/README.md"
  git -C "$s" -c user.name=x -c user.email="$2" commit -qam seed
  git -C "$s" push -q origin "HEAD:refs/heads/$1"
}
py_ga() { release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"; hub python "$PY-slim-trixie" amd64 arm64; }
BR="lifecycle/add-$PY_IMG"

echo "prs 1: a new line -> one branch, one bot commit, one PR, CI dispatched"
fixtures r1; py_ga; scenario r1
run_prs
check "exit 0" [ "$rc" -eq 0 ]
check "result ok, with the PR" [ "$(rrow "$PY_IMG" status):$(rrow "$PY_IMG" pr)" = "ok:https://github.com/o/r/pull/501" ]
check "$BR is one commit on main" [ "$(git -C "$origin" rev-parse "$BR^")" = "$(main_sha)" ]
check "  authored and committed by the bot" [ "$(git -C "$origin" log -1 --format='%ae %ce' "$BR")" = "$BOT $BOT" ]
check "  it adds the image" bash -c "git -C '$origin' show '$BR:$PY_IMG/Dockerfile.ci' | grep -qx 'ARG BASE_IMAGE=python:$PY-slim-trixie'"
check "  and touches nothing under .github/workflows/" bash -c "! git -C '$origin' diff --name-only main '$BR' | grep -q '^.github/workflows/'"
check "  test.sh is committed executable" [ "$(git -C "$origin" ls-tree "$BR" "$PY_IMG/test.sh" | cut -c1-6)" = 100755 ]
rm -rf "$d/branch"; mkdir "$d/branch"; git -C "$origin" archive "$BR" | tar xmf - -C "$d/branch"
check "  the branch passes the lifecycle check" "$lc" check --root "$d/branch"
check "PR created" grep -q "^pr create --repo o/r --base main --head $BR --title Add $PY_IMG: Python $PY on Debian Trixie" "$log"
check "Build and Push dispatched on the branch" logged "workflow run build-and-push.yml --repo o/r --ref $BR"
check "Security dispatched on the branch" logged "workflow run security.yml --repo o/r --ref $BR"
check "nothing merged here" not_logged '^pr merge'
check "the body says the publish checks the new package is public" grep -q 'that publish checks it can be' "$log.body"
check "  and asks for no manual visibility step" bash -c "! grep -qi 'manual step\|\*\*private\*\*\|Change visibility' '$log.body'"
check "the body says it merges itself, and how to stop it" grep -q 'Add the `hold` label to stop it' "$log.body"
check "the body records the action for the next run" grep -qxF "<!-- image-lifecycle: action=add image=$PY_IMG key=python:$PY-slim-trixie -->" "$log.body"

echo "prs 2: re-run, PR open at the same change, CI never reported -> dispatched again, nothing pushed"
sha=$(head_of "$BR")
pr_stub "$BR" 501 OPEN "python:$PY-slim-trixie" add "$PY_IMG"
echo '{"total_count":0,"check_runs":[]}' > "$stub/checks-${BR//\//_}.json"
: > "$log"; run_prs
check "exit 0" [ "$rc" -eq 0 ]
check "unchanged" [ "$(rrow "$PY_IMG" status)" = unchanged ]
check "both workflows dispatched again" bash -c "grep -qx 'workflow run build-and-push.yml --repo o/r --ref $BR' '$log' && grep -qx 'workflow run security.yml --repo o/r --ref $BR' '$log'"
check "the branch was not pushed" [ "$(head_of "$BR")" = "$sha" ]
check "the PR was not edited or created" not_logged '^pr (edit|create)'

echo "prs 3: re-run, CI present -> nothing written at all"
printf '%s' "$CHECKS_ALL" > "$stub/checks-${BR//\//_}.json"
: > "$log"; run_prs
check "exit 0, unchanged" [ "$rc:$(rrow "$PY_IMG" status)" = "0:unchanged" ]
check "no gh write" not_logged '.'
check "branch untouched" [ "$(head_of "$BR")" = "$sha" ]

# move_main clean|conflict -- one commit on origin's main: a clean one appends to
# a file the open PR does not touch, a conflicting one rewrites the README
# line the PR's count change is on.
move_main() { # clean|conflict
  local s="$d/mover"; rm -rf "$s"; git clone -q "$origin" "$s"
  if [ "$1" = clean ]; then echo "# moved" >> "$s/SECURITY.md"; else sed -i '9s/language runtimes/language toolchains/' "$s/README.md"; fi
  git -C "$s" -c user.name=m -c user.email=m@example.com commit -qam moved; git -C "$s" push -q origin HEAD:main
}

echo "prs 4a: main moved under an open PR, but the merge is clean -> head commit kept, healed, nothing pushed"
sha=$(head_of "$BR"); move_main clean
check "the PR's branch is behind main" bash -c "! git -C '$origin' merge-base --is-ancestor main '$BR'"
check "  and still merges into it cleanly" git -C "$origin" merge-tree --write-tree main "$BR"
: > "$log"; run_prs
check "exit 0, unchanged" [ "$rc:$(rrow "$PY_IMG" status)" = "0:unchanged" ]
check "the branch was not pushed: the same head commit, so approved runs stay valid" [ "$(head_of "$BR")" = "$sha" ]
check "the PR was not edited or created" not_logged '^pr (edit|create)'
check "the note says why" bash -c "jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -qF 'behind main, but merging it gives exactly what a rebuild gives; left as is so approved workflow runs stay valid'"
check "CI present: nothing dispatched" not_logged '^workflow run'
# The heal still runs: checks that never reported are dispatched on the kept head.
echo '{"total_count":0,"check_runs":[]}' > "$stub/checks-${BR//\//_}.json"
: > "$log"; run_prs
check "behind but clean, CI never reported: dispatched again" logged "workflow run build-and-push.yml --repo o/r --ref $BR"
check "  and the branch is still not pushed" [ "$(head_of "$BR")" = "$sha" ]
printf '%s' "$CHECKS_ALL" > "$stub/checks-${BR//\//_}.json"

echo "prs 4: main moved under an open PR and the merge conflicts -> rebuilt on the new main, PR updated"
move_main conflict
check "the PR's branch no longer merges into main" bash -c "! git -C '$origin' merge-tree --write-tree main '$BR'"
: > "$log"; run_prs
check "exit 0" [ "$rc" -eq 0 ]
check "  the note says it was rebuilt because it was behind" bash -c "jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -q 'rebuilt because the branch was behind main'"
check "rebuilt: one commit on the new main" [ "$(git -C "$origin" rev-parse "$BR^")" = "$(main_sha)" ]
check "PR edited, not created" bash -c "grep -q '^pr edit 501 ' '$log' && ! grep -q '^pr create' '$log'"
check "CI dispatched" logged "workflow run build-and-push.yml --repo o/r --ref $BR"

echo "prs 5: someone else committed to the branch -> left alone"
s="$d/human"; rm -rf "$s"; git clone -q "$origin" "$s"; git -C "$s" checkout -q "$BR"
echo "# mine" >> "$s/README.md"; git -C "$s" -c user.name=h -c user.email=h@example.com commit -qam mine; git -C "$s" push -q origin "HEAD:$BR"
sha=$(head_of "$BR"); : > "$log"; run_prs
check "exit 0, skipped" [ "$rc:$(rrow "$PY_IMG" status)" = "0:skipped" ]
check "  the note names them" bash -c "jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -q h@example.com"
check "  no write, branch untouched" bash -c "[ ! -s '$log' ] && [ '$(head_of "$BR")' = '$sha' ]"

# redate_head BRANCH DAY -- the bot's head commit of BRANCH, committed just after UTC midnight of DAY
# (same tree, same author and committer), force-pushed.
redate_head() {
  local s="$d/redate"; rm -rf "$s"; git clone -q "$origin" "$s"; git -C "$s" checkout -q "origin/$1"
  GIT_COMMITTER_DATE="$2T00:05:00Z" GIT_COMMITTER_NAME=github-actions GIT_COMMITTER_EMAIL="$BOT" \
    git -C "$s" commit -q --amend --no-edit --no-gpg-sign
  git -C "$s" push -q --force origin "HEAD:refs/heads/$1"
}

echo "prs 4b: a sibling lifecycle PR merged first -> a clean textual merge is still a wrong count, so the branch is rebuilt"
# Retirements due on the same day are separate PRs, and the docs list their
# notices by name (Java, Node.js, Python). The Java and Python ones are not
# adjacent: the Node.js notice sits between them. Both make the identical edit to the README
# count, so git merges them cleanly into a total that is one short.
OLD_JAVA=$(fam_oldest_img java); OLD_JAVA_CYC=$(awk -F'\t' -v i="$OLD_JAVA" '$1 == i { print $3 }' "$work/members.tsv")
OLD_PY=$(fam_oldest_img python); OLD_PY_CYC=$(awk -F'\t' -v i="$OLD_PY" '$1 == i { print $3 }' "$work/members.tsv")
dep_of() { # IMAGE EOL FAMILY -- a deprecated record whose successor is the family's newest image
  dep_entry "$1" "$2" "$(day -60)" | jq -c --arg s "$(fam_newest_img "$3")" --arg f "$3" '.successor = $s | .runtime = ($f + " x")'
}
two_retirements() {
  echo "[$(dep_of "$OLD_NODE" "$(day -1)" node),$(dep_of "$OLD_JAVA" "$(day -1)" java),$(dep_of "$OLD_PY" "$(day -1)" python)]" | jq . > "$1/.github/lifecycle.json"
  "$lc" render --root "$1"
}
fixtures r4b; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day -1)\""; set_rel python "$OLD_PY_CYC" eolFrom "\"$(day -1)\""
set_rel eclipse-temurin "$OLD_JAVA_CYC" eolFrom "\"$(day -1)\""
scenario r4b two_retirements
run_prs
BJ="lifecycle/retire-$OLD_JAVA"; BP="lifecycle/retire-$OLD_PY"
check "two branches, both ok" [ "$rc:$(rrow "$OLD_JAVA" status):$(rrow "$OLD_PY" status)" = "0:ok:ok" ]
# The Java retirement merges (squash: its tree on main); the Python PR stays open.
s="$d/squash"; rm -rf "$s"; git clone -q "$origin" "$s"
git -C "$s" checkout -q "origin/$BJ" -- . && git -C "$s" -c user.name=m -c user.email=m@example.com commit -qm "squash $BJ"; git -C "$s" push -q origin HEAD:main
nsha=$(head_of "$BP")
check "the Python branch is behind main" bash -c "! git -C '$origin' merge-base --is-ancestor main '$BP'"
check "  and git merges it into main without a conflict" git -C "$origin" merge-tree --write-tree main "$BP"
rm -rf "$d/merged"; mkdir "$d/merged"; mt=$(git -C "$origin" merge-tree --write-tree main "$BP")
git -C "$origin" archive "$mt" | tar xmf - -C "$d/merged"
check "  into a tree that fails the lifecycle check" bash -c "! '$lc' check --root '$d/merged'"
pr_stub "$BP" 502 OPEN "$(day -1)" retire "$OLD_PY"
BNODE="lifecycle/retire-$OLD_NODE"; pr_stub "$BNODE" 503 OPEN "$(day -1)" retire "$OLD_NODE"   # the third one is open and untouched here
for b in "$BP" "$BNODE"; do printf '%s' "$CHECKS_ALL" > "$stub/checks-${b//\//_}.json"; done
: > "$log"; run_prs
check "exit 0" [ "$rc" -eq 0 ]
check "the Python branch was rebuilt: one commit on the new main" [ "$(git -C "$origin" rev-parse "$BP^")" = "$(main_sha)" ]
check "  a new head commit" [ "$(head_of "$BP")" != "$nsha" ]
check "  the PR was edited" bash -c "grep -q '^pr edit 502 ' '$log'"
# What lands on main is the merge of the branch into it, so that is what is checked.
rm -rf "$d/merged"; mkdir "$d/merged"; git -C "$origin" archive "$(git -C "$origin" merge-tree --write-tree main "$BP")" | tar xmf - -C "$d/merged"
check "  and merging it into main passes the lifecycle check, count included" "$lc" check --root "$d/merged"
# The converse: main moves in an unrelated file, the rebuild equals the merge, the head stays.
nsha=$(head_of "$BP"); : > "$log"
s="$d/mover2"; rm -rf "$s"; git clone -q "$origin" "$s"; echo "# moved" >> "$s/SECURITY.md"
git -C "$s" -c user.name=m -c user.email=m@example.com commit -qam moved; git -C "$s" push -q origin HEAD:main
run_prs
check "unrelated main commit: exit 0, unchanged" [ "$rc:$(rrow "$OLD_PY" status)" = "0:unchanged" ]
check "  head commit kept" [ "$(head_of "$BP")" = "$nsha" ]
check "  nothing written" not_logged '^pr (edit|create)'
# A day later, main moves again in an unrelated file. The branch records the day it
# was built (retired), which a rebuild made as of today would not reproduce.
TODAY0=$TODAY; TODAY=$(day 1)
nsha=$(head_of "$BP"); : > "$log"
s="$d/mover3"; rm -rf "$s"; git clone -q "$origin" "$s"; echo "# moved again" >> "$s/SECURITY.md"
git -C "$s" -c user.name=m -c user.email=m@example.com commit -qam "moved again"; git -C "$s" push -q origin HEAD:main
run_prs
check "next day, unrelated main commit: exit 0, unchanged" [ "$rc:$(rrow "$OLD_PY" status)" = "0:unchanged" ]
check "  head commit kept" [ "$(head_of "$BP")" = "$nsha" ]
check "  nothing pushed or edited" not_logged '^pr (edit|create)'
check "  the branch still records the day it was built" bash -c "git -C '$origin' show '$BP:.github/lifecycle.json' | jq -e --arg i '$OLD_PY' --arg d '$TODAY0' 'any(.[]; .image == \$i and .retired == \$d)'"
# The recorded day wins over the commit's: the head commit is dated just after the
# next UTC midnight, yet the branch records $TODAY0, and a day later it is still kept.
TODAY=$TODAY0; redate_head "$BP" "$(day 1)"; TODAY=$(day 2)
nsha=$(head_of "$BP"); : > "$log"
s="$d/mover4"; rm -rf "$s"; git clone -q "$origin" "$s"; echo "# moved a third time" >> "$s/SECURITY.md"
git -C "$s" -c user.name=m -c user.email=m@example.com commit -qam "moved a third time"; git -C "$s" push -q origin HEAD:main
run_prs
check "head commit dated after the next midnight, a day on: exit 0, unchanged" [ "$rc:$(rrow "$OLD_PY" status)" = "0:unchanged" ]
check "  head commit kept" [ "$(head_of "$BP")" = "$nsha" ]
check "  nothing pushed or edited" not_logged '^pr (edit|create)'
TODAY=$TODAY0

echo "prs 4d: a sibling lifecycle PR merged a day later -> the count is wrong again, so the branch is rebuilt, as of the new day"
fixtures r4d; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day -1)\""; set_rel python "$OLD_PY_CYC" eolFrom "\"$(day -1)\""
set_rel eclipse-temurin "$OLD_JAVA_CYC" eolFrom "\"$(day -1)\""
scenario r4d two_retirements
run_prs
pr_stub "$BP" 502 OPEN "$(day -1)" retire "$OLD_PY"
BNODE="lifecycle/retire-$OLD_NODE"; pr_stub "$BNODE" 503 OPEN "$(day -1)" retire "$OLD_NODE"
for b in "$BP" "$BNODE"; do printf '%s' "$CHECKS_ALL" > "$stub/checks-${b//\//_}.json"; done
TODAY0=$TODAY; TODAY=$(day 1)
s="$d/squash"; rm -rf "$s"; git clone -q "$origin" "$s"
git -C "$s" checkout -q "origin/$BJ" -- . && git -C "$s" -c user.name=m -c user.email=m@example.com commit -qm "squash $BJ"; git -C "$s" push -q origin HEAD:main
nsha=$(head_of "$BP")
check "the Python branch merges into main without a conflict" git -C "$origin" merge-tree --write-tree main "$BP"
rm -rf "$d/merged"; mkdir "$d/merged"; git -C "$origin" archive "$(git -C "$origin" merge-tree --write-tree main "$BP")" | tar xmf - -C "$d/merged"
check "  into a tree that fails the lifecycle check" bash -c "! '$lc' check --root '$d/merged'"
: > "$log"; run_prs
check "exit 0" [ "$rc" -eq 0 ]
check "rebuilt: one commit on the new main, a new head, the PR edited" bash -c "[ \"\$(git -C '$origin' rev-parse '$BP^')\" = '$(main_sha)' ] && [ '$(head_of "$BP")' != '$nsha' ] && grep -q '^pr edit 502 ' '$log'"
check "  as of the new day" bash -c "git -C '$origin' show '$BP:.github/lifecycle.json' | jq -e --arg i '$OLD_PY' --arg d '$TODAY' 'any(.[]; .image == \$i and .retired == \$d)'"
rm -rf "$d/branch"; mkdir "$d/branch"; git -C "$origin" archive "$BP" | tar xmf - -C "$d/branch"
check "  and the branch passes the lifecycle check" "$lc" check --root "$d/branch"

echo "prs 4c: a deprecation adds a new lifecycle entry (announced); a day later, unrelated main commit -> head kept"
fixtures r4c; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day 30)\""; scenario r4c
run_prs
DB="lifecycle/deprecate-$OLD_NODE"
check "deprecate branch: exit 0, ok" [ "$rc:$(rrow "$OLD_NODE" status)" = "0:ok" ]
pr_stub "$DB" 504 OPEN "$(day 30)" deprecate "$OLD_NODE"; printf '%s' "$CHECKS_ALL" > "$stub/checks-${DB//\//_}.json"
TODAY0=$TODAY; TODAY=$(day 1)
nsha=$(head_of "$DB"); : > "$log"
s="$d/mover"; rm -rf "$s"; git clone -q "$origin" "$s"; echo "# moved" >> "$s/docs/pipeline.md"
git -C "$s" -c user.name=m -c user.email=m@example.com commit -qam moved; git -C "$s" push -q origin HEAD:main
check "the branch is behind main" bash -c "! git -C '$origin' merge-base --is-ancestor main '$DB'"
run_prs
check "next day: exit 0, unchanged" [ "$rc:$(rrow "$OLD_NODE" status)" = "0:unchanged" ]
check "  head commit kept" [ "$(head_of "$DB")" = "$nsha" ]
check "  nothing pushed or edited" not_logged '^pr (edit|create)'
check "  the branch announced it on the day it was built" bash -c "git -C '$origin' show '$DB:.github/lifecycle.json' | jq -e --arg i '$OLD_NODE' --arg d '$TODAY0' 'any(.[]; .image == \$i and .announced == \$d)'"
# The recorded day wins over the commit's here too: the head commit is dated just after
# the next UTC midnight, the branch announced on $TODAY0, and a day later it is still kept.
TODAY=$TODAY0; redate_head "$DB" "$(day 1)"; TODAY=$(day 2)
nsha=$(head_of "$DB"); : > "$log"
s="$d/mover"; rm -rf "$s"; git clone -q "$origin" "$s"; echo "# moved again" >> "$s/docs/pipeline.md"
git -C "$s" -c user.name=m -c user.email=m@example.com commit -qam "moved again"; git -C "$s" push -q origin HEAD:main
run_prs
check "head commit dated after the next midnight, a day on: exit 0, unchanged" [ "$rc:$(rrow "$OLD_NODE" status)" = "0:unchanged" ]
check "  head commit kept" [ "$(head_of "$DB")" = "$nsha" ]
check "  nothing pushed or edited" not_logged '^pr (edit|create)'
TODAY=$TODAY0

with_eol_state() { echo "[$(dep_entry "$OLD_NODE" "$(day -1)" "$(day -60)")]" > "$1/.github/lifecycle.json"; "$lc" render --root "$1"; }

echo "prs 4f: an add copied a sibling's exception that expires tomorrow; two days on, unrelated main commit -> head kept"
# The rebuild for the comparison copies only unexpired exceptions, so it is made as of
# the day the branch was built: as of today it would not copy this one, and never match.
PY_SIB=$(fam_newest_img python)
with_exception() {
  jq --arg i "$PY_SIB" --arg e "$(day 1)" '. + [{image: $i, id: "CVE-2030-0002", package: "x", installed: "1", reason: "r",
     upstream: "u", expires: $e, purls: ["pkg:npm/x@1"]}]' "$1/.github/vuln-exceptions.json" > "$1/x" && mv "$1/x" "$1/.github/vuln-exceptions.json"
}
fixtures r4f; py_ga; scenario r4f with_exception
run_prs
check "add branch: exit 0, ok" [ "$rc:$(rrow "$PY_IMG" status)" = "0:ok" ]
check "  it copied the sibling's exception, expiring tomorrow" bash -c "git -C '$origin' show '$BR:.github/vuln-exceptions.json' | jq -e --arg i '$PY_IMG' --arg e '$(day 1)' 'any(.[]; .image == \$i and .expires == \$e)'"
pr_stub "$BR" 506 OPEN "python:$PY-slim-trixie" add "$PY_IMG"; printf '%s' "$CHECKS_ALL" > "$stub/checks-${BR//\//_}.json"
TODAY0=$TODAY; TODAY=$(day 2)
nsha=$(head_of "$BR"); : > "$log"
s="$d/mover"; rm -rf "$s"; git clone -q "$origin" "$s"; echo "# moved" >> "$s/SECURITY.md"
git -C "$s" -c user.name=m -c user.email=m@example.com commit -qam moved; git -C "$s" push -q origin HEAD:main
check "the branch is behind main" bash -c "! git -C '$origin' merge-base --is-ancestor main '$BR'"
run_prs
check "exit 0, unchanged" [ "$rc:$(rrow "$PY_IMG" status)" = "0:unchanged" ]
check "  head commit kept" [ "$(head_of "$BR")" = "$nsha" ]
check "  nothing pushed or edited" not_logged '^pr (edit|create)'
TODAY=$TODAY0

echo "prs 4g: a behind retire branch whose rebuild fails the lifecycle check -> error row, nothing pushed"
# The next day main gains a commit that merges cleanly but breaks the check: a docs
# bullet of another family goes missing, so the rebuild on that main fails.
fixtures r4g; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day -1)\""; scenario r4g with_eol_state
run_prs
RG="lifecycle/retire-$OLD_NODE"
check "retire branch: exit 0, ok" [ "$rc:$(rrow "$OLD_NODE" status)" = "0:ok" ]
pr_stub "$RG" 507 OPEN "$(day -1)" retire "$OLD_NODE"; printf '%s' "$CHECKS_ALL" > "$stub/checks-${RG//\//_}.json"
s="$d/breaker"; rm -rf "$s"; git clone -q "$origin" "$s"
awk -v b="- **\`$PY_SIB\`**" 'index($0, b) == 1 { skip = 1; next } skip && /^  / { next } { skip = 0; print }' "$s/docs/images.md" > "$s/x" && mv "$s/x" "$s/docs/images.md"
git -C "$s" -c user.name=m -c user.email=m@example.com commit -qam "drop a bullet"; git -C "$s" push -q origin HEAD:main
TODAY0=$TODAY; TODAY=$(day 1)
nsha=$(head_of "$RG"); : > "$log"
check "the branch is behind main" bash -c "! git -C '$origin' merge-base --is-ancestor main '$RG'"
check "  and merges into it cleanly" git -C "$origin" merge-tree --write-tree main "$RG"
run_prs
check "exit 1, an error row" [ "$rc:$(rrow "$OLD_NODE" status)" = "1:error" ]
check "  the note says it was behind and why the edit was refused, not that it was rebuilt" \
  bash -c "n=\$(jq -r 'select(.image == \"$OLD_NODE\") | .note' '$res'); [[ \$n == 'behind main; the edited tree fails the lifecycle check:'* ]] && [[ \$n != *'rebuilt because'* ]]"
check "  head unchanged" [ "$(head_of "$RG")" = "$nsha" ]
check "  no PR edit or create, nothing dispatched" not_logged '^(pr (edit|create)|workflow run)'
TODAY=$TODAY0

echo "prs 6: closed unmerged for the same change -> not reopened"
fixtures r6; py_ga; scenario r6
pr_stub "$BR" 77 CLOSED "python:$PY-slim-trixie" add "$PY_IMG"
run_prs
check "exit 0, skipped" [ "$rc:$(rrow "$PY_IMG" status)" = "0:skipped" ]
check "  no branch, no write" bash -c "[ -z '$(head_of "$BR")' ] && [ ! -s '$log' ]"
fixtures r6b; py_ga; scenario r6b
pr_stub "$BR" 78 CLOSED "python:$PY-slim-trixie" add "$PY_IMG" '[{"name": "something-else"}]'
run_prs
check "closed by a person (no superseded label): still a veto" [ "$rc:$(rrow "$PY_IMG" status)" = "0:skipped" ]
fixtures r6c; py_ga; scenario r6c
pr_stub "$BR" 79 CLOSED "python:$PY-slim-trixie" add "$PY_IMG" '[{"name": "lifecycle-superseded"}]'
run_prs
check "closed by this workflow as no longer due: not a veto, a fresh PR opens" [ "$rc:$(rrow "$PY_IMG" status)" = "0:ok" ]
check "  created, not reopened" bash -c "grep -q '^pr create .* --head $BR ' '$log' && ! grep -q '^pr reopen' '$log'"

echo "prs 7: deprecate, then retire, through pull requests"
fixtures r7; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day 30)\""; scenario r7
run_prs
DB="lifecycle/deprecate-$OLD_NODE"
check "deprecate: exit 0, ok" [ "$rc:$(rrow "$OLD_NODE" status)" = "0:ok" ]
check "  the change is docs and the record only, so CI builds nothing" \
  [ "$(git -C "$origin" diff --name-only main "$DB" | paste -sd' ' -)" = ".github/lifecycle.json README.md SECURITY.md docs/images.md" ]
check "  the title says when" grep -q "^pr create .* --title Deprecate $OLD_NODE: Node.js $OLD_NODE_CYC reaches end of support on $(day 30)" "$log"
fixtures r7b; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day -1)\""; scenario r7b with_eol_state
run_prs
RB_="lifecycle/retire-$OLD_NODE"
check "retire: exit 0, ok" [ "$rc:$(rrow "$OLD_NODE" status)" = "0:ok" ]
rm -rf "$d/branch"; mkdir "$d/branch"; git -C "$origin" archive "$RB_" | tar xmf - -C "$d/branch"
check "  the directory is removed on the branch" [ ! -e "$d/branch/$OLD_NODE" ]
check "  and the branch passes the lifecycle check" "$lc" check --root "$d/branch"
check "  the body tells the owner about the package" grep -q 'Delete this package' "$log.body"

echo "prs 8: endoflife.date unreachable -> exit 0, warnings in the summary, nothing written"
fixtures r8; for p in python nodejs php ruby eclipse-temurin dotnet debian ubuntu; do serve "https://endoflife.date/api/v1/products/$p/" @fail; done
scenario r8
run_prs
check "exit 0" [ "$rc" -eq 0 ]
check "no gh write, no branch" bash -c "[ ! -s '$log' ] && [ -z \"\$(git -C '$origin' for-each-ref refs/heads/lifecycle)\" ]"
check "the summary lists the warnings" grep -q '^Warnings (no action was taken on anything they affect):' "$out"

echo "prs 9: a failed dispatch is an error, after everything else was done"
fixtures r9; py_ga; scenario r9
FAKE_GH_FAIL='^workflow run security\.yml' run_prs
check "exit 1" [ "$rc" -eq 1 ]
check "  the row is an error naming the dispatch" bash -c "jq -r 'select(.image == \"$PY_IMG\") | .status + \" \" + .note' '$res' | grep -q '^error gh workflow run security.yml failed'"
check "  Build and Push was still dispatched" logged "workflow run build-and-push.yml --repo o/r --ref $BR"

echo "prs 10: a GA line still waiting for its tag is a notice in the run, every day it waits"
fixtures r10; release python "{\"name\": \"$PY\", \"releaseDate\": \"$(day -30)\"}"; hub404 python "$PY-slim-trixie"
scenario r10
GITHUB_ACTIONS=true run_prs
check "exit 0, nothing written" bash -c "[ $rc -eq 0 ] && [ ! -s '$log' ]"
check "a ::notice:: annotation names the line and the tag" grep -q "^::notice::python $PY is released and supported upstream, but not yet published as python:$PY-slim-trixie" "$out"
check "the summary lists it under waiting" grep -q '^Waiting for an upstream tag (checked again tomorrow):' "$out"
check "  and it is not a warning" bash -c "! grep -q '^::warning::' '$out'"

echo "prs 11: an open lifecycle PR that is no longer due is closed, labelled, its branch deleted"
# main records ci-<old node> deprecated, and a retirement PR is open for it;
# then upstream moved its end of support 200 days out.
moved() { echo "[$(dep_entry "$OLD_NODE" "$(day -1)" "$(day -60)")]" > "$1/.github/lifecycle.json"; "$lc" render --root "$1"; }
RT="lifecycle/retire-$OLD_NODE"
fixtures r11; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day 200)\""; scenario r11 moved
seed_branch "$RT" "$BOT"; open_pr 600 "$RT"
echo '[{"name":"lifecycle-superseded"}]' > "$stub/labels.json"
run_prs
check "exit 0" [ "$rc" -eq 0 ]
check "the date correction is today's plan: a deprecation PR" bash -c "grep -q '^pr create .* --head lifecycle/deprecate-$OLD_NODE ' '$log'"
check "the stale retirement is labelled first" logged "pr edit 600 --repo o/r --add-label lifecycle-superseded"
check "  then closed with a comment, and its branch deleted" grep -q "^pr close 600 --repo o/r --comment No longer due as of $TODAY: today's plan has \`deprecate\` for \`$OLD_NODE\` instead (end of support $(day 200)).* --delete-branch\$" "$log"
check "  label before close" bash -c "[ \$(grep -n '^pr edit 600 ' '$log' | cut -d: -f1) -lt \$(grep -n '^pr close 600 ' '$log' | cut -d: -f1) ]"
check "  and the summary row says so" [ "$(jq -r 'select(.pr == "#600") | .status' "$res")" = closed ]
echo "prs 12: an outage never closes anything"
fixtures r12; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day 200)\""; serve "https://endoflife.date/api/v1/products/nodejs/" @fail
scenario r12 moved
seed_branch "$RT" "$BOT"; open_pr 601 "$RT"
run_prs
check "exit 0, and no gh write at all" bash -c "[ $rc -eq 0 ] && [ ! -s '$log' ]"
check "  the branch is still there" [ -n "$(head_of "$RT")" ]
echo "prs 13: a stale PR someone else committed to is left open, with a warning"
fixtures r13; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day 200)\""; scenario r13 moved
seed_branch "$RT" human@example.com; open_pr 602 "$RT"
run_prs
check "exit 0, not closed" bash -c "[ $rc -eq 0 ] && ! grep -q '^pr \(close\|edit\) 602 ' '$log'"
check "  a warning names it" grep -q "#602 ($RT) is no longer due, but it has commits not made by this workflow (human@example.com)" "$out"
echo "prs 14: what is still due, and what is not ours, stays open"
fixtures r14; py_ga; scenario r14
open_pr 603 "$BR"                                         # due today: handled by the add, not closed
open_pr 604 "lifecycle/retire-ci-go"                      # not a family this script manages
open_pr 605 "lifecycle/retire-$OLD_NODE" someone          # a person's branch of that name
run_prs
check "exit 0" [ "$rc" -eq 0 ]
check "none of them closed" not_logged '^pr close'
check "  the unmanaged one is a warning" grep -q '#604 (lifecycle/retire-ci-go): not a lifecycle change this script makes' "$out"

# --- the GitHub App token (image-lifecycle.yml mints it and sets GH_TOKEN_IS_APP=1) --
# With it, a push and a PR start the pull_request workflows by themselves, so
# nothing is dispatched after one. The workflow's own token is kept for what the
# App is not granted: dispatching, and reading check runs. Every `scenario`
# starts a fresh log, and a fresh token log beside it.
tok_of() { grep -F "$1|" "$log.tok" | cut -d'|' -f2 | sort -u | paste -sd, - || true; } # CALL -> the tokens it carried
app_env() { export GH_TOKEN=app-secret GH_WORKFLOW_TOKEN=wf-secret GH_TOKEN_IS_APP=1; }
app_off() { unset GH_TOKEN GH_WORKFLOW_TOKEN GH_TOKEN_IS_APP; }

echo "prs 15: App token -> pushed and opened with it, CI not dispatched"
fixtures r15; py_ga; scenario r15
app_env; run_prs; app_off
check "exit 0, ok" [ "$rc:$(rrow "$PY_IMG" status)" = "0:ok" ]
check "  the row says CI started by the push" [ "$(rrow "$PY_IMG" did)" = "opened, CI started by the push" ]
check "the PR was created with the App token" [ "$(tok_of 'pr create')" = app-secret ]
check "  the branch is on origin, still the bot's own commit" \
  [ "$(git -C "$origin" log -1 --format='%ae %ce' "$BR")" = "$BOT $BOT" ]
check "nothing dispatched: the push starts CI, and a dispatch too would run it twice" not_logged '^workflow run'
check "the body says CI starts by itself, not by dispatch" \
  bash -c "grep -q 'CI starts by itself' '$log.body' && ! grep -q 'dispatching' '$log.body'"
check "  and still records the action for the next run" grep -qxF "<!-- image-lifecycle: action=add image=$PY_IMG key=python:$PY-slim-trixie -->" "$log.body"

echo "prs 16: App token -> a head with no usable pull_request run is rebuilt and pushed with the App token, never dispatched"
# A dispatched run does not satisfy the ruleset's required checks, so the green
# check runs below (a PR that was open before the App) are no reason to keep it.
sha=$(head_of "$BR")
pr_stub "$BR" 501 OPEN "python:$PY-slim-trixie" add "$PY_IMG"
printf '%s' "$CHECKS_ALL" > "$stub/checks-${BR//\//_}.json"
printf '%s' "$RUNS_DISPATCHED" > "$stub/runs-${BR//\//_}.json"
: > "$log"; rm -f "$log.tok"
app_env; run_prs; app_off
check "exit 0, rebuilt" [ "$rc:$(rrow "$PY_IMG" status)" = "0:ok" ]
check "  the row says CI started by the push" [ "$(rrow "$PY_IMG" did)" = "updated #501 (was python:$PY-slim-trixie), CI started by the push" ]
check "a new head commit on main" bash -c "[ '$(head_of "$BR")' != '$sha' ] && [ '$(git -C "$origin" rev-parse "$BR^")' = '$(main_sha)' ]"
check "  the note says why" bash -c "jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -qF 'rebuilt and pushed with the App token: ${sha:0:12} has no pull_request run that counts for build-and-push.yml, security.yml'"
check "the PR was edited with the App token" [ "$(tok_of 'pr edit')" = app-secret ]
check "nothing was dispatched, in either workflow" not_logged '^workflow run'
check "the body still records the action for the next run" grep -qxF "<!-- image-lifecycle: action=add image=$PY_IMG key=python:$PY-slim-trixie -->" "$log.body"
# Every pull_request run is there (one running, one red): nothing is written, and
# the check runs are not even read.
sha=$(head_of "$BR")
printf '%s' "$RUNS_PR" > "$stub/runs-${BR//\//_}.json"; echo 1 > "$stub/checks-${BR//\//_}.exit"
: > "$log"; app_env; run_prs; app_off
rm -f "$stub/checks-${BR//\//_}.exit"
check "pull_request runs present: unchanged, exit 0" [ "$rc:$(rrow "$PY_IMG" status)" = "0:unchanged" ]
check "  no write at all, branch untouched" bash -c "[ ! -s '$log' ] && [ '$(head_of "$BR")' = '$sha' ]"
# Held for a maintainer's approval, or cancelled: no result, so rebuilt.
jq '.workflow_runs |= map(.conclusion = "action_required")' <<<"$RUNS_PR" > "$stub/runs-${BR//\//_}.json"
: > "$log"; app_env; run_prs; app_off
check "runs held as action_required: rebuilt" [ "$(head_of "$BR")" != "$sha" ]
sha=$(head_of "$BR")
jq '(.workflow_runs[] | select(.path | startswith(".github/workflows/security.yml")) | .conclusion) = "cancelled"' <<<"$RUNS_PR" > "$stub/runs-${BR//\//_}.json"
: > "$log"; app_env; run_prs; app_off
check "a cancelled pull_request run: rebuilt, and the note names that workflow only" \
  bash -c "[ '$(head_of "$BR")' != '$sha' ] && jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -qF 'that counts for security.yml (a dispatched'"
check "  nothing dispatched" not_logged '^workflow run'
# The runs cannot be read: an error, not a guess either way.
sha=$(head_of "$BR")
echo '{"message":"Server Error"}' > "$stub/runs-${BR//\//_}.json"; echo 1 > "$stub/runs-${BR//\//_}.exit"
: > "$log"; app_env; run_prs; app_off
rm -f "$stub/runs-${BR//\//_}.exit"
check "unreadable pull_request runs: exit 1, an error row" [ "$rc:$(rrow "$PY_IMG" status)" = "1:error" ]
check "  and the log says which read failed, as the pin bump's does" grep -qF "could not read the pull_request runs on $sha (exit 1)" "$out"
check "  nothing pushed, edited or dispatched" bash -c "[ '$(head_of "$BR")' = '$sha' ] && [ ! -s '$log' ]"
# Behind main with a clean merge that equals a rebuild: kept in the fallback
# (prs 4a), but in App mode still rebuilt when its head has no usable run.
move_main clean
sha=$(head_of "$BR")
check "the PR's branch is behind main, and merges into it cleanly" bash -c "! git -C '$origin' merge-base --is-ancestor main '$BR' && git -C '$origin' merge-tree --write-tree main '$BR' >/dev/null"
printf '%s' "$RUNS_PR" > "$stub/runs-${BR//\//_}.json"
: > "$log"; app_env; run_prs; app_off
check "  with pull_request runs: left as it is" bash -c "[ '$(head_of "$BR")' = '$sha' ] && [ ! -s '$log' ]"
printf '%s' "$RUNS_DISPATCHED" > "$stub/runs-${BR//\//_}.json"
: > "$log"; app_env; run_prs; app_off
check "  without any: rebuilt onto main, pushed with the App token" \
  bash -c "[ '$(head_of "$BR")' != '$sha' ] && [ '$(git -C "$origin" rev-parse "$BR^")' = '$(main_sha)' ] && [ '$(tok_of 'pr edit')' = app-secret ]"
check "  and not described as rebuilt for being behind" bash -c "! jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -q 'rebuilt because the branch was behind'"
check "  nothing dispatched" not_logged '^workflow run'

echo "prs 16a: App token -> a head re-pushed only for its CI is rebuilt as of the day it was built, so dated fields do not move"
fixtures r16a; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day 30)\""; scenario r16a
run_prs
DB="lifecycle/deprecate-$OLD_NODE"
check "deprecate branch: exit 0, ok" [ "$rc:$(rrow "$OLD_NODE" status)" = "0:ok" ]
pr_stub "$DB" 520 OPEN "$(day 30)" deprecate "$OLD_NODE"
printf '%s' "$RUNS_DISPATCHED" > "$stub/runs-${DB//\//_}.json"
TODAY0=$TODAY; TODAY=$(day 1)
nsha=$(head_of "$DB"); ntree=$(git -C "$origin" rev-parse "$nsha^{tree}"); : > "$log"; rm -f "$log.tok"
app_env; run_prs; app_off
check "next day, no usable pull_request run: exit 0, rebuilt and pushed with the App token" \
  bash -c "[ '$rc:$(rrow "$OLD_NODE" status)' = '0:ok' ] && [ '$(head_of "$DB")' != '$nsha' ] && [ '$(tok_of 'pr edit')' = app-secret ]"
check "  the same tree as the head the maintainer saw: a pure CI re-push" [ "$(git -C "$origin" rev-parse "$DB^{tree}")" = "$ntree" ]
check "  the announcement date is still the day it was built" bash -c "git -C '$origin' show '$DB:.github/lifecycle.json' | jq -e --arg i '$OLD_NODE' --arg d '$TODAY0' 'any(.[]; .image == \$i and .announced == \$d)'"
check "  the note says so" bash -c "jq -r 'select(.image == \"$OLD_NODE\") | .note' '$res' | grep -qF 'rebuilt as of $TODAY0, the day the branch was built'"
check "  nothing dispatched" not_logged '^workflow run'
TODAY=$TODAY0

echo "prs 16b: pull_request run states: stale is missing, startup_failure and skipped are present, another workflow's run does not count"
fixtures r16c; py_ga; scenario r16c
run_prs
pr_stub "$BR" 530 OPEN "python:$PY-slim-trixie" add "$PY_IMG"
runs_as() { jq "$1" <<<"$RUNS_PR" > "$stub/runs-${BR//\//_}.json"; } # JQ-FILTER -- RUNS_PR changed by it
sha=$(head_of "$BR"); runs_as '.workflow_runs |= map(.status = "completed" | .conclusion = "stale")'
: > "$log"; app_env; run_prs; app_off
check "stale runs: rebuilt, and the note names both workflows" \
  bash -c "[ '$(head_of "$BR")' != '$sha' ] && jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -qF 'that counts for build-and-push.yml, security.yml'"
sha=$(head_of "$BR"); runs_as '.workflow_runs |= map(.status = "completed" | .conclusion = "skipped")'
: > "$log"; app_env; run_prs; app_off
check "skipped runs are present: unchanged, nothing written" bash -c "[ '$rc:$(rrow "$PY_IMG" status)' = '0:unchanged' ] && [ '$(head_of "$BR")' = '$sha' ] && [ ! -s '$log' ]"
check "  and nothing is said about a failure to start" bash -c "! jq -r 'select(.image == \"$PY_IMG\") | .did + .note' '$res' | grep -q 'failed to start'"
runs_as '.workflow_runs |= map(.status = "completed" | .conclusion = "startup_failure")'
: > "$log"; app_env; run_prs; app_off
check "startup_failure is present: unchanged, exit 0, not re-pushed" bash -c "[ '$rc:$(rrow "$PY_IMG" status)' = '0:unchanged' ] && [ '$(head_of "$BR")' = '$sha' ] && [ ! -s '$log' ]"
check "  but the row says the pull_request run failed to start" \
  bash -c "jq -r 'select(.image == \"$PY_IMG\") | .did' '$res' | grep -qF 'the pull_request run of build-and-push.yml, security.yml failed to start'"
check "  and so does the note" bash -c "jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -qF '(startup_failure); a maintainer should look'"
check "  and the run has a warning for it" grep -qF "failed to start (startup_failure)" "$out"
# One workflow's run did start and the other did not: the second is the one that counts as present-but-failed.
runs_as '.workflow_runs |= map(if (.path | startswith(".github/workflows/security.yml")) then .status = "completed" | .conclusion = "startup_failure" else . end)'
: > "$log"; app_env; run_prs; app_off
check "one workflow failed to start, the other ran: only the first is named" \
  bash -c "[ '$(head_of "$BR")' = '$sha' ] && jq -r 'select(.image == \"$PY_IMG\") | .did' '$res' | grep -qF 'the pull_request run of security.yml failed to start'"
# A pull_request run of some other workflow does not stand in for them.
runs_as '.workflow_runs |= map(.path = ".github/workflows/build-image.yml")'
: > "$log"; app_env; run_prs; app_off
check "runs of another workflow only: rebuilt, and the note names both" \
  bash -c "[ '$(head_of "$BR")' != '$sha' ] && jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -qF 'that counts for build-and-push.yml, security.yml'"
sha=$(head_of "$BR")
runs_as '.workflow_runs |= map(if (.path | startswith(".github/workflows/build-and-push.yml")) then .path = ".github/workflows/build-image.yml" else . end)'
: > "$log"; app_env; run_prs; app_off
check "a run of another workflow in place of Build and Push: rebuilt, and only that one is named" \
  bash -c "[ '$(head_of "$BR")' != '$sha' ] && jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -qF 'that counts for build-and-push.yml (a dispatched'"

echo "prs 16c: App token -> a head already pushed with the App that still has no usable run is not pushed again"
fixtures r16d; py_ga; scenario r16d
app_env; run_prs; app_off
sha=$(head_of "$BR")
check "the App push is recorded in the PR body against its head commit" grep -qxF "<!-- app-push: $sha -->" "$log.body"
# The PR's body as the App's run wrote it, with the marker for MARKED-SHA.
marked_pr() { # MARKED-SHA
  pr_stub "$BR" 540 OPEN "python:$PY-slim-trixie" add "$PY_IMG"
  jq --arg m "<!-- app-push: $1 -->" '.[0].body += "\n" + $m' "$stub/pr-${BR//\//_}.json" > "$stub/x.json" && mv "$stub/x.json" "$stub/pr-${BR//\//_}.json"
}
marked_pr "$sha"
printf '%s' "$RUNS_DISPATCHED" > "$stub/runs-${BR//\//_}.json"
: > "$log"; app_env; run_prs; app_off
check "no usable run on the head the App pushed: exit 1, an error row" [ "$rc:$(rrow "$PY_IMG" status)" = "1:error" ]
check "  the row says App pushes appear to be held, and who should look" \
  bash -c "jq -r 'select(.image == \"$PY_IMG\") | .note' '$res' | grep -qF 'App pushes appear to be held: ${sha:0:12} was already pushed with the App token and still has no pull_request run that counts for build-and-push.yml, security.yml, so it is not pushed again; a maintainer should check the App setup'"
check "  nothing pushed, edited or dispatched" bash -c "[ '$(head_of "$BR")' = '$sha' ] && [ ! -s '$log' ]"
# The marker is for that head only: a head the App did not push is still re-pushed.
marked_pr 0000000000000000000000000000000000000000
: > "$log"; app_env; run_prs; app_off
check "a marker for another head does not stop the re-push" [ "$rc:$(rrow "$PY_IMG" status):$([ "$(head_of "$BR")" != "$sha" ] && echo new)" = "0:ok:new" ]
# Once its runs exist, the same marked head is healthy.
sha=$(head_of "$BR"); marked_pr "$sha"
printf '%s' "$RUNS_PR" > "$stub/runs-${BR//\//_}.json"
: > "$log"; app_env; run_prs; app_off
check "the marked head with its runs present: unchanged, exit 0, nothing written" bash -c "[ '$rc:$(rrow "$PY_IMG" status)' = '0:unchanged' ] && [ ! -s '$log' ]"

echo "prs 17: no App -> dispatched after the push as before, with the workflow token when one is given"
fixtures r17; py_ga; scenario r17
export GH_TOKEN=gha-secret GH_WORKFLOW_TOKEN=wf-secret
run_prs
app_off
check "exit 0, ok, both workflows dispatched" bash -c "[ '$rc' = 0 ] && [ \"\$(grep -c '^workflow run' '$log')\" -eq 2 ]"
check "  the row says so" [ "$(rrow "$PY_IMG" did)" = "opened, build-and-push.yml dispatched, security.yml dispatched" ]
check "  dispatched with the workflow token" [ "$(tok_of 'workflow run')" = wf-secret ]
check "  and the PR created with GH_TOKEN" [ "$(tok_of 'pr create')" = gha-secret ]
check "the body says CI was dispatched" grep -q 'CI was started by dispatching' "$log.body"

echo "prs 17a: GH_TOKEN_IS_APP is App mode only when it is exactly 1"
for v in true yes 0 ' 1'; do
  fixtures r17a; py_ga; scenario r17a
  GH_TOKEN=gha-secret GH_WORKFLOW_TOKEN=wf-secret GH_TOKEN_IS_APP="$v" run_prs
  check "GH_TOKEN_IS_APP='$v': the fallback, dispatched after the push" \
    bash -c "[ '$rc' = 0 ] && [ \"\$(grep -c '^workflow run' '$log')\" -eq 2 ] && [ '$(rrow "$PY_IMG" did)' = 'opened, build-and-push.yml dispatched, security.yml dispatched' ]"
  check "  and no app-push marker in the body" bash -c "! grep -q 'app-push' '$log.body'"
done

echo "prs 18: App token, dry run -> no token printed, no dispatch"
fixtures r18; py_ga; scenario r18
app_env; DRY_RUN=1 run_prs; app_off
check "exit 0" [ "$rc" -eq 0 ]
check "no secret in the output" bash -c "! grep -q 'app-secret\|wf-secret' '$out'"
check "no dispatch is printed, since none would be made" bash -c "! grep -q 'workflow run' '$out'"

echo "prs 19: closing what is no longer due also covers the configured App's PRs, and only its"
# The setup of prs 11: a retirement PR is open for a change that is no longer due.
stale_scenario() { # NAME -- main as in prs 11, the retirement branch on origin
  fixtures "$1"; set_rel nodejs "$OLD_NODE_CYC" eolFrom "\"$(day 200)\""; scenario "$1" moved
  seed_branch "$RT" "$BOT"
  echo '[{"name":"lifecycle-superseded"}]' > "$stub/labels.json"
}
stale_scenario r19a; open_pr 610 "$RT" 'my-app[bot]' Bot
BOT_APP_SLUG=my-app run_prs
check "the App's PR is closed as no longer due (labelled first, branch deleted)" \
  bash -c "grep -qxF 'pr edit 610 --repo o/r --add-label lifecycle-superseded' '$log' && grep -q '^pr close 610 .* --delete-branch\$' '$log'"
stale_scenario r19b; open_pr 611 "$RT" 'my-app[bot]' Bot
run_prs
check "App not configured (BOT_APP_SLUG empty): its PR is not looked at" not_logged '^pr (close|edit) 611 '
stale_scenario r19c; open_pr 612 "$RT" 'other-app[bot]' Bot
BOT_APP_SLUG=my-app run_prs
check "another App's login is not accepted" not_logged '^pr (close|edit) 612 '
stale_scenario r19d; open_pr 613 "$RT" 'my-app[bot]' User
BOT_APP_SLUG=my-app run_prs
check "the configured login with the account type User is not accepted" not_logged '^pr (close|edit) 613 '
stale_scenario r19e; open_pr 614 "$RT" 'my-app[bot]' Bot; open_pr 615 "lifecycle/retire-ci-go" 'my-app[bot]' Bot
BOT_APP_SLUG='my-app[bot]' run_prs
check "a slug with [bot] is invalid: ignored, so nothing of the App's is closed" not_logged '^pr (close|edit) 61[45] '
check "  and the summary says the variable was ignored, without printing it" \
  bash -c "grep -q 'BOT_APP_SLUG is not a bare GitHub App slug' '$out' && [ \"\$(grep -c 'my-app' '$out')\" -eq 0 ]"
stale_scenario r19f; open_pr 616 "$RT"
BOT_APP_SLUG=my-app run_prs
check "github-actions[bot]'s PR is still closed with an App configured" grep -q '^pr close 616 ' "$log"

echo
echo "$pass passed, $failures failed"
[ "$failures" -eq 0 ]
