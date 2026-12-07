#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
FORGEJO_SELF="${SCRIPT_DIR}/$(basename -- "${BASH_SOURCE[0]}")"

# Rootless Podman API socket on the host. The container talks to the host's
# user-level Podman through this socket (never a privileged daemon).
PODMAN_SOCKET="${PODMAN_SOCKET:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock}"

PROJECT_DIR="$(realpath "$(pwd)")"
VERSION_FILE="${SCRIPT_DIR}/.opencode-version"
OPENCODE_DIR="${SCRIPT_DIR}/.opencode"
OPENCODE_BASHRC="${OPENCODE_DIR}/.bashrc"

OPENCODE_VERSION="${OPENCODE_VERSION:-latest}"

# --- Local Forgejo ---------------------------------------------------------
# One shared Forgejo instance for all projects (no per-project isolation).
# Data lives in a Podman volume, outside every agent-visible mount; only a
# per-session copy of the admin token is placed in the project's /tmp.
FORGEJO_IMAGE="${FORGEJO_IMAGE:-codeberg.org/forgejo/forgejo:17.0.2-rootless}"
FORGEJO_VOLUME="${FORGEJO_VOLUME:-opencode-forgejo-data}"
FORGEJO_CONTAINER="${FORGEJO_CONTAINER_NAME:-opencode-forgejo}"
FORGEJO_STATE_DIR="${FORGEJO_STATE_DIR:-${OPENCODE_DIR}/forgejo-instance}"
FORGEJO_CHOICE_ROOT="${FORGEJO_CHOICE_ROOT:-${OPENCODE_DIR}/forgejo-choice}"
FORGEJO_SKILL_SRC="${SCRIPT_DIR}/forgejo/skill"
FORGEJO_SKILL_TARGET="${SCRIPT_DIR}/skills/forgejo"
FORGEJO_ADMIN_USER="${FORGEJO_ADMIN_USER:-opencode}"
FORGEJO_ADMIN_EMAIL="${FORGEJO_ADMIN_EMAIL:-opencode@localhost}"
FORGEJO_HUMAN_USER="${FORGEJO_HUMAN_USER:-$(id -un 2>/dev/null || echo human)}"
FORGEJO_PORT="${FORGEJO_PORT:-3210}"
FORGEJO_PORT_SPAN="${FORGEJO_PORT_SPAN:-200}"
[[ "${FORGEJO_PORT}" =~ ^[0-9]+$ ]] || FORGEJO_PORT=3210
[[ "${FORGEJO_PORT_SPAN}" =~ ^[1-9][0-9]*$ ]] || FORGEJO_PORT_SPAN=200

FORGEJO_MODE=ask
FORGEJO_EXIT_MODE="${OPENCODE_FORGEJO_EXIT:-ask}"
case "${FORGEJO_EXIT_MODE}" in
    ask|stop|keep) ;;
    *) FORGEJO_EXIT_MODE=ask ;;
esac
FORGEJO_FORCE=false
FORGEJO_SESSION_ACTIVE=false
FORGEJO_LEASE_HELD=false
FORGEJO_EXCLUSIVE_HELD=false
FORGEJO_SESSION_URL=""

project_key_for_dir() {
    printf '%s' "$1" | sha256sum | awk '{print $1}'
}

# --- Local Forgejo helpers -------------------------------------------------

forgejo_state_file() {
    printf '%s/%s\n' "${FORGEJO_STATE_DIR}" "$1"
}

forgejo_port_file()       { forgejo_state_file port; }
forgejo_url_file()        { forgejo_state_file url; }
forgejo_lease_file()      { forgejo_state_file lease.lock; }
forgejo_start_lock_file() { forgejo_state_file start.lock; }

forgejo_choice_file_for_project() {
    local key
    key="$(project_key_for_dir "$1")"
    printf '%s/%s\n' "${FORGEJO_CHOICE_ROOT}" "${key}"
}

forgejo_saved_choice_for_project() {
    local file
    file="$(forgejo_choice_file_for_project "$1")"
    [[ -s "${file}" ]] || return 0
    cat "${file}"
}

forgejo_save_choice_for_project() {
    local project_dir="$1" choice="$2" file tmp
    case "${choice}" in
        yes|no) ;;
        *) return 1 ;;
    esac
    file="$(forgejo_choice_file_for_project "${project_dir}")"
    mkdir -p -- "$(dirname "${file}")"
    tmp="$(mktemp)"
    printf '%s\n' "${choice}" > "${tmp}"
    mv "${tmp}" "${file}"
}

# First run (no saved answer) defaults to no; later runs preselect the saved
# answer. Explicit --forgejo/--no-forgejo flags bypass this and do not change it.
forgejo_prompt_default_for_project() {
    case "$(forgejo_saved_choice_for_project "$1")" in
        yes) printf 'y\n' ;;
        *)   printf 'n\n' ;;
    esac
}

forgejo_container_status() {
    podman container inspect --format '{{.State.Status}}' \
        "${FORGEJO_CONTAINER}" 2>/dev/null || true
}

forgejo_label() {
    local value
    value="$(podman container inspect \
        --format "{{index .Config.Labels \"$1\"}}" \
        "${FORGEJO_CONTAINER}" 2>/dev/null || true)"
    [[ "${value}" == "<no value>" ]] && value=""
    printf '%s\n' "${value}"
}

forgejo_url() {
    local url
    url="$(forgejo_label opencode.forgejo.url)"
    if [[ -z "${url}" && -s "$(forgejo_url_file)" ]]; then
        url="$(cat "$(forgejo_url_file)")"
    fi
    printf '%s\n' "${url}"
}

forgejo_image_exists() {
    podman image inspect "${FORGEJO_IMAGE}" >/dev/null 2>&1
}

forgejo_volume_exists() {
    podman volume inspect "${FORGEJO_VOLUME}" >/dev/null 2>&1
}

forgejo_secret_path() {
    printf '/var/lib/gitea/.opencode/%s\n' "$1"
}

# Read/write secret files inside the data volume without mounting the volume
# into the agent container. When the server is stopped, a short-lived helper
# container accesses the volume instead.
forgejo_read_secret() {
    local key="$1" path
    path="$(forgejo_secret_path "${key}")"
    if [[ "$(forgejo_container_status)" == "running" ]]; then
        podman exec "${FORGEJO_CONTAINER}" cat "${path}" 2>/dev/null
        return $?
    fi
    forgejo_volume_exists || return 1
    forgejo_image_exists || return 1
    podman run --rm --network none --userns=keep-id \
        -v "${FORGEJO_VOLUME}:/var/lib/gitea:ro" \
        --entrypoint cat "${FORGEJO_IMAGE}" "${path}" 2>/dev/null
}

forgejo_write_secret() {
    local key="$1" path
    path="$(forgejo_secret_path "${key}")"
    if [[ "$(forgejo_container_status)" == "running" ]]; then
        podman exec -i "${FORGEJO_CONTAINER}" sh -c \
            "umask 077; mkdir -p /var/lib/gitea/.opencode; cat > '${path}'"
        return $?
    fi
    forgejo_volume_exists || podman volume create "${FORGEJO_VOLUME}" >/dev/null || return 1
    forgejo_image_exists || return 1
    podman run --rm -i --network none --userns=keep-id \
        -v "${FORGEJO_VOLUME}:/var/lib/gitea" \
        --entrypoint sh "${FORGEJO_IMAGE}" \
        -c "umask 077; mkdir -p /var/lib/gitea/.opencode; cat > '${path}'"
}

forgejo_port_available() {
    local port="$1"
    if command -v timeout >/dev/null 2>&1; then
        ! timeout 2 bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}" 2>/dev/null
    else
        ! (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null
    fi
}

# Reuse the previous port when possible; otherwise scan upward from the
# configured base. A persistent port keeps git remotes and bookmarks valid.
forgejo_choose_port() {
    local port_file stored i port
    port_file="$(forgejo_port_file)"

    if [[ -s "${port_file}" ]]; then
        stored="$(cat "${port_file}")"
        if [[ "${stored}" =~ ^[0-9]+$ ]] && forgejo_port_available "${stored}"; then
            printf '%s\n' "${stored}"
            return 0
        fi
    fi

    for (( i = 0; i < FORGEJO_PORT_SPAN; i++ )); do
        port=$(( FORGEJO_PORT + i ))
        if forgejo_port_available "${port}"; then
            printf '%s\n' "${port}"
            return 0
        fi
    done
    return 1
}

forgejo_wait_ready() {
    local url="$1" i
    for (( i = 0; i < 120; i++ )); do
        if curl -fsS -m 2 "${url}/api/v1/version" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    return 1
}

# Warn if anything other than loopback is listening on the port. The Forgejo
# config binds 127.0.0.1; this catches accidental exposure.
forgejo_warn_if_exposed() {
    local port="$1" addr
    command -v ss >/dev/null 2>&1 || return 0
    while IFS= read -r addr; do
        [[ -n "${addr}" ]] || continue
        case "${addr}" in
            127.0.0.1:*|\[::1\]:*) ;;
            *) echo "⚠ Forgejo is listening on ${addr}, not just loopback" >&2 ;;
        esac
    done < <(ss -ltnH "sport = :${port}" 2>/dev/null | awk '{print $4}')
    return 0
}

