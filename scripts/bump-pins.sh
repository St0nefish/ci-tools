#!/usr/bin/env bash
# Moves every pinned ci-tools action ref (`https://github.com/<source>/actions/<name>@vX.Y.Z`)
# in the caller's workflows to the newest release tag, then opens a PR on the caller's Gitea
# repository from the branch `ci-tools-<version>`. Never downgrades a pin. Does nothing when
# every pin is current or a PR for that version is already open, and closes older
# `ci-tools-v*` PRs the new one supersedes.
#
# Env:
#   BUMP_SOURCE   owner/repo of ci-tools on GitHub (required)
#   BUMP_PATHS    files or directories to scan, whitespace separated (default .gitea/workflows)
#   BUMP_VERSION  target tag; empty reads the newest vX.Y.Z tag from the source repository
#   BUMP_DRY_RUN  true rewrites the files and stops: no commit, push or PR
#   BUMP_TOKEN, BUMP_REPO (owner/name), BUMP_SERVER (https://host), BUMP_BASE: the PR target,
#     required unless BUMP_DRY_RUN is true. The token's user opens the PR.
#   BUMP_AUTHOR, BUMP_AUTHOR_EMAIL  the token's login and the commit email; an empty login is
#     read from /user, which needs a token with the user scope (a CI bot token usually lacks it)
# Outputs (GITHUB_OUTPUT): version, changed (true|false), pr-url.
set -euo pipefail

source=${BUMP_SOURCE:?BUMP_SOURCE (owner/repo) is required}
read -ra paths <<<"${BUMP_PATHS:-.gitea/workflows}"
out=${GITHUB_OUTPUT:-/dev/null}

target=${BUMP_VERSION:-}
if [[ -z "$target" ]]; then
  target=$(git ls-remote --tags --refs "https://github.com/${source}.git" 'v*' |
    sed 's|.*refs/tags/||' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1 || true)
