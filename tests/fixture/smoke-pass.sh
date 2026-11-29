#!/usr/bin/env bash
# Smoke test that passes: the fixture image prints "fixture ok".
set -euo pipefail
ref=${1:?usage: smoke-pass.sh <image ref> [args...]}
[[ "$(docker run --rm "$ref")" == "fixture ok" ]]
echo "smoke test passed: ${ref}"
