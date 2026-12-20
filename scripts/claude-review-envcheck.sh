#!/usr/bin/env bash
# Runs the selected backend's runner check (its manifest's `envcheck`, a script beside the adapter),
# e.g. one that fails when an API credential on the runner would make the CLI bill something other
# than the account the operator chose. A backend without one passes. Selection as in the model step
# (cr_backend: CR_BACKEND_ADAPTER, CR_BACKEND or the default backend).
set -euo pipefail
# shellcheck source=scripts/claude-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/claude-review-lib.sh"
cr_backend || { echo "::error::claude-review: ${cr_backend_error}" >&2; exit 1; }
check=$(jq -r '.envcheck // ""' "$cr_manifest")
if [[ -z "$check" ]]; then
  echo "backend ${cr_backend_name}: no runner check"
  exit 0
fi
[[ "$check" =~ ^[A-Za-z0-9._-]+\.sh$ ]] || { echo "::error::claude-review: backend ${cr_backend_name}: bad envcheck name" >&2; exit 1; }
exec bash "$(dirname "$cr_adapter")/$check"
