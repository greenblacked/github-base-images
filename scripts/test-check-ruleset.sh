#!/usr/bin/env bash
# Offline tests for scripts/check-ruleset.sh, the report-only comparison of the
# rules GitHub applies to main with .github/ruleset-expected.json. The rule
# lists are written by hand in the shape of `gh api repos/<owner>/<repo>/rules/
# branches/main`; no network, no gh.
#
#   ./scripts/test-check-ruleset.sh     # run by scripts/lint.sh, so CI runs it too
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$here/.." && pwd)
tool="$here/check-ruleset.sh"
expected="$repo/.github/ruleset-expected.json"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

# run RULES EXPECTED -- sets rc and out.
run() { rc=0; out=$("$tool" "$1" "$2" 2>&1) || rc=$?; }
has() { grep -qF -- "$1" <<<"$out"; }
lacks() { ! grep -qF -- "$1" <<<"$out"; }

# rules METHODS CHECKS-JSON -- a rule list as GitHub returns it. CHECKS-JSON is
# the array of {context, integration_id?} the required_status_checks rule holds.
rules() {
  jq -n --argjson methods "$1" --argjson checks "$2" '[
    {type: "deletion", ruleset_id: 1}, {type: "non_fast_forward", ruleset_id: 1},
    {type: "pull_request", parameters: {required_approving_review_count: 0, allowed_merge_methods: $methods}, ruleset_id: 1},
    {type: "required_status_checks", parameters: {strict_required_status_checks_policy: false, required_status_checks: $checks}, ruleset_id: 1}]'
}
ALL=$(jq -c '.required_status_checks' "$expected")

# The expected file itself: the five checks, every one bound to GitHub Actions,
# squash only. A regression in it would be a regression in what is reported.
check "expected: five required checks" [ "$(jq '.required_status_checks | length' "$expected")" -eq 5 ]
check "expected: every check is bound to GitHub Actions (15368)" jq -e 'all(.required_status_checks[]; .integration_id == 15368)' "$expected" >/dev/null
check "expected: squash is the only merge method" jq -e '.allowed_merge_methods == ["squash"]' "$expected" >/dev/null
check "expected: it names the check this repository's merge bot reads" jq -e 'any(.required_status_checks[]; .context == "Workflow security audit")' "$expected" >/dev/null

rules '["squash"]' "$ALL" > "$work/match.json"
run "$work/match.json" "$expected"
check "a ruleset that matches: exit 0" [ "$rc" -eq 0 ]

# What the ruleset was on the day this check was written: two checks with no
# integration, one missing, all three merge methods.
rules '["merge","squash","rebase"]' '[{"context":"CI result"},{"context":"Repository secret scan"},{"context":"CodeQL (workflows)","integration_id":15368},{"context":"Dependency review","integration_id":15368}]' > "$work/today.json"
run "$work/today.json" "$expected"
check "the ruleset as it was: exit 1" [ "$rc" -eq 1 ]
check "  CI result is not bound to Actions" has 'required check "CI result" is not bound to integration 15368'
check "  Repository secret scan is not bound to Actions" has 'required check "Repository secret scan" is not bound to integration 15368'
check "  the audit check is missing" has 'required check "Workflow security audit" is missing'
check "  the merge methods are named" has 'allowed merge methods are [merge, rebase, squash], expected [squash]'
check "  bound checks are not reported" lacks CodeQL
check "  four differences, one per line" [ "$(wc -l <<<"$out" | tr -d ' ')" -eq 4 ]

# A check bound to some other app.
rules '["squash"]' "$(jq -c 'map(if .context == "CI result" then .integration_id = 1234 else . end)' <<<"$ALL")" > "$work/other-app.json"
run "$work/other-app.json" "$expected"
check "a check bound to another app: exit 1" [ "$rc" -eq 1 ]
check "  and named" has 'required check "CI result" is not bound'

# A required check nobody expects.
rules '["squash"]' "$(jq -c '. + [{"context":"Something else","integration_id":15368}]' <<<"$ALL")" > "$work/extra.json"
run "$work/extra.json" "$expected"
check "an unexpected required check: exit 1" [ "$rc" -eq 1 ]
check "  and named" has 'required check "Something else" is not in the expected list'

# Merge commits allowed alongside squash.
rules '["squash","merge"]' "$ALL" > "$work/merge.json"
run "$work/merge.json" "$expected"
check "squash and merge: exit 1" [ "$rc" -eq 1 ]
check "  names both" has 'allowed merge methods are [merge, squash], expected [squash]'

# A rule type that is gone.
jq 'map(select(.type != "non_fast_forward"))' "$work/match.json" > "$work/noff.json"
run "$work/noff.json" "$expected"
check "no force-push protection: exit 1" [ "$rc" -eq 1 ]
check "  named" has 'rule non_fast_forward is not applied to main'
# No required_status_checks rule at all: the rule and every check.
jq 'map(select(.type != "required_status_checks"))' "$work/match.json" > "$work/nochecks.json"
run "$work/nochecks.json" "$expected"
check "no required-checks rule: exit 1" [ "$rc" -eq 1 ]
check "  the rule is named" has 'rule required_status_checks is not applied to main'
check "  and so is each check" [ "$(grep -c 'is missing' <<<"$out")" -eq 5 ]
# No pull_request rule: the merge methods are not read.
jq 'map(select(.type != "pull_request"))' "$work/match.json" > "$work/nopr.json"
run "$work/nopr.json" "$expected"
check "no pull_request rule: that is the one difference" [ "$rc:$(wc -l <<<"$out" | tr -d ' ')" = "1:1" ]
# Rules from several rulesets add up: the merge methods of both pull_request
# rules count, and a check bound in either one is bound.
jq -s '.[0] + [.[1][] | select(.type == "pull_request") | .parameters.allowed_merge_methods = ["rebase"]]' "$work/match.json" "$work/match.json" > "$work/two-prs.json"
run "$work/two-prs.json" "$expected"
check "two pull_request rules: their merge methods are combined" has 'allowed merge methods are [rebase, squash], expected [squash]'

# Nothing could be compared: exit 2, never "no difference".
echo 'not json' > "$work/garbage.json"
run "$work/garbage.json" "$expected"
check "rules that are not JSON: exit 2" [ "$rc" -eq 2 ]
echo '{"message": "Not Found"}' > "$work/notfound.json"
run "$work/notfound.json" "$expected"
check "an API error body: exit 2" [ "$rc" -eq 2 ]
echo '[]' > "$work/empty.json"
run "$work/empty.json" "$expected"
check "an empty rule list is a difference, not an error" [ "$rc" -eq 1 ]
: > "$work/zero.json"
run "$work/zero.json" "$expected"
check "an empty file: exit 2" [ "$rc" -eq 2 ]
run "$work/missing.json" "$expected"
check "a missing file: exit 2" [ "$rc" -eq 2 ]
echo '{"rules": []}' > "$work/badexp.json"
run "$work/match.json" "$work/badexp.json"
check "an expected file with no checks or methods: exit 2" [ "$rc" -eq 2 ]
jq '.required_status_checks[0] |= del(.integration_id)' "$expected" > "$work/noint.json"
run "$work/match.json" "$work/noint.json"
check "an expected check with no integration_id: exit 2" [ "$rc" -eq 2 ]
rc=0; "$tool" "$work/match.json" >/dev/null 2>&1 || rc=$?
check "one argument: exit 2" [ "$rc" -eq 2 ]

printf '\n%d passed, %d failed\n' "$pass" "$failures"
[ "$failures" -eq 0 ]
