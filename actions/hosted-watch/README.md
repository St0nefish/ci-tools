# hosted-watch

Finds jobs on GitHub-hosted Linux runners in every non-archived repository of an account, cancels
the active ones and alerts a webhook. `actions/no-hosted-linux` checks one checkout on a PR; this
covers repositories without CI, direct pushes, labels built at run time and jobs GitHub starts
itself.

Each run:

1. reads the queued and in-progress runs, and the runs created in the last 24 hours. A job is a hit
   when its runner is GitHub-hosted and neither macOS nor Windows, or when it waits for a runner
   with a hosted Linux label. An active run with a hit is cancelled.
2. scans the default branch's workflows and composite actions with the same matcher as
   `actions/no-hosted-linux`. A workflow disabled in the repository settings is logged, not alerted.
3. sends one alert for what is new. A finished run is alerted once; anything still wrong is
   alerted again after a day. With nothing new it sends nothing.

The job fails when a repository could not be read, a cancel was refused or an alert was not
delivered. A hit that was handled leaves it green.

## Use

Run it in a **private** repository: the log names every repository it finds something in. The
runner must be self-hosted and needs bash, curl, jq and awk.

```yaml
on:
  schedule:
    - cron: "*/10 * * * *" # GitHub may start it late
  workflow_dispatch:
permissions: {}
concurrency:
  group: hosted-watch
jobs:
  watch:
    runs-on: self-hosted
    timeout-minutes: 10
    steps:
      - uses: St0nefish/ci-tools/actions/hosted-watch@<tag>
        with:
          token: ${{ steps.app.outputs.token }}
          webhook-url: ${{ secrets.ALERT_WEBHOOK_URL }}
```

- `token`: contents read and Actions read on every repository, and Actions write to cancel. Without
  the write, set `can-cancel: "false"`: hits are then alerted only.
- `webhook-url`: gets `{"text": "<markdown>"}`.
- `mode`: `scan`, `dry-run` (reads only) or `test` (one labelled test alert).
- `dependabot`: GitHub starts Dependabot's own update jobs, on a hosted Linux runner unless the
  repository setting "Runner type" is "Labeled runner" (private repositories only). `cancel`
  (default), `report` or `ignore`. Applies to private repositories (where a hosted Dependabot job
  means the self-hosted setting broke) and, with `dependabot-public: policy`, to public ones.
- `dependabot-public`: `exclude` (default) or `policy`. A run whose path is
  `dynamic/dependabot/dependabot-updates` in a repository whose `private` flag is false is GitHub's
  managed updater in a public repository, where GitHub allows no self-hosted runner. It is logged
  ("excluded: GitHub-managed Dependabot, public repo", also in the job summary), never alerted or
  cancelled. Matched on the run's path and the repository's flag, both set by GitHub.

Runs already examined are kept in the Actions cache; losing it costs one full scan and may repeat
alerts from the last day.

Tests: `bash tests/hosted-watch/run.sh`, on canned API answers. `scripts/hosted-watch.sh --fixture
<dir>` runs against such a directory by hand.
