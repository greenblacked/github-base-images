#!/usr/bin/env bash
# Offline tests for scripts/merge-bot-prs.sh. No network and no git: every
# read-only GitHub query is answered from a stub directory (MERGE_BOT_GH_STUB)
# in the shape the REST API returns -- checked against the live API for the
# pull, commit, check-run and compare objects -- and every write goes to a
# fake gh on PATH that logs it, and refuses the calls a case says should fail.
#
#   ./scripts/test-merge-bot-prs.sh    # run by scripts/lint.sh, so CI runs it too
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
bot="$here/merge-bot-prs.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
# The fake: log every call, keep any --body-file, refuse what FAKE_GH_FAIL
# matches (saying FAKE_GH_ERR, when set, as GitHub would). Reads never get
# here: they come from the stub directory.
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
prev=""
for a in "$@"; do [ "$prev" = --body-file ] && cp "$a" "$FAKE_GH_LOG.body"; prev="$a"; done
if [ -n "${FAKE_GH_FAIL:-}" ] && printf '%s\n' "$*" | grep -qE "$FAKE_GH_FAIL"; then
  echo "${FAKE_GH_ERR:-gh (fake): refused: $*}" >&2; exit 1
fi
exit 0
EOF
chmod +x "$work/bin/gh"

sha() { printf '%s' "$1" | sha1sum | cut -d' ' -f1; }
MAIN=$(sha main); OLDMAIN=$(sha old-main)
DEP_EMAIL='49699333+dependabot[bot]@users.noreply.github.com'
GHA_EMAIL='41898282+github-actions[bot]@users.noreply.github.com'
CHECKS=("CI result" "Repository secret scan" "CodeQL (workflows)" "Dependency review")

# --- fixture writers ------------------------------------------------------------
# scenario NAME -- an empty stub directory with main's head, and an empty log.
scenario() {
  d="$work/$1"; rm -rf "$d"; mkdir -p "$d/stub"
  stub="$d/stub"; log="$d/gh.log"; : > "$log"
  jq -n --arg s "$MAIN" '{ref: "refs/heads/main", object: {sha: $s, type: "commit"}}' > "$stub/main.json"
  echo '[]' > "$stub/prs.json"
}
# commit SHA PARENT[,PARENT2] AUTHOR_LOGIN AUTHOR_EMAIL COMMITTER_LOGIN COMMITTER_EMAIL VERIFIED
commit() {
  jq -nc --arg sha "$1" --arg parents "$2" --arg al "$3" --arg ae "$4" --arg cl "$5" --arg ce "$6" --argjson v "$7" '
    {sha: $sha,
     commit: {author: {name: $al, email: $ae}, committer: {name: $cl, email: $ce},
              message: "m", verification: {verified: $v, reason: (if $v then "valid" else "unsigned" end)}},
     author: (if $al == "" then null else {login: $al, type: "Bot"} end),
     committer: (if $cl == "" then null else {login: $cl, type: "Bot"} end),
     parents: ($parents | split(",") | map({sha: .}))}'
}
dep_commit() { commit "$1" "${2:-$OLDMAIN}" 'dependabot[bot]' "$DEP_EMAIL" web-flow noreply@github.com true; }
gha_commit() { commit "$1" "${2:-$OLDMAIN}" 'github-actions[bot]' "$GHA_EMAIL" 'github-actions[bot]' "$GHA_EMAIL" false; }
# A merge of main into the branch, as update-branch makes it.
refresh_commit() { commit "$1" "$2,$3" 'github-actions[bot]' "$GHA_EMAIL" web-flow noreply@github.com true; }

# pr N KIND HEAD [LABEL...] -- a candidate PR in the list, with its detail
# (open, mergeable) and, unless a case replaces them, one bot commit and all
# four checks green.
pr() {
  local n="$1" kind="$2" head="$3"; shift 3
  local login ref
  case "$kind" in
    dependabot) login='dependabot[bot]'; ref="dependabot/github_actions/x-$n" ;;
    lifecycle)  login='github-actions[bot]'; ref="lifecycle/add-ci-x$n" ;;
    *)          login='github-actions[bot]'; ref="pin-bump/tool-$n" ;;
  esac
  local labels; labels=$(printf '%s\n' "$@" | jq -R . | jq -sc 'map(select(. != "") | {name: .})')
  jq --argjson n "$n" --arg l "$login" --arg r "$ref" --arg s "$head" --argjson labels "$labels" \
    '. + [{number: $n, user: {login: $l, type: "Bot"}, draft: false, labels: $labels,
           head: {ref: $r, sha: $s, repo: {full_name: "o/r"}}, base: {ref: "main"}}]' \
    "$stub/prs.json" > "$stub/prs.tmp" && mv "$stub/prs.tmp" "$stub/prs.json"
  # A pin-bump PR's body ends in the marker scripts/pin-bump-prs.sh writes;
  # an `auto` one by default, which merges on green (case 23 covers the rest).
  if [ "$kind" = pin-bump ]; then
    printf 'text\n\n<!-- pin-bump: unit=tool-%s to=1.0.0 class=auto seen=2026-01-01 fp=0123456789abcdef -->\n' "$n" > "$stub/body-$n.txt"
  fi
  detail "$n" "$head" 1 true "$labels"
  if [ "$kind" = dependabot ]; then dep_commit "$head" | jq -s . > "$stub/commits-$n.json"
  else gha_commit "$head" | jq -s . > "$stub/commits-$n.json"; fi
  checks "$n" success success success success
  echo '[]' > "$stub/comments-$n.json"
  files "$n" "ci-node22/Dockerfile.ci"
}
# files N PATH... -- the PR's changed files, as `GET pulls/N/files` lists them.
files() {
  local n="$1"; shift
  printf '%s\n' "$@" | jq -R '{filename: ., status: "modified"}' | jq -s . > "$stub/files-$n.json"
}
# detail N HEAD COMMITS MERGEABLE [LABELS-JSON] [FILE] -- the PR as
# `GET pulls/N` returns it; FILE defaults to pr-N.json (pr-N.2.json is the
# second read: the re-check right before a write). Its body is body-N.txt,
# when there is one.
detail() {
  jq -n --argjson n "$1" --arg s "$2" --argjson c "$3" --argjson m "$4" --argjson l "${5:-[]}" \
    --arg b "$(cat "$stub/body-$1.txt" 2>/dev/null || true)" \
    '{number: $n, state: "open", draft: false, head: {sha: $s}, commits: $c, mergeable: $m, labels: $l, body: $b}' \
    > "$stub/${6:-pr-$1.json}"
}
# body N TEXT -- replace the PR's body, in every read of it.
body() {
  local f
  printf '%s\n' "$2" > "$stub/body-$1.txt"
  for f in "$stub/pr-$1.json" "$stub/pr-$1".*.json; do
    [ -f "$f" ] || continue
    jq --arg b "$2" '.body = $b' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  done
}
# pin_marker N CLASS SEEN [UNIT] -- a pin-bump body whose marker says CLASS,
# first seen SEEN ("-" for no seen field).
pin_marker() {
  local seen=""
  [ "$3" = - ] || seen=" seen=$3"
  body "$1" "text

<!-- pin-bump: unit=${4:-tool-$1} to=1.0.0 class=$2$seen fp=0123456789abcdef -->"
}
# checks N S1 S2 S3 S4 -- the latest run of each required check, in
# CHECKS order: success, failure, cancelled, in_progress, skipped, or none.
checks() {
  local n="$1"; shift
  local i=0 runs="" st
  for st in "$@"; do
    if [ "$st" != none ]; then
      runs="$runs$(jq -nc --argjson id "$((1000 + i))" --arg name "${CHECKS[$i]}" --arg st "$st" '
        {id: $id, name: $name, app: {slug: "github-actions"},
         status: (if $st == "in_progress" then "in_progress" else "completed" end),
         conclusion: (if $st == "in_progress" then null else $st end)}')"
    fi
    i=$((i + 1))
  done
  printf '%s' "$runs" | jq -s '{total_count: length, check_runs: .}' > "$stub/checks-$n.json"
}
# add_run N ID NAME CONCLUSION [APP] -- one more check run.
add_run() {
  jq --argjson id "$2" --arg name "$3" --arg c "$4" --arg app "${5:-github-actions}" \
    '.check_runs += [{id: $id, name: $name, app: {slug: $app}, status: "completed", conclusion: $c}]
     | .total_count = (.check_runs | length)' "$stub/checks-$1.json" > "$stub/c.tmp" && mv "$stub/c.tmp" "$stub/checks-$1.json"
}
# marker N HEAD MAIN [LOGIN TYPE] -- a refresh marker comment.
marker() {
  jq --arg h "$2" --arg m "$3" --arg l "${4:-github-actions[bot]}" --arg t "${5:-Bot}" \
    '. + [{user: {login: $l, type: $t}, body: ("text\n\n<!-- merge-bot: refresh head=" + $h + " main=" + $m + " -->")}]' \
    "$stub/comments-$1.json" > "$stub/m.tmp" && mv "$stub/m.tmp" "$stub/comments-$1.json"
}

