#!/usr/bin/env bash
# Finds GitHub-hosted Linux runner labels in a checkout's workflows and composite actions.
# Usage: no-hosted-linux.sh [root]   (default: the current directory)
# Prints one "<path>:<line>:<text>" per hit; exit 0 none, 1 hits, 2 usage or read error.
#
# Any mention outside a comment counts, not only runs-on: a label also reaches a job through a
# matrix, an input default or an expression. Labels are case-insensitive on GitHub. A name after
# ":", "/", "." , "-" or a word character is an image tag or a file name, not a label. A label
# built at run time from parts this cannot see is caught by hosted-watch.sh, which reads real jobs.
set -euo pipefail

root=${1:-.}
[[ -d "$root" ]] || { echo "no such directory: $root" >&2; exit 2; }

files=()
for dir in "$root/.github/workflows" "$root/.github/actions"; do
  [[ -d "$dir" ]] || continue
  while IFS= read -r -d '' f; do files+=("$f"); done \
    < <(find "$dir" \( -type f -o -type l \) \( -iname '*.yml' -o -iname '*.yaml' \) -print0 | sort -z)
done
((${#files[@]})) || exit 0

hits=0
for f in "${files[@]}"; do
  out=$(awk -v path="${f#"$root"/}" '
    {
      line = $0
      sub(/(^|[ \t])#.*$/, "", line)
      if (tolower(line) ~ /(^|[^-a-z0-9_.\/:])ubuntu-(latest|slim|[0-9]|[$][{][{]|[{][0-9])/) {
        sub(/^[ \t]+/, "", line)
        printf "%s:%d:%s\n", path, FNR, line
      }
    }' "$f") || exit 2
  [[ -z "$out" ]] || { printf '%s\n' "$out"; hits=1; }
done
exit "$hits"
