#!/usr/bin/env bash
# Validates the model's review JSON and turns it into what the poster sends.
#   usage: claude-review-validate.sh <review.json> <diffmap.json> [<protected.txt>]
#   (normalized JSON on stdout; protected.txt lists the protected paths the PR touches, see
#   claude-review-protected.sh, and is empty or absent when it touches none)
# The model's output is untrusted: this accepts only
#   {"verdict": approve|request_changes|comment, "summary": str (1..6000),
#    "findings": [{"path": str, "line": int>=1, "severity": blocking|suggestion|nit,
#                  "body": str (1..2000)}]}   (at most 30 findings, no other fields)
# Exits 1 with the reason on stderr for anything else. Then:
#   - the verdict is derived, not trusted: any finding at or above CR_BLOCK_SEVERITY (blocking,
#     the default; suggestion; or nit) forces request_changes, and request_changes without one is
#     downgraded to comment; an approve is also downgraded to comment
#     (with a note in the summary) when protected.txt is not empty, so a PR that touches CI or other
#     protected paths is never approved by the model;
#   - a finding whose path:line is not on the new side of the diff cannot be an inline comment,
#     so it is folded into the summary instead of dropped;
#   - the text is defused: @mentions (so the review cannot ping people), raw HTML and HTML comments
#     (`<` before a tag, `/`, `!` or `?`, which also stops a forged re-review marker), Markdown
#     images (`![`), inline links and images (`](`) and reference definitions (every `]:`). Nothing
#     the model writes can make a reader's browser fetch a URL; bare URLs stay as plain text (a
#     forge may turn one into a clickable link, which is never fetched on its own).
# Output: {"verdict", "summary", "comments": [{"path","line","position","body"}]}
set -euo pipefail

review=${1:?review.json}
map=${2:?diffmap.json}
protected=${3:-}
block=${CR_BLOCK_SEVERITY:-blocking}
[[ "$block" =~ ^(blocking|suggestion|nit)$ ]] || { echo "::error::claude-review: block-severity must be blocking, suggestion or nit" >&2; exit 1; }
touched='[]'
if [[ -n "$protected" && -s "$protected" ]]; then
  touched=$(jq -R . "$protected" | jq -sc .)
fi

jq -e . "$review" >/dev/null 2>&1 || { echo "::error::claude-review: model output is not JSON" >&2; exit 1; }

jq -c --slurpfile map "$map" --argjson touched "$touched" --arg block "$block" '
  def fail($m): error("invalid review: " + $m);
  def isint: type == "number" and . == floor;
  def rank: {"nit": 1, "suggestion": 2, "blocking": 3}[.];
  def defuse:
      gsub("@(?=[A-Za-z0-9_])"; "@\u200b")
    | gsub("<(?=[A-Za-z/!?])"; "<\u200b")
    | gsub("!\\["; "!\u200b[")
    | gsub("\\]\\s*\\("; "]\u200b(")
    | gsub("\\]:"; "]\u200b:");
  def leak: (.. | strings | select(test("sk-ant-[A-Za-z0-9_-]{10,}"))) | fail("output contains a token-like string");

  (if type == "object" then . else fail("not an object") end)
  | (first(leak), .)
  | (keys - ["verdict", "summary", "findings"]) as $extra
  | (if ($extra | length) > 0 then fail("unknown fields " + ($extra | join(","))) else . end)
  | (
      (if ((["verdict", "summary", "findings"] - keys) | length) > 0 then fail("missing fields") else . end)
    |     if (.verdict | IN("approve", "request_changes", "comment") | not) then fail("bad verdict") else . end
    | if ((.summary | type) != "string") or (.summary | length) < 1 or (.summary | length) > 6000 then fail("summary must be 1..6000 chars") else . end
    | if ((.findings | type) != "array") or (.findings | length) > 30 then fail("findings must be an array of at most 30") else . end
    | .findings[] |= (
        (if type == "object" then . else fail("finding is not an object") end)
        | (if ((keys - ["path", "line", "severity", "body"]) | length) > 0 or ((["path", "line", "severity", "body"] - keys) | length) > 0
           then fail("finding fields must be exactly path,line,severity,body") else . end)
        | (if (.path | type) != "string" or (.path | length) < 1 or (.path | length) > 300 then fail("bad path") else . end)
        | (if (.line | isint | not) or .line < 1 then fail("bad line") else . end)
        | (if (.severity | IN("blocking", "suggestion", "nit") | not) then fail("bad severity") else . end)
        | (if (.body | type) != "string" or (.body | length) < 1 or (.body | length) > 2000 then fail("body must be 1..2000 chars") else . end))
    | ($map[0] | map({key: "\(.path)\u0000\(.line)", value: .position}) | from_entries) as $pos
    | .findings as $f
    | ($f | map(. + {position: ($pos["\(.path)\u0000\(.line)"])})) as $all
    | ($all | map(select(.position != null))) as $inline
    | ($all | map(select(.position == null))) as $folded
    | (if any($f[]; (.severity | rank) >= ($block | rank)) then "request_changes"
       elif .verdict == "request_changes" then "comment"
       else .verdict end) as $v0
    | (if $v0 == "approve" and ($touched | length) > 0 then "comment" else $v0 end) as $verdict
    | (if $v0 == "approve" and $verdict == "comment"
       then "**Not approving:** this PR changes protected paths (" + ($touched | map("`\(.)`") | join(", ")) + "), which need a human review.\n\n"
       else "" end) as $note
    | {
        verdict: $verdict,
        summary: (
          ($note + .summary
           + (if ($folded | length) > 0
              then "\n\n**Findings outside the changed lines**\n"
                   + ($folded | map("- `\(.path):\(.line)` [\(.severity)] \(.body)") | join("\n"))
              else "" end))
          | defuse | .[0:30000]),
        comments: ($inline | map({path, line, position, body: ("**[\(.severity)]** " + .body | defuse)}))
      }
  )
' "$review"
