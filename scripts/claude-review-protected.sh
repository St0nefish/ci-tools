#!/usr/bin/env bash
# Lists the protected paths a PR diff touches, one per line (empty when none).
#   usage: claude-review-protected.sh <diff.patch>
# Env: CR_PROTECTED_PATHS: whitespace or comma separated path prefixes (default `.github/ .gitea/`;
#   set but empty: none). A change anywhere under a prefix counts: added, modified, deleted, renamed
#   from or to, copied, or a mode-only change. The check reads the diff's file headers and errs on
#   the safe side: a path that merely looks like a protected one (a file name containing " b/.github/")
#   is also reported. The model's review of such a PR is never an APPROVE.
set -euo pipefail

diff=${1:?diff.patch}
[[ -r "$diff" ]] || { echo "::error::claude-review: cannot read ${diff}" >&2; exit 1; }
paths=${CR_PROTECTED_PATHS-.github/ .gitea/}
for p in $(tr ',' ' ' <<<"$paths"); do
  p=${p#./}
  p=${p#/}
  [[ -n "$p" ]] || continue
  re=$(sed 's/[][\.*^$+?(){}|/]/\\&/g' <<<"$p")
  if grep -qE "^(diff --git \"?a/|--- \"?a/|\+\+\+ \"?b/|rename (from|to) \"?|copy (from|to) \"?)${re}" "$diff" ||
    grep -qE "^diff --git .* \"?b/${re}" "$diff"; then
    echo "$p"
  fi
done
