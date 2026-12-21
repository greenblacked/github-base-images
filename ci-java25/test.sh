#!/usr/bin/env bash
# Smoke tests for the ci-java25 image. Run against a built image before it is pushed.
#   ./ci-java25/test.sh ci-java25:test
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
check "java is present"            'java --version'
check "java is 25"                 'java --version | head -1 | grep -qE " 25[. ]"'
check "javac is present"           'javac --version'
check "jar is present"             'jar --version'
check "javac compiles a program"   'cd "$(mktemp -d)" && printf "public class S{public static void main(String[] a){}}\n" > S.java && javac S.java && test -f S.class'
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
# Removed in the Dockerfile: a Go service manager the base ships, with HIGH Go advisories, that CI never runs.
check "pebble service manager is removed" '! test -e /usr/bin/pebble'

# ca-certificates is only meaningfully installed if TLS actually verifies;
# resolving dependencies from Maven Central depends on this working.
check "CA bundle exists"           'test -s /etc/ssl/certs/ca-certificates.crt'
# Any HTTP status passes (no curl -f): only a TLS or transport failure fails.
check "TLS verification works"     'curl -sS --retry 2 --retry-delay 5 --retry-connrefused --max-time 15 https://repo1.maven.org/maven2/ >/dev/null'

check "workdir is /workspace"      '[ "$PWD" = /workspace ]'

# The image is shared across projects: dependencies belong in each repo's build
# file, not baked in here. Maven and Gradle are deliberately absent -- projects
# bring their own via mvnw/gradlew.
check "no maven baked in"          '! command -v mvn'
check "no gradle baked in"         '! command -v gradle'
check "no project baked in"        '! test -e /workspace/pom.xml && ! test -e /workspace/build.gradle'
check "no maven cache baked in"    '[ -z "$(ls -A "${HOME:-/root}/.m2" 2>/dev/null)" ]'
check "no gradle cache baked in"   '[ -z "$(ls -A "${HOME:-/root}/.gradle" 2>/dev/null)" ]'

if [ "$failed" -ne 0 ]; then
  echo "FAIL: one or more checks failed for $IMAGE" >&2
  exit 1
fi
echo "PASS: $IMAGE"
