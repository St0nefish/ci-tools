#!/usr/bin/env bash
# Validates the model's review JSON, computes the verdict and renders what the poster sends.
#   usage: agent-review-validate.sh <review.json> <diffmap.json> [<protected.txt>]
#   (normalized JSON on stdout; protected.txt lists the protected paths the PR touches, see
#   agent-review-protected.sh, and is empty or absent when it touches none)
# Env: CR_BLOCK_SEVERITY (blocking | suggestion | nit), CR_ROUND and CR_HEAD_SHA (the heading; set
#   by the post step), CR_PRIOR_FINDINGS_FILE, CR_CREDENTIAL_PATTERN (the reviewer's own credential shape, a regex: any match
#   rejects the review; default: the backend manifest's credential_pattern, see cr_backend, also when
#   set but empty), CR_REDACT_PATTERNS (extra
#   regexes, one per line, replaced with [redacted] on top of the built-in token shapes).
#
# Input: review.json schema_version 2 (agent-review-prompt.sh REVIEW_SCHEMA plus the version the
# model step adds). The model's output is untrusted. Structural errors reject the review (exit 1, the
# reason on stderr): a missing or unknown field, a wrong type, a bad enum, more than 20 findings, a
# finding path that is empty, over 300 characters or holds a control character or backtick, a line
# that is not an integer >= 1, an empty summary, title or body. Over-length text is cut instead
# (… appended): summary, security.notes and quality_notes at 1500, a gap body at 400, a finding
# title at its first newline or 120, a finding body at 1500; gaps past 8 and nits past 5 are dropped
# (never a suggestion or blocking finding).
#
# The verdict is computed here, deterministically; model prose never decides it:
#   request_changes  any finding at or above CR_BLOCK_SEVERITY        reason blocking_findings
#                    security.status suspicious (even with no finding) reason security_suspicious
#                    an earlier blocking finding marked present      reason earlier_finding_unfixed
#   else comment     a protected path is touched                       reason protected_paths
#                    coverage partial                                  reason partial_coverage
#                    security.status needs_human                       reason security_needs_human
#                    an earlier blocking finding not marked at all     reason earlier_finding_unaddressed
#                    the model's own verdict is not approve, and no
#                    other reason applies                              reason reviewer_withheld
#   else approve.
# The model's verdict is a cross-check: it can withhold an approve, never block or approve alone.
#
# Earlier findings: with CR_PRIOR_FINDINGS_FILE (see cr_prior_findings) the review also carries
# "prior": [{id, status: fixed|present}], one per listed id. Unknown ids are ignored.
#
# Rendering: headings, labels, counts and the verdict line are fixed strings; model text appears
# only in its sections and is made inert first: control and format characters (zero-width, soft
# hyphen, bidirectional, tag characters, fillers, variation selectors) stripped before the
# credential check; token shapes redacted; a line that starts with # or > escaped, every fence-like
# line (``` or ~~~, any length or indentation) escaped so model text has no code blocks, a line of
# only = or - and a thematic break escaped; @mentions, raw HTML and HTML comments (so no forged re-review
# marker), Markdown images, inline links and reference definitions defused. A title is one line
# with Markdown escaped. A finding path appears in backticks only when it is a file of the diff,
# else as escaped plain text. A finding whose path:line is not on the new side of the diff cannot
# be an inline comment, so it is listed in the review body with its text instead of dropped.
# The body is cut to 60000 characters (CR_REVIEW_BODY_MAX, for tests) from the end of the model text,
# with a note; the footer always stays.
# Output: {"verdict", "reasons", "summary", "comments": [{"path","line","position","body"}]}
set -euo pipefail
# shellcheck source=scripts/agent-review-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/agent-review-lib.sh"

review=${1:?review.json}
map=${2:?diffmap.json}
protected=${3:-}
err() {
  echo "::error::agent-review: $*" >&2
  exit 1
}
block=${CR_BLOCK_SEVERITY:-blocking}
[[ "$block" =~ ^(blocking|suggestion|nit)$ ]] || err "block-severity must be blocking, suggestion or nit"
round=${CR_ROUND:-}
[[ "$round" =~ ^[0-9]{1,6}$ ]] || round=""
head=${CR_HEAD_SHA:-}
[[ "$head" =~ ^[0-9a-f]{7,64}$ ]] || head=""
# set and non-empty overrides; empty or unset is the backend manifest's pattern (an empty value never
# turns the check off)
if [[ -n "${CR_CREDENTIAL_PATTERN:-}" ]]; then
  cred=$CR_CREDENTIAL_PATTERN
else
  cr_backend || err "$cr_backend_error"
  cred=$(jq -r '.credential_pattern // ""' "$cr_manifest")
