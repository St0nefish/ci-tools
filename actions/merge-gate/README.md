# merge-gate

Computes the merge policy for a pull request's **current head SHA** and posts it as the commit
status `merge-gate`. Make that status a required check next to your CI checks and arm the forge's
native auto-merge freely: arming is not a trust signal, the gate decides. Works on GitHub Actions
and Gitea Actions.

> **Only safe where nobody else can push.** The class comes from the **PR author** alone. The gate
> never looks at who pushed the head commit. On a repository where anyone besides the owner (a
> friend, a friend's agent, another bot) has write access, that person can push a commit onto the
> owner's open PR branch: the PR is still "authored by the owner", CI goes green, and the forge merges
> code nobody approved. So use `merge-gate` only on repositories where **the owner, and credentials the
> owner controls, are the only writers**; for a repository with other writers it gives no protection
> against them. The same holds for automation PRs. `ci-tools` does not try to detect the pusher (the
> git author is spoofable, and commit signing and branch-protection push restrictions are forge
> configuration): to share a repository, restrict who can push to PR branches in branch protection,
> or run the gate off-forge where it can see more. A test in `tests/merge-gate/run.sh` pins this
> behaviour so a change to it is deliberate.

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
| `pr-number` | Only when the event has none. `workflow_run` is resolved by the run's head SHA on Gitea (the payload names no PR) and by the event on GitHub. |
| `sweep` | `auto` (default): on a `schedule` event gate **every open PR**; `true` always, `false` never. See [the sweep](#the-sweep). |
| `dry-run` | `true` decides and reports, posts nothing. |
| `forge` | `github`, `gitea` or `auto` (default; Actions sets `GITEA_ACTIONS` / `GITHUB_ACTIONS`). |

Logins are lists separated by spaces or commas and compare case-insensitively. An **empty** value is
an error. A class you do not use is written `none`. A login may appear in only one of the four
lists. Outputs: `state` (`swept` after a sweep), `class`, `sha`. A verdict the status already carries is not
posted again, so a sweep adds no status noise.

The action **fails closed**: bad input, an unreadable API response (including the open-PR list that a
sweep or a `workflow_run` lookup reads), more checks or statuses than one page, or more than 10 pages
of PRs or reviews makes it exit non-zero without posting, so the required `merge-gate` status stays
missing and the merge stays blocked. A sweep gates every PR it can and fails the job if any PR failed. A login in no list is class `other`, the strictest.

## Use

Run it from a workflow on the **base branch** so a PR cannot edit it, and re-run it on every event
that can change the answer: push (`pull_request_target`), checks finishing (`workflow_run`), and a
timer (`schedule`) for approvals and dismissals. Name the job anything but `merge-gate`, or the
job's own check run will shadow the status.

### The sweep

Review events are not a safe trigger on every forge (see the security notes), and a dismissal fires
no event at all on Gitea. The sweep covers both: on a `schedule` event the action lists every open
PR and recomputes and posts the verdict for each head SHA, so approvals, dismissals and stale
successes are picked up within one interval. Latency from an approval to the merge is up to one
interval plus about 10 seconds (the run) plus the forge's merge, since native auto-merge fires on the
status change. Gitea 1.26.2 enforces no minimum interval; `* * * * *` ran about every 1 to 2 minutes
(ticks at :11:07, :13:09, :15:06, :17:09, :18:07, :20:09). A GitHub schedule is best effort and its
minimum is 5 minutes. A sweep runs against the default branch's copy of the workflow.

A PR whose approval is dismissed keeps its old `success` until the next sweep. Native auto-merge
armed **after** the dismissal and before that sweep merges on the stale `success`; one armed before
sees the status turn `pending` and waits. The window is one interval.

### GitHub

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
  schedule:
    - cron: "*/5 * * * *"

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
      - uses: St0nefish/ci-tools/actions/merge-gate@vX.Y.Z
        with:
          owner-logins: St0nefish
          reviewer-logins: claude-reviewer
          bot-logins: hermes-bot
          automation-logins: homelab-ci
          required-checks: build, test
          token: ${{ github.token }}
```

On GitHub `pull_request_review` runs the PR's own copy of the workflow (see the security notes), so
the sweep, not that trigger, is what makes dismissals and stale successes safe.

### Gitea

```yaml
name: merge gate
on:
  pull_request_target:
    types: [opened, reopened, synchronize]
  workflow_run:
    workflows: [CI]
    types: [completed]
  schedule:
    - cron: "* * * * *" # about every 2 minutes on 1.26.2; lower the rate to taste

permissions:
  contents: read
  pull-requests: read

concurrency:
  group: merge-gate-${{ github.event.pull_request.number || github.event.workflow_run.head_sha || 'sweep' }}
  cancel-in-progress: false

jobs:
  gate:
    runs-on: ubuntu-latest
    steps:
      - uses: https://github.com/St0nefish/ci-tools/actions/merge-gate@vX.Y.Z
        with:
          owner-logins: stonefish
          reviewer-logins: claude-reviewer
          bot-logins: hermes-bot
          automation-logins: homelab-ci
          required-checks: CI / test (pull_request) # the exact status context
          token: ${{ secrets.MERGE_GATE_TOKEN }}
```

Do **not** add `pull_request_review` on Gitea.

One-time Gitea setup:

1. **A dedicated gate user** (not an admin, e.g. `merge-gate`, an address of its own), given **write**
   on the repository. Create it as an admin (`POST /api/v1/admin/users`) with a random password
   nobody keeps. A token needs basic auth, so set a known random password, mint the token
   (`POST /api/v1/users/merge-gate/tokens`, scope `write:repository`), then set another random
   password and discard it. Admin `Sudo` cannot mint tokens.
2. Store that token as the repository secret **`MERGE_GATE_TOKEN`**. It is the only credential that
   posts `merge-gate`. **Gitea's job token cannot** (`github.token` reads fine but gets 403 on a
   commit status, whatever the `permissions:` block says), so the account PAT is required.
3. Branch protection on the default branch: required status contexts are the CI check(s) **and**
   `merge-gate`; no flat approval count; and **`protected_file_patterns` = `.gitea/**;.github/**`**
   (see below). Arm native auto-merge ("merge when checks succeed") freely.

Gitea's job token reads PRs, reviews and statuses; only the status write needs the PAT.

#### Changing the workflows on Gitea

`protected_file_patterns` blocks the merge of **any** PR that touches those paths, for everyone,
including the owner's own PRs (`405 Changed protected files`; arming does not help). The owner merges
such a PR as an admin with `force_merge`:

```sh
tea api -X POST repos/OWNER/REPO/pulls/N/merge -f Do=merge -F force_merge=true
```

This works only while the rule has `block_admin_merge_override=false`; a direct push of `.gitea/` to
the default branch is refused even for the push whitelist. Verified on 1.26.2. A bot PR is still
blocked after the owner force-merges some other PR. CODEOWNERS had no effect on Gitea 1.26.2.

Branch protection requires the CI checks plus `merge-gate`. On GitHub add CODEOWNERS on `/.github/`.
Do **not** require a flat approval count: it cannot express the class rules.

`concurrency` without cancelling keeps runs in order, so a late run cannot overwrite a newer verdict.
A sweep and an event run for one PR are not serialised; the sweep corrects any disagreement on the
next tick.

## Security notes

- **The workflow definition must not come from the PR.** `pull_request_target`, `workflow_run` and
  `schedule` use the base branch's workflow. `pull_request_review` does **not** on Gitea: it runs the
  PR's own copy of the workflow, with secrets, **even when the base copy has no such trigger** (a PR
  that adds the trigger to its own copy is enough). Such a copy can post `merge-gate` = `success` with
  the token. Measured on Gitea 1.26.2: that forged status is **overwritten by the next sweep**, and the
  merge is stopped by `protected_file_patterns` (the PR edits a file under `.gitea/`). The PR cannot
  merge unless the owner force-merges. So the layers are: base-only triggers, protected workflow
  paths, and the sweep that recomputes. On Gitea `.github/workflows` is read only when
  `.gitea/workflows` is absent; protect both patterns anyway. On GitHub, `pull_request_review` runs
  the PR's copy for same-repo PRs; protect `/.github/` with CODEOWNERS and never give the gate job a
  checkout of the PR. The gate reads only the forge API, never PR content.
- **Who may post a status named `merge-gate`: anyone with code-write** on Gitea, and on GitHub
  anyone with a token that can write statuses: a required status is matched by name, not by who
  created it. **Residual risk, accepted:** a write token (a bot such as `hermes-bot`) can forge the
  status with one API call and the armed merge fires within seconds. The sweep corrects it only after
  the merge may have happened. Mitigation is confinement, not the gate: no bot token reaches the forge
  API raw or may post statuses, no bot can push `.github/` or `.gitea/` changes, and the gate PAT is the
  only status-posting token, held as a repo secret and given only to the gate step.
  **Unverified (from memory, not tested here):** GitHub can pin a required check to one GitHub App
  (branch protection "expected source", rulesets `integration_id`). If so, posting `merge-gate` with
  an installation token of a dedicated App and pinning the required check to that App closes this on
  GitHub; `token` takes any token, so an App installation token works as is. It gains nothing with
  `github.token`, whose statuses all come from the shared `github-actions` app. Gitea has no
  equivalent that was found, so the Gitea answer stays the confinement above.
- The same holds for any workflow a same-repo PR adds: it runs with the repository secrets, so the
  gate PAT is as exposed as the write access of whoever can open a PR from a branch of the repo.
- A dismissal is not an event on Gitea; between a dismissal and the next sweep the old `success`
  stays (see the sweep). Do not treat the gate as instantaneous.
- The token is given only to the gate script. Grant it the minimum: read PRs/checks, write statuses.
- Decisions are bound to the head SHA read at the start of the run. A push after approval makes the
  approval stale and leaves the new head without a `success` until it is re-approved. A native
  auto-merge schedule is not cancelled by a push on Gitea: the per-SHA status is what holds it.
- Verified on Gitea 1.26.2 (`stonefish/ci-poc`): the gate runs on the PR's own events, on the CI
  workflow completing and on the sweep; "merge when checks succeed" waits for a `pending` required
  status.

## Outside Actions

`scripts/merge-gate.sh` also runs outside Actions (for example from an off-forge daemon): set
`CR_FORGE` to `github` or `gitea` (`auto` needs an Actions environment and fails otherwise), pass the
inputs as `CR_*` / `MG_*` environment variables (see the header of the script), and read the outputs
from `$GITHUB_OUTPUT`, else `$CR_OUTPUT_FILE`, else stdout as `name=value` lines. The token is sent to
curl through a config on stdin, never in its argument list, and every request has a connect timeout,
a total timeout and bounded retries (`CR_CURL_CONNECT_TIMEOUT`, `CR_CURL_MAX_TIME`, `CR_CURL_RETRIES`).

Tests: `bash tests/merge-gate/run.sh` (both forges' payload shapes, API failures, pagination, no network).
