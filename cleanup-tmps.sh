#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
STATE_DIR="${SCRIPT_DIR}/.opencode"
TMP_ROOT="${STATE_DIR}/tmp"

if [[ ! -e "${TMP_ROOT}" ]]; then
    echo "No temporary directories to remove."
    exit 0
fi

if [[ "$(realpath "${TMP_ROOT}")" != "$(realpath "${STATE_DIR}")/tmp" ]]; then
    echo "✗ Refusing to remove unexpected path: ${TMP_ROOT}" >&2
    exit 1
fi

rm -rf -- "${TMP_ROOT}"
echo "✓ Removed ${TMP_ROOT}"
