#!/usr/bin/env bash
# Static checks over Dockerfile text that hadolint has no rule for. Gating, in
# the lint job (scripts/lint.sh section 21), so a violation is a red lint on the
# pull request that adds it.
#
#   ./scripts/check-dockerfiles.sh [Dockerfile...]     # default: ci-*/Dockerfile.ci
#
# Two checks, both over whole instructions (a `\` continuation is joined, and
# comment lines are ignored), so a flag on the line after the command is seen:
#
# 1. Archive ownership and modes. Every `tar` extraction must pass both
#    --no-same-owner and --no-same-permissions. As root, tar gives each
#    extracted file the uid/gid and the mode recorded in the archive, and
#    release tarballs record whatever the maintainer's build machine had
#    (gitleaks 501:20, syft and golang-migrate 1001:1001). Left alone, a tool
#    that root later runs in the image is owned by an ordinary uid, and a job
#    that runs the image as that uid can overwrite it. --no-same-owner alone
#    makes the file root-owned but keeps a recorded 0777 or setuid mode
#    (reproduced with GNU tar 1.35: 0:0 6777), so a tool anyone can overwrite
#    still passes an owner-only check; --no-same-permissions applies the
#    umask instead (0:0 755).
#
# 2. A denylist of ways to turn TLS verification or package signing off, or to
#    change which CAs are trusted: curl -k/--insecure, wget
#    --no-check-certificate, apt's [trusted=yes] / AllowInsecureRepositories /
#    --allow-unauthenticated, pip --trusted-host, GIT_SSL_NO_VERIFY,
#    NODE_TLS_REJECT_UNAUTHORIZED, ... (the list is DENY below). The images are
#    what every consumer's CI runs in, so a weakening here is a weakening of
#    all of them. Every `deb` source line a Dockerfile writes must also be
#    https and carry signed-by=, and so must every deb822 stanza (`Types:` /
#    `URIs:`, the native format on trixie and later) -- https:// and
#    `Signed-By:`. Trusted: yes / [trusted=1] / allow-insecure / allow-weak /
#    AllowUnauthenticated are denied in any spelling. A heredoc body
#    (`COPY <<EOF`, `RUN <<EOF`) counts as part of its instruction.
#
#    A deliberate exception carries `# lint: allow-tls <reason>` on a line of
#    the same instruction or on the comment line just above it, so it is
#    visible in review. The reason is required. There is no such escape for
#    the tar check: a tar that must keep the archive's owner or modes has no
#    business in these images.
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
  $'apt trusted (Trusted: yes, [trusted=1])\t(^|[^A-Za-z]|\\\\n)trusted[[:space:]]*[=:][[:space:]]*(yes|true|1|on|with|enable)'
  $'apt allow-insecure / allow-weak\tallow-insecure|allow-weak|allow-downgrade-to-insecure'
  $'apt AllowUnauthenticated\tAllowUnauthenticated'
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
# A segment whose command word is apt-get / apt / dpkg (after RUN, its --mount
# flags, shell keywords, VAR=value words and sudo/env): there `tar` is a package
# name or an argument, not a command. Anywhere else in a segment it is not
# enough -- `tar -xzf "/tmp/t_$(dpkg --print-architecture).tgz"` is an extraction.
PKG_CMD='^[[:space:]]*((RUN|do|then|else|if|!|[({])[[:space:]]+)*(--[^[:space:]]+[[:space:]]+)*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*((sudo|env|command|exec|time)[[:space:]]+)*(/usr/s?bin/)?(apt-get|apt|dpkg)([[:space:]]|$)'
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
# carries `# lint: allow-tls <reason>`. The body of a heredoc (`<<EOF`, `<<-EOF`,
# `<<'EOF'`) up to its terminator belongs to the instruction that opens it; its
# lines are joined with " ; " (a newline separates commands, and a deb822 file
# is then one text), except after a trailing `\`.
instructions() {
  awk '
    BEGIN { above = -1; term = "" }
    function flush() { if (text != "") printf "%d\t%d\t%s\n", start, allow, text; text = ""; allow = 0; cont = 0; term = "" }
    function marker(s) { return s ~ /#[[:space:]]*lint:[[:space:]]*allow-tls[[:space:]]+[^[:space:]]/ }
    function opener(s,   w) {  # heredoc word opened on this line, or ""
      if (!match(s, /<<-?[[:space:]]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/)) return ""
      if (RSTART > 1 && substr(s, RSTART - 1, 1) == "<") return ""   # <<< here-string
      w = substr(s, RSTART, RLENGTH)
      gsub(/^<<-?[[:space:]]*["\047]?|["\047]$/, "", w)
      return w
    }
    {
      line = $0
      if (term != "") {
        t = line; gsub(/^[[:space:]]+|[[:space:]]+$/, "", t)
        if (t == term) { flush(); next }
        if (line ~ /^[[:space:]]*(#|$)/) next
        cont = (line ~ /\\[[:space:]]*$/)
        sub(/\\[[:space:]]*$/, "", line)
        text = text (prevcont ? " " : " ; ") line
        prevcont = cont
        next
      }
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
      if (!cont && (w = opener(line)) != "") { term = w; prevcont = 0; next }
      if (!cont) flush()
    }
    END { flush() }
  ' "$1"
}

check_tar() { # FILE LINE TEXT
  local file="$1" line="$2" text="$3" seg
  # Split on the shell's command separators and look at each command.
  while IFS= read -r seg; do
    [[ "$seg" =~ $PKG_CMD ]] && continue   # `apt-get install tar`: the package name
    printf '%s\n' "$seg" | grep -Eq "$TAR_CMD" || continue
    # An extraction: a -x / --extract / --get option anywhere, or the old
    # style first word (`tar xzf`, `tar -xzf`) made of letters including x.
    if printf '%s\n' "$seg" | grep -Eq "$TAR_EXTRACT"; then
      local short
      short="$(printf '%s' "$seg" | sed -E 's/^[[:space:]]+//' | cut -c1-110)"
      if ! printf '%s\n' "$seg" | grep -Eq '(^|[[:space:]])--no-same-owner([[:space:]]|$)'; then
        violation "$file" "$line" "tar extracts with the archive's uid/gid; add --no-same-owner: $short"
      fi
      if ! printf '%s\n' "$seg" | grep -Eq '(^|[[:space:]])--no-same-permissions([[:space:]]|$)'; then
        violation "$file" "$line" "tar extracts with the archive's mode bits (0777, setuid); add --no-same-permissions: $short"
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

check_deb822() { # FILE LINE TEXT -- a deb822 source (.sources) the instruction writes
  local file="$1" line="$2" text="$3" uri n_uri n_sig
  # A field name follows a line start, a space, a quote or the literal \n of a printf string.
  printf '%s\n' "$text" | grep -Eiq '(^|[^A-Za-z0-9_-]|\\n)(Types|URIs)[[:space:]]*:' || return 0
  # Every URI of every `URIs:` field (space separated), up to the end of the
  # field: a literal \n from printf, a quote, or the " ; " a heredoc is joined with.
  while IFS= read -r uri; do
    case "$uri" in
      https://*) ;;
      *) violation "$file" "$line" "deb822 apt source URI is not https: $uri" ;;
    esac
  done < <(printf '%s\n' "$text" | grep -oiE 'URIs[[:space:]]*:[^\;"'"'"']*' \
             | sed -E 's/^[^:]*:[[:space:]]*//' | tr -s '[:space:]' '\n' | grep . || true)
  n_uri=$(printf '%s\n' "$text" | grep -oiE '(^|[^A-Za-z0-9_-]|\\n)URIs[[:space:]]*:' | grep -c . || true)
  n_sig=$(printf '%s\n' "$text" | grep -oiE '(^|[^A-Za-z0-9_-]|\\n)Signed-By[[:space:]]*:' | grep -c . || true)
  if [ "$n_sig" -lt "$n_uri" ]; then
    violation "$file" "$line" "deb822 apt source has no Signed-By: ($n_uri URIs:, $n_sig Signed-By:)"
  fi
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
    check_deb822 "$f" "$line" "$text"
  done < <(instructions "$f")
done

if [ "$bad" -ne 0 ]; then
  echo "error: Dockerfile check failed (scripts/check-dockerfiles.sh, docs/security.md)" >&2
  exit 1
fi
echo "${#files[@]} Dockerfile(s) checked: tar extractions drop the archive owner and modes; no TLS or signing weakening"
