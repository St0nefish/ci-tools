#!/usr/bin/env bash
# Unit tests for scripts/merge-gate.sh (and merge-gate-decide.jq): the class decision for all four
# author classes, stale / dismissed / wrong-reviewer approvals, missing or failing checks, and
# missing inputs, against GitHub-shaped and Gitea-shaped payloads served by a curl stub.
# No network, no forge. Run: bash tests/merge-gate/run.sh
# Every case gets its own mktemp -d directory; only the EXIT trap removes the top one.
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
G=$root/scripts/merge-gate.sh
stub=$root/tests/claude-review/stub
tmp=$(mktemp -d)
trap 'rm -rf -- "${tmp:?}"' EXIT
fails=0
count=0

ok() { # ok <name> <command...>
  local name=$1
  shift
  count=$((count + 1))
  "$@" >"$tmp/last.out" 2>&1 || { fails=$((fails + 1)); echo "FAIL: $name"; sed 's/^/    /' "$tmp/last.out" | head -20; }
}
no() { # no <name> <command...>: passes when the command fails
  local name=$1
  shift
  count=$((count + 1))
  if "$@" >"$tmp/last.out" 2>&1; then fails=$((fails + 1)); echo "FAIL (expected failure): $name"; sed 's/^/    /' "$tmp/last.out" | head -20; fi
}

SHA=1111111111111111111111111111111111111111
OLD=2222222222222222222222222222222222222222
R=repos/o/r
P=GET-repos_o_r
empty=$tmp/empty
mkdir -p "$empty/log"

# rev <id> <login> <STATE> <commit> [extra jq object]: a review, GitHub or Gitea shaped by $FORGE
rev() {
  local extra=${5:-'{}'}
  jq -nc --argjson id "$1" --arg l "$2" --arg s "$3" --arg c "$4" --arg f "$FORGE" --argjson x "$extra" '
    {id: $id, user: {login: $l}, commit_id: $c, state: $s}
    | if $f == "gitea" then . + {stale: false, dismissed: false, official: true} else . end
    | . + $x'
}
ap() { rev "$1" "$2" APPROVED "${3:-$SHA}" "${4:-}"; }
chg() { rev "$1" "$2" "$([[ $FORGE == gitea ]] && echo REQUEST_CHANGES || echo CHANGES_REQUESTED)" "$SHA"; }

