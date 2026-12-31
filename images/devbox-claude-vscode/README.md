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
drop-ins in `/etc/claude-agent-boot.d`. The drop-ins run **in the background**
(in order relative to each other, output to
`/tmp/claude-agent-boot-hooks.log`): a slow or hung hook never delays the rest
of the boot script — the shim and `main` are the pod's health contract.

- `60-code-server.sh` — starts code-server. State (user data + extensions)
  lives under `/home/claude/.local/share/code-server` on the `claude-home`
  PVC, created with `mkdir -p` before start (code-server creates its dirs
  non-recursively; a missing extensions dir silently drops built-in git).
  Machine settings are re-applied every start from the fleet mount. The baked
  extension set is **seeded through code-server's own installer** (see
  Extensions below). If code-server fails, it is logged to
  `/tmp/code-server-boot.log` and the pod stays healthy.
- `70-repo-sessions.sh` — opt-in per-repo Claude session restore (below).

## Env vars

| Var | Default | Meaning |
|---|---|---|
| `CODE_SERVER_PORT` | `8080` | code-server bind port (distinct from the controller server port). |
| `CODE_SERVER_FOLDER` | `/workspace` | Folder code-server opens by default (`?folder=` in the URL still overrides). |
| `PASSWORD` | *(unset)* | code-server password. Auth is **always** `--auth password` — never `--auth none`. Unset ⇒ code-server generates a random password (fails closed). |
| `CODE_SERVER_WORKSPACE_TRUST` | `false` | Workspace trust is disabled by default (`--disable-workspace-trust`) — the agent shares the tree with a full shell and Restricted Mode would disable built-in git. Set `true` to re-enable. |
| `CLAUDE_MAIN_SESSION` | `true` | `false` ⇒ `main` runs a plain shell at `/workspace` instead of an idle Claude process — for repo-centric agents whose Claude sessions live in per-repo windows (`main` stays the attach point and the host of the restored windows). `true` is the unchanged `devbox-claude` default (`claude --continue \|\| claude` in `main`). Ignored in headless mode, where `main` *is* the work session. |
| `CLAUDE_REPO_SESSIONS` | `false` | `true` ⇒ after `main`, open one tmux window per git working tree under `/workspace/repos` (clones `<owner>/<repo>`, worktrees `<owner>/<repo>@<branch>`), each running `claude --resume <id>`, or `claude --session-id <id>` if nothing has been said under that ID yet, with cwd = that tree, `<id>` being the fixed per-tree session ID (below). Window names: `<repo>` / `<repo>:<branch>`. Idempotent: a tree that already has a window is skipped. Never in headless mode. |
| `CLAUDE_REPO_SESSIONS_MAX` | `3` | Cap on restored windows (each is a Claude process inside the pod's 12Gi); keeps the most recently used trees (by working-tree mtime). |

Inherited from `devbox-claude`: `CLAUDE_MODE` (`interactive`/`headless`), the
`/bootstrap/CLAUDE.md` copy, `HOME=/home/claude` for the server container.

## Per-repo session IDs

Each restored window uses a **fixed per-tree session ID**:
`uuid5(NAMESPACE_URL, "claude-tmux:" + <tree path>)` — identical to the
`claude_in` derivation in the kube-open-code-agent README, so a restored
window resumes exactly the conversation `claude_in` started for that tree.
`claude --continue` is deliberately **not** used: it adopts "the most recent
conversation in this directory", which may be another process's (e.g. the VS
Code extension's) — two processes then append to one transcript and messages
are lost. Reference value: `/workspace/repos/mattr7m/power-chest` →
`2aa73ffc-2d15-5161-806c-1b8b47823df7`.

The operator can pin another conversation to a tree with `claude_pin` (same
README): the hook then resumes the ID saved in
`~/.claude/tree-sessions/<fixed id>`.

A session closed before its first message can leave a file with no conversation
under its ID, and then both `--resume` and `--session-id` refuse that ID. The
hook renames such a file to `<id>.jsonl.empty-<time>` and starts fresh; it never
touches a file with a conversation in it. If Claude fails to start, the window
stays open as a shell with the reason on screen.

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

`extensions.txt` pins the baked set (`publisher.name@version`), downloaded from
**Open VSX** at build time (platform-specific extensions resolve to the build
arch's build — e.g. `Anthropic.claude-code` to `linux-x64`, since Open VSX's
default build is `alpine-arm64`). Each verified VSIX is kept in the image at
`/opt/code-server/vsix/<id>@<version>.vsix` and listed in the manifest
`/opt/code-server/baked.txt`. Add/bump extensions by PR to `extensions.txt`;
every agent on a digest gets the same set with no marketplace network at
start.

**Seeding rules** (`60-code-server.sh`, before code-server starts): the baked
set is installed onto the PVC through `code-server --install-extension`, so
every extension is registered in `extensions.json` under exactly one folder
(the old `cp -rn` folder copies left duplicate `-linux-x64`/`-universal`
folders that weren't registered). Each `id@version` is seeded **at most once
per PVC** (recorded in `<user-data>/.baked-extensions-seeded`): an extension
the user uninstalls **stays uninstalled**; a new baked version is seeded once.
An `id@version` already installed in any folder form is never re-installed.
Folders `extensions.json` doesn't reference (e.g. leftovers from the old
seeding) are reported — not deleted — in `/tmp/code-server-boot.log` as
`vscode-boot: unregistered extension folder: <name>`; the operator removes
them. Runtime-installed extensions persist on the PVC alongside.

Note: `Anthropic.claude-code` bundles its own Claude Code CLI (versioned
independently of the image's `CLAUDE_CODE_VERSION`) and reuses the agent's
`/home/claude/.claude` login and `/etc/claude-code` managed settings.
