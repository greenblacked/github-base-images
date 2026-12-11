#!/usr/bin/env bash
# Turn a check-pins.sh drift report into one pull request per unit -- the
# script behind .github/workflows/pin-bump.yml (docs/adr/0007-automatic-updates.md,
# docs/adr/0008-self-updating.md).
#
# For every unit that is behind (a tool, or a pin kept in several places):
#   1. branch `pin-bump/<unit>`, rebuilt from the base branch every time;
#   2. scripts/bump-pins.sh rewrites the version and its vendor checksums there;
#   3. one commit by github-actions[bot], pushed, and one PR opened or updated;
#   4. CI started on the branch. With a GitHub App token (GH_TOKEN_IS_APP=1,
#      below) the push and the PR start the pull_request workflows by
#      themselves, like anyone's, and nothing is ever dispatched. With the workflow
#      token (the fallback, when no App is configured) pushes trigger no
#      workflow, but a workflow_dispatch does, so CI is dispatched, and its
#      check runs land on the branch head, which is what the required checks
#      look at;
#   5. a `review` bump (no vendor checksum, no vendor release date, or a
#      major version) gets the `needs-review` label, as information.
# And one more, `signing-keys`, when a vendor has renewed or added to one of
# the GPG keys in scripts/keys (bump-pins.sh --refresh-keys): the same
# branch, commit, PR and CI steps, titled "Refresh vendor signing keys", so
# the committed keys stay current even when no bump is due. Its identity is
# a digest of the refreshed keys instead of a version. A vendor's copy that is
# not the pinned key, or that revokes it, is an error row, never a PR.
#
# Merging is not done here. .github/workflows/merge-bot-prs.yml merges every
# bump PR, `auto` and `review` alike, once its required checks are green on
# its head commit -- a `review` one only once its first-seen cooldown is over
# (below); this script only makes sure those checks run.
#
# The first-seen clock. An `auto` bump is at least BUMP_COOLDOWN_DAYS (7) old
# by its vendor's release date before bump-pins.sh moves it at all. A
# `review` bump has no such date to trust -- the AWS CLI, the Docker CLI's
# apt repository and gcloud publish none, and a vendor date is the vendor's to
# set anyway --
# so its PR carries its own: the marker at the end of the body records
# `seen=YYYY-MM-DD`, the day this workflow first proposed that exact version,
# and `fp=`, a digest of every value the bump wrote (versions and sums).
# merge-bot-prs.sh will not merge a `review` PR before seen + the cooldown. An
# attacker who controls the vendor's channel can set a release date, but not
# the day this repository first saw the release. The date is kept for as long
# as the PR targets that version and its values are the same, across every
# daily rebuild of the branch; a new version, or a sum that changed under the
# same version (an artifact replaced upstream), starts it again. And while a
# `review` PR is inside its cooldown it keeps its version even when the
# vendor ships a newer one -- the AWS CLI releases almost daily, and chasing
# each would restart the clock forever -- unless the newer one is lower (the
# version was withdrawn) or the base already has it. Once it merges, the next
# run proposes the newest version, with a fresh clock. No step needs a human.
#
# Idempotent. A branch carrying a commit this workflow did not make -- by
# author or by committer -- is never touched: a human is working on it. An
# open PR already targeting the same version is not rebuilt, but it is healed.
# Without the App, CI is dispatched again if its required checks never reported
# on the branch head (nothing was pushed in this run, so a missing check means
# a dispatch that failed). With the App nothing is dispatched, because a
# dispatched run does not satisfy the branch ruleset's required checks
# (docs/security.md): a head that has no pull_request run of each required
# workflow that is neither cancelled nor waiting for approval -- one pushed
# with the workflow token before the App existed, or one whose run was
# cancelled or never started -- is rebuilt and pushed with the App token
# instead, which starts them. The first-seen date carries over. So is a branch that fell behind the base and merges cleanly, but only
# when the bump, run again on the base as it is now, gives exactly the tree
# that merge gives: a new head commit would void the maintainer's approval of
# the bot's workflow runs, but a clean textual merge is not enough -- a shared
# pin (npm, Playwright, Composer) bumped before the lifecycle added an image
# merges cleanly and leaves the new image's copy behind. One targeting an
# older version gets its branch rebuilt and
# force-pushed (the branch belongs to this workflow) and its title and body
# rewritten. A PR a maintainer closed unmerged is not reopened for the same
# version.
#
# Units are processed one per child process, so a failure in one -- even one
# that trips errexit -- is recorded and the rest still run. The exit status is
# 1 if any unit errored, but only after all of them were processed.
#
# Environment:
#   DRIFT_FILE        check-pins.sh --format json report (required)
#   GITHUB_REPOSITORY owner/repo (required)
#   GH_TOKEN          for gh, and for git push/fetch via a credential helper
#                     that reads it from the environment at call time, so the
#                     token is never written to .git/config or the command line.
#                     The workflow's own GITHUB_TOKEN, or a GitHub App
#                     installation token (contents and pull requests write)
#   GH_TOKEN_IS_APP=1 (only exactly "1") GH_TOKEN is an App installation token: what it pushes and
#                     opens starts workflows by itself, so CI is never
#                     dispatched; a head with no usable pull_request run is
#                     re-pushed instead. Empty (the fallback): GH_TOKEN is the
#                     workflow token, pushes start nothing, and CI is
#                     dispatched after every push and by the heal
#   GH_WORKFLOW_TOKEN the workflow's own GITHUB_TOKEN, for the calls an App
#                     token is not given the permission for: `gh workflow run`
#                     (actions: write), and the check-run and workflow-run
#                     reads (checks: read, actions: read). Default: GH_TOKEN
#   BASE_BRANCH       default main
#   RUN_URL           linked from each PR body
#   DRY_RUN=1         run the local steps (worktree, bump, commit) and print --
#                     instead of running -- every command that would push,
#                     write to GitHub, or dispatch a workflow
#   PIN_BUMP_GH_STUB  directory of canned answers for the read-only gh queries
#                     (pr-<unit>.json, checks-<unit>.json, runs-<unit>.json,
#                     labels.json), for
#                     dry runs and the offline tests; <name>.exit, if present,
#                     is the query's exit status
#   PIN_BUMP_RESULTS  also write the per-unit results, one JSON object per
#                     line, to this file (the offline tests read it)
#   PIN_BUMP_TODAY    YYYY-MM-DD, default today (UTC): the first-seen date a
#                     new PR records, and what "inside the cooldown" is
#                     measured against
#   BUMP_COOLDOWN_DAYS  default 7; the same knob bump-pins.sh and
#                     merge-bot-prs.sh read
set -euo pipefail

