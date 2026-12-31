#!/usr/bin/env bash
# Offline tests for scripts/imagetools-create.sh, the bounded retry around
# `docker buildx imagetools create`, and for the two workflow steps that call
# it. Both run only on main, so no pull request executes them: their run:
# blocks are taken out of the workflows and run here, under the shell GitHub
# gives each. No registry: docker is a fake on PATH, and sleep is a fake that
# only records how long it was asked to wait. jq is real.
#
#   ./scripts/test-imagetools-create.sh   # run by scripts/lint.sh, so CI runs it too
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$here/.." && pwd)
script="$here/imagetools-create.sh"
bp="$repo/.github/workflows/build-and-push.yml"
bi="$repo/.github/workflows/build-image.yml"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

mkdir -p "$work/bin"
# The fake docker. Every call is logged, one per line, to $FAKE_DIR/calls.
#   imagetools create   reads all of its stdin (so a caller that leaves it
#                       open loses its input), then fails while $FAKE_DIR/fails
#                       holds a number above 0, decrementing it. A success
#                       records each --tag with the first source's digest.
#   imagetools inspect  prints the digest recorded for a tag, or, for an
#                       upstream ref, one made from the ref. FAKE_MIRROR_WRONG:
#                       a recorded tag resolves to another digest.
cat > "$work/bin/docker" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/calls"
key() { printf '%s' "$1" | tr '/:' '__'; }
case "$1 $2 $3" in
  "buildx imagetools create")
    cat > /dev/null
    n=$(cat "$FAKE_DIR/fails" 2>/dev/null || echo 0)
    if [ "$n" -gt 0 ]; then
      echo $((n - 1)) > "$FAKE_DIR/fails"
      echo "ERROR: unexpected status from PUT request: 400 Bad Request" >&2
      echo "unknown: blob unknown to registry" >&2
      exit 1
    fi
    shift 3
    tags=() digest=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --tag) tags+=("$2"); shift 2 ;;
        *) [ -n "$digest" ] || digest="${1##*@}"; shift ;;
      esac
    done
    for t in "${tags[@]}"; do echo "$digest" > "$FAKE_DIR/tag-$(key "$t")"; done ;;
  "buildx imagetools inspect")
    f="$FAKE_DIR/tag-$(key "$4")"
    if [ ! -f "$f" ]; then
      echo "Digest: sha256:$(printf '%s' "$4" | sha256sum | cut -d' ' -f1)"
    elif [ -n "${FAKE_MIRROR_WRONG:-}" ]; then
      echo "Digest: sha256:$(printf '0%.0s' $(seq 64))"
    else
      echo "Digest: $(cat "$f")"
    fi ;;
  *) echo "fake docker: unexpected call: $*" >&2; exit 99 ;;
esac
FAKE
cat > "$work/bin/sleep" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/sleeps"
FAKE
chmod +x "$work/bin/docker" "$work/bin/sleep"

# Every run below closes stdin: the fake's create reads it, so a regression
# that left it open would otherwise wait on the terminal instead of failing.
# fresh [N] -- a new fixture directory in which the next N creates fail.
fresh() {
  fx=$(mktemp -d "$work/fx.XXXX")
  : > "$fx/calls"; : > "$fx/sleeps"
  echo "${1:-0}" > "$fx/fails"
  out="$fx/out"
}
has()     { grep -qF -- "$1" "$out"; }
hasnt()   { ! grep -qF -- "$1" "$out"; }
creates() { grep -c '^buildx imagetools create ' "$fx/calls" || true; }
slept()   { paste -sd, "$fx/sleeps"; }

D1="sha256:$(printf '1%.0s' $(seq 64))"
args=(--tag ghcr.io/o/r:v1 --tag ghcr.io/o/r:latest "ghcr.io/o/r@$D1")
run() {
  rc=0
  PATH="$work/bin:$PATH" FAKE_DIR="$fx" "$script" "$@" < /dev/null > "$out" 2>&1 || rc=$?
}

