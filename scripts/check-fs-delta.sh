#!/usr/bin/env bash
# The image build's ownership gate: does this build ADD a file, under the
# directories it installs tools into, that a user other than root owns?
#
#   ./scripts/check-fs-delta.sh --candidate candidate.txt --base base.txt
#   ./scripts/check-fs-delta.sh --candidate candidate.txt            # no base known
#
# Each input is the output of, run as root inside the image,
#
#   find /usr/local /opt -xdev ! -user 0 -printf '%U:%G %p\n'
#
# one `<uid>:<gid> <path>` line per file or directory not owned by uid 0 (see
# the "Check the image for files owned by a non-root user" step in
# build-image.yml). A line that is in the candidate and not in the base image's
# list is new in this build and fails it. A line both have is the base image's
# own (an official image that ships a directory for its service user, say) and
# is ignored: this repository cannot fix what a base ships, the same split the
# vulnerability gate makes (docs/adr/0008).
#
# Why it matters: a release tarball extracted as root keeps the owner recorded
# in the archive (gitleaks 501:20, syft 1001:1001), so /usr/local/bin/syft ends
# up owned by an ordinary uid, and a job that runs the image as that uid can
# overwrite a tool root runs later. The Dockerfiles pass --no-same-owner
# and --no-same-permissions (scripts/check-dockerfiles.sh keeps them doing so;
# the second keeps a recorded 0777 or setuid mode off a root-owned file, which
# this check does not judge); this is the check on the built image, which also catches an owner that arrives some other way (a COPY
# --from, a package's post-install script, an installer run as another user).
#
# With no base list (the base image could not be resolved or pulled) there is
# nothing to subtract, so the check narrows to where no base image has a
# reason to keep a user's file: anything under /usr/local/bin or /opt fails.
#
# Exit 0 nothing new, 3 something new, 1 an input is missing or is not in the
# format above (never read as "nothing"), 2 usage.
set -Eeuo pipefail

usage() { sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { printf 'error: %s\n' "$*" >&2; exit 2; }

candidate="" base=""
while [ $# -gt 0 ]; do
  case "$1" in
    --candidate) [ $# -ge 2 ] || die "--candidate needs a file"; candidate="$2"; shift 2 ;;
    --base)      [ $# -ge 2 ] || die "--base needs a file"; base="$2"; shift 2 ;;
    -h|--help)   usage; exit 0 ;;
    *)           die "unknown argument: $1 (see --help)" ;;
  esac
done
[ -n "$candidate" ] || die "--candidate is required (see --help)"

# A list is valid when every line is `<uid>:<gid> /<path>`. An error message
# that got into the file, or a truncated line, must not read as "no findings".
read_list() { # FILE -> sorted, unique lines on stdout
  local f="$1"
  [ -r "$f" ] || { echo "error: cannot read $f" >&2; exit 1; }
  if grep -vqE '^[0-9]+:[0-9]+ /.+$' "$f"; then
    echo "error: $f has a line that is not '<uid>:<gid> /<path>':" >&2
    grep -vE '^[0-9]+:[0-9]+ /.+$' "$f" | head -n 3 >&2
    exit 1
  fi
  LC_ALL=C sort -u "$f"
}

cand_list=$(read_list "$candidate")
if [ -n "$base" ]; then
  base_list=$(read_list "$base")
  new=$(LC_ALL=C comm -23 <(printf '%s\n' "$cand_list" | grep . || true) \
                          <(printf '%s\n' "$base_list" | grep . || true))
  scope="not owned by root in the candidate and not in the base image"
else
  new=$(printf '%s\n' "$cand_list" | grep -E '^[0-9]+:[0-9]+ (/usr/local/bin/|/opt/|/opt$|/usr/local/bin$)' || true)
  scope="not owned by root under /usr/local/bin or /opt (no base image list to compare with)"
fi

if [ -n "$new" ]; then
  count=$(printf '%s\n' "$new" | grep -c .)
  echo "error: $count path(s) $scope:"
  printf '%s\n' "$new" | head -n 50 | sed 's/^/  /'
  [ "$count" -le 50 ] || echo "  ... and $((count - 50)) more"
  echo "A release archive extracted as root keeps its recorded owner: extract with --no-same-owner."
  exit 3
fi
total=$(printf '%s\n' "$cand_list" | grep -c . || true)
if [ -n "$base" ]; then
  echo "nothing new is owned by a user other than root under /usr/local or /opt ($total non-root path(s) in the candidate, all in the base image too)"
else
  echo "nothing under /usr/local/bin or /opt is owned by a user other than root (no base image list; $total non-root path(s) elsewhere under /usr/local or /opt not judged)"
fi
