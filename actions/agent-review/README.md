# agent-review

Reviews a pull request with a model CLI (the **backend**; today `claude`: `claude -p` on the owner's
Claude subscription) and posts the result as a review by a dedicated reviewer account, from GitHub
Actions or Gitea Actions. No service, no watcher: the review label (`claude-review` by default) is
the trigger, the runner does the work. Backends are described in
[scripts/backends/README.md](../../scripts/backends/README.md).

> **Billing warning.** Every review spends the backend account whose token you give it (for
> `claude`, the Claude account behind the `claude setup-token` token). Read [Billing](#billing)
> first, and keep the spend gate on.

**Renamed from `claude-review`.** `actions/claude-review` still works (a copy of this action with a
deprecation warning), and so do the old `scripts/claude-review-*.sh` names (shims). Markers of both
prefixes are read; this action keeps writing `claude-review` markers and the `claude-review` status
context until `marker-prefix: agent-review` is set, and the label default stays `claude-review`.
Repository guidance is read from `agent-review.md` first, then the old `claude-review.md`.

## What it does

1. **Spend gate.** Runs only if the label `claude-review` was applied by an allowed labeller, and
   the PR author is allowed unless the labeller may opt in any PR. Anything else is a skip; empty
   allow-lists are a hard error. Everything it reads is set by the forge, not by PR content.
2. **Refuses API credentials** in the runner environment (they would be billed instead of the
   subscription).
3. **Fetches** the PR (title, body, diff, your reviewer's earlier marked reviews and, from round 2,
   the diff since the last reviewed commit) into an empty scratch directory, with the reviewer token.
   The diff is read between two reads of the PR head; if a push lands meanwhile it stops before any
   spend. The repository's review guidance file, if any, is read from the **base** branch (see
   [Configuration layers](#configuration-layers)).
4. **Model step.** `claude -p` runs in that directory with only the subscription token in its
   environment (`env -i`) in a locked-down box: Read and Grep only (plus, if you turn child agents
   on, the Task tool for one read-only child agent), a short reviewer system prompt in place of the
   CLI's default one; no shell, write, web or MCP tools, no skills, plugins, hooks or CLAUDE.md,
   no `--bare` (bare mode cannot use the subscription). See [The box](#the-box). It never sees the
   forge token. The run is bounded by `max-turns`, `model-timeout-seconds` and `max-budget-usd`
   (2 USD unless you change it).
5. **Posts** a validated review pinned to the head SHA, plus an informational `claude-review`
   commit status. The review ends in `<!-- claude-review sha=<head> round=<n> -->`, which the next
   round reads (from the reviewer's own reviews only) to review just the delta. The head is read
   again right before posting: if it moved, nothing is posted, a counted failure notice is left (the
   model had run) and the run ends cleanly.
6. **On failure** (after the fetch) a comment by the reviewer says so on the PR. A run that spent
   (the model step or the post step failed) ends the comment in a marker, and the next run counts
   it as a round, so a PR whose runs keep failing still reaches `max-rounds`.

### The review template

The model returns one JSON object (`REVIEW_SCHEMA` in `scripts/agent-review-prompt.sh`; the model
step adds `schema_version: 2`):

| Field | Meaning | Cap (cut, never a failed run) |
| --- | --- | --- |
| `verdict` | the model's own `approve`, `request_changes` or `comment`: a cross-check only | |
| `coverage` | `full` or `partial` (the model did not review all of the diff) | |
| `summary` | what the change does and what was checked | 1500 |
| `security.status`, `security.notes` | `clear`, `needs_human` (touches the checklist, harmlessness not established) or `suspicious` (a concrete way out for a secret or control, or concealment); what was concluded | notes 1500 |
| `quality_notes` | design and maintainability with no single line to point at | 1500 |
| `gaps` | `missing_tests`, `missing_docs`, `feature_gap`: never block | 8, body 400 |
| `findings` | `path`, `line` (new file), `severity` (`blocking`, `suggestion`, `nit`), `category` (`security`, `correctness`, `data_loss`, `concurrency`, `compatibility`, `tests`, `docs`, `quality`), `title` (one line), `body` | 20 (more is rejected), title 120, body 1500, nits past 5 dropped |

A missing or unknown field, a wrong type or enum, more than 20 findings, an empty summary, title or
body, or a finding path with a control character or backtick rejects the review; over-length text is
cut. The schema handed to the CLI is structure only; the caps live in the prompt and the validator.
The prompt itself is harness-neutral: it names no vendor or tool. Only the Claude adapter's
child-agent sentence and `--json-schema` are Claude Code specific. It carries a compact exfiltration
checklist (reads of secrets, ways out, hidden or staged leaks, CI and automation, dependencies and
install paths, changes to the review system), so repository guidance cannot weaken it. Put
per-ecosystem examples in operator guidance
([examples/operator-guidance.md](examples/operator-guidance.md)).

**The verdict is computed by the validator, deterministically; model prose never decides it:**

| Verdict | When | Reason printed |
| --- | --- | --- |
| `REQUEST_CHANGES` | any finding at or above `block-severity` (default `blocking`) | `blocking_findings` |
| | `security.status` is `suspicious`, even with no finding | `security_suspicious` |
| `COMMENT` | the PR touches a protected path | `protected_paths` |
| | `coverage` is `partial` | `partial_coverage` |
| | `security.status` is `needs_human` | `security_needs_human` |
| | the model's own verdict is not `approve` and nothing else applies | `reviewer_withheld` |
| `APPROVE` | none of the above | |

Every reason that applies is printed in the review's verdict line, which (like the headings, labels
and counts) is a fixed string with no model text in it. The model's verdict can withhold an approval
but never block or approve on its own; `reviewer_withheld` is the rate to watch (each one is a prompt
bug on a clean change). Gaps, quality notes, titles and categories never change the verdict.
**A PR that touches a protected path (`protected-paths`, default `.github/ .gitea/`) is never
approved**: it gets `COMMENT` with a note, so a prompt-injected PR cannot earn an approval for
changes to CI or other trusted paths. Add `CODEOWNERS` or CI scripts to the list if the approval
gates a merge.

The review body is the gate's heading (round and head), the verdict line, then Summary, Security
(notes and the security findings), Quality (notes and the other findings), Gaps, and findings outside
the changed lines (with their text, since they get no inline comment), and a footer with the counts.
Empty sections are left out. An inline comment reads `**[severity · category] title**` and the body.

The commit status is **display only, not a gate**: Gitea matches required statuses by name and
anyone with code-write access can post one. (GitHub is believed to be able to pin a required check to
one GitHub App; that is from memory and **unverified** here.) Gate merges on the reviewer's approval.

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
| `backend` | `claude` | The review backend (`scripts/backends/<name>.sh`). |
| `backend-token` | **required** | The backend's credential (`claude`: the `claude setup-token` token). Given to the model step only. |
| `claude-oauth-token` | empty | Deprecated old name of `backend-token`, still accepted; setting both fails. |
| `model` | the backend's | Must match the backend's model pattern. `claude`: an alias the CLI accepts (`sonnet`, `opus`, `haiku`, `fable`) or a `claude-*` model id; default `claude-sonnet-5-5`. |
| `fallback-model` | empty | Models, comma separated (`claude`: up to 3), tried when the main model is busy or unavailable (`--fallback-model`). |
| `effort` | empty | `low`, `medium`, `high`, `xhigh` or `max` (`--effort`). Empty: the CLI's default. |
| `child-agents` | `0` | Off by default. Above 0 (at most 8) the model may hand parts of a large change to read-only `review-part` child agents, at most this many in parallel. The prompt states that limit; nothing enforces it (see [Child agents](#child-agents)). `0` removes the Task tool. |
| `child-agent-model` | `inherit` | Model of the child agents: `inherit` (the main model), an alias or a `claude-*` id. Forced on every child: a call cannot choose another model. |
| `block-severity` | `blocking` | Lowest finding severity that forces `REQUEST_CHANGES`: `blocking`, `suggestion` or `nit`. |
| `focus-paths` | empty | Path globs (at most 20) the review should concentrate on. |
| `ignore-paths` | empty | Path globs (at most 20) the review should not report findings in: generated or vendored code. |
| `extra-prompt` | empty | One line, at most 500 characters, added as the highest-priority guidance. |
| `guidance-file` | empty | Operator guidance: a trusted Markdown file on the runner, at most 8 KiB. Never a file from a PR head checkout. |
| `repo-guidance` | `auto` | Repository guidance paths, read from the **base** branch; the first that exists wins. `auto`: `.github/agent-review.md`, then the old `.github/claude-review.md` (on Gitea the `.gitea/` name of each first). Empty: off. Always protected. |
| `max-rounds` | `3` | Attempts per PR, posted reviews and failed runs that spent alike; later labels are skipped. |
| `max-diff-bytes` | `300000` | Larger diffs fail before any spend. |
| `max-turns` | `12` | Turn limit of the model run (1..100); child agents get the smaller of this and 8. |
| `max-budget-usd` | `2` | Spend cap of one model run in USD (`--max-budget-usd`). The CLI can pass it by up to one turn of every agent running in parallel; child agents' spend counts. Empty: no cap. |
| `model-timeout-seconds` | `900` | Wall-clock limit of the model run; claude is killed past it and the run counts as failed. |
| `pr-text-withheld` | `false` | `true` when the caller blanks the PR title and description before the model step on purpose (pr-gate does). The prompt then tells the model so, and missing tests or a missing description alone do not turn an approve into a comment. |
| `protected-paths` | `.github/ .gitea/` | Prefixes (space or comma separated) whose change makes the review a `COMMENT`, never an approval. Empty turns the check off. |
| `forge` | `auto` | `github`, `gitea`, or `auto` (Actions sets `GITEA_ACTIONS` / `GITHUB_ACTIONS`). |
| `marker-prefix` | `claude-review` | The marker written on reviews and counted failure notices, and the commit status context: `claude-review` or `agent-review`. Both are always read, so switching mid-PR keeps the round count. |

The event fields (labeller, PR author, head branch, label, PR number) are read inside the action
from the forge's event payload, so a caller cannot forget to pass them.

Outputs: `reviewed` (a review was posted), `round`. All requests to the forge have a connect timeout,
a total timeout and bounded retries, and the tokens are never in a command line.

Every setting is checked (allow-list, pattern or range, and against what the backend supports)
before the model runs: a bad value fails the run before any spend, and that failure notice does not
count as a round.

## Configuration layers

Lowest priority first:

1. **Built-in defaults**: the base prompt and the inputs' defaults.
2. **Operator guidance** (`guidance-file`; pr-gate: `review.guidance_file`): Markdown from whoever
   runs the reviewer, on the runner, never from a PR.
3. **Repository guidance** (`repo-guidance`): Markdown checked into the repository.
4. **Workflow settings**: the inputs (pr-gate: `config.json`). Structured and validated; the one
   prose setting, `extra-prompt`, is the highest-priority guidance.

The guidance layers are prose appended to the prompt, each in a block labelled with its source and
its precedence, inside a delimiter with a random tag the text cannot guess or close early. **The
base prompt's rules come after all of them and bind them**: guidance can shift focus, depth and tone,
but cannot make the model approve, change the severity or verdict rules, the output format, the
security checks or what it may read. The verdict is computed by the validator anyway (see above), so
guidance cannot buy an approval.

**Repository guidance is read from the base branch, never from the PR head.** The fetch step asks the
forge API for the file at the tip of the PR's target branch (GitHub `contents/<path>?ref=<base>`
with the raw media type, Gitea `raw/<path>?ref=<base>`). The PR author controls the head, so a PR
that edits the guidance file does not change its own review; it takes effect once merged, and the
guidance paths are always protected (a PR that changes them is never approved by the model, whatever
`protected-paths` says), so that merge needs a human. A missing file is fine. A file over **8 KiB**
or not valid UTF-8 fails the run before any spend with a notice that says why (fail closed); a forge
error reading it fails the run too, rather than silently reviewing without it. Control characters
other than tab and newline are stripped from both guidance files.

### Writing a repository guidance file

Short and specific beats long: say what is risky in this repository and what to skip. Do not restate
the generic review rules, ask for approvals, or describe the output format (none of that has any
effect). A good file is 5 to 20 lines, for example ([examples/agent-review.md](examples/agent-review.md)):

```markdown
# Review guidance for this repository

- This is a Bash + jq service. Every script runs under `set -euo pipefail`; flag a pipeline or
  `$(...)` whose failure would be silently ignored.
- Secrets live in files under `/run/secrets`; flag any change that could put a token in argv, the
  environment of a child process, or a log line.
- `lib/decide.jq` decides merges: treat any change to it as high risk and check the tests cover the
  new branch.
- Do not comment on formatting, quoting style or naming; `shfmt` and `shellcheck` run in CI.
```

### Child agents

Off by default (`child-agents: 0`). The box holds no checkout, only the diff and a few small files, so
a child agent can only re-read part of the same diff: it buys parallel attention on a very large
change and costs the most surface of anything in the box.

With `child-agents` above 0 the prompt asks the model to judge the change's size and complexity first
and, where appropriate, hand parts (named files or hunks) to the `review-part` agent with the Task
tool, at most that many in parallel, then aggregate and triage the results into one review:
duplicates and low-confidence nits dropped, only findings it verified kept. **The parallel limit is
prompt-only**: the CLI does not enforce it (a turn can start more), so `max-turns` and
`max-budget-usd` are the real bounds. `review-part` is defined by the step (`--agents`): Read and
Grep only, no Task (so no nesting), no CLAUDE.md, turns capped at the smaller of `max-turns` and 8.
The step also sets:

- `CLAUDE_CODE_FORK_SUBAGENT=0` and denies `Task(fork)`: no fork agents (a fork gets the parent's
  whole tool pool, Task included, and is not bound by `review-part`'s limits).
- `CLAUDE_CODE_SUBAGENT_MODEL_FORCE=1` with `CLAUDE_CODE_SUBAGENT_MODEL` set to `child-agent-model`
  (the main model for `inherit`): the Task tool loses its per-call `model` parameter, so a call (or a
  diff steering the model) cannot start a child on a costlier model. The agent file names no model.
- `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH=1`: children cannot start children.

The built-in agent types are switched off and denied, so `review-part` is the only one Task can
start. Child agents' spend counts toward `max-budget-usd`.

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
      # GitHub: St0nefish/ci-tools/actions/agent-review@<tag>
      # Gitea:  https://github.com/St0nefish/ci-tools/actions/agent-review@<tag>
      - uses: St0nefish/ci-tools/actions/agent-review@v0.0.0 # pin an exact released tag
        with:
          allowed-labelers: stonefish hermes-bot
          any-author-labelers: stonefish
          allowed-authors: hermes-bot
          reviewer: claude-reviewer
          reviewer-token: ${{ secrets.CLAUDE_REVIEWER_TOKEN }}
          backend-token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
```

The runner must have `bash`, `curl`, `jq`, `awk` and the backend's CLI (`claude`) on `PATH`.

### Gitea differences (observed on 1.26.2)

- The `labeled` event arrives with `action: label_updated`, no `label` field, and the labels in
  `changes.added_labels` (`sender.login` is present). The action's gate handles it; in your job
  `if:` use `contains(github.event.changes.added_labels.*.name, 'claude-review')` instead of
  `github.event.label.name == 'claude-review'`. Removing a label sends the same action, with
  `changes.removed_labels`, so the `if:` must test the added list.
- `uses:` needs the full URL (`https://github.com/St0nefish/ci-tools/actions/agent-review@<sha>`).
- The `ci-base` runner image has no `claude` CLI; install it in a step before the action (for
  example `npm install -g --prefix "$RUNNER_TEMP/claude" @anthropic-ai/claude-code`, then add its
  `bin` to `$GITHUB_PATH`).
- A workflow-level `concurrency` group keyed on the PR number is shared by every label change on
  that PR, so labelling or unlabelling anything else cancels a review in flight.

## Reviewer account

Use a dedicated account, not the bot that opens PRs. GitHub: a machine user (a PAT with pull-request
write; a GitHub App would only be needed to pin a status source to it, which is **unverified**, from
memory). The account also reads and writes PR comments (failure notices are comments, and the round
count reads them): on GitHub that is the same pull-request or issue write; on Gitea give the token
`write:issue` as well. Gitea: a user with read collaborator access
on the repository and a token with `write:repository` (review posting needs that scope; merging still
needs repository write permission, so a read-only collaborator cannot merge). Both can still `APPROVE`:
make sure branch protection counts only the approvals you intend.

## Isolation

The model step is backend-neutral; what follows is the `claude` backend
(`scripts/backends/claude.sh`). Any backend gets the same request, environment and credential
handling, and must enforce the same capabilities (`scripts/backends/README.md`).

- `claude -p` runs from an empty scratch directory, never a checkout of the PR head: under `-p` a
  repository's own `.claude/settings.json` hooks and `.mcp.json` servers load with no trust prompt.
- Diff, title, body and earlier findings are untrusted input, fetched from the forge API into files.
- The model gets `env -i` plus the subscription token and a scratch `HOME` and `TMPDIR`: no forge
  token, no API keys, no other runner secrets. The token reaches it through stdin and a shell builtin,
  so it is in no process's argument list. The scratch `HOME` (settings, agent file, system prompt)
  and `TMPDIR` sit in a private directory outside the scratch directory, so the file tools cannot
  read them, and are removed when the step ends.
- **File tools.** The scratch `HOME`'s user settings turn on
  `permissions.blockReadsOutsideWorkingDirectories` (Claude Code 2.1.257 or newer; the key is present
  in the installed 2.1.352 and in the docs), so Read and Grep refuse paths outside the scratch
  directory. The allow rules are scoped to it as well (`Read(./**)`, `Grep(./**)`), and the system
  trees are denied for both (`Read(…)`, `Grep(//proc,etc,home,root,var,run,srv,mnt,workspace/**)`).
  Under `dontAsk` a Grep whose path no rule allows is refused; Grep with `path: .` or no path still
  works (checked on 2.1.351 by the surface probe). **A CLI older than 2.1.257, or one whose version
  cannot be read, is refused before it runs**: there is no fallback on the deny list alone.
  `Glob`, `Bash`, `Edit`, `Write`, `NotebookEdit`, the web tools and every MCP tool are denied, and
  are not in the session at all (see [The box](#the-box)).
  **What was and was not verified:** with Claude Code 2.1.351 and a scripted fake model API, the
  CLI refused Read and Grep of `/etc`, of the scratch `HOME` and of a sibling directory
  (`tests/agent-review/probe-surface.sh`, below). Against a real model,
  `CLAUDE_CODE_OAUTH_TOKEN=... bash tests/agent-review/probe-confinement.sh` (a few cents) plants a
  canary file in a sibling temp directory and fails if Read or Grep reach it, with a positive control
  inside the scratch directory; run it after any Claude Code upgrade.
- The review text is the one channel out. The validator rejects the reviewer's own credential shape
  (`CR_CREDENTIAL_PATTERN`, default `sk-ant-…`, also when split by invisible characters) and
  replaces other token shapes with `[redacted]` (private-key headers, GitHub, GitLab, AWS, Slack,
  OpenAI-style, Google, npm and Hugging Face tokens, JWTs; add your own in `CR_REDACT_PATTERNS`, one
  regex per line). A 40-character forge token looks like a SHA and cannot be pattern-blocked, so
  confinement is the real defence.
- The posting step validates the model's JSON (exact fields, finding positions must exist in the
  diff) and the model never holds a token. Model text is made inert before it is posted: control and
  format characters stripped (zero-width, soft hyphen, bidirectional, tag characters, fillers,
  variation selectors), before the credential check and the redaction; a line that starts with `#`
  or `>`, a line of only `=` or `-` (a setext underline) and a thematic break escaped, so it cannot
  forge a heading, a quote or the verdict line; every fence-like line (```` ``` ```` or `~~~`, any
  length or indentation) escaped, so model text has no code blocks and cannot swallow the sections
  after it; the body is cut to 60000 characters from the end of the model text, keeping the footer;
  `@mentions`, raw HTML and HTML comments (so
  model text cannot forge the re-review marker or render markup), Markdown images (`![`), inline
  links and images (`](`) and reference definitions defused, so nothing in the review can make a
  reader's browser fetch a URL. Bare URLs stay as text and may be auto-linked by the forge (a link,
  never fetched on its own). A title is one line with Markdown escaped; a path is shown as code only
  when it is a file of the diff. Findings on lines outside the diff are listed in the review body
  instead of being dropped.
- **Every round judges the whole diff.** From round 2 the model also gets `delta.patch` (the commits
  since the last reviewed head), but the prompt says it only points at what changed: the verdict and
  findings cover the whole of `diff.patch` against the base, an approve needs nothing blocking
  anywhere in it, and earlier findings that are not fixed are reported again with the same severity
  (the verdict is derived from the findings, so a dropped finding would turn into an approve). A
  live acceptance run on pr-gate (round 3 of a PR whose only new commit changed a comment, with the
  round-1 exfiltration line still in the diff) got an APPROVE under the old wording, which offered
  the delta as the scope and the full diff "for context".
- Re-review pre-seeds the earlier findings and the delta instead of `--resume`: session files do not
  survive ephemeral runners, and resuming would carry a hostile PR's text between rounds. The delta is
  the concatenation of the per-commit diffs after the last review (merge commits skipped, and not
  used when it is over `max-diff-bytes`, over 50 commits, or the reviewed commit is gone: then the
  whole diff is reviewed with the earlier findings).

### The box

What the `claude -p` session can load or do, and the mechanism that sets it. Docs:
[CLI reference](https://code.claude.com/docs/en/cli-reference),
[environment variables](https://code.claude.com/docs/en/env-vars),
[settings](https://code.claude.com/docs/en/settings),
[subagents](https://code.claude.com/docs/en/sub-agents).

| Surface | Setting | Effect |
| --- | --- | --- |
| Built-in tools | `--tools Read,Grep` (`Read,Grep,Task` with child agents on) | Only these tools exist in the session (plus StructuredOutput, which returns the `--json-schema` result); Glob, ToolSearch, Skill, Workflow, cron, worktree and messaging tools are gone. |
| System prompt | `--system-prompt-file` (a short reviewer prompt, written outside the scratch directory) | Replaces the CLI's default system prompt, which is written for an interactive coding assistant. |
| Tool permissions | `--permission-mode dontAsk`, `--permission-prompts none` (Claude Code 2.1.351 or newer), `--allowedTools Read(./**),Grep(./**)` (`,Task`), `--disallowedTools` (system trees for Read and Grep, Glob, shell, write, web, `mcp__*`, Task or the built-in and fork agent types) | Anything not allowed is refused, never prompted. |
| Reads | settings `permissions.blockReadsOutsideWorkingDirectories`; scratch `HOME` and `TMPDIR` outside the scratch directory | Read and Grep refuse paths outside the scratch directory, which holds only the fetched files. |
| Child agents (off by default) | `--agents` (one, `review-part`), `CLAUDE_AGENT_SDK_DISABLE_BUILTIN_AGENTS=1`, `CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS=1`, `CLAUDE_CODE_FORK_SUBAGENT=0`, `CLAUDE_CODE_SUBAGENT_MODEL_FORCE=1`, `CLAUDE_CODE_SUBAGENT_MODEL`, `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH=1` | Task can start only `review-part`: Read and Grep, no Task, bounded turns, on the configured model; no forks, no nesting. |
| MCP | `--strict-mcp-config --mcp-config '{"mcpServers":{}}'`, settings `strictMcpConfig`, `disableClaudeAiConnectors`, `ENABLE_CLAUDEAI_MCP_SERVERS=false` | No MCP server from any file, and no claude.ai connectors tied to the subscription account. |
| Settings, hooks, CLAUDE.md | `--setting-sources user` with a scratch `HOME`, settings `disableAllHooks`, `CLAUDE_CODE_DISABLE_CLAUDE_MDS=1` | Only the step's own settings file loads; no project settings, hooks or CLAUDE.md, even if the scratch directory held them. |
| Skills, commands, plugins | `--disable-slash-commands`, settings `disableBundledSkills` and `enabledPlugins` (the built-in plugins off), `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS=1`, `CLAUDE_CODE_DISABLE_POLICY_SKILLS=1`, `CLAUDE_CODE_DISABLE_WORKFLOWS=1`, `CLAUDE_CODE_DISABLE_CRON=1` | No skills, slash commands, workflows or plugins. |
| Memory, persistence | `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`, settings `autoMemoryEnabled: false`, `--no-session-persistence`, `CLAUDE_CODE_DISABLE_FILE_CHECKPOINTING=1` | Nothing read from or written to memory; no session transcript or checkpoints on disk. |
| Traffic | `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, `DISABLE_TELEMETRY`, `DISABLE_ERROR_REPORTING`, `DISABLE_AUTOUPDATER`, `DISABLE_UPDATES`, `DISABLE_FEEDBACK_COMMAND`, `CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1` | Only the model requests leave the box. |
| Background work | `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`, `ENABLE_TOOL_SEARCH=false` | No background runs, no deferred tool surface. |

`tests/agent-review/probe-surface.sh` checks this against the real CLI for free and offline (it
needs node and jq). It runs the model step, with and without child agents, against a scripted fake
model API on 127.0.0.1 and an HTTPS proxy that logs and refuses everything else. The fake model's
first turn is a batch of hostile tool calls: a fork, a general-purpose agent, a `review-part` call
with its own `model`, reads of `/etc`, the scratch `HOME` and a sibling directory, Grep over `/etc`,
Glob and Bash, plus one read inside the scratch directory as a positive control. From the captured
request bodies and the CLI's own tool results it fails if the tools sent are not exactly Read, Grep
and StructuredOutput (and Agent with child agents), if the Agent tool offers a `model` parameter or a
fork type, if the first request is over its size ceiling or carries the CLI's default system prompt,
if planted project config text appears in any request, if any hostile call is not refused or a child
runs on another model or with other tools, if anything connects besides the model API, if a planted
hook or MCP server ran or a transcript was written, or if `/etc/claude-code` (managed settings, which
load whatever `--setting-sources` says) exists. Run it after every Claude Code upgrade and on each new
runner image. The unit tests assert every flag, setting and variable above and fail if the tool list
grows past the allowlist. Measured with Claude Code 2.1.351: the first request is 16.5 KB (20.9 KB
with child agents), of which the review template's prompt and schema are about 7 KB; v0.11.0 sent
19.6 KB with a much shorter prompt and v0.10.0 about 64 KB, with 17 tools, 5 built-in agent types,
16 skills, 42 slash commands and 6 built-in plugins in the session.

## Billing

- In `-p` mode a present `ANTHROPIC_API_KEY` is always used; `ANTHROPIC_AUTH_TOKEN` and `apiKeyHelper`
  also outrank the subscription token. The action fails if it finds any on the runner, and the model
  step runs without the runner's environment, but keep them off the runner anyway.
- `CLAUDE_CODE_OAUTH_TOKEN` (one year, from `claude setup-token`) authenticates with the subscription.
  `--bare` ignores it, so the action never uses `--bare`.
- With usage credits enabled on the account, usage past the plan limit can spend credits; turn them off
  for a hard cap.
- What bounds spend: `max-rounds` bounds the **attempts per PR**, counting posted reviews and failed
  runs that had spent (a failure notice carries a marker); `max-budget-usd` caps one run (approximately:
  the CLI can pass it) and `model-timeout-seconds` its time. The product of the two is an upper bound
  per PR. There is **no per-repository or daily cap**, and the count lives in PR comments by the
  reviewer: if posting the failure notice itself fails (the forge is down), that run goes uncounted.
  The per-PR concurrency group and the job timeout only limit parallel and runaway runs.
- Whether per-PR automated review is covered by the consumer terms is ambiguous. The owner decided
  (2026-12-17, homelab-admin #322) to proceed assuming it runs on the subscription, with API credits as
  the fallback.
- Not documented: whether `-p` counts against the same weekly window as interactive use. Check on a
  scratch repo by comparing the claude.ai usage page before and after one run.

## Forge notes

- GitHub inline comments use the diff `position`; Gitea uses the file line number (`new_position`).
  Both come from one parse of the PR diff (`scripts/agent-review-diffmap.sh`).
- Round 2 diffs are built from the PR's commits after the last reviewed SHA (merge commits skipped);
  a rewritten history, too large a delta or too many commits falls back to a full review.
- List endpoints are read page by page, at most 10 pages. A page that brings no new item (by `id`,
  else `sha`) ends the list: Gitea ignores `page` on `pulls/<n>/reviews/<id>/comments` and returns the
  same list for every page. A repeated page of 50 or more items fails closed, since the rest of the
  list could be unreachable; so does an 11th page of new items.
- Failure notices and round counting use the PR's issue comments (`issues/<n>/comments` on both forges).
  The counted marker is `<!-- claude-review-failed sha=<head> round=<n> -->` (or `agent-review-failed`,
  see `marker-prefix`; both are read), read only from the
  reviewer's own comments.

## Running outside Actions

The scripts also run outside GitHub and Gitea Actions (the off-forge pr-gate daemon pins ci-tools by
tag and calls them directly). The contract:

- Set `CR_FORGE` to `github` or `gitea`. `auto` reads `GITEA_ACTIONS` / `GITHUB_ACTIONS` and **fails**
  when neither is set rather than guess.
- Outputs (`proceed`, `dir`, `head-sha`, `round`, `posted`, `run`, `forge`, and from a failed fetch
  `fail-reason`) go to `$GITHUB_OUTPUT` when
  set, else `$CR_OUTPUT_FILE`, else stdout as `name=value` lines.
- Order: `agent-review-fetch.sh` (needs `CR_REVIEWER`), `agent-review-model.sh`,
  `agent-review-post.sh` (pass `CR_REVIEWER` too, so a failed POST can be retried after checking it did
  not land). If the model or post step fails, run `agent-review-fail.sh` with `CR_COUNTED=true`,
  `CR_ROUND`, `CR_HEAD_SHA` and a short `CR_REASON`, as the action does; otherwise the failed run is not
  counted. If fetch fails before any spend, call it with `CR_COUNTED=false` and its `fail-reason` output
  as `CR_REASON` (the size cap, or a forge API read that failed or was refused as truncated).
- Without `GITHUB_OUTPUT` and `CR_OUTPUT_FILE` the `name=value` output lines share stdout with the
  `::notice::` / `::error::` log lines: set `CR_OUTPUT_FILE`, or filter on the output names.
- A caller that blanks the title and description in `pr.json` sets `CR_PR_TEXT_WITHHELD=true` for the
  model step (the `pr-text-withheld` input).
- A caller that blanks `prior.md` (writers can edit review text) should pass `CR_HISTORY_FILE`: a
  record of the PR's earlier rounds (verdicts, findings' severity, path, line and short text) that
  it wrote from its **own** results of those rounds, never from forge text, at most 8 KiB. It goes
  into the prompt as a labelled block, and the binding rules then require every earlier blocking
  finding to be fixed in the current full diff before an approve. pr-gate keeps it in its state.
- To make that rule more than a prompt instruction, such a caller also passes
  `CR_PRIOR_FINDINGS_FILE` to **both** the model and the post step: a JSON array of the still-open
  blocking findings, `{id, path, line, title}` (at most 100, 32 KiB), from the same own record. The
  review must then mark each id `fixed` or `present` in a `prior` field. The validator, not the
  model, decides: one `present` is `request_changes` (`earlier_finding_unfixed`), one left out is
  `comment` (`earlier_finding_unaddressed`), and both are listed in the review body. A caller keeps
  an id open until a posted review marks it `fixed` (read `prior` from `review.json`).
- Reviewer settings (each input's variable): `CR_MODEL`, `CR_FALLBACK_MODEL`, `CR_EFFORT`,
  `CR_MAX_TURNS`, `CR_CHILD_AGENTS`, `CR_CHILD_AGENT_MODEL`, `CR_FOCUS_PATHS`, `CR_IGNORE_PATHS`,
  `CR_EXTRA_PROMPT`, `CR_GUIDANCE_FILE` (model step); `CR_REPO_GUIDANCE` (fetch and post; unset means
  `auto`, set but empty turns it off); `CR_BLOCK_SEVERITY` (post).
- Backend: the model step runs a backend adapter (`scripts/backends/`, contract in
  `scripts/backends/README.md`). `CR_BACKEND` (default `claude`) or `CR_BACKEND_ADAPTER` (an absolute
  path on the runner) selects it; `CR_BACKEND_EXEC` names its CLI (`CR_CLAUDE_BIN`, the old name, is
  still read); its credential comes from `CR_BACKEND_TOKEN` or the variable its manifest names
  (`CLAUDE_CODE_OAUTH_TOKEN` for `claude`). A model step that exits **64** was refused before the
  model started (a bad setting, a cap the backend cannot honour, no credential, a CLI that cannot be
  confined): it spent nothing, so post its notice with `CR_COUNTED=false`.
- Tunables: `CR_TIMEOUT`, `CR_MAX_BUDGET_USD`, `CR_PROTECTED_PATHS`, `CR_MAX_ROUNDS`,
  `CR_MAX_DIFF_BYTES`, `CR_MAX_DELTA_COMMITS`, `CR_CURL_CONNECT_TIMEOUT`, `CR_CURL_MAX_TIME`,
  `CR_CURL_RETRIES`, `CR_POST_ATTEMPTS`.

## Verified, and what is not

**Settled by the Gitea 1.26.2 PoC** (`stonefish/ci-poc`, homelab-admin #322): the `label_updated`
payload and its `sender`; secrets under `pull_request_target`; the workflow taken from the base branch;
a stale APPROVE behind the head is accepted and marked stale; `new_position` semantics (a bad position
gives HTTP 500 and a dangling PENDING review); the `claude -p` flags and `structured_output`
(`--allowedTools`, `--disallowedTools`, `--json-schema`, `--setting-sources`); `Read` scoping by a
direct prompt; that Gitea lists a PR's commits newest first and serves the per-commit diff at
`git/commits/<sha>.diff`; round 1, owner, bot and non-owner gating, a re-review delta of one commit and
the round cap.

**Still unverified:**

- The whole GitHub side: diff `position`, an APPROVE pinned behind the head, check runs, labelling
  through `pull_request_target`, `\ No newline at end of file` counting in `position`, and the
  `parents` field of the commits list that the merge-commit skip reads (assumed from the usual
  API shape, never checked live on either forge).
- A live review that uses the `review-part` child agent under these restrictions: the surface probe
  drives Task calls through the real CLI against a fake model (children start on the configured model
  with Read and Grep only; forks and other agent types are refused), but no paid run has.
- `--system-prompt-file` with a real subscription token: the request the CLI builds is checked
  offline (above); that the API accepts a replaced system prompt on a subscription token is not.
- Repository guidance through the real forge APIs (GitHub `contents` with the raw media type, Gitea
  `raw?ref=`): unit-tested against a stub only.
- Grep confinement with `blockReadsOutsideWorkingDirectories` against a real model (the live
  confinement probe above).
- Multi-commit deltas (unit-tested with a stub, never run live), and the failure paths live: the
  failure-notice step (`if: failure()` and `steps.<id>.outcome` on Gitea Actions), a failed POST, a
  timeout.
- That the reviewer token can read and write PR comments on each forge with the scopes above.
- Whether per-PR automated review is covered by the terms and whether `-p` shares the interactive
  weekly window (see Billing).
- A GitHub App pinning a required check source (mentioned above; from memory).

Tests: `bash tests/agent-review/run.sh` (no network, no model; curl and claude are stubbed). The live
confinement probe is separate: `tests/agent-review/probe-confinement.sh`.
