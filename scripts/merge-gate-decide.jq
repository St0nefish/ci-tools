# Decides the merge-gate state for one PR head SHA. Pure: reads forge payloads, no network.
# Input (jq -n with --slurpfile pr/rv/ch, each a one-element array):
#   pr  the PR object (GitHub or Gitea: .user.login, .head.sha, .state)
#   rv  the PR's reviews array (GitHub: state APPROVED/CHANGES_REQUESTED/DISMISSED/COMMENTED;
#       Gitea: APPROVED/REQUEST_CHANGES/COMMENT, plus .dismissed and .stale booleans)
#   ch  {check_runs: [GitHub check runs], statuses: [commit statuses; GitHub .state, Gitea .status]}
# Args: owners reviewers bots autos required (arrays of lower-case logins / exact check names).
# Output: {class, state: success|pending|failure|skipped, description, sha, approvedBy, waiting}
def lc: ascii_downcase;
def rstate:
  (.state // "" | ascii_upcase) as $s
  | if $s == "REQUEST_CHANGES" then "CHANGES_REQUESTED"
    elif $s == "COMMENT" then "COMMENTED"
    else $s end;
def cstate($v): # normalise a check/status result; anything not clearly green fails closed
  ($v // "" | ascii_downcase)
  | if . == "success" or . == "neutral" or . == "skipped" then "success"
    elif . == "pending" or . == "queued" or . == "in_progress" or . == "waiting" or . == "requested" or . == "" then "pending"
    else "failure" end;

$pr[0] as $p | $rv[0] as $r | $ch[0] as $c
| ($p.user.login // "" | lc) as $author
| ($p.head.sha // "") as $sha
| (if $author == "" then "unknown"
   elif ($owners | index($author)) then "owner"
   elif ($bots | index($author)) then "bot"
   elif ($autos | index($author)) then "automation"
   else "other" end) as $class

# Latest decisive review per login (a dismissed one still takes its place, so an older approval
# does not come back), then only if on the head SHA, not dismissed, not stale, not by the author.
| ($r
   | map(select(((.user.login // "") | lc) != $author))
   | map(select((.user.login // "") != ""))
   | map(. + {login: (.user.login | lc), st: rstate})
   | map(select(.st == "APPROVED" or .st == "CHANGES_REQUESTED" or .st == "DISMISSED"))
   | sort_by(.id) | group_by(.login) | map(last)
   | map(select(((.dismissed // false) | not) and (.st != "DISMISSED") and ((.stale // false) | not) and ((.commit_id // "") == $sha)))) as $eff
| ($eff | map(select(.st == "APPROVED") | .login)) as $approvers
| ($eff | map(select(.st == "CHANGES_REQUESTED") | .login)) as $blockers

# Required checks: the latest entry per name in each source, worst source wins.
| (($c.check_runs // [])
   | map({name, id, st: (if .status == "completed" then cstate(.conclusion) else "pending" end)})) as $runs
| (($c.statuses // []) | map({name: .context, id, st: cstate(.state // .status)})) as $stats
| (def latest($xs): $xs | sort_by(.id) | group_by(.name) | map(last);
   (latest($runs) + latest($stats)) | group_by(.name)
   | map({key: .[0].name, value: (map(.st) | if any(. == "failure") then "failure" elif any(. == "pending") then "pending" else "success" end)})
   | from_entries) as $byname
| ($required | map({name: ., st: ($byname[.] // "missing")})) as $req
| ($req | map(select(.st == "failure") | .name)) as $failed
| ($req | map(select(.st == "pending" or .st == "missing") | .name)) as $waitc

| (if $class == "owner" or $class == "automation" then true
   elif $class == "bot" then (($approvers | map(. as $a | ($owners + $reviewers) | index($a)) | any(. != null)))
   elif $class == "other" then (($approvers | map(. as $a | $owners | index($a)) | any(. != null)))
   else false end) as $approved
| (($blockers | map(. as $b | $owners | index($b)) | any(. != null)) and ($class == "bot" or $class == "other")) as $ownerblock
| (if $class == "bot" then "reviewer or owner approval on " + $sha[0:7]
   elif $class == "other" then "owner approval on " + $sha[0:7]
   else null end) as $needs

| if ($p.state // "") != "open" then
    {class: $class, state: "skipped", description: "PR is not open", sha: $sha, approvedBy: $approvers, waiting: []}
  elif $sha == "" or $class == "unknown" then
    {class: $class, state: "failure", description: "PR author or head SHA unknown", sha: $sha, approvedBy: [], waiting: []}
  elif ($failed | length) > 0 then
    {class: $class, state: "failure", description: ("failing: " + ($failed | join(", "))), sha: $sha, approvedBy: $approvers, waiting: []}
  elif $ownerblock then
    {class: $class, state: "failure", description: "changes requested by the owner", sha: $sha, approvedBy: $approvers, waiting: []}
  elif ($waitc | length) > 0 or ($approved | not) then
    ([(if ($waitc | length) > 0 then "checks: " + ($waitc | join(", ")) else empty end),
      (if ($approved | not) then $needs else empty end)]) as $w
    | {class: $class, state: "pending", description: ("waiting for " + ($w | join("; "))), sha: $sha, approvedBy: $approvers, waiting: $w}
  else
    {class: $class, state: "success", description: ($class + " PR: policy met"), sha: $sha, approvedBy: $approvers, waiting: []}
  end