forgejo_generate_password() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 24 | tr -d '\n'
    else
        head -c 24 /dev/urandom | base64 | tr -d '\n'
    fi
}

forgejo_token_works() {
    local url="$1" token="$2"
    [[ -n "${token}" ]] || return 1
    curl -fsS -m 3 -H "Authorization: token ${token}" \
        "${url}/api/v1/user" >/dev/null 2>&1
}

forgejo_ensure_admin_and_token() {
    local url="$1"
    local password token token_name password_generated=false

    password="$(forgejo_read_secret admin-password || true)"
    if [[ -z "${password}" ]]; then
        password="$(forgejo_generate_password)"
        if ! printf '%s\n' "${password}" | forgejo_write_secret admin-password; then
            echo "✗ Could not store the Forgejo admin password" >&2
            return 1
        fi
        password_generated=true
    fi

    if ! podman exec "${FORGEJO_CONTAINER}" forgejo admin user create \
        --username "${FORGEJO_ADMIN_USER}" \
        --email "${FORGEJO_ADMIN_EMAIL}" \
        --password "${password}" \
        --admin \
        --must-change-password=false >/dev/null 2>&1; then
        # The user usually already exists. Only reset its password when we
        # just generated the file, so a human-changed password is preserved.
        if [[ "${password_generated}" == true ]]; then
            podman exec "${FORGEJO_CONTAINER}" forgejo admin user change-password \
                --username "${FORGEJO_ADMIN_USER}" \
                --password "${password}" \
                --must-change-password=false >/dev/null 2>&1 || true
        fi
    fi

    token="$(forgejo_read_secret token || true)"
    if forgejo_token_works "${url}" "${token}"; then
        return 0
    fi

    token_name="opencode-local-$(date +%s)-${RANDOM}"
    token="$(podman exec "${FORGEJO_CONTAINER}" forgejo admin user generate-access-token \
        --username "${FORGEJO_ADMIN_USER}" \
        --token-name "${token_name}" \
        --scopes all --raw 2>/dev/null | tail -n 1 | tr -d '[:space:]')" || true
    if [[ -z "${token}" ]]; then
        echo "✗ Could not create a Forgejo access token" >&2
        return 1
    fi
    if ! printf '%s\n' "${token}" | forgejo_write_secret token; then
        echo "✗ Could not store the Forgejo access token" >&2
        return 1
    fi
    if ! forgejo_token_works "${url}" "${token}"; then
        echo "✗ Forgejo access token validation failed" >&2
        return 1
    fi
    return 0
}

