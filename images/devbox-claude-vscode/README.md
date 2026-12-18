# devbox-claude-vscode

`devbox-claude` derivative with **code-server** (VS Code in the browser), built
for **repo-centric** claude-code agents: the operator works in a repo clone
alongside the agent, through per-repo Claude tmux windows and through the
browser IDE. The image starts code-server itself from its boot path — Agent CRs
need **no `postStart` hook**.

Built from the repo root (after `devbox` and `devbox-claude`):

```bash
podman build -t devbox-claude-vscode -f images/devbox-claude-vscode/Containerfile .
```

## How it boots

`claude-agent-boot.sh` (devbox-claude) runs the health shim, creates the `main`
tmux session, then executes every `/etc/devbox-claude/boot.d/*.sh` drop-in in
the background (a generic hook that is a **no-op when empty** — `devbox-claude`
itself ships none and is unaffected). This image installs two drop-ins:

| Drop-in | Role |
|---|---|
| `10-code-server.sh` | starts code-server (state on the claude-home PVC) |
| `20-claude-repo-sessions.sh` | opt-in per-repo Claude session restore |

A failing drop-in is logged (`/tmp/claude-boot.d.log`, `/tmp/code-server.log`)
and **never** fails the pod: the health shim and the `main` Claude session are
independent of code-server.

## code-server contract

- **State on the PVC:** user data `<home>/.local/share/code-server/data`,
  extensions `<home>/.local/share/code-server/extensions` with
  `HOME=/home/claude` (the `claude-home` PVC) and `XDG_DATA_HOME` pointed at
  `/home/claude/.local/share`. Both dirs are `mkdir -p`'d **before** start —
  code-server creates them non-recursively, and a missing extensions dir makes
  every extension scan fail (the 0.2.1 "no git in the IDE" bug).
- **Auth is `--auth password`, always — never `--auth none`.** With `PASSWORD`
  set it is the password; without it code-server generates a random one (fails
  closed).
- **Workspace trust disabled** by default (the agent shares the tree with a
  full shell; Restricted Mode would also disable built-in git). Re-enable with
  `CODE_SERVER_WORKSPACE_TRUST=true`.
- Telemetry and update checks disabled.
- **Machine settings from a mount:** if `/etc/code-server/machine-settings.json`
  exists, it is copied to `<user-data-dir>/Machine/settings.json` on **every**
  start (fleet-owned). User settings on the PVC are never touched.
- **Pinned extensions baked at build** from Open VSX (`extensions.txt`,
  `publisher.name@version`) into `/opt/code-server/extensions`, seeded onto the
  PVC extensions dir at boot copy-if-absent (runtime installs and user upgrades
  win; uninstalled extensions stay gone). No network needed at start. Platform
  builds (e.g. `Anthropic.claude-code` → `linux-x64`) are resolved at build time.

## Env vars

| Var | Default | Meaning |
|---|---|---|
| `PASSWORD` | *(unset)* | code-server password. Unset ⇒ random (fails closed). Never disables auth. |
| `CODE_SERVER_PORT` | `8080` | code-server bind port (distinct from the controller-passed server port). |
| `CODE_SERVER_FOLDER` | `/workspace` | folder opened by default; the browser `?folder=` still overrides it. |
| `CODE_SERVER_WORKSPACE_TRUST` | `false` | `true` re-enables workspace trust (trust prompts per folder). |
| `CLAUDE_REPO_SESSIONS` | `false` | `true` restores per-repo Claude windows on boot (below). |
| `CLAUDE_REPO_SESSIONS_MAX` | `3` | max restored windows (each is a Claude process in the pod's memory budget); most-recently-used trees win. |
| `CLAUDE_MODE` | `interactive` | `headless` disables repo-session restore (and resumes nothing). |
| `CODE_SERVER_HOME` | `/home/claude/.local/share/code-server` | state root (override for tests). |
| `CODE_SERVER_MACHINE_SETTINGS` | `/etc/code-server/machine-settings.json` | machine-settings mount path (override for tests). |
| `CODE_SERVER_BAKED_EXTENSIONS` | `/opt/code-server/extensions` | baked extensions dir (override for tests). |

## Per-repo Claude session restore (`CLAUDE_REPO_SESSIONS=true`)

After `main` is created, one tmux window is opened per git working tree under
`/workspace/repos` — clones at `<owner>/<repo>` and worktrees at
`<owner>/<repo>@<branch>` — each running `claude --continue || claude` with cwd
set to that tree. Window names follow the `claude_in` convention: `<repo>` for
clones, `<repo>:<branch>` for worktrees. Most-recently-used trees (by dir
mtime) win up to `CLAUDE_REPO_SESSIONS_MAX`. Re-running is idempotent (existing
window names are skipped).

## Agent CR side (kubeopencode Agent spec)

```yaml
podSpec:
  extraEnv:
    - name: CODE_SERVER_FOLDER          # optional, default /workspace
      value: /workspace/repos/acme/widget
    - name: CLAUDE_REPO_SESSIONS        # optional, default false
      value: "true"
  # PASSWORD from the usual secret env plumbing:
  #   valueFrom: { secretKeyRef: { name: claude-code-env, key: PASSWORD } }
  volumes:
    - name: code-server-machine-settings
      configMap: { name: code-server-machine-settings }
  volumeMounts:
    - name: code-server-machine-settings
      mountPath: /etc/code-server/machine-settings.json
      subPath: settings.json
      readOnly: true
  # No lifecycle.postStart needed — the image starts code-server itself.
```

The `claude-home` PVC must stay mounted at `/home/claude` (the devbox-claude
contract); code-server state, user settings and runtime-installed extensions
persist there across restarts.

## Notes

- `Anthropic.claude-code` bundles its own Claude Code CLI (2.1.352 at the
  current pin, newer than the image's `claude` CLI) and is **platform-specific**
  — the build installs the `linux-x64` Open VSX build, not the API default
  (alpine-arm64). It reads the agent's existing `/home/claude/.claude` login and
  `/etc/claude-code` managed settings — no second login. Bump deliberately
  (proprietary; private image).
- Open VSX only — Microsoft-marketplace-only extensions are unavailable.
- `Leathong.openscad-language-support` bundles its language server
  (`openscad-lsp-linux`); its preview/export need an `openscad` binary this
  image does not ship (rendering is openscad-mcp's job). Leave
  `scad-lsp.launchPath` unset.
- Claude Code reads a project `.mcp.json` only from its launch directory;
  repo-centric agents get MCP servers from `/etc/claude-code/managed-mcp.json`.
  Do not reintroduce a workspace `.mcp.json`.
