#!/usr/bin/env bash
# Spend gate: decides whether this event may start a review. Fails closed.
#
# A review spends the owner's Claude account, so it runs only when the forge-set event fields
# (which PR content cannot spoof) say so:
#   - the event is the labeling of CR_LABEL (default claude-review), by a login in
#     CR_ALLOWED_LABELERS, and
#   - the labeller is also in CR_ANY_AUTHOR_LABELERS (the owner opting a friend's PR in), or the
#     PR author is in CR_ALLOWED_AUTHORS (a bot may only trigger reviews of its own PRs), and
#   - if CR_ALLOWED_HEAD_PREFIX is set, the head branch starts with it.
# Empty CR_ALLOWED_LABELERS or CR_ALLOWED_AUTHORS is a configuration error (exit 1), never a pass.
# Logins compare case-insensitively. A non-match exits 0 with run=false so the caller's later
# steps are skipped; no token is read here.
#
# Env: CR_FORGE (github|gitea|auto: auto reads GITEA_ACTIONS), CR_SENDER, CR_AUTHOR, CR_HEAD_REF, CR_ALLOWED_LABELERS, CR_ALLOWED_AUTHORS,
#      CR_ANY_AUTHOR_LABELERS, CR_ALLOWED_HEAD_PREFIX, CR_LABEL, CR_EVENT_LABEL, CR_EVENT_ACTION (labeled, or Gitea's label_updated), CR_EVENT_ADDED_LABELS (comma separated; Gitea). Outputs: run, forge.
set -euo pipefail
# shellcheck source=scripts/claude-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/claude-review-lib.sh"

forge=${CR_FORGE:-auto}
if [[ "$forge" == auto ]]; then
  [[ "${GITEA_ACTIONS:-}" == true ]] && forge=gitea || forge=github
fi
[[ "$forge" == github || "$forge" == gitea ]] || { echo "::error::claude-review: forge must be github, gitea or auto" >&2; exit 1; }
cr_out forge "$forge"

mapfile -t labelers < <(cr_list "${CR_ALLOWED_LABELERS:-}")
mapfile -t authors < <(cr_list "${CR_ALLOWED_AUTHORS:-}")
mapfile -t anyauthor < <(cr_list "${CR_ANY_AUTHOR_LABELERS:-}")

if ((${#labelers[@]} == 0 || ${#authors[@]} == 0)); then
  echo "::error::claude-review: allowed-labelers and allowed-authors are required and must not be empty" >&2
  cr_out run false
  exit 1
fi

in_list() { # in_list <needle> <items...>
  local n=$1 i
  shift
  for i in "$@"; do [[ "$i" == "$n" ]] && return 0; done
  return 1
}

sender=${CR_SENDER,,}
author=${CR_AUTHOR,,}
deny() {
  echo "::notice::claude-review skipped: $1"
  cr_out run false
  exit 0
}

[[ -n "$sender" && -n "$author" ]] || deny "the event carries no labeller or PR author"
# GitHub: action `labeled` with the label in .label.name. Gitea 1.26: action `label_updated` (also
# sent when a label is removed) with the labels in .changes.added_labels, and no .label.
label=${CR_LABEL:-claude-review}
case "${CR_EVENT_ACTION:-}" in
  labeled) [[ "${CR_EVENT_LABEL:-}" == "$label" ]] || deny "the event label is not '${label}'" ;;
  label_updated)
    mapfile -t added < <(tr ',' '\n' <<<"${CR_EVENT_ADDED_LABELS:-}")
    in_list "$label" "${added[@]}" || deny "'${label}' was not added by this event"
    ;;
  *) deny "the event is not a labeling" ;;
esac
in_list "$sender" "${labelers[@]}" || deny "'${sender}' may not request a review"
if ! in_list "$sender" "${anyauthor[@]}" && ! in_list "$author" "${authors[@]}"; then
  deny "'${sender}' may only request reviews of PRs by: ${authors[*]}"
fi
if [[ -n "${CR_ALLOWED_HEAD_PREFIX:-}" && "${CR_HEAD_REF:-}" != "${CR_ALLOWED_HEAD_PREFIX}"* ]]; then
  deny "head branch '${CR_HEAD_REF:-}' does not start with '${CR_ALLOWED_HEAD_PREFIX}'"
fi
echo "claude-review: ${sender} may review this PR by ${author}"
cr_out run true
