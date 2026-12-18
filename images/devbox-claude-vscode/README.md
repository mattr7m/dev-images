# devbox-claude-vscode

`devbox-claude` derivative that adds **code-server** (VS Code in the browser) and
wires the IDE + per-repo Claude sessions into the image's **boot path**, for
repo-centric claude-code agents (operator works in a repo clone alongside the
agent, through per-repo Claude tmux windows and through code-server).

Everything here lives in this derivative only — `devbox-claude` and every other
claude-code agent are unchanged (the base boot script gains a drop-in hook
directory that is empty, i.e. a no-op, unless a derivative fills it).

## Boot behavior

`claude-agent-boot.sh` (planted at `/tools/opencode`) starts, in order: the
health shim on the controller-passed port → the `main` tmux session → the
drop-ins in `/etc/claude-agent-boot.d`:

- `60-code-server.sh` — starts code-server. State (user data + extensions)
  lives under `/home/claude/.local/share/code-server` on the `claude-home`
  PVC, created with `mkdir -p` before start (code-server creates its dirs
  non-recursively; a missing extensions dir silently drops built-in git).
  Machine settings are re-applied every start from the fleet mount. The baked
  extension set is synced onto the PVC extensions dir (never clobbering
  runtime-installed extensions). If code-server fails, it is logged to
  `/tmp/code-server-boot.log` and the pod stays healthy.
- `70-repo-sessions.sh` — opt-in per-repo Claude session restore (below).

## Env vars

| Var | Default | Meaning |
|---|---|---|
| `CODE_SERVER_PORT` | `8080` | code-server bind port (distinct from the controller server port). |
| `CODE_SERVER_FOLDER` | `/workspace` | Folder code-server opens by default (`?folder=` in the URL still overrides). |
| `PASSWORD` | *(unset)* | code-server password. Auth is **always** `--auth password` — never `--auth none`. Unset ⇒ code-server generates a random password (fails closed). |
| `CODE_SERVER_WORKSPACE_TRUST` | `false` | Workspace trust is disabled by default (`--disable-workspace-trust`) — the agent shares the tree with a full shell and Restricted Mode would disable built-in git. Set `true` to re-enable. |
| `CLAUDE_REPO_SESSIONS` | `false` | `true` ⇒ after `main`, open one tmux window per git working tree under `/workspace/repos` (clones `<owner>/<repo>`, worktrees `<owner>/<repo>@<branch>`), each running `claude --continue \|\| claude` with cwd = that tree. Window names: `<repo>` / `<repo>:<branch>`. Never in headless mode. |
| `CLAUDE_REPO_SESSIONS_MAX` | `3` | Cap on restored windows (each is a Claude process inside the pod's 12Gi); keeps the most recently used trees (by working-tree mtime). |

Inherited from `devbox-claude`: `CLAUDE_MODE` (`interactive`/`headless`), the
`/bootstrap/CLAUDE.md` copy, `HOME=/home/claude` for the server container.

## Agent CR side

- **`claude-home` PVC mounted at `/home/claude`** — carries Claude state *and*
  code-server user data/extensions (unsaved buffers survive restarts).
- **`PASSWORD`** — inject the code-server password as an env var (secret).
- **Machine settings (optional)** — mount a ConfigMap key as the file
  `/etc/code-server/machine-settings.json`; the boot path copies it to
  `<user-data-dir>/Machine/settings.json` on every start. User settings stay
  on the PVC.
- **No `lifecycle.postStart` hook needed** — code-server starts from the image.
  (The legacy `/usr/local/bin/start-code-server.sh` remains for
  `devbox-vscode` parity; this image's boot path does not use it.)
- Expose the port via kubeopencode `extraPorts` (`name: vscode, port: 8080`).

## Extensions

`extensions.txt` pins the baked set (`publisher.name@version`), installed from
**Open VSX** at build time (platform-specific extensions resolve to the build
arch's build — e.g. `Anthropic.claude-code` to `linux-x64`, since Open VSX's
default build is `alpine-arm64`). Add/bump extensions by PR to that file; every
agent on a digest gets the same set with no network at start. Runtime-installed
extensions persist on the PVC alongside.

Note: `Anthropic.claude-code` bundles its own Claude Code CLI (versioned
independently of the image's `CLAUDE_CODE_VERSION`) and reuses the agent's
`/home/claude/.claude` login and `/etc/claude-code` managed settings.
