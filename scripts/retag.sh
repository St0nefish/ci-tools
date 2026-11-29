#!/usr/bin/env bash
# Gives an existing image digest one or more new tags and proves each tag now names it.
# By default a single-manifest image is copied verbatim under the same digest
# (`--prefer-index=false`); set RETAG_PREFER_INDEX=true to omit the flag for a
# multi-platform index.
# Usage: retag.sh <image> <digest> <tag>...
set -euo pipefail

dir=$(dirname "${BASH_SOURCE[0]}")
image=${1:?usage: retag.sh <image> <digest> <tag>...}
digest=${2:?usage: retag.sh <image> <digest> <tag>...}
shift 2
[[ $# -ge 1 ]] || {
  echo "::error::retag.sh: at least one tag is required" >&2
  exit 1
}
if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "::error::retag.sh: '${digest}' is not a sha256 digest" >&2
  exit 1
fi

flags=()
if [[ "${RETAG_PREFER_INDEX:-false}" != "true" ]]; then
  flags+=(--prefer-index=false)
fi

for tag in "$@"; do
  docker buildx imagetools create "${flags[@]}" --tag "${image}:${tag}" "${image}@${digest}"
  got=$("${dir}/image-digest.sh" "${image}:${tag}")
  if [[ "$got" != "$digest" ]]; then
    echo "::error::${image}:${tag} is '${got}' after the retag, expected ${digest}" >&2
    exit 1
  fi
  echo "${image}:${tag} -> ${digest}"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "${image}:${tag} -> ${digest}" >>"$GITHUB_STEP_SUMMARY"
  fi
done
