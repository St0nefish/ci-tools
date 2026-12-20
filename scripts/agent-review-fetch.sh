#!/usr/bin/env bash
# Collects everything the model may read into a fresh scratch directory (never a checkout of the
# PR head), using the reviewer token. All of it is untrusted input to the model.
#
# Env: CR_FORGE (github|gitea|auto), CR_SERVER, CR_REPO, CR_PR, CR_TOKEN, CR_REVIEWER (login of the
#   reviewer identity: only its reviews and failure notices carry a trusted marker), CR_MAX_ROUNDS,
#   CR_MAX_DIFF_BYTES (also caps the delta), CR_MAX_DELTA_COMMITS (default 50), CR_REPO_GUIDANCE
#   (the repository guidance paths to try, see cr_guidance_paths; set but empty turns it off).
# Writes in $CR_DIR (a new mktemp dir when unset): pr.json (title, body, head/base), diff.patch (the
#   full PR diff), delta.patch (what changed since the last reviewed sha; empty on round 1 and
#   whenever no reliable delta exists: then prior.md, if any, goes with a full re-review),
#   prior.md (earlier findings), diffmap.json (see agent-review-diffmap.sh), and repo-guidance.md
#   when the repository has a guidance file.
# Repository guidance is read from the tip of the PR's BASE branch through the forge API, never from
#   the PR head: the PR author controls the head, so a PR that edits the guidance file does not
#   change its own review. The first path of CR_REPO_GUIDANCE that exists is used; none existing is
#   fine. A file over 8 KiB or not valid UTF-8 fails the run before any spend (fail closed).
# Outputs (GITHUB_OUTPUT, else CR_OUTPUT_FILE, else stdout): proceed (true|false), dir, head-sha, round,
#   and on failure fail-reason: a short fixed phrase naming the class of failure (the size cap, or a
#   forge API read that failed or was refused as truncated), for the failure notice's CR_REASON.
# Stops with proceed=false when the round cap is reached, the head was already reviewed, or the head
# moved while the diff was being fetched.
#
# Rounds count attempts, not only posted reviews: the round is one past the highest round among the
# reviewer's own marked reviews and its own marked failure notices
# (`<!-- claude-review-failed sha=<sha> round=<n> -->`, see agent-review-fail.sh), so a run that
# spent and then failed still counts toward the cap. Markers by anyone else are ignored.
set -euo pipefail
# shellcheck source=scripts/agent-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/agent-review-lib.sh"
here=$(dirname "${BASH_SOURCE[0]}")

: "${CR_REPO:?}" "${CR_PR:?}" "${CR_TOKEN:?}" "${CR_REVIEWER:?CR_REVIEWER (the reviewer login) is required}"
cr_resolve_forge
max_rounds=${CR_MAX_ROUNDS:-3}
max_bytes=${CR_MAX_DIFF_BYTES:-300000}
max_delta_commits=${CR_MAX_DELTA_COMMITS:-50}
[[ "$max_bytes" =~ ^[1-9][0-9]{0,9}$ ]] || { echo "::error::agent-review: max-diff-bytes must be a positive integer" >&2; exit 1; }
[[ "$max_rounds" =~ ^[0-9]{1,4}$ ]] || { echo "::error::agent-review: max-rounds must be a non-negative integer" >&2; exit 1; }
guidance_paths=$(cr_guidance_paths) || exit 1
dir=${CR_DIR:-$(mktemp -d)}
fail_reason="the forge API could not be read in full: a request failed, or a list was refused as truncated"
trap 'rc=$?; ((rc == 0)) || cr_out fail-reason "$fail_reason"' EXIT
mkdir -p "$dir"
cr_out dir "$dir"

pr=$(cr_get "repos/${CR_REPO}/pulls/${CR_PR}")
head_sha=$(jq -r '.head.sha // empty' <<<"$pr")
[[ "$head_sha" =~ ^[0-9a-f]{7,64}$ ]] || { echo "::error::agent-review: no head sha for PR ${CR_PR}" >&2; exit 1; }
jq '{title, body: (.body // ""), head: .head.sha, base: .base.ref, author: .user.login}' <<<"$pr" >"$dir/pr.json"
cr_out head-sha "$head_sha"