# The human web account is deliberately separate from the agent API account:
# the agent authors PRs, so the human must not be the PR author to be able to
# request changes on them.
forgejo_ensure_human_account() {
    local human_user human_password password_generated=false

    human_user="$(forgejo_read_secret human-user || true)"
    if [[ -z "${human_user}" ]]; then
        human_user="${FORGEJO_HUMAN_USER}"
        if [[ -z "${human_user}" || "${human_user}" == "${FORGEJO_ADMIN_USER}" ]]; then
            human_user="human"
        fi
        if ! printf '%s\n' "${human_user}" | forgejo_write_secret human-user; then
            echo "✗ Could not store the Forgejo human username" >&2
            return 1
        fi
    fi

    human_password="$(forgejo_read_secret human-password || true)"
    if [[ -z "${human_password}" ]]; then
        human_password="$(forgejo_generate_password)"
        if ! printf '%s\n' "${human_password}" | forgejo_write_secret human-password; then
            echo "✗ Could not store the Forgejo human password" >&2
            return 1
        fi
        password_generated=true
    fi

    if ! podman exec "${FORGEJO_CONTAINER}" forgejo admin user create \
        --username "${human_user}" \
        --email "${human_user}@localhost" \
        --password "${human_password}" \
        --admin \
        --must-change-password=false >/dev/null 2>&1; then
        if [[ "${password_generated}" == true ]]; then
            podman exec "${FORGEJO_CONTAINER}" forgejo admin user change-password \
                --username "${human_user}" \
                --password "${human_password}" \
                --must-change-password=false >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

forgejo_print_credentials() {
    local human_user human_password
    human_user="$(forgejo_read_secret human-user || true)"
    human_password="$(forgejo_read_secret human-password || true)"
    [[ -n "${human_user}" && -n "${human_password}" ]] || return 0
    echo "  human web login: ${human_user} / ${human_password}" >&2
    echo "  agent API user:  ${FORGEJO_ADMIN_USER}" >&2
}

# Serialize start/stop/reset so two projects cannot race on container creation
# or volume removal.
forgejo_with_start_lock() {
    local lock rc
    mkdir -p -- "${FORGEJO_STATE_DIR}"
    lock="$(forgejo_start_lock_file)"
    : >>"${lock}"
    if flock -w 300 -E 75 -o "${lock}" "${FORGEJO_SELF}" __forgejo_run_locked "$@"; then
        return 0
    else
        rc=$?
        if (( rc == 75 )); then
            echo "✗ Timed out waiting for the Forgejo start lock" >&2
        fi
        return "${rc}"
    fi
}

start_forgejo_locked() {
    local status port url existing_label

    status="$(forgejo_container_status)"
    if [[ -n "${status}" ]]; then
        existing_label="$(forgejo_label opencode.forgejo.instance)"
        if [[ "${existing_label}" != "true" ]]; then
            echo "✗ Container ${FORGEJO_CONTAINER} is not managed by opencode.sh" >&2
            return 1
        fi
    fi

    if [[ "${status}" == "running" ]]; then
        url="$(forgejo_url)"
        if [[ -n "${url}" ]] && forgejo_wait_ready "${url}"; then
            if ! forgejo_ensure_admin_and_token "${url}"; then
                return 1
            fi
            if ! forgejo_ensure_human_account; then
                return 1
            fi
            echo "✓ Forgejo already running at ${url}" >&2
            forgejo_print_credentials
            printf '%s\n' "${url}"
            return 0
        fi
        echo "⚠ Forgejo container is running but not ready; check: podman logs ${FORGEJO_CONTAINER}" >&2
        return 1
    fi

    if [[ -n "${status}" ]]; then
        echo "→ Starting Forgejo container ${FORGEJO_CONTAINER}" >&2
        if ! podman start "${FORGEJO_CONTAINER}" >/dev/null; then
            echo "✗ Could not start ${FORGEJO_CONTAINER}" >&2
            return 1
        fi
        url="$(forgejo_url)"
        if [[ -z "${url}" ]]; then
            echo "✗ Forgejo container has no URL label" >&2
            return 1
        fi
    else
        if ! forgejo_image_exists; then
            echo "→ Pulling ${FORGEJO_IMAGE} (first Forgejo run)" >&2
            if ! podman pull "${FORGEJO_IMAGE}" >/dev/null; then
                echo "✗ Could not pull ${FORGEJO_IMAGE}" >&2
                return 1
            fi
        fi
        if ! forgejo_volume_exists; then
            echo "→ Creating Forgejo data volume ${FORGEJO_VOLUME}" >&2
            if ! podman volume create "${FORGEJO_VOLUME}" >/dev/null; then
                echo "✗ Could not create volume ${FORGEJO_VOLUME}" >&2
                return 1
            fi
        fi
        if ! port="$(forgejo_choose_port)"; then
            echo "✗ No free localhost port for Forgejo" >&2
            return 1
        fi
        url="http://127.0.0.1:${port}"

        if [[ "$(id -u)" != "1000" ]]; then
            echo "⚠ Forgejo rootless image expects UID 1000; current UID is $(id -u)" >&2
            echo "  Override FORGEJO_IMAGE or run from a UID 1000 account." >&2
        fi

        echo "→ Starting shared Forgejo at ${url} (localhost only)" >&2
        if ! podman run -d \
            --name "${FORGEJO_CONTAINER}" \
            --label opencode.forgejo.instance=true \
            --label "opencode.forgejo.url=${url}" \
            --label "opencode.forgejo.volume=${FORGEJO_VOLUME}" \
            --userns=keep-id \
            --network host \
            --stop-timeout 30 \
            -e FORGEJO__database__DB_TYPE=sqlite3 \
            -e FORGEJO__security__INSTALL_LOCK=true \
            -e FORGEJO__server__PROTOCOL=http \
            -e FORGEJO__server__DOMAIN=127.0.0.1 \
            -e FORGEJO__server__HTTP_ADDR=127.0.0.1 \
            -e "FORGEJO__server__HTTP_PORT=${port}" \
            -e "FORGEJO__server__ROOT_URL=${url}/" \
            -e FORGEJO__server__DISABLE_SSH=true \
            -e FORGEJO__server__START_SSH_SERVER=false \
            -e FORGEJO__service__DISABLE_REGISTRATION=true \
            -e FORGEJO__service__REQUIRE_SIGNIN_VIEW=false \
            -e FORGEJO__repository__DEFAULT_PRIVATE=public \
            -v "${FORGEJO_VOLUME}:/var/lib/gitea" \
            "${FORGEJO_IMAGE}" >/dev/null; then
            echo "✗ Could not start Forgejo container ${FORGEJO_CONTAINER}" >&2
            return 1
        fi
    fi

    printf '%s\n' "${url}" > "$(forgejo_url_file)"
    port="${url##*:}"
    port="${port%/}"
    printf '%s\n' "${port}" > "$(forgejo_port_file)"

    if ! forgejo_wait_ready "${url}"; then
        echo "✗ Forgejo did not become ready at ${url}" >&2
        podman logs --tail 20 "${FORGEJO_CONTAINER}" >&2 || true
        return 1
    fi
    forgejo_warn_if_exposed "${port}"

    if ! forgejo_ensure_admin_and_token "${url}"; then
        return 1
    fi
    if ! forgejo_ensure_human_account; then
        return 1
    fi

    echo "✓ Forgejo ready at ${url}" >&2
    forgejo_print_credentials
    printf '%s\n' "${url}"
    return 0
}

start_forgejo() {
    forgejo_with_start_lock start_forgejo_locked
}

stop_forgejo_locked() {
    local status
    status="$(forgejo_container_status)"

    if [[ -z "${status}" ]]; then
        echo "✓ Forgejo is not running" >&2
        return 0
    fi
    if [[ "${status}" != "running" ]]; then
        echo "✓ Forgejo is already stopped (${status})" >&2
        return 0
    fi

    echo "→ Stopping Forgejo ${FORGEJO_CONTAINER}" >&2
    if ! podman stop -t 30 "${FORGEJO_CONTAINER}" >/dev/null; then
        echo "✗ Could not stop ${FORGEJO_CONTAINER}" >&2
        return 1
    fi
    echo "✓ Forgejo stopped (data volume kept)" >&2
    return 0
}

stop_forgejo() {
    forgejo_with_start_lock stop_forgejo_locked
}

reset_forgejo_locked() {
    podman rm -f "${FORGEJO_CONTAINER}" >/dev/null 2>&1 || true
    if forgejo_volume_exists; then
        if ! podman volume rm -f "${FORGEJO_VOLUME}" >/dev/null; then
            echo "✗ Could not remove volume ${FORGEJO_VOLUME}" >&2
            return 1
        fi
    fi
    rm -f -- "$(forgejo_port_file)" "$(forgejo_url_file)"
    echo "✓ Removed the shared Forgejo instance and its data" >&2
    return 0
}

reset_forgejo() {
    local force="$1" status

    status="$(forgejo_container_status)"
    if [[ "${force}" != true ]]; then
        if [[ "${status}" == "running" ]]; then
            echo "✗ Stop Forgejo first or use --force" >&2
            return 1
        fi
        if [[ -d "${FORGEJO_STATE_DIR}" ]] && ! forgejo_acquire_exclusive; then
            echo "✗ Another session is using Forgejo; use --force" >&2
            return 1
        fi
        forgejo_release_exclusive

        echo "This deletes the shared Forgejo instance for ALL projects:"
        echo "  container: ${FORGEJO_CONTAINER}"
        echo "  volume:    ${FORGEJO_VOLUME}"
        if ! prompt_yn "delete it? [y/N]" n; then
            echo "→ Kept ${FORGEJO_VOLUME}"
            return 0
        fi
    fi

    forgejo_with_start_lock reset_forgejo_locked
}

# Every session that exposes Forgejo holds a shared lease. On exit, the last
# session probes with an exclusive lock and may stop the shared instance.
forgejo_acquire_session_lease() {
    local lease_file
    lease_file="$(forgejo_lease_file)"
    mkdir -p -- "$(dirname "${lease_file}")"
    exec 8>>"${lease_file}"
    if flock -s -w 10 8; then
        FORGEJO_LEASE_HELD=true
        return 0
    fi
    exec 8>&-
    FORGEJO_LEASE_HELD=false
    return 1
}

forgejo_release_session_lease() {
    if [[ "${FORGEJO_LEASE_HELD:-false}" == true ]]; then
        exec 8>&-
        FORGEJO_LEASE_HELD=false
    fi
}

forgejo_acquire_exclusive() {
    local lease_file
    lease_file="$(forgejo_lease_file)"
    mkdir -p -- "$(dirname "${lease_file}")"
    exec 7>>"${lease_file}"
    if flock -n -x 7; then
        FORGEJO_EXCLUSIVE_HELD=true
        return 0
    fi
    exec 7>&-
    FORGEJO_EXCLUSIVE_HELD=false
    return 1
}

forgejo_release_exclusive() {
    if [[ "${FORGEJO_EXCLUSIVE_HELD:-false}" == true ]]; then
        exec 7>&-
        FORGEJO_EXCLUSIVE_HELD=false
    fi
}

forgejo_cleanup_session() {
    forgejo_release_session_lease
    forgejo_release_exclusive
    return 0
}

forgejo_abort_session() {
    local code="${1:-130}"
    FORGEJO_EXIT_MODE=keep
    forgejo_cleanup_session
    if [[ -n "${FORGEJO_SESSION_URL:-}" ]]; then
        echo "" >&2
        echo "→ Forgejo left running at ${FORGEJO_SESSION_URL}" >&2
        echo "  stop it later with: opencode.sh forgejo stop" >&2
    fi
    exit "${code}"
}

finish_forgejo_session() {
    local url="${FORGEJO_SESSION_URL:-}"
    local status mode

    [[ "${FORGEJO_SESSION_ACTIVE:-false}" == true ]] || return 0

    forgejo_release_session_lease
    status="$(forgejo_container_status)"
    if [[ "${status}" != "running" ]]; then
        FORGEJO_SESSION_ACTIVE=false
        return 0
    fi

    if ! forgejo_acquire_exclusive; then
        echo "→ Forgejo is still in use by another session; leaving it running at ${url}" >&2
        FORGEJO_SESSION_ACTIVE=false
        return 0
    fi
    forgejo_release_exclusive

    mode="${FORGEJO_EXIT_MODE:-ask}"
    case "${mode}" in
        keep)
            echo "→ Forgejo left running at ${url}" >&2
            FORGEJO_SESSION_ACTIVE=false
            return 0
            ;;
        stop) ;;
        *)
            if ! prompt_yn "stop forgejo? [y/N]" n; then
                echo "→ Forgejo left running at ${url}" >&2
                FORGEJO_SESSION_ACTIVE=false
                return 0
            fi
            ;;
    esac

    if ! forgejo_acquire_exclusive; then
        echo "→ Another session started; leaving Forgejo running at ${url}" >&2
        FORGEJO_SESSION_ACTIVE=false
        return 0
    fi

    stop_forgejo || true
    forgejo_release_exclusive
    FORGEJO_SESSION_ACTIVE=false
    return 0
}

# Prompt for Forgejo, ensure the shared instance is running, stage the token
# into this project's /tmp, and mount the skill only for this session.
apply_forgejo_selection() {
    local -n _volumes="$1" _envs="$2"
    local opencode_tmp="$3"
    local project_dir="${PROJECT_DIR}"
    local use=false url token token_target grok_target human_user
    local prompt_default prompt_text

    [[ "${FORGEJO_MODE}" == "no" ]] && return 0

    if [[ "${FORGEJO_MODE}" == "yes" ]]; then
        use=true
    else
        prompt_default="$(forgejo_prompt_default_for_project "${project_dir}")"
        if [[ "${prompt_default}" == y ]]; then
            prompt_text="use forgejo? [Y/n]"
        else
            prompt_text="use forgejo? [y/N]"
        fi
        if prompt_yn "${prompt_text}" "${prompt_default}"; then
            use=true
        fi
        if [[ -t 0 ]]; then
            if [[ "${use}" == true ]]; then
                forgejo_save_choice_for_project "${project_dir}" yes \
                    || echo "⚠ Could not save the Forgejo choice" >&2
            else
                forgejo_save_choice_for_project "${project_dir}" no \
                    || echo "⚠ Could not save the Forgejo choice" >&2
            fi
        fi
    fi
    [[ "${use}" == true ]] || return 0

    if ! forgejo_acquire_session_lease; then
        echo "⚠ Forgejo is being stopped by another session; continuing without it" >&2
        return 0
    fi

    if ! url="$(start_forgejo)"; then
        echo "⚠ Forgejo failed to start; continuing without it" >&2
        forgejo_release_session_lease
        return 0
    fi

    token="$(forgejo_read_secret token || true)"
    human_user="$(forgejo_read_secret human-user || true)"
    token_target="${opencode_tmp%/}/forgejo-token"
    if [[ -z "${token}" ]] || \
        ! ( umask 077; printf '%s\n' "${token}" > "${token_target}" && chmod 600 "${token_target}" ); then
        echo "⚠ Could not stage the Forgejo token; continuing without it" >&2
        forgejo_release_session_lease
        return 0
    fi

    FORGEJO_SESSION_ACTIVE=true
    FORGEJO_SESSION_URL="${url}"

    trap 'forgejo_cleanup_session' EXIT
    trap 'forgejo_abort_session 130' INT
    trap 'forgejo_abort_session 143' TERM

    _envs+=(
        -e "OPENCODE_FORGEJO_URL=${url}"
        -e "OPENCODE_FORGEJO_TOKEN_FILE=/tmp/forgejo-token"
        -e "OPENCODE_FORGEJO_ADMIN_USER=${FORGEJO_ADMIN_USER}"
    )
    if [[ -n "${human_user}" ]]; then
        _envs+=(-e "OPENCODE_FORGEJO_HUMAN_USER=${human_user}")
    fi

    if mkdir -p -- "${FORGEJO_SKILL_TARGET}" 2>/dev/null; then
        _volumes+=(--mount "type=bind,src=${FORGEJO_SKILL_SRC},dst=${FORGEJO_SKILL_TARGET},ro")
    else
        echo "⚠ Could not prepare the OpenCode skill directory; the Forgejo skill will not load" >&2
    fi

    # Grok reads the same host skills directory via ~/.grok/skills. Give it its
    # own child mount so both agents see the skill only in this session.
    grok_target="${HOME}/.config/opencode/skills/forgejo"
    if mkdir -p -- "${grok_target}" 2>/dev/null; then
        _volumes+=(--mount "type=bind,src=${FORGEJO_SKILL_SRC},dst=/home/dev/.grok/skills/forgejo,ro")
    else
        echo "⚠ Could not prepare the Grok skill directory; Grok will not see the Forgejo skill" >&2
    fi

    return 0
}

