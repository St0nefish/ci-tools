#!/usr/bin/env bash
# Tests for scripts/no-hosted-linux.sh. Run: bash tests/no-hosted-linux/run.sh
# shellcheck disable=SC2016 # workflow expressions are literal
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
S=$root/scripts/no-hosted-linux.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "${tmp:?}"' EXIT
fails=0 count=0

check() { # check <want exit> <name> <line> [file under .github]
  local want=$1 name=$2 line=$3 file=${4:-workflows/w.yml} rc=0
  count=$((count + 1))
  local d=$tmp/$count
  mkdir -p "$d/.github/$(dirname "$file")"
  printf 'jobs:\n%s\n' "$line" >"$d/.github/$file"
  "$S" "$d" >"$d/out" || rc=$?
  if ((rc != want)) || { ((want == 1)) && ! grep -q "^\.github/$file:2:" "$d/out"; }; then
    fails=$((fails + 1))
    echo "FAIL: $name (exit $rc, want $want)"
    sed 's/^/    /' "$d/out"
  fi
}

check 1 "latest" '    runs-on: ubuntu-latest'
check 1 "version" '    runs-on: ubuntu-24.04'
check 1 "arm" '    runs-on: ubuntu-24.04-arm'
check 1 "slim" '    runs-on: ubuntu-slim'
check 1 "labels are case-insensitive" '    runs-on: Ubuntu-Latest'
check 1 "quoted" '    runs-on: "ubuntu-latest"'
check 1 "flow list" '    runs-on: [ubuntu-latest]'
check 1 "matrix" '        os: [macos-latest,ubuntu-22.04]'
check 1 "ternary" "    runs-on: \${{ github.actor == 'x' && 'self-hosted' || 'ubuntu-latest' }}"
check 1 "input default" '        default: ubuntu-latest'
check 1 "JSON" "    runs-on: \${{ fromJSON('{\"r\":\"ubuntu-latest\"}').r }}"
check 1 "composed version" '    runs-on: ubuntu-${{ matrix.v }}'
check 1 "format()" "    runs-on: \${{ format('ubuntu-{0}', matrix.v) }}"
check 1 "before a comment" '    runs-on: ubuntu-latest # paid'
check 1 ".yaml extension" '    runs-on: ubuntu-latest' workflows/w.yaml
check 1 "composite action" '        default: ubuntu-latest' actions/a/b/action.yml

check 0 "self-hosted" '    runs-on: self-hosted'
check 0 "self-hosted list" '    runs-on: [self-hosted, linux, x64]'
check 0 "macOS and Windows" '        os: [macos-latest, windows-latest]'
check 0 "comment line" '    # was runs-on: ubuntu-latest'
check 0 "trailing comment" '    runs-on: self-hosted # not ubuntu-latest'
check 0 "image tag" '    image: example/runner:ubuntu-24.04'
check 0 "a guard's own pattern" "        run: grep -rE 'ubuntu-(latest|[0-9])' ."
check 0 "not a YAML file" '    runs-on: ubuntu-latest' workflows/notes.md

mkdir "$tmp/empty"
count=$((count + 2))
"$S" "$tmp/empty" || {
  fails=$((fails + 1))
  echo "FAIL: a checkout without workflows passes"
}
"$S" "$tmp/missing" 2>/dev/null
(($? == 2)) || {
  fails=$((fails + 1))
  echo "FAIL: a missing directory is an error"
}

echo "no-hosted-linux: $((count - fails))/$count passed"
((fails == 0))
