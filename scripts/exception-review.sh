#!/usr/bin/env bash
# Report only: an absent ID in an unfiltered candidate scan merits review.
# Never auto-delete an exception; check both architectures and upstream first.
set -euo pipefail
if [ "$#" -ne 4 ]; then
  echo "usage: exception-review.sh IMAGE ARCH EXCEPTIONS RAW_TRIVY_JSON" >&2
  exit 2
fi
image=$1 arch=$2 exceptions=$3 scan=$4
[[ "$image" =~ ^ci-[a-z0-9]+$ && "$arch" =~ ^(amd64|arm64)$ ]] || exit 2
# A missing, mismatched or malformed report must not be read as an empty scan.
jq -e --arg image "$image" --arg arch "$arch" '
  .SchemaVersion == 2 and .ArtifactType == "container_image"
  and .ArtifactName == ($image + ":test")
  and .Metadata.ImageConfig.architecture == $arch
  and (.Results | type == "array" and length > 0)
  and all(.Results[]; type == "object" and (.Target | type == "string")
    and ((.Vulnerabilities // []) | type == "array")
    and all((.Vulnerabilities // [])[]; (.VulnerabilityID | type == "string" and length > 0)))
' "$scan" >/dev/null
jq -e 'type == "array" and all(.[]; (.image | type == "string") and
  (.id | type == "string" and test("^(CVE-[0-9]+-[0-9]+|GHSA-[a-z0-9-]+)$")))' "$exceptions" >/dev/null
echo
echo "### Exception cleanup candidates: $image ($arch)"
echo "Absent IDs in this unfiltered candidate scan only. Confirm both architectures and vendor fixes before narrowing or removing exceptions."
jq -r --arg image "$image" --slurpfile scan "$scan" '
  ([$scan[0].Results[].Vulnerabilities[]?.VulnerabilityID] | unique) as $seen
  | [.[] | select(.image == $image) | .id | select(. as $id | $seen | index($id) | not)]
  | unique | if length == 0 then "None." else .[] | "- " + . end
' "$exceptions"
