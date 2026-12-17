#!/usr/bin/env bash
# Validates the model's review and posts it as a review by the reviewer identity, pinned to the
# head sha, then sets an informational `claude-review` commit status (display only, not a gate:
# the gate is the reviewer's approval). The only step besides fetch that holds the forge token.
#
# Env: CR_FORGE, CR_SERVER, CR_REPO, CR_PR, CR_TOKEN, CR_DIR (review.json + diffmap.json),
#   CR_HEAD_SHA, CR_ROUND.
# The review summary ends with `<!-- claude-review sha=<head> round=<n> -->`, which the next
# round reads (from the reviewer's reviews only) to review just the delta.
set -euo pipefail
# shellcheck source=scripts/claude-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/claude-review-lib.sh"
here=$(dirname "${BASH_SOURCE[0]}")

: "${CR_FORGE:?}" "${CR_REPO:?}" "${CR_PR:?}" "${CR_TOKEN:?}" "${CR_DIR:?}" "${CR_HEAD_SHA:?}" "${CR_ROUND:?}"
dir=$CR_DIR

norm=$(bash "$here/claude-review-validate.sh" "$dir/review.json" "$dir/diffmap.json")
marker="<!-- claude-review sha=${CR_HEAD_SHA} round=${CR_ROUND} -->"
verdict=$(jq -r .verdict <<<"$norm")

case "$CR_FORGE:$verdict" in
  github:approve) event=APPROVE ;;
  gitea:approve) event=APPROVED ;;
  *:request_changes) event=REQUEST_CHANGES ;;
  *:comment) event=COMMENT ;;
  *) echo "::error::claude-review: cannot post forge '${CR_FORGE}'" >&2; exit 1 ;;
esac

if [[ "$CR_FORGE" == "gitea" ]]; then
  # Gitea anchors inline comments to the file line number.
  jq --arg ev "$event" --arg sha "$CR_HEAD_SHA" --arg m "$marker" '{
      event: $ev, commit_id: $sha, body: (.summary + "\n\n" + $m),
      comments: (.comments | map({path, body, new_position: .line, old_position: 0}))}' <<<"$norm"
else
  # GitHub anchors them to the diff position.
  jq --arg ev "$event" --arg sha "$CR_HEAD_SHA" --arg m "$marker" '{
      event: $ev, commit_id: $sha, body: (.summary + "\n\n" + $m),
      comments: (.comments | map({path, body, position}))}' <<<"$norm"
fi >"$dir/payload.json"

cr_post "repos/${CR_REPO}/pulls/${CR_PR}/reviews" "$dir/payload.json" >"$dir/posted.json"
echo "posted ${event} review with $(jq '.comments | length' "$dir/payload.json") inline comment(s)"

state=success
[[ "$verdict" == "request_changes" ]] && state=failure
jq -n --arg s "$state" --arg d "claude-review round ${CR_ROUND}: ${verdict}" \
  '{state: $s, context: "claude-review", description: $d}' >"$dir/status.json"
cr_post "repos/${CR_REPO}/statuses/${CR_HEAD_SHA}" "$dir/status.json" >/dev/null ||
  echo "::warning::claude-review: the review was posted but the status was not"
