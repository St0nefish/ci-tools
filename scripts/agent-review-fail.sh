#!/usr/bin/env bash
# Posts a failure notice on the PR (a comment by the reviewer identity) when a review run failed, so
# the failure is visible on the PR and, when the run had spent, counts toward the round cap.
#
# Env: CR_FORGE, CR_SERVER, CR_REPO, CR_PR, CR_TOKEN, CR_REASON (a short fixed phrase from the caller,
#   never model or PR text; newlines and markup are stripped), CR_COUNTED (true when the run spent:
#   the model or the post step failed; false for failures before any spend, e.g. an oversized diff),
#   CR_ROUND and CR_HEAD_SHA (needed for the marker), CR_RUN_URL (optional link to the run's log).
# A counted notice ends in `<!-- <prefix>-failed sha=<head> round=<n> -->` (CR_MARKER_PREFIX, see the lib). agent-review-fetch.sh
# counts those markers (from the reviewer's own comments only) like posted reviews, so a PR whose
# runs keep failing still reaches max-rounds. The stateless record is the comment itself: no
# database, and a rerun on a fresh runner sees it. Posting it needs the reviewer token to be able to
# comment on the PR. If that fails the script exits 1 and the failed run goes uncounted.
set -euo pipefail
# shellcheck source=scripts/agent-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/agent-review-lib.sh"

: "${CR_REPO:?}" "${CR_PR:?}" "${CR_TOKEN:?}"
cr_resolve_forge
prefix=$(cr_marker_prefix)
reason=$(tr -d '\r' <<<"${CR_REASON:-the review run failed}" | tr '\n<>`[]()!@' ' ' | cut -c1-200)
counted=${CR_COUNTED:-false}

body="**${prefix} could not review this pull request:** ${reason}."
if [[ "$counted" == true ]]; then
  : "${CR_ROUND:?CR_ROUND is required for a counted failure}" "${CR_HEAD_SHA:?CR_HEAD_SHA is required for a counted failure}"
  [[ "$CR_ROUND" =~ ^[0-9]+$ && "$CR_HEAD_SHA" =~ ^[0-9a-f]{7,64}$ ]] || { echo "::error::agent-review: bad round or sha" >&2; exit 1; }
  body+=" This attempt counts as round ${CR_ROUND} toward the round cap."
fi
[[ -z "${CR_RUN_URL:-}" ]] || body+=" Log: ${CR_RUN_URL}"
if [[ "$counted" == true ]]; then
  body+=$'\n\n'"<!-- ${prefix}-failed sha=${CR_HEAD_SHA} round=${CR_ROUND} -->"
fi

tmp=$(mktemp)
trap 'rm -f -- "$tmp"' EXIT
jq -n --arg b "$body" '{body: $b}' >"$tmp"
cr_post "repos/${CR_REPO}/issues/${CR_PR}/comments" "$tmp" >/dev/null
echo "posted a failure notice on PR ${CR_PR}$([[ "$counted" == true ]] && echo " (counted as round ${CR_ROUND})")"