fi
# no pattern: a regex that never matches (an empty one would match everything)
[[ -n "$cred" ]] || cred='$.^'
max=${CR_REVIEW_BODY_MAX:-60000} # the review body cap (GitHub's limit is 65536); lower only in tests
if ! [[ "$max" =~ ^[0-9]{4,5}$ ]] || ((max < 1000 || max > 60000)); then err "CR_REVIEW_BODY_MAX must be 1000..60000"; fi
touched='[]'
if [[ -n "$protected" && -s "$protected" ]]; then
  touched=$(jq -R . "$protected" | jq -sc .)
fi
# Token shapes replaced with [redacted] wherever the model wrote them: private-key headers and
# common provider and forge token prefixes. A bare 40-hex forge token looks like a commit SHA and
# cannot be told apart; confinement is the defence there.
redact='[
  "-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----",
  "\\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}",
  "\\bgithub_pat_[A-Za-z0-9_]{30,}",
  "\\bglpat-[A-Za-z0-9_-]{20,}",
  "\\b(AKIA|ASIA)[0-9A-Z]{16}\\b",
  "\\bxox[abprs]-[A-Za-z0-9-]{10,}",
  "\\bsk-(proj-|live_|test_)?[A-Za-z0-9_-]{20,}",
  "\\b(sk|rk)_live_[A-Za-z0-9]{20,}",
  "\\bAIza[0-9A-Za-z_-]{35}",
  "\\bnpm_[A-Za-z0-9]{36}",
  "\\bhf_[A-Za-z0-9]{30,}",
  "\\beyJ[A-Za-z0-9_-]{10,}\\.eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}"
]'
if [[ -n "${CR_REDACT_PATTERNS:-}" ]]; then
  redact=$(jq -c --arg x "$CR_REDACT_PATTERNS" '. + ($x | split("\n") | map(select(length > 0)))' <<<"$redact")
fi
jq -n --argjson r "$redact" --arg c "$cred" '$r[], $c | test(.)' >/dev/null 2>&1 || err "a credential or redaction pattern is not a valid regex"

prior='[]'
if [[ -n "${CR_PRIOR_FINDINGS_FILE:-}" ]]; then
  prior=$(cr_prior_findings "$CR_PRIOR_FINDINGS_FILE") || err "the earlier findings file cannot be read"
fi

jq -e . "$review" >/dev/null 2>&1 || err "model output is not JSON"