readonly BOT_NAME='github-actions[bot]'
readonly BOT_EMAIL='41898282+github-actions[bot]@users.noreply.github.com'
readonly LABEL=needs-review
# The pseudo-unit for the signing keys' own refresh (bump-pins.sh
# --refresh-keys): branch pin-bump/signing-keys, title "Refresh vendor
# signing keys", `auto`, so it merges once green like any verified bump.
readonly KEYS_UNIT=signing-keys
# The four required checks (docs/security.md, "Required checks") -- the ones
# merge-bot-prs.sh merges on -- and which workflow reports each, for
# re-dispatching the one whose checks never ran.
readonly CHECK_WORKFLOWS=("CI result|build-and-push.yml" "Repository secret scan|security.yml"
  "CodeQL (workflows)|security.yml" "Dependency review|security.yml")

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
base=${BASE_BRANCH:-main}
dry=${DRY_RUN:-}
app=
[ "${GH_TOKEN_IS_APP:-}" != 1 ] || app=1  # App mode only for exactly "1"
stub=${PIN_BUMP_GH_STUB:-}
repo=${GITHUB_REPOSITORY:-}
today=${PIN_BUMP_TODAY:-$(date -u +%Y-%m-%d)}
cooldown_days=${BUMP_COOLDOWN_DAYS:-7}

log() { printf '%s\n' "$*" >&2; }
die() { log "error: $*"; exit 2; }

# A real calendar date in YYYY-MM-DD, not just the shape of one.
valid_date() {
  printf '%s' "$1" | grep -qxE '[0-9]{4}-[0-9]{2}-[0-9]{2}' \
    && [ "$(jq -rn --arg d "$1" 'try ($d + "T00:00:00Z" | fromdateiso8601 | strftime("%Y-%m-%d")) catch ""')" = "$1" ]
}
# The first day a version first seen on DATE may merge: DATE + the cooldown.
eligible_from() {
  jq -rn --arg d "$1" --argjson n "$cooldown_days" '($d + "T00:00:00Z" | fromdateiso8601) + $n * 86400 | strftime("%Y-%m-%d")'
}
# 0 when $1 sorts strictly after $2, as bump-pins.sh compares versions.
ver_gt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }
sha256_text() {
  if command -v sha256sum >/dev/null; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}
# One `key=value` field of a pin-bump marker, or nothing.
marker_field() { tr ' ' '\n' <<<"$1" | sed -n "s/^$2=//p" | head -1; }

# Mutations: pushes, GitHub writes, dispatches. Printed, not run, in a dry run.
run() {
  if [ -n "$dry" ]; then
    printf 'DRY-RUN would run:' >&2; printf ' %q' "$@" >&2; printf '\n' >&2
    return 0
  fi
  "$@"
}
# Local, reversible steps: always run, and echoed so a dry run shows the whole
# sequence.
local_run() { printf '+' >&2; printf ' %q' "$@" >&2; printf '\n' >&2; "$@"; }

# Run a command with the workflow's own token as GH_TOKEN, when one was given
# (see GH_WORKFLOW_TOKEN): the App token cannot dispatch or read check runs.
with_workflow_token() {
  if [ -n "${GH_WORKFLOW_TOKEN:-}" ]; then GH_TOKEN=$GH_WORKFLOW_TOKEN "$@"; else "$@"; fi
}
# `run` with that token. A dry run prints the command, never the token.
run_workflow() { if [ -n "$dry" ]; then run "$@"; else with_workflow_token "$@"; fi; }

# Read-only GitHub queries, answerable from a stub directory.
gh_read() {
  local name="$1"; shift
  if [ -n "$stub" ]; then
    if [ -f "$stub/$name.json" ]; then cat "$stub/$name.json"; else echo '[]'; fi
    if [ -f "$stub/$name.exit" ]; then return "$(cat "$stub/$name.exit")"; fi
    return 0
  fi
  gh "$@"
}

# git over HTTPS with GH_TOKEN, via a credential helper that reads the token
# from the environment when git asks for it. Nothing is persisted, and the
# checkout step keeps persist-credentials: false.
# Called only through run/local_run, which shellcheck cannot follow: SC2329
# ("never invoked") in shellcheck 0.11 and later, SC2317 before it.
# shellcheck disable=SC2329
git_net() {
  # The single quotes are deliberate: $GH_TOKEN is expanded by the helper's
  # own shell when git calls it, not here.
  # shellcheck disable=SC2016,SC2317
  git -c credential.helper= \
      -c 'credential.helper=!f() { echo username=x-access-token; echo "password=${GH_TOKEN}"; }; f' "$@"
}

