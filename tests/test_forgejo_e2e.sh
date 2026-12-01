#!/usr/bin/env bash
# End-to-end test for the shared Forgejo instance: start an isolated instance
# (own container/volume/port), then create a user, public repo, milestone,
# issue and PR. Requires Podman and network access on first run (image pull).
# Opt in with RUN_FORGEJO_E2E=1.
set -euo pipefail

SCRIPT_DIR="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
ROOT="$( cd -- "${SCRIPT_DIR}/.." && pwd )"

if [[ "${RUN_FORGEJO_E2E:-0}" != "1" ]]; then
    echo "SKIP: set RUN_FORGEJO_E2E=1 to run the Forgejo end-to-end test"
    exit 0
fi

E2E_ROOT="${ROOT}/.opencode/forgejo-e2e"
CONTAINER_NAME="opencode-forgejo-e2e"

cleanup() {
    podman rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
    podman volume rm -f "${FORGEJO_VOLUME}" >/dev/null 2>&1 || true
    rm -rf -- "${E2E_ROOT}"
}
trap cleanup EXIT

rm -rf -- "${E2E_ROOT}"
mkdir -p "${E2E_ROOT}"

export FORGEJO_VOLUME="opencode-forgejo-e2e-data"
export FORGEJO_CONTAINER_NAME="${CONTAINER_NAME}"
export FORGEJO_STATE_DIR="${E2E_ROOT}/state"
export FORGEJO_CHOICE_ROOT="${E2E_ROOT}/choices"
export FORGEJO_PORT=3810
# shellcheck source=../opencode.sh
source "${ROOT}/opencode.sh"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

pass() {
    echo "PASS: $*"
}

expect_eq() {
    [[ "$1" == "$2" ]] || fail "$3 (got '$1', want '$2')"
    pass "$3"
}

url="$(start_forgejo)"
[[ "${url}" == http://127.0.0.1:* ]] || fail "unexpected URL: ${url}"
token="$(forgejo_read_secret token)"
[[ -n "${token}" ]] || fail "missing admin token in the data volume"

api() {
    curl -fsS -H "Authorization: token ${token}" -H 'Content-Type: application/json' "$@"
}

expected_version="${FORGEJO_IMAGE##*:}"
expected_version="${expected_version%-rootless}"
expect_eq "$(curl -fsS "${url}/api/v1/version" | jq -r '.version' | cut -d+ -f1)" "${expected_version}" \
    "Forgejo reports the pinned version"

expect_eq "$(api "${url}/api/v1/user" | jq -r '.login')" "opencode" \
    "admin token authenticates"
expect_eq "$(api "${url}/api/v1/user" | jq -r '.is_admin')" "true" \
    "admin token has admin rights"

api -X POST "${url}/api/v1/user/repos" -d '{
  "name": "demo",
  "description": "shared demo",
  "private": false,
  "auto_init": true,
  "default_branch": "main"
}' >/dev/null
expect_eq "$(api "${url}/api/v1/repos/opencode/demo" | jq -r '.private')" "false" \
    "repo created public"

expect_eq "$(curl -fsS "${url}/api/v1/repos/opencode/demo" | jq -r '.full_name')" "opencode/demo" \
    "public repo is readable without authentication"

api -X POST "${url}/api/v1/admin/users" -d '{
  "username": "alice",
  "email": "alice@localhost",
  "password": "Alice-local-123456",
  "must_change_password": false
}' >/dev/null
expect_eq "$(api "${url}/api/v1/users/alice" | jq -r '.login')" "alice" \
    "admin token can create users"

api -X POST "${url}/api/v1/repos/opencode/demo/milestones" \
    -d '{"title":"v1.0","description":"first"}' >/dev/null
expect_eq "$(curl -fsS "${url}/api/v1/repos/opencode/demo/milestones" | jq -r '.[0].title')" "v1.0" \
    "milestone created and anonymously readable"

api -X POST "${url}/api/v1/repos/opencode/demo/issues" \
    -d '{"title":"First issue","body":"hello","milestone":1}' >/dev/null
expect_eq "$(curl -fsS "${url}/api/v1/repos/opencode/demo/issues" | jq -r '.[0].title')" "First issue" \
    "issue created and anonymously readable"

