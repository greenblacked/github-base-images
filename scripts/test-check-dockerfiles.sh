#!/usr/bin/env bash
# Offline tests for scripts/check-dockerfiles.sh: the tar-ownership check and
# the TLS / package-signing denylist over Dockerfile text. Every case writes a
# small Dockerfile below and says whether the check must pass or fail on it;
# the last cases run it over this repository's real Dockerfiles, and over a
# copy with the fix removed, so the check cannot rot into one that always
# passes.
#
#   ./scripts/test-check-dockerfiles.sh        # run by scripts/lint.sh, so CI runs it too
# The fixtures are Dockerfile text, and `$f`, `$(...)` in them must stay literal.
# shellcheck disable=SC2016
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/.." && pwd)
chk="$here/check-dockerfiles.sh"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

pass=0; failures=0
ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$*"; }
bad()  { failures=$((failures + 1)); printf '  FAIL %s\n' "$*"; }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

out="$work/out"
# run FILE -> sets rc, captures output.
run() { rc=0; "$chk" "$@" > "$out" 2>&1 || rc=$?; }
# dockerfile TEXT -> writes $work/Dockerfile and runs the check on it.
dockerfile() { printf '%s\n' "$1" > "$work/Dockerfile"; run "$work/Dockerfile"; }
passes() { dockerfile "$2"; check "passes: $1" [ "$rc" -eq 0 ]; }
fails()  { dockerfile "$2"; check "fails:  $1" [ "$rc" -eq 1 ]; }
says()   { check "  reports: $1" grep -qF -- "$1" "$out"; }

echo "case 1: tar extraction must drop the archive's owner and modes"
passes "tar -xzf with --no-same-owner" \
  'RUN curl -fsSL -o /tmp/a.tgz https://example.com/a.tgz && tar -xzf /tmp/a.tgz -C /usr/local/bin a --no-same-owner --no-same-permissions'
fails "plain tar -xzf" \
  'RUN curl -fsSL -o /tmp/a.tgz https://example.com/a.tgz && tar -xzf /tmp/a.tgz -C /usr/local/bin a'
says "--no-same-owner"
says "--no-same-permissions"
fails "--no-same-owner alone (a recorded 0777 / setuid mode would be kept)" \
  'RUN tar -xzf /tmp/a.tgz -C /usr/local/bin a --no-same-owner'
says "--no-same-permissions"
fails "--no-same-permissions alone (the recorded uid/gid would be kept)" \
  'RUN tar -xzf /tmp/a.tgz -C /usr/local/bin a --no-same-permissions'
says "--no-same-owner"
says "Dockerfile:1:"
fails "tar xzf (old style)" 'RUN tar xzf /tmp/a.tgz -C /opt'
fails "tar --extract" 'RUN tar --extract --file /tmp/a.tar -C /opt'
fails "tar -x -f split flags" 'RUN tar -x -f /tmp/a.tar -C /opt'
fails "tar piped from curl" 'RUN curl -fsSL https://example.com/a.tgz | tar -xz -C /opt'
fails "tar after a semicolon" 'RUN cd /opt; tar -xf /tmp/a.tar'
fails "tar inside a shell loop (do tar ...)" \
  'RUN for f in /tmp/*.tgz; do tar -xzf "$f" -C /opt; done'
passes "the same loop with the flag" \
  'RUN for f in /tmp/*.tgz; do tar -xzf "$f" -C /opt --no-same-owner --no-same-permissions; done'
fails "the flag on a continuation line is seen, a missing one is not hidden by it" \
  'RUN tar -xzf /tmp/a.tgz -C /opt \
    && tar -xzf /tmp/b.tgz -C /opt --no-same-owner --no-same-permissions'
says "Dockerfile:1:"
passes "the flag on the continuation line" \
  'RUN tar -xzf /tmp/a.tgz \
        -C /opt \
        --no-same-owner --no-same-permissions'
