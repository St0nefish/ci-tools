#!/usr/bin/env bash
# Account-wide watch for jobs on GitHub-hosted Linux runners. See actions/hosted-watch/README.md.
# Usage: hosted-watch.sh [--fixture <dir>] [--dry-run] [--test-alert]
#   --fixture     API answers come from <dir> (files named by slug(), below); every write is only
#                 logged to <dir>/calls.log. No network.
#   --dry-run     real reads; cancels and alerts are printed, not sent
#   --test-alert  send one labelled test alert and stop
# Env: HW_OWNER, HW_TOKEN, HW_WEBHOOK_URL (secret; empty: log only), HW_CAN_CANCEL (true|false),
#      HW_DEPENDABOT (cancel|report|ignore: GitHub's own Dependabot update jobs),
#      HW_DEPENDABOT_PUBLIC (exclude|policy: exclude them, only in PUBLIC repositories, from alert
#        and cancel; "policy" treats them like HW_DEPENDABOT says. Default exclude),
#      HW_STATE (file kept between runs), HW_API, HW_LOOKBACK_HOURS, HW_NOW (tests).
# Exit: 0 clean, or everything found was reported; 1 a scan, cancel or alert failed.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fixture='' dry=false test_alert=false
while (($#)); do
  case $1 in
    --fixture) fixture=${2:?--fixture needs a directory}; shift ;;
    --dry-run) dry=true ;;
    --test-alert) test_alert=true ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

owner=${HW_OWNER:?HW_OWNER is required}
api=${HW_API:-https://api.github.com}
can_cancel=${HW_CAN_CANCEL:-true}
dependabot=${HW_DEPENDABOT:-cancel}
dependabot_public=${HW_DEPENDABOT_PUBLIC:-exclude}
[[ "$dependabot_public" =~ ^(exclude|policy)$ ]] || { echo "HW_DEPENDABOT_PUBLIC: '$dependabot_public' is not exclude or policy" >&2; exit 2; }
[[ "$dependabot" =~ ^(cancel|report|ignore)$ ]] || { echo "HW_DEPENDABOT: '$dependabot' is not cancel, report or ignore" >&2; exit 2; }
now=${HW_NOW:-$(date +%s)}
lookback=$((${HW_LOOKBACK_HOURS:-24} * 3600))
realert=86400 # repeat an alert for something still wrong after this long
parallel=8
tmp=$(mktemp -d)
trap 'rm -rf -- "${tmp:?}"' EXIT
mkdir "$tmp/repo" "$tmp/tree" "$tmp/err"
state=${HW_STATE:-$tmp/state}
[[ -f "$state" ]] || : >"$state"
if [[ -n "$fixture" ]]; then : >"$fixture/calls.log"; fi

slug() { tr -c 'A-Za-z0-9\n' '_' <<<"$1"; }

# Secrets go to curl in a config on stdin, never in argv.
gh_curl() { # gh_curl <curl args...>
  curl -sS --fail-with-body --retry 2 --max-time 30 -K - "$@" <<CFG
header = "Authorization: Bearer ${HW_TOKEN:?HW_TOKEN is required}"
header = "Accept: application/vnd.github+json"
header = "X-GitHub-Api-Version: 2022-11-28"
CFG
}

get() { # get <path?query>: JSON on stdout
  if [[ -n "$fixture" ]]; then
    cat "$fixture/$(slug "$1").json"
  else
    gh_curl "$api/$1"
  fi
}

graphql() { # graphql <query> <cursor>
  if [[ -n "$fixture" ]]; then
    cat "$fixture/graphql.json"
  else
    jq -n --arg q "$1" --arg o "$owner" --arg c "$2" \
      '{query: $q, variables: {o: $o, c: (if $c == "" then null else $c end)}}' >"$tmp/gql.req"
    gh_curl -X POST --data @"$tmp/gql.req" "$api/graphql"
  fi
}

cancel() { # cancel <repo> <run id>: prints what happened; fails when the API refused
  local path="repos/$owner/$1/actions/runs/$2/cancel"
  if [[ "$can_cancel" != true ]]; then echo "NOT cancelled (the token cannot)"; return 0; fi
  if [[ -n "$fixture" ]]; then echo "POST $path" >>"$fixture/calls.log"; echo "cancelled (fixture)"; return 0; fi
  if [[ "$dry" == true ]]; then echo "would cancel (dry run: POST $path)"; return 0; fi
  local code
  code=$(gh_curl -o /dev/null -w '%{http_code}' -X POST "$api/$path" 2>/dev/null) || true
  case $code in
    202) echo "cancelled" ;;
    409) echo "already finished" ;;
    *) echo "CANCEL FAILED (HTTP ${code:-none})"; return 1 ;;
  esac
}

