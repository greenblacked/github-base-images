#!/usr/bin/env bash
# `docker buildx imagetools create`, with a bounded retry. Run by
# build-and-push.yml's mirror job (the copy of each upstream base) and by
# build-image.yml's merge job (the multi-arch manifest list).
#
#   ./scripts/imagetools-create.sh --tag REPO:TAG [--tag ...] SOURCE@sha256:DIGEST...
#
# The arguments go to `imagetools create` unchanged.
#
# Why retry: GHCR can accept the blobs and then refuse the manifest that names
# them (`400 Bad Request`, `unknown: blob unknown to registry`), and a second
# try succeeds. Three attempts in all, waiting 10s and then 30s. Any failure is
# retried: a permanent one costs the 40s and then fails as before.
#
# Safe to repeat only because every SOURCE is a digest: each attempt writes the
# same bytes under the same tags. Callers must not pass a floating tag.
#
# It verifies nothing: the callers check what the tags resolve to afterwards.
#
# docker's own output is passed through on every attempt, and each failed one is
# a warning naming the command. stdin is /dev/null, so a call inside a
# `while read` loop cannot consume the loop's input.
#
# Exit: 0 created; otherwise the last attempt's docker exit code; 2 usage.
set -euo pipefail

if [ $# -eq 0 ]; then
  echo "usage: imagetools-create.sh --tag REPO:TAG [--tag ...] SOURCE@sha256:DIGEST..." >&2
  exit 2
fi

delays=(10 30)
attempts=$(( ${#delays[@]} + 1 ))
what="docker buildx imagetools create $*"

for (( attempt = 1; ; attempt++ )); do
  rc=0
  docker buildx imagetools create "$@" </dev/null || rc=$?
  if [ "$rc" -eq 0 ]; then
    exit 0
  fi
  if [ "$attempt" -ge "$attempts" ]; then
    break
  fi
  wait_s="${delays[$((attempt - 1))]}"
  echo "::warning::attempt $attempt of $attempts failed (exit $rc): $what; retrying in ${wait_s}s"
  sleep "$wait_s"
done

echo "::error::all $attempts attempts failed (exit $rc): $what. docker's errors are above."
exit "$rc"