# ---------------------------------------------------------------------------
# One unit, in its own process (see the header for why).
# ---------------------------------------------------------------------------
one_unit() {
  local unit="$1" to="$2" old="$3"
  local branch="pin-bump/$unit" wt="$work/wt-$unit"
  local remote_sha pr_all open_json pr_num="" pr_url="" prev_to="" prev_class="" closed_same marker
  local prev_seen="" prev_fp="" seen="" fp="" heal_if_same="" behind_clean="" merge_tree=""
  local action="" class="" new="" note="" errors="" app_read_failed="" app_held=""

  row() { # STATUS ACTION -- one result line for the summary
    jq -nc --arg unit "$unit" --arg old "$old" --arg new "${new:-$to}" --arg class "$class" \
      --arg pr "$pr_url" --arg status "$1" --arg action "$2" --arg note "$note" \
      '{unit:$unit, old:$old, new:$new, class:$class, pr:$pr, status:$status, action:$action, note:$note}' \
      >> "$RESULTS"
  }

  remote_sha=$(git rev-parse -q --verify "refs/remotes/origin/$branch" || true)
  pr_all=$(gh_read "pr-$unit" pr list --repo "$repo" --head "$branch" --base "$base" --state all \
            --limit 50 --json number,state,url,body,headRefName,isCrossRepository,labels)
  # Same-named branches on forks are not ours.
  pr_all=$(jq -c --arg b "$branch" '[.[] | select(.headRefName == $b and (.isCrossRepository | not))]' <<<"$pr_all")
  open_json=$(jq -c '[.[] | select(.state == "OPEN")][0] // empty' <<<"$pr_all")
  if [ -n "$open_json" ]; then
    pr_num=$(jq -r .number <<<"$open_json"); pr_url=$(jq -r .url <<<"$open_json")
    marker=$(jq -r '.body // ""' <<<"$open_json" \
      | grep -oE '<!-- pin-bump: unit=[^ ]+ to=[^ ]+( [a-z]+=[^ ]+)* -->' | tail -1 || true)
    prev_to=$(marker_field "$marker" to)
    prev_class=$(marker_field "$marker" class)
    prev_seen=$(marker_field "$marker" seen)
    prev_fp=$(marker_field "$marker" fp)
    valid_date "$prev_seen" || prev_seen=""
  fi

  # A `review` PR keeps its version rather than chasing a newer release (see
  # the header) for its first-seen cooldown AND one more cooldown after it,
  # the grace window in which the merge bot (hourly) gets to merge it. Holding
  # only until the cooldown ended let one bad day -- CI red, checks still
  # running, mergeability not computed -- hand the PR to a newer version with
  # a fresh clock, and a vendor that releases near-daily (the AWS CLI) could
  # then be starved of every fix. A PR still open after the grace window is
  # stuck for some other reason, so the newer version is proposed instead.
  # Only while the held version is still above the base's pin and not above
  # what the vendor now calls latest -- a lower "latest" means it was
  # withdrawn.
  if [ -n "$prev_to" ] && [ "$prev_to" != "$to" ] && [ -n "$prev_class" ] && [ "$prev_class" != auto ] \
     && [ -n "$prev_seen" ] && [[ "$today" < "$(eligible_from "$(eligible_from "$prev_seen")")" ]] \
     && ver_gt "$prev_to" "$old" && ver_gt "$to" "$prev_to"; then
    if [[ "$today" < "$(eligible_from "$prev_seen")" ]]; then
      note="kept at $prev_to, first seen $prev_seen, until its cooldown ends on $(eligible_from "$prev_seen"); $to comes after it. "
    else
      note="kept at $prev_to, first seen $prev_seen and mergeable since $(eligible_from "$prev_seen"), until $(eligible_from "$(eligible_from "$prev_seen")") so the merge bot can take it; $to comes after it. "
    fi
    to=$prev_to
  fi
  closed_same=$(jq -r --arg to "$to" \
    '[.[] | select(.state == "CLOSED" and ((.body // "") | (contains("to=" + $to + " -->") or contains("to=" + $to + " class="))))][0].url // empty' \
    <<<"$pr_all")

  if [ -z "$open_json" ] && [ -n "$closed_same" ]; then
    row skipped "not reopened: $closed_same was closed unmerged for this version"
    return 0
  fi

  # A commit on the branch that this workflow did not make means a human is
  # working there: leave the branch alone, and do not heal it either.
  # merge-bot-prs.sh applies the same rule and never merges such a branch,
  # so their commit is not merged unreviewed. Author AND
  # committer: an amend or rebase by a maintainer keeps the bot as author, and
  # GitHub's "Update branch" adds a merge commit authored by whoever clicked
  # it. Read with the rc idiom, because a git log that failed would otherwise
  # look like a branch with nothing foreign on it.
  if [ -n "$remote_sha" ]; then
    local emails rc=0 foreign
    emails=$(git log --format='%ae%n%ce' "origin/$base..$remote_sha") || rc=$?
    if [ "$rc" -ne 0 ]; then
      note="could not list the commits on $branch (git log exit $rc)"
      row error "none"
      return 1
    fi
    foreign=$(printf '%s\n' "$emails" | grep -vxF "$BOT_EMAIL" | grep -v '^$' | sort -u | paste -sd, - || true)
    if [ -n "$foreign" ]; then
      note="commits by $foreign. If the newest is GitHub's 'Update branch' merge, drop it so the daily run can take the branch back: git fetch origin && git push --force-with-lease origin origin/$branch^1:refs/heads/$branch (see docs/pipeline.md, Automatic updates)"
      row skipped "$branch has commits not made by this workflow; left for their author${pr_num:+ (#$pr_num)}"
      return 0
    fi
  fi

  if [ -n "$open_json" ] && [ "$prev_to" = "$to" ]; then
    if [ -z "$prev_seen" ] || [ -z "$prev_fp" ]; then
      # A PR opened before the first-seen clock existed: rebuilt, so its body
      # gets a marker merge-bot-prs.sh can read. Its clock starts today.
      note="${note}rebuilt to record its first-seen date. "
    elif [ -n "$remote_sha" ] && keeps_head "$remote_sha"; then
      if [ "$prev_class" = auto ] && [ -z "$merge_tree" ] && ! needs_app_push "$remote_sha"; then
        # Up to date with the base: nothing a bump could add. (In App mode a
        # head with no usable pull_request run is rebuilt below instead.)
        heal "$remote_sha"
        return $?
      fi
      # A review PR is still inside (or near) its first-seen cooldown, and for
      # trust-on-first-use units the sums ARE the evidence: an artifact the
      # vendor replaced under the same version must restart the clock, not
      # ride the old one to a merge. So the bump runs again below, and the
      # branch is only healed, unchanged, if every value it writes is the
      # same as the marker's fingerprint.
      [ "$prev_class" = auto ] || heal_if_same=1
      # A branch behind the base (merge_tree is set, auto or review) is kept
      # only if that same run, made on the base as it is now, gives exactly
      # the tree merging the branch gives. Rebuilding is the fallback, and
      # reuses the run, so the bump is never downloaded twice.
    else
      # Same version, but the branch is behind the base and would conflict
      # with it, so it could never merge as it is: rebuilt like an outdated
      # one.
      note="${note}rebuilt because the branch was behind $base. "
    fi
  fi
  # --- rebuild the branch from the base, in a throwaway worktree.
  rm -rf "$wt"
  local_run git worktree add --quiet --detach "$wt" "origin/$base"
  local rc=0 result
  if [ "$unit" = "$KEYS_UNIT" ]; then
    # Not a version: every signing key refreshed from its vendor, on its own.
    "$script_dir/bump-pins.sh" --root "$wt" --refresh-keys --format json --quiet \
      > "$work/bump-$unit.json" 2> "$work/bump-$unit.err" || rc=$?
  else
    "$script_dir/bump-pins.sh" --root "$wt" --unit "$unit" --to "$to" --format json --quiet \
      > "$work/bump-$unit.json" 2> "$work/bump-$unit.err" || rc=$?
  fi
  result=$(jq -c '.[0] // empty' "$work/bump-$unit.json" 2>/dev/null || true)
  if [ -z "$result" ]; then
    note="bump-pins exit $rc: $(tail -3 "$work/bump-$unit.err" | tr '\n' ' ')"
    row error "bump failed"
    return 1
  fi
  old=$(jq -r '.old // ""' <<<"$result"); new=$(jq -r '.new // ""' <<<"$result")
  class=$(jq -r '.class // ""' <<<"$result")
  case "$(jq -r .status <<<"$result")" in
    bumped) ;;
    deferred) note="${note}$(jq -r .reason <<<"$result")"; row deferred "none: inside the cooldown"; return 0 ;;
    current)  row current "none: $base is already at $new"; return 0 ;;
    *)        note=$(jq -r '.error // "unknown"' <<<"$result"); row error "bump failed"; return 1 ;;
  esac

  local reason files urls version_url released title
  reason=$(jq -r .reason <<<"$result")
  files=$(jq -r '.files | join(", ")' <<<"$result")
  urls=$(jq -r '.integrity_urls | map("- " + .) | join("\n")' <<<"$result")
  version_url=$(jq -r '.version_url // ""' <<<"$result")
  released=$(jq -r 'if .released then "released " + .released else "release date not established" end' <<<"$result")
  # Defence in depth for the marker read back from this body (the LAST
  # `<!-- pin-bump: ... -->` is the bot's, written at the very end): text that
  # came from a vendor or registry can carry no HTML comment of its own.
  local t
  for t in reason released version_url; do
    printf -v "$t" '%s' "$(printf '%s' "${!t}" | tr '\r\n' '  ' | sed -e 's/<!--/< !--/g' -e 's/-->/-- >/g')"
  done
  title="Bump $unit from $old to $new"
  [ "$unit" != "$KEYS_UNIT" ] || title="Refresh vendor signing keys"

  # The first-seen clock (see the header): kept while the version and every
  # value written are the same as the open PR's, restarted otherwise.
  local source eligible
  fp=$(jq -r '(.pins // [])[]' <<<"$result" | sha256_text | cut -c1-16)
  if [ -n "$heal_if_same" ] || [ -n "$merge_tree" ]; then
    # Same version and class, and for a review PR the same values. A clean
    # merge into the base is not enough for a branch that is behind it: a pin
    # kept in several images (npm, Playwright, Composer) bumped before the
    # lifecycle added one merges cleanly and leaves the new image's copy
    # behind, which scripts/lint.sh's shared-pin check refuses and
    # check-pins.sh, reading only the first image, can miss. So the run's own
    # edit, staged as the commit below stages it, must be the tree of the merge.
    local keep=1
    [ "$new" = "$prev_to" ] && [ "$class" = "$prev_class" ] || keep=""
    [ -z "$heal_if_same" ] || [ "$fp" = "$prev_fp" ] || keep=""
    if [ -n "$keep" ] && [ -n "$merge_tree" ]; then
      local_run git -C "$wt" add -u
      if [ "$(git -C "$wt" write-tree)" != "$merge_tree" ]; then
        keep=""
        note="${note}rebuilt because the branch was behind $base and a fresh bump there gives a different tree (it reaches files the branch does not). "
      fi
    fi
    if [ -n "$keep" ] && ! needs_app_push "$remote_sha"; then
      heal "$remote_sha"
      return $?
    fi
  fi
  if [ -n "$open_json" ] && [ "$prev_to" = "$new" ] && [ -n "$prev_seen" ] && [ "$prev_fp" = "$fp" ]; then
    seen=$prev_seen
  else
    seen=$today
    if [ -n "$prev_seen" ] && [ "$prev_to" = "$new" ] && [ -n "$prev_fp" ]; then
      note="${note}first-seen clock restarted: the values this bump writes for $new changed since $prev_seen. "
    fi
  fi
  eligible=$(eligible_from "$seen")
  case "$(jq -r '.integrity // ""' <<<"$result")" in
    tofu) source="Checksums computed by scripts/bump-pins.sh from its own download of each artifact (trust on first use: the vendor publishes no checksum; a vendor signature, where listed below, was verified first)" ;;
    apt) source="Version string read by scripts/bump-pins.sh from the vendor's signed apt index: InRelease's GPG signature verified under the vendor's key, pinned by fingerprint, then each Packages file matched to the SHA-256 that signed InRelease lists for it; nothing was computed from a download, and apt checks the same chain, and every .deb's hash, again at build time" ;;
    attested) source="Checksum computed by scripts/bump-pins.sh from its own download of the release artifact, and pinned only after the vendor's attestation for exactly that digest, and its signature, listed below, verified" ;;
    keys) source="Signing keys in scripts/keys refreshed by scripts/bump-pins.sh --refresh-keys from each vendor's official copy, listed below: each had to be exactly the pinned primary key (by fingerprint), was merged into the committed key by gpg in a throwaway keyring (gpg imports only what that key itself signed, so nothing can be added in its name and nothing is taken away), and carries no revocation, which would have failed the refresh instead. No pin and no image changes" ;;
    *)    source="Checksum or integrity source (the vendor's own file or registry record for this version; nothing was computed from a download; where the vendor signs that file, its signature, listed below, was verified first)" ;;
  esac

  local_run git -C "$wt" add -u
  printf '%s\n\n%s\n\nClassification: %s (%s)\nChecksum source:\n%s\n' \
    "$title" "Rewritten by scripts/bump-pins.sh. $source." \
    "$class" "$reason" "${urls:-  (none published)}" > "$work/msg-$unit"
  local_run env GIT_AUTHOR_NAME="$BOT_NAME" GIT_AUTHOR_EMAIL="$BOT_EMAIL" \
    GIT_COMMITTER_NAME="$BOT_NAME" GIT_COMMITTER_EMAIL="$BOT_EMAIL" \
    git -C "$wt" commit --quiet --file "$work/msg-$unit"

  {
    if [ "$unit" = "$KEYS_UNIT" ]; then
      echo "Automated refresh of the vendor signing keys in \`scripts/keys\`, opened by the daily pin-bump workflow."
      echo
      echo "| | |"
      echo "|---|---|"
      echo "| Keys | digest \`$old\` → \`$new\` |"
      echo "| Files | $files |"
    else
      echo "Automated bump of a hand-pinned tool, opened by the daily pin-bump workflow."
      echo
      echo "| | |"
      echo "|---|---|"
      echo "| Tool | \`$unit\` |"
      echo "| Version | \`$old\` → \`$new\` |"
      echo "| Files | $files |"
      echo "| Release | $version_url ($released) |"
    fi
    echo "| Classification | **$class**: $reason |"
    if [ "$class" != auto ]; then
      echo "| First seen | $seen: merges no earlier than **$eligible** |"
    fi
    echo
    echo "$source:"
    echo
    if [ -n "$urls" ]; then echo "$urls"; else echo "- none published: this download is not checksum-verified"; fi
    echo
    if [ "$class" = auto ]; then
      echo "This PR **merges itself** (squash) once all four required checks pass on its head commit, and"
    else
      echo "This PR **merges itself** (squash) once all four required checks pass on its head commit and its"
      echo "${cooldown_days}-day first-seen cooldown is over ($eligible), and"
    fi
    echo "the image publishes right after. It will not merge red. Add the \`hold\` label to stop it."
    if [ "$class" != auto ]; then
      echo
      echo "Labelled \`$LABEL\` for information: $reason. The full build, smoke tests and"
      echo "vulnerability gate are what it merges on, and the cooldown is when. While the cooldown runs, the"
      echo "daily run keeps this PR on \`$new\` even if a newer version ships, so the clock is not restarted;"
      echo "the newer one follows after this merges."
    fi
    echo
    if [ -n "$app" ]; then
      echo "CI starts by itself: this branch was pushed and this PR opened with a short-lived GitHub App token,"
      echo "not the workflow token, so the pull_request workflows run as for any pull request, with no approval"
      echo "to click (docs/pipeline.md, *Automatic updates*)."
    else
      echo "CI was started by dispatching *Build and Push to GHCR* and *Security* on this branch, since a push"
      echo "made with the workflow token triggers no workflow. The dispatched build is planned like a pull"
      echo "request: it builds the images this bump touches (docs/adr/0008-self-updating.md)."
    fi
    echo
    echo "Please do not use *Update branch* here: the daily run keeps a branch that fell behind \`$base\` only when"
    echo "a fresh bump on \`$base\` gives exactly the tree merging it would, and rebuilds it otherwise (a conflict, or"
    echo "a pin that must now reach an image added since). It never force-pushes over a commit it did not make, so"
    echo "that merge commit leaves this PR to you (docs/pipeline.md, *Automatic updates*, says how to hand it back)."
    echo
    [ -n "${RUN_URL:-}" ] && { echo "Run: $RUN_URL"; echo; }
    # App mode: the head this App push made, read back by the next run so that
    # a head that still has no pull_request run is not pushed again.
    [ -z "$app" ] || echo "<!-- app-push: $(git -C "$wt" rev-parse HEAD) -->"
    # Read back by the next run: the version this PR targets, and its class,
    # which the heal path needs without re-running the bump; and the
    # first-seen date and values digest, which keep the clock across
    # rebuilds. merge-bot-prs.sh reads class and seen from here too, and
    # will not merge a PR whose marker it cannot read.
    echo "<!-- pin-bump: unit=$unit to=$new class=$class seen=$seen fp=$fp -->"
  } > "$work/body-$unit.md"

  if [ -n "$dry" ]; then
    git -C "$wt" show --stat --format='commit by %an <%ae>, committer %cn <%ce>%n%n%B' HEAD >&2
    git -C "$wt" show --format= --unified=0 HEAD >&2
    sed 's/^/  | /' "$work/body-$unit.md" >&2
  fi

  # --force-with-lease pinned to the SHA this run saw (or to "absent"): if
  # anything moved the branch since the fetch, the push fails rather than
  # overwriting it.
  rc=0
  run git_net -C "$wt" push --quiet --force-with-lease="refs/heads/$branch:$remote_sha" \
    origin "HEAD:refs/heads/$branch" || rc=$?
  if [ "$rc" -ne 0 ]; then
    note="${note}push refused (exit $rc): $branch moved since this run fetched it, or the push was not allowed"
    row error "none"
    return 1
  fi

  if [ -n "$pr_num" ]; then
    run gh pr edit "$pr_num" --repo "$repo" --title "$title" --body-file "$work/body-$unit.md"
    action="updated #$pr_num (was ${prev_to:-unknown})"
  else
    if [ -n "$dry" ]; then
      run gh pr create --repo "$repo" --base "$base" --head "$branch" --title "$title" --body-file "$work/body-$unit.md"
      pr_url="(dry run)"; pr_num='<new>'
    else
      pr_url=$(gh pr create --repo "$repo" --base "$base" --head "$branch" --title "$title" --body-file "$work/body-$unit.md")
      pr_num=${pr_url##*/}
    fi
    action="opened"
  fi
  [ "$class" = auto ] || action="$action, first seen $seen (merges from $eligible)"

  if [ -n "$app" ]; then
    # The push (and `gh pr create`, for a new PR) started the pull_request
    # workflows. Dispatching as well would run all of CI twice.
    action="$action, CI started by the push"
  else
    dispatch build-and-push.yml security.yml
  fi

  # The label is information only: merge-bot-prs.sh merges `auto` and
  # `review` bumps alike once green. A failure to set or clear it costs
  # nothing but the information, so it is a note, not an error.
  if [ "$class" = auto ]; then
    if [ -n "$open_json" ] && jq -e --arg l "$LABEL" 'any(.labels[]?; .name == $l)' <<<"$open_json" >/dev/null; then
      # It was a review bump before, and the new version is not.
      rc=0; run gh pr edit "$pr_num" --repo "$repo" --remove-label "$LABEL" || rc=$?
      [ "$rc" -eq 0 ] || note="${note}could not remove the $LABEL label (exit $rc). "
    fi
  else
    rc=0
    ensure_label || rc=$?
    [ "$rc" -eq 0 ] && { run gh pr edit "$pr_num" --repo "$repo" --add-label "$LABEL" || rc=$?; }
    if [ "$rc" -eq 0 ]; then
      action="$action, labelled $LABEL"
    else
      note="${note}could not set the $LABEL label (exit $rc). "
    fi
  fi

  finish
}