# run_bot [ENV=VALUE...] -- sets rc, out, res.
run_bot() {
  out="$d/out"; res="$d/results.jsonl"; rc=0; rm -f "$res"
  env PATH="$work/bin:$PATH" GITHUB_REPOSITORY=o/r MERGE_BOT_GH_STUB="$stub" MERGE_BOT_RESULTS="$res" \
    FAKE_GH_LOG="$log" MERGE_BOT_POLL_ATTEMPTS=2 MERGE_BOT_POLL_DELAY=0 MERGE_BOT_MERGEABLE_DELAYS="0 0 0 0" \
    GITHUB_ACTIONS=true "$@" "$bot" > "$out" 2>&1 || rc=$?
}
field() { jq -r --argjson n "$1" --arg f "$2" 'select(.pr == $n) | .[$f]' "$res"; }
expect() { # PR FIELD VALUE
  local got; got=$(field "$1" "$2")
  if [ "$got" = "$3" ]; then ok "#$1 $2 = $3"; else bad "#$1 $2: expected $3, got $got"; fi
}
logged()     { grep -qxF -- "$1" "$log"; }
not_logged() { ! grep -qE -- "$1" "$log"; }
no_writes()  { [ ! -s "$log" ]; }

H1=$(sha h1); H2=$(sha h2); H3=$(sha h3); MERGE=$(sha merge)

# --- cases -----------------------------------------------------------------------
echo "case 1: green PRs of both kinds merge, then main is published once"
scenario one
pr 11 dependabot "$H1"
pr 12 pin-bump "$H2" needs-review
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 11 status merged
expect 12 status merged
check "Dependabot PR merged, leased to its head" logged "pr merge 11 --repo o/r --squash --match-head-commit $H1"
check "pin-bump PR merged, needs-review is information only" logged "pr merge 12 --repo o/r --squash --match-head-commit $H2"
check "Build and Push dispatched on main" logged "workflow run build-and-push.yml --repo o/r --ref main"
check "Security dispatched on main" logged "workflow run security.yml --repo o/r --ref main"
check "  once each, for two merges" [ "$(grep -c '^workflow run' "$log")" -eq 2 ]
check "summary has a row per PR" bash -c "grep -q '^| #11 | dependabot/github_actions/x-11 |' '$out' && grep -q '^| #12 | pin-bump/tool-12 |' '$out'"

echo "case 2: who and what is a candidate"
scenario two
pr 21 dependabot "$H1"
# A fork's branch named like Dependabot's, and a human's PR: neither is read.
jq --arg s "$H2" '. + [{number: 22, user: {login: "dependabot[bot]"}, labels: [], head: {ref: "dependabot/npm/x", sha: $s, repo: {full_name: "fork/r"}}},
                        {number: 23, user: {login: "someone"}, labels: [], head: {ref: "dependabot/npm/y", sha: $s, repo: {full_name: "o/r"}}},
                        {number: 24, user: {login: "github-actions[bot]"}, labels: [], head: {ref: "feature/x", sha: $s, repo: {full_name: "o/r"}}}]' \
  "$stub/prs.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/prs.json"
run_bot
check "exit 0" [ "$rc" -eq 0 ]
check "only the real bot PR has a row" [ "$(jq -s 'map(.pr) | join(",")' "$res")" = '"21"' ]
check "the summary counts the rest" grep -q '1 bot pull request(s) considered; 3 other open pull request(s) left alone' "$out"
check "none of the others merged" not_logged '^pr merge 2[234] '

echo "case 3: the hold label"
scenario three
pr 31 dependabot "$H1" hold
run_bot
expect 31 status held
check "no write at all, not even a publish" no_writes

echo "case 4: commits that are not the bot's own -> left alone"
scenario four
pr 41 dependabot "$H2"
{ dep_commit "$H1"; commit "$H2" "$H1" maintainer m@example.com maintainer m@example.com false; } | jq -s . > "$stub/commits-41.json"
detail 41 "$H2" 2 true
pr 42 pin-bump "$H3"
commit "$H3" "$OLDMAIN" 'github-actions[bot]' "$GHA_EMAIL" maintainer m@example.com false | jq -s . > "$stub/commits-42.json"
# Dependabot's commit, but committed by Dependabot rather than web-flow, and
# one by web-flow but not signed: both outside what Dependabot's commits look
# like, so both fail closed.
pr 43 dependabot "$H1"
commit "$H1" "$OLDMAIN" 'dependabot[bot]' "$DEP_EMAIL" 'dependabot[bot]' "$DEP_EMAIL" true | jq -s . > "$stub/commits-43.json"
pr 44 dependabot "$H1"
commit "$H1" "$OLDMAIN" 'dependabot[bot]' "$DEP_EMAIL" web-flow noreply@github.com false | jq -s . > "$stub/commits-44.json"
# The bot's email on a commit GitHub does not attribute to the bot.
pr 45 dependabot "$H1"
commit "$H1" "$OLDMAIN" '' "$DEP_EMAIL" web-flow noreply@github.com true | jq -s . > "$stub/commits-45.json"
run_bot
check "exit 0" [ "$rc" -eq 0 ]
for n in 41 42 43 44 45; do expect "$n" status skipped; done
check "the note names the foreign commit" bash -c "jq -r 'select(.pr == 41) | .note' '$res' | grep -q 'author m@example.com'"
check "the note names a foreign committer on a pin-bump branch" bash -c "jq -r 'select(.pr == 42) | .note' '$res' | grep -q 'committer m@example.com'"
check "nothing merged, nothing published" no_writes

