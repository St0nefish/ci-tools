#!/usr/bin/env bash
# Shared helpers for the claude-review scripts. Source it; it sets nothing on its own.
#
# Env used by the helpers:
#   CR_FORGE   github | gitea
#   CR_SERVER  https://host of the forge (gitea) ; ignored for github unless CR_API is unset on GHES
#   CR_API     API base URL override (tests point it at a stub); default derived from the forge
#   CR_REPO    owner/name
#   CR_TOKEN   reviewer token (sent as `Authorization: token`)

cr_api_base() {
  if [[ -n "${CR_API:-}" ]]; then
    echo "${CR_API%/}"
  elif [[ "${CR_FORGE:-}" == "gitea" ]]; then
    echo "${CR_SERVER%/}/api/v1"
  else
    echo "https://api.github.com"
  fi
}

# cr_get <path> [accept]: GET <api>/<path>; body on stdout, non-2xx fails.
cr_get() {
  local accept=${2:-application/json}
  curl -fsS -H "Authorization: token ${CR_TOKEN}" -H "Accept: ${accept}" \
    "$(cr_api_base)/$1"
}

# cr_post <path> <json-file>: POST the file as the JSON body; response on stdout.
cr_post() {
  curl -fsS -X POST -H "Authorization: token ${CR_TOKEN}" -H 'Accept: application/json' \
    -H 'Content-Type: application/json' --data-binary "@$2" "$(cr_api_base)/$1"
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

cr_out() { echo "$1=$2" >>"${GITHUB_OUTPUT:-/dev/null}"; }

# cr_get_all <path>: every page of a list endpoint (up to 10), concatenated into one JSON array.
# GitHub reads per_page, Gitea reads limit (its maximum is 50).
cr_get_all() {
  local p sep='?' page
  [[ "$1" == *\?* ]] && sep='&'
  for p in 1 2 3 4 5 6 7 8 9 10; do
    page=$(cr_get "$1${sep}page=${p}&per_page=100&limit=50")
    [[ "$(jq 'length' <<<"$page")" -gt 0 ]] || break
    echo "$page"
  done | jq -s 'add // []'
}