show_forgejo_help() {
    cat <<EOF
Usage: opencode.sh forgejo <command> [--force]

Manage the shared local Forgejo instance (all projects use the same users and
repositories). Run these commands on the host. The server is localhost-only.

Commands:
  start        Start (or reuse) the instance and print its URL
  status       Show container state, URL, volume and active sessions
  url          Print the instance URL
  stop         Stop it (refuses while another session is using it; --force)
  reset        Delete the container and data volume (asks first;
               --force deletes without asking)
  credentials  Print the human web login and agent API user
  list         List the shared instance and any legacy per-project containers
  help         Show this help

The agent gets OPENCODE_FORGEJO_URL and a per-session token file; it does not
need these commands. Data lives in the Podman volume:
  ${FORGEJO_VOLUME}
EOF
}

list_forgejo_instances() {
    local status url name
    local -a legacy

    status="$(forgejo_container_status)"
    url="$(forgejo_url)"
    printf 'shared: %s (%s) %s\n' "${FORGEJO_CONTAINER}" "${status:-not created}" "${url:-(no url)}"

    mapfile -t legacy < <(podman ps -a --filter "label=opencode.forgejo.key" --format '{{.Names}}')
    if (( ${#legacy[@]} > 0 )); then
        echo "legacy per-project containers (no longer used by this instance):"
        for name in "${legacy[@]}"; do
            status="$(podman container inspect --format '{{.State.Status}}' "${name}" 2>/dev/null || true)"
            url="$(podman container inspect --format '{{index .Config.Labels "opencode.forgejo.url"}}' "${name}" 2>/dev/null || true)"
            [[ "${url}" == "<no value>" ]] && url=""
            printf '  %-30s %-9s %s\n' "${name}" "${status:-?}" "${url:-(no url)}"
        done
    fi
}

forgejo_command() {
    local sub="${1:-status}" status url password human_user

    case "${sub}" in
        help|-h|--help)
            show_forgejo_help
            return 0
            ;;
    esac

    require_podman

    case "${sub}" in
        start)
            start_forgejo
            ;;
        status)
            status="$(forgejo_container_status)"
            url="$(forgejo_url)"
            echo "container: ${FORGEJO_CONTAINER}"
            echo "volume:    ${FORGEJO_VOLUME}"
            echo "state dir: ${FORGEJO_STATE_DIR}"
            echo "state:     ${status:-not created}"
            echo "url:       ${url:-(none)}"
            if [[ -d "${FORGEJO_STATE_DIR}" ]]; then
                if forgejo_acquire_exclusive; then
                    forgejo_release_exclusive
                    echo "sessions:  none"
                else
                    echo "sessions:  active"
                fi
            else
                echo "sessions:  none"
            fi
            ;;
        url)
            url="$(forgejo_url)"
            if [[ -z "${url}" ]]; then
                echo "✗ No Forgejo URL yet; run: opencode.sh forgejo start" >&2
                return 1
            fi
            printf '%s\n' "${url}"
            ;;
        stop)
            status="$(forgejo_container_status)"
            if [[ -z "${status}" || "${status}" != "running" ]]; then
                stop_forgejo
                return $?
            fi
            if [[ "${FORGEJO_FORCE}" != true ]]; then
                if [[ ! -d "${FORGEJO_STATE_DIR}" ]]; then
                    echo "✗ Forgejo state directory is not accessible; run from host or use --force" >&2
                    return 1
                fi
                if ! forgejo_acquire_exclusive; then
                    echo "✗ Forgejo is in use by another session; use --force" >&2
                    return 1
                fi
            fi
            local stop_rc=0
            stop_forgejo || stop_rc=$?
            forgejo_release_exclusive
            return "${stop_rc}"
            ;;
        reset)
            reset_forgejo "${FORGEJO_FORCE}"
            ;;
        credentials)
            human_user="$(forgejo_read_secret human-user || true)"
            password="$(forgejo_read_secret human-password || true)"
            if [[ -z "${human_user}" || -z "${password}" ]]; then
                echo "✗ No human Forgejo credentials yet; run: opencode.sh forgejo start" >&2
                return 1
            fi
            url="$(forgejo_url)"
            echo "url:            ${url:-(not running)}"
            echo "human user:     ${human_user}"
            echo "human password: ${password}"
            echo "agent user:     ${FORGEJO_ADMIN_USER}"
            ;;
        list|instances)
            list_forgejo_instances
            ;;
        *)
            echo "✗ Unknown forgejo command: ${sub}" >&2
            show_forgejo_help >&2
            return 1
            ;;
    esac
}

# One history file per absolute project path (shared history would leak A↔B).
history_file_for_project() {
    local project_dir="$1"
    local hist_key
    hist_key="$(project_key_for_dir "${project_dir}")"
    printf '%s\n' "${OPENCODE_DIR}/history/${hist_key}"
}

# Per-project scratch space mounted over the container's entire /tmp so temp
# files persist across sessions and shadow any root-owned files in the image.
tmp_dir_for_project() {
    local project_dir="$1"
    local tmp_key
    tmp_key="$(project_key_for_dir "${project_dir}")"
    printf '%s\n' "${OPENCODE_DIR}/tmp/${tmp_key}"
}

# One lock file per project, held by opencode.sh while its container runs.
# flock locks are released by the kernel when the process dies, so a stale
# lock file does not imply a running session.
lock_file_for_project() {
    local project_dir="$1"
    local lock_key
    lock_key="$(project_key_for_dir "${project_dir}")"
    printf '%s\n' "${OPENCODE_DIR}/locks/${lock_key}"
}

# True if another opencode.sh session currently holds the project's lock.
project_tmp_in_use() {
    local lock_file="$1"
    [[ -e "${lock_file}" ]] || return 1
    ( exec 9>>"${lock_file}"; ! flock -n 9 )
}

# Delete scratch dirs of other projects that have been idle longer than
# OPENCODE_TMP_RETENTION_DAYS (default 14). The current project is never
# pruned here: launching it may be an attempt to resume its last session.
# Dirs without a .last-used marker are kept, since their age is unknown
# (e.g. created by an older version of this script).
prune_stale_project_tmps() {
    local current_key="$1" dir key marker last_used now age removed=0
    local retention="${OPENCODE_TMP_RETENTION_DAYS:-14}"

    [[ "${retention}" =~ ^[0-9]+$ ]] || retention=14
    now="$(date +%s)"

    for dir in "${OPENCODE_DIR}/tmp/"*/; do
        [[ -d "${dir}" ]] || continue
        key="$(basename "${dir}")"
        [[ "${key}" == "${current_key}" ]] && continue
        marker="${dir}.last-used"
        [[ -f "${marker}" ]] || continue
        last_used="$(stat -c %Y "${marker}")" || continue
        age=$(( now - last_used ))
        (( age > retention * 86400 )) || continue
        project_tmp_in_use "${OPENCODE_DIR}/locks/${key}" && continue
        rm -rf -- "${dir}"
        removed=$(( removed + 1 ))
    done

    if (( removed > 0 )); then
        echo "→ Pruned ${removed} stale scratch dir(s) idle over ${retention} days"
    fi
}