echo "case 5: checks that are not all green -> not merged"
scenario five
pr 51 pin-bump "$H1"; checks 51 success success in_progress success
pr 52 pin-bump "$H1"; checks 52 success none success success
pr 53 pin-bump "$H1"; checks 53 skipped success success success
pr 54 pin-bump "$H1"; checks 54 success success success failure
pr 55 pin-bump "$H1"; checks 55 cancelled success success success
# A "CI result" from another app does not stand in for GitHub Actions'.
pr 56 pin-bump "$H1"; checks 56 none success success success; add_run 56 2000 "CI result" success some-other-app
# The latest run of a name wins, both ways.
pr 57 pin-bump "$H1"; checks 57 failure success success success; add_run 57 3000 "CI result" success
pr 58 pin-bump "$H1"; checks 58 success success success success; add_run 58 3000 "CI result" failure
run_bot
check "exit 0: red is a state, not a failure of this job" [ "$rc" -eq 0 ]
expect 51 status waiting
check "  the note says which and how" bash -c "jq -r 'select(.pr == 51) | .note' '$res' | grep -q 'CodeQL (workflows) (in_progress)'"
expect 52 status waiting
expect 53 status waiting
expect 54 status red
expect 55 status red
expect 56 status waiting
expect 57 status merged
expect 58 status red
check "only #57 merged" [ "$(grep '^pr merge' "$log")" = "pr merge 57 --repo o/r --squash --match-head-commit $H1" ]
check "a red PR is a warning annotation" grep -q '^::warning::#54 pin-bump/tool-54: red: failed on' "$out"
check "a waiting PR is not" bash -c "! grep -q '^::warning::#51' '$out'"
check "a red pin-bump PR is never update-branched" not_logged 'update-branch'

echo "case 6: what cannot be read is never merged"
scenario six
pr 61 dependabot "$H1"; echo '{"message":"Server Error"}' > "$stub/checks-61.json"; echo 1 > "$stub/checks-61.exit"
pr 62 dependabot "$H1"; jq '.total_count = 150' "$stub/checks-62.json" > "$stub/c.tmp" && mv "$stub/c.tmp" "$stub/checks-62.json"
pr 63 dependabot "$H1"; detail 63 "$H1" 2 true          # the PR says 2 commits, the list has 1
pr 64 dependabot "$H1"; rm "$stub/commits-64.json"      # the commit list cannot be read
pr 65 dependabot "$H1"; echo 1 > "$stub/comments-65.exit"
pr 66 dependabot "$H1"; rm "$stub/pr-66.json"           # the PR detail cannot be read
pr 67 dependabot "$H1"; detail 67 "$H2" 1 true          # the list is older than the PR: the head moved
run_bot
check "exit 0" [ "$rc" -eq 0 ]
for n in 61 62 63 64 65 66 67; do expect "$n" status unreadable; done
check "nothing merged" no_writes
check "unreadable is a warning annotation" grep -q '^::warning::#61 .*: unreadable: could not read the check runs for: CI result' "$out"

echo "case 7: mergeability"
scenario seven
pr 71 pin-bump "$H1"; detail 71 "$H1" 1 false
pr 72 pin-bump "$H1"; detail 72 "$H1" 1 null
run_bot
expect 71 status waiting
check "  a conflict says so" bash -c "jq -r 'select(.pr == 71) | .action' '$res' | grep -q 'conflicts with main'"
expect 72 status waiting
check "neither merged" no_writes

echo "case 8: a refused merge errors that PR, after every PR was processed"
scenario eight
pr 81 dependabot "$H1"
pr 82 dependabot "$H2"
FAKE_GH_FAIL='^pr merge 81 ' run_bot
check "exit 1" [ "$rc" -eq 1 ]
expect 81 status error
expect 82 status merged
check "the merge that did happen is still published" logged "workflow run build-and-push.yml --repo o/r --ref main"
check "an error annotation" grep -q '^::error::#81 .*merge failed' "$out"
scenario eight-b
pr 83 dependabot "$H1"
FAKE_GH_FAIL='^pr merge 83 ' run_bot
check "nothing merged -> nothing published" not_logged '^workflow run'

echo "case 9: a red Dependabot PR behind main is refreshed once"
scenario nine
pr 91 dependabot "$H1"; checks 91 failure success success success
echo '{"status":"diverged","ahead_by":1,"behind_by":3}' > "$stub/compare-91.json"
jq -n --arg s "$MERGE" '{head: {sha: $s}}' > "$stub/head-91.json"
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 91 status refreshed
check "the marker comment was posted first" bash -c "head -1 '$log' | grep -q '^pr comment 91 --repo o/r --body-file '"
check "  recording head and main" grep -qxF "<!-- merge-bot: refresh head=$H1 main=$MAIN -->" "$log.body"
check "update-branch, leased to the head that was read" logged "api -X PUT repos/o/r/pulls/91/update-branch -f expected_head_sha=$H1"
check "CI dispatched on the branch" logged "workflow run build-and-push.yml --repo o/r --ref dependabot/github_actions/x-91"
check "  both workflows" logged "workflow run security.yml --repo o/r --ref dependabot/github_actions/x-91"
check "nothing merged, main not dispatched" not_logged '^(pr merge|workflow run .* --ref main$)'
# Already refreshed against this main: not again.
scenario nine-b
pr 92 dependabot "$H1"; checks 92 failure success success success
echo '{"behind_by":3}' > "$stub/compare-92.json"
marker 92 "$(sha older-head)" "$MAIN"
run_bot
expect 92 status red
check "  no second refresh against the same main" no_writes
# A marker against an older main does not stop a refresh against the new one.
scenario nine-c
pr 93 dependabot "$H1"; checks 93 failure success success success
echo '{"behind_by":1}' > "$stub/compare-93.json"
marker 93 "$(sha older-head)" "$OLDMAIN"
jq -n --arg s "$MERGE" '{head: {sha: $s}}' > "$stub/head-93.json"
run_bot
expect 93 status refreshed
# Red on a branch that is not behind: the failure is the update's own.
scenario nine-d
pr 94 dependabot "$H1"; checks 94 success success success failure
echo '{"behind_by":0}' > "$stub/compare-94.json"
run_bot
expect 94 status red
check "  no refresh" no_writes
# update-branch accepted, but the merge commit does not land in time: CI is
# left to the next run, which the heal below covers.
scenario nine-e
pr 95 dependabot "$H1"; checks 95 failure success success success
echo '{"behind_by":2}' > "$stub/compare-95.json"
jq -n --arg s "$H1" '{head: {sha: $s}}' > "$stub/head-95.json"
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 95 status refreshed
check "  updated" logged "api -X PUT repos/o/r/pulls/95/update-branch -f expected_head_sha=$H1"
check "  but no dispatch on the old head" not_logged '^workflow run'
# update-branch refused: an error, and the marker stops a retry on this main.
scenario nine-f
pr 96 dependabot "$H1"; checks 96 failure success success success
echo '{"behind_by":2}' > "$stub/compare-96.json"
FAKE_GH_FAIL='update-branch' run_bot
check "exit 1" [ "$rc" -eq 1 ]
expect 96 status error
check "  the marker was posted before the attempt" grep -q '^pr comment 96 ' "$log"
# The comment refused: no update without a marker.
scenario nine-g
pr 97 dependabot "$H1"; checks 97 failure success success success
echo '{"behind_by":2}' > "$stub/compare-97.json"
FAKE_GH_FAIL='^pr comment' run_bot
expect 97 status error
check "  no update-branch without its marker" not_logged 'update-branch'
# Whether it is behind cannot be read: unreadable, no refresh.
scenario nine-h
pr 98 dependabot "$H1"; checks 98 failure success success success
run_bot
expect 98 status unreadable
check "  no refresh on a guess" no_writes

