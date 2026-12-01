---
name: forgejo
description: |
  Shared local Forgejo server (started by opencode.sh, localhost only): create and manage users, repositories, issues, pull requests, milestones, labels, and comments through its API.
  Use when the user asks to create a local repo, open or file an issue, create a pull request, manage milestones, create test users, or exercise a GitHub-like workflow on the local Forgejo instance.
  Do NOT use for GitHub, GitLab, Codeberg, or any remote forge; use gh/git for those.
license: MIT
compatibility: opencode
metadata:
  author: fkrull
  version: 1.0.0
  category: dev-environment
  tags: [forgejo, git, issues, pull-requests, milestones, local]
---

## What I do

- Drive the shared local Forgejo instance through its REST API at `$OPENCODE_FORGEJO_URL`
- Create users, repositories, issues, pull requests, milestones, labels, and comments
- Clone, branch, commit, and push to local repositories over HTTP
- Leave the server and its data alone; lifecycle management belongs to the host

## When to use me

- "create a local repo for this project", "make a Forgejo repo"
- "open an issue", "file a bug", "add a milestone", "create a PR"
- "create a test user", "add a collaborator", "set up a team"
- Any task that explicitly mentions Forgejo or the local server URL

## When NOT to use me

- GitHub, GitLab, Codeberg, or any other remote forge
- Plain local git work that does not involve the Forgejo server
- Starting, stopping, resetting, or reconfiguring Forgejo
- Reading or editing the server's data directory or container

## Setup

The environment provides:

```sh
FORGEJO_URL="${OPENCODE_FORGEJO_URL:?local Forgejo is not enabled for this session}"
API="${FORGEJO_URL}/api/v1"
TOKEN_FILE="${OPENCODE_FORGEJO_TOKEN_FILE:?missing Forgejo token file}"
TOKEN="$(cat "$TOKEN_FILE")"
HUMAN_USER="${OPENCODE_FORGEJO_HUMAN_USER:-}"
```

Rules for the token:

- Never print it, echo it, commit it, or put it in a repository.
- Send it only to `$FORGEJO_URL`; never to another host.
- The token belongs to the admin user `opencode` on the shared throwaway instance.
- All projects that opt in share the same users, repositories, and admin token.

Verify connectivity first:

```sh
curl -fsS "${API}/version"
curl -fsS -H "Authorization: token ${TOKEN}" "${API}/user"
```

If either call fails, stop and report the error. Do not start or restart Forgejo yourself, and do not fall back to GitHub.

Use this helper for writes:

```sh
api() {
    curl -fsS -H "Authorization: token ${TOKEN}" -H 'Content-Type: application/json' "$@"
}
```

## Visibility and access

- New repositories are public by default on this instance. Pass `"private": true` when the content must not be anonymously readable.
- `private: false` (the default) gives anonymous read-only access: anyone who can reach the URL can browse and clone the repo, but cannot write.
- The server is bound to `127.0.0.1`; only processes on this host can reach it.
- The human logs in to the web UI at `$FORGEJO_URL` as `$HUMAN_USER`; they can print the password on the host with `opencode.sh forgejo credentials`. The agent user is `opencode`.
- Never ask for, type, or use the human password yourself. Do not perform browser logins; use the agent API token.

## API cookbook

### Current user

```sh
api "${API}/user" | jq '{login, is_admin}'
```

### Create a user

Admin endpoint. Passwords must satisfy Forgejo's minimum length.

```sh
api -X POST "${API}/admin/users" -d '{
  "username": "alice",
  "email": "alice@localhost",
  "password": "Alice-local-123456",
  "must_change_password": false
}' | jq '{login, is_admin}'
```

The human can log in with that username and password in the web UI.

### Create a repository

For the admin user:

```sh
api -X POST "${API}/user/repos" -d '{
  "name": "demo",
  "description": "local demo",
  "private": false,
  "auto_init": true,
  "default_branch": "main"
}' | jq '{full_name, private}'
```

For another user, use `POST ${API}/admin/users/<username>/repos` with the same body. For an organization, create it first with `POST ${API}/orgs -d '{"username":"myorg"}'`, then use `POST ${API}/orgs/myorg/repos`.

Use `"private": false` when the user wants anonymous read access; use `"private": true` otherwise. The instance defaults to public, so pass `"private": false` explicitly when it matters.

After creating a repository, grant the human reviewer access so they can approve or request changes on agent-authored PRs:

```sh
if [[ -n "$HUMAN_USER" ]]; then
  api -X PUT "${API}/repos/opencode/demo/collaborators/${HUMAN_USER}" \
    -d '{"permission":"write"}' >/dev/null
fi
```

Adjust the owner/repo in the URL for other repositories.

### Milestones