passes "tar creating an archive" 'RUN tar -czf /tmp/a.tgz /opt'
passes "tar listing an archive" 'RUN tar -tzf /tmp/a.tgz'
passes "tar the package, in an apt-get install list" \
  'RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        tar \
        texinfo \
    && rm -rf /var/lib/apt/lists/*'
passes "tar in a comment" '# tar -xzf /tmp/a.tgz is what this used to do
RUN true'
# `tar` the command is judged by its command word: a dpkg / apt-get / apt
# anywhere else in the segment buys no exemption.
fails 'tar -xzf with $(dpkg --print-architecture) in the archive name' \
  'RUN tar -xzf "/tmp/tool_$(dpkg --print-architecture).tar.gz" -C /usr/local/bin tool'
says "--no-same-owner"
fails 'tar -xzf with $(dpkg ...) in the target directory' \
  'RUN tar -xzf /tmp/t.tgz -C /usr/lib/tool-$(dpkg --print-architecture)'
fails "tar -xzf into /etc/apt" 'RUN tar -xzf /tmp/keys.tgz -C /etc/apt keyrings'
fails "tar after apt-get update && ..." \
  'RUN apt-get update && tar -xzf /tmp/a.tgz -C /opt'
passes "dpkg -i on its own, then a safe tar" \
  'RUN dpkg -i /tmp/x.deb && tar -xzf /tmp/a.tgz -C /opt --no-same-owner --no-same-permissions'
passes "tar the package, after env words and a --mount flag" \
  'RUN --mount=type=cache,target=/var/cache/apt DEBIAN_FRONTEND=noninteractive apt-get install -y tar texinfo'
passes "tar the package, with apt" 'RUN apt install -y tar texinfo'
passes "tar the package, after a shell keyword" \
  'RUN for p in a b; do apt-get install -y tar texinfo; done'
fails "the allow-tls marker does not excuse a tar" \
  '# lint: allow-tls because
RUN tar -xzf /tmp/a.tgz -C /opt'

echo "case 2: the denylist"
# Each line must fail on its own.
denied=(
  'curl -k https://example.com'
  'curl -fsSLk https://example.com'
  'curl -fsSL --insecure https://example.com'
  'wget --no-check-certificate https://example.com'
  'echo "deb [trusted=yes] https://example.com/ stable main" > /etc/apt/sources.list.d/x.list'
  'apt-get -o Acquire::AllowInsecureRepositories=true update'
  'apt-get install --allow-unauthenticated -y foo'
  'apt-get update --allow-insecure-repositories'
  'echo "Acquire::https::Verify-Peer false;" > /etc/apt/apt.conf.d/99x'
  'curl -fsSL https://example.com/key | apt-key add -'
  'git config --global http.sslVerify false'
  'pip install --trusted-host pypi.org foo'
  'npm config set strict-ssl false'
  'update-ca-certificates'
  'echo "deb [trusted=1 signed-by=/k] https://example.com/ stable main" > /etc/apt/sources.list.d/x.list'
  'echo "deb [trusted=true signed-by=/k] https://example.com/ stable main" > /etc/apt/sources.list.d/x.list'
  'echo "deb [trusted = yes signed-by=/k] https://example.com/ stable main" > /etc/apt/sources.list.d/x.list'
  'echo "deb [allow-insecure=yes signed-by=/k] https://example.com/ stable main" > /etc/apt/sources.list.d/x.list'
  'echo "deb [allow-weak=yes signed-by=/k] https://example.com/ stable main" > /etc/apt/sources.list.d/x.list'
  'apt-get -o APT::Get::AllowUnauthenticated=true install -y foo'
  'apt-get -o Acquire::AllowDowngradeToInsecureRepositories=true update'
  'printf "Types: deb\nURIs: https://x/\nSuites: s\nComponents: main\nSigned-By: /k\nTrusted: yes\n" > /etc/apt/sources.list.d/x.sources'
  'printf "Types: deb\nURIs: https://x/\nSuites: s\nSigned-By: /k\nAllow-Insecure: yes\n" > /etc/apt/sources.list.d/x.sources'
)
for line in "${denied[@]}"; do
  fails "RUN $line" "RUN $line"