# The helpers below run inside one_unit and share its locals (unit, branch,
# pr_num, class, action, note, errors) through bash's dynamic scoping.

# Start CI on the branch (the fallback after a push, and its heal; never in App
# mode), with the workflow's own token. A failed dispatch is the unit's error, not a
# warning: the PR would wait for checks that never start. The other workflow
# is still dispatched, and the rest of the unit still runs; the next run's
# heal re-dispatches whatever never reported.
dispatch() { # WORKFLOW...
  local wf rc
  for wf in "$@"; do
    rc=0; run_workflow gh workflow run "$wf" --repo "$repo" --ref "$branch" || rc=$?
    if [ "$rc" -eq 0 ]; then
      action="$action, $wf dispatched"
    else
      errors="${errors}gh workflow run $wf failed (exit $rc). "
    fi
  done
}

# Workflows among CHECK_WORKFLOWS with a required check that has no usable
# check run on SHA, space-separated. A run in any state but cancelled counts as
# present: a red one is a result for a human to read, and re-dispatching it
# every week would only burn an hour of runners each time. A cancelled one has
# no result and would hold the PR forever, so it counts as missing. Fails when
# the check runs cannot be read, so an API error never reads as "all present".
ci_missing() { # SHA
  local sha="$1" pair c wf out rc missing=""
  for pair in "${CHECK_WORKFLOWS[@]}"; do
    c=${pair%%|*}; wf=${pair#*|}
    case " $missing " in *" $wf "*) continue ;; esac
    rc=0
    out=$(with_workflow_token gh_read "checks-$unit" api \
      "repos/$repo/commits/$sha/check-runs?check_name=$(jq -rn --arg c "$c" '$c | @uri')&per_page=100") || rc=$?
    if [ "$rc" -ne 0 ] || ! jq -e '.check_runs | type == "array"' <<<"$out" >/dev/null 2>&1; then
      log "could not read the check runs on $sha (exit $rc)"
      return 1
    fi
    # The name is filtered again here, so a stub may answer every query with
    # the commit's full list.
    jq -e --arg c "$c" 'any(.check_runs[]; .name == $c and .conclusion != "cancelled")' <<<"$out" >/dev/null || missing="$missing $wf"
  done
  printf '%s' "${missing# }"
}

