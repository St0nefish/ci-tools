# ci-tools

Shared composite actions (with their scripts) for image-build CI. Each action ships its own
scripts next to it, so a pinned tag fixes both. Callers keep `runs-on`, `permissions`,
`environment` and triggers in their own workflow.

| Action | Does |
| --- | --- |
| `actions/prepare-tree` | Checks out a commit, or a PR head merged onto a pinned base, asserts the tree hash and keeps the caller's scripts aside. |
| `actions/image-build` | Builds one tree's image under `:build-tree-<tree>`, smoke-tests it with the caller's script, then tags `:tree-<tree>`. Reuses an existing tree image. `push: "false"` builds and smoke-tests locally and pushes nothing; `tag-tree: "false"` stops at `:build-tree-<tree>` for the caller to promote with `retag-image` (using its `promote-tags` output) after its own tests. `src-key` relabels an image already built from the same inputs (`:src-<key>`) instead of compiling. |
| `actions/retag-image` | Gives a digest more tags and verifies each names it. |
| `actions/image-arch` | Builds one trusted commit for a single platform (e.g. `linux/arm64` on a runner that can run it), smoke-tests it, and gives it `sha-<commit>-<suffix>` plus suffixed extra tags. Never touches the main image tags. Reuses an existing build. |
| `actions/bump-pins` | For Gitea callers: moves the caller's ci-tools pins to the newest tag and opens a PR (see below). |
| `actions/agent-review` | Reviews a PR with a model CLI backend (`claude -p` on the owner's subscription by default) when it is labelled, and posts it as a review by a reviewer account, on GitHub or Gitea. Spend-gated; see its README. `actions/claude-review` is its deprecated old path. |
| `actions/merge-gate` | Posts the `merge-gate` commit status for a PR head SHA from the merge policy per author class (owner, bot, automation, other), so native auto-merge can be armed by anyone. See its README. |
| `actions/no-hosted-linux` | Fails when a workflow or composite action in the checkout names a GitHub-hosted Linux runner label. |
| `actions/hosted-watch` | Scheduled scan of every repository of an owner for jobs on GitHub-hosted Linux runners: cancels the active ones, alerts a webhook. See its README. |

GitHub callers use `uses: St0nefish/ci-tools/actions/<name>@<tag>`; Gitea callers use
`uses: https://github.com/St0nefish/ci-tools/actions/<name>@<tag>`. Pin an exact tag.

```yaml
- uses: St0nefish/ci-tools/actions/prepare-tree@v0.1.0
  with: { ref: "${{ inputs.ref }}", tree: "${{ inputs.tree }}" }
- uses: St0nefish/ci-tools/actions/image-build@v0.1.0
  with:
    image: ghcr.io/owner/name
    tree: ${{ inputs.tree }}
    username: ${{ github.actor }}
    password: ${{ secrets.GITHUB_TOKEN }}
    smoke-script: smoke-test-image.sh
```

## Keeping Gitea callers current

GitHub callers get ci-tools bumps from Dependabot. Gitea has none, so a Gitea caller runs
`actions/bump-pins` weekly: it moves every `ci-tools/actions/*@vX.Y.Z` pin under
`.gitea/workflows` to the newest tag (never down) and opens a PR from `ci-tools-<version>`
as the token's user, closing older bump PRs it supersedes. Give it a bot token whose PRs
the repository's merge gate arms on open, so the bump lands once CI passes.

```yaml
on:
  schedule:
    - cron: "41 6 * * 1"
  workflow_dispatch:
jobs:
  bump:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
      - uses: https://github.com/St0nefish/ci-tools/actions/bump-pins@v0.7.1
        with:
          token: ${{ secrets.GIT_PUSH_TOKEN }}
          author: homelab-ci # the token's login: a bot token cannot read /user
```

Notes: `cache: gha` is unavailable on Gitea and under the `docker` buildx driver (used
automatically when `DOCKER_HOST` is set, i.e. rootless dind runners); use `cache: registry`
there. Secrets are passed as inputs, never inherited.
