#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"

openssh_version="$(ssh -V 2>&1 | sed -n 's/^OpenSSH_\([^ ,]*\).*/\1/p')" || openssh_version=""
if [[ -z "${openssh_version}" ]]; then
    echo "WARNING: could not detect host OpenSSH version; using 10.5p1" >&2
    openssh_version="10.5p1"
fi

podman build -t opencode-fk \
    --build-arg UID="$(id -u)" \
    --build-arg GID="$(id -g)" \
    --build-arg PODMAN_VERSION="$(podman --version | awk '{print $NF}')" \
    --build-arg OPENSSH_VERSION="${openssh_version}" \
    -f "${SCRIPT_DIR}/Dockerfile" "${SCRIPT_DIR}"
