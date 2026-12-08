#!/usr/bin/env bash
# Smoke tests for the ci-tools image. Run against a built image before it is pushed.
#   ./ci-tools/test.sh ci-tools:test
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

# Every tool the image promises to ship. Each infra tool must not just exist
# but actually execute -- a wrong-arch binary passes `test -x` and fails here.
check "terraform is present"       'terraform version'
check "kubectl is present"         'kubectl version --client'
check "aws cli is present"         'aws --version'
check "docker cli is present"      'docker --version'
check "bash is present"            'bash --version'
check "git is present"             'git --version'
check "curl is present"            'curl --version'
check "jq is present"              'jq --version'
check "gpg is present"             'gpg --version'
check "ssh client is present"      'ssh -V'
check "tar is present"             'tar --version'
check "gzip is present"            'gzip --version'
check "unzip is present"           'unzip -v'
check "xz is present"              'xz --version'
check "zstd is present"            'zstd --version'

# ca-certificates is only meaningfully installed if TLS actually verifies;
# every one of these tools talks to an HTTPS API.
check "CA bundle exists"           'test -s /etc/ssl/certs/ca-certificates.crt'
# Any HTTP status passes (no curl -f): only a TLS or transport failure fails.
check "TLS verification works"     'curl -sS --retry 2 --retry-delay 5 --retry-connrefused --max-time 15 https://releases.hashicorp.com/ -o /dev/null'

check "workdir is /workspace"      '[ "$PWD" = /workspace ]'

# The Docker CLI comes from Docker's signed apt repository. The package puts
# it in /usr/bin; /usr/local/bin/docker, where the static binary used to be,
# must still resolve to it, and be what PATH finds first.
check "docker cli is the apt package's" 'dpkg-query -W -f="\${Status}" docker-ce-cli | grep -qx "install ok installed" && [ "$(readlink -f /usr/local/bin/docker)" = /usr/bin/docker ] && [ "$(command -v docker)" = /usr/local/bin/docker ]'
# The Docker keyring must survive into the final image, and hold exactly
# Docker's release key, the primary fingerprint the Dockerfile pins: a second
# key beside it would let apt accept packages from this repository signed by
# that key. The build refuses such a key; this checks what actually shipped.
check "docker keyring present"     'test -s /usr/share/keyrings/docker.gpg && grep -q "signed-by=/usr/share/keyrings/docker.gpg] https://download.docker.com/linux/debian trixie stable" /etc/apt/sources.list.d/docker.list'
check "docker keyring is exactly the pinned key" \
  'GNUPGHOME="$(mktemp -d)" gpg --batch --show-keys --with-colons /usr/share/keyrings/docker.gpg 2>/dev/null | awk -F: '"'"'$1 == "pub" { p = 1; next } p && $1 == "fpr" { print $10; p = 0 }'"'"' | { read -r a && [ "$a" = 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 ] && ! read -r _; }'

# The image is shared across projects and public: credentials, cluster access,
# and state must never be baked in.
check "no aws credentials"         '! test -e /root/.aws'
check "no kubeconfig"              '! test -e /root/.kube'
check "no docker config/creds"     '! test -e /root/.docker/config.json'
check "no terraform state/cache"   '! test -e /workspace/.terraform && ! compgen -G "/workspace/*.tfstate*"'
check "no docker daemon"           '! command -v dockerd'

if [ "$failed" -ne 0 ]; then
  echo "FAIL: one or more checks failed for $IMAGE" >&2
  exit 1
fi
echo "PASS: $IMAGE"
