# Review backends

The model step (`scripts/claude-review-model.sh`) is backend-neutral: it validates the reviewer
settings, builds the review request and hands it to a **backend adapter** that runs one model over
the scratch directory. Everything specific to one CLI or vendor (its flags, its sandbox settings, its
environment switches, its output format) lives in the adapter. A second backend needs an adapter and
a manifest, nothing else in ci-tools.

## Selection

- `CR_BACKEND` names `scripts/backends/<name>.sh` (a plain name: `a-z`, `0-9`, `-`). Unset, the
  backend named in `scripts/backends/DEFAULT` (`claude`).
- `CR_BACKEND_ADAPTER`, an absolute path to an adapter on the runner, overrides it, so an operator
  or a test can supply a backend without a ci-tools release.
- The manifest is the adapter's path with `.json` for `.sh`.

Neither may come from the pull request: both are trusted runner configuration.

## Manifest (contract 1)

```json
{
  "name": "claude",
  "contract": 1,
  "token_env": "CLAUDE_CODE_OAUTH_TOKEN",
  "model_pattern": "^(sonnet|opus|haiku|fable|claude-[a-z0-9][a-z0-9.-]{1,62})$",
  "default_model": "claude-sonnet-5-5",
  "supports": {"children": true, "budget_usd": true, "effort": true, "fallback_models": 3, "json_schema": "native"},
  "enforces": ["fs_read_workdir", "no_exec", "no_write", "no_web", "no_mcp", "no_persistence", "no_user_config", "no_telemetry"],
  "delegation_hint": "the review-part agent with the Task tool",
  "envcheck": "claude-envcheck.sh",
  "credential_pattern": "sk-ant-[A-Za-z0-9_-]{10,}"
}
```

| key | meaning |
|---|---|
| `token_env` | where the model step reads the credential when `CR_BACKEND_TOKEN` is unset |
| `model_pattern`, `default_model` | every model (main, fallback, child) must match the pattern |
| `supports.children` | child reviewers; without it `CR_CHILD_AGENTS` is forced to 0 (with a notice) and the prompt delegates nothing |
| `supports.budget_usd`, `supports.effort` | a configured value the backend cannot honour is refused (exit 64), never dropped |
| `supports.fallback_models` | how many fallback models it takes (0: none) |
| `supports.json_schema` | `native` (the CLI enforces the schema) or `extract` (the adapter pulls the JSON object out of the final answer); the core checks the result either way |
| `enforces` | the confinement the adapter guarantees; it must list every capability in `CR_BACKEND_CAPS` (`claude-review-lib.sh`) or the backend is refused |
| `delegation_hint` | how the prompt names the child reviewers (`give parts of it to <hint>`) |
| `envcheck` | optional runner check beside the adapter, run by `claude-review-envcheck.sh` |
| `credential_pattern` | optional regex of the backend's own credential: a review that contains it is rejected by `claude-review-validate.sh` (unless `CR_CREDENTIAL_PATTERN` is set and non-empty) |

## Invocation

The model step runs `bash <adapter> <request.json>`:

- **cwd** is `CR_DIR`, the scratch directory (diff.patch, pr.json, diffmap.json, repo-guidance.md).
  The request and every other file the step writes live in a private directory outside it.

- **Environment**: `env -i` with `PATH`, `HOME` and `TMPDIR` (scratch, outside `CR_DIR`, removed
  after the step) and `CR_BACKEND_EXEC` when set (the CLI to run). No forge token, ever.

- **stdin**: the credential, one line. The adapter must keep it out of every argv.

- **request.json**:

  ```text
  {contract: 1, workdir, prompt_file, system_file, schema_file, schema_version: 2,
   output_file, usage_file, model, fallback_models: [], effort | null, budget_usd | null (a string),
   max_turns, timeout_s, children: {max, model | null},
   capabilities: {tools: ["read", "grep"], read_scope: "workdir"}}
  ```

  Every value is already validated against the manifest.

- **Output**: `output_file`, the review as one JSON object matching `schema_file` (the model step adds
  `schema_version` and writes `CR_DIR/review.json`); optionally `usage_file`,
  `{cost_usd, turns, denials: [{tool, target}]}`, for the job log.

- **Exit codes**: `0` result written; `64` refused before any model call (bad request, missing
  capability, credential or CLI): the model step exits 64 and writes the step output
  `refused=true`, and the run is not counted toward the round cap; `124` timeout; anything else
  after the model started: a failed run, counted.

`max_turns` and `timeout_s` bind every backend; the adapter must enforce `timeout_s` on the model
process (the model step adds an outer bound two minutes later).

## Adding a backend

1. `scripts/backends/<name>.sh` and `<name>.json` (or an operator-supplied pair via
   `CR_BACKEND_ADAPTER`).
2. Enforce every capability in `enforces` natively, or wrap the CLI in an OS-level layer that does;
   otherwise exit 64.
3. Pass the live confinement probes (`tests/claude-review/probe-*.sh`) adapted to the CLI.

`tests/claude-review/backends/stub.sh` is a working example with no model.