echo "case 10: a refreshed branch -- the merge commit is accepted only with its marker"
scenario ten
pr 101 dependabot "$MERGE"
{ dep_commit "$H1"; refresh_commit "$MERGE" "$H1" "$MAIN"; } | jq -s . > "$stub/commits-101.json"
detail 101 "$MERGE" 2 true
marker 101 "$H1" "$MAIN"
run_bot
expect 101 status merged
check "merged at the merge commit" logged "pr merge 101 --repo o/r --squash --match-head-commit $MERGE"
# The same merge commit, no marker.
scenario ten-b
pr 102 dependabot "$MERGE"
{ dep_commit "$H1"; refresh_commit "$MERGE" "$H1" "$MAIN"; } | jq -s . > "$stub/commits-102.json"
detail 102 "$MERGE" 2 true
run_bot
expect 102 status skipped
check "  no marker, no merge" no_writes
# A marker written by someone else is no marker.
scenario ten-c
pr 103 dependabot "$MERGE"
{ dep_commit "$H1"; refresh_commit "$MERGE" "$H1" "$MAIN"; } | jq -s . > "$stub/commits-103.json"
detail 103 "$MERGE" 2 true
marker 103 "$H1" "$MAIN" someone User
run_bot
expect 103 status skipped
# A marker whose parents do not match this merge commit.
scenario ten-d
pr 104 dependabot "$MERGE"
{ dep_commit "$H1"; refresh_commit "$MERGE" "$H1" "$MAIN"; } | jq -s . > "$stub/commits-104.json"
detail 104 "$MERGE" 2 true
marker 104 "$H1" "$OLDMAIN"
run_bot
expect 104 status skipped
# A merge commit by a person ("Update branch" clicked), even with a marker.
scenario ten-e
pr 105 dependabot "$MERGE"
{ dep_commit "$H1"; commit "$MERGE" "$H1,$MAIN" maintainer m@example.com web-flow noreply@github.com true; } | jq -s . > "$stub/commits-105.json"
detail 105 "$MERGE" 2 true
marker 105 "$H1" "$MAIN"
run_bot
expect 105 status skipped
# The refresh merge commit on a pin-bump branch is not accepted at all.
scenario ten-f
pr 106 pin-bump "$MERGE"
{ gha_commit "$H1"; refresh_commit "$MERGE" "$H1" "$MAIN"; } | jq -s . > "$stub/commits-106.json"
detail 106 "$MERGE" 2 true
run_bot
expect 106 status skipped

echo "case 11: a refresh merge commit whose CI never started -> dispatched"
scenario eleven
pr 111 dependabot "$MERGE"
{ dep_commit "$H1"; refresh_commit "$MERGE" "$H1" "$MAIN"; } | jq -s . > "$stub/commits-111.json"
detail 111 "$MERGE" 2 true
marker 111 "$H1" "$MAIN"
checks 111 none success success success
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 111 status refreshed
check "only the workflow whose check is missing" [ "$(grep '^workflow run' "$log")" = "workflow run build-and-push.yml --repo o/r --ref dependabot/github_actions/x-111" ]
# An ordinary Dependabot PR whose checks are missing is just waiting.
scenario eleven-b
pr 112 dependabot "$H1"; checks 112 none none none none
run_bot
expect 112 status waiting
check "  nothing dispatched for it" no_writes

echo "case 12: what the run cannot do without"
scenario twelve
echo 1 > "$stub/main.exit"
run_bot
check "main unreadable: exit 1" [ "$rc" -eq 1 ]
check "  nothing written" no_writes
scenario twelve-b
pr 121 dependabot "$H1"
echo '{"message":"Bad credentials"}' > "$stub/prs.json"
run_bot
check "PR list not a list: exit 1, never 'no PRs'" [ "$rc" -eq 1 ]
check "  an error annotation" grep -q '^::error::could not read the open pull requests' "$out"
scenario twelve-c
pr 122 dependabot "$H1"
FAKE_GH_FAIL='^workflow run security' run_bot
check "a failed publish dispatch: exit 1" [ "$rc" -eq 1 ]
expect 122 status merged
check "  and says to run it by hand" grep -q 'run it by hand to publish what merged' "$res"

echo "case 13: dry run"
scenario thirteen
pr 131 dependabot "$H1"
pr 132 dependabot "$H2"; checks 132 failure success success success
echo '{"behind_by":1}' > "$stub/compare-132.json"
run_bot DRY_RUN=1
check "exit 0" [ "$rc" -eq 0 ]
check "nothing written" no_writes
check "the merge is printed" grep -q "DRY-RUN would run: gh pr merge 131 --repo o/r --squash --match-head-commit $H1" "$out"
check "the refresh is printed" grep -q 'DRY-RUN would run: gh api -X PUT repos/o/r/pulls/132/update-branch' "$out"
check "the publish is printed" grep -q 'DRY-RUN would run: gh workflow run build-and-push.yml --repo o/r --ref main' "$out"

echo "case 14: a merge GitHub refuses for want of the workflows permission -> skipped, a warning"
scenario fourteen
pr 141 dependabot "$H1"
pr 142 dependabot "$H2"
FAKE_GH_FAIL='^pr merge 141 ' \
FAKE_GH_ERR="GraphQL: refusing to allow a GitHub App to create or update workflow \`.github/workflows/security.yml\` without \`workflows\` permission (mergePullRequest)" run_bot
check "exit 0: a standing limit must not make every run red" [ "$rc" -eq 0 ]
expect 141 status skipped
check "  the note says what to do" bash -c "jq -r 'select(.pr == 141) | .note' '$res' | grep -q 'GITHUB_TOKEN cannot merge workflow-file changes; merge by hand or provide a token with workflows:write'"
check "  a warning annotation, not an error" bash -c "grep -q '^::warning::#141 .*skipped: GITHUB_TOKEN cannot merge' '$out' && ! grep -q '^::error::' '$out'"
expect 142 status merged
# Other wording, same meaning: matched on "workflow" and "permission".
scenario fourteen-b
pr 143 pin-bump "$H1"
FAKE_GH_FAIL='^pr merge 143 ' FAKE_GH_ERR='HTTP 403: Resource not accessible: the Workflows permission is required to change .github/workflows/build-image.yml' run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 143 status skipped
# Any other refusal is still an error (case 8 has the generic one).
scenario fourteen-c
pr 144 dependabot "$H1"
FAKE_GH_FAIL='^pr merge 144 ' FAKE_GH_ERR='GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)' run_bot
check "a different refusal: exit 1" [ "$rc" -eq 1 ]
expect 144 status error

echo "case 15: refreshes are capped at two per PR in all"
scenario fifteen
pr 151 dependabot "$H1"; checks 151 failure success success success
echo '{"behind_by":1}' > "$stub/compare-151.json"
marker 151 "$(sha older-head-1)" "$(sha older-main-1)"
marker 151 "$(sha older-head-2)" "$OLDMAIN"
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 151 status stale
check "  no third refresh, against a main it has never seen" no_writes
check "  a warning annotation" grep -q '^::warning::#151 .*stale: ' "$out"
check "  the note says why, and what supersedes it" bash -c "jq -r 'select(.pr == 151) | .note' '$res' | grep -q 'next version of this update opens a new PR that supersedes this one'"
# Markers by anyone else do not count towards the cap either.
scenario fifteen-b
pr 152 dependabot "$H1"; checks 152 failure success success success
echo '{"behind_by":1}' > "$stub/compare-152.json"
marker 152 "$(sha older-head-1)" "$(sha older-main-1)" someone User
marker 152 "$(sha older-head-2)" "$OLDMAIN" someone User
jq -n --arg s "$MERGE" '{head: {sha: $s}}' > "$stub/head-152.json"
run_bot
expect 152 status refreshed

