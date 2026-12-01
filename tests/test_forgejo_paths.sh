#!/usr/bin/env bash
# Drives the shared-Forgejo path/lease/choice helpers from opencode.sh.
set -euo pipefail

SCRIPT_DIR="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
ROOT="$( cd -- "${SCRIPT_DIR}/.." && pwd )"
TMP="$(mktemp -d)"
trap 'rm -rf -- "${TMP}"' EXIT

export FORGEJO_STATE_DIR="${TMP}/state"
export FORGEJO_CHOICE_ROOT="${TMP}/choices"
export FORGEJO_VOLUME="opencode-forgejo-test-volume"
export FORGEJO_CONTAINER_NAME="opencode-forgejo-test"
export FORGEJO_PORT=3610
# shellcheck source=../opencode.sh
source "${ROOT}/opencode.sh"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

pass() {
    echo "PASS: $*"
}

project_a="/home/example/workspace/project-a"
project_b="/home/example/workspace/project-b"

# --- single shared instance state, not per-project data ---
[[ "$(forgejo_lease_file)" == "${FORGEJO_STATE_DIR}/lease.lock" ]] \
    || fail "lease is not in the shared state dir"
[[ "$(forgejo_url_file)" == "${FORGEJO_STATE_DIR}/url" ]] \
    || fail "url file is not in the shared state dir"
[[ "$(forgejo_port_file)" == "${FORGEJO_STATE_DIR}/port" ]] \
    || fail "port file is not in the shared state dir"
[[ "$(forgejo_secret_path token)" == "/var/lib/gitea/.opencode/token" ]] \
    || fail "unexpected secret path: $(forgejo_secret_path token)"
[[ "${FORGEJO_CONTAINER}" == "opencode-forgejo-test" ]] \
    || fail "container override not applied"
pass "single shared state dir and volume-backed instance"

# --- remembered prompt choice, default no on first run ---
choice_file="$(forgejo_choice_file_for_project "${project_a}")"
[[ "${choice_file}" == "${FORGEJO_CHOICE_ROOT}/"* ]] || fail "choice file outside FORGEJO_CHOICE_ROOT: ${choice_file}"
[[ "$(forgejo_prompt_default_for_project "${project_a}")" == "n" ]] \
    || fail "first run must default to no"
[[ -z "$(forgejo_saved_choice_for_project "${project_a}")" ]] \
    || fail "unexpected saved choice on first run"
forgejo_save_choice_for_project "${project_a}" yes
[[ "$(forgejo_saved_choice_for_project "${project_a}")" == "yes" ]] \
    || fail "saved choice was not preserved"
[[ "$(forgejo_prompt_default_for_project "${project_a}")" == "y" ]] \
    || fail "saved yes choice was not preselected"
[[ "$(forgejo_prompt_default_for_project "${project_b}")" == "n" ]] \
    || fail "choice leaked between projects"
forgejo_save_choice_for_project "${project_a}" no
[[ "$(forgejo_prompt_default_for_project "${project_a}")" == "n" ]] \
    || fail "saved no choice was not preselected"
if forgejo_save_choice_for_project "${project_a}" maybe; then
    fail "invalid choice was accepted"
fi
pass "prompt defaults to no and remembers the previous per-project choice"

# --- shared leases block exclusive access, then release ---
( forgejo_acquire_session_lease && touch "${TMP}/lease-held"; sleep 1 ) &
lease_pid=$!
for _ in $(seq 1 100); do
    [[ -e "${TMP}/lease-held" ]] && break
    sleep 0.05
done
[[ -e "${TMP}/lease-held" ]] || fail "lease holder did not start"
if forgejo_acquire_exclusive; then
    forgejo_release_exclusive
    fail "exclusive lock acquired while a session lease was held"
fi
wait "${lease_pid}"
if ! forgejo_acquire_exclusive; then
    fail "exclusive lock still blocked after the session lease exited"
fi
forgejo_release_exclusive
pass "shared session leases block exclusive access until released"

# --- localhost-only, no SSH, anonymous read wiring ---
grep -q 'FORGEJO__server__HTTP_ADDR=127.0.0.1' "${ROOT}/opencode.sh" \
    || fail "Forgejo must bind HTTP_ADDR=127.0.0.1"
grep -q 'FORGEJO__server__DISABLE_SSH=true' "${ROOT}/opencode.sh" \
    || fail "Forgejo SSH must be disabled"
grep -q 'FORGEJO__server__START_SSH_SERVER=false' "${ROOT}/opencode.sh" \
    || fail "Forgejo must not start its SSH server"
grep -q 'FORGEJO__service__REQUIRE_SIGNIN_VIEW=false' "${ROOT}/opencode.sh" \
    || fail "anonymous read must remain enabled"
grep -q 'FORGEJO__repository__DEFAULT_PRIVATE=public' "${ROOT}/opencode.sh" \
    || fail "new repositories should default to public"
grep -q 'FORGEJO_VOLUME}:/var/lib/gitea' "${ROOT}/opencode.sh" \
    || fail "Forgejo data must use the shared Podman volume"
pass "loopback-only, SSH-off, anonymous-read, volume-backed configuration"

# --- session wiring ---
grep -q 'apply_forgejo_selection volume_args env_args "${OPENCODE_TMP}"' "${ROOT}/opencode.sh" \
    || fail "run_container must apply the Forgejo session selection"
grep -q 'finish_forgejo_session' "${ROOT}/opencode.sh" \
    || fail "run_container must handle the Forgejo exit prompt"
grep -q 'OPENCODE_FORGEJO_TOKEN_FILE=/tmp/forgejo-token' "${ROOT}/opencode.sh" \
    || fail "the agent token must be staged at /tmp/forgejo-token"
grep -q 'prompt_yn "${prompt_text}" "${prompt_default}"' "${ROOT}/opencode.sh" \
    || fail "the Forgejo prompt must use the remembered default"
grep -q 'use forgejo? \[y/N\]' "${ROOT}/opencode.sh" \
    || fail "the first-run prompt must default to no"
grep -q 'use forgejo? \[Y/n\]' "${ROOT}/opencode.sh" \
    || fail "the remembered-yes prompt must default to yes"
grep -q 'dst=${FORGEJO_SKILL_TARGET}' "${ROOT}/opencode.sh" \
    || fail "the Forgejo skill must be mounted conditionally"
pass "session env, token staging and conditional skill mount"

echo ""
echo "All shared Forgejo path/lease tests passed."
