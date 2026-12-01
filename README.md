# OpenCode Container

Security-focused rootless [Podman](https://podman.io) setup for running [OpenCode](https://github.com/anomalyco/opencode) with restricted filesystem access and Podman-in-Podman support.

## Quick Start

```bash
# From your project directory:
./path/to/opencode.sh

# Update to latest version
./path/to/opencode.sh update
```

## Requirements

- Rootless Podman on the host (tested with 3.4.4 on Ubuntu 22.04)
- Podman user API socket enabled:

  ```bash
  systemctl --user enable --now podman.socket
  ```

- For `--kvm`: membership in the host `kvm` group

## First Run

On first run, the container builds with the latest OpenCode version. The version is stored in `.opencode-version` next to `opencode.sh`. Subsequent runs use the stored version (no automatic update checks). Run `./path/to/opencode.sh update` to update to the latest version.

## Usage

```bash
# Mount current working directory
./path/to/opencode.sh

# Mount specific path(s) - first path is the working directory
./path/to/opencode.sh /path/to/project
./path/to/opencode.sh /path/to/project /path/to/otherdir

# Update to latest version
./path/to/opencode.sh update
```

When paths are provided, they are resolved relative to the current working directory. Relative paths (e.g., `./upmon`) are supported. All paths are validated before starting the container.

## Mounted Paths

- Project directory (first path argument, or current working directory if no args)
- Additional directories (subsequent path arguments, each mounted at the same path inside the container)
- This tooling repo (mounted at the same path) - provides the `shared-browser` skill and `browser-cli`/`browser.sh` to every project
- `~/.config/opencode/` - OpenCode settings and API key
- `~/.local/share/opencode/` - OpenCode data
- `~/.ssh/config` and selected per-host ControlMaster socket dirs under `~/.ssh/sockets/` - SSH access (OpenCode can SSH without password or key through existing connections shared via ControlPath; hosts are chosen per project at startup)
- `$XDG_RUNTIME_DIR/podman/podman.sock` - rootless Podman API socket (for running tests)
- `/tmp/.X11-unix` - X11 forwarding (clipboard)
- `.opencode/tmp/<project-key>` - per-project scratch space mounted at `/tmp`
- When Forgejo is enabled, the `forgejo` skill is mounted read-only at
  `skills/forgejo/` (and at `~/.grok/skills/forgejo` for Grok), and the shared
  admin token is copied to `/tmp/forgejo-token`; the data volume
  `opencode-forgejo-data` is not mounted

The per-project scratch space keeps the container's `/tmp` writable and
persistent across sessions while shadowing any stale root-owned files in the
image. To resume after a crash or restart, it is kept until you remove it:
`opencode.sh clean` prompts before deleting the current project's scratch space.
Scratch dirs of other projects idle for more than 14 days
(`OPENCODE_TMP_RETENTION_DAYS`) are pruned automatically at startup. Wipe all
projects' temp directories with:

```bash
./cleanup-tmps.sh
```

## Podman-in-Podman

The container ships a statically linked `podman-remote` client whose version
matches the host's Podman (passed as the `PODMAN_VERSION` build arg; the libpod
remote API is not cross-version compatible). A `docker` shim forwards to it, so
both `podman ...` and `docker ...` work inside the container.

Both talk to the host's **rootless, user-owned** Podman API socket — no
privileged daemon and no root-equivalent `/var/run/docker.sock` is mounted.
Containers started from inside OpenCode run with the host user's privileges,
and the launcher uses `--userns=keep-id` so file ownership in mounted
directories stays consistent.

## Shared Browser

`browser.sh` runs one detached Chromium per project, headless by default. The
agent drives it over an auto-allocated localhost CDP endpoint; no window is
mapped on your desktop, so browser work cannot steal focus. Different projects
get separate containers, profiles and endpoints, so their sessions are
independent. Open tabs and session cookies are restored across stops and mode
switches (use `browser.sh` rather than raw `podman stop` so Chromium flushes
state).

For human-in-the-loop logins, expose the same profile in a headful window and
hide it again afterwards:

```bash
./browser.sh start      # build image on first run, then start headless
./browser.sh login      # show the same profile headful for a login
./browser.sh headless   # hide it again (same profile/tabs)
./browser.sh status
./browser.sh list
./browser.sh stop
./browser.sh stop-all
```

Logins persist in `browser-profile/<project-key>/`. Agents drive the browser
through `browser-cli/` (a small `playwright-core` CLI speaking CDP); the
global `shared-browser` skill documents the workflow, so OpenCode loads browser
instructions on demand instead of carrying MCP tool schemas in every request.
Install once: `cd browser-cli && npm install`. The skill source lives in
`skills/shared-browser/` and is registered via `skills.paths` in the host's
`~/.config/opencode/opencode.json`.

## Local Forgejo

`opencode.sh` offers one shared local [Forgejo](https://codeberg.org/forgejo/forgejo)
server for all projects:

```text
use forgejo? [y/N]
```

The first run defaults to N. The answer is remembered per project and
preselected on later runs; explicit `--forgejo`/`--no-forgejo` flags do not
change it. The prompt only controls whether this project's agent gets access.

- One container (`opencode-forgejo`) and one URL; data lives in the Podman
  volume `opencode-forgejo-data`.
- Binds `127.0.0.1` only and disables Forgejo's SSH server.
- Users, repositories, issues, PRs and milestones are shared by all projects;
  there is no per-project Forgejo isolation.
- The agent uses the `opencode` account via an API token; the human uses a
  separate admin account (default: your host username), so your review of an
  agent-authored PR is not treated as a self-review.
- New repositories default to public, so they can be read and cloned without
  logging in. Private repositories require authentication.
- The data volume is not mounted into agent containers. The admin token is
  copied to `/tmp/forgejo-token` for each enabled session; the `forgejo` skill
  is mounted only when the answer is Y (and for Grok).
- On exit you are asked whether to stop the shared server; it is only offered
  when no other project session still uses it. The default is to leave it
  running.

Non-interactive control:

```bash
./opencode.sh --forgejo               # start without prompting
./opencode.sh --no-forgejo            # do not expose it for this session
./opencode.sh --keep-forgejo          # never stop it on exit
./opencode.sh --stop-forgejo-on-exit  # stop on exit when this is the last user
./opencode.sh forgejo status          # host-side management (global)
./opencode.sh forgejo start|url|credentials|stop|reset|list
```

To log in to the web UI:

```bash
./opencode.sh forgejo credentials     # URL, human username, human password
```

The human username/password are also printed immediately after you answer Y to
the Forgejo prompt. The `opencode` account is for the agent's API token; do not
use it for the web UI.

`forgejo reset` deletes the shared container and data volume for **all
projects**; it asks first, and `--force` skips the confirmation. The first
start pulls `codeberg.org/forgejo/forgejo:17.0.2-rootless`; override with
`FORGEJO_IMAGE` to pin another rootless release.

Legacy per-project containers (`opencode-forgejo-<project-key>`) and their data
under `~/.local/share/opencode-forgejo/<project-key>/` are no longer used by
the shared implementation. `forgejo list` shows them for cleanup.