done
for var in GIT_SSL_NO_VERIFY=1 NODE_TLS_REJECT_UNAUTHORIZED=0 PYTHONHTTPSVERIFY=0 \
           NODE_EXTRA_CA_CERTS=/x.pem SSL_CERT_FILE=/x.pem; do
  fails "ENV $var" "ENV $var"
done
fails "denied text on a continuation line" \
  'RUN apt-get update \
    && curl -fsSL \
        -k \
        https://example.com -o /tmp/x'
says "Dockerfile:1:"

echo "case 3: what must not trip the denylist"
passes "curl -fsSL with a retry, timeout and output flags" \
  'RUN curl -fsSL --retry 3 --retry-all-errors --max-time 180 -o /tmp/x https://example.com/x'
passes "curl -K (a config file) is not -k" 'RUN curl -K /tmp/curlrc https://example.com'
passes "curl -H with a key-like header" 'RUN curl -fsSL -H "X-Api-Key: $KEY" https://example.com'
passes "-k on a command that is not curl" 'RUN ln -sfk /a /b'
passes "a denied word in a full-line comment" '# never use curl -k or trusted=yes here
RUN true'
passes "a trusted source with https and signed-by" \
  'RUN echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/x.gpg] https://example.com/apt stable main" \
        > /etc/apt/sources.list.d/x.list'
passes "a .deb file installed with dpkg" 'RUN dpkg -i /tmp/foo.deb'

echo "case 4: apt sources must be https and signed"
fails "an http source" \
  'RUN echo "deb [signed-by=/usr/share/keyrings/x.gpg] http://example.com/apt stable main" > /etc/apt/sources.list.d/x.list'
says "not https"
fails "an unsigned https source" \
  'RUN echo "deb https://example.com/apt stable main" > /etc/apt/sources.list.d/x.list'
says "no signed-by="
fails "an unsigned source with options" \
  'RUN echo "deb [arch=amd64] https://example.com/apt stable main" > /etc/apt/sources.list.d/x.list'
fails "a deb-src line" \
  'RUN echo "deb-src https://example.com/apt stable main" >> /etc/apt/sources.list.d/x.list'

echo "case 4b: deb822 (.sources) apt sources"
fails "a deb822 source with no https, no Signed-By and Trusted: yes (printf)" \
  'RUN printf "Types: deb\nURIs: http://x/\nSuites: s\nComponents: main\nTrusted: yes\n" > /etc/apt/sources.list.d/x.sources'
says "not https"
says "no Signed-By:"
fails "the same as a COPY heredoc" \
  'COPY <<EOF /etc/apt/sources.list.d/x.sources
Types: deb
URIs: http://x/
Suites: s
Components: main
Trusted: yes
EOF'
says "Dockerfile:1:"
fails "a heredoc source over http, signed" \
  'COPY <<EOF /etc/apt/sources.list.d/x.sources
Types: deb
URIs: http://x/
Suites: s
Signed-By: /k
EOF'
says "not https"
fails "a heredoc source over https with no Signed-By" \
  'COPY <<EOF /etc/apt/sources.list.d/x.sources
Types: deb
URIs: https://x/
Suites: s
EOF'
says "no Signed-By:"
fails "Trusted: yes in an indented heredoc with a quoted terminator" \
  'COPY <<-"EOF" /etc/apt/sources.list.d/x.sources
	Types: deb
	URIs: https://x/
	Suites: s
	Signed-By: /k
	Trusted: yes
	EOF'
fails "a second URI that is http" \
  'RUN printf "Types: deb\nURIs: https://x/ http://y/\nSuites: s\nSigned-By: /k\n" > /etc/apt/sources.list.d/x.sources'
fails "two stanzas, one unsigned" \
  'RUN printf "Types: deb\nURIs: https://x/\nSuites: s\nSigned-By: /k\n\nTypes: deb\nURIs: https://y/\nSuites: s\n" > /etc/apt/sources.list.d/x.sources'