jq -c --slurpfile map "$map" --argjson touched "$touched" --arg block "$block" --arg round "$round" \
  --arg head "$head" --argjson prior "$prior" --arg cred "$cred" --argjson redact "$redact" --argjson max "$max" '
  def fail($m): error("invalid review: " + $m);
  def isint: type == "number" and . == floor;
  def rank: {"nit": 1, "suggestion": 2, "blocking": 3}[.];
  def exact($k; $what): if type == "object" and (keys == ($k | sort)) then . else fail($what + " must have exactly the fields " + ($k | join(","))) end;
  def str($what): if type == "string" then . else fail($what + " must be a string") end;
  def nonempty($what): str($what) | if length > 0 then . else fail($what + " must not be empty") end;
  def oneof($vals; $what): if type == "string" and IN($vals[]) then . else fail("bad " + $what) end;

  # text hygiene
  # control and format characters (\p{Cf}: soft hyphen, zero-width, bidirectional, tag characters,
  # ...), Hangul and Khmer fillers, the combining grapheme joiner and variation selectors
  def invisible: gsub("[\\p{Cf}\\x{00}-\\x{08}\\x{0b}-\\x{1f}\\x{7f}-\\x{9f}\\x{00ad}\\x{034f}\\x{061c}\\x{115f}\\x{1160}\\x{17b4}\\x{17b5}\\x{180b}-\\x{180f}\\x{200b}-\\x{200f}\\x{2028}-\\x{202e}\\x{2060}-\\x{206f}\\x{3164}\\x{fe00}-\\x{fe0f}\\x{feff}\\x{ffa0}\\x{e0000}-\\x{e007f}\\x{e0100}-\\x{e01ef}]"; "");
  def scrub: reduce $redact[] as $re (invisible; gsub($re; "[redacted]"));
  def cut($n): if length > $n then .[0:($n - 1)] + "…" else . end;
  def defuse:
      gsub("@(?=[A-Za-z0-9_])"; "@\u200b")
    | gsub("<(?=[A-Za-z/!?])"; "<\u200b")
    | gsub("!\\["; "!\u200b[")
    | gsub("\\]\\s*\\("; "]\u200b(")
    | gsub("\\]:"; "]\u200b:");
  # a block of model text: no line may open a heading, a quote or a code block, or underline the
  # line above it into a heading. Every fence-like line (``` or ~~~, any length, any indentation) is
  # escaped, so model text gets no code blocks at all; so is a line of only = or - (a setext
  # underline) and a thematic break.
  def block:
      split("\n")
      | map(sub("^(?<s>[ \t]*)(?<m>`{3,}|~{3,}|#|>)"; "\(.s)\\\(.m)")
          | if test("^[ \t]*(=+|-+|([-*_][ \t]*){3,})[ \t]*$") then sub("^(?<s>[ \t]*)"; "\(.s)\\") else . end)
      | join("\n") | defuse;
  def indent: split("\n") | join("\n  ");
  # one line of model text, every Markdown character escaped
  def inline: split("\n")[0] | gsub("(?<c>[\\\\`*_\\[\\]<>#|~!])"; "\\\(.c)") | defuse;

  (if type == "object" then . else fail("not an object") end)
  # the reviewer'"'"'s own credential anywhere (even with invisible characters inside) rejects the review
  | (if any(.. | strings; test($cred) or (invisible | test($cred))) then fail("output contains a token-like string") else . end)
  # "prior" exists only when earlier findings were given; left out, none of them is accounted for
  | (if ($prior | length) > 0 and type == "object" and (has("prior") | not) then .prior = [] else . end)
  | exact(["schema_version", "verdict", "coverage", "summary", "security", "quality_notes", "gaps", "findings"]
      + (if ($prior | length) > 0 then ["prior"] else [] end); "the review")
  | (if ($prior | length) > 0
     then .prior |= (if type == "array" and length <= 200 then . else fail("prior must be an array") end
       | map(exact(["id", "status"]; "a prior entry") | (.id | str("prior id")) as $_
           | .status |= oneof(["fixed", "present"]; "prior status")))
     else . end)
  | (if .schema_version == 2 then . else fail("schema_version must be 2") end)
  | .verdict |= oneof(["approve", "request_changes", "comment"]; "verdict")
  | .coverage |= oneof(["full", "partial"]; "coverage")
  | .summary |= (nonempty("summary") | scrub | nonempty("summary") | cut(1500))
  | .security |= (exact(["status", "notes"]; "security")
      | .status |= oneof(["clear", "needs_human", "suspicious"]; "security status")
      | .notes |= (str("security notes") | scrub | cut(1500)))
  | .quality_notes |= (str("quality_notes") | scrub | cut(1500))
  | .gaps |= (if type == "array" then . else fail("gaps must be an array") end
      | map(exact(["kind", "body"]; "a gap")
          | .kind |= oneof(["missing_tests", "missing_docs", "feature_gap"]; "gap kind")
          | .body |= (nonempty("gap body") | scrub | nonempty("gap body") | cut(400)))
      | .[0:8])
  | .findings |= (if type == "array" and length <= 20 then . else fail("findings must be an array of at most 20") end
      | map(exact(["path", "line", "severity", "category", "title", "body"]; "a finding")
          | .path |= (nonempty("path") | if length > 300 or test("[\\x{00}-\\x{1f}\\x{7f}`]") then fail("bad path") else . end)
          | (if (.line | isint | not) or .line < 1 then fail("bad line") else . end)
          | .severity |= oneof(["blocking", "suggestion", "nit"]; "severity")
          | .category |= oneof(["security", "correctness", "data_loss", "concurrency", "compatibility", "tests", "docs", "quality"]; "category")
          | .title |= (nonempty("title") | scrub | (split("\n") | map(select(test("\\S"))) | .[0] // "") | nonempty("title") | cut(120))
          | .body |= (nonempty("body") | scrub | nonempty("body") | cut(1500)))
      # nits past the fifth are dropped; suggestions and blocking findings never are
      | reduce .[] as $f ({n: 0, out: []};
          if $f.severity == "nit" then (if .n < 5 then .out += [$f] else . end) | .n += 1 else .out += [$f] end)
      | .out)

  # ---------------------------------------------------------------- the verdict
  | (.findings | map(select((.severity | rank) >= ($block | rank)))) as $blockers
  # every earlier open blocking finding, by id: "present" wins over "fixed"; no entry is unaddressed
  | (.prior // []) as $said
  | ($prior | map(. as $p | [$said[] | select(.id == $p.id) | .status] as $st
      | $p + {status: (if $st | index("present") then "present" elif $st | index("fixed") then "fixed" else "unaddressed" end)})) as $earlier
  | ([$earlier[] | select(.status == "present")]) as $unfixed
  | ([$earlier[] | select(.status == "unaddressed")]) as $unaddressed
  | ([if ($blockers | length) > 0 then "blocking_findings" else empty end,
      if ($unfixed | length) > 0 then "earlier_finding_unfixed" else empty end,
      if .security.status == "suspicious" then "security_suspicious" else empty end]) as $rc
  | ([if ($touched | length) > 0 then "protected_paths" else empty end,
      if .coverage == "partial" then "partial_coverage" else empty end,
      if .security.status == "needs_human" then "security_needs_human" else empty end,
      if ($unaddressed | length) > 0 then "earlier_finding_unaddressed" else empty end]) as $cm0
  | ($cm0 + (if .verdict != "approve" and ($rc | length) == 0 and ($cm0 | length) == 0 then ["reviewer_withheld"] else [] end)) as $cm
  | (if ($rc | length) > 0 then "request_changes" elif ($cm | length) > 0 then "comment" else "approve" end) as $verdict

  # ---------------------------------------------------------------- placement
  | ($map[0] | map({key: "\(.path)\u0000\(.line)", value: .position}) | from_entries) as $pos
  | ($map[0] | map({key: .path, value: true}) | from_entries) as $files
  | (.findings | map(. + {position: ($pos["\(.path)\u0000\(.line)"])})) as $all
  | ($all | map(select(.position != null))) as $inline
  | ($all | map(select(.position == null))) as $folded
  | def where: (if $files[.path] then "`\(.path):\(.line)`" else "\(.path | inline):\(.line)" end);
    def sev: if .severity == "blocking" then "**blocking**" else .severity end;
    def plural($n; $w): "\($n) \($w)" + (if $n == 1 then "" else "s" end);
    def counts: ["blocking", "suggestion", "nit"] as $s | [$s[] as $k | ([$all[] | select(.severity == $k)] | length) as $n | select($n > 0) | "\($n) \($k)" + (if $n > 1 and $k != "blocking" then "s" else "" end)] | join(", ");

  # ---------------------------------------------------------------- the review body
    ([("### Automated review" + (if $round != "" then " · round \($round)" else "" end)
        + (if $head != "" then " · `\($head[0:12])`" else "" end)),
      "",
      ("**Verdict: \($verdict | ascii_upcase | gsub("_"; " "))** · \(plural(($blockers | length) + ($unfixed | length); "blocking finding")) · security: \(.security.status)"
        + (if ($rc + $cm | length) > 0 then " · reasons: \($rc + $cm | join(", "))" else "" end)),
      (if ($touched | length) > 0 and $verdict != "request_changes"
       then "", "**Not approving:** this PR changes protected paths (\($touched | map(inline) | join(", "))), which need a human review."
       else empty end),
      "", "**Summary**", (.summary | block),
      "", "**Security: \(.security.status)**",
      (if .security.notes != "" then (.security.notes | block)
       elif .security.status == "clear" then "No exfiltration or supply-chain indicators in the diff."
       else "No notes." end),
      ($inline[] | select(.category == "security") | "- \(sev) \(where) \(.title | inline)"),
      (if .quality_notes != "" or any($inline[]; .category != "security")
       then "", "**Quality**",
            (if .quality_notes != "" then (.quality_notes | block) else empty end),
            ($inline[] | select(.category != "security") | "- \(sev) \(where) \(.title | inline)")
       else empty end),
      (if (.gaps | length) > 0
       then "", "**Gaps**",
            (.gaps[] | "- \({"missing_tests": "Missing tests", "missing_docs": "Missing docs", "feature_gap": "Feature gap"}[.kind]): \(.body | block | indent)")
       else empty end),
      (if ($earlier | length) > 0
       then "", "**Earlier blocking findings**",
            ($earlier[] | "- \(.id | inline) \({"fixed": "fixed", "present": "**still present**", "unaddressed": "**not accounted for**"}[.status]) · \(where) \(.title | scrub | inline)")
       else empty end),
      (if ($folded | length) > 0
       then "", "**Findings outside the changed lines**",
            ($folded[] | "- \(sev) · \(.category) · \(where) \(.title | inline): \(.body | block | indent)")
       else empty end)
     ] | join("\n")) as $main
  | "<sub>Coverage: \(.coverage) · \(plural($all | length; "finding"))\(if ($all | length) > 0 then " (\(counts))" else "" end) · automated review, verdict computed by the gate from the fields above.</sub>" as $footer
  # cut to fit the forge, from the end of the model text: the footer always stays
  | "\n\n_(review text cut to fit)_" as $cutnote
  | (if ($main | length) + 2 + ($footer | length) <= $max then $main + "\n\n" + $footer
     else $main[0:($max - ($cutnote | length) - 2 - ($footer | length))] + $cutnote + "\n\n" + $footer end) as $body
  | {
      verdict: $verdict,
      reasons: ($rc + $cm),
      summary: $body,
      comments: ($inline | map({path, line, position,
        body: ("**[\(.severity) · \(.category)] \(.title | inline)**\n\n\(.body | block)")}))
    }
' "$review"