echo "case 1: works at once -> one create, no wait, no annotation"
fresh; run "${args[@]}"
check "exit 0" [ "$rc" -eq 0 ]
check "one create, no wait" [ "$(creates):$(slept)" = "1:" ]
check "the arguments unchanged" grep -qxF "buildx imagetools create ${args[*]}" "$fx/calls"
check "no annotation" hasnt "::"

echo "case 2: refused once, then works -> 0 after 10s"
fresh 1; run "${args[@]}"
check "exit 0" [ "$rc" -eq 0 ]
check "two creates, one 10s wait" [ "$(creates):$(slept)" = "2:10" ]
check "docker's error is shown" has "unknown: blob unknown to registry"
check "a warning naming the command" has "::warning::attempt 1 of 3 failed (exit 1): docker buildx imagetools create ${args[*]}; retrying in 10s"
check "no error" hasnt "::error::"
check "both attempts identical" [ "$(sort -u "$fx/calls" | wc -l | tr -d ' ')" = 1 ]

echo "case 3: refused twice, then works -> 0 after 10s and 30s"
fresh 2; run "${args[@]}"
check "exit 0" [ "$rc" -eq 0 ]
check "three creates, increasing waits" [ "$(creates):$(slept)" = "3:10,30" ]

echo "case 4: never works -> fails, after three attempts"
fresh 99; run "${args[@]}"
check "docker's exit code" [ "$rc" -eq 1 ]
check "three creates, no wait after the last" [ "$(creates):$(slept)" = "3:10,30" ]
check "the error names the command" has "::error::all 3 attempts failed (exit 1): docker buildx imagetools create ${args[*]}"
check "docker's error is still there, per attempt" [ "$(grep -c 'blob unknown to registry' "$out")" -eq 3 ]

echo "case 5: no arguments -> 2, no docker call"
fresh; run
check "exit 2, no call" [ "$rc:$(creates)" = "2:0" ]

# --- the workflow steps ------------------------------------------------------------
# run_block FILE NAME -- the script of that step's `run: |`, unindented.
run_block() {
  awk -v n="      - name: $2" '
    $0 == n { step = 1; next }
    step && /^      - / { exit }
    step && /^        run: \|$/ { on = 1; next }
    on && NF && !/^          / { exit }
    on { print substr($0, 11) }' "$1"
}

# The mirror step: several bases, one shared by two images, read from a pipe.
images='[{"image":"ci-a","upstream":"a:1","mirror":"mirror-a:1"},
         {"image":"ci-b","upstream":"b:1","mirror":"mirror-b:1"},
         {"image":"ci-b2","upstream":"b:1","mirror":"mirror-b:1"},
         {"image":"ci-c","upstream":"c:1","mirror":"mirror-c:1"}]'
run_block "$bp" "Mirror upstream bases" > "$work/mirror.sh"
check "the mirror step's script was found" grep -q 'imagetools-create.sh' "$work/mirror.sh"
# mirror [VAR=value...] -- runs it as `shell: bash` does, in the fixture
# directory, its one /tmp file moved there too.
mirror() {
  sed "s|/tmp/bases.jsonl|$fx/bases.jsonl|g" "$work/mirror.sh" > "$fx/step.sh"
  ln -s "$here" "$fx/scripts"
  : > "$fx/output"; : > "$fx/summary"
  rc=0
  (cd "$fx" && env "$@" PATH="$work/bin:$PATH" FAKE_DIR="$fx" IMAGES_JSON="$images" OWNER=o \
    GITHUB_OUTPUT="$fx/output" GITHUB_STEP_SUMMARY="$fx/summary" \
    bash --noprofile --norc -eo pipefail step.sh) < /dev/null > "$out" 2>&1 || rc=$?
}
verified() { grep -c '^verified ghcr.io/o/mirror-' "$out" || true; }