# Record a project path so previous projects can be listed later (mounts and
# history files are keyed by one-way hash, so the real path must be stored).
# Maintains newest-first order with no duplicates.
register_project() {
    local project="$1" file tmp
    file="${OPENCODE_DIR}/projects"
    mkdir -p "${OPENCODE_DIR}"
    touch "${file}"
    tmp="$(mktemp)"
    printf '%s\n' "${project}" > "${tmp}"
    grep -vxF "${project}" "${file}" >> "${tmp}" || true
    mv "${tmp}" "${file}"
}

get_stored_version() {
    if [[ -f "${VERSION_FILE}" ]]; then
        cat "${VERSION_FILE}"
    fi
}

get_latest_version() {
    curl -fsSL https://api.github.com/repos/anomalyco/opencode/releases/latest 2>/dev/null | \
        grep -m1 '"tag_name"' | sed 's/.*"tag_name": *"v\?\([^"]*\)".*/\1/'
}

check_for_updates() {
    local timeout="${1:-5}"
    local result
    result=$(curl -fsSL --max-time "${timeout}" https://api.github.com/repos/anomalyco/opencode/releases/latest 2>/dev/null | \
        grep -m1 '"tag_name"' | sed 's/.*"tag_name": *"v\?\([^"]*\)".*/\1/' || true)
    echo "${result}"
}

show_update_banner() {
    local new_version="$1"
    echo ""
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║           New OpenCode version available!                ║"
    echo "║                     ${new_version}                           ║"
    echo "║              Press any key to continue...                ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo ""
    if [[ -t 0 ]]; then
        read -n 1 -s
    else
        sleep 1
    fi
}

update_version_file() {
    local version="$1"
    echo "${version}" > "${VERSION_FILE}"
}

require_podman() {
    if ! command -v podman >/dev/null 2>&1; then
        echo "✗ podman not found; this launcher requires rootless Podman on the host." >&2
        exit 1
    fi
}

host_podman_version() {
    podman --version | awk '{print $NF}'
}

host_openssh_version() {
    ssh -V 2>&1 | sed -n 's/^OpenSSH_\([^ ,]*\).*/\1/p'
}

# The container's Podman remote client must match the host's Podman version
# (the libpod remote API is not cross-version compatible). OpenSSH must also
# match: the host's ~/.ssh/config is mounted in, and algorithm names can change
# between releases (e.g. 10.6 renamed ssh-mldsa44-ed25519@openssh.com).
build_image() {
    local podman_version openssh_version
    podman_version="$(host_podman_version)"
    openssh_version="$(host_openssh_version || true)"
    if [[ -z "${openssh_version}" ]]; then
        openssh_version="10.5p1"
        echo "→ Could not detect host OpenSSH version; using ${openssh_version}" >&2
    fi

    echo "→ Building opencode container with Podman remote client v${podman_version} and OpenSSH ${openssh_version}"
    podman build -t opencode-fk \
        --build-arg OPENCODE_VERSION="${OPENCODE_VERSION}" \
        --build-arg UID="$(id -u)" \
        --build-arg GID="$(id -g)" \
        --build-arg PODMAN_VERSION="${podman_version}" \
        --build-arg OPENSSH_VERSION="${openssh_version}" \
        -f "${SCRIPT_DIR}/Dockerfile" "${SCRIPT_DIR}"
}

update_opencode() {
    local latest
    latest=$(check_for_updates)

    if [[ -z "${latest}" ]]; then
        echo "✗ Could not fetch latest version from GitHub" >&2
        exit 1
    fi

    show_update_banner "${latest}"

    OPENCODE_VERSION="${latest}"
    echo "→ Updating OpenCode to version ${latest}..."

    build_image

    update_version_file "${latest}"
    echo "✓ Updated to version ${latest}"
}

