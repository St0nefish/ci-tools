# claude-review

Reviews a pull request with `claude -p` on the owner's Claude subscription and posts the result
as a review by a dedicated reviewer account, from GitHub Actions or Gitea Actions. No service, no
watcher: the `claude-review` label is the trigger, the runner does the work.

> **Billing warning.** Every review spends the Claude account whose `claude setup-token` token you
> give it. Read [Billing](#billing) first, and keep the spend gate on.

## What it does

1. **Spend gate.** Runs only if the label `claude-review` was applied by an allowed labeller, and
   the PR author is allowed unless the labeller may opt in any PR. Anything else is a skip; empty
   allow-lists are a hard error. Everything it reads is set by the forge, not by PR content.
2. **Refuses API credentials** in the runner environment (they would be billed instead of the
   subscription).
3. **Fetches** the PR (title, body, diff, your reviewer's earlier marked reviews and, from round 2,
   the diff since the last reviewed commit) into an empty scratch directory, with the reviewer token.
4. **Model step.** `claude -p` runs in that directory with only the subscription token in its
   environment (`env -i`), read-only tools (`Read,Grep,Glob`), `--setting-sources user`, no MCP, no
   Bash, no `--bare` (bare mode cannot use the subscription). It never sees the forge token.
5. **Posts** a validated review pinned to the head SHA, plus an informational `claude-review`
   commit status. The review ends in `<!-- claude-review sha=<head> round=<n> -->`, which the next
   round reads (from the reviewer's own reviews only) to review just the delta.

Verdict: any `blocking` finding gives `REQUEST_CHANGES`; otherwise `APPROVE` (or `COMMENT` when the
model had only suggestions). The model's own verdict is never trusted past that.

The commit status is **display only, not a gate**: Gitea matches required statuses by name and
anyone with code-write access can post one, and GitHub can pin a status source only to an App. Gate
merges on the reviewer's approval.

## Inputs

| Input | Default | |
| --- | --- | --- |
| `allowed-labelers` | **required** | Logins whose label may start a review (whitespace or comma separated, case-insensitive). |
| `allowed-authors` | **required** | PR authors a labeller outside `any-author-labelers` may request reviews for (the bot, for its own PRs). |
| `any-author-labelers` | empty | Members of `allowed-labelers` who may opt in any PR (the owner, for a friend's PR). |
| `allowed-head-prefix` | empty | If set, the head branch must start with it (e.g. `hermes/`). |
| `label` | `claude-review` | The label that requests a review. |
| `reviewer` | **required** | Login of the reviewer account that owns `reviewer-token`; only its reviews carry a trusted marker. |
| `reviewer-token` | **required** | Reviewer account token: read the PR, post reviews and statuses. |
| `claude-oauth-token` | **required** | `claude setup-token` token. Given to the model step only. |
| `model` | `claude-sonnet-5-5` | |
| `max-rounds` | `3` | Reviews per PR; later labels are skipped. |
| `max-diff-bytes` | `300000` | Larger diffs fail before any spend. |
| `max-turns` | `12` | Turn limit of the model run. |
| `forge` | `auto` | `github`, `gitea`, or `auto` (Gitea Actions sets `GITEA_ACTIONS`). |

The event fields (labeller, PR author, head branch, label, PR number) are read inside the action
from the forge's event payload, so a caller cannot forget to pass them.

Outputs: `reviewed` (a review was posted), `round`.

## Caller workflow

Use `pull_request_target` so the workflow definition comes from the base branch: a PR cannot edit the
workflow that holds the tokens. Do **not** check out the PR head. The job `if:` is the first gate
layer (a rejected event never starts a runner or touches a secret); the action repeats the check and
fails closed.

```yaml
name: claude-review
on:
  pull_request_target:
    types: [labeled]

concurrency:
  group: claude-review-${{ github.event.pull_request.number }}
  cancel-in-progress: true

permissions: {} # the action uses the reviewer token, not GITHUB_TOKEN

jobs:
  review:
    if: >-
      github.event.label.name == 'claude-review' &&
      (github.event.sender.login == 'stonefish' ||
       (github.event.sender.login == 'hermes-bot' && github.event.pull_request.user.login == 'hermes-bot'))
    runs-on: ubuntu-latest # your hardened runner
    timeout-minutes: 15
    steps:
      # GitHub: St0nefish/ci-tools/actions/claude-review@<tag>
      # Gitea:  https://github.com/St0nefish/ci-tools/actions/claude-review@<tag>
      - uses: St0nefish/ci-tools/actions/claude-review@v0.0.0 # pin an exact released tag
        with:
          allowed-labelers: stonefish hermes-bot
          any-author-labelers: stonefish
          allowed-authors: hermes-bot
          reviewer: claude-reviewer
          reviewer-token: ${{ secrets.CLAUDE_REVIEWER_TOKEN }}
          claude-oauth-token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
```

The runner must have `bash`, `curl`, `jq`, `awk` and the `claude` CLI on `PATH`.

### Gitea differences (observed on 1.26.2)

- The `labeled` event arrives with `action: label_updated`, no `label` field, and the labels in
  `changes.added_labels` (`sender.login` is present). The action's gate handles it; in your job
  `if:` use `contains(github.event.changes.added_labels.*.name, 'claude-review')` instead of
  `github.event.label.name == 'claude-review'`. Removing a label sends the same action, with
  `changes.removed_labels`, so the `if:` must test the added list.
- `uses:` needs the full URL (`https://github.com/St0nefish/ci-tools/actions/claude-review@<sha>`).
- The `ci-base` runner image has no `claude` CLI; install it in a step before the action (for
  example `npm install -g --prefix "$RUNNER_TEMP/claude" @anthropic-ai/claude-code`, then add its
  `bin` to `$GITHUB_PATH`).
- A workflow-level `concurrency` group keyed on the PR number is shared by every label change on
  that PR, so labelling or unlabelling anything else cancels a review in flight.

## Reviewer account

Use a dedicated account, not the bot that opens PRs. GitHub: a machine user (a PAT with pull-request
write; a GitHub App is only needed to pin a status source). Gitea: a user with read collaborator access
on the repository and a token with `write:repository` (review posting needs that scope; merging still
needs repository write permission, so a read-only collaborator cannot merge). Both can still `APPROVE`:
make sure branch protection counts only the approvals you intend.

## Isolation

- `claude -p` runs from an empty scratch directory, never a checkout of the PR head: under `-p` a
  repository's own `.claude/settings.json` hooks and `.mcp.json` servers load with no trust prompt.
- Diff, title, body and earlier findings are untrusted input, fetched from the forge API into files.
- The model gets `env -i` plus the subscription token and a scratch `HOME`: no forge token, no API keys,
  no other runner secrets. Tools are `Read(./**),Grep,Glob` (reads scoped to the scratch dir, `/proc`, `/etc`, `/home` denied); `Bash`, `Edit`, `Write`, web tools denied. The validator also rejects any output containing a token-like `sk-ant-` string.
- The posting step validates the model's JSON (exact fields, size caps, finding positions must exist in
  the diff, mentions and HTML comments defused, so model text cannot forge the re-review marker) and the model never holds a token. Findings on lines outside the diff go
  into the summary instead of being dropped.
- Re-review pre-seeds the earlier findings and the delta instead of `--resume`: session files do not
  survive ephemeral runners, and resuming would carry a hostile PR's text between rounds.

## Billing

- In `-p` mode a present `ANTHROPIC_API_KEY` is always used; `ANTHROPIC_AUTH_TOKEN` and `apiKeyHelper`
  also outrank the subscription token. The action fails if it finds any on the runner, and the model
  step runs without the runner's environment, but keep them off the runner anyway.
- `CLAUDE_CODE_OAUTH_TOKEN` (one year, from `claude setup-token`) authenticates with the subscription.
  `--bare` ignores it, so the action never uses `--bare`.
- With usage credits enabled on the account, usage past the plan limit can spend credits; turn them off
  for a hard cap. The round cap, the per-PR concurrency group and the job timeout limit the rest.
- Whether per-PR automated review is covered by the consumer terms is ambiguous. The owner decided
  (2026-12-17, homelab-admin #322) to proceed assuming it runs on the subscription, with API credits as
  the fallback.
- Not documented: whether `-p` counts against the same weekly window as interactive use. Check on a
  scratch repo by comparing the claude.ai usage page before and after one run.

## Forge notes

- GitHub inline comments use the diff `position`; Gitea uses the file line number (`new_position`).
  Both come from one parse of the PR diff (`scripts/claude-review-diffmap.sh`).
- Round 2 diffs are built from the PR's commits after the last reviewed SHA; a rewritten history falls
  back to the full diff.

## Unverified (needs a live scratch repo on each forge)

- End-to-end runs on both forges (label, review posted as the reviewer, re-review sees only the delta).
- Gitea `pull_request_target` + `labeled` delivering secrets, and its `labeled` payload naming who
  applied the label (`sender`); the gate depends on it.
- GitHub's counting of `\ No newline at end of file` in `position`; a reviewer APPROVE pinned to a commit
  behind the head (undocumented on GitHub).
- The exact `claude` flags against the installed CLI version (`--allowedTools`, `--disallowedTools`,
  `--json-schema`, `structured_output`, `--setting-sources`).
- Per-commit diff endpoints used for the delta (`git/commits/<sha>.diff` on Gitea).
- That Gitea lists a PR's commits newest first (read from its source; the action reverses them), and that the `Read(./**)` permission rule keeps the model inside the scratch directory (the token-string check is the backstop).
- Pagination: reviews and commits are read up to 10 pages (1000 items).
- The billing check above.

Tests: `bash tests/claude-review/run.sh` (no network, no model; curl and claude are stubbed).
