#!/usr/bin/env bash
# Fails when the runner carries an API credential. `claude -p` prefers these to the
# subscription token, so the job would silently bill the API instead.
set -euo pipefail
bad=()
for v in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL CLAUDE_CODE_USE_BEDROCK \
  CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY; do
  [[ -z "${!v:-}" ]] || bad+=("$v")
done
for f in /etc/claude-code/managed-settings.json "${HOME:-/nonexistent}/.claude/settings.json" "${HOME:-/nonexistent}/.claude/settings.local.json"; do
  if [[ -f "$f" ]] && jq -e '.apiKeyHelper // .env.ANTHROPIC_API_KEY // .env.ANTHROPIC_AUTH_TOKEN' "$f" >/dev/null 2>&1; then
    bad+=("apiKeyHelper/API key in $f")
  fi
done
if ((${#bad[@]})); then
  echo "::error::claude-review: API credentials present on the runner (${bad[*]}); claude -p would bill the API instead of the subscription" >&2
  exit 1
fi
echo "no API credentials in the runner environment"
