#!/usr/bin/env bash
# Collects everything the model may read into a fresh scratch directory (never a checkout of the
# PR head), using the reviewer token. All of it is untrusted input to the model.
#
# Env: CR_FORGE (github|gitea), CR_SERVER, CR_REPO, CR_PR, CR_TOKEN, CR_REVIEWER (login of the
#   reviewer identity: only its reviews carry a trusted marker), CR_MAX_ROUNDS, CR_MAX_DIFF_BYTES.
# Writes in $CR_DIR (a new mktemp dir when unset): pr.json (title, body, head/base), diff.patch (the
#   full PR diff), delta.patch (what changed since the last reviewed sha; empty on round 1),
#   prior.md (earlier findings), diffmap.json (see claude-review-diffmap.sh).
# Outputs (GITHUB_OUTPUT): proceed (true|false), dir, head-sha, round.
# Stops with proceed=false when the round cap is reached or the head was already reviewed.
set -euo pipefail
# shellcheck source=scripts/claude-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/claude-review-lib.sh"
here=$(dirname "${BASH_SOURCE[0]}")

: "${CR_FORGE:?}" "${CR_REPO:?}" "${CR_PR:?}" "${CR_TOKEN:?}" "${CR_REVIEWER:?CR_REVIEWER (the reviewer login) is required}"
max_rounds=${CR_MAX_ROUNDS:-3}
max_bytes=${CR_MAX_DIFF_BYTES:-300000}
dir=${CR_DIR:-$(mktemp -d)}
mkdir -p "$dir"
cr_out dir "$dir"

pr=$(cr_get "repos/${CR_REPO}/pulls/${CR_PR}")
head_sha=$(jq -r '.head.sha // empty' <<<"$pr")
[[ "$head_sha" =~ ^[0-9a-f]{7,64}$ ]] || { echo "::error::claude-review: no head sha for PR ${CR_PR}" >&2; exit 1; }
jq '{title, body: (.body // ""), head: .head.sha, base: .base.ref, author: .user.login}' <<<"$pr" >"$dir/pr.json"
cr_out head-sha "$head_sha"

# Prior reviews by the reviewer identity that carry our marker. Anyone else's text is ignored,
# so a PR author cannot forge a round number or a "last reviewed" sha.
reviews=$(cr_get_all "repos/${CR_REPO}/pulls/${CR_PR}/reviews")
last=$(jq -c --arg r "${CR_REVIEWER,,}" '
  [.[] | select((.user.login // "" | ascii_downcase) == $r)
       | (.body // "") as $b
       | ($b | capture("<!-- claude-review sha=(?<sha>[0-9a-f]+) round=(?<round>[0-9]+) -->\\s*$")? // empty)
       | {sha, round: (.round | tonumber)}
       ] | max_by(.round) // empty' <<<"$reviews" || true)
last_ids=$(jq -r --arg r "${CR_REVIEWER,,}" '
  .[] | select((.user.login // "" | ascii_downcase) == $r)
      | select((.body // "") | test("<!-- claude-review sha=[0-9a-f]+ round=[0-9]+ -->\\s*$")) | .id' <<<"$reviews")

prev_sha=""
prev_round=0
if [[ -n "$last" ]]; then
  prev_sha=$(jq -r .sha <<<"$last")
  prev_round=$(jq -r .round <<<"$last")
fi
round=$((prev_round + 1))
cr_out round "$round"

if ((round > max_rounds)); then
  echo "::notice::claude-review skipped: round ${round} is past the cap of ${max_rounds}"
  cr_out proceed false
  exit 0
fi
if [[ -n "$prev_sha" && "$head_sha" == "$prev_sha"* ]]; then
  echo "::notice::claude-review skipped: ${head_sha} was already reviewed"
  cr_out proceed false
  exit 0
fi

cr_pr_diff >"$dir/diff.patch"
if (($(wc -c <"$dir/diff.patch") > max_bytes)); then
  echo "::error::claude-review: the diff is larger than ${max_bytes} bytes; refusing to spend on it" >&2
  exit 1
fi
bash "$here/claude-review-diffmap.sh" <"$dir/diff.patch" >"$dir/diffmap.json"

# Delta since the last reviewed sha: the diffs of the PR commits after it. A rewritten history
# (the sha is no longer in the PR) falls back to the full diff.
: >"$dir/delta.patch"
if [[ -n "$prev_sha" ]]; then
  commits=$(cr_get_all "repos/${CR_REPO}/pulls/${CR_PR}/commits" | jq -r '.[].sha')
  # GitHub lists a PR's commits oldest first, Gitea (git log) newest first.
  [[ "$CR_FORGE" == gitea ]] && commits=$(tac <<<"$commits")
  if grep -q "^${prev_sha}" <<<"$commits"; then
    after=$(awk -v p="$prev_sha" 'f{print} index($0,p)==1{f=1}' <<<"$commits")
    for c in $after; do cr_commit_diff "$c" >>"$dir/delta.patch"; done
  else
    echo "::notice::claude-review: ${prev_sha} is not in the PR any more; reviewing the full diff"
    cp "$dir/diff.patch" "$dir/delta.patch"
  fi
fi

: >"$dir/prior.md"
for id in $last_ids; do
  {
    jq -r --arg id "$id" '.[] | select((.id|tostring) == $id) | "## Review \(.id) (\(.state))\n\(.body // "")\n"' <<<"$reviews"
    cr_get "repos/${CR_REPO}/pulls/${CR_PR}/reviews/${id}/comments" |
      jq -r '.[] | "- \(.path):\(.line // .position // .original_position // "?") \(.body)"'
  } >>"$dir/prior.md"
done
cr_out proceed true
echo "fetched PR ${CR_PR} at ${head_sha}, round ${round}$([[ -n "$prev_sha" ]] && echo ", delta since ${prev_sha}")"