```sh
api -X POST "${API}/repos/opencode/demo/milestones" -d '{
  "title": "v1.0",
  "description": "First local milestone",
  "due_on": "2026-12-31T23:59:59Z"
}' | jq '{id, title, state}'
```

List them with `GET ${API}/repos/{owner}/{repo}/milestones`.

### Issues

```sh
api -X POST "${API}/repos/opencode/demo/issues" -d '{
  "title": "First issue",
  "body": "Steps to reproduce...",
  "assignees": ["alice"],
  "labels": [],
  "milestone": 1
}' | jq '{number, title, state, milestone: .milestone.title}'
```

Useful additions:

- List: `GET ${API}/repos/{owner}/{repo}/issues?state=all`
- Comment: `POST ${API}/repos/{owner}/{repo}/issues/{number}/comments -d '{"body":"..."}'`
- Close: `PATCH ${API}/repos/{owner}/{repo}/issues/{number} -d '{"state":"closed"}'`
- Labels: `POST ${API}/repos/{owner}/{repo}/labels -d '{"name":"bug","color":"d73a4a"}'`

### Pull requests

The head branch must exist before creating the PR.

```sh
token="$(cat "$OPENCODE_FORGEJO_TOKEN_FILE")"
host="${OPENCODE_FORGEJO_URL#http://}"

git config --global credential.helper store
printf 'http://opencode:%s@%s\n' "$token" "$host" > ~/.git-credentials
chmod 600 ~/.git-credentials

git clone "${OPENCODE_FORGEJO_URL}/opencode/demo.git" demo
cd demo
git switch -c feature
# edit files
git add -A
git commit -m "Add feature"
git push -u origin feature
```

Then create the PR:

```sh
api -X POST "${API}/repos/opencode/demo/pulls" -d '{
  "head": "feature",
  "base": "main",
  "title": "Add feature",
  "body": "What changed and why"
}' | jq '{number, title, state, head: .head.ref, base: .base.ref}'
```

API-only alternative if you do not want to use git: create a file on a new branch, then open the PR:

```sh
content="$(printf 'new file\n' | base64 -w0)"
api -X POST "${API}/repos/opencode/demo/contents/change.txt" -d "$(jq -n \
  --arg content "$content" \
  '{content: $content, message: "Add change", branch: "main", new_branch: "feature"}')"

api -X POST "${API}/repos/opencode/demo/pulls" -d '{
  "head": "feature",
  "base": "main",
  "title": "Add change"
}'
```

The credential helper keeps the token out of repository URLs and `.git/config`; `~/.git-credentials` is inside the ephemeral container home and is not part of the project.

## Verify writes

Do not assume success from a 2xx alone. Read the created object back and report:

- repository full name and `private` flag
- issue/PR number, title, and state
- milestone title and due date
- user login

Useful reads (public repos work without the token too):

```sh
curl -fsS "${API}/repos/opencode/demo" | jq '{full_name, private}'
curl -fsS "${API}/repos/opencode/demo/issues?state=all" | jq '[.[] | {number, title, state}]'
curl -fsS "${API}/repos/opencode/demo/pulls" | jq '[.[] | {number, title, state}]'
curl -fsS "${API}/repos/opencode/demo/milestones" | jq '[.[] | {id, title, state}]'
```

## Rules and constraints

- Always use `$OPENCODE_FORGEJO_URL`; never hard-code a port or assume `localhost`.
- Never print, store, or transmit the token outside the local server.
- Never use the human account or password; the agent acts only through its API token.
- Never put secrets in a repository. Public repositories are anonymously readable and clonable.
- Never create users, repositories, or other objects speculatively; create only what the task needs.
- Never delete users, repositories, issues, or milestones unless the user explicitly asks.
- Never stop, restart, reset, or reconfigure the Forgejo server or its container.
- Never read or modify the server's data directory. The host owns it.
- If the URL or token is missing or the API is unreachable, report it and stop; do not guess or fall back to another forge.
- The instance is shared by all projects, the human, and other sessions; leave it running. The human account is separate so human reviews are not treated as self-reviews.

## Troubleshooting

- **401 Unauthorized**: the token is missing, stale, or was reset. Report it; do not invent credentials or retry with a password.
- **403 on `/admin/users`**: the token lacks admin scope. Report it; do not attempt workarounds.
- **404 on a repo that exists**: it may be private and the token user lacks access, or the owner/name is wrong.
- **Connection refused**: the server is stopped. Ask the human to run `opencode.sh forgejo start` on the host; do not start another instance.
- **PR creation fails with "head branch does not exist"**: push the branch or create it with the contents API first.
- **Git asks for a password**: the credential helper is missing or the token is stale; re-run the credential setup above.

## References

- Forgejo API documentation: <https://forgejo.org/docs/latest/api/>
- Shared browser for visual checks: load the `shared-browser` skill; never type credentials there.
