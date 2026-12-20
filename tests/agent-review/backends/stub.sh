#!/usr/bin/env bash
# A second review backend for the tests: no model, a canned review. It proves that a backend is
# selected by CR_BACKEND_ADAPTER alone, with no change to the core scripts. It follows the backend
# contract (see scripts/backends/README.md): called as `stub.sh <request.json>` from the scratch dir,
# credential on stdin, writes request.output_file and request.usage_file.
# What it does comes from ./stub-mode in the scratch dir (the tests write it):
#   ok (default)  writes ./stub-output.json (or a fixed clean review) as the result
#   refuse        exits 64 before any model call
#   fail          exits 3, as a backend that failed after the model started
#   timeout       exits 124
#   badjson       writes a result that is not JSON
#   none          exits 0 and writes nothing
# It records what it got in ./stub-seen/ (request, environment, argv, stdin), for the assertions.
set -euo pipefail
req=${1:?request.json}
IFS= read -r token || true
mkdir -p stub-seen
cp "$req" stub-seen/request.json
env | sort >stub-seen/env.txt
printf '%s\n' "$@" >stub-seen/argv.txt
printf 'token=%s\n' "$token" >stub-seen/stdin.txt
cp "$(jq -r .prompt_file "$req")" stub-seen/prompt.txt
cp "$(jq -r .schema_file "$req")" stub-seen/schema.json
out=$(jq -r .output_file "$req")
usage=$(jq -r .usage_file "$req")
mode=ok
[[ ! -f stub-mode ]] || mode=$(<stub-mode)
case "$mode" in
  refuse) echo "stub: refused" >&2; exit 64 ;;
  fail) echo "stub: failed" >&2; exit 3 ;;
  timeout) exit 124 ;;
  badjson) echo 'not json {' >"$out" ;;
  none) ;;
  ok)
    if [[ -f stub-output.json ]]; then cp stub-output.json "$out"
    else echo '{"verdict":"approve","summary":"ok","findings":[]}' >"$out"; fi
    echo '{"cost_usd":0,"turns":1,"denials":[{"tool":"read","target":"/etc/passwd"}]}' >"$usage"
    ;;
  *) echo "stub: unknown mode $mode" >&2; exit 2 ;;
esac