# setup <forge> <author> <reviews-json> <check words...>: a stub dir in $d for PR 7 (PR_STATE
# overrides "open"). A check word is name=state: a check run on GitHub, a status on Gitea;
# ctx:name=state is a status on either.
setup() {
  FORGE=$1
  local author=$2 reviews=$3 w name st i=0 runs='[]' stats='[]'
  shift 3
  d=$(mktemp -d -p "$tmp")
  mkdir -p "$d/log"
  jq -nc --arg a "$author" --arg s "$SHA" --arg st "${PR_STATE:-open}" '{number: 7, state: $st, user: {login: $a}, head: {sha: $s}}' >"$d/${P}_pulls_7"
  printf '%s' "$reviews" >"$d/${P}_pulls_7_reviews"
  for w in "$@"; do
    i=$((i + 1))
    name=${w%=*}
    st=${w#*=}
    if [[ "$FORGE" == github && "$name" != ctx:* ]]; then
      case $st in
        success | failure | neutral | skipped) runs=$(jq -c --arg n "$name" --arg c "$st" --argjson i "$i" '. + [{id:$i,name:$n,status:"completed",conclusion:$c}]' <<<"$runs") ;;
        *) runs=$(jq -c --arg n "$name" --arg s "$st" --argjson i "$i" '. + [{id:$i,name:$n,status:$s,conclusion:null}]' <<<"$runs") ;;
      esac
    else
      name=${name#ctx:}
      if [[ "$FORGE" == gitea ]]; then
        stats=$(jq -c --arg n "$name" --arg s "$st" --argjson i "$i" '. + [{id:$i,context:$n,status:$s}]' <<<"$stats")
      else
        stats=$(jq -c --arg n "$name" --arg s "$st" --argjson i "$i" '. + [{id:$i,context:$n,state:$s}]' <<<"$stats")
      fi
    fi
  done
  jq -nc --argjson r "$runs" '{total_count: ($r|length), check_runs: $r}' >"$d/${P}_commits_${SHA}_check-runs"
  jq -nc --argjson s "$stats" '{total_count: ($s|length), statuses: $s}' >"$d/${P}_commits_${SHA}_status"
}
# gate [VAR=value...]: runs the script against $d with the stub curl; outputs land in $out
gate() {
  out=$d/out
  : >"$out"
  env -i PATH="$stub:$PATH" STUB_DIR="$d" STUB_LOG="$d/log" GITHUB_OUTPUT="$out" \
    CR_FORGE="$FORGE" CR_API=http://stub/api CR_REPO=o/r CR_TOKEN=tok CR_PR=7 \
    MG_OWNERS="Stonefish" MG_REVIEWERS="claude-reviewer" MG_BOTS="hermes-bot" MG_AUTOMATION="homelab-ci" \
    MG_REQUIRED="build,test" "$@" bash "$G"
}
state_is() { gate "${@:2}" && grep -qx "state=$1" "$out"; }
posted() { # posted <state>: exactly one status post, with that state and context, on the head SHA
  local p
  p=$(find "$d/log" -name 'post-*.json')
  [[ -n "$p" && "$(wc -l <<<"$p")" -eq 1 ]] && jq -e --arg s "$1" '.state == $s and .context == "merge-gate"' "$p" >/dev/null &&
    grep -q "^POST ${R}/statuses/${SHA} " "$d"/log/req-*
}
nopost() { [[ -z "$(find "$d/log" -name 'post-*.json')" ]]; }
class_is() { grep -qx "class=$1" "$out"; }