passes "a deb822 source over https with Signed-By (printf)" \
  'RUN printf "Types: deb\nURIs: https://x/\nSuites: s\nComponents: main\nSigned-By: /usr/share/keyrings/x.gpg\n" > /etc/apt/sources.list.d/x.sources'
passes "a deb822 source over https with Signed-By (heredoc)" \
  'COPY <<EOF /etc/apt/sources.list.d/x.sources
Types: deb
URIs: https://x/
Suites: s
Components: main
Signed-By: /usr/share/keyrings/x.gpg
EOF
RUN true'
passes "Trusted: no" \
  'RUN printf "Types: deb\nURIs: https://x/\nSuites: s\nSigned-By: /k\nTrusted: no\n" > /etc/apt/sources.list.d/x.sources'
passes "a heredoc RUN script is split into commands, a flagged tar in it passes" \
  'RUN <<EOF
set -e
tar -xzf /tmp/a.tgz -C /opt \
  --no-same-owner --no-same-permissions
EOF'
fails "a heredoc RUN script with a bare tar" \
  'RUN <<EOF
set -e
tar -xzf /tmp/a.tgz -C /opt
EOF'
passes "a here-string is not a heredoc" \
  'RUN tar -tzf - <<< "x"
RUN true'

echo "case 5: an exception is explicit and needs a reason"
passes "the marker on the same instruction" \
  'RUN curl -k https://internal.example/x # lint: allow-tls internal test CA'
passes "the marker on the comment line just above" \
  '# lint: allow-tls the vendor serves a self-signed certificate
RUN curl -k https://internal.example/x'
passes "the marker on a comment line inside a continued instruction" \
  'RUN true \
    # lint: allow-tls the vendor serves a self-signed certificate
    && curl -k https://internal.example/x'
fails "the marker with no reason" \
  'RUN curl -k https://internal.example/x # lint: allow-tls'
fails "the marker two lines above is too far" \
  '# lint: allow-tls the vendor serves a self-signed certificate

RUN curl -k https://internal.example/x'
fails "the marker excuses its own instruction only" \
  '# lint: allow-tls the vendor serves a self-signed certificate
RUN curl -k https://internal.example/x
RUN curl -k https://internal.example/y'
says "Dockerfile:3:"

echo "case 6: usage and unreadable input"
run "$work/does-not-exist"
check "a missing file: exit 2" [ "$rc" -eq 2 ]
run --help
check "--help: exit 0" [ "$rc" -eq 0 ]
: > "$work/empty"
run "$work/empty"
check "an empty Dockerfile passes" [ "$rc" -eq 0 ]

echo "case 7: this repository's Dockerfiles"
run
check "the real ci-*/Dockerfile.ci pass" [ "$rc" -eq 0 ]
# The same files with every --no-same-owner (then every --no-same-permissions)
# taken out must fail, and on exactly the extractions that carry it today (the
# Node images' npm step plus the six release tarballs).
mkdir "$work/mut" "$work/mutp"
for f in "$root"/ci-*/Dockerfile.ci; do
  d="$work/mut/$(basename "$(dirname "$f")")"; mkdir "$d"
  sed 's/ --no-same-owner//g; s/--no-same-owner //g' "$f" > "$d/Dockerfile.ci"
  d="$work/mutp/$(basename "$(dirname "$f")")"; mkdir "$d"
  sed 's/ --no-same-permissions//g; s/--no-same-permissions //g' "$f" > "$d/Dockerfile.ci"
done
run "$work"/mut/*/Dockerfile.ci
check "with --no-same-owner removed everywhere: exit 1" [ "$rc" -eq 1 ]
check "  nine extractions are reported (6 release tarballs, 3 npm steps)" \
  [ "$(grep -c "uid/gid" "$out")" -eq 9 ]
run "$work"/mutp/*/Dockerfile.ci
check "with --no-same-permissions removed everywhere: exit 1" [ "$rc" -eq 1 ]
check "  nine extractions are reported (6 release tarballs, 3 npm steps)" \
  [ "$(grep -c "mode bits" "$out")" -eq 9 ]

echo
echo "$pass passed, $failures failed"
[ "$failures" -eq 0 ]
