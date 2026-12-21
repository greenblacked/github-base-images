#!/usr/bin/env bash
# Static checks over Dockerfile text that hadolint has no rule for. Gating, in
# the lint job (scripts/lint.sh section 18), so a violation is a red lint on the
# pull request that adds it.
#
#   ./scripts/check-dockerfiles.sh [Dockerfile...]     # default: ci-*/Dockerfile.ci
#
# Two checks, both over whole instructions (a `\` continuation is joined, and
# comment lines are ignored), so a flag on the line after the command is seen:
#
# 1. Archive ownership. Every `tar` extraction must pass --no-same-owner. As
#    root, tar gives each extracted file the uid/gid recorded in the archive,
#    and release tarballs record whatever the maintainer's build machine had
#    (gitleaks 501:20, syft and golang-migrate 1001:1001). Left alone, a tool
#    that root later runs in the image is owned by an ordinary uid, and a job
#    that runs the image as that uid can overwrite it.
#
# 2. A denylist of ways to turn TLS verification or package signing off, or to
#    change which CAs are trusted: curl -k/--insecure, wget
#    --no-check-certificate, apt's [trusted=yes] / AllowInsecureRepositories /
#    --allow-unauthenticated, pip --trusted-host, GIT_SSL_NO_VERIFY,
#    NODE_TLS_REJECT_UNAUTHORIZED, ... (the list is DENY below). The images are
#    what every consumer's CI runs in, so a weakening here is a weakening of
#    all of them. Every `deb` source line a Dockerfile writes must also be
#    https and carry signed-by=.
#
#    A deliberate exception carries `# lint: allow-tls <reason>` on a line of
#    the same instruction or on the comment line just above it, so it is
#    visible in review. The reason is required. There is no such escape for
#    the tar check: a tar that must keep the archive's owner has no business
#    in these images.
#
# Exit 0 clean, 1 a violation (each printed as FILE:LINE: ...), 2 usage or an
# unreadable file. Needs only bash, awk, grep and sed (GNU or BSD).
set -euo pipefail

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# label<TAB>extended regex. All matched case-insensitively except the curl one.
DENY=(
  $'wget --no-check-certificate\t--no-check-certificate'
  $'apt [trusted=yes]\ttrusted=yes'
  $'apt AllowInsecureRepositories\tAllowInsecureRepositories|AllowDowngradeToInsecureRepositories'
  $'apt --allow-unauthenticated\t--allow-unauthenticated|--allow-insecure-repositories'
  $'apt Verify-Peer/Verify-Host off\tVerify-(Peer|Host)'
  $'apt-key add\tapt-key[[:space:]]+add'
  $'GIT_SSL_NO_VERIFY\tGIT_SSL_NO_VERIFY'
  $'git/curl sslVerify\tsslVerify'
  $'NODE_TLS_REJECT_UNAUTHORIZED\tNODE_TLS_REJECT_UNAUTHORIZED'
  $'npm strict-ssl\tstrict-ssl'
  $'PYTHONHTTPSVERIFY\tPYTHONHTTPSVERIFY'
  $'pip --trusted-host\t--trusted-host'
  $'custom CA bundle (NODE_EXTRA_CA_CERTS)\tNODE_EXTRA_CA_CERTS'
  $'custom CA bundle (SSL_CERT_FILE)\tSSL_CERT_FILE'
  $'changes the trusted CAs (update-ca-certificates)\tupdate-ca-certificates'
)
# `tar` as a command word (not part of another word), and what makes it an extraction.
TAR_CMD='(^|[[:space:](])(/[A-Za-z0-9/]*/)?tar[[:space:]]'
TAR_EXTRACT='[[:space:]](-[A-Za-z]*x[A-Za-z]*|--extract|--get)([[:space:]]|=|$)|(^|[[:space:](])(/[A-Za-z0-9/]*/)?tar[[:space:]]+[A-Za-z]*x[A-Za-z]*([[:space:]]|$)'
CURL_INSECURE='curl[^|;&]*[[:space:]](-[A-Za-z]*k[A-Za-z]*|--insecure)([[:space:]]|$)'

files=("$@")
if [ "${#files[@]}" -eq 0 ]; then
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  cd "$root"
  shopt -s nullglob
  files=(ci-*/Dockerfile.ci)
  shopt -u nullglob
  [ "${#files[@]}" -gt 0 ] || { echo "error: no ci-*/Dockerfile.ci under $root" >&2; exit 2; }
fi