fi
if [[ ! "$target" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::bump-pins.sh: no vX.Y.Z release tag found for ${source} (got '${target}')" >&2
  exit 1
fi
echo "version=${target}" >>"$out"

src_re=${source//./\\.}
pin_re="github\\.com/${src_re}/actions/[A-Za-z0-9_.-]+@v[0-9]+\\.[0-9]+\\.[0-9]+"
mapfile -t files < <(grep -rlE "$pin_re" "${paths[@]}" 2>/dev/null || true)

older=()
if ((${#files[@]})); then
  mapfile -t versions < <(grep -ohE "$pin_re" "${files[@]}" | sed 's/.*@//' | sort -uV)
  for v in "${versions[@]}"; do
    [[ "$v" == "$target" ]] && continue
    newest=$(printf '%s\n%s\n' "$v" "$target" | sort -V | tail -n1)
    [[ "$newest" == "$target" ]] && older+=("$v")
  done
fi

if ((${#older[@]} == 0)); then
  echo "every ${source} pin is at ${target} or newer"
  echo "changed=false" >>"$out"
  exit 0
fi

for v in "${older[@]}"; do
  sed -i -E "s#(github\\.com/${src_re}/actions/[A-Za-z0-9_.-]+)@${v//./\\.}([^0-9.]|\$)#\\1@${target}\\2#g" "${files[@]}"
done
echo "changed=true" >>"$out"
echo "moved ${source} pins ${older[*]} -> ${target} in: ${files[*]}"

if [[ "${BUMP_DRY_RUN:-false}" == "true" ]]; then
  git --no-pager diff -- "${files[@]}" || true
  exit 0
fi

: "${BUMP_TOKEN:?BUMP_TOKEN is required to open the PR}" "${BUMP_REPO:?}" "${BUMP_SERVER:?}" "${BUMP_BASE:?}"
server=${BUMP_SERVER%/}
api="${server}/api/v1"
branch="ci-tools-${target}"
auth=(-H "Authorization: token ${BUMP_TOKEN}")

open=$(curl -fsS "${auth[@]}" "${api}/repos/${BUMP_REPO}/pulls?state=open&limit=50") || {
  echo "::error::bump-pins.sh: listing the open PRs of ${BUMP_REPO} failed (the token needs read and write on the repository)" >&2
  exit 1
}
if jq -e --arg b "$branch" 'any(.[]; .head.ref == $b)' <<<"$open" >/dev/null; then
  url=$(jq -r --arg b "$branch" 'first(.[] | select(.head.ref == $b)) | .html_url' <<<"$open")
  echo "a PR for ${target} is already open: ${url}"
  echo "pr-url=${url}" >>"$out"
  exit 0
fi

login=${BUMP_AUTHOR:-}
email=${BUMP_AUTHOR_EMAIL:-}
if [[ -z "$login" ]]; then
  me=$(curl -fsS "${auth[@]}" "${api}/user") || {
    echo "::error::bump-pins.sh: reading /user failed (the token likely lacks the user scope); set the author input to the token's login" >&2
    exit 1
  }
  login=$(jq -r '.login // empty' <<<"$me")
  [[ -n "$email" ]] || email=$(jq -r '.email // empty' <<<"$me")
fi
[[ -n "$login" ]] || {
  echo "::error::bump-pins.sh: no author login" >&2
  exit 1
}
[[ -n "$email" ]] || email="${login}@noreply.${server#*://}"

git checkout -q -B "$branch"
git add -- "${files[@]}"
git -c user.name="$login" -c user.email="$email" commit -q \
  -m "chore(ci): bump ${source} to ${target}" \
  -m "Moves the ${source} action pins from ${older[*]} to ${target}."
# No PR is open for the branch, so a leftover one (a closed bump PR) is deleted rather than
# force-pushed over. An empty extraheader drops the checkout's job token, so the push
# authenticates as the token's user.
curl -sS -o /dev/null -X DELETE "${auth[@]}" "${api}/repos/${BUMP_REPO}/branches/${branch}" || true
git -c "http.${server}/.extraheader=" push -q \
  "https://${login}:${BUMP_TOKEN}@${server#*://}/${BUMP_REPO}.git" "HEAD:refs/heads/${branch}"

compare="https://github.com/${source}/compare/${older[0]}...${target}"
pr=$(jq -n --arg h "$branch" --arg b "$BUMP_BASE" \
  --arg t "chore(ci): bump ${source} to ${target}" \
  --arg d "Moves the ${source} action pins from ${older[*]} to ${target}. Changes: ${compare}" \
  '{head: $h, base: $b, title: $t, body: $d}')
created=$(curl -sS -X POST "${auth[@]}" -H 'Content-Type: application/json' \
  -d "$pr" "${api}/repos/${BUMP_REPO}/pulls")
url=$(jq -r '.html_url // empty' <<<"$created")
[[ -n "$url" ]] || {
  echo "::error::bump-pins.sh: opening the PR failed: $(head -c 300 <<<"$created")" >&2
  exit 1
}
echo "opened ${url}"
echo "pr-url=${url}" >>"$out"

# Close the bump PRs this one supersedes, and delete their branches.
jq -r --arg b "$branch" '.[] | select(.head.ref | test("^ci-tools-v[0-9]")) | select(.head.ref != $b)
  | "\(.number) \(.head.ref)"' <<<"$open" | while read -r num ref; do
  curl -fsS -X PATCH "${auth[@]}" -H 'Content-Type: application/json' \
    -d '{"state":"closed"}' "${api}/repos/${BUMP_REPO}/pulls/${num}" >/dev/null &&
    curl -fsS -X DELETE "${auth[@]}" "${api}/repos/${BUMP_REPO}/branches/${ref}" >/dev/null &&
    echo "closed #${num} (${ref}), superseded by ${target}" ||
    echo "::warning::could not close superseded #${num} (${ref})"
done
