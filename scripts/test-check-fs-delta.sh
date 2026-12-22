#!/usr/bin/env bash
# Offline tests for scripts/check-fs-delta.sh, the build's check that nothing it
# adds under /usr/local or /opt is owned by a user other than root, and for the
# wiring that feeds it in build-image.yml. The lists are the output of
# `find ... ! -user 0 -printf '%U:%G %p\n'` written by hand below.
#
#   ./scripts/test-check-fs-delta.sh        # run by scripts/lint.sh, so CI runs it too
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/.." && pwd)
gate="$here/check-fs-delta.sh"
wf="$root/.github/workflows/build-image.yml"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

out="$work/out"
run() { rc=0; "$gate" "$@" > "$out" 2>&1 || rc=$?; }
# list FILE LINE... -- one list file.
list() { local f="$1"; shift; if [ $# -gt 0 ]; then printf '%s\n' "$@" > "$f"; else : > "$f"; fi; }
said() { grep -qF -- "$1" "$out"; }

echo "case 1: nothing non-root in the candidate"
list "$work/c1"
list "$work/b1" "101:101 /opt/service"
run --candidate "$work/c1" --base "$work/b1"
check "exit 0" [ "$rc" -eq 0 ]
run --candidate "$work/c1"
check "no base: exit 0" [ "$rc" -eq 0 ]

echo "case 2: a tool the build added, owned by a release tarball's uid"
list "$work/c2" "1001:1001 /usr/local/bin/syft" "501:20 /usr/local/bin/gitleaks"
list "$work/b2"
run --candidate "$work/c2" --base "$work/b2"
check "exit 3" [ "$rc" -eq 3 ]
check "  names syft" said "1001:1001 /usr/local/bin/syft"
check "  names gitleaks" said "501:20 /usr/local/bin/gitleaks"
check "  counts two" said "2 path(s)"
check "  tells how to fix it" said "--no-same-owner"
run --candidate "$work/c2"
check "with no base list the same two fail: exit 3" [ "$rc" -eq 3 ]

echo "case 3: what the base image already ships is not this build's"
list "$work/b3" "101:101 /usr/local/share/service" "101:101 /usr/local/share/service/data" "1000:1000 /opt/app"
list "$work/c3" "101:101 /usr/local/share/service" "101:101 /usr/local/share/service/data" "1000:1000 /opt/app"
run --candidate "$work/c3" --base "$work/b3"
check "the same lists: exit 0" [ "$rc" -eq 0 ]
check "  says how many are the base's" said "3 non-root path(s) in the candidate, all in the base image too"
list "$work/c3b" "101:101 /usr/local/share/service" "1001:1001 /usr/local/bin/migrate" "1000:1000 /opt/app"
run --candidate "$work/c3b" --base "$work/b3"
check "one new path on top of them: exit 3" [ "$rc" -eq 3 ]
check "  only the new one is named" bash -c "grep -qF '/usr/local/bin/migrate' '$out' && ! grep -qF '/opt/app' '$out'"
list "$work/c3c" "1001:1001 /opt/app"
run --candidate "$work/c3c" --base "$work/b3"
check "a base path with a different owner is new: exit 3" [ "$rc" -eq 3 ]
list "$work/c3d" "101:101 /usr/local/share/service"
run --candidate "$work/c3d" --base "$work/b3"
check "a base path the build removed is not a finding: exit 0" [ "$rc" -eq 0 ]

echo "case 4: with no base list, only where a tool lands"
list "$work/c4" "101:101 /usr/local/share/service" "1000:1000 /etc/x"
run --candidate "$work/c4"
check "a base-style path outside /usr/local/bin and /opt is not judged: exit 0" [ "$rc" -eq 0 ]
for p in /usr/local/bin/trivy /opt/google-cloud-sdk/bin/gcloud /opt; do
  list "$work/c4b" "1001:1001 $p"
  run --candidate "$work/c4b"
  check "$p fails: exit 3" [ "$rc" -eq 3 ]
done
list "$work/c4c" "1001:1001 /opt-not-really/x" "1001:1001 /usr/local/bin-x/y"
run --candidate "$work/c4c"
check "a lookalike prefix is not /opt or /usr/local/bin: exit 0" [ "$rc" -eq 0 ]

echo "case 5: an input that is not a list is never read as clean"
run --candidate "$work/missing"
check "a missing candidate: exit 1" [ "$rc" -eq 1 ]
list "$work/b5" "101:101 /usr/local/x"
run --candidate "$work/c1" --base "$work/missing"
check "a missing base: exit 1" [ "$rc" -eq 1 ]
printf 'docker: Error response from daemon: no such image\n' > "$work/c5"
run --candidate "$work/c5" --base "$work/b5"
check "an error message in the candidate: exit 1" [ "$rc" -eq 1 ]
printf '1001:1001 /usr/local/bin/syft\nfind: permission denied\n' > "$work/c5b"
run --candidate "$work/c5b" --base "$work/b5"
check "one bad line among good ones: exit 1" [ "$rc" -eq 1 ]
printf '1001:1001\n' > "$work/c5c"
run --candidate "$work/c5c"
check "a truncated line: exit 1" [ "$rc" -eq 1 ]

echo "case 6: usage"
run
check "no --candidate: exit 2" [ "$rc" -eq 2 ]
run --candidate
check "--candidate with no file: exit 2" [ "$rc" -eq 2 ]
run --candidate "$work/c1" --nope
check "an unknown argument: exit 2" [ "$rc" -eq 2 ]
run --help
check "--help: exit 0" [ "$rc" -eq 0 ]

echo "case 7: many findings are capped"
for i in $(seq 1 80); do printf '1001:1001 /usr/local/bin/t%s\n' "$i"; done > "$work/c7"
run --candidate "$work/c7"
check "exit 3" [ "$rc" -eq 3 ]
check "  counts all 80" said "80 path(s)"
check "  lists 50 and says how many more" bash -c "[ \"\$(grep -c '^  1001:1001' '$out')\" -eq 50 ] && grep -qF '... and 30 more' '$out'"

echo "case 8: build-image.yml wiring"
# The step runs as root with no network and without pulling the candidate,
# calls the script with both lists, and sits right after the smoke test, before
# anything is scanned or pushed.
step=$(awk '/^      - name: Check the image for files owned by a non-root user/ { on = 1 }
            on && /^      - name:/ && !/Check the image for files owned/ { exit }
            on { print }' "$wf")
check "the step exists" [ -n "$step" ]
check "  runs the candidate as root, offline, without pulling" \
  bash -c "grep -qF -- '--pull never --network none --user 0:0' <<< \"\$1\"" _ "$step"
check "  lists /usr/local and /opt with numeric owners" \
  bash -c "grep -qF 'for d in /usr/local /opt' <<< \"\$1\" && grep -qF -- '! -user 0 -printf \"%U:%G %p' <<< \"\$1\"" _ "$step"
check "  compares with the base image the build is FROM" \
  bash -c "grep -qF 'BASE: \${{ steps.upstream.outputs.ref }}' <<< \"\$1\" && grep -qF -- '--base' <<< \"\$1\"" _ "$step"
check "  calls scripts/check-fs-delta.sh" bash -c "grep -qF './scripts/check-fs-delta.sh' <<< \"\$1\"" _ "$step"
check "  does not set continue-on-error (it gates)" bash -c "! grep -q 'continue-on-error' <<< \"\$1\"" _ "$step"
smoke=$(grep -n '^      - name: Smoke test' "$wf" | head -1 | cut -d: -f1)
this=$(grep -n '^      - name: Check the image for files owned by a non-root user' "$wf" | head -1 | cut -d: -f1)
trivy=$(grep -n '^      - name: Misconfiguration report' "$wf" | head -1 | cut -d: -f1)
push=$(grep -n '^      - name: Push (' "$wf" | head -1 | cut -d: -f1)
check "  sits after the smoke test and before the first Trivy step" \
  [ -n "$smoke" ] && [ -n "$this" ] && [ -n "$trivy" ] && [ "$smoke" -lt "$this" ] && [ "$this" -lt "$trivy" ] && [ "$trivy" -lt "$push" ]

echo
echo "$pass passed, $failures failed"
[ "$failures" -eq 0 ]
