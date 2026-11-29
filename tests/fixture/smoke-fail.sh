#!/usr/bin/env bash
# Smoke test that always fails, to prove a failing build never gets :tree-.
echo "::error::smoke-fail.sh fails on purpose for ${1:-?}"
exit 1