echo "case 6: mirror step, three bases, nothing fails"
fresh; mirror
check "exit 0" [ "$rc" -eq 0 ]
check "every distinct base copied and verified" [ "$(creates):$(verified)" = "3:3" ]
check "three refs for the builds" [ "$(sed -n 's/^refs=//p' "$fx/output" | jq 'length')" = 3 ]

echo "case 7: mirror step, the first copy is refused once -> every base still done"
fresh 1; mirror
check "exit 0" [ "$rc" -eq 0 ]
check "four creates for three bases, all verified" [ "$(creates):$(verified)" = "4:3" ]
check "one warning" [ "$(grep -c '^::warning::' "$out")" -eq 1 ]
check "three refs for the builds" [ "$(sed -n 's/^refs=//p' "$fx/output" | jq 'length')" = 3 ]

echo "case 8: mirror step, the copy never works -> the step fails at that base"
fresh 99; mirror
check "exit non-zero" [ "$rc" -ne 0 ]
check "three attempts at the first base, none at the others" [ "$(creates):$(verified)" = "3:0" ]
check "docker's error is visible" has "unknown: blob unknown to registry"
check "no refs for the builds" [ ! -s "$fx/output" ]

echo "case 9: mirror step, the mirror resolves to another digest -> fails, not retried"
fresh; mirror FAKE_MIRROR_WRONG=1
check "exit non-zero" [ "$rc" -ne 0 ]
check "one create, no wait" [ "$(creates):$(slept)" = "1:" ]
check "says it is unverified" has "refusing to build on an unverified mirror"
check "no refs for the builds" [ ! -s "$fx/output" ]

# The merge job's step, under the default `bash -e`, from the digest directory.
run_block "$bi" "Create manifest list" > "$work/merge.sh"
check "the manifest list step's script was found" grep -q 'imagetools-create.sh' "$work/merge.sh"
merge() {
  mkdir "$fx/digests"
  : > "$fx/digests/$(printf '1%.0s' $(seq 64))"; : > "$fx/digests/$(printf '2%.0s' $(seq 64))"
  rc=0
  (cd "$fx/digests" && PATH="$work/bin:$PATH" FAKE_DIR="$fx" GITHUB_WORKSPACE="$repo" \
    REPO=ghcr.io/o/ci-test VERSION=v1 SHA_TAG=abc \
    bash -e "$work/merge.sh") < /dev/null > "$out" 2>&1 || rc=$?
}

echo "case 10: manifest list step, refused once, then works"
fresh 1; merge
check "exit 0" [ "$rc" -eq 0 ]
check "two identical creates with all three tags and both digests" \
  [ "$(creates):$(sort -u "$fx/calls" | grep -c -- '--tag ghcr.io/o/ci-test:v1 --tag ghcr.io/o/ci-test:latest --tag ghcr.io/o/ci-test:abc ghcr.io/o/ci-test@sha256:1.* ghcr.io/o/ci-test@sha256:2')" = "2:1" ]

echo "case 11: manifest list step, never works -> the step fails"
fresh 99; merge
check "exit non-zero" [ "$rc" -ne 0 ]
check "three attempts" [ "$(creates):$(slept)" = "3:10,30" ]
check "docker's error is visible" has "unknown: blob unknown to registry"

echo "the workflow wiring"
# shellcheck disable=SC2016 # the $1 belongs to the inner bash -c
check "no workflow calls imagetools create without the retry" \
  bash -c '! grep -hv "^ *#" "$1"/.github/workflows/*.yml | grep -q "imagetools create"' _ "$repo"
check "a change to the script runs the workflow on push" grep -qxF "      - 'scripts/imagetools-create.sh'" "$bp"
check "  and rebuilds every image" grep -qE "grep -qE .*scripts/\([a-z|-]*\|imagetools-create[|)]" "$bp"

echo
echo "$pass passed, $failures failed"
[ "$failures" -eq 0 ]
