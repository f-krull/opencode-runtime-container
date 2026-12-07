# AGENTS.md - OpenCode Container Setup

## Project Overview

Security-focused rootless Podman container setup for running [OpenCode](https://github.com/anomalyco/opencode). 

**Design goals:**
- Restrict OpenCode's filesystem access by only mounting specific files/folders
- Limit what OpenCode can view and edit
- Allow running Podman (and `docker` via a shim) from inside the container to execute code with specific dependencies

This is NOT the OpenCode source code - it's a containerized environment for safely using OpenCode on development projects.

## Build Commands

### Build the Container

```bash
# Using the build script (recommended)
./build.sh

# Or directly with podman (PODMAN_VERSION must match the host podman)
podman build -t opencode-fk \
    --build-arg PODMAN_VERSION="$(podman --version | awk '{print $NF}')" \
    -f Dockerfile .
```

### Run the Container

Run from your project directory:

```bash
# Using the run script (recommended)
./path/to/opencode.sh

# Or directly with podman
podman run -it --rm \
    --userns=keep-id \
    -v "${PWD}:${PWD}" \
    -v "${HOME}/.config/opencode/":/home/dev/.config/opencode/ \
    -v "${XDG_RUNTIME_DIR}/podman/podman.sock:${XDG_RUNTIME_DIR}/podman/podman.sock" \
    -e "CONTAINER_HOST=unix://${XDG_RUNTIME_DIR}/podman/podman.sock" \
    -w "${PWD}" \
    --network host \
    opencode-fk
```

### Single Command Execution

```bash
podman run --rm -it --userns=keep-id \
    -v "$(pwd):$(pwd)" \
    -w "$(pwd)" \
    opencode-fk <command>
```

### Pick a Previous Project (vcopen.sh)

`vcopen.sh` shows an arrow-key menu of previously opened projects (newest first)
and launches `opencode.sh` on the selection, auto-restoring that project's
memorized mounts.

```bash
./vcopen.sh
```

Each run of `opencode.sh` records the project path in `.opencode/projects`
(newest-first, no duplicates) so projects can be listed later — mounts and
history files are keyed by one-way hash, so the real path must be stored.

### Shared Browser (browser.sh)

`browser.sh` runs one detached Chromium **per project**, headless by default.
OpenCode drives it through the Chrome DevTools Protocol (CDP) on an
auto-allocated `127.0.0.1` port; the endpoint is written to
`browser-profile/<project-key>/.cdp-endpoint`. Because each project has its own
container, profile and CDP endpoint, sessions in different directories can use
their browsers independently and concurrently.

Headless mode means no window is mapped on the human's desktop, so agent work
cannot steal focus. For human-in-the-loop logins, `login` restarts the same
profile headful on the host display (`:0`), and `headless` hides it again. Open
tabs and session cookies are restored across stops and mode switches because
`browser.sh` closes Chromium via CDP (`Browser.close`) before stopping; avoid
raw `podman stop`, which may lose recent cookies.

```bash
./browser.sh start      # build image on first run, then start headless
./browser.sh login      # show the same profile headful for a human handoff
./browser.sh headless   # hide it again (same profile/tabs)
./browser.sh status
./browser.sh list
./browser.sh stop
./browser.sh stop-all
```

- `browser/Dockerfile` — minimal Debian + Chromium image (`dev-browser`).
- GPU acceleration is used when the host exposes `/dev/dri` and the invoking
  user can open it. `browser.sh` runs inside the OpenCode container, where
  `/dev/dri` is not visible, so it probes through Podman, starts Chromium with
  `--use-angle=vulkan`, and bind-mounts `/dev/dri` to preserve the host udev
  `uaccess` ACL. Without that path it falls back to SwiftShader. `browser.sh
  status` reports which mode is active.
- `browser-cli/browser-cli.mjs` — CLI driver for agents (playwright-core); `browser-cli.mjs help` lists commands.
- `skills/shared-browser/` — global skill source (registered via `skills.paths` in the host's `~/.config/opencode/opencode.json`).
- `browser-profile/<project-key>/` — per-project profile; logins survive restarts (gitignored). The old `dev-browser` container and `browser-profile/` are legacy and are not managed by the per-project commands; stop the old container with `podman stop dev-browser` when ready.
- Env overrides: `BROWSER_PROJECT_DIR`, `BROWSER_INSTANCE`, `BROWSER_PROFILE_DIR`, `BROWSER_DISPLAY`, `BROWSER_CDP_PORT` (`0` = auto), `BROWSER_WINDOW_SIZE`.
- Chromium binds CDP to `127.0.0.1`; treat every endpoint like shell access to that browser.

Agents drive the browser with `browser-cli/browser-cli.mjs`; it derives the
project instance from `OPENCODE_PROJECT_KEY`/`OPENCODE_PROJECT_DIR` (set by
`opencode.sh`) and reads that instance's endpoint file. The global
`shared-browser` skill documents the workflow and the login handoff protocol;
OpenCode loads it on demand instead of carrying MCP tool schemas in every
request. Install dependencies once: `cd browser-cli && npm install`.

The skill source lives in `skills/shared-browser/` in this repo. `opencode.sh`
always mounts this repo at the same path for every project (deduplicated
against project/extra mounts), and the global OpenCode config registers
`skills.paths` to this repo's `skills/` directory.

#### Login Handoff Protocol

For flows that need human credentials (OIDC logins, 2FA):

1. The agent navigates the (headless) project browser to the login page.
2. The agent runs `browser.sh login`, which relaunches the same profile headful
   and reopens the saved tabs.
3. The human completes the login in the browser window on their desktop.
4. The agent waits for the expected state (`browser-cli.mjs wait --url-prefix
   ...`), verifies the URL plus the expected cookie, then runs `browser.sh
   headless`.

Agents must not type credentials themselves, must not close the browser while
the human may be using it, and must not start a second Chromium against the
same project profile (the profile is locked by the running instance). Do not
run browser work for the same project in parallel; different projects are
isolated and may run concurrently.

### Local Forgejo

`opencode.sh` offers one **shared** local Forgejo instance for all projects:

```text
use forgejo? [y/N]
```

The first run defaults to N; the answer is remembered per project and
preselected on later runs. Explicit `--forgejo`/`--no-forgejo` flags do not
change the saved answer. The prompt only decides whether this project's agent
gets access; the server and its data are shared.

Runtime:

- Container `opencode-forgejo`; data in the Podman volume
  `opencode-forgejo-data`; URL/port/lease state in
  `.opencode/forgejo-instance/`.
- Binds `127.0.0.1` only. SSH and registration are disabled.
  `REQUIRE_SIGNIN_VIEW=false` and `DEFAULT_PRIVATE=public` mean new repos can
  be read and cloned anonymously; writes require the admin token. Private
  repos require authentication.
- Users, repositories, issues, PRs and milestones are shared across every
  project. There is no per-project Forgejo isolation anymore.
- The agent uses the `opencode` admin account via an API token. The human uses
  a separate admin account (default: the host username, stored in the volume),
  so human reviews of agent-authored PRs are not self-reviews.
- The data volume is never mounted into an agent container. The agent token and
  the human/admin passwords live inside it under `/var/lib/gitea/.opencode/`;
  only the agent token is copied into the session's `/tmp/forgejo-token`.
- The first start pulls `codeberg.org/forgejo/forgejo:17.0.2-rootless`
  (override with `FORGEJO_IMAGE` to pin another rootless release). The port
  defaults to 3210 and scans upward; the chosen port is persisted.

Agent access:

- `OPENCODE_FORGEJO_URL` is the shared instance URL;
  `OPENCODE_FORGEJO_TOKEN_FILE` points to `/tmp/forgejo-token`; and
  `OPENCODE_FORGEJO_HUMAN_USER` is the human web-login username. The agent
  token has all scopes, so the agent can create users, repos, issues, PRs,
  milestones, labels and comments. Every opted-in project gets the same agent
  token.
- The human logs in to the web UI as `OPENCODE_FORGEJO_HUMAN_USER` (default:
  the host user). The username/password are printed at startup when Forgejo is
  enabled, and `opencode.sh forgejo credentials` prints them again on the host.
  Agents must not use the human password or type credentials into the browser.
- The skill adds the human as a write collaborator when it creates a
  repository, so the human can approve or request changes on agent PRs.
- The skill source lives in `forgejo/skill/SKILL.md`. It is mounted over
  `skills/forgejo/` (and over `~/.grok/skills/forgejo`) only when this project
  opts in; with `--no-forgejo` the skill is absent rather than merely
  discouraged. OpenCode discovers it through `skills.paths=[".../skills"]`;
  Grok sees it through the shared `~/.config/opencode/skills` mount.

Lifecycle:

- Every session that exposes Forgejo holds a shared `flock` lease at
  `.opencode/forgejo-instance/lease.lock`, regardless of project. On exit the
  session probes with a non-blocking exclusive lock:
  - other sessions still hold a shared lease -> leave it running;
  - this was the last user -> ask `stop forgejo? [y/N]` (default keep).
- The exclusive lock is released while the prompt is shown and re-acquired
  before stopping, so a session starting during the prompt cannot be
  disrupted.
- SIGINT/SIGTERM leave the server running and release the lease; the kernel
  releases leases automatically after a crash.
- `--forgejo` starts without prompting, `--no-forgejo` disables it for the
  session, `--stop-forgejo-on-exit` stops when last, and `--keep-forgejo`
  never stops it. `OPENCODE_FORGEJO_EXIT=ask|stop|keep` is the env equivalent.
- Start/stop/reset are serialized with a lock in the state directory.

Host-side management (global; run on the host from any directory):

```bash
./opencode.sh forgejo start|status|url|credentials|stop|reset|list
```

`stop` refuses while any session holds a lease (`--force` overrides).
`reset` deletes the shared container and data volume for **all projects**; it
asks first, and `--force` skips the confirmation. `list` also shows legacy
per-project containers.

Legacy per-project instances (`opencode-forgejo-<project-key>`, data under
`~/.local/share/opencode-forgejo/<project-key>/`) are no longer used by the
shared implementation. Migrate their repositories through the API or with
`git clone --mirror` + `git push --mirror`, verify, then remove them.

Tests:

```bash
./tests/test_forgejo_paths.sh
RUN_FORGEJO_E2E=1 ./tests/test_forgejo_e2e.sh
```

The end-to-end test starts an isolated container/volume, creates a user,
public repo, milestone, issue and PR, verifies anonymous read/clone, and
asserts the listener is loopback-only.

### Architecture

```
Host Machine                    Container
┌─────────────────┐            ┌─────────────────┐
│  Project Code   │◄──mount───►│  Project Dir    │
│  (current dir)  │            │  (same path)    │
├─────────────────┤            ├─────────────────┤
│  Podman (user)  │◄──socket─►│ podman-remote   │
│  API socket     │   mount    │ (run tests)     │
└─────────────────┘            └─────────────────┘
```

### Environment Variables

The container includes the following environment variables:
- `OPENCODE_VERSION` - The OpenCode version baked into the container image
- `UID` / `GID` - User/group IDs for the dev user
- `CONTAINER_HOST` - Points the Podman remote client at the mounted user socket
- `OPENCODE_PROJECT_DIR` / `OPENCODE_PROJECT_KEY` - Project identity for
  per-project tools
- `OPENCODE_TOOLING_DIR` - Path to this tooling repo inside the container
- `OPENCODE_FORGEJO_URL` / `OPENCODE_FORGEJO_TOKEN_FILE` /
  `OPENCODE_FORGEJO_ADMIN_USER` / `OPENCODE_FORGEJO_HUMAN_USER` - Set only when
  the local Forgejo is enabled

### Security Model

Only explicitly mounted directories are accessible to OpenCode. Key mounts in opencode.sh:
- Project directory (current working directory, mounted at same path)
- This tooling repo (mounted at the same path; provides the shared-browser skill + browser-cli/browser.sh to every project)
- `~/.config/opencode/` (OpenCode settings)
- `~/.ssh/config` and the selected per-host ControlMaster socket dirs, mounted read-only (SSH access without exposing every host)
- `$XDG_RUNTIME_DIR/podman/podman.sock` (rootless Podman API socket for dependency execution; user-owned, so OpenCode gets the user's privileges at most — not root)
- `.opencode/tmp/<project-key>` (per-project scratch space mounted at `/tmp`; persists temp files across sessions and shadows any stale root-owned files in the image)
- When Forgejo is enabled, the skill directories are mounted read-only into
  the container, and the shared admin token is copied to
  `/tmp/forgejo-token` (the project's scratch space) for the session. The
  Forgejo data volume (`opencode-forgejo-data`) is **not** mounted into any
  agent container; only the Forgejo container and host-side commands can read
  it. The admin token/password files inside the volume are mode `0600`.
- All projects that opt into Forgejo share the same admin token and see the
  same users/repos; there is no per-project Forgejo isolation.

Forgejo binds `127.0.0.1`, but loopback is host-wide, not per-user or
per-container: any local process (including other host-networked containers)
can reach the login page. Writes are protected by the admin token/password.

## Testing

This project does not contain application source code to test. To verify the container works:

```bash
# Test container builds successfully
./build.sh

# Test container runs and OpenCode is available
podman run --rm -it --userns=keep-id opencode-fk opencode --version
```

## Code Style Guidelines

### Shell Scripts (build.sh, opencode.sh)

Follow these conventions:
- Use strict mode: `set -euo pipefail`
- Use lowercase with underscores for variables: `project_dir`, `podman_version`
- Use uppercase for constants: `DEFAULT_PORT=8080`
- Quote all variable expansions: `"${VAR}"` not `$VAR`
- Use `$(..)` not backticks for command substitution
- Handle command failures: `PODMAN_VERSION=$(podman --version | awk '{print $NF}') || PODMAN_VERSION=3.4.4`
- Use `[[ ]]` for tests, not `[ ]`
- Use case statements for pattern matching

```bash
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"

case "${ARCH}" in
    amd64|x86_64) ARCH="x64" ;;
    arm64|aarch64) ARCH="arm64" ;;
    *) echo "Unsupported architecture" >&2; exit 1 ;;
esac
```

### Dockerfile

Follow Docker best practices:
- Use specific tags: `debian:13.3-slim` not `debian:latest`
- Put least-changing layers first, most-changing last
- Combine related operations to reduce layers
- Run as non-root user when possible
- Use `--no-install-recommends` and clean up caches

```dockerfile
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl git jq && rm -rf /var/lib/apt/lists/*

ARG USERNAME=dev
RUN groupadd -g ${GID:-1000} ${USERNAME} && \
    useradd -m -u ${UID:-1000} -g ${GID:-1000} -s /bin/bash ${USERNAME}
USER ${USERNAME}

HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
    CMD opencode --version || exit 1
```

### General Conventions

#### File Permissions
- Scripts should be executable: `chmod +x build.sh opencode.sh`
- Use `#!` shebang with `/usr/bin/env` for portability

#### Comments
- Explain *why*, not *what*
- Use comments to document non-obvious decisions

#### Commit Messages
- Use imperative mood: "Add feature" not "Added feature"
- First line under 50 characters

## Common Tasks

### Update OpenCode Version

Use the built-in update command:
```bash
./path/to/opencode.sh update
```

This will:
1. Check GitHub for the latest version
2. Show a banner with the new version number
3. Wait for keypress to continue
4. Build a new container with the latest version
5. Update the version file (`.opencode-version`)

The `update` command does not start the container—it only updates the container image.

The current version is displayed on startup and is also available inside the container as the `OPENCODE_VERSION` environment variable.

### Version File Location

The version file (`.opencode-version`) is stored in the same directory as `opencode.sh`, not in the project directory. This allows using different OpenCode versions for different projects by placing `opencode.sh` in each project.

### Version Checking

On regular runs, the script:
- Reads stored version from `.opencode-version` (next to opencode.sh)
- Checks GitHub for newer version (1 second timeout, non-blocking)
- If newer version available, shows banner and waits for keypress before continuing
- Runs container with stored version (uses cached image)
- Displays current version on startup

The version is persisted in `.opencode-version` and also baked into the container as `OPENCODE_VERSION` environment variable.

### Podman Client Version

The container's Podman remote client must match the host's Podman version (the
libpod remote API is not cross-version compatible). `build.sh` and `opencode.sh`
read the host version with `podman --version` and pass it as the `PODMAN_VERSION`
build arg; the Dockerfile downloads the matching static `podman-remote` client
from the upstream GitHub release (checksum-verified against the release
`shasums`). After upgrading Podman on the host, rebuild the image
(`./path/to/opencode.sh update`).

### OpenSSH Version

The host's `~/.ssh/config` is mounted into the container, so the container's
OpenSSH must understand the same directives and algorithm names. Matching the
host release is required: OpenSSH 10.6 renamed `ssh-mldsa44-ed25519@openssh.com`,
so a config written for 10.5 fails on 10.6. `build.sh` and `opencode.sh` read
the host version with `ssh -V` and pass it as the `OPENSSH_VERSION` build arg;
the Dockerfile builds that exact portable release from source and verifies its
PGP signature against the pinned OpenBSD release key fingerprint. After
upgrading OpenSSH on the host, rebuild the image (`./path/to/opencode.sh
update`).

### SSH ControlMaster Socket Sharing

OpenCode can use the host's already-authenticated SSH masters without keys or
passwords in the container. Only selected hosts are exposed:

- Hosts are discovered from `ControlPath` values in `~/.ssh/config` that point
  under `~/.ssh/sockets/<name>/`. Each host uses a per-host directory with the
  socket at `<dir>/ctl`:

  ```
  Host jumptsd
      ControlMaster auto
      ControlPersist 30m
      ControlPath ~/.ssh/sockets/%r@%h-%p/ctl
  ```

  `opencode.sh` creates missing dirs at start (OpenSSH never creates parent
  directories). Mounting the directory (not the socket file) means a master
  reconnecting later creates a new socket inode that the running container
  sees immediately. `ControlPath` alone only names the socket; set
  `ControlMaster auto` for multiplexing and `ControlPersist` so the master
  outlives the last session.

- `ControlPath` must expand identically on the host and in the container.
  Hosts whose path uses `%r` need an explicit `User`, because the container
  user (`dev`) differs from the host user.

- The first run for a project shows a multi-select picker: `space` toggles,
  `a` toggles all, Enter accepts, `q` cancels. The selection is saved per
  project in `.opencode/ssh-sockets/<project-key>`.
- Later runs list the saved hosts and ask `reuse ssh sockets [Y/n]`;
  answering `n` opens the picker to edit the selection (also when the saved
  set is empty, shown as `(none)`). `--pick-ssh` always opens it and
  `--no-ssh` mounts none.
- Each selected dir is bind-mounted read-only at the same relative path under
  `/home/dev/`, so the container's ssh finds it through the mounted config.
- A control socket grants full access to that authenticated session; expose
  only the hosts a project needs.

### Clean Temporary Files

Each project's `/tmp` is backed by `.opencode/tmp/<project-key>` on the
host. Run `opencode.sh clean` in a project to delete that project's scratch
space after a confirmation showing its path, size, and last use. Scratch dirs of
other projects idle for more than 14 days (`OPENCODE_TMP_RETENTION_DAYS`) are
pruned automatically at startup. Remove all of them with:

```bash
./cleanup-tmps.sh
```

Stop OpenCode sessions first; deleting a directory still mounted by a running
container leaves that session writing to an unlinked directory.

### Add New Volume Mounts

Edit `opencode.sh` and add to the `podman run` command:
```bash
-v "${HOME}/path/to/dir":/home/dev/path/to/dir
```

## Troubleshooting

### Podman Socket Not Found
Enable the rootless Podman API socket on the host:
```bash
systemctl --user enable --now podman.socket
```
The socket is user-owned (`$XDG_RUNTIME_DIR/podman/podman.sock`, mode 0660), so
no group membership is required inside the container.

### Remote Client/Server Version Mismatch
Rebuild the image so the bundled client matches the host: `./path/to/opencode.sh update`.

### /dev/kvm Not Accessible with --kvm
Rootless Podman passes the host user's supplementary groups through
(`--group-add keep-groups`, crun only). Ensure the host user is in the `kvm`
group: `sudo usermod -aG kvm "$USER"` and re-login.

### X11 Forwarding Not Working
The container mounts `/tmp/.X11-unix` for X11. Ensure X server is running on host.

### Browser Window Does Not Appear
Normal agent work is headless. To show the window for a login, run
`./browser.sh login`; check the X socket exists (`ls /tmp/.X11-unix`) and
`BROWSER_DISPLAY` matches the session (default `:0`). `./browser.sh status`
shows the configured display and current mode.

### Browser Failed to Start (profile lock)
Only one Chromium may use a given project profile at a time. Stop the
project's instance (`./browser.sh stop`) before starting it again. Other
projects use different profiles and are unaffected.

### SSH Not Working
Verify `~/.ssh/config` exists on host and is mounted in opencode.sh. The host
must have a live ControlMaster for the selected host, and its `ControlPath`
must use a per-host dir (`~/.ssh/sockets/%r@%h-%p/ctl`). Re-run with
`--pick-ssh` to check the selection and look for
`/home/dev/.ssh/sockets/<name>/ctl` in the container; if the socket is stale,
reconnect on the host first (the container will pick up the new socket).
