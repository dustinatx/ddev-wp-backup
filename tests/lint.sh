#!/bin/bash
# Run shellcheck on wp-backup and the test files. uvx downloads the pinned
# version on first use and caches it; nothing is installed.
#
# Fails on warnings and errors only. SC2155 (`local x=$(...)` hides a failing
# command) is off: fixing it changes when `set -e` stops wp-backup, so it is not
# a lint-only edit.
set -euo pipefail

if ! command -v uvx >/dev/null 2>&1; then
    echo "Error: 'uvx' is required to run shellcheck (https://docs.astral.sh/uv/)." >&2
    exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")/.."
uvx --quiet --from shellcheck-py==0.12.0.1 shellcheck -S warning -e SC2155 \
    wp-backup tests/run.sh tests/lint.sh
echo "shellcheck: no warnings"
