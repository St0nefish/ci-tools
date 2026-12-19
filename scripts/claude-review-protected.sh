#!/usr/bin/env bash
# Lists the protected paths a PR diff touches, one per line (empty when none).
#   usage: claude-review-protected.sh <diff.patch>
# Env: CR_PROTECTED_PATHS: whitespace or comma separated path prefixes (default `.github/ .gitea/`;
#   set but empty: none). A change anywhere under a prefix counts: added, modified, deleted, renamed
#   from or to, copied, or a mode-only change. The check reads the diff's file headers and errs on
#   the safe side: a path that merely looks like a protected one (a file name containing " b/.github/")
#   is also reported. The model's review of such a PR is never an APPROVE.
#   The repository guidance files (CR_REPO_GUIDANCE, see cr_guidance_paths in claude-review-lib.sh)
#   are always protected as well, whatever CR_PROTECTED_PATHS says: the guidance steers every later
#   review, so a change to it needs a human.
set -euo pipefail
# shellcheck source=scripts/claude-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/claude-review-lib.sh"

diff=${1:?diff.patch}
[[ -r "$diff" ]] || { echo "::error::claude-review: cannot read ${diff}" >&2; exit 1; }
paths=${CR_PROTECTED_PATHS-.github/ .gitea/}
guidance=$(cr_guidance_paths) || exit 1
declare -A done_=()
set -f # entries are literal prefixes, never globs
for p in $(tr ',' ' ' <<<"$paths") $guidance; do
  [[ -z "${done_[$p]:-}" ]] || continue
  done_[$p]=1
  p=${p#./}
  p=${p#/}
  [[ -n "$p" ]] || continue
  entry=$p
  p=${p%/} # the entry itself (a file or symlink named .github) and anything under it
  [[ -n "$p" ]] || continue
  # shellcheck disable=SC2001
  re=$(sed 's/[][\.*^$+?(){}|]/\\&/g' <<<"$p")
  end='(/|"| |$)'
  if grep -qE "^(diff --git \"?a/|--- \"?a/|\+\+\+ \"?b/|rename (from|to) \"?|copy (from|to) \"?)${re}${end}" "$diff" ||
    grep -qE "^diff --git .* \"?b/${re}${end}" "$diff"; then
    echo "$entry"
  fi
done
