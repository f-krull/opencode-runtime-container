#!/usr/bin/env bash
# Drives the shipped history_file_for_project() from opencode.sh.
set -euo pipefail

SCRIPT_DIR="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
ROOT="$( cd -- "${SCRIPT_DIR}/.." && pwd )"
# shellcheck source=../opencode.sh
source "${ROOT}/opencode.sh"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

pass() {
    echo "PASS: $*"
}

# --- isolation: different PROJECT_DIRs → different history files ---
path_a="/home/example/workspace/project-a"
path_b="/home/example/workspace/project-b"
hist_a="$(history_file_for_project "${path_a}")"
hist_b="$(history_file_for_project "${path_b}")"

[[ -n "${hist_a}" ]] || fail "empty history path for A"
[[ -n "${hist_b}" ]] || fail "empty history path for B"
[[ "${hist_a}" != "${hist_b}" ]] || fail "projects A and B share history path: ${hist_a}"
pass "distinct history files for distinct PROJECT_DIRs"

# --- location: under OPENCODE_DIR/history/, not inside PROJECT_DIR ---
[[ "${hist_a}" == "${OPENCODE_DIR}/history/"* ]] || fail "expected under ${OPENCODE_DIR}/history/, got ${hist_a}"
[[ "${hist_a}" != "${path_a}"* ]] || fail "history must not live inside PROJECT_DIR: ${hist_a}"
pass "history lives under tool state (${OPENCODE_DIR}/history/), outside project tree"

# --- stability: same PROJECT_DIR always same path ---
hist_a2="$(history_file_for_project "${path_a}")"
[[ "${hist_a}" == "${hist_a2}" ]] || fail "unstable path for same PROJECT_DIR: ${hist_a} vs ${hist_a2}"
pass "stable history path for same PROJECT_DIR"

# --- key is sha256 of absolute path (drives real sha256sum used by the function) ---
expected_key="$(printf '%s' "${path_a}" | sha256sum | awk '{print $1}')"
expected_path="${OPENCODE_DIR}/history/${expected_key}"
[[ "${hist_a}" == "${expected_path}" ]] || fail "expected ${expected_path}, got ${hist_a}"
pass "path is OPENCODE_DIR/history/\$(sha256 of PROJECT_DIR)"

# --- run_container wiring: sources still mount derived OPENCODE_HISTORY ---
grep -q 'OPENCODE_HISTORY="$(history_file_for_project "${PROJECT_DIR}")"' "${ROOT}/opencode.sh" \
    || fail "run_container must derive OPENCODE_HISTORY via history_file_for_project"
grep -q -- '-v "${OPENCODE_HISTORY}":/home/dev/.bash_history' "${ROOT}/opencode.sh" \
    || fail "must still bind-mount to /home/dev/.bash_history"
# no shared legacy single-file assignment at top level
if grep -q 'OPENCODE_HISTORY="${OPENCODE_DIR}/.bash_history"' "${ROOT}/opencode.sh"; then
    fail "legacy shared OPENCODE_HISTORY assignment still present"
fi
pass "run_container wires per-project history into the volume mount"

echo ""
echo "All history isolation tests passed."