# Prior reviews by the reviewer identity that carry our marker. Anyone else's text is ignored,
# so a PR author cannot forge a round number or a "last reviewed" sha.
reviews=$(cr_get_all "repos/${CR_REPO}/pulls/${CR_PR}/reviews")
# Both marker prefixes count (CR_MARKER_READ: agent-review and the old claude-review).
review_re="<!-- ${CR_MARKER_READ} sha=(?<sha>[0-9a-f]+) round=(?<round>[0-9]+) -->\\s*\$"
last=$(jq -c --arg r "${CR_REVIEWER,,}" --arg re "$review_re" '
  [.[] | select((.user.login // "" | ascii_downcase) == $r)
       | (.body // "") as $b
       | ($b | capture($re)? // empty)
       | {sha, round: (.round | tonumber)}
       ] | max_by(.round) // empty' <<<"$reviews")
last_ids=$(jq -r --arg r "${CR_REVIEWER,,}" --arg re "$review_re" '
  .[] | select((.user.login // "" | ascii_downcase) == $r)
      | select((.body // "") | test($re)) | .id' <<<"$reviews")

# The reviewer's failure notices: comments on the PR, with the round that failed.
comments=$(cr_get_all "repos/${CR_REPO}/issues/${CR_PR}/comments")
failed_re="<!-- ${CR_MARKER_READ}-failed sha=(?<sha>[0-9a-f]+) round=(?<round>[0-9]+) -->\\s*\$"
failed_round=$(jq -r --arg r "${CR_REVIEWER,,}" --arg re "$failed_re" '
  [.[] | select((.user.login // "" | ascii_downcase) == $r)
       | (.body // "")
       | (capture($re)? // empty)
       | (.round | tonumber)] | max // 0' <<<"$comments")

prev_sha=""
prev_round=0
if [[ -n "$last" ]]; then
  prev_sha=$(jq -r .sha <<<"$last")
  prev_round=$(jq -r .round <<<"$last")
fi
((failed_round > prev_round)) && prev_round=$failed_round
round=$((prev_round + 1))
cr_out round "$round"

if ((round > max_rounds)); then
  echo "::notice::agent-review skipped: round ${round} is past the cap of ${max_rounds} (failed attempts count)"
  cr_out proceed false
  exit 0
fi
if [[ -n "$prev_sha" && "$head_sha" == "$prev_sha"* ]]; then
  echo "::notice::agent-review skipped: ${head_sha} was already reviewed"
  cr_out proceed false
  exit 0
fi

# The diff is read between two reads of the head: if a push lands meanwhile, the diff may belong to
# the new head while the review would be pinned to the old one (bad positions: GitHub 422, Gitea 500
# and a dangling PENDING review), so stop before spending anything.
cr_pr_diff >"$dir/diff.patch"
head_after=$(cr_get "repos/${CR_REPO}/pulls/${CR_PR}" | jq -r '.head.sha // empty')
if [[ "$head_after" != "$head_sha" ]]; then
  echo "::notice::agent-review skipped: the head moved from ${head_sha} to ${head_after:-?} while fetching; label again to review the new head"
  cr_out proceed false
  exit 0
fi
if (($(wc -c <"$dir/diff.patch") > max_bytes)); then
  fail_reason="the diff is larger than ${max_bytes} bytes"
  echo "::error::agent-review: the diff is larger than ${max_bytes} bytes; refusing to spend on it" >&2
  exit 1
fi
bash "$here/agent-review-diffmap.sh" <"$dir/diff.patch" >"$dir/diffmap.json"

# Repository guidance: from the base branch tip, never the head (see the header).
base_ref=$(jq -r '.base' "$dir/pr.json")
rm -f "$dir/repo-guidance.md"
for gp in $guidance_paths; do
  grc=0
  cr_get_base_file "$gp" "$base_ref" "$dir/repo-guidance.raw" || grc=$?
  if ((grc == 3)); then
    rm -f "$dir/repo-guidance.raw"
    continue
  elif ((grc != 0)); then
    fail_reason="the repository guidance file could not be read from the base branch"
    exit 1
  fi
  if ! cr_guidance_text "$dir/repo-guidance.raw" >"$dir/repo-guidance.md"; then
    why=$(cat "$dir/repo-guidance.md")
    rm -f "$dir/repo-guidance.md" "$dir/repo-guidance.raw"
    fail_reason="the repository guidance file ${gp} on ${base_ref} is refused: ${why}"
    echo "::error::agent-review: ${fail_reason}" >&2
    exit 1
  fi
  rm -f "$dir/repo-guidance.raw"
  echo "agent-review: repository guidance from ${gp} on ${base_ref} ($(wc -c <"$dir/repo-guidance.md") bytes)"
  break
done

# Delta since the last reviewed sha: the per-commit diffs of the PR commits after it (merge commits
# skipped: their diff would be the base branch's unrelated changes). It is a concatenation, not a net
# diff: a later commit can revert an earlier one. No delta (rewritten history, too many commits,
# too large) leaves delta.patch empty and the model reviews the full diff with the prior findings.
: >"$dir/delta.patch"
if [[ -n "$prev_sha" ]]; then
  commits=$(cr_get_all "repos/${CR_REPO}/pulls/${CR_PR}/commits")
  # GitHub lists a PR's commits oldest first, Gitea (git log) newest first.
  [[ "$CR_FORGE" == gitea ]] && commits=$(jq -c 'reverse' <<<"$commits")
  shas=$(jq -r '.[] | "\(.sha) \(((.parents // []) | length) > 1)"' <<<"$commits")
  if grep -q "^${prev_sha}" <<<"$shas"; then
    after=$(awk -v p="$prev_sha" 'f && $2 == "false" {print $1} index($1,p)==1{f=1}' <<<"$shas")
    n_after=$(grep -c . <<<"$after" || true)
    if ((n_after > max_delta_commits)); then
      echo "::notice::agent-review: ${n_after} commits since ${prev_sha}, more than ${max_delta_commits}; reviewing the full diff"
    else
      for c in $after; do cr_commit_diff "$c" >>"$dir/delta.patch"; done
      if (($(wc -c <"$dir/delta.patch") > max_bytes)); then
        echo "::notice::agent-review: the delta is larger than ${max_bytes} bytes; reviewing the full diff"
        : >"$dir/delta.patch"
      fi
    fi
  else
    echo "::notice::agent-review: ${prev_sha} is not in the PR any more; reviewing the full diff"
  fi
fi

: >"$dir/prior.md"
for id in $last_ids; do
  {
    jq -r --arg id "$id" '.[] | select((.id|tostring) == $id) | "## Review \(.id) (\(.state))\n\(.body // "")\n"' <<<"$reviews"
    cr_get_all "repos/${CR_REPO}/pulls/${CR_PR}/reviews/${id}/comments" |
      jq -r '.[] | "- \(.path):\(.line // .position // .original_position // "?") \(.body)"'
  } >>"$dir/prior.md"
done
cr_out proceed true
echo "fetched PR ${CR_PR} at ${head_sha}, round ${round}$([[ -n "$prev_sha" ]] && echo ", last review at ${prev_sha}")$([[ -s "$dir/delta.patch" ]] && echo ", with a delta")"