alert() { # alert <file with markdown>
  if [[ -n "$fixture" ]]; then { echo "ALERT"; cat "$1"; } >>"$fixture/calls.log"; return 0; fi
  if [[ "$dry" == true ]]; then echo "dry run: alert not sent"; return 0; fi
  if [[ -z "${HW_WEBHOOK_URL:-}" ]]; then echo "::error::no alert webhook configured: the alert above was not sent"; return 1; fi
  jq -Rs '{text: .}' "$1" >"$tmp/alert.json"
  # A curl error can quote the URL, which is the credential.
  curl -sS --fail --retry 3 --max-time 20 -o /dev/null -K - -H 'Content-Type: application/json' \
    --data @"$tmp/alert.json" 2>/dev/null <<<"url = \"$HW_WEBHOOK_URL\"" ||
    { echo "::error::the alert webhook did not accept the alert"; return 1; }
  echo "alert sent"
}

if [[ "$test_alert" == true ]]; then
  # shellcheck disable=SC2016 # markdown backticks
  printf '🧪 **TEST ALERT, nothing is wrong.** `hosted-watch` can reach this room. Sent %s.\n' \
    "$(date -u -d "@$now" +%Y-%m-%dT%H:%MZ)" >"$tmp/msg"
  cat "$tmp/msg"
  alert "$tmp/msg"
  exit
fi

fail() { echo "::warning::$*"; : >"$tmp/err/$BASHPID.$RANDOM"; }

