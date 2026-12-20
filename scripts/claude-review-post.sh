#!/usr/bin/env bash
# Validates the model's review and posts it as a review by the reviewer identity, pinned to the
# head sha, then sets an informational `claude-review` commit status (display only, not a gate:
# the gate is the reviewer's approval). The only step besides fetch that holds the forge token.
#
# Env: CR_FORGE, CR_SERVER, CR_REPO, CR_PR, CR_TOKEN, CR_DIR (review.json, diffmap.json, diff.patch),
#   CR_HEAD_SHA, CR_ROUND, CR_REVIEWER (optional: enables retrying the POST, after checking that the
#   failed attempt did not post), CR_PROTECTED_PATHS (see claude-review-protected.sh),
#   CR_POST_ATTEMPTS (default 3), CR_POST_RETRY_DELAY (seconds, default 5).
# Outputs: posted (true|false), moved (true when the head changed and nothing was posted).
# The review summary ends with `<!-- claude-review sha=<head> round=<n> -->`, which the next
# round reads (from the reviewer's reviews only) to review just the delta.
# A PR that touches protected paths is never approved: the verdict is downgraded to a comment.
# If the PR head is no longer CR_HEAD_SHA, nothing is posted (the review would be pinned to a commit
# that is no longer the head) and the script exits 0 after posting a counted failure notice.
set -euo pipefail
# shellcheck source=scripts/claude-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/claude-review-lib.sh"
here=$(dirname "${BASH_SOURCE[0]}")

: "${CR_REPO:?}" "${CR_PR:?}" "${CR_TOKEN:?}" "${CR_DIR:?}" "${CR_HEAD_SHA:?}" "${CR_ROUND:?}"
cr_resolve_forge
dir=$CR_DIR
attempts=${CR_POST_ATTEMPTS:-3}

bash "$here/claude-review-protected.sh" "$dir/diff.patch" >"$dir/protected.txt"
norm=$(bash "$here/claude-review-validate.sh" "$dir/review.json" "$dir/diffmap.json" "$dir/protected.txt")
marker="<!-- claude-review sha=${CR_HEAD_SHA} round=${CR_ROUND} -->"
verdict=$(jq -r .verdict <<<"$norm")
echo "claude-review: verdict ${verdict}; reasons: $(jq -r '.reasons // [] | if length == 0 then "none" else join(", ") end' <<<"$norm")"
[[ ! -s "$dir/protected.txt" ]] || echo "claude-review: the PR touches protected paths ($(paste -sd' ' "$dir/protected.txt")); it will not be approved"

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

# The head may have moved since the diff was fetched and the model ran (minutes): a review pinned to
# an old head carries positions for the old diff. Abort cleanly, posting nothing.
current=$(cr_get "repos/${CR_REPO}/pulls/${CR_PR}" | jq -r '.head.sha // empty')
if [[ "$current" != "$CR_HEAD_SHA" ]]; then
  echo "::notice::claude-review: the head moved from ${CR_HEAD_SHA} to ${current:-?} during the review; nothing posted (label again to review the new head)"
  cr_out posted false
  cr_out moved true
  # The model already ran, so this attempt spent: record it as a counted failure notice, or a bot
  # that keeps pushing while reviews run would spend without ever reaching the round cap.
  CR_COUNTED=true CR_REASON="the head moved during the review, so it was not posted" \
    bash "$here/claude-review-fail.sh"
  exit 0
fi

already_posted() { # a failed POST may still have created the review: look for this head's marker
  [[ -n "${CR_REVIEWER:-}" ]] || return 1
  cr_get_all "repos/${CR_REPO}/pulls/${CR_PR}/reviews" 2>/dev/null |
    jq -e --arg r "${CR_REVIEWER,,}" --arg m "$marker" \
      'any(.[]; ((.user.login // "") | ascii_downcase) == $r and ((.body // "") | contains($m)))' >/dev/null
}
attempt=1
until cr_post "repos/${CR_REPO}/pulls/${CR_PR}/reviews" "$dir/payload.json" >"$dir/posted.json"; do
  if already_posted; then
    echo "claude-review: the POST failed but the review is there; not posting again"
    break
  fi
  if [[ -z "${CR_REVIEWER:-}" ]] || ((attempt >= attempts)); then
    echo "::error::claude-review: posting the review failed (attempt ${attempt}); the review text follows because the run was already paid for" >&2
    echo "::group::claude-review payload (not posted)" >&2
    cat "$dir/payload.json" >&2
    echo "::endgroup::" >&2
    exit 1
  fi
  attempt=$((attempt + 1))
  sleep "${CR_POST_RETRY_DELAY:-5}"
done
cr_out posted true
echo "posted ${event} review with $(jq '.comments | length' "$dir/payload.json") inline comment(s)"

state=success
[[ "$verdict" == "request_changes" ]] && state=failure
jq -n --arg s "$state" --arg d "claude-review round ${CR_ROUND}: ${verdict}" \
  '{state: $s, context: "claude-review", description: $d}' >"$dir/status.json"
cr_post "repos/${CR_REPO}/statuses/${CR_HEAD_SHA}" "$dir/status.json" >/dev/null ||
  echo "::warning::claude-review: the review was posted but the status was not"