bad=0
violation() { # FILE LINE MESSAGE
  printf '%s:%s: %s\n' "$1" "$2" "$3"
  bad=1
}

# instructions FILE -- one record per Dockerfile instruction, TAB separated:
#   <first line number> <allowed 0|1> <the instruction on one line>
# Comment lines are dropped (they may sit inside a continued instruction);
# `allowed` is 1 when the instruction, or the comment line just above it,
# carries `# lint: allow-tls <reason>`.
instructions() {
  awk '
    BEGIN { above = -1 }
    function flush() { if (text != "") printf "%d\t%d\t%s\n", start, allow, text; text = ""; allow = 0; cont = 0 }
    function marker(s) { return s ~ /#[[:space:]]*lint:[[:space:]]*allow-tls[[:space:]]+[^[:space:]]/ }
    {
      line = $0
      if (line ~ /^[[:space:]]*#/) {
        if (marker(line)) { if (cont) allow = 1; else above = NR }
        next
      }
      if (line ~ /^[[:space:]]*$/) { if (!cont) flush(); next }
      if (!cont) { start = NR; allow = (above == NR - 1) ? 1 : 0 }
      if (marker(line)) allow = 1
      cont = (line ~ /\\[[:space:]]*$/)
      sub(/\\[[:space:]]*$/, "", line)
      text = text (text == "" ? "" : " ") line
      if (!cont) flush()
    }
    END { flush() }
  ' "$1"
}

check_tar() { # FILE LINE TEXT
  local file="$1" line="$2" text="$3" seg
  # Split on the shell's command separators and look at each command.
  while IFS= read -r seg; do
    case "$seg" in *apt-get*|*apt\ *|*dpkg*) continue ;; esac   # `tar` the package name
    printf '%s\n' "$seg" | grep -Eq "$TAR_CMD" || continue
    # An extraction: a -x / --extract / --get option anywhere, or the old
    # style first word (`tar xzf`, `tar -xzf`) made of letters including x.
    if printf '%s\n' "$seg" | grep -Eq "$TAR_EXTRACT"; then
      if ! printf '%s\n' "$seg" | grep -Eq '(^|[[:space:]])--no-same-owner([[:space:]]|$)'; then
        violation "$file" "$line" "tar extracts with the archive's uid/gid; add --no-same-owner: $(printf '%s' "$seg" | sed -E 's/^[[:space:]]+//' | cut -c1-110)"
      fi
    fi
  done < <(printf '%s\n' "$text" | sed -E 's/&&|\|\||[;|&]/\
/g')
}

check_deb() { # FILE LINE TEXT
  local file="$1" line="$2" text="$3" src
  while IFS= read -r src; do
    [ -n "$src" ] || continue
    src="${src#[\"\' ]}"
    case "$src" in
      *https://*) ;;
      *) violation "$file" "$line" "apt source is not https: $src"; continue ;;
    esac
    case "$src" in
      *signed-by=*) ;;
      *) violation "$file" "$line" "apt source has no signed-by=: $src" ;;
    esac
  done < <(printf '%s\n' "$text" | grep -oE "(^|[\"'[:space:]])deb(-src)?[[:space:]]+(\\[|https?://)[^\"']*" || true)
}

for f in "${files[@]}"; do
  [ -r "$f" ] || { echo "error: cannot read $f" >&2; exit 2; }
  while IFS=$'\t' read -r line allow text; do
    # No exemption for tar: it runs before the `allowed` test.
    check_tar "$f" "$line" "$text"
    [ "$allow" = 1 ] && continue
    if printf '%s\n' "$text" | grep -Eq "$CURL_INSECURE"; then
      violation "$f" "$line" "curl with -k/--insecure turns TLS verification off (exempt with '# lint: allow-tls <reason>')"
    fi
    for entry in "${DENY[@]}"; do
      label="${entry%%$'\t'*}" re="${entry#*$'\t'}"
      if printf '%s\n' "$text" | grep -Eiq -- "$re"; then
        violation "$f" "$line" "$label (exempt with '# lint: allow-tls <reason>')"
      fi
    done
    check_deb "$f" "$line" "$text"
  done < <(instructions "$f")
done

if [ "$bad" -ne 0 ]; then
  echo "error: Dockerfile check failed (scripts/check-dockerfiles.sh, docs/security.md)" >&2
  exit 1
fi
echo "${#files[@]} Dockerfile(s) checked: tar extractions drop the archive owner; no TLS or signing weakening"
