#!/usr/bin/env bash
# Old name of agent-review-protected.sh, kept so callers pinned to it keep working; removed in a later major.
exec bash "$(dirname "${BASH_SOURCE[0]}")/agent-review-protected.sh" "$@"