# --- 1. Repositories and their default-branch workflow files, one GraphQL query per page.
# shellcheck disable=SC2016 # GraphQL variables
query='query($o:String!,$c:String){repositoryOwner(login:$o){repositories(first:20,after:$c,ownerAffiliations:OWNER){
pageInfo{hasNextPage endCursor} nodes{name isArchived
wf:object(expression:"HEAD:.github/workflows"){...F}
ac:object(expression:"HEAD:.github/actions"){... on Tree{entries{path object{... on Blob{text} ... on Tree{entries{path object{... on Blob{text} ... on Tree{entries{path object{... on Blob{text}}}}}}}}}}}}}}}
fragment F on Tree{entries{path object{... on Blob{text}}}}'
cursor=''; : >"$tmp/repos"
while :; do
  graphql "$query" "$cursor" >"$tmp/page" || { echo "::error::cannot list the repositories"; exit 1; }
  jq -e '(.errors | not) and (.data.repositoryOwner.repositories.nodes | type == "array")' "$tmp/page" >/dev/null ||
    { echo "::error::cannot list the repositories: $(jq -c '.errors' "$tmp/page")"; exit 1; }
  jq -r '.data.repositoryOwner.repositories.nodes[] | select(.isArchived | not) | .name' "$tmp/page" >>"$tmp/repos"
  while IFS=$'\t' read -r repo path text; do
    [[ "$path" == .github/* && "/$path/" != */../* ]] || continue
    mkdir -p "$tmp/tree/$repo/$(dirname "$path")"
    base64 -d <<<"$text" >"$tmp/tree/$repo/$path"
  done < <(jq -r '.data.repositoryOwner.repositories.nodes[] | select(.isArchived | not) | .name as $n
    | (.wf, .ac) | .. | objects | select(.path? and (.object.text? | type == "string"))
    | [$n, .path, (.object.text | @base64)] | @tsv' "$tmp/page")
  [[ $(jq -r '.data.repositoryOwner.repositories.pageInfo.hasNextPage' "$tmp/page") == true ]] || break
  cursor=$(jq -r '.data.repositoryOwner.repositories.pageInfo.endCursor' "$tmp/page")
done
[[ -s "$tmp/repos" ]] || { echo "::error::no repositories visible to the token"; exit 1; }

# --- 2. Runs: active ones, and every run created in the lookback window.
since=$(date -u -d "@$((now - lookback))" +%Y-%m-%dT%H:%M:%SZ)
list_runs() { # list_runs <repo>: "<repo> <id> <attempt> <status> <kind>" lines into $tmp/repo/<repo>.runs
  local repo=$1 q page n
  for q in status=in_progress status=queued "created=%3E%3D$since"; do
    page=1
    while :; do
      get "repos/$owner/$repo/actions/runs?$q&per_page=100&page=$page" >"$tmp/repo/$repo.page" ||
        { fail "$repo: cannot list runs ($q)"; return 0; }
      jq -r --arg r "$repo" --arg pub "$dependabot_public" '.workflow_runs[] | [$r, .id, .run_attempt, .status,
        (if (.path // "") | startswith("dynamic/dependabot/")
         then (if .repository.private == false and $pub == "exclude" then "dependabot-public" else "dependabot" end)
         else "workflow" end)] | join(" ")' \
        "$tmp/repo/$repo.page" >>"$tmp/repo/$repo.runs" || { fail "$repo: bad run list ($q)"; return 0; }
      n=$(jq '.workflow_runs | length' "$tmp/repo/$repo.page")
      ((n == 100 && page < 10)) || break
      page=$((page + 1))
    done
  done
}
throttle() { while (($(jobs -rp | wc -l) >= parallel)); do wait -n || true; done; }

while read -r repo; do throttle; list_runs "$repo" & done <"$tmp/repos"
wait
# Finished attempts already examined are in the state file; anything else needs its jobs read.
cat "$tmp"/repo/*.runs 2>/dev/null | sort -u >"$tmp/runs" || true
awk 'FILENAME == ARGV[1] { if ($1 == "seen") seen[$2 " " $3 " " $4]; next }
     $4 == "completed" && (($1 " " $2 " " $3) in seen) { next } { print }' "$state" "$tmp/runs" >"$tmp/todo"

# --- 3. Jobs. The API has no runner OS: hosted means the runner says so, or no runner is assigned
# yet and the labels ask for one. A hosted runner that is neither macOS nor Windows is Linux.
# A job that finished without ever getting a runner cost nothing and is not a hit.
# shellcheck disable=SC2016 # jq variables
job_filter='
  def linux_label: ascii_downcase | test("^ubuntu-(latest|slim|[0-9])");
  .jobs[]
  | [.labels[]? | ascii_downcase] as $l
  | ((.runner_name // "") != "") as $assigned
  | (((.runner_group_name // "") == "GitHub Actions") or ((.runner_name // "") | test("^GitHub Actions( |$)"))) as $hosted
  | select(if $assigned then $hosted and (any($l[]; test("^(macos|windows)-")) | not)
           else .status != "completed" and (any($l[]; . == "self-hosted") | not) and any($l[]; linux_label) end)
  | [$repo, .run_id, .id, .status, ($l | join(",")), (.runner_name // "" | if . == "" then "-" else . end),
     (.html_url // "-"), (.name | gsub("[\\t\\n]"; " "))] | @tsv'
scan_jobs() { # scan_jobs <repo> <id> <attempt> <status>
  local repo=$1 id=$2 attempt=$3 status=$4 page=1 n out="$tmp/repo/$1.$2"
  while :; do
    get "repos/$owner/$repo/actions/runs/$id/jobs?filter=all&per_page=100&page=$page" >"$out.page" ||
      { fail "$repo run $id: cannot read its jobs"; return 0; }
    jq -r --arg repo "$repo" "$job_filter" "$out.page" >>"$out.hits" ||
      { fail "$repo run $id: bad job list"; return 0; }
    n=$(jq '.jobs | length' "$out.page")
    ((n == 100 && page < 10)) || break
    page=$((page + 1))
  done
  [[ "$status" != completed ]] || echo "seen $repo $id $attempt $now" >"$out.seen"
}
while read -r repo id attempt status kind; do
  # Dependabot update jobs come from GitHub, not from a workflow file, so no edit moves them.
  [[ "$kind" != dependabot* || "$dependabot" != ignore ]] || continue
  throttle
  scan_jobs "$repo" "$id" "$attempt" "$status" &
done <"$tmp/todo"
wait
find "$tmp/repo" -name '*.hits' -exec cat {} + | sort -u >"$tmp/hits.all"
# GitHub's managed Dependabot updater in a public repository (the run's own path and the repo's
# private flag, both set by GitHub): GitHub offers no self-hosted runner there. Logged, never
# alerted or cancelled. The same job in a private repository stays a hit.
awk '$5 == "dependabot-public" { print $1 "\t" $2 }' "$tmp/todo" >"$tmp/excluded.runs"
awk -F'\t' -v ex="$tmp/hits.excluded" 'FILENAME == ARGV[1] { x[$1 "\t" $2]; next } (($1 "\t" $2) in x) { print > ex; next } { print }' \
  "$tmp/excluded.runs" "$tmp/hits.all" >"$tmp/hits"
: >>"$tmp/hits.excluded"
excluded_note="excluded: GitHub-managed Dependabot, public repo"
if [[ -s "$tmp/hits.excluded" ]]; then
  jq -rRn --arg note "$excluded_note" '[inputs | split("\t") | {repo: .[0], run: .[1], url: .[6]}] | unique_by([.repo, .run])[]
    | "\($note): \(.repo) run \(.run) \(.url)"' "$tmp/hits.excluded" >"$tmp/excluded.log"
  cat "$tmp/excluded.log"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    { echo "### $excluded_note"; sed 's/^/- /' "$tmp/excluded.log"; } >>"$GITHUB_STEP_SUMMARY"
  fi
fi

# --- 4. Decide, cancel, collect the alert lines.
: >"$tmp/lines"; : >"$tmp/newkeys"
rc=0
due() { # due <key>: not alerted within the last day
  ! awk -v k="$1" -v t=$((now - realert)) '$1 == "alerted" && $2 == k && $3 > t { f = 1 } END { exit !f }' "$state"
}
report() { # report <key> <markdown line>
  echo "HIT $2"
  due "$1" || return 0
  echo "$2" >>"$tmp/lines"
  echo "alerted $1 $now" >>"$tmp/newkeys"
}

declare -A outcome=()
while read -r repo id _ status kind; do
  [[ "$status" != completed && -z "${outcome[$repo/$id]:-}" ]] || continue
  awk -F'\t' -v r="$repo" -v i="$id" '$1 == r && $2 == i { f = 1 } END { exit !f }' "$tmp/hits" || continue
  if [[ "$kind" == dependabot && "$dependabot" == report ]]; then outcome[$repo/$id]="left running (Dependabot)"; continue; fi
  outcome[$repo/$id]=$(cancel "$repo" "$id") || rc=1
done <"$tmp/todo"
# One line per run: "<repo> <run> <first job url> <jobs>".
jq -rRn '[inputs | split("\t") | {repo: .[0], run: .[1], labels: .[4], runner: .[5], url: .[6], name: .[7]}]
  | group_by([.repo, .run])[]
  | [.[0].repo, .[0].run, .[0].url, (length | tostring) + (if length == 1 then " job: " else " jobs: " end)
     + ([.[:5][] | "\(.name) (`\(.labels)`, \(.runner))"] | join(", ")) + (if length > 5 then ", …" else "" end)] | @tsv' \
  "$tmp/hits" >"$tmp/hitruns"
while IFS=$'\t' read -r repo run url jobs; do
  what=${outcome[$repo/$run]:-ran in the last $((lookback / 3600)) h}
  # A failed cancel has its own key, so the outcome is alerted again once it changes.
  key=run/$repo/$run; [[ "$what" != "CANCEL FAILED"* ]] || key+=/failed
  report "$key" "- **$repo** [run $run]($url) **$what**, $jobs"
done <"$tmp/hitruns"

while read -r repo; do
  [[ -d "$tmp/tree/$repo" ]] || continue
  hits=$("$here/no-hosted-linux.sh" "$tmp/tree/$repo") && continue || src=$?
  ((src == 1)) || { fail "$repo: the workflow scan failed"; continue; }
  # A workflow disabled in the repository settings cannot run: log it, do not alert.
  disabled=$(get "repos/$owner/$repo/actions/workflows?per_page=100" |
    jq -r '.workflows[] | select(.state | startswith("disabled")) | .path') || { fail "$repo: cannot read workflow states"; disabled=''; }
  while IFS= read -r file; do
    lines=$(grep -F -- "$file:" <<<"$hits" | cut -d: -f2 | paste -sd,)
    if grep -qxF -- "$file" <<<"$disabled"; then echo "ignored (workflow disabled): $repo $file:$lines"; continue; fi
    report "file/$repo/$file" "- **$repo** default branch: [\`$file\`](https://github.com/$owner/$repo/blob/HEAD/$file) names a hosted Linux label (line $lines)"
  done < <(cut -d: -f1 <<<"$hits" | sort -u)
done <"$tmp/repos"

echo "scanned $(wc -l <"$tmp/repos") repositories, $(wc -l <"$tmp/runs") runs ($(wc -l <"$tmp/todo") not examined before); hosted Linux jobs: $(wc -l <"$tmp/hits")"

# --- 5. Alert, then remember. An alert that was not delivered is not remembered.
if [[ -s "$tmp/lines" ]]; then
  {
    echo "🚨 **GitHub-hosted Linux runner found** (rule: every Linux job is self-hosted)"
    echo
    head -n 40 "$tmp/lines"
    n=$(wc -l <"$tmp/lines")
    ((n <= 40)) || echo "- … and $((n - 40)) more, see the job log"
    [[ -z "${HW_RUN_URL:-}" ]] || printf '\n[monitor run](%s)\n' "$HW_RUN_URL"
  } >"$tmp/msg"
  if alert "$tmp/msg"; then sent=true; else sent=false rc=1; fi
else
  sent=true
fi
if [[ "$dry" != true ]]; then
  keep=$((now - 2 * lookback - realert))
  {
    awk -v t="$keep" '($1 == "seen" && $5 > t) || ($1 == "alerted" && $3 > t)' "$state"
    # Runs with an undelivered hit stay unseen, so the next run reports them again.
    if [[ "$sent" == true ]]; then
      find "$tmp/repo" -name '*.seen' -exec cat {} +
      cat "$tmp/newkeys"
    fi
  } >"$tmp/state.new"
  cat "$tmp/state.new" >"$state"
fi
if [[ -n $(ls -A "$tmp/err") ]]; then echo "::error::the scan was incomplete, see the warnings"; rc=1; fi
exit "$rc"
