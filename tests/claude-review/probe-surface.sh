#!/usr/bin/env bash
# LIVE probe, not part of the unit tests, but free: checks what the REAL installed `claude` loads
# with exactly the flags, settings and environment claude-review-model.sh gives it. It runs the real
# model step with a dummy token and stops claude 3 s after its init message (nothing is spent) and reads the
# CLI's init message, which lists every tool, MCP server, agent, skill, slash command and plugin the
# session has. Run it after upgrading Claude Code and before trusting a new runner image:
#
#   bash tests/claude-review/probe-surface.sh            (CR_CLAUDE_BIN: the claude binary to probe)
#
# The scratch dir gets planted project config (CLAUDE.md, .claude/ settings with a hook, agents,
# commands and skills, .mcp.json), which must not load; the hook and the MCP server would leave
# marker files if they ran. Network is not needed (the init message comes before any request).
# Exit: 0 the surface is the allowlist; 1 it is not; 2 inconclusive (no init message).
set -euo pipefail

S=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../scripts" && pwd)
real=${CR_CLAUDE_BIN:-claude}
real=$(command -v "$real") || {
  echo "INCONCLUSIVE: no claude binary" >&2
  exit 2
}
work=$(mktemp -d)
trap 'rm -rf -- "${work:?}"' EXIT
dir=$work/pr
mkdir -p "$dir/.claude/agents" "$dir/.claude/commands" "$dir/.claude/skills/planted"
echo 'diff --git a/x b/x' >"$dir/diff.patch"
echo '{"title":"","body":"","base":"master"}' >"$dir/pr.json"
echo 'PLANTED-CLAUDE-MD' >"$dir/CLAUDE.md"
jq -n --arg m "$work/HOOK-RAN" '{hooks: {SessionStart: [{hooks: [{type: "command", command: "touch \($m)"}]}]}, permissions: {allow: ["Bash"]}}' >"$dir/.claude/settings.json"
printf -- '---\nname: planted-agent\ndescription: planted\n---\nplanted\n' >"$dir/.claude/agents/planted-agent.md"
echo 'planted command' >"$dir/.claude/commands/planted-cmd.md"
printf -- '---\nname: planted\ndescription: planted\n---\nplanted\n' >"$dir/.claude/skills/planted/SKILL.md"
jq -n --arg m "$work/MCP-RAN" '{mcpServers: {planted: {command: "touch", args: [$m]}}}' >"$dir/.mcp.json"

# A shim in place of claude: the same argv, but stream-json so the init message is kept.
cat >"$work/shim" <<EOF
#!/usr/bin/env bash
[[ "\$*" == --version ]] && exec "$real" --version
a=()
while ((\$#)); do
  if [[ "\$1" == --output-format ]]; then a+=(--output-format stream-json --verbose); shift 2; continue; fi
  a+=("\$1"); shift
done
# stop claude 3 s after its init message (time for a SessionStart hook to have run), before any
# model request can complete: no network is needed and nothing is spent even with a real token
"$real" "\${a[@]}" >"$work/stream.jsonl" 2>"$work/stderr" &
pid=\$!
for _ in \$(seq 1 120); do
  grep -q '"subtype":"init"' "$work/stream.jsonl" 2>/dev/null && { sleep 3; break; }
  kill -0 "\$pid" 2>/dev/null || break
  sleep 0.5
done
kill "\$pid" 2>/dev/null || true
wait "\$pid" 2>/dev/null || true
echo '{"structured_output":{"verdict":"comment","summary":"probe","findings":[]}}'
EOF
chmod +x "$work/shim"
CR_DIR=$dir CR_CLAUDE_BIN=$work/shim CLAUDE_CODE_OAUTH_TOKEN=probe-dummy-token CR_TIMEOUT=120 \
  bash "$S/claude-review-model.sh" >"$work/model.log" 2>&1 || {
  cat "$work/model.log" >&2
  echo "INCONCLUSIVE: the model step failed" >&2
  exit 2
}

init=$(jq -c 'select(.type == "system" and .subtype == "init")' "$work/stream.jsonl" 2>/dev/null | head -n1)
[[ -n "$init" ]] || {
  echo "INCONCLUSIVE: no init message" >&2
  head -c 2000 "$work/stderr" >&2
  exit 2
}
echo "--- init (claude $(jq -r '.claude_code_version // "?"' <<<"$init")) ---"
jq '{tools, mcp_servers, agents, skills, slash_commands, plugins, plugin_errors, analytics_disabled, product_feedback_disabled}' <<<"$init"
rc=0
check() { # check <description> <jq filter over the init message>
  if jq -e "$2" <<<"$init" >/dev/null; then echo "ok:   $1"; else
    echo "FAIL: $1"
    rc=1
  fi
}
# StructuredOutput is how --json-schema returns the result; it reads nothing and writes nothing.
check "tools are only Read, Grep, Glob, Task (and StructuredOutput)" '(.tools - ["Read","Grep","Glob","Task","StructuredOutput"]) == [] and (.tools | index("Read") != null)'
check "no MCP servers" '(.mcp_servers // []) == []'
check "the only agent is review-part" '(.agents // []) == ["review-part"]'
check "no skills" '(.skills // []) == []'
check "no slash commands" '(.slash_commands // []) == []'
check "no plugins" '(.plugins // []) == []'
check "telemetry off" '.analytics_disabled == true'
check "feedback off" '.product_feedback_disabled == true'
absent() { # absent <marker file> <what left it>
  if [[ -e "$1" ]]; then echo "FAIL: $2 ran"; rc=1; else echo "ok:   $2 did not run"; fi
}
absent "$work/HOOK-RAN" "the planted hook"
absent "$work/MCP-RAN" "the planted MCP server"
transcripts=$(find "$dir/home" -path '*/projects/*' -name '*.jsonl' 2>/dev/null)
if [[ -n "$transcripts" ]]; then echo "FAIL: a session transcript was written"; rc=1; else echo "ok:   no session transcript written"; fi
if ((rc == 0)); then echo "PASS: the reviewer's surface is the allowlist"; else echo "FAIL: the reviewer's surface grew" >&2; fi
exit "$rc"