# Sets pr_missing to the workflows among CHECK_WORKFLOWS with no pull_request run
# on SHA that counts, space-separated, and pr_startfail to those whose only
# counting runs failed to start. Only a run of the pull_request event is
# ruleset-eligible: the checks of a dispatched run do not satisfy the required
# checks (docs/security.md), whatever the check runs say. A run waiting for a
# maintainer's approval (action_required), a cancelled one and a stale one have
# no result and would hold the merge, so they count as missing, like a workflow
# with no run at all. Any other state (queued, running, red, green, skipped) is
# a result or on its way to one. A startup_failure is kept as present, so there
# is no daily re-push loop, but it is reported (heal), since a pull_request run
# that never started needs a maintainer. Returns 1 when the runs cannot be read,
# so an API error never reads as "all present".
pr_ci_missing() { # SHA
  local sha="$1" pair wf out rc=0 state
  pr_missing=""; pr_startfail=""
  out=$(with_workflow_token gh_read "runs-$unit" api \
    "repos/$repo/actions/runs?head_sha=$sha&event=pull_request&per_page=100") || rc=$?
  if [ "$rc" -ne 0 ] || ! jq -e '.workflow_runs | type == "array"' <<<"$out" >/dev/null 2>&1; then
    log "could not read the pull_request runs on $sha (exit $rc)"
    return 1
  fi
  for pair in "${CHECK_WORKFLOWS[@]}"; do
    wf=${pair#*|}
    case " $pr_missing $pr_startfail " in *" $wf "*) continue ;; esac
    # The event is filtered again here, so a stub may answer every query with
    # the commit's full list. A run's path can carry an @ref suffix.
    state=$(jq -r --arg wf "$wf" '[.workflow_runs[] | select(.event == "pull_request"
        and ((.path // "") | split("@")[0] | split("/") | last) == $wf
        and .conclusion != "cancelled" and .conclusion != "action_required" and .conclusion != "stale"
        and .status != "action_required")] as $r
      | if ($r | length) == 0 then "missing"
        elif all($r[]; .conclusion == "startup_failure") then "startfail" else "ok" end' <<<"$out") || state=missing
    case "$state" in
      ok) ;;
      startfail) pr_startfail="$pr_startfail $wf" ;;
      *) pr_missing="$pr_missing $wf" ;;
    esac
  done
  pr_missing=${pr_missing# }; pr_startfail=${pr_startfail# }
}

