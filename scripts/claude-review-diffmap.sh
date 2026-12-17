#!/usr/bin/env bash
# Reads a unified diff on stdin and prints a JSON array of every line that exists on the new
# side of the diff (added or context lines), the only lines an inline review comment can
# anchor to:
#   [{"path": "a/b.txt", "line": 12, "position": 5}, ...]
# `line` is the file line number (what Gitea's new_position takes); `position` is GitHub's diff
# position: lines counted down from the first `@@` header of that file (the line after it is 1,
# later hunk headers and `\ No newline` markers count as lines). Removed lines, deleted and
# binary files carry no new-side line and are not listed.
# Hunk line counts drive the parse, so file content that looks like `+++ b/x` is not mistaken
# for a header.
set -euo pipefail

awk '
function emit() { printf "%s\t%d\t%d\n", path, newl, pos }
/^diff --git / && remold <= 0 && remnew <= 0 { path = ""; pos = 0; first = 1; next }
remold > 0 || remnew > 0 {
  c = substr($0, 1, 1)
  pos++
  if (c == "+")      { newl++; remnew--; if (path != "") emit() }
  else if (c == " ") { newl++; remnew--; remold--; if (path != "") emit() }
  else if (c == "-") { remold-- }
  # "\ No newline at end of file": counts as a position, not as a line
  next
}
/^\+\+\+ / {
  p = substr($0, 5); sub(/\t.*/, "", p); gsub(/^"|"$/, "", p)
  if (p == "/dev/null") path = ""; else { sub(/^b\//, "", p); path = p }
  next
}
/^@@ / {
  if (!first) pos++
  first = 0
  o = $2; n = $3
  sub(/^-/, "", o); sub(/^\+/, "", n)
  split(o, oa, ","); split(n, na, ",")
  remold = (oa[2] == "" ? 1 : oa[2]); remnew = (na[2] == "" ? 1 : na[2])
  newl = na[1] - 1
  next
}
' | jq -Rsc '[split("\n")[] | select(length > 0) | split("\t")
  | {path: .[0], line: (.[1] | tonumber), position: (.[2] | tonumber)}]'