content="$(printf 'change\n' | base64 -w0)"
api -X POST "${url}/api/v1/repos/opencode/demo/contents/change.txt" -d "$(jq -n \
    --arg content "${content}" \
    '{content: $content, message: "Add change", branch: "main", new_branch: "feature"}')" >/dev/null
pr_json="$(api -X POST "${url}/api/v1/repos/opencode/demo/pulls" \
    -d '{"head":"feature","base":"main","title":"Add change","body":"PR body"}')"
pr_number="$(jq -r '.number' <<< "${pr_json}")"
expect_eq "$(curl -fsS "${url}/api/v1/repos/opencode/demo/pulls" | jq -r '.[0].title')" "Add change" \
    "pull request created and anonymously readable"

human_user="$(forgejo_read_secret human-user)"
human_password="$(forgejo_read_secret human-password)"
[[ -n "${human_user}" && -n "${human_password}" ]] || fail "missing human credentials"
[[ "${human_user}" != "opencode" ]] || fail "human account must differ from the agent account"
expect_eq "$(curl -fsS -u "${human_user}:${human_password}" "${url}/api/v1/user" | jq -r '.login')" \
    "${human_user}" "human account authenticates"
api -X PUT "${url}/api/v1/repos/opencode/demo/collaborators/${human_user}" \
    -d '{"permission":"write"}' >/dev/null
review_json="$(curl -fsS -u "${human_user}:${human_password}" \
    -H 'Content-Type: application/json' -X POST \
    "${url}/api/v1/repos/opencode/demo/pulls/${pr_number}/reviews" \
    -d '{"event":"REQUEST_CHANGES","body":"Requesting changes as the human reviewer."}')"
expect_eq "$(jq -r '.state' <<< "${review_json}")" "REQUEST_CHANGES" \
    "human can request changes on an agent-authored PR"
expect_eq "$(jq -r '.user.login' <<< "${review_json}")" "${human_user}" \
    "request-changes review is attributed to the human"

git clone -q "${url}/opencode/demo.git" "${E2E_ROOT}/clone"
expect_eq "$(git -C "${E2E_ROOT}/clone" rev-parse --abbrev-ref HEAD)" "main" \
    "public repository clones without authentication"

mkdir -p "${E2E_ROOT}/home"
export HOME="${E2E_ROOT}/home"
git config --global user.email "opencode@localhost"
git config --global user.name "OpenCode"
git config --global credential.helper store
printf 'http://opencode:%s@%s\n' "${token}" "${url#http://}" > "${HOME}/.git-credentials"
chmod 600 "${HOME}/.git-credentials"
git clone -q "${url}/opencode/demo.git" "${E2E_ROOT}/clone-push"
git -C "${E2E_ROOT}/clone-push" switch -c feature-git >/dev/null
printf 'git change\n' > "${E2E_ROOT}/clone-push/git-change.txt"
git -C "${E2E_ROOT}/clone-push" add git-change.txt
git -C "${E2E_ROOT}/clone-push" commit -q -m "Add git change"
git -C "${E2E_ROOT}/clone-push" push -q -u origin feature-git
api -X POST "${url}/api/v1/repos/opencode/demo/pulls" \
    -d '{"head":"feature-git","base":"main","title":"Add git change"}' >/dev/null
expect_eq "$(curl -fsS "${url}/api/v1/repos/opencode/demo/pulls?state=all" \
    | jq -r '.[] | select(.title == "Add git change") | .title')" "Add git change" \
    "authenticated git push and PR creation"

port="${url##*:}"
port="${port%/}"
if command -v python3 >/dev/null 2>&1; then
    listeners="$(python3 - "${port}" <<'PY'
import socket, struct, sys
port = int(sys.argv[1])
found = []
for path in ("/proc/net/tcp", "/proc/net/tcp6"):
    try:
        lines = open(path).read().splitlines()[1:]
    except FileNotFoundError:
        continue
    for line in lines:
        fields = line.split()
        addr, raw_port = fields[1].split(":")
        if fields[3] != "0A" or int(raw_port, 16) != port:
            continue
        if path.endswith("tcp"):
            found.append(socket.inet_ntoa(struct.pack("<I", int(addr, 16))))
        else:
            found.append("ipv6:" + addr)
print(",".join(sorted(set(found))))
PY
)"
    expect_eq "${listeners}" "127.0.0.1" "Forgejo listens on loopback only"
fi

echo ""
echo "Shared Forgejo end-to-end test passed."