echo "case 16: no refresh of a branch that does not merge cleanly"
scenario sixteen
pr 161 dependabot "$H1"; checks 161 failure success success success; detail 161 "$H1" 1 false
echo '{"behind_by":4}' > "$stub/compare-161.json"
pr 162 dependabot "$H2"; checks 162 failure success success success; detail 162 "$H2" 1 null
echo '{"behind_by":4}' > "$stub/compare-162.json"
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 161 status waiting
check "  the conflict is named" bash -c "jq -r 'select(.pr == 161) | .action' '$res' | grep -q 'conflicts with main'"
expect 162 status waiting
check "  neither refreshed" no_writes

echo "case 17: hold and the head are read fresh, and again right before writing"
scenario seventeen
# The list (minutes old) says hold, the PR now does not: it merges.
pr 171 dependabot "$H1" hold; detail 171 "$H1" 1 true
# The list does not say hold, the PR now does: held.
pr 172 dependabot "$H2"; detail 172 "$H2" 1 true '[{"name":"hold"}]'
# hold added while it was being checked: the re-check catches it.
pr 173 pin-bump "$H3"; detail 173 "$H3" 1 true '[{"name":"hold"}]' pr-173.2.json
# A push while it was being checked: the re-check catches it.
pr 174 pin-bump "$H1"; detail 174 "$H2" 1 true '[]' pr-174.2.json
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 171 status merged
expect 172 status held
expect 173 status held
expect 174 status waiting
check "  only #171 merged" [ "$(grep '^pr merge' "$log")" = "pr merge 171 --repo o/r --squash --match-head-commit $H1" ]
# The same re-check guards a refresh.
scenario seventeen-b
pr 175 dependabot "$H1"; checks 175 failure success success success
echo '{"behind_by":2}' > "$stub/compare-175.json"
detail 175 "$H1" 1 true '[{"name":"hold"}]' pr-175.2.json
run_bot
expect 175 status held
check "  no marker, no update-branch" no_writes

echo "case 18: CI is never dispatched on a Dependabot branch that changes .github/"
scenario eighteen
# An action bump, red and behind main: not refreshed, not dispatched.
pr 181 dependabot "$H1"; checks 181 failure success success success
echo '{"behind_by":3}' > "$stub/compare-181.json"
files 181 .github/workflows/build-image.yml .github/workflows/security.yml
# A file moved out of .github/ counts too.
pr 182 dependabot "$H2"; checks 182 failure success success success
echo '{"behind_by":3}' > "$stub/compare-182.json"
jq -n '[{filename: "docs/x.yml", previous_filename: ".github/workflows/x.yml", status: "renamed"}]' > "$stub/files-182.json"
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 181 status stale
expect 182 status stale
check "  no marker, no update-branch, no dispatch" no_writes
check "  the note says why" bash -c "jq -r 'select(.pr == 181) | .note' '$res' | grep -q 'touches .github/: not re-run with write tokens; Dependabot rebases it on conflict or supersedes it with its next version'"
check "  a warning annotation" grep -q '^::warning::#181 .*stale: ' "$out"
# The same PR, green: it still merges -- on its own pull_request CI.
scenario eighteen-b
pr 183 dependabot "$H1"; files 183 .github/workflows/build-image.yml
run_bot
expect 183 status merged
# Red and behind, changing only an image directory: refreshed.
scenario eighteen-c
pr 184 dependabot "$H1"; checks 184 failure success success success
echo '{"behind_by":3}' > "$stub/compare-184.json"
files 184 ci-python313/Dockerfile.ci
jq -n --arg s "$MERGE" '{head: {sha: $s}}' > "$stub/head-184.json"
run_bot
expect 184 status refreshed
check "  update-branch and dispatch on the branch" bash -c "grep -q 'update-branch' '$log' && grep -q '^workflow run build-and-push.yml --repo o/r --ref dependabot/github_actions/x-184$' '$log'"
# The file list cannot be read: no refresh on a guess.
scenario eighteen-d
pr 185 dependabot "$H1"; checks 185 failure success success success
echo '{"behind_by":3}' > "$stub/compare-185.json"
echo '{"message":"Server Error"}' > "$stub/files-185.json"; echo 1 > "$stub/files-185.exit"
# Or is shorter than the PR says it is.
pr 186 dependabot "$H2"; checks 186 failure success success success
echo '{"behind_by":3}' > "$stub/compare-186.json"
jq '.changed_files = 2' "$stub/pr-186.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/pr-186.json"
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 185 status unreadable
expect 186 status unreadable
check "  neither refreshed" no_writes
# The heal path obeys the same rule: a refresh merge commit with no checks,
# on a branch that (now) changes .github/, is not dispatched on.
scenario eighteen-e
pr 187 dependabot "$MERGE"
{ dep_commit "$H1"; refresh_commit "$MERGE" "$H1" "$MAIN"; } | jq -s . > "$stub/commits-187.json"
detail 187 "$MERGE" 2 true
marker 187 "$H1" "$MAIN"
checks 187 none success success success
files 187 .github/workflows/security.yml
run_bot
expect 187 status stale
check "  nothing dispatched" no_writes

echo "case 19: lifecycle/* PRs (scripts/image-lifecycle.sh): the same rules as pin-bump/*"
scenario nineteen
pr 191 lifecycle "$H1"                                   # green, the bot's own commit
pr 192 lifecycle "$H2"; checks 192 failure success success success
echo '{"behind_by":3}' > "$stub/compare-192.json"
files 192 ci-python315/Dockerfile.ci
pr 193 lifecycle "$H3"                                   # a maintainer amended it
commit "$H3" "$OLDMAIN" 'github-actions[bot]' "$GHA_EMAIL" maintainer m@example.com false | jq -s . > "$stub/commits-193.json"
pr 194 lifecycle "$H1"                                   # Dependabot's commit shape is not a lifecycle commit
dep_commit "$H1" | jq -s . > "$stub/commits-194.json"
pr 195 lifecycle "$H1" hold
pr 196 lifecycle "$H1"; checks 196 success success in_progress success
# Not candidates: a lifecycle/ branch opened by a person, or from a fork.
jq --arg s "$H2" '. + [{number: 197, user: {login: "someone"}, labels: [], head: {ref: "lifecycle/add-ci-x197", sha: $s, repo: {full_name: "o/r"}}},
                        {number: 198, user: {login: "github-actions[bot]"}, labels: [], head: {ref: "lifecycle/add-ci-x198", sha: $s, repo: {full_name: "fork/r"}}}]' \
  "$stub/prs.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/prs.json"
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 191 status merged
expect 191 kind lifecycle
check "  merged leased to its head" logged "pr merge 191 --repo o/r --squash --match-head-commit $H1"
expect 192 status red
check "  red: rebuilt by its own workflow, never update-branched" bash -c "jq -r 'select(.pr == 192) | .action' '$res' | grep -q 'image-lifecycle.yml rebuilds the branch' && ! grep -q 'update-branch' '$log'"
check "  nor dispatched on" not_logged 'ref lifecycle/'
expect 193 status skipped
check "  a foreign committer is named" bash -c "jq -r 'select(.pr == 193) | .note' '$res' | grep -q 'committer m@example.com'"
expect 194 status skipped
expect 195 status held
expect 196 status waiting
check "a person's lifecycle/ branch, and a fork's, are not candidates" [ "$(jq -s 'map(.pr) | sort | join(",")' "$res")" = '"191,192,193,194,195,196"' ]
check "main published once, for the one merge" [ "$(grep -c '^workflow run .* --ref main$' "$log")" -eq 2 ]
check "only #191 merged" [ "$(grep -c '^pr merge' "$log")" -eq 1 ]
# A conflict on a lifecycle branch: waiting, and the note names who rebuilds it.
scenario nineteen-b
pr 199 lifecycle "$H1"; detail 199 "$H1" 1 false
run_bot
expect 199 status waiting
check "  the conflict note names image-lifecycle.yml" bash -c "jq -r 'select(.pr == 199) | .note' '$res' | grep -q 'image-lifecycle.yml'"