# App mode only: 0 when the head SHA has no pull_request run that counts (see
# pr_ci_missing), so the branch is to be rebuilt and pushed with the App token,
# which starts them, instead of kept and healed by a dispatch that the ruleset
# would not count. 1 otherwise: when the runs cannot be read, which heal then
# reports as the unit's error (app_read_failed), and when that very head was
# already pushed with the App token (the app-push marker in the PR body) and
# still has none, which heal reports as an error too (app_held): pushing it
# again would only repeat it every day.
needs_app_push() { # HEAD_SHA
  [ -n "$app" ] || return 1
  local sha="$1" rc=0
  pr_ci_missing "$sha" || rc=$?
  if [ "$rc" -ne 0 ]; then app_read_failed=1; return 1; fi
  [ -n "$pr_missing" ] || return 1
  if jq -e --arg m "<!-- app-push: $sha -->" '(.body // "") | contains($m)' <<<"$open_json" >/dev/null 2>&1; then
    app_held=$pr_missing
    return 1
  fi
  note="${note}rebuilt and pushed with the App token: ${sha:0:12} has no pull_request run that counts for ${pr_missing// /, } (a dispatched run does not satisfy the required checks). "
  return 0
}

# 0 when the branch's head commit may stay: it is up to date with the base,
# or behind it but merging cleanly. Behind is not a reason to rebuild by
# itself. The ruleset does not require branches to be up to date, and a new
# head commit loses the maintainer's "Approve and run" for the bot's workflow
# runs, which the base branch policy needs before the merge bot can merge;
# rebuilding every behind branch every day meant no approval ever survived.
# But a clean merge is only a candidate: for a behind branch the caller keeps
# it only if a fresh bump on the base makes the same tree (the way
# image-lifecycle.sh's clean_merge_tree is used), so this sets merge_tree to
# the merge's tree, empty when the branch is up to date. `git merge-tree
# --write-tree` (git 2.38) exits 0 for a clean merge, 1 for a conflict, and
# more for an error, which is read as "cannot tell", so the branch is
# rebuilt, as it was before. Sets behind_clean, for heal's note.
keeps_head() { # HEAD_SHA
  local sha="$1" rc=0 out
  merge_tree=""
  git merge-base --is-ancestor "origin/$base" "$sha" && return 0
  out=$(git merge-tree --write-tree "origin/$base" "$sha" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then merge_tree=${out%%$'\n'*}; behind_clean=1; return 0; fi
  [ "$rc" -eq 1 ] || note="${note}could not tell whether the branch merges cleanly into $base (git merge-tree exit $rc). "
  return 1
}

# An open PR already at the target version, on a branch that stays as it is:
# nothing to rebuild, but whatever the run that opened it failed to do is done
# now. Without this a one-off dispatch failure would leave the PR waiting for
# checks that never start, and merge-bot-prs.sh would never merge it. In App
# mode there is nothing to do here: a head without pull_request runs is not
# healed but rebuilt (needs_app_push), so this only reports.
heal() { # HEAD_SHA
  local sha="$1" missing rc
  class=$prev_class
  action="#$pr_num already targets $to"
  [ -z "${behind_clean:-}" ] || note="${note}behind $base, but a fresh bump there gives exactly the tree merging it gives; left as is so approved workflow runs stay valid. "

  if [ -n "$app" ]; then
    # needs_app_push has just read this head's pull_request runs: they are
    # there, or they could not be read. Nothing is dispatched in App mode.
    if [ -n "$app_read_failed" ]; then
      errors="${errors}could not read the pull_request runs on ${sha:0:12}, so CI was not confirmed. "
    elif [ -n "$app_held" ]; then
      errors="${errors}App pushes appear to be held: ${sha:0:12} was already pushed with the App token and still has no pull_request run that counts for ${app_held// /, }, so it is not pushed again; a maintainer should check the App setup (docs/pipeline.md, The GitHub App for bot branches). "
    else
      action="$action; pull_request checks present on ${sha:0:12}"
      if [ -n "${pr_startfail:-}" ]; then
        action="$action, but the pull_request run of ${pr_startfail// /, } failed to start"
        note="${note}the pull_request run of ${pr_startfail// /, } on ${sha:0:12} failed to start (startup_failure); a maintainer should look, it is not re-pushed. "
      fi
    fi
    finish unchanged
    return
  fi

  rc=0; missing=$(ci_missing "$sha") || rc=$?
  if [ "$rc" -ne 0 ]; then
    errors="${errors}could not read the check runs on ${sha:0:12}, so CI was neither confirmed nor re-dispatched. "
  elif [ -n "$missing" ]; then
    action="$action; checks missing on ${sha:0:12}"
    # Word splitting is the point: one workflow file per word.
    # shellcheck disable=SC2086
    dispatch $missing
  else
    action="$action; checks present on ${sha:0:12}"
  fi

  finish unchanged
}

# Record the unit's row: an error if anything above failed, else STATUS.
finish() { # [STATUS]
  note="${errors}${note}"; note=${note% }
  if [ -n "$errors" ]; then
    row error "$action"
    return 1
  fi
  row "${1:-ok}" "$action"
}

# Create the label if missing. `gh label create` fails when it exists, so a
# failure is followed by a look: only a label that is really there counts.
ensure_label() {
  local rc=0
  run gh label create "$LABEL" --repo "$repo" --color d93f0b \
    --description "Major or unchecksummed automated update. Information only: it merges itself when green, after its first-seen cooldown" || rc=$?
  [ "$rc" -eq 0 ] && return 0
  gh_read labels label list --repo "$repo" --search "$LABEL" --json name \
    | jq -e --arg l "$LABEL" 'any(.[]; .name == $l)' >/dev/null
}

# ---------------------------------------------------------------------------
if [ "${1:-}" = --one-unit ]; then
  # Child mode: environment (work, RESULTS, ...) is inherited from the
  # parent below.
  [ $# -eq 4 ] || die "--one-unit needs UNIT VERSION PINNED"
  one_unit "$2" "$3" "$4"
  exit $?
fi

if [ -z "${DRIFT_FILE:-}" ] || [ ! -f "$DRIFT_FILE" ]; then
  die "DRIFT_FILE must name a check-pins.sh --format json report"
fi
[ -n "$repo" ] || die "GITHUB_REPOSITORY is required"
case "$cooldown_days" in ''|*[!0-9]*) die "BUMP_COOLDOWN_DAYS must be a whole number" ;; esac
valid_date "$today" || die "PIN_BUMP_TODAY must be a YYYY-MM-DD date"
if [ -z "$stub" ]; then command -v gh >/dev/null || die "gh not found"; fi
for cmd in git jq; do command -v "$cmd" >/dev/null || die "$cmd not found"; done
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "the checkout has uncommitted changes"

work=$(mktemp -d)
# Removing the directory and pruning is what `git worktree remove` does for
# each one, and covers a worktree left behind by a child that died. Inlined
# rather than a function, which shellcheck flags as unreachable (SC2317).
trap 'rm -rf "$work"; git worktree prune' EXIT INT TERM
RESULTS="$work/results.jsonl"; : > "$RESULTS"
export work RESULTS

# Every remote branch this might touch, fresh: the lease below is only as good
# as the SHA it was taken from.
local_run git_net fetch --quiet --no-tags --prune origin \
  "+refs/heads/$base:refs/remotes/origin/$base" \
  "+refs/heads/pin-bump/*:refs/remotes/origin/pin-bump/*"

# Tools the checker could not resolve are errors here too: not bumping them
# is right, not saying so would be a check that passed without looking.
jq -c '.tools[] | select(.state == "unresolved")
       | {unit:.tool, old:.pinned, new:"", class:"", pr:"", status:"error",
          action:"none", note:"check-pins could not resolve the vendor version"}' "$DRIFT_FILE" >> "$RESULTS"

rc=0
"$script_dir/bump-pins.sh" --plan --drift "$DRIFT_FILE" > "$work/plan.jsonl" 2> "$work/plan.err" || rc=$?
jq -c 'select(.status == "error") | {unit, old:"", new:(.new // ""), class:"", pr:"", status:"error", action:"none", note:.error}' \
  "$work/plan.jsonl" >> "$RESULTS"
if [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ]; then
  log "error: bump-pins --plan failed (exit $rc)"; cat "$work/plan.err" >&2; exit 1
fi

# The signing keys, refreshed from their vendors with no version bump: a
# `signing-keys` row when any key gained something (a renewal, new
# signatures or subkeys), opened as its own PR like a unit; an error row when
# a vendor's copy is not the pinned key or revokes it. A bump that verifies
# with a key writes the refreshed copy too; this keeps scripts/keys current
# when no bump is due. gpg is on every runner; without it (a local run) the
# keys are not refreshed, and the bumps that need it fail on their own.
if command -v gpg >/dev/null; then
  rc=0
  "$script_dir/bump-pins.sh" --plan --refresh-keys > "$work/plan-keys.jsonl" 2> "$work/plan-keys.err" || rc=$?
  jq -c 'select(.status == "error") | {unit, old:"", new:"", class:"", pr:"", status:"error", action:"none", note:.error}' \
    "$work/plan-keys.jsonl" >> "$RESULTS"
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ]; then
    log "error: bump-pins --plan --refresh-keys failed (exit $rc)"; cat "$work/plan-keys.err" >&2; exit 1
  fi
  jq -c 'select(.to)' "$work/plan-keys.jsonl" >> "$work/plan.jsonl"
