#!/usr/bin/env bash
# Shared helpers for the agent-review and merge-gate scripts. Source it; it sets nothing on its own.
# The scripts run in Actions and also outside it (the off-forge pr-gate daemon), so nothing here may
# assume a GitHub Actions environment: see cr_resolve_forge and cr_out.
#
# Env used by the helpers:
#   CR_FORGE   github | gitea | auto (auto reads GITEA_ACTIONS / GITHUB_ACTIONS; outside Actions it
#              must be set explicitly)
#   CR_SERVER  https://host of the forge (gitea) ; ignored for github unless CR_API is unset on GHES
#   CR_API     API base URL override (tests point it at a stub); default derived from the forge
#   CR_REPO    owner/name
#   CR_TOKEN   forge token (sent as `Authorization: token`; never in curl's argv, see cr_curl)
#   CR_CURL_CONNECT_TIMEOUT (10), CR_CURL_MAX_TIME (60), CR_CURL_RETRIES (3): curl bounds
#   GITHUB_OUTPUT / CR_OUTPUT_FILE: where cr_out writes (stdout when neither is set)

cr_api_base() {
  if [[ -n "${CR_API:-}" ]]; then
    echo "${CR_API%/}"
  elif [[ "${CR_FORGE:-}" == "gitea" ]]; then
    echo "${CR_SERVER%/}/api/v1"
  else
    echo "https://api.github.com"
  fi
}

# cr_resolve_forge: normalises CR_FORGE to github or gitea (exports it). `auto` or unset: Gitea
# Actions sets GITEA_ACTIONS (and GITHUB_ACTIONS), GitHub Actions only GITHUB_ACTIONS. Outside
# Actions there is nothing to detect from, so it fails instead of guessing.
cr_resolve_forge() {
  local f=${CR_FORGE:-auto}
  if [[ "$f" == auto ]]; then
    if [[ "${GITEA_ACTIONS:-}" == true ]]; then f=gitea
    elif [[ "${GITHUB_ACTIONS:-}" == true ]]; then f=github
    else
      echo "::error::CR_FORGE must be github or gitea outside GitHub/Gitea Actions (auto cannot detect it)" >&2
      return 1
    fi
  fi
  [[ "$f" == github || "$f" == gitea ]] || { echo "::error::forge must be github, gitea or auto" >&2; return 1; }
  export CR_FORGE=$f
}