clean_project_tmp() {
    if (( ${#POSITIONAL[@]} > 1 )); then
        echo "✗ Usage: opencode.sh clean" >&2
        exit 1
    fi

    local project_dir tmp_dir lock_file marker last_used size
    project_dir="$(realpath "$(pwd)")"
    tmp_dir="$(tmp_dir_for_project "${project_dir}")"
    lock_file="$(lock_file_for_project "${project_dir}")"

    if [[ ! -d "${tmp_dir}" ]]; then
        echo "→ No scratch space to clean for ${project_dir}"
        return
    fi

    if project_tmp_in_use "${lock_file}"; then
        echo "✗ A session for this project is running; stop it before cleaning." >&2
        exit 1
    fi

    marker="${tmp_dir}/.last-used"
    if [[ -f "${marker}" ]]; then
        last_used="$(date -d "@$(stat -c %Y "${marker}")" '+%Y-%m-%d %H:%M')"
    else
        last_used="$(date -d "@$(stat -c %Y "${tmp_dir}")" '+%Y-%m-%d %H:%M')"
    fi
    size="$(du -sh -- "${tmp_dir}" | cut -f1)"

    echo "Persistent scratch space for ${project_dir}:"
    echo "  path:      ${tmp_dir}"
    echo "  size:      ${size}"
    echo "  last used: ${last_used}"
    echo ""
    if prompt_yn "Delete it? [y/N]" n; then
        echo ""
        rm -rf -- "${tmp_dir}"
        echo "✓ Removed ${tmp_dir}"
    else
        echo "→ Kept ${tmp_dir}"
    fi
}

build_and_run() {
    build_image
    run_container
}

validate_paths() {
    local -a paths=("$@")
    local path resolved

    for path in "${paths[@]}"; do
        resolved="$(realpath "${path}")"
        if [[ ! -e "${resolved}" ]]; then
            echo "✗ Path does not exist: ${path}" >&2
            return 1
        fi
    done

    local -a sorted
    mapfile -t sorted < <(printf "%s\n" "${paths[@]}" | sort)
    for (( i=1; i<${#sorted[@]}; i++ )); do
        if [[ "${sorted[$i]}" == "${sorted[$((i-1))]}" ]]; then
            echo "✗ Duplicate path specified: ${sorted[$i]}" >&2
            return 1
        fi
    done
}

run_container() {
    echo "→ Starting opencode v${OPENCODE_VERSION}"

    local OPENCODE_HISTORY OPENCODE_TMP PROJECT_KEY
    OPENCODE_HISTORY="$(history_file_for_project "${PROJECT_DIR}")"
    OPENCODE_TMP="$(tmp_dir_for_project "${PROJECT_DIR}")"
    PROJECT_KEY="$(project_key_for_dir "${PROJECT_DIR}")"

    prune_stale_project_tmps "${PROJECT_KEY}"

    mkdir -p "${HOME}/.local/share/opencode/"
    mkdir -p "${OPENCODE_DIR}/history"
    mkdir -p "${OPENCODE_DIR}/locks"
    mkdir -p "${OPENCODE_TMP}"
    # Pre-create the nested X11 mountpoint as the host user so Podman does not
    # create it as an unmapped subuid inside the persisted scratch directory.
    mkdir -p "${OPENCODE_TMP}/.X11-unix"
    touch "${OPENCODE_TMP}/.last-used"
    touch "${OPENCODE_BASHRC}"
    touch "${OPENCODE_HISTORY}"
    register_project "${PROJECT_DIR}"

    # Hold the lock until this script exits (i.e. until the container stops) so
    # clean and prune never delete scratch space of a running session.
    exec 9>>"$(lock_file_for_project "${PROJECT_DIR}")"
    if ! flock -n 9; then
        echo "⚠ Another session for this project is running; /tmp scratch space is shared." >&2
    fi

    local -a volume_args=(
        -v "${PROJECT_DIR}:${PROJECT_DIR}"
        -v "${OPENCODE_TMP}:/tmp"
    )

    # The tooling repo (this script's directory) is always mounted so the
    # shared-browser skill and browser-cli/browser.sh are available to every
    # project. Deduplicate against PROJECT_DIR and extra mounts.
    if [[ "${SCRIPT_DIR}" != "${PROJECT_DIR}" ]]; then
        volume_args+=(-v "${SCRIPT_DIR}:${SCRIPT_DIR}")
    fi

    for path in "${EXTRA_MOUNTS[@]}"; do
        [[ "${path}" == "${SCRIPT_DIR}" || "${path}" == "${PROJECT_DIR}" ]] && continue
        volume_args+=(-v "${path}:${path}")
    done

    # Mount the host's resolv.conf: with --network host the podman-generated
    # snapshot goes stale when the machine switches networks, which breaks DNS
    # in long-lived sessions until the container is recreated.
    volume_args+=(
        -v /etc/resolv.conf:/etc/resolv.conf:ro
        -v "${HOME}/.config/opencode/":/home/dev/.config/opencode/
        -v "${HOME}/.local/share/opencode/":/home/dev/.local/share/opencode/
        -v "${HOME}/.ssh/config":/home/dev/.ssh/config
        -v /tmp/.X11-unix:/tmp/.X11-unix
        -v "${HOME}/.grok/":/home/dev/.grok/
        -v "${HOME}/.config/opencode/skills":/home/dev/.grok/skills
        -v "${OPENCODE_BASHRC}":/home/dev/.bashrc
        -v "${OPENCODE_HISTORY}":/home/dev/.bash_history
    )

    # Mount only the selected per-host SSH socket dirs. The dir (not the
    # socket file) is the mount unit, so a master reconnecting later creates a
    # fresh socket inode that is visible without restarting the container.
    local ssh_dir ssh_rel
    for ssh_dir in "${SSH_MOUNT_DIRS[@]}"; do
        [[ "${ssh_dir}" == "${HOME}/"* && -d "${ssh_dir}" ]] || continue
        ssh_rel="${ssh_dir#"${HOME}"/}"
        volume_args+=(--mount "type=bind,src=${ssh_dir},dst=/home/dev/${ssh_rel},ro")
    done

    # Browser scripts key their container/profile/CDP state by project, so
    # per-project OpenCode sessions do not share one Chromium.
    local -a env_args=(
        -e "DISPLAY=${DISPLAY:-}"
        -e "OPENCODE_PROJECT_DIR=${PROJECT_DIR}"
        -e "OPENCODE_PROJECT_KEY=${PROJECT_KEY}"
        -e "OPENCODE_TOOLING_DIR=${SCRIPT_DIR}"
    )

    if [[ "${MOUNT_PODMAN}" == true ]]; then
        if [[ ! -S "${PODMAN_SOCKET}" ]]; then
            echo "✗ Podman API socket not found: ${PODMAN_SOCKET}" >&2
            echo "  Enable it on the host with: systemctl --user enable --now podman.socket" >&2
            exit 1
        fi
        # Mount at the same path, so paths inside API requests stay valid on the host.
        volume_args+=(-v "${PODMAN_SOCKET}:${PODMAN_SOCKET}")
        env_args+=(-e "CONTAINER_HOST=unix://${PODMAN_SOCKET}")
    fi

    # keep-id maps the host user to the same UID/GID inside the container, so
    # mounted project files keep their ownership (rootless Podman remaps UIDs).
    local -a extra_args=(--userns=keep-id)
    if [[ "${MOUNT_KVM}" == true ]]; then
        extra_args+=(--device /dev/kvm)
        # Rootless Podman cannot grant the host 'kvm' group by GID; keep-groups
        # passes the invoking user's supplementary groups into the container.
        if id -nG | tr ' ' '\n' | grep -qx kvm; then
            extra_args+=(--group-add keep-groups)
        else
            echo "⚠ Not a member of the host 'kvm' group; /dev/kvm may be inaccessible." >&2
            echo "  Fix with: sudo usermod -aG kvm ${USER}" >&2
        fi
    fi

    apply_forgejo_selection volume_args env_args "${OPENCODE_TMP}"

    local run_rc=0
    podman run -it --rm \
        "${env_args[@]}" \
        "${volume_args[@]}" \
        -w "${PROJECT_DIR}" \
        --network host \
        "${extra_args[@]}" \
        opencode-fk \
        bash -c "exec bash" || run_rc=$?

    trap - INT TERM
    finish_forgejo_session
    return "${run_rc}"
}

MOUNT_PODMAN=true
MOUNT_KVM=false
SSH_SOCKETS_MODE=prompt
SSH_MOUNT_DIRS=()

show_help() {
    cat <<'EOF'
Usage: opencode.sh [options] [project-dir] [extra-mounts...]

Run OpenCode inside a rootless Podman container.

Options:
  --no-podman    Do not mount the Podman API socket (default: mounted)
  --kvm          Mount /dev/kvm for hardware-accelerated virtualization
                 (requires membership in the host 'kvm' group)
  --no-ssh       Do not mount SSH ControlMaster socket dirs
  --pick-ssh     Choose which SSH host socket dirs to mount
  --forgejo      Start the local Forgejo server without prompting
  --no-forgejo   Do not start or expose Forgejo for this session
  --stop-forgejo-on-exit
                 Stop Forgejo on exit if this is its last user
  --keep-forgejo Leave Forgejo running on exit (no prompt)
  -h, --help     Show this help message and exit

SSH host socket dirs are discovered from ControlPath values in ~/.ssh/config.
The previous selection for this project is reused after a Y/n prompt; answer
n to choose a different set of hosts.

One shared local Forgejo server is offered at startup with
"use forgejo? [y/N]". The first run defaults to no; later runs preselect the
previous answer. It binds only to 127.0.0.1 and is shared by all projects. If
enabled, the agent gets OPENCODE_FORGEJO_URL and a token; the forgejo skill is
mounted only for that session. On exit you are asked whether to stop it, but
only when no other session is still using it.

Commands:
  update                 Build/update the container image to the latest version
  clean                  Delete this project's persistent /tmp scratch space
  forgejo <command>      Manage the shared local Forgejo
                         (start|status|url|stop|reset|credentials|list)
  project-dir            Path to the project to open (default: current dir)
  extra-mounts...        Additional paths to mount into the container
EOF
}

parse_flags() {
    local args=()
    for arg in "$@"; do
        case "${arg}" in
            --no-podman|--no-docker)
                MOUNT_PODMAN=false
                ;;
            --kvm)
                MOUNT_KVM=true
                ;;
            --no-ssh)
                SSH_SOCKETS_MODE=none
                ;;
            --pick-ssh)
                SSH_SOCKETS_MODE=pick
                ;;
            --forgejo)
                FORGEJO_MODE=yes
                ;;
            --no-forgejo)
                FORGEJO_MODE=no
                ;;
            --stop-forgejo-on-exit)
                FORGEJO_EXIT_MODE=stop
                ;;
            --keep-forgejo)
                FORGEJO_EXIT_MODE=keep
                ;;
            --force)
                FORGEJO_FORCE=true
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            -*)
                echo "✗ Unknown option: ${arg}" >&2
                show_help >&2
                exit 1
                ;;
            *)
                args+=("${arg}")
                ;;
        esac
    done
    POSITIONAL=("${args[@]}")
}

main() {
    parse_flags "$@"

    if [[ "${POSITIONAL[0]:-}" == "__forgejo_run_locked" ]]; then
        local fn="${POSITIONAL[1]:-}"
        if [[ -z "${fn}" ]]; then
            echo "✗ Missing internal Forgejo lock function" >&2
            return 1
        fi
        "${fn}" "${POSITIONAL[@]:2}"
        return
    fi

    if [[ "${POSITIONAL[0]:-}" == "forgejo" ]]; then
        forgejo_command "${POSITIONAL[@]:1}"
        return
    fi

    if [[ "${POSITIONAL[0]:-}" == "clean" ]]; then
        clean_project_tmp
        return
    fi

    require_podman

    if [[ "${POSITIONAL[0]:-}" == "update" ]]; then
        update_opencode
        return
    fi

    case "${#POSITIONAL[@]}" in
        0)
            PROJECT_DIR="$(realpath "$(pwd)")"
            EXTRA_MOUNTS=()
            ;;
        *)
            PROJECT_DIR="$(realpath "${POSITIONAL[0]}")"
            mapfile -t EXTRA_MOUNTS < <(resolve_extra_mounts "${POSITIONAL[@]:1}")
            ;;
    esac

    apply_mount_memory
    apply_ssh_socket_selection

    if ! validate_paths "${PROJECT_DIR}" "${EXTRA_MOUNTS[@]}"; then
        exit 1
    fi

    check_and_run
}

check_and_run() {
    local stored latest
    stored=$(get_stored_version)
    latest=$(check_for_updates 1)

    if [[ -n "${latest}" && "${latest}" != "${stored}" ]]; then
        show_update_banner "${latest}"
    fi

    if [[ -n "${stored}" ]]; then
        OPENCODE_VERSION="${stored}"
        run_container
    else
        if [[ -z "${latest}" ]]; then
            echo "→ First run: no stored version found, fetching latest..."
            latest=$(get_latest_version)
        fi
        OPENCODE_VERSION="${latest}"
        build_and_run
        update_version_file "${latest}"
    fi
}

resolve_extra_mounts() {
    local path resolved
    for path in "$@"; do
        resolved="$(realpath "${path}")"
        echo "${resolved}"
    done
}

# One memory file per absolute project path (mirrors history_file_for_project).
mounts_file_for_project() {
    local project_dir="$1"
    local key
    key="$(project_key_for_dir "${project_dir}")"
    printf '%s\n' "${OPENCODE_DIR}/mounts/${key}"
}

# Load extra mounts for a project into the global MEM_MOUNTS array.
# Returns 0 if a memory file for the project exists, 1 otherwise.
get_mem_mounts() {
    local project="$1" file
    MEM_MOUNTS=()
    file="$(mounts_file_for_project "${project}")"
    [[ -f "${file}" ]] || return 1
    mapfile -t MEM_MOUNTS < "${file}"
}