echo "case 20: mergeability GitHub has not computed yet (null) is read again, a bounded number of times"
scenario twenty
# What a run that just merged something sees for every later PR: null at
# first (main moved), then the answer.
pr 201 pin-bump "$H1"; detail 201 "$H1" 1 null; detail 201 "$H1" 1 true '[]' pr-201.2.json
# Null on every read: waiting. A true on a sixth read is never reached, so
# the reads are bounded at 1 + 4 retries.
pr 202 pin-bump "$H1"; detail 202 "$H1" 1 null
detail 202 "$H1" 1 true '[]' pr-202.6.json
# Null, then a conflict: waiting, with the conflict note.
pr 203 lifecycle "$H1"; detail 203 "$H1" 1 null; detail 203 "$H1" 1 false '[]' pr-203.2.json
# Null, then the head moved: the checks were read on the old head.
pr 204 dependabot "$H1"; detail 204 "$H1" 1 null; detail 204 "$H2" 1 true '[]' pr-204.2.json
# Null, then true, but labelled hold by the time of the merge: the re-check
# right before the merge still stops it.
pr 205 pin-bump "$H1"; detail 205 "$H1" 1 null; detail 205 "$H1" 1 true '[]' pr-205.2.json
detail 205 "$H1" 1 true '[{"name":"hold"}]' pr-205.3.json
run_bot
check "exit 0" [ "$rc" -eq 0 ]
expect 201 status merged
check "  null then true: merged, leased to the head" logged "pr merge 201 --repo o/r --squash --match-head-commit $H1"
expect 202 status waiting
check "  null throughout: waiting, and the note says how many reads" bash -c "jq -r 'select(.pr == 202) | .note' '$res' | grep -q 'still null after 5 read(s)'"
check "  never merged" not_logged '^pr merge 202 '
expect 203 status waiting
check "  null then false: waiting on the conflict" bash -c "jq -r 'select(.pr == 203) | .action' '$res' | grep -q 'conflicts with main'"
expect 204 status waiting
check "  null then a new head: not merged" bash -c "jq -r 'select(.pr == 204) | .action' '$res' | grep -q 'new commits' && ! grep -q '^pr merge 204 ' '$log'"
expect 205 status held
check "  null, then true, then hold: not merged" not_logged '^pr merge 205 '
check "only #201 merged, and main published once" bash -c "[ \"\$(grep -c '^pr merge' '$log')\" -eq 1 ] && [ \"\$(grep -c '^workflow run .* --ref main\$' '$log')\" -eq 2 ]"
# The waits are real waits by default: 2, 4, 8 and 16 seconds.
check "the default backoff is about 30s" grep -qF -- "mergeable_delays=\${MERGE_BOT_MERGEABLE_DELAYS:-2 4 8 16}" "$bot"

echo "case 22: a lifecycle retirement merges only while main's record still makes it due"
# retire_pr N IMAGE BODY-MARKER-EOL ("" for no marker) -- a green lifecycle
# retirement PR, its body carrying the marker image-lifecycle.sh writes.
retire_pr() {
  pr "$1" lifecycle "$H1"
  jq --argjson n "$1" --arg r "lifecycle/retire-$2" 'map(if .number == $n then .head.ref = $r else . end)' "$stub/prs.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/prs.json"
  local body="Retire it."
  [ -z "$3" ] || body="$body
<!-- image-lifecycle: action=retire image=$2 eol=$3 key=$3 -->"
  jq --arg b "$body" '.body = $b' "$stub/pr-$1.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/pr-$1.json"
}
scenario twentytwo
retire_pr 221 ci-node22 2026-11-10            # due: past, and main records it so
retire_pr 222 ci-node20 2026-11-10            # main's record moved the date (eol extended upstream)
retire_pr 223 ci-dotnet9 2026-12-01           # the marker's date has not passed
retire_pr 224 ci-dotnet8 ""                   # no marker at all
retire_pr 225 ci-php82 2026-11-10             # main no longer records it as deprecated
jq -n '[{image: "ci-node22", state: "deprecated", eol: "2026-11-10"}, {image: "ci-node20", state: "deprecated", eol: "2027-05-01"},
        {image: "ci-dotnet9", state: "deprecated", eol: "2026-12-01"}, {image: "ci-dotnet8", state: "deprecated", eol: "2026-11-10"}]' > "$stub/lifecycle-json.json"
run_bot MERGE_BOT_TODAY=2026-11-20
check "exit 0" [ "$rc" -eq 0 ]
expect 221 status merged
expect 222 status waiting
check "  a moved end of support: the note says main records another date" bash -c "jq -r 'select(.pr == 222) | .note' '$res' | grep -q 'does not record ci-node20 as deprecated with end of support 2026-11-10'"
expect 223 status waiting
check "  a date still in the future: not due" bash -c "jq -r 'select(.pr == 223) | .action' '$res' | grep -q 'retirement not due'"
expect 224 status unreadable
check "  no marker: not merged on a guess" bash -c "jq -r 'select(.pr == 224) | .note' '$res' | grep -q 'no readable end-of-support marker'"
expect 225 status waiting
check "only #221 merged" [ "$(grep -c '^pr merge' "$log")" -eq 1 ]
# On the end-of-support date itself it is not past yet.
scenario twentytwo-b
retire_pr 226 ci-node22 2026-11-10
run_bot MERGE_BOT_TODAY=2026-11-10
expect 226 status waiting
scenario twentytwo-c
retire_pr 227 ci-node22 2026-11-10            # main's record cannot be read (no stub answer)
run_bot MERGE_BOT_TODAY=2026-11-20
expect 227 status unreadable
check "  an unreadable record: not merged" no_writes

echo "case 23: a pin bump with no vendor date merges only after its first-seen cooldown"
# Today is 2026-10-17 and the cooldown 7 days, so a version first seen on
# 2026-10-10 may merge today and one first seen on 2026-10-11 may not.
scenario twentythree
pr 231 pin-bump "$H1" needs-review; pin_marker 231 review 2026-10-12
pr 232 pin-bump "$H1" needs-review; pin_marker 232 review 2026-10-10
pr 233 pin-bump "$H1" needs-review; pin_marker 233 review 2026-09-01
pr 234 pin-bump "$H1"; body 234 "a body with no marker at all"
pr 235 pin-bump "$H1" needs-review; pin_marker 235 review 2026-02-30
pr 236 pin-bump "$H1" needs-review; pin_marker 236 review -
pr 237 pin-bump "$H1"; pin_marker 237 review 2026-09-01 tool-999
pr 238 pin-bump "$H1"; pin_marker 238 auto -
pr 239 pin-bump "$H1" needs-review; pin_marker 239 review 2026-10-11
run_bot MERGE_BOT_TODAY=2026-10-17
check "exit 0: waiting is a state, not a failure" [ "$rc" -eq 0 ]
expect 231 status waiting
check "  inside the cooldown (5 days): not merged" not_logged '^pr merge 231 '
check "  the note says when it may merge" bash -c "jq -r 'select(.pr == 231) | .note' '$res' | grep -q 'cooldown ends 2026-10-19'"
expect 239 status waiting
check "  one day short (6 days): not merged" not_logged '^pr merge 239 '
expect 232 status merged
check "  exactly 7 days: merged, with no human step" logged "pr merge 232 --repo o/r --squash --match-head-commit $H1"
expect 233 status merged
expect 234 status unreadable
check "  no marker: not merged on a guess" not_logged '^pr merge 234 '
expect 235 status unreadable
check "  an impossible date: not merged" not_logged '^pr merge 235 '
expect 236 status unreadable
check "  a review marker with no first-seen date: not merged" not_logged '^pr merge 236 '
expect 237 status unreadable
check "  a marker for another unit: not merged" not_logged '^pr merge 237 '
expect 238 status merged
check "  an auto bump needs no first-seen date (its release date was the cooldown)" \
  logged "pr merge 238 --repo o/r --squash --match-head-commit $H1"