# cr_curl <curl args...>: curl with bounded time and retries. The token goes in through a curl
# config on stdin (`-K -`), written by a shell builtin, so it is never in any process's argv
# (/proc/<pid>/cmdline). Callers must not use stdin for anything else.
cr_curl() {
  local tok=${CR_TOKEN//\\/\\\\}
  tok=${tok//\"/\\\"}
  [[ "${CR_TOKEN:-}" != *$'\n'* ]] || { echo "::error::CR_TOKEN contains a newline" >&2; return 1; }
  printf 'header = "Authorization: token %s"\n' "$tok" |
    curl -K - -fsS --connect-timeout "${CR_CURL_CONNECT_TIMEOUT:-10}" --max-time "${CR_CURL_MAX_TIME:-60}" \
      --retry "${CR_CURL_RETRIES:-3}" --retry-delay 2 "$@"
}

# cr_get <path> [accept]: GET <api>/<path>; body on stdout, non-2xx fails.
cr_get() {
  local accept=${2:-application/json}
  cr_curl -H "Accept: ${accept}" "$(cr_api_base)/$1"
}

# cr_post <path> <json-file>: POST the file as the JSON body; response on stdout. Exactly one
# attempt (--retry 0: a retry after a timeout or 5xx could duplicate a review that already landed);
# callers that retry must first check for a duplicate.
cr_post() {
  cr_curl -X POST -H 'Accept: application/json' -H 'Content-Type: application/json' \
    --retry 0 --data-binary "@$2" "$(cr_api_base)/$1"
}

# The PR's full unified diff.
cr_pr_diff() {
  if [[ "$CR_FORGE" == "gitea" ]]; then
    cr_get "repos/${CR_REPO}/pulls/${CR_PR}.diff" 'text/plain'
  else
    cr_get "repos/${CR_REPO}/pulls/${CR_PR}" 'application/vnd.github.v3.diff'
  fi
}

# One commit's unified diff.
cr_commit_diff() {
  if [[ "$CR_FORGE" == "gitea" ]]; then
    cr_get "repos/${CR_REPO}/git/commits/$1.diff" 'text/plain'
  else
    cr_get "repos/${CR_REPO}/commits/$1" 'application/vnd.github.v3.diff'
  fi
}

# Lower-cases and splits a whitespace/comma separated list into one item per line.
cr_list() { tr '[:upper:],' '[:lower:] ' <<<"${1:-}" | tr -s ' \t\n' '\n' | sed '/^$/d'; }

# cr_out <name> <value>: a step output. Into $GITHUB_OUTPUT when set (Actions, or the daemon's own
# file); else into $CR_OUTPUT_FILE; else `name=value` on stdout. Newlines are flattened: a value
# can never smuggle in a second output line.
cr_out() {
  local v=${2//$'\n'/ } dest=${GITHUB_OUTPUT:-${CR_OUTPUT_FILE:-}}
  if [[ -n "$dest" ]]; then echo "$1=$v" >>"$dest"; else echo "$1=$v"; fi
}

# cr_get_all <path>: every page of a list endpoint (at most 10), concatenated into one JSON array.
# GitHub reads per_page, Gitea reads limit (its maximum is 50). Fails (non-zero) when a request
# fails or when there is still data after page 10: a silently truncated list could hide a newer
# review or PR.
# Some endpoints ignore `page` (Gitea's pulls/{n}/reviews/{id}/comments returns the same list for
# every page), so an item is keyed by .id (else .sha, else its whole JSON) and a page that brings no
# new key is the end of the list. A repeated page that is full (50 or more items) could be a server
# that ignores page but honours limit, with the rest of the list unreachable: that fails too.
cr_get_all() {
  local p sep='?' page all='[]' fresh n
  [[ "$1" == *\?* ]] && sep='&'
  for p in 1 2 3 4 5 6 7 8 9 10 11; do
    page=$(cr_get "$1${sep}page=${p}&per_page=100&limit=50") || return 1
    jq -e 'type == "array"' <<<"$page" >/dev/null || { echo "::error::$1: expected a JSON array" >&2; return 1; }
    n=$(jq 'length' <<<"$page")
    ((n > 0)) || { echo "$all"; return 0; }
    fresh=$(jq -c -s 'def k: (.id // .sha // tojson) | tostring;
      (reduce (.[0][] | k) as $x ({}; .[$x] = true)) as $seen
      | [.[1][] | select($seen[k] | not)]' <<<"$all"$'\n'"$page") || return 1
    if [[ "$fresh" == '[]' ]]; then
      if ((n >= 50)); then
        echo "::error::$1: page ${p} repeats earlier results and is full, so the server ignores paging and the rest of the list may be unreachable; refusing to act on a truncated list" >&2
        return 1
      fi
      echo "$all"
      return 0
    fi
    if ((p == 11)); then
      echo "::error::$1: more than 10 pages of results; refusing to act on a truncated list" >&2
      return 1
    fi
    all=$(jq -c -s '.[0] + .[1]' <<<"$all"$'\n'"$fresh") || return 1
  done
}

# ---------------------------------------------------------------- reviewer settings, backend and guidance

# CR_BACKEND_CAPS: what every backend must enforce on the model process (scripts/backends/README.md):
# reads only under the scratch dir, no shell, no writes, no web, no MCP, nothing persisted, no repo or
# user configuration, no traffic but the model API. A backend whose manifest does not list all of
# them is refused.
CR_BACKEND_CAPS='["fs_read_workdir","no_exec","no_write","no_web","no_mcp","no_persistence","no_user_config","no_telemetry"]'

# cr_backend: selects the review backend and sets cr_adapter, cr_manifest and cr_backend_name.
# CR_BACKEND_ADAPTER (an absolute path, trusted, on the runner) wins; else CR_BACKEND (a plain name,
# default the one in scripts/backends/DEFAULT) names scripts/backends/<name>.sh. The manifest is the
# adapter's path with .json for .sh. Fails (the reason in cr_backend_error) when either is missing, the manifest is
# not contract 1, or it does not enforce every capability in CR_BACKEND_CAPS. Neither variable may
# come from the PR.
# shellcheck disable=SC2034 # the cr_backend globals are read by the scripts that source this file
cr_adapter='' cr_manifest='' cr_backend_name='' cr_backend_error=''
# shellcheck disable=SC2034
cr_backend() {
  local here name missing
  cr_backend_error=""
  here=$(dirname "${BASH_SOURCE[0]}")
  if [[ -n "${CR_BACKEND_ADAPTER:-}" ]]; then
    cr_adapter=$CR_BACKEND_ADAPTER
    [[ "$cr_adapter" == /* && "$cr_adapter" == *.sh ]] ||
      { cr_backend_error="CR_BACKEND_ADAPTER must be an absolute path to a .sh file"; return 1; }
  else
    name=${CR_BACKEND:-$(cat "$here/backends/DEFAULT")}
    [[ "$name" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] ||
      { cr_backend_error="backend '${name:0:40}' must be a plain name (a-z, 0-9, -)"; return 1; }
    cr_adapter=$here/backends/$name.sh
  fi
  [[ -f "$cr_adapter" && -r "$cr_adapter" ]] || { cr_backend_error="backend adapter ${cr_adapter} not found"; return 1; }
  cr_manifest=${cr_adapter%.sh}.json
  jq -e 'type == "object"' "$cr_manifest" >/dev/null 2>&1 ||
    { cr_backend_error="backend manifest ${cr_manifest} is missing or not JSON"; return 1; }
  jq -e '.contract == 1 and (.name | type == "string" and test("^[a-z0-9][a-z0-9-]{0,31}$"))
    and (.token_env | type == "string" and test("^[A-Z_][A-Z0-9_]{0,63}$"))
    and (.model_pattern | type == "string") and (.default_model | type == "string")
    and (.supports | type == "object")' "$cr_manifest" >/dev/null ||
    { cr_backend_error="backend manifest ${cr_manifest} is not a contract 1 manifest (name, token_env, model_pattern, default_model, supports)"; return 1; }
  missing=$(jq -r --argjson n "$CR_BACKEND_CAPS" '$n - (.enforces // []) | join(", ")' "$cr_manifest")
  [[ -z "$missing" ]] || { cr_backend_error="backend ${cr_manifest} does not enforce: ${missing}"; return 1; }
  cr_backend_name=$(jq -r .name "$cr_manifest")
}

# ---------------------------------------------------------------- markers
# Every review and counted failure notice ends in a marker (`<!-- <prefix> sha=… round=… -->`,
# `<!-- <prefix>-failed sha=… round=… -->`) that the next run counts. The rename from claude-review to
# agent-review reads both prefixes (CR_MARKER_READ) and writes the one CR_MARKER_PREFIX names:
# claude-review (the default until the owner switches) or agent-review. The same prefix names the
# informational commit status context and the failure notice.
# shellcheck disable=SC2034 # read by the scripts that source this file
CR_MARKER_READ='(?:agent|claude)-review'
# cr_marker_prefix: prints the prefix to write; fails on any other value.
cr_marker_prefix() {
  case "${CR_MARKER_PREFIX:-claude-review}" in
    claude-review | agent-review) echo "${CR_MARKER_PREFIX:-claude-review}" ;;
    *) echo "::error::agent-review: marker-prefix must be claude-review or agent-review" >&2; return 1 ;;
  esac
}

# cr_int_in <value> <lo> <hi>: a decimal integer in lo..hi.
cr_int_in() { [[ "$1" =~ ^[0-9]{1,9}$ ]] && ((10#$1 >= $2 && 10#$1 <= $3)); }

# cr_globs <list>: whitespace or comma separated path globs, printed back as `a`, `b` for the prompt.
# Fails on more than 20 entries or any character outside letters, digits and . _ / * ? { } @ + -.
cr_globs() {
  local g s="" n=0
  local -a items
  read -ra items <<<"${1//,/ }"
  for g in "${items[@]}"; do
    [[ "$g" =~ ^[A-Za-z0-9._/*?{}@+-]{1,200}$ ]] || return 1
    n=$((n + 1))
    s+="${s:+, }\`$g\`"
  done
  ((n <= 20)) || return 1
  printf '%s' "$s"
}

# cr_clean_text: stdin to stdout without control characters other than tab and newline (CR, ESC,
# NUL and the like), so a guidance text cannot hide content from a human reader or a terminal.
cr_clean_text() { LC_ALL=C tr -d '\000-\010\013-\037\177'; }

# CR_GUIDANCE_MAX_BYTES: the cap on each guidance file (operator and repository): 8 KiB.
CR_GUIDANCE_MAX_BYTES=8192

# cr_guidance_text <file>: the file's text, checked and cleaned, on stdout. Fails (the reason on
# stdout, for the caller's error) when it is not a readable regular file, is larger than
# CR_GUIDANCE_MAX_BYTES or is not valid UTF-8. Control characters are stripped.
cr_guidance_text() {
  local f=$1 n
  [[ -f "$f" && -r "$f" ]] || { echo "not a readable file"; return 1; }
  n=$(wc -c <"$f")
  ((n <= CR_GUIDANCE_MAX_BYTES)) || { echo "${n} bytes, more than the ${CR_GUIDANCE_MAX_BYTES}-byte cap"; return 1; }
  iconv -f UTF-8 -t UTF-8 "$f" >/dev/null 2>&1 || { echo "not valid UTF-8"; return 1; }
  cr_clean_text <"$f"
}

# cr_guidance_paths: the repository guidance paths to try, in order, one per line. CR_REPO_GUIDANCE
# unset or `auto`: the agent-review.md names first, then the old claude-review.md names (still read
# during the rename): on Gitea .gitea/agent-review.md, .github/agent-review.md,
# .gitea/claude-review.md, .github/claude-review.md; on GitHub .github/agent-review.md,
# .github/claude-review.md. Set but empty: none (repository guidance off); else its whitespace or
# comma separated entries. Fails on an entry that is not a plain relative path (letters, digits,
# . _ / -, no `..`). Every path listed is protected (agent-review-protected.sh).
cr_guidance_paths() {
  local p
  if [[ -z "${CR_REPO_GUIDANCE+x}" || "$CR_REPO_GUIDANCE" == auto ]]; then
    [[ "${CR_FORGE:-}" == gitea ]] && echo .gitea/agent-review.md
    echo .github/agent-review.md
    [[ "${CR_FORGE:-}" == gitea ]] && echo .gitea/claude-review.md
    echo .github/claude-review.md
    return 0
  fi
  for p in $(tr ',' ' ' <<<"$CR_REPO_GUIDANCE"); do
    [[ "$p" =~ ^[A-Za-z0-9._-][A-Za-z0-9._/-]{0,199}$ && "$p" != *..* && "$p" != */ ]] ||
      { echo "::error::agent-review: repo-guidance path '${p:0:60}' must be a plain relative file path" >&2; return 1; }
    echo "$p"
  done
}

# cr_get_optional <path> <accept> <out-file>: GET <api>/<path> into the file, at most 64 KiB.
# Exit 0 when found, 3 when the forge answers 404 (the file is absent), 1 on any other failure.
cr_get_optional() {
  local tok=${CR_TOKEN//\\/\\\\} code
  tok=${tok//\"/\\\"}
  [[ "${CR_TOKEN:-}" != *$'\n'* ]] || { echo "::error::CR_TOKEN contains a newline" >&2; return 1; }
  code=$(printf 'header = "Authorization: token %s"\n' "$tok" |
    curl -K - -sS --connect-timeout "${CR_CURL_CONNECT_TIMEOUT:-10}" --max-time "${CR_CURL_MAX_TIME:-60}" \
      --retry "${CR_CURL_RETRIES:-3}" --retry-delay 2 --max-filesize 65536 \
      -H "Accept: $2" -o "$3" -w '%{http_code}' "$(cr_api_base)/$1") || return 1
  case "$code" in
    2??) return 0 ;;
    404) return 3 ;;
    *) echo "::error::agent-review: GET $1 answered HTTP ${code}" >&2; return 1 ;;
  esac
}

# cr_get_base_file <path> <base-ref> <out-file>: one file of the BASE branch (never the PR head) as
# raw bytes; exit codes as cr_get_optional.
cr_get_base_file() {
  local ref
  ref=$(jq -rn --arg r "$2" '$r | @uri')
  if [[ "$CR_FORGE" == gitea ]]; then
    cr_get_optional "repos/${CR_REPO}/raw/$1?ref=${ref}" '*/*' "$3"
  else
    cr_get_optional "repos/${CR_REPO}/contents/$1?ref=${ref}" 'application/vnd.github.raw' "$3"
  fi
}

# cr_prior_findings <file>: the earlier rounds' still-open blocking findings (CR_PRIOR_FINDINGS_FILE),
# a TRUSTED record the caller writes from its own state: a JSON array of at most 100
# {id, path, line, title}, ids unique, at most 32 KiB. Prints it normalized (one line per string, no
# control characters, text cut short); returns 1 on anything else.
cr_prior_findings() {
  [[ -f "$1" && -r "$1" ]] && (($(wc -c <"$1") <= 32768)) || return 1
  jq -ce 'def line($n): gsub("[[:cntrl:]\\p{Cf}\\x{2028}\\x{2029}]+"; " ") | .[0:$n];
    if type == "array" and length <= 100
      and all(.[]; type == "object" and (.id | type == "string" and test("\\A[A-Za-z0-9_-]{1,16}\\z"))
        and (.path | type == "string") and (.line | type == "number") and (.title | type == "string"))
      and ((map(.id) | unique | length) == length)
    then map({id, path: (.path | line(200)), line: (.line | floor), title: (.title | line(160))})
    else error("bad earlier findings") end' "$1" 2>/dev/null
}
