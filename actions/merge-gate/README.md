# merge-gate

Computes the merge policy for a pull request's **current head SHA** and posts it as the commit
status `merge-gate`. Make that status a required check next to your CI checks and arm the forge's
native auto-merge freely: arming is not a trust signal, the gate decides. Works on GitHub Actions
and Gitea Actions.

## The policy

| PR author class | `merge-gate` is `success` when |
| --- | --- |
| owner (`owner-logins`) | every required check is green |
| bot (`bot-logins`) | checks green **and** an approval on the head SHA from a reviewer (`reviewer-logins`) **or** an owner |
| automation (`automation-logins`) | every required check is green (what CI runs is each repo's business) |
| anyone else | checks green **and** an owner's approval on the head SHA |

States: `pending` while something is missing or running, `failure` when a required check failed or
an owner's latest review on the head requests changes (bot and other PRs), `success` when the rule
holds. A closed or merged PR gets no status.

An approval counts only if it is the reviewer's **latest** approving/changes-requesting review,
was made on the current head SHA (a push makes it stale: the new head must be approved again), was
not dismissed, and was not made by the PR author. Comment-only reviews never count. A later
request-changes by the same login withdraws its approval.

## Inputs

None of these has a default; leave none out.

| Input | Meaning |
| --- | --- |
| `owner-logins` | Owner logins. At least one. |
| `reviewer-logins` | Reviewer account(s) whose approval counts for bot PRs. |
| `bot-logins` | Bots whose PRs need a reviewer or owner approval. |
| `automation-logins` | Automation whose PRs need only green checks. |
| `required-checks` | Comma separated, **exact** names: check-run names on GitHub, status contexts on Gitea (e.g. `CI / test (pull_request)`). Must not contain the gate's own name. |
| `token` | Reads PRs, reviews, check runs, statuses; writes commit statuses. |
| `context` | Status name, default `merge-gate`. |
| `pr-number` | Only when the event has none (`workflow_run` on GitHub is read from the event). |
| `dry-run` | `true` decides and reports, posts nothing. |
| `forge` | `github`, `gitea` or `auto` (default; Gitea Actions sets `GITEA_ACTIONS`). |

Logins are lists separated by spaces or commas and compare case-insensitively. An **empty** value is
an error. A class you do not use is written `none`. A login may appear in only one of the four
lists. Outputs: `state`, `class`, `sha`.

The action **fails closed**: bad input, an unreadable API response or more checks than one page makes
it exit non-zero without posting, so the required `merge-gate` status stays missing and the merge
stays blocked. A login in no list is class `other`, the strictest.

## Use

Run it from a workflow on the **base branch** so a PR cannot edit it, and re-run it on every event
that can change the answer: push, review, and checks finishing. Name the job anything but
`merge-gate`, or the job's own check run will shadow the status.

```yaml
name: merge gate
on:
  pull_request_target:
    types: [opened, reopened, synchronize, ready_for_review]
  pull_request_review:
    types: [submitted, dismissed]
  workflow_run:
    workflows: [CI]
    types: [completed]

permissions:
  contents: read
  pull-requests: read
  checks: read
  statuses: write

concurrency:
  group: merge-gate-${{ github.event.pull_request.number || github.event.workflow_run.pull_requests[0].number || github.run_id }}
  cancel-in-progress: false

jobs:
  gate:
    runs-on: ubuntu-latest
    steps:
      - uses: St0nefish/ci-tools/actions/merge-gate@vX.Y.Z # Gitea: https://github.com/St0nefish/ci-tools/...
        with:
          owner-logins: St0nefish
          reviewer-logins: claude-reviewer
          bot-logins: hermes-bot
          automation-logins: homelab-ci
          required-checks: build, test
          token: ${{ github.token }} # Gitea: a token that may write statuses
```

Branch protection requires the CI checks plus `merge-gate` (and CODEOWNERS on `/.github/` and
`/.gitea/` only). Do **not** require a flat approval count: it cannot express the class rules.

`concurrency` without cancelling keeps runs in order, so a late run cannot overwrite a newer verdict.

## Security notes

- **The workflow definition must not come from the PR.** `pull_request_target` and `workflow_run`
  use the base branch's workflow. `pull_request_review` on GitHub runs the PR's own copy of the
  workflow, so protect `/.github/` and `/.gitea/` with CODEOWNERS and never give the gate job a
  checkout of the PR. The gate reads only the forge API, never PR content.
- **Who may post a status named `merge-gate`.** Anyone with code-write can on both forges. This is
  an accepted trust assumption; keep bot tokens unable to push `.github/` or `.gitea/` changes.
- The token is given only to the gate script. Grant it the minimum: read PRs/checks, write statuses.
- Decisions are bound to the head SHA read at the start of the run. A push after approval makes the
  approval stale and leaves the new head without a `success` until it is re-approved.
- Unverified on the forges (settle on scratch repos): that the gate re-runs on review events and
  other checks completing on Gitea 1.26, and that "merge when checks succeed" waits for the status.

Tests: `bash tests/merge-gate/run.sh` (both forges' payload shapes, no network).