# A marker planted earlier in the body (vendor text rendered into it) must
# not stand in for the bot's own, which is always the last one.
pr 240 pin-bump "$H1" needs-review
body 240 "| Release | x (released 2026-01-01T00:00:00Z <!-- pin-bump: unit=tool-240 to=1.0.0 class=auto seen=2020-01-01 fp=0000000000000000 -->) |

<!-- pin-bump: unit=tool-240 to=1.0.0 class=review seen=2026-10-15 fp=0123456789abcdef -->"
run_bot MERGE_BOT_TODAY=2026-10-17
expect 240 status waiting
check "  a planted earlier marker is ignored: the last (the bot's) decides" not_logged '^pr merge 240 '
# The same PR a week later: the clock has run, and nothing else changed.
scenario twentythree-b
pr 231 pin-bump "$H1" needs-review; pin_marker 231 review 2026-10-12
run_bot MERGE_BOT_TODAY=2026-10-19
expect 231 status merged
BUMP_COOLDOWN_DAYS=14 run_bot MERGE_BOT_TODAY=2026-10-19
expect 231 status waiting

echo "case 24: green dispatched checks do not override a blocked branch policy"
scenario twentyfour
pr 241 pin-bump "$H1"
jq '.mergeable_state = "blocked"' "$stub/pr-241.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/pr-241.json"
run_bot
check "policy waiting is not a failed bot action" [ "$rc" -eq 0 ]
expect 241 status waiting
expect 241 warn true
check "blocked PR causes no writes, including publish" no_writes
check "diagnostic explains the dispatch/PR check mismatch" grep -q 'workflow_dispatch checks do not satisfy required status checks' "$out"
check "diagnostic asks for maintainer review, not bypass" grep -q 'maintainer must review/approve waiting runs' "$out"
# A policy gate that appears after the check reads still stops the merge.
scenario twentyfour-b
pr 242 pin-bump "$H1"
jq '.mergeable_state = "blocked"' "$stub/pr-242.json" > "$stub/pr-242.2.json"
run_bot
expect 242 status waiting
check "fresh policy result stops the write" no_writes
# Conversely, use the fresh result rather than retaining an obsolete block.
scenario twentyfour-c
pr 243 pin-bump "$H1"
jq '.mergeable_state = "clean"' "$stub/pr-243.json" > "$stub/pr-243.2.json"
jq '.mergeable_state = "blocked"' "$stub/pr-243.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/pr-243.json"
run_bot
expect 243 status merged
# The ordinary safety gates are still evaluated, not replaced by policy.
scenario twentyfour-d
pr 244 pin-bump "$H1"
checks 244 failure success success success
jq '.mergeable_state = "blocked"' "$stub/pr-244.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/pr-244.json"
pr 245 pin-bump "$H2"; pin_marker 245 review 2026-10-28
jq '.mergeable_state = "blocked"' "$stub/pr-245.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/pr-245.json"
run_bot MERGE_BOT_TODAY=2026-10-29
expect 244 status red
expect 245 action "not merged: first-seen cooldown"
check "red checks and cooldown still cause no writes" no_writes
# A blocked policy must not disable the existing safe red-branch refresh.
scenario twentyfour-refresh
pr 248 dependabot "$H1"; checks 248 failure success success success
jq '.mergeable_state = "blocked"' "$stub/pr-248.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/pr-248.json"
echo '{"behind_by":1}' > "$stub/compare-248.json"
jq -n --arg s "$MERGE" '{head: {sha: $s}}' > "$stub/head-248.json"
run_bot
expect 248 status refreshed
check "blocked Dependabot branch can still be refreshed" logged "api -X PUT repos/o/r/pulls/248/update-branch -f expected_head_sha=$H1"
# GitHub can refuse policy between the read and merge: leave it waiting.
for refusal in 'GraphQL: Repository rule violations found. 4 of 4 required status checks are expected. (mergePullRequest)' \
    'X Pull request o/r#246 is not mergeable: the base branch policy prohibits the merge.'; do
  scenario twentyfour-race
  pr 246 pin-bump "$H1"
  FAKE_GH_FAIL='^pr merge 246 ' FAKE_GH_ERR="$refusal" run_bot
  check "policy race exits zero" [ "$rc" -eq 0 ]
  expect 246 status waiting
  expect 246 warn true
  check "refused merge never dispatches publication" not_logged '^workflow run'
  check "refused merge never retries with auto/admin" not_logged '--(auto|admin)'
done
# Other failures still fail the run, rather than disappearing as waiting.
scenario twentyfour-error
pr 247 pin-bump "$H1"
FAKE_GH_FAIL='^pr merge 247 ' FAKE_GH_ERR='HTTP 502: Bad Gateway' run_bot
check "unexpected merge error remains fatal" [ "$rc" -eq 1 ]
expect 247 status error

echo "case 21: what starts the merge bot (the workflows' request-merge jobs)"
# YAML the scripts do not run, so read structurally: every workflow that
# carries a bot PR's checks, or is a daily backstop, ends by dispatching the
# merge bot; the job comes after every other job, holds only actions: write,
# and fires only where it should. actionlint and zizmor check the rest.
wf="$here/../.github/workflows"
jobs_of() { awk '/^jobs:/ { j = 1; next } j && /^  [A-Za-z0-9_-]+:$/ { sub(/^  /, ""); sub(/:$/, ""); print }' "$1"; }
job_block() { awk -v j="  $2:" '$0 == j { p = 1; print; next } p && /^  [A-Za-z0-9_-]+:$/ { exit } p { print }' "$1"; }
for f in build-and-push security pin-bump image-lifecycle; do
  b=$(job_block "$wf/$f.yml" request-merge)
  check "$f.yml has a request-merge job" [ -n "$b" ]
  needs=$(printf '%s\n' "$b" | sed -n 's/^    needs: \[\(.*\)\]$/\1/p' | tr -d ' ' | tr ',' '\n' | sort)
  others=$(jobs_of "$wf/$f.yml" | grep -vx request-merge | grep -vx preview | sort)
  check "  it needs every other job, so it runs last" [ "$needs" = "$others" ]
  check "  it runs whatever their result" bash -c "printf '%s\n' \"\$1\" | grep -q 'always()'" _ "$b"
  check "  its only permission is actions: write" \
    [ "$(printf '%s\n' "$b" | sed -n '/^    permissions:/,/^    [a-z-]*:/p' | grep -cE '^      [a-z-]+:')" -eq 1 ]
  check "  and it dispatches merge-bot-prs.yml on main" \
    bash -c "printf '%s\n' \"\$1\" | grep -qF 'gh workflow run merge-bot-prs.yml --repo \"\$GITHUB_REPOSITORY\" --ref main'" _ "$b"
done
for f in build-and-push security; do
  b=$(job_block "$wf/$f.yml" request-merge)
  check "$f.yml asks on a dispatch to each bot branch prefix" bash -c "
    for pfx in pin-bump/ lifecycle/ dependabot/; do printf '%s\n' \"\$1\" | grep -qF \"startsWith(github.ref, 'refs/heads/\$pfx')\" || exit 1; done" _ "$b"
