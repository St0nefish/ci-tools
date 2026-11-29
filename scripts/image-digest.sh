#!/usr/bin/env bash
# Prints the manifest digest a registry reference names, or nothing when the tag does
# not exist. Any other registry error fails, so an unreadable registry is never taken
# for "no image". Other errors are retried twice first: Gitea's registry intermittently
# answers "insufficient_scope: authorization failed" for a tag the same login can read.
# Usage: image-digest.sh <image>:<tag>
set -euo pipefail

ref=${1:?usage: image-digest.sh <image>:<tag>}
for attempt in 1 2 3; do
  if out=$(docker buildx imagetools inspect "$ref" --format '{{json .Manifest}}' 2>&1); then
    digest=$(jq -r '.digest // empty' <<<"$out")
    if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
      echo "::error::${ref} resolved to no usable digest: ${out}" >&2
      exit 1
    fi
    echo "$digest"
    exit 0
  fi
  if grep -qiE 'not found|manifest unknown' <<<"$out"; then
    exit 0
  fi
  echo "::warning::inspecting ${ref} (attempt ${attempt}): ${out}" >&2
  [[ $attempt -lt 3 ]] && sleep $((attempt * ${IMAGE_DIGEST_RETRY_SLEEP:-5}))
done
echo "::error::cannot inspect ${ref}: ${out}" >&2
exit 1
