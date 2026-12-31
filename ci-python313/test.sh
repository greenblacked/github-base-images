#!/usr/bin/env bash
# Smoke tests for the ci-python313 image. Run against a built image before it is pushed.
#   ./ci-python313/test.sh ci-python313:test
#
# Exit codes: 0 all checks passed, 1 one or more checks failed, 2 bad usage.
# SC2016: check strings are deliberately single-quoted so they expand inside
# the container (docker run bash -c), not on the host.
# shellcheck disable=SC2016
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: test.sh <image-ref>" >&2
  exit 2
fi
IMAGE="$1"
failed=0

# On failure, print what the container actually said. Discarding it means an
# arm64 machine is needed to reproduce what the log could have shown: a
# wrong-arch binary says "exec format error", a missing library names the .so,
# a TLS failure names the certificate problem.
check() {
  local name="$1" script="$2" out
  if out=$(docker run --rm "$IMAGE" bash -c "$script" 2>&1); then
    echo "ok       $name"
  else
    echo "FAILED   $name"
    if [ -n "$out" ]; then
      printf '%s\n' "$out" | sed 's/^/         | /' >&2
    fi
    failed=1
  fi
}

echo "Testing $IMAGE"

# Every tool the image promises to ship. --no-install-recommends is exactly how
# one of these silently goes missing, so assert each one individually.
check "python is present"          'python --version'
check "python is 3.13"             '[ "$(python -c "import sys; print(\"%d.%d\" % sys.version_info[:2])")" = 3.13 ]'
check "pip is present"             'pip --version'
# The base image's pip vendors a vulnerable msgpack until it ships pip 26.3
# (see the Dockerfile).
check "pip vendors msgpack 1.2.3+" 'python -c "from pip._vendor import msgpack; raise SystemExit(msgpack.version < (1, 2, 3))"'
check "bash is present"            'bash --version'
check "git is present"             'git --version'
check "curl is present"            'curl --version'
check "jq is present"              'jq --version'
check "ssh client is present"      'ssh -V'
check "tar is present"             'tar --version'
check "gzip is present"            'gzip --version'
check "unzip is present"           'unzip -v'
check "xz is present"              'xz --version'
check "zstd is present"            'zstd --version'

# ca-certificates is only meaningfully installed if TLS actually verifies;
# pip install depends on this working.
check "CA bundle exists"           'test -s /etc/ssl/certs/ca-certificates.crt'
# Any HTTP status passes (no curl -f): only a TLS or transport failure fails.
check "TLS verification works"     'curl -sS --retry 2 --retry-delay 5 --retry-connrefused --max-time 15 https://pypi.org/ >/dev/null'

check "workdir is /workspace"      '[ "$PWD" = /workspace ]'

# The image is shared across projects: project dependencies belong in each
# repo's lockfile, not baked in here. Only pip's own machinery may live in
# site-packages.
check "no project deps baked in"   '[ -z "$(pip list --format freeze --exclude pip --exclude setuptools --exclude wheel)" ]'
check "no virtualenv baked in"     '! test -e /workspace/.venv'
check "no compiler baked in"       '! command -v gcc && ! command -v cc'

if [ "$failed" -ne 0 ]; then
  echo "FAIL: one or more checks failed for $IMAGE" >&2
  exit 1
fi
echo "PASS: $IMAGE"