done
check "the scheduled rebuild on main asks too (the daily backstop)" \
  bash -c "job_b=\$(awk '\$0 == \"  request-merge:\" { p = 1 } p' '$wf/build-and-push.yml'); printf '%s\n' \"\$job_b\" | grep -qF \"github.event_name == 'schedule' && github.ref == 'refs/heads/main'\""
check "the hourly schedule is kept" grep -qF "cron: '37 * * * *'" "$wf/merge-bot-prs.yml"

echo "case 25: PRs opened by the configured GitHub App (BOT_APP_SLUG) are accepted, and only those"
# pin-bump.yml and image-lifecycle.yml push and open PRs with an App token when
# one is set up: their author is "<slug>[bot]", an account of type Bot. The
# commits on the branch are still github-actions[bot]'s.
# author N LOGIN TYPE -- who GitHub says opened PR N.
author() {
  jq --argjson n "$1" --arg l "$2" --arg t "$3" 'map(if .number == $n then .user = {login: $l, type: $t} else . end)' \
    "$stub/prs.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/prs.json"
}
app_scenario() { # NAME -- an App-authored pin-bump PR (251) and lifecycle PR (252), green, the bot's own commits
  scenario "$1"
  pr 251 pin-bump "$H1"; author 251 'my-app[bot]' Bot
  pr 252 lifecycle "$H2"; author 252 'my-app[bot]' Bot
}
app_scenario twentyfive
run_bot BOT_APP_SLUG=my-app
check "exit 0" [ "$rc" -eq 0 ]
expect 251 status merged
expect 252 status merged
check "  the pin-bump PR merged, leased to its head" logged "pr merge 251 --repo o/r --squash --match-head-commit $H1"
check "  the lifecycle PR merged, leased to its head" logged "pr merge 252 --repo o/r --squash --match-head-commit $H2"
check "  main published once" [ "$(grep -c '^workflow run .* --ref main$' "$log")" -eq 2 ]

app_scenario twentyfive-b
pr 253 pin-bump "$H3"; author 253 'my-app[bot]' User
run_bot BOT_APP_SLUG=my-app
check "the same login with the account type User is rejected: no row, no merge" \
  bash -c "[ \"\$(jq -s 'map(.pr) | sort | join(\",\")' '$res')\" = '\"251,252\"' ]"
check "  nothing merged for it" not_logged '^pr merge 253 '
check "  and it is counted among the PRs left alone" grep -q '2 bot pull request(s) considered; 1 other open pull request(s) left alone' "$out"

app_scenario twentyfive-c
pr 254 pin-bump "$H3"; author 254 'other-app[bot]' Bot
pr 255 lifecycle "$H3"; author 255 'github-actions-evil[bot]' Bot
pr 256 pin-bump "$H3"; author 256 'someone' User
run_bot BOT_APP_SLUG=my-app
check "an unconfigured *[bot] login, a look-alike and a person are rejected" \
  bash -c "[ \"\$(jq -s 'map(.pr) | sort | join(\",\")' '$res')\" = '\"251,252\"' ] && ! grep -qE '^pr merge 25[456] ' '$log'"

app_scenario twentyfive-d
run_bot
check "App not configured (BOT_APP_SLUG unset): its PRs are not candidates" [ ! -s "$res" ]
check "  and nothing is written" no_writes
check "  all are counted as others" grep -q '0 bot pull request(s) considered; 2 other open pull request(s) left alone' "$out"
app_scenario twentyfive-e
run_bot BOT_APP_SLUG=
check "an empty BOT_APP_SLUG is the same as unset" [ ! -s "$res" ]
check "  and nothing is written" no_writes

app_scenario twentyfive-f
run_bot 'BOT_APP_SLUG=my-app[bot]'
check "a slug that already carries [bot] is invalid: ignored, nothing trusted" [ ! -s "$res" ]
check "  and nothing is written" no_writes
check "  a warning says so, without printing the value" bash -c "grep -q 'BOT_APP_SLUG is not a bare GitHub App slug' '$out' && ! grep -q 'my-app' '$out'"
app_scenario twentyfive-g
run_bot 'BOT_APP_SLUG=*'
check "a wildcard is invalid: ignored" [ ! -s "$res" ]
check "  and nothing is written" no_writes
app_scenario twentyfive-h
run_bot 'BOT_APP_SLUG=my-app,other'
check "a list is invalid: ignored" [ ! -s "$res" ]
check "  and nothing is written" no_writes

# github-actions[bot] is accepted whether or not an App is configured; the
# App's login is accepted only on the two branch prefixes the scripts push.
scenario twentyfive-i
pr 257 pin-bump "$H1"; pr 258 lifecycle "$H2"
pr 259 dependabot "$H3"; author 259 'my-app[bot]' Bot
jq --arg s "$H1" '. + [{number: 260, user: {login: "my-app[bot]", type: "Bot"}, labels: [], head: {ref: "feature/x", sha: $s, repo: {full_name: "o/r"}}},
                        {number: 261, user: {login: "my-app[bot]", type: "Bot"}, labels: [], head: {ref: "pin-bump/tool-261", sha: $s, repo: {full_name: "fork/r"}}}]' \
  "$stub/prs.json" > "$stub/p.tmp" && mv "$stub/p.tmp" "$stub/prs.json"
run_bot BOT_APP_SLUG=my-app
check "github-actions[bot] PRs still merge with an App configured" bash -c "[ \"\$(jq -r 'select(.pr == 257 or .pr == 258) | .status' '$res' | sort -u)\" = merged ]"
check "the App's login is not accepted on a dependabot/ branch, a feature branch or a fork's branch" \
  bash -c "[ \"\$(jq -s 'map(.pr) | sort | join(\",\")' '$res')\" = '\"257,258\"' ] && ! grep -qE '^pr merge 2(59|60|61) ' '$log'"
run_bot
check "and without one" bash -c "[ \"\$(jq -r 'select(.pr == 257 or .pr == 258) | .status' '$res' | sort -u)\" = merged ]"

# The commit rules do not move: an App-authored PR whose branch carries a
# maintainer's commit, or a commit authored by the App itself, is left alone.
scenario twentyfive-j
pr 262 pin-bump "$H3"; author 262 'my-app[bot]' Bot
commit "$H3" "$OLDMAIN" 'github-actions[bot]' "$GHA_EMAIL" maintainer m@example.com false | jq -s . > "$stub/commits-262.json"
pr 263 lifecycle "$H1"; author 263 'my-app[bot]' Bot
commit "$H1" "$OLDMAIN" 'my-app[bot]' '123+my-app[bot]@users.noreply.github.com' 'my-app[bot]' '123+my-app[bot]@users.noreply.github.com' false | jq -s . > "$stub/commits-263.json"
run_bot BOT_APP_SLUG=my-app
expect 262 status skipped
expect 263 status skipped
check "  a maintainer's commit, and a commit under the App's own identity, both stop the merge" no_writes
# Hold, red checks and cooldown apply to its PRs as to any bot PR.
scenario twentyfive-k
pr 264 pin-bump "$H1" hold; author 264 'my-app[bot]' Bot
pr 265 lifecycle "$H2"; author 265 'my-app[bot]' Bot; checks 265 failure success success success
pr 266 pin-bump "$H3"; author 266 'my-app[bot]' Bot; pin_marker 266 review 2026-09-30
run_bot BOT_APP_SLUG=my-app MERGE_BOT_TODAY=2026-10-01
expect 264 status held
expect 265 status red
expect 266 status waiting
check "  none merged" not_logged '^pr merge'

echo
echo "$pass passed, $failures failed"
[ "$failures" -eq 0 ]
