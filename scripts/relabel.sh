#!/usr/bin/env bash
# Pushes <image>:<tag>: the tested image <base digest> with the revision label of a
# different tree, plus any extra Dockerfile lines in RELABEL_LINES (e.g. an ENV that names
# the tree). Nothing is compiled; every layer is the base's. This lets a tree whose image
# inputs did not change reuse an earlier image and still carry its own identity.
#
# Usage: relabel.sh <image> <base digest> <tag> <revision>
#   <revision>  the full 40-hex hash recorded in org.opencontainers.image.revision
# Env: RELABEL_LINES  optional extra Dockerfile lines appended after the LABEL
# Needs: docker buildx and a registry login with push rights.
set -euo pipefail

usage="usage: relabel.sh <image> <base digest> <tag> <revision>"
image=${1:?$usage}
digest=${2:?$usage}
tag=${3:?$usage}
revision=${4:?$usage}
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || {
  echo "::error::relabel.sh: '${digest}' is not a sha256 digest" >&2
  exit 1
}
[[ "$revision" =~ ^[0-9a-f]{40}$ ]] || {
  echo "::error::relabel.sh: '${revision}' is not a full 40-hex hash" >&2
  exit 1
}

# An empty context: the Dockerfile copies nothing.
ctx=$(mktemp -d)
trap 'rm -rf "$ctx"' EXIT
{
  echo "FROM ${image}@${digest}"
  echo "LABEL org.opencontainers.image.revision=${revision}"
  if [[ -n "${RELABEL_LINES:-}" ]]; then
    printf '%s\n' "$RELABEL_LINES"
  fi
} >"${ctx}/Dockerfile"
docker buildx build --push --provenance=false --tag "${image}:${tag}" --file "${ctx}/Dockerfile" "$ctx"
