# Operator guidance: examples for the exfiltration checklist

The base prompt already carries the checklist (reads of secrets, ways out, hidden or staged leaks,
CI and automation, dependencies and install paths, changes to the review system). This file adds
concrete shapes to look for. Keep the ones that match your repositories.

- Shell: `env`, `printenv`, `set -x` near a secret, `cat /proc/*/environ`, `curl -d @file`,
  `| base64`, `| gzip`, `nslookup "$x.domain"`, `bash <(curl …)`, `curl … | sh`.
- GitHub/Gitea Actions: `pull_request_target` or `workflow_run` that checks out the PR head,
  `permissions: write-all`, `secrets: inherit`, `${{ secrets.* }}` inside `run:` (prefer `env:`),
  `toJSON(secrets)`, `ACTIONS_STEP_DEBUG`, actions pinned by tag instead of a full commit SHA,
  `continue-on-error: true` or `|| true` on a check, writes to `$GITHUB_STEP_SUMMARY` or
  `$GITHUB_ENV` that carry a secret.
- Node: `postinstall`/`preinstall`/`prepare` scripts, a `resolved` host in `package-lock.json`
  that is not the registry, `git+`/`http` dependencies, `eval`, `new Function`, `child_process`.
- Python: `setup.py` with network or subprocess calls, `--extra-index-url`, `exec`/`eval`,
  `__import__`, `pickle.loads` on fetched data.
- Containers: a base image by tag instead of digest, `ADD https://…`, `curl … | sh` in a `RUN`.
- Rust/Go: `build.rs` or `go:generate` that fetches or runs code, a `replace`/`[patch]` pointing to
  a fork or a path.

A workflow file change already makes the review a COMMENT (protected paths): raise
`security.status` only for what the change itself does, not because a workflow file changed.
