#!/usr/bin/env bash
# Validates the model's review JSON and turns it into what the poster sends.
#   usage: claude-review-validate.sh <review.json> <diffmap.json>   (normalized JSON on stdout)
# The model's output is untrusted: this accepts only
#   {"verdict": approve|request_changes|comment, "summary": str (1..6000),
#    "findings": [{"path": str, "line": int>=1, "severity": blocking|suggestion|nit,
#                  "body": str (1..2000)}]}   (at most 30 findings, no other fields)
# Exits 1 with the reason on stderr for anything else. Then:
#   - the verdict is derived, not trusted: any `blocking` finding forces request_changes, and
#     request_changes without one is downgraded to comment;
#   - a finding whose path:line is not on the new side of the diff cannot be an inline comment,
#     so it is folded into the summary instead of dropped;
#   - @mentions are defused (zero-width space) so the review cannot ping people.
# Output: {"verdict", "summary", "comments": [{"path","line","position","body"}]}
set -euo pipefail

review=${1:?review.json}
map=${2:?diffmap.json}

jq -e . "$review" >/dev/null 2>&1 || { echo "::error::claude-review: model output is not JSON" >&2; exit 1; }

jq -c --slurpfile map "$map" '
  def fail($m): error("invalid review: " + $m);
  def isint: type == "number" and . == floor;
  def defuse: gsub("@(?=[A-Za-z0-9_])"; "@\u200b") | gsub("<!--"; "<!\u200b--");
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
    | (if any($f[]; .severity == "blocking") then "request_changes"
       elif .verdict == "request_changes" then "comment"
       else .verdict end) as $verdict
    | {
        verdict: $verdict,
        summary: (
          (.summary
           + (if ($folded | length) > 0
              then "\n\n**Findings outside the changed lines**\n"
                   + ($folded | map("- `\(.path):\(.line)` [\(.severity)] \(.body)") | join("\n"))
              else "" end))
          | defuse | .[0:30000]),
        comments: ($inline | map({path, line, position, body: ("**[\(.severity)]** " + .body | defuse)}))
      }
  )
' "$review"