green=(build=success test=success)
none='[]'
for forge in github gitea; do
  echo "== $forge payloads"
  FORGE=$forge

  # --- owner class
  setup $forge Stonefish "$none" "${green[@]}"
  ok "$forge owner: green CI alone succeeds" state_is success
  ok "$forge owner: the status is posted on the head SHA" posted success
  setup $forge stonefish "$none" build=success test=failure
  ok "$forge owner: failing CI fails" state_is failure
  ok "$forge owner: failure is posted" posted failure
  setup $forge stonefish "$none" build=success
  ok "$forge owner: a missing required check is pending" state_is pending
  ok "$forge owner: pending is posted" posted pending
  setup $forge stonefish "$none" build=success test=pending
  ok "$forge owner: a running check is pending" state_is pending
  setup $forge stonefish "$none" build=success test=skipped
  ok "$forge owner: a skipped check counts as green" state_is success
  setup $forge stonefish "$none" build=success test=neutral
  ok "$forge owner: a neutral check counts as green" state_is success
  setup $forge stonefish "$none" build=success test=success extra=failure
  ok "$forge owner: a failing check that is not required is ignored" state_is success

  # --- automation class
  setup $forge homelab-ci "$none" "${green[@]}"
  ok "$forge automation: green CI alone succeeds" state_is success
  setup $forge homelab-ci "$none" build=success test=failure
  ok "$forge automation: failing CI fails" state_is failure

  # --- bot class
  setup $forge hermes-bot "$none" "${green[@]}"
  ok "$forge bot: no approval is pending" state_is pending
  ok "$forge bot: pending is posted, not success" posted pending
  setup $forge hermes-bot "[$(ap 1 claude-reviewer)]" "${green[@]}"
  ok "$forge bot: the reviewer's approval on the head succeeds" state_is success
  setup $forge hermes-bot "[$(ap 1 Stonefish)]" "${green[@]}"
  ok "$forge bot: the owner's approval on the head succeeds" state_is success
  setup $forge hermes-bot "[$(ap 1 claude-reviewer)]" build=success test=failure
  ok "$forge bot: approved but failing CI fails" state_is failure
  setup $forge hermes-bot "[$(ap 1 claude-reviewer)]" build=success
  ok "$forge bot: approved but a missing check is pending" state_is pending
  setup $forge hermes-bot "[$(ap 1 claude-reviewer "$OLD")]" "${green[@]}"
  ok "$forge bot: an approval pinned to an older SHA is stale and pending" state_is pending
  setup $forge hermes-bot "[$(ap 1 mallory)]" "${green[@]}"
  ok "$forge bot: an approval from an unlisted login does not count" state_is pending
  setup $forge hermes-bot "[$(ap 1 hermes-bot)]" "${green[@]}"
  ok "$forge bot: the author approving itself does not count" state_is pending
  setup $forge hermes-bot "[$(rev 1 claude-reviewer COMMENTED "$SHA")]" "${green[@]}"
  ok "$forge bot: a comment-only review is not an approval" state_is pending
  setup $forge hermes-bot "[$(ap 1 claude-reviewer),$(chg 2 claude-reviewer)]" "${green[@]}"
  ok "$forge bot: a later request-changes by the reviewer withdraws its approval" state_is pending
  setup $forge hermes-bot "[$(ap 1 claude-reviewer),$(chg 2 Stonefish)]" "${green[@]}"
  ok "$forge bot: the owner requesting changes blocks despite a reviewer approval" state_is failure
  setup $forge hermes-bot "[$(chg 1 claude-reviewer),$(ap 2 Stonefish)]" "${green[@]}"
  ok "$forge bot: the owner's approval wins over a reviewer's request-changes" state_is success
  if [[ $forge == gitea ]]; then
    setup $forge hermes-bot "[$(ap 1 claude-reviewer "$SHA" '{"dismissed":true}')]" "${green[@]}"
    ok "gitea bot: a dismissed approval does not count" state_is pending
    setup $forge hermes-bot "[$(ap 1 claude-reviewer "$SHA" '{"stale":true}')]" "${green[@]}"
    ok "gitea bot: an approval flagged stale does not count" state_is pending
  else
    setup $forge hermes-bot "[$(rev 1 claude-reviewer DISMISSED "$SHA")]" "${green[@]}"
    ok "github bot: a dismissed approval does not count" state_is pending
  fi

  setup $forge hermes-bot "[$(ap 1 claude-reviewer),$(rev 2 claude-reviewer DISMISSED "$SHA" '{"dismissed":true}')]" "${green[@]}"
  ok "$forge bot: dismissing the latest review does not bring an earlier approval back" state_is pending
  setup $forge mallory "[$(ap 1 Stonefish),$(ap 2 Stonefish "$SHA" '{"dismissed":true}')]" "${green[@]}"
  ok "$forge other: a dismissed latest approval does not revive the earlier one" state_is pending
  setup $forge hermes-bot "[{\"id\":1,\"user\":null,\"state\":\"REQUEST_REVIEW\",\"commit_id\":\"$SHA\"},$(ap 2 claude-reviewer)]" "${green[@]}"
  ok "$forge bot: a review with no user (team request) is ignored, not a crash" state_is success

  # --- other class
  setup $forge mallory "$none" "${green[@]}"
  ok "$forge other: green CI alone is pending" state_is pending
  setup $forge mallory "[$(ap 1 claude-reviewer)]" "${green[@]}"
  ok "$forge other: the reviewer's approval is not enough" state_is pending
  setup $forge mallory "[$(ap 1 Stonefish)]" "${green[@]}"
  ok "$forge other: the owner's approval on the head succeeds" state_is success
  ok "$forge other: the class is reported" class_is other
  setup $forge mallory "[$(ap 1 stonefish "$OLD")]" "${green[@]}"
  ok "$forge other: the owner's approval on an older SHA is stale" state_is pending
  setup $forge mallory "[$(ap 1 Stonefish)]" build=success test=failure
  ok "$forge other: approved but failing CI fails" state_is failure
  setup $forge hermes-bot "[$(ap 1 claude-reviewer)]" "${green[@]}"
  ok "$forge other: with bot-logins none, the bot is an ordinary author" state_is pending MG_BOTS=none

  # --- logins compare case-insensitively
  setup $forge HERMES-BOT "[$(ap 1 Claude-Reviewer)]" "${green[@]}"
  ok "$forge class: logins compare case-insensitively" state_is success

  # --- inputs fail closed (nothing posted)
  setup $forge stonefish "$none" "${green[@]}"
  no "$forge inputs: empty owner-logins fails" gate MG_OWNERS=""
  ok "$forge inputs: nothing posted on a config error" nopost
  no "$forge inputs: owner-logins none fails" gate MG_OWNERS=none
  no "$forge inputs: empty reviewer-logins fails" gate MG_REVIEWERS=""
  no "$forge inputs: empty bot-logins fails" gate MG_BOTS=""
  no "$forge inputs: empty automation-logins fails" gate MG_AUTOMATION=""
  no "$forge inputs: empty required-checks fails" gate MG_REQUIRED=""
  no "$forge inputs: the gate cannot require itself" gate MG_REQUIRED="build,merge-gate"
  no "$forge inputs: a login in two lists fails" gate MG_BOTS=stonefish
  no "$forge inputs: no PR number fails" gate CR_PR=""
  no "$forge inputs: no token fails" gate CR_TOKEN=""
  ok "$forge inputs: none is an explicit empty list" state_is success MG_REVIEWERS=none MG_BOTS=none MG_AUTOMATION=none
  ok "$forge inputs: logins may be comma or space separated" state_is success MG_OWNERS="x, stonefish y"
  no "$forge api: an unreadable PR fails closed" gate STUB_DIR="$empty" STUB_LOG="$empty/log"
  ok "$forge api: and posts nothing" test -z "$(find "$empty/log" -name 'post-*.json')"

  # --- not open
  PR_STATE=closed setup $forge stonefish "$none" "${green[@]}"
  ok "$forge pr: a closed PR is skipped" state_is skipped
  ok "$forge pr: a closed PR gets no status" nopost

  # --- dry run
  setup $forge stonefish "$none" "${green[@]}"
  ok "$forge dry-run: decides" state_is success MG_DRY_RUN=true
  ok "$forge dry-run: posts nothing" nopost
done

echo "== forge specifics"
setup github stonefish '[]' build=success ctx:test=success
ok "github: a required name may be a commit status" state_is success
setup github stonefish '[]' build=success test=failure ctx:test=success
ok "github: a failing check run is not hidden by a green status of the same name" state_is failure
setup gitea stonefish '[]' "CI / build (pull_request)=success" "CI / test (pull_request)=success"
ok "gitea: status contexts match by exact name" state_is success MG_REQUIRED="CI / build (pull_request),CI / test (pull_request)"
ok "gitea: a context with a different suffix does not match" state_is pending MG_REQUIRED="CI / build (push),CI / test (pull_request)"
setup gitea stonefish '[]' build=success test=error
ok "gitea: an error status fails" state_is failure
setup gitea stonefish '[]' build=success test=warning
ok "gitea: a warning status fails closed" state_is failure

echo "== workflow_run: PR found by head SHA"
for forge in github gitea; do
  setup $forge stonefish '[]' build=success test=success
  jq -nc --arg s "$SHA" '[{number: 3, head: {sha: "ffffffffffffffffffffffffffffffffffffffff"}}, {number: 7, head: {sha: $s}}]' >"$d/GET-repos_o_r_pulls"
  ok "$forge workflow_run: the open PR with that head is gated" state_is success CR_PR="" CR_HEAD_SHA="$SHA"
  ok "$forge workflow_run: and its status is posted on that SHA" posted success
  setup $forge stonefish '[]' build=success test=success
  jq -nc '[{number: 3, head: {sha: "ffffffffffffffffffffffffffffffffffffffff"}}]' >"$d/GET-repos_o_r_pulls"
  ok "$forge workflow_run: a push with no open PR is skipped, not an error" state_is skipped CR_PR="" CR_HEAD_SHA="$SHA"
  ok "$forge workflow_run: and posts nothing" nopost
  no "$forge workflow_run: no PR number and no head SHA fails" gate CR_PR="" CR_HEAD_SHA=""
  setup $forge stonefish '[]' build=success test=success
  jq -nc --arg s "$SHA" '[{number: 7, head: {sha: $s}}, {number: 7, head: {sha: $s}}]' >"$d/GET-repos_o_r_pulls"
  ok "$forge workflow_run: two PRs on one head are both gated" state_is success CR_PR="" CR_HEAD_SHA="$SHA"
done

echo "== sweep and idempotent posting"
for forge in github gitea; do
  mkpulls() { jq -nc --arg s "$SHA" '[{number: 7, head: {sha: $s}}]' >"$d/GET-repos_o_r_pulls"; }
  setup $forge stonefish '[]' build=success test=success
  mkpulls
  ok "$forge sweep: gates every open PR with no PR number" state_is swept CR_PR="" MG_SWEEP=true
  ok "$forge sweep: and posts each verdict" posted success
  setup $forge stonefish '[]' build=success test=success
  mkpulls
  ok "$forge sweep: auto sweeps on a schedule event" state_is swept CR_PR="" CR_EVENT=schedule
  ok "$forge sweep: and posts the verdict" posted success
  setup $forge stonefish '[]' build=success test=success
  ok "$forge sweep: auto on another event gates the one PR" state_is success CR_EVENT=pull_request
  setup $forge stonefish '[]' build=success test=success
  echo '[]' >"$d/GET-repos_o_r_pulls"
  ok "$forge sweep: an empty repo list is a clean no-op" state_is swept CR_PR="" MG_SWEEP=true
  setup $forge hermes-bot "[$(ap 1 claude-reviewer "$SHA" '{"dismissed":true}')]" "${green[@]}"
  mkpulls
  ok "$forge sweep: a dismissed approval turns the gate pending" state_is swept CR_PR="" MG_SWEEP=true
  ok "$forge sweep: pending is posted" posted pending
  # idempotence: a status with the same state and description is not posted again
  setup $forge stonefish '[]' build=success test=success
  jq -nc --arg s "$SHA" '{total_count: 3, statuses: [{id: 1, context: "build", state: "success", status: "success"}, {id: 2, context: "test", state: "success", status: "success"}, {id: 3, context: "merge-gate", state: "success", status: "success", description: "owner PR: policy met"}]}' >"$d/${P}_commits_${SHA}_status"
  [[ $forge == github ]] && jq -nc '{total_count: 0, check_runs: []}' >"$d/${P}_commits_${SHA}_check-runs"
  ok "$forge post: an unchanged verdict is not re-posted" state_is success
  ok "$forge post: and nothing is sent" nopost
  jq -nc --arg s "$SHA" '{total_count: 3, statuses: [{id: 1, context: "build", state: "success", status: "success"}, {id: 2, context: "test", state: "success", status: "success"}, {id: 3, context: "merge-gate", state: "success", status: "success", description: "owner PR: policy met"}, {id: 4, context: "merge-gate", state: "pending", status: "pending", description: "waiting for x"}]}' >"$d/${P}_commits_${SHA}_status"
  ok "$forge post: the latest status decides, so a newer pending is overwritten" state_is success
  ok "$forge post: and the new verdict is sent" posted success
done

echo "${count} checks, ${fails} failed"
((fails == 0))
