#!/usr/bin/env bash
# merge-gate: computes the merge policy for one PR head SHA and posts it as a commit status.
# Fails closed: bad configuration, unreadable API data or an unknown author never yields success,
# and a non-zero exit leaves the required status missing, which blocks the merge.
#
# Env: CR_FORGE (github|gitea|auto), CR_API, CR_SERVER, CR_REPO, CR_TOKEN (read PRs, checks and
#      statuses; write statuses), CR_PR (PR number), MG_OWNERS, MG_REVIEWERS, MG_BOTS, MG_AUTOMATION
#      (whitespace/comma separated logins; the word `none` means no logins),
#      MG_REQUIRED (exact names of the checks that must be green), MG_CONTEXT (status name),
#      MG_DRY_RUN (true: decide, post nothing), MG_SWEEP (true: gate every open PR; auto: only when
#      CR_EVENT is `schedule`; anything else: one PR), CR_EVENT (the event name).
# Outputs (GITHUB_OUTPUT, else CR_OUTPUT_FILE, else stdout): state, class, sha, description.
# Runs outside Actions too: set CR_FORGE (github|gitea) explicitly there.
# Scope: the class comes from the PR author alone. Who pushed the head commit is not looked at (see
# the README: use it only where nobody else has write access).
set -euo pipefail
# shellcheck source=scripts/claude-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/claude-review-lib.sh"
here=$(dirname "${BASH_SOURCE[0]}")

fail() { echo "::error::merge-gate: $1" >&2; exit 1; }

cr_resolve_forge || exit 1
forge=$CR_FORGE

context=${MG_CONTEXT:-merge-gate}
[[ -n "${CR_TOKEN:-}" && -n "${CR_REPO:-}" ]] || fail "token and repository are required"
sweep=${MG_SWEEP:-auto}
[[ "$sweep" != auto ]] || { [[ "${CR_EVENT:-}" == schedule ]] && sweep=true || sweep=false; }
if [[ "$sweep" == true ]]; then
  # Sweep: recompute every open PR on its current head, so approvals, dismissals and stale successes
  # are caught on a timer when no event fires. One PR failing does not stop the others.
  # Plain assignments, not mapfile < <(...): a failure inside a process substitution does not trip
  # set -e, so a failed API call would read as "no open PRs" and the sweep would pass green.
  list=$(cr_get_all "repos/${CR_REPO}/pulls?state=open") || fail "cannot list the open pull requests"
  numbers=$(jq -r '.[].number' <<<"$list") || fail "unreadable pull request list"
  prs=()
  [[ -z "$numbers" ]] || mapfile -t prs <<<"$numbers"
  echo "merge-gate: sweep over ${#prs[@]} open pull request(s)"
  rc=0
  for n in "${prs[@]}"; do CR_PR=$n MG_SWEEP=false bash "${BASH_SOURCE[0]}" || rc=1; done
  cr_out state swept
  exit "$rc"