# Save extra mounts for a project (one per line). Removes the file if empty.
save_mem_mounts() {
    local project="$1" file tmp
    shift
    file="$(mounts_file_for_project "${project}")"
    mkdir -p "$(dirname "${file}")"

    if (( $# > 0 )); then
        tmp="$(mktemp)"
        printf '%s\n' "$@" > "${tmp}"
        mv "${tmp}" "${file}"
    else
        rm -f "${file}"
    fi
}

# Remove the memory file for a project.
clear_mem_mounts() {
    local project="$1" file
    file="$(mounts_file_for_project "${project}")"
    rm -f "${file}"
}

# True if the two referenced arrays contain the same members regardless of order.
sets_equal() {
    local -n _a="$1" _b="$2"
    local -a sa=() sb=()
    if (( ${#_a[@]} > 0 )); then
        mapfile -t sa < <(printf '%s\n' "${_a[@]}" | sort -u)
    fi
    if (( ${#_b[@]} > 0 )); then
        mapfile -t sb < <(printf '%s\n' "${_b[@]}" | sort -u)
    fi
    [[ "${sa[*]}" == "${sb[*]}" ]]
}

# Prompt for Y/n. Defaults to ${2:-y}; non-interactive input takes the default.
prompt_yn() {
    local prompt="$1" default="${2:-y}" answer
    while true; do
        if ! [[ -t 0 ]]; then
            [[ "${default}" =~ ^[yY]$ ]] && return 0 || return 1
        fi
        printf '%s ' "${prompt}"
        IFS= read -r answer
        case "${answer}" in
            '' )
                [[ "${default}" =~ ^[yY]$ ]] && return 0 || return 1
                ;;
            y|Y) return 0 ;;
            n|N) return 1 ;;
            *) echo "Please answer y or n." >&2 ;;
        esac
    done
}

# Print an array, one item per line.
show_mount_list() {
    local -n _list="$1"
    local item
    for item in "${_list[@]}"; do
        printf '  %s\n' "${item}"
    done
}

# Print only the genuine additions/removals between the newly-passed and
# memorized extra mounts (items present in both sets are unchanged, not listed).
show_mount_diff() {
    local -n _new="$1" _old="$2"
    local item other found
    local -a added=() removed=()

    for item in "${_new[@]}"; do
        found=0
        for other in "${_old[@]}"; do
            [[ "${item}" == "${other}" ]] && { found=1; break; }
        done
        (( found )) || added+=("${item}")
    done
    for item in "${_old[@]}"; do
        found=0
        for other in "${_new[@]}"; do
            [[ "${item}" == "${other}" ]] && { found=1; break; }
        done
        (( found )) || removed+=("${item}")
    done

    if (( ${#added[@]} > 0 )); then
        echo "  added:"
        for item in "${added[@]}"; do
            printf '    + %s\n' "${item}"
        done
    fi
    if (( ${#removed[@]} > 0 )); then
        echo "  removed:"
        for item in "${removed[@]}"; do
            printf '    - %s\n' "${item}"
        done
    fi
}

# Resolve mount memory: reuse, save, prompt, or clear based on the current invocation.
apply_mount_memory() {
    local -a reuse=()

    if get_mem_mounts "${PROJECT_DIR}"; then
        # Memory exists for this project.
        if (( ${#EXTRA_MOUNTS[@]} > 0 )); then
            # 2+ dirs passed.
            if sets_equal EXTRA_MOUNTS MEM_MOUNTS; then
                return 0
            fi
            show_mount_diff EXTRA_MOUNTS MEM_MOUNTS
            if prompt_yn "use new mounts [Y/n]" y; then
                save_mem_mounts "${PROJECT_DIR}" "${EXTRA_MOUNTS[@]}"
            else
                EXTRA_MOUNTS=( "${MEM_MOUNTS[@]}" )
            fi
        else
            # 0 or 1 dir passed: offer to reuse the memorized mounts.
            reuse=( "${PROJECT_DIR}" "${MEM_MOUNTS[@]}" )
            show_mount_list reuse
            if prompt_yn "reuse mounts [Y/n]" y; then
                EXTRA_MOUNTS=( "${MEM_MOUNTS[@]}" )
            else
                clear_mem_mounts "${PROJECT_DIR}"
            fi
        fi
    elif (( ${#EXTRA_MOUNTS[@]} > 0 )); then
        # No memory yet for this project: silently save when 2+ dirs are passed.
        save_mem_mounts "${PROJECT_DIR}" "${EXTRA_MOUNTS[@]}"
    fi
}

# One memory file per project for the SSH socket dirs exposed to the
# container. Stores only directory basenames under ~/.ssh/sockets.
ssh_sockets_file_for_project() {
    local project_dir="$1"
    local key
    key="$(project_key_for_dir "${project_dir}")"
    printf '%s\n' "${OPENCODE_DIR}/ssh-sockets/${key}"
}

# Load the project's remembered SSH socket dir names into MEM_SSH_DIRS.
# Returns 0 if a memory file exists; an empty file means "mount none".
get_mem_ssh_dirs() {
    local file
    MEM_SSH_DIRS=()
    file="$(ssh_sockets_file_for_project "$1")"
    [[ -f "${file}" ]] || return 1
    mapfile -t MEM_SSH_DIRS < "${file}"
}

# Save SSH socket dir names for a project. An empty list is stored as an empty
# file so "deliberately none" is not prompted again on every start.
save_mem_ssh_dirs() {
    local project="$1" file tmp
    shift
    file="$(ssh_sockets_file_for_project "${project}")"
    mkdir -p "$(dirname "${file}")"
    if (( $# > 0 )); then
        tmp="$(mktemp)"
        printf '%s\n' "$@" > "${tmp}"
        mv "${tmp}" "${file}"
    else
        : > "${file}"
    fi
}

# Expand a leading ~/ (older OpenSSH versions may not expand it in ssh -G).
expand_home_path() {
    case "$1" in
        "~/"*) printf '%s/%s\n' "${HOME}" "${1#\~/}" ;;
        "~")   printf '%s\n' "${HOME}" ;;
        *)     printf '%s\n' "$1" ;;
    esac
}

# Host aliases declared in ~/.ssh/config. Wildcard/negated patterns are
# skipped; Include files are not followed.
ssh_config_host_aliases() {
    local conf="${HOME}/.ssh/config" line word
    local -a words
    [[ -f "${conf}" ]] || return 1
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*[Hh][Oo][Ss][Tt][[:space:]]+(.*)$ ]] || continue
        read -r -a words <<< "${BASH_REMATCH[1]}"
        for word in "${words[@]}"; do
            if [[ "${word}" == *'*'* || "${word}" == *'?'* || "${word}" == '!'* ]]; then
                continue
            fi
            printf '%s\n' "${word}"
        done
    done < "${conf}" | awk '!seen[$0]++'
}

# Effective ControlPath for a host alias, with ~ expanded.
ssh_control_path_for_alias() {
    local alias="$1" control_path
    control_path="$(ssh -G "${alias}" 2>/dev/null | \
        awk '$1 == "controlpath" { sub(/^controlpath /, ""); print; exit }')"
    [[ -n "${control_path}" && "${control_path}" != "none" ]] || return 1
    expand_home_path "${control_path}"
}

# Report whether a control socket is usable: alive, stale, or no master yet.
ssh_socket_state() {
    local socket="$1"
    if [[ ! -S "${socket}" ]]; then
        [[ -e "${socket}" ]] && printf 'stale' || printf 'no master'
        return
    fi
    if ssh -O check -S "${socket}" placeholder >/dev/null 2>&1; then
        printf 'alive'
    else
        printf 'stale'
    fi
}

# Discover per-host socket dirs from ~/.ssh/config: a ControlPath under
# ~/.ssh/sockets/<host>/ means <host> is the mountable dir. Mounting the dir
# (instead of the socket file) lets a reconnecting master's new inode show up
# in the container without a restart. Populates the SSH_SOCKET_* arrays.
discover_ssh_socket_dirs() {
    local root="${HOME}/.ssh/sockets"
    local alias control_path dir
    local -A dir_index=() dir_aliases=()

    SSH_SOCKET_DIRS=()
    SSH_SOCKET_SOCKETS=()
    SSH_SOCKET_LABELS=()
    SSH_SOCKET_STATES=()

    while IFS= read -r alias; do
        control_path="$(ssh_control_path_for_alias "${alias}")" || continue
        [[ "${control_path}" == "${root}/"* ]] || continue
        dir="$(dirname -- "${control_path}")"
        # A ControlPath directly in the root is a legacy flat socket file,
        # not a mountable per-host dir.
        [[ "${dir}" != "${root}" ]] || continue

        if [[ -z "${dir_index["${dir}"]:-}" ]]; then
            SSH_SOCKET_DIRS+=("${dir}")
            SSH_SOCKET_SOCKETS+=("${control_path}")
            SSH_SOCKET_STATES+=("$(ssh_socket_state "${control_path}")")
            dir_index["${dir}"]="${#SSH_SOCKET_DIRS[@]}"
            dir_aliases["${dir}"]="${alias}"
        else
            dir_aliases["${dir}"]+=", ${alias}"
        fi
    done < <(ssh_config_host_aliases)

    local i
    for (( i = 0; i < ${#SSH_SOCKET_DIRS[@]}; i++ )); do
        SSH_SOCKET_LABELS+=("${dir_aliases["${SSH_SOCKET_DIRS[$i]}"]}")
    done
    (( ${#SSH_SOCKET_DIRS[@]} > 0 ))
}

# Create missing per-host socket dirs so ssh can bind its control socket
# there; OpenSSH never creates parent directories itself.
ensure_ssh_socket_dirs() {
    local dir
    for dir in "${SSH_SOCKET_DIRS[@]}"; do
        [[ -d "${dir}" ]] && continue
        if [[ -e "${dir}" ]]; then
            echo "⚠ Not a directory, cannot use as SSH socket dir: ${dir}" >&2
            continue
        fi
        mkdir -p -m 700 -- "${dir}" || echo "⚠ Cannot create ${dir}" >&2
    done
    return 0
}

# Multi-select picker over the discovered SSH socket dirs. Args are initially
# ticked dir basenames (the project's remembered set). Sets PICK_SSH_DIRS on
# accept; returns 1 if cancelled or not running on a terminal.
pick_ssh_socket_dirs() {
    local -a initial=("$@")
    local n="${#SSH_SOCKET_DIRS[@]}"
    local i=0 idx key rest name box
    local -A ticked=()
    local orig interrupted=0 first=1

    (( n > 0 )) || return 1
    [[ -t 0 && -t 2 ]] || return 1

    for name in "${initial[@]}"; do
        ticked["${name}"]=1
    done
    PICK_SSH_DIRS=()

    # Same terminal handling as vcopen's project picker.
    orig="$(stty -g 2>/dev/null)" || orig=""
    stty -echo -icanon min 1 time 0 2>/dev/null || stty -echo

    restore_tty() {
        if (( !first )); then
            printf '\033[%dA\033[J' "${n}" >&2
        fi
        if [[ -n "${orig}" ]]; then
            stty "${orig}" 2>/dev/null || stty echo icanon
        else
            stty echo icanon 2>/dev/null
        fi
        echo >&2
    }
    trap restore_tty EXIT TERM
    trap 'interrupted=1' INT

    redraw_ssh_picker() {
        if (( !first )); then
            printf '\033[%dA\033[J' "${n}" >&2
        fi
        first=0
        for (( idx = 0; idx < n; idx++ )); do
            name="$(basename -- "${SSH_SOCKET_DIRS[$idx]}")"
            if [[ -n "${ticked["${name}"]:-}" ]]; then box='x'; else box=' '; fi
            if (( idx == i )); then
                printf '\033[7m> [%s] %s (%s)\033[0m\n' \
                    "${box}" "${SSH_SOCKET_LABELS[$idx]}" "${SSH_SOCKET_STATES[$idx]}" >&2
            else
                printf '  [%s] %s (%s)\n' \
                    "${box}" "${SSH_SOCKET_LABELS[$idx]}" "${SSH_SOCKET_STATES[$idx]}" >&2
            fi
        done
    }

    printf 'Select SSH hosts to expose to the container (space toggles, Enter accepts):\n' >&2
    redraw_ssh_picker
    while true; do
        if (( interrupted )); then i=-1; break; fi

        # Timed read: lets us notice Ctrl-C (via the flag) and a lone Esc key.
        if ! IFS= read -rsn1 -t 0.3 key; then
            (( interrupted )) && { i=-1; break; }
            continue
        fi
        case "${key}" in
            $'\x1b')                         # escape: arrow-key prefix
                IFS= read -rsn1 -t 0.3 rest || rest=''
                case "${rest}" in
                    '[') IFS= read -rsn1 -t 0.3 key || key='' ;;
                    *)   key="${rest}" ;;
                esac
                case "${key}" in
                    A) i=$(( (i + n - 1) % n )); redraw_ssh_picker ;;   # Up
                    B) i=$(( (i + 1) % n )); redraw_ssh_picker ;;       # Down
                esac
                ;;
            '') break ;;                     # Enter: accept
            $'\x03'|q|Q) i=-1; break ;;      # Ctrl-C byte / q: cancel
            ' ')
                name="$(basename -- "${SSH_SOCKET_DIRS[$i]}")"
                if [[ -n "${ticked["${name}"]:-}" ]]; then
                    unset "ticked[${name}]"
                else
                    ticked["${name}"]=1
                fi
                redraw_ssh_picker
                ;;
            a|A)
                if (( ${#ticked[@]} == n )); then
                    ticked=()
                else
                    ticked=()
                    for (( idx = 0; idx < n; idx++ )); do
                        name="$(basename -- "${SSH_SOCKET_DIRS[$idx]}")"
                        ticked["${name}"]=1
                    done
                fi
                redraw_ssh_picker
                ;;
            k) i=$(( (i + n - 1) % n )); redraw_ssh_picker ;;
            j) i=$(( (i + 1) % n )); redraw_ssh_picker ;;
        esac
    done

    trap - EXIT TERM INT
    restore_tty
    (( i < 0 )) && return 1

    for (( idx = 0; idx < n; idx++ )); do
        name="$(basename -- "${SSH_SOCKET_DIRS[$idx]}")"
        [[ -n "${ticked["${name}"]:-}" ]] && PICK_SSH_DIRS+=("${name}")
    done
    return 0
}

# Resolve which SSH socket dirs to mount:
#  - none:  mount none
#  - pick:  always show the picker (keep the saved set if cancelled)
#  - else:  reuse the saved set after a Y/n prompt; n opens the picker.
#           On first use the picker is shown directly; non-interactive runs
#           mount none.
apply_ssh_socket_selection() {
    SSH_MOUNT_DIRS=()
    [[ "${SSH_SOCKETS_MODE}" == "none" ]] && return

    discover_ssh_socket_dirs || return 0
    ensure_ssh_socket_dirs

    local -A index_by_name=()
    local -A selected=()
    local i idx name have_memory=0
    local -a saved=() saved_names=() saved_dirs=() saved_labels=() saved_states=()

    for (( i = 0; i < ${#SSH_SOCKET_DIRS[@]}; i++ )); do
        index_by_name["$(basename -- "${SSH_SOCKET_DIRS[$i]}")"]="${i}"
    done

    if get_mem_ssh_dirs "${PROJECT_DIR}"; then
        have_memory=1
        saved=("${MEM_SSH_DIRS[@]}")
    fi

    # Map remembered names to the currently configured dirs.
    for name in "${saved[@]}"; do
        [[ -n "${index_by_name["${name}"]:-}" ]] || continue
        i="${index_by_name["${name}"]}"
        saved_names+=("${name}")
        saved_dirs+=("${SSH_SOCKET_DIRS[$i]}")
        saved_labels+=("${SSH_SOCKET_LABELS[$i]}")
        saved_states+=("${SSH_SOCKET_STATES[$i]}")
    done

    if [[ "${SSH_SOCKETS_MODE}" == "pick" ]]; then
        if pick_ssh_socket_dirs "${saved_names[@]}"; then
            for name in "${PICK_SSH_DIRS[@]}"; do selected["${name}"]=1; done
            save_mem_ssh_dirs "${PROJECT_DIR}" "${PICK_SSH_DIRS[@]}"
        else
            for name in "${saved_names[@]}"; do selected["${name}"]=1; done
            (( ${#saved_names[@]} > 0 )) && echo "→ Keeping previous SSH host selection" >&2
        fi
    elif (( have_memory )); then
        if (( ${#saved_names[@]} < ${#saved[@]} )); then
            echo "→ Dropping SSH socket dirs no longer in ~/.ssh/config" >&2
        fi

        echo "SSH sockets for this project:"
        if (( ${#saved_labels[@]} > 0 )); then
            for idx in "${!saved_labels[@]}"; do
                printf '  %s (%s)\n' "${saved_labels[$idx]}" "${saved_states[$idx]}"
            done
        else
            printf '  (none)\n'
        fi
        if prompt_yn "reuse ssh sockets [Y/n]" y; then
            for name in "${saved_names[@]}"; do selected["${name}"]=1; done
            if (( ${#saved_names[@]} < ${#saved[@]} )); then
                save_mem_ssh_dirs "${PROJECT_DIR}" "${saved_names[@]}"
            fi
        else
            if pick_ssh_socket_dirs "${saved_names[@]}"; then
                for name in "${PICK_SSH_DIRS[@]}"; do selected["${name}"]=1; done
                save_mem_ssh_dirs "${PROJECT_DIR}" "${PICK_SSH_DIRS[@]}"
            else
                for name in "${saved_names[@]}"; do selected["${name}"]=1; done
                echo "→ Selection unchanged" >&2
            fi
        fi
    else
        # First run for this project.
        if pick_ssh_socket_dirs; then
            for name in "${PICK_SSH_DIRS[@]}"; do selected["${name}"]=1; done
            save_mem_ssh_dirs "${PROJECT_DIR}" "${PICK_SSH_DIRS[@]}"
        else
            return 0
        fi
    fi

    for (( i = 0; i < ${#SSH_SOCKET_DIRS[@]}; i++ )); do
        name="$(basename -- "${SSH_SOCKET_DIRS[$i]}")"
        [[ -n "${selected["${name}"]:-}" ]] && SSH_MOUNT_DIRS+=("${SSH_SOCKET_DIRS[$i]}")
    done
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi