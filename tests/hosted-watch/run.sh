#!/usr/bin/env bash
# shellcheck disable=SC2016 # the bash -c script is single-quoted on purpose
# Tests for scripts/hosted-watch.sh against canned API answers. No network, and no hosted run is
# ever started. Run: bash tests/hosted-watch/run.sh
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
S=$root/scripts/hosted-watch.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "${tmp:?}"' EXIT
fails=0 count=0

ok() { # ok <name> <command...>
  local name=$1
  shift
  count=$((count + 1))
  "$@" >"$tmp/last" 2>&1 || {
    fails=$((fails + 1))
    echo "FAIL: $name"
    sed 's/^/    /' "$tmp/last"
  }
}
no() {
  local name=$1
  shift
  ok "$name" not "$@"
}
not() { if "$@"; then return 1; fi; }

export HW_OWNER=o HW_NOW=1800000000 HW_TOKEN=token
SINCE=2027_01_14T08_00_00Z # HW_NOW - 24 h

put() { cat >"$F/$1.json"; } # put <slug>: the canned answer for one GET
runs() {                     # runs <repo> <in_progress ids> <queued ids> <created ids (completed)>
  local r=repos_o_$1_actions_runs_ s='_per_page_100_page_1'
  jq -n --arg i "$2" '{workflow_runs: [$i | splits(" +") | select(. != "") | {id: tonumber, run_attempt: 1, status: "in_progress"}]}' | put "${r}status_in_progress$s"
  jq -n --arg i "$3" '{workflow_runs: [$i | splits(" +") | select(. != "") | {id: tonumber, run_attempt: 1, status: "queued"}]}' | put "${r}status_queued$s"
  jq -n --arg i "$4" '{workflow_runs: [$i | splits(" +") | select(. != "") | {id: tonumber, run_attempt: 1, status: "completed"}]}' | put "${r}created__3E_3D$SINCE$s"
}
job() { # job <repo> <run id> <status> <label> [runner name] [runner group]
  jq -n --argjson run "$2" --arg st "$3" --arg l "$4" --arg rn "${5:-}" --arg rg "${6:-}" \
    '{jobs: [{id: ($run * 10), run_id: $run, name: "build", status: $st, labels: [$l], html_url: "https://example.test/\($run)",
      runner_name: $rn, runner_group_name: $rg}]}' | put "repos_o_$1_actions_runs_$2_jobs_filter_all_per_page_100_page_1"
}
repo_node() { # repo_node <name> <archived> <workflow text>
  jq -n --arg n "$1" --argjson a "$2" --arg t "$3" '{name: $n, isArchived: $a, ac: null,
    wf: {entries: [{path: ".github/workflows/ci.yml", object: {text: $t}}]}}'
}
graph() { # graph <node...>
  printf '%s\n' "$@" | jq -s '{data: {repositoryOwner: {repositories: {pageInfo: {hasNextPage: false, endCursor: null}, nodes: .}}}}' | put graphql
}
new() {
  F=$tmp/$1
  mkdir "$F"
  export HW_STATE=$F/state
}
run() { "$S" --fixture "$F" "$@" >"$F/out" 2>&1; }
calls() { grep -c "$1" "$F/calls.log"; }

SELF='jobs: {b: {runs-on: self-hosted}}'
HOSTED='jobs: {b: {runs-on: ubuntu-latest}}'

# The three decisions: queued hosted Linux -> cancel; hosted macOS -> ignore; self-hosted -> ignore.
new decide
graph "$(repo_node app false "$SELF")"
runs app "2 3" "1" ""
job app 1 queued ubuntu-latest
job app 2 in_progress macos-latest "GitHub Actions 7" "GitHub Actions"
job app 3 in_progress self-hosted gh-app-1 Default
ok "decide: exits 0" run
ok "decide: exactly one write besides the alert" [ "$(calls '^POST')" = 1 ]
ok "decide: the queued hosted Linux run is cancelled" grep -qx 'POST repos/o/app/actions/runs/1/cancel' "$F/calls.log"
ok "decide: alerted, with the outcome" grep -q 'app\*\* .run 1.*\*\*cancelled' "$F/calls.log"
no "decide: macOS and self-hosted are not mentioned" grep -qE 'run (2|3)\]' "$F/calls.log"

# A second pass over the same state is silent, though the run is still listed.
ok "again: exits 0" run
no "again: no second alert" grep -q ALERT "$F/calls.log"

new running
graph "$(repo_node app false "$SELF")"
runs app "1" "" "4 5 6 7"
job app 1 in_progress ubuntu-24.04-arm "GitHub Actions 12" "GitHub Actions"
job app 4 completed ubuntu-latest "GitHub Actions 3" "GitHub Actions"
job app 5 completed ubuntu-latest                    # skipped or cancelled before a runner: no minutes
job app 6 completed ubuntu-latest own-runner Default # a self-hosted runner carrying the label
job app 7 completed windows-latest "GitHub Actions 4" "GitHub Actions"
ok "running: exits 0" run
ok "running: only the active run is cancelled" [ "$(grep '^POST' "$F/calls.log")" = 'POST repos/o/app/actions/runs/1/cancel' ]
ok "running: the finished hosted run is reported" grep -q 'run 4\].*ran in the last 24 h' "$F/calls.log"
no "running: 5, 6 and 7 are not hits" grep -qE 'run (5|6|7)\]' "$F/calls.log"
ok "running: finished runs are remembered" [ "$(grep -c '^seen app' "$HW_STATE")" = 4 ]
rm "$F"/repos_o_app_actions_runs_[4567]_jobs*
ok "running: a remembered run is not read again" run

new readonly
graph "$(repo_node app false "$SELF")"
runs app "" "1" ""
job app 1 queued ubuntu-latest
ok "no cancel right: exits 0" env HW_CAN_CANCEL=false "$S" --fixture "$F"
no "no cancel right: nothing is cancelled" grep -q '^POST' "$F/calls.log"
ok "no cancel right: still alerted" grep -q 'NOT cancelled' "$F/calls.log"

new dependabot
graph "$(repo_node app false "$SELF")"
runs app "1" "" ""
job app 1 in_progress ubuntu-latest "GitHub Actions 9" "GitHub Actions"
for f in "$F"/*in_progress*; do
  jq '.workflow_runs[].path = "dynamic/dependabot/dependabot-updates"' "$f" >"$tmp/x" && mv "$tmp/x" "$f"
done
ok "dependabot: ignore" env HW_DEPENDABOT=ignore "$S" --fixture "$F"
no "dependabot: ignore writes nothing" test -s "$F/calls.log"
ok "dependabot: report" env HW_DEPENDABOT=report "$S" --fixture "$F"
no "dependabot: report cancels nothing" grep -q '^POST' "$F/calls.log"
ok "dependabot: report alerts" grep -q 'left running (Dependabot)' "$F/calls.log"
: >"$HW_STATE"
ok "dependabot: cancelled by default" run
ok "dependabot: with the same call" grep -qx 'POST repos/o/app/actions/runs/1/cancel' "$F/calls.log"
no "dependabot: an unknown policy is refused" env HW_DEPENDABOT=x "$S" --fixture "$F"

# GitHub's managed Dependabot updater on hosted Linux: excluded in a PUBLIC repo, alerted in a PRIVATE one.
dep() { # dep <name> <private true|false|null> <policy>: one hosted Dependabot run
  new "$1"
  graph "$(repo_node app false "$SELF")"
  runs app "1" "" ""
  job app 1 in_progress ubuntu-latest "GitHub Actions 9" "GitHub Actions"
  for f in "$F"/*in_progress*; do
    jq --argjson p "$2" '.workflow_runs[] |= (.path = "dynamic/dependabot/dependabot-updates" | .repository.private = $p)' "$f" >"$tmp/x" && mv "$tmp/x" "$f"
  done
  HW_DEPENDABOT=$3 GITHUB_STEP_SUMMARY=$F/summary "$S" --fixture "$F" >"$F/out" 2>&1
}
dep depub false cancel
ok "dependabot public: exits 0" [ $? = 0 ]
no "dependabot public: not cancelled" grep -q '^POST' "$F/calls.log"
no "dependabot public: not alerted" grep -q ALERT "$F/calls.log"
ok "dependabot public: logged" grep -q 'excluded: GitHub-managed Dependabot, public repo: app run 1' "$F/out"
ok "dependabot public: logged in the job summary" grep -q 'excluded: GitHub-managed Dependabot, public repo' "$F/summary"
ok "dependabot public: policy mode brings back the old rule" env HW_DEPENDABOT_PUBLIC=policy bash -c ': >"$HW_STATE"; "$1" --fixture "$2" && grep -qx "POST repos/o/app/actions/runs/1/cancel" "$2/calls.log"' _ "$S" "$F"
dep deprivate true cancel
ok "dependabot private: cancelled" grep -qx 'POST repos/o/app/actions/runs/1/cancel' "$F/calls.log"
ok "dependabot private: alerted" grep -q 'ALERT' "$F/calls.log"
no "dependabot private: not excluded" grep -q 'excluded:' "$F/out"
dep deprivrep true report
no "dependabot private, report: not cancelled" grep -q '^POST' "$F/calls.log"
ok "dependabot private, report: alerted" grep -q 'left running (Dependabot)' "$F/calls.log"
dep depunknown null cancel
ok "dependabot, private flag missing: treated as private, alerted" grep -q ALERT "$F/calls.log"
new plain
graph "$(repo_node app false "$SELF")"
runs app "1" "" ""
job app 1 in_progress ubuntu-latest "GitHub Actions 9" "GitHub Actions"
for f in "$F"/*in_progress*; do jq '.workflow_runs[] |= (.path = ".github/workflows/ci.yml" | .repository.private = false)' "$f" >"$tmp/x" && mv "$tmp/x" "$f"; done
ok "other hosted job in a public repo: cancelled" run
ok "other hosted job in a public repo: same call" grep -qx 'POST repos/o/app/actions/runs/1/cancel' "$F/calls.log"
ok "other hosted job in a public repo: alerted" grep -q ALERT "$F/calls.log"

new files
graph "$(repo_node bad false "$HOSTED")" "$(repo_node off false "$HOSTED")" "$(repo_node old true "$HOSTED")" "$(repo_node good false "$SELF")"
for r in bad off good; do runs "$r" "" "" ""; done # no answers for the archived repo: reading it would fail
echo '{"workflows": [{"path": ".github/workflows/ci.yml", "state": "active"}]}' | put repos_o_bad_actions_workflows_per_page_100
echo '{"workflows": [{"path": ".github/workflows/ci.yml", "state": "disabled_manually"}]}' | put repos_o_off_actions_workflows_per_page_100
ok "files: exits 0" run
ok "files: one offender alerted" [ "$(grep -c '^- ' "$F/calls.log")" = 1 ]
ok "files: with file and line" grep -q 'bad\*\* default branch: .*ci.yml.*(line 1)' "$F/calls.log"
ok "files: a disabled workflow is only logged" grep -q 'ignored (workflow disabled): off' "$F/out"
ok "files: a day later it is alerted again" env HW_NOW=1800090000 bash -c 'for f in "$1"/*created*; do mv "$f" "${f/2027_01_14T08/2027_01_15T09}"; done; "$2" --fixture "$1" && grep -q ALERT "$1/calls.log"' _ "$F" "$S"

new clean
graph "$(repo_node good false "$SELF")"
runs good "" "" ""
ok "clean: exits 0" run
no "clean: silent" test -s "$F/calls.log"

new broken
graph "$(repo_node app false "$SELF")" "$(repo_node gone false "$SELF")"
runs app "" "1" ""
job app 1 queued ubuntu-latest
no "broken: an unreadable repository fails the job" run
ok "broken: the rest is still handled" grep -q '^POST repos/o/app/actions/runs/1/cancel' "$F/calls.log"

# The real transport, against a curl stub: method, URL, and no secret in argv.
new wire
graph "$(repo_node app false "$SELF")"
runs app "" "1" ""
job app 1 queued ubuntu-latest
mkdir "$F/bin"
cat >"$F/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_DIR/argv"
cat >/dev/null
url=${*: -1}
case "$*" in
  *hook-data* | *alert.json*) exit "${STUB_ALERT_EXIT:-0}" ;;
  */graphql) cat "$STUB_DIR/graphql.json" ;;
  *"-X POST"*) printf '%s' "${STUB_CANCEL:-202}" ;;
  *) cat "$STUB_DIR/$(tr -c 'A-Za-z0-9\n' '_' <<<"${url#https://api.test/}").json" ;;
esac
STUB
chmod +x "$F/bin/curl"
wire() { env PATH="$F/bin:$PATH" STUB_DIR="$F" HW_API=https://api.test HW_TOKEN=tok-secret HW_WEBHOOK_URL=https://hook.test/url-secret "$@"; }
ok "wire: exits 0" wire "$S"
ok "wire: the cancel is a POST to the run" grep -q -- '-X POST https://api.test/repos/o/app/actions/runs/1/cancel$' "$F/argv"
no "wire: no secret on a command line" grep -q secret "$F/argv"
: >"$HW_STATE"
no "wire: a refused cancel fails the job" wire STUB_CANCEL=403 "$S"
: >"$HW_STATE"
no "wire: an undelivered alert fails the job" wire STUB_ALERT_EXIT=22 "$S"
no "wire: and is not remembered" grep -q alerted "$HW_STATE"
: >"$F/argv"
ok "wire: dry run exits 0" wire "$S" --dry-run
no "wire: dry run cancels and alerts nothing" grep -qE '/cancel|alert.json' "$F/argv"
ok "wire: the test alert is sent" wire "$S" --test-alert
ok "wire: to the webhook" grep -q alert.json "$F/argv"

echo "hosted-watch: $((count - fails))/$count passed"
((fails == 0))