fi
if ! [[ "${CR_PR:-}" =~ ^[0-9]+$ ]]; then
  # A workflow_run event names no PR on Gitea (and none for fork PRs on GitHub), only the head SHA
  # of the run that finished: gate every open PR whose head is that SHA. A push to the default
  # branch matches no PR and is not an error.
  [[ "${CR_HEAD_SHA:-}" =~ ^[0-9a-f]{7,64}$ ]] || fail "no pull request number in this event (pr-number)"
  list=$(cr_get_all "repos/${CR_REPO}/pulls?state=open") || fail "cannot list the open pull requests"
  numbers=$(jq -r --arg s "$CR_HEAD_SHA" '.[] | select(.head.sha == $s) | .number' <<<"$list") || fail "unreadable pull request list"
  prs=()
  [[ -z "$numbers" ]] || mapfile -t prs <<<"$numbers"
  if ((${#prs[@]} == 0)); then
    echo "merge-gate: no open pull request has head ${CR_HEAD_SHA:0:7}: nothing to do"
    cr_out state skipped
    exit 0
  fi
  rc=0
  for n in "${prs[@]}"; do CR_PR=$n MG_SWEEP=false bash "${BASH_SOURCE[0]}" || rc=1; done
  exit "$rc"
fi

# list <name> <value>: logins as a JSON array; empty is an error, `none` is an explicit empty list.
list() {
  local items
  mapfile -t items < <(cr_list "$2")
  ((${#items[@]} > 0)) || fail "$1 is required and must not be empty (write 'none' for no logins)"
  if [[ "${items[0]}" == none && ${#items[@]} -eq 1 ]]; then echo '[]'; else printf '%s\n' "${items[@]}" | jq -R . | jq -sc .; fi
}
owners=$(list owner-logins "${MG_OWNERS:-}")
reviewers=$(list reviewer-logins "${MG_REVIEWERS:-}")
bots=$(list bot-logins "${MG_BOTS:-}")
autos=$(list automation-logins "${MG_AUTOMATION:-}")
[[ "$owners" != '[]' ]] || fail "owner-logins must name at least one login"
mapfile -t req < <(tr ',' '\n' <<<"${MG_REQUIRED:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;/^$/d')
((${#req[@]} > 0)) || fail "required-checks is required and must not be empty"
required=$(printf '%s\n' "${req[@]}" | jq -R . | jq -sc .)
jq -e --arg c "$context" 'index($c) | not' <<<"$required" >/dev/null || fail "required-checks must not include the gate's own status '${context}'"
# A login in two lists would blur the classes: refuse.
jq -ne --argjson a "$owners" --argjson b "$reviewers" --argjson c "$bots" --argjson d "$autos" \
  '[$a[], $b[], $c[], $d[]] | (length == (unique | length))' >/dev/null || fail "a login appears in more than one of the owner, reviewer, bot and automation lists"

tmp=$(mktemp -d)
trap 'rm -rf -- "${tmp:?}"' EXIT

cr_get "repos/${CR_REPO}/pulls/${CR_PR}" >"$tmp/pr.json"
sha=$(jq -er '.head.sha' "$tmp/pr.json")
[[ "$sha" =~ ^[0-9a-f]{7,64}$ ]] || fail "unexpected head SHA '${sha}'"
cr_get_all "repos/${CR_REPO}/pulls/${CR_PR}/reviews" >"$tmp/reviews.json"

if [[ "$forge" == github ]]; then
  cr_get "repos/${CR_REPO}/commits/${sha}/check-runs?per_page=100" >"$tmp/runs.json"
  jq -e '(.total_count // 0) <= (.check_runs | length)' "$tmp/runs.json" >/dev/null || fail "more check runs than one page: refusing to guess"
else
  echo '{"check_runs":[]}' >"$tmp/runs.json"
fi
cr_get "repos/${CR_REPO}/commits/${sha}/status?per_page=100&limit=50" >"$tmp/status.json"
jq -e '(.total_count // 0) <= (.statuses | length)' "$tmp/status.json" >/dev/null || fail "more statuses than one page: refusing to guess"
jq -n --slurpfile r "$tmp/runs.json" --slurpfile s "$tmp/status.json" \
  '{check_runs: ($r[0].check_runs // []), statuses: ($s[0].statuses // [])}' >"$tmp/checks.json"

jq -n --slurpfile pr "$tmp/pr.json" --slurpfile rv "$tmp/reviews.json" --slurpfile ch "$tmp/checks.json" \
  --argjson owners "$owners" --argjson reviewers "$reviewers" --argjson bots "$bots" --argjson autos "$autos" \
  --argjson required "$required" -f "${here}/merge-gate-decide.jq" >"$tmp/decision.json"

state=$(jq -r '.state' "$tmp/decision.json")
class=$(jq -r '.class' "$tmp/decision.json")
desc=$(jq -r '.description[0:140]' "$tmp/decision.json")
echo "merge-gate: ${class} PR, head ${sha:0:7}: ${state}: ${desc}"
cr_out state "$state"
cr_out class "$class"
cr_out sha "$sha"
cr_out description "$desc"

[[ "$state" != skipped ]] || exit 0
if [[ "${MG_DRY_RUN:-false}" == true ]]; then
  echo "merge-gate: dry run, nothing posted"
  exit 0
fi
# Do not re-post a verdict the status already carries: a sweep would otherwise add one status a
# tick per PR.
if jq -e --arg c "$context" --arg s "$state" --arg d "$desc" \
  '[.statuses[] | select(.context == $c)] | sort_by(.id) | last | select(. != null and ((.state // .status) == $s) and ((.description // "") == $d))' \
  "$tmp/status.json" >/dev/null; then
  echo "merge-gate: '${context}' is already ${state} on ${sha:0:7}: not re-posted"
  exit 0
fi
jq -n --arg state "$state" --arg context "$context" --arg desc "$desc" \
  '{state: $state, context: $context, description: $desc}' >"$tmp/post.json"
cr_post "repos/${CR_REPO}/statuses/${sha}" "$tmp/post.json" >/dev/null
echo "merge-gate: posted '${context}' ${state} on ${sha:0:7}"