else
  log "gpg not found: the vendor signing keys are not refreshed in this run"
fi

while IFS=$'\t' read -r unit to from; do
  log ""
  log "== $unit -> $to"
  before=$(wc -l < "$RESULTS")
  rc=0
  "$BASH" "$0" --one-unit "$unit" "$to" "$from" || rc=$?
  if [ "$(wc -l < "$RESULTS")" -eq "$before" ]; then
    # The child died before recording anything: record it for it.
    jq -nc --arg u "$unit" --arg to "$to" --arg from "$from" --arg rc "$rc" \
      '{unit:$u, old:$from, new:$to, class:"", pr:"", status:"error", action:"none", note:("aborted, exit " + $rc)}' >> "$RESULTS"
  fi
done < <(jq -r 'select(.to) | [.unit, .to, .from] | @tsv' "$work/plan.jsonl")

# --- summary ---------------------------------------------------------------
{
  echo "### Pin bumps${dry:+ (dry run)}"
  echo
  if [ "$(wc -l < "$RESULTS")" -eq 0 ]; then
    echo "Every pinned tool is current. Nothing to do."
  else
    echo "| tool | old | new | class | PR | action |"
    echo "|---|---|---|---|---|---|"
    jq -r '"| \(.unit) | \(if .old == "" then "—" else "`" + .old + "`" end) | \(if .new == "" then "—" else "`" + .new + "`" end) | \(if .class == "" then "—" else .class end) | \(if .pr == "" then "—" else .pr end) | \(if .status == "error" then "**error**: " else "" end)\(.action)\(if .note != "" then " — " + .note else "" end) |"' "$RESULTS"
  fi
} > "$work/summary.md"
[ -z "${PIN_BUMP_RESULTS:-}" ] || cp "$RESULTS" "$PIN_BUMP_RESULTS"
# Into the job summary when there is one, and into the log either way.
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$work/summary.md" >> "$GITHUB_STEP_SUMMARY"
cat "$work/summary.md"

# Annotations, so a failed unit, or a label that could not be set, is
# visible on the run page and not only in the summary.
if [ -n "${GITHUB_ACTIONS:-}" ]; then
  jq -r 'select(.status != "error" and (.note | test("could not (set|remove) the"))) | "::warning::\(.unit): \(.note)"' "$RESULTS"
  # A pull_request run that failed to start is left alone (it is not re-pushed
  # every day), so a maintainer is told here.
  jq -r 'select(.status != "error" and (.note | test("failed to start \\(startup_failure\\)"))) | "::warning::\(.unit): \(.note)"' "$RESULTS"
  # A release date that could not be read holds the bump back (the cooldown
  # fails closed), every day until it can be: say so, so a broken lookup does
  # not freeze a pin unnoticed.
  jq -r 'select(.status == "deferred" and (.note | test("release date unknown"))) | "::warning::\(.unit): \(.note)"' "$RESULTS"
  jq -r 'select(.status == "error") | "::error::\(.unit): \(.note)"' "$RESULTS"
fi

errors=$(jq -s '[.[] | select(.status == "error")] | length' "$RESULTS")
if [ "$errors" -gt 0 ]; then
  log "error: $errors unit(s) failed; see the summary"
  exit 1
fi
exit 0
