#!/usr/bin/env bash
# Compare the rules GitHub applies to main with the ones this repository
# expects, and print each difference. REPORT ONLY: it cannot fail a build,
# because the ruleset is a repository setting that no pull request changes
# (docs/security.md, "Required checks"); security.yml's scorecard-upload job
# turns each line into a ::warning:: on main.
#
#   gh api repos/<owner>/<repo>/rules/branches/main > rules.json
#   ./scripts/check-ruleset.sh rules.json .github/ruleset-expected.json
#
# What is compared, from the expected file:
#   rules                    each rule type is applied to main
#   required_status_checks   each required check is there, bound to the given
#                            integration (15368, GitHub Actions) -- a check with
#                            no integration_id is satisfied by a status of that
#                            name from any app or any user with write access --
#                            and no other check is required
#   allowed_merge_methods    exactly this set (squash: the merge bot squashes,
#                            and a merge commit or a rebase would carry a
#                            pull request's intermediate commits into main)
#
# Exit: 0 no difference; 1 at least one (each printed, one per line); 2 usage,
# or either file is not what it should be, so nothing could be compared.
set -euo pipefail

usage() { echo "usage: ${0##*/} <rules.json from /rules/branches/main> <expected.json>" >&2; exit 2; }
case "${1:-}" in -h|--help) usage ;; esac
[ "$#" -eq 2 ] || usage
for f in "$1" "$2"; do [ -r "$f" ] || { echo "error: cannot read $f" >&2; exit 2; }; done

if ! jq -e 'type == "array" and all(.[]; type == "object" and (.type | type) == "string")' "$1" >/dev/null 2>&1; then
  echo "error: $1 is not the list of rules GitHub applies to a branch" >&2; exit 2
fi
if ! jq -e '(.rules | type) == "array" and (.allowed_merge_methods | type) == "array"
            and (.required_status_checks | type) == "array"
            and all(.required_status_checks[]; (.context | type) == "string" and (.integration_id | type) == "number")' "$2" >/dev/null 2>&1; then
  echo "error: $2 is not an expected-ruleset file (rules, allowed_merge_methods, required_status_checks with an integration_id each)" >&2; exit 2
fi

diffs=$(jq -r --slurpfile exp "$2" '
  $exp[0] as $e
  | . as $rules
  | ( [$rules[].type] ) as $types
  | ( [$rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks // [] | .[]] ) as $checks
  | ( [$rules[] | select(.type == "pull_request") | .parameters.allowed_merge_methods // [] | .[]] | unique ) as $methods
  | ( $e.rules[] | select(. as $r | $types | index($r) | not) | "rule \(.) is not applied to main" ),
    ( $e.required_status_checks[] as $x
      | ( [$checks[] | select(.context == $x.context)] ) as $have
      | if ($have | length) == 0 then "required check \"\($x.context)\" is missing"
        elif ($have | any(.integration_id == $x.integration_id)) then empty
        else "required check \"\($x.context)\" is not bound to integration \($x.integration_id) (GitHub Actions); any app or user with write access can report a status of that name" end ),
    ( $checks[] | select(.context as $c | $e.required_status_checks | any(.context == $c) | not)
      | "required check \"\(.context)\" is not in the expected list" ),
    ( if ($types | index("pull_request")) == null then empty
      elif $methods == ($e.allowed_merge_methods | unique) then empty
      else "allowed merge methods are [\($methods | join(", "))], expected [\($e.allowed_merge_methods | unique | join(", "))]" end )
' "$1")

if [ -n "$diffs" ]; then
  echo "$diffs"
  exit 1
fi
echo "the ruleset on main matches $2"
