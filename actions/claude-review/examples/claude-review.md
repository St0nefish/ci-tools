# Review guidance for this repository

- This is a Bash + jq service. Every script runs under `set -euo pipefail`; flag a pipeline or
  `$(...)` whose failure would be silently ignored.
- Secrets live in files under `/run/secrets`; flag any change that could put a token in argv, the
  environment of a child process, or a log line.
- `lib/decide.jq` decides merges: treat any change to it as high risk and check the tests cover the
  new branch.
- Do not comment on formatting, quoting style or naming; `shfmt` and `shellcheck` run in CI.
