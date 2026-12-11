# Claude Code: rootless Podman installer

`install-claude-code.sh` builds a container image with the latest
[Claude Code](https://code.claude.com/) and adds a host command that runs it in a **rootless Podman
container**, with your current directory mounted as the workspace.

It will:

1. Install Podman if it is missing (`apt`, `dnf`, `pacman`, `zypper` or `apk`; needs `sudo` for this step only).
2. Build `localhost/claude-code:latest` (Debian slim plus Claude Code from Anthropic's native installer,
   plus `git`, `ripgrep`, `openssh-client`, `curl`, `jq`).
3. Optionally store a `claude setup-token` token so no login is needed.
4. Create the `claude-box` command on the host.
5. Optionally (`CLAUDE_BOX_PERSISTENT=1`) keep one container running as a systemd user service, so it stays
   visible in Podman Desktop. See [Persistent mode](#persistent-mode).

Re-run the script at any time to rebuild the image with the newest Claude Code release (auto-update is
disabled inside the container).

## Requirements

- Linux, run as a normal user (not root).
- `sudo`, only if Podman has to be installed.
- A subuid/subgid range for your user in `/etc/subuid` and `/etc/subgid` (the default on most distros).
  If missing: `sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER`.

## Usage

```bash
git clone https://github.com/bogdandragosaccesa/agents-podman-installers.git
cd agents-podman-installers/claude-code
./install-claude-code.sh
```

Then, inside any project directory:

```bash
cd ~/my-project
claude-box                      # interactive session
claude-box -p "explain this repo"   # one-shot
```

`claude-box` takes the same arguments as `claude`. It refuses to run from `$HOME` or `/`, because that would
mount your whole home directory into the container.

### Login

Either run `claude-box` and use `/login`, or generate a token with `claude setup-token` and pass it to the script:

```bash
CLAUDE_CODE_OAUTH_TOKEN='sk-ant-oat01-...' ./install-claude-code.sh
```

The token is stored in `~/.config/claude-box/claude-box.env` (mode 600) and passed to the container on every run.

## Persistent mode

By default every `claude-box` call starts a temporary container (`podman run --rm`) that disappears when you exit,
so there is nothing to see in Podman Desktop between sessions. With persistent mode one container stays running and
`claude-box` runs `podman exec` inside it:

```bash
CLAUDE_BOX_PERSISTENT=1 ./install-claude-code.sh                         # workspace: ~/claude-workspace
CLAUDE_BOX_PERSISTENT=1 CLAUDE_BOX_WORKSPACE=~/projects ./install-claude-code.sh
```

- The container runs as a systemd user service (`claude-box.service`, a Podman quadlet), restarts after crashes and
  starts at boot (`loginctl enable-linger`). Without systemd it falls back to `podman run --restart unless-stopped`,
  which does **not** survive a reboot (start it with `podman start claude-box`).
- **Only the workspace directory is mounted** (not whichever directory you are in), at the same path inside the
  container. Run `claude-box` from inside that directory or any subdirectory; elsewhere it refuses with a message.
- If the container is stopped, `claude-box` starts it first.
- Re-running the script keeps the mode and workspace, rebuilds the image, and restarts the container on the new image.
  Set `CLAUDE_BOX_PERSISTENT=0` to go back to temporary containers; that removes the service and the container.
- The script refuses to take over a container or service file it did not create.
- Changing the token (`CLAUDE_CODE_OAUTH_TOKEN`) also needs a re-run, because the container reads it at start.

## What the container can see

- The current directory, mounted read-write at the same path (persistent mode: the workspace directory instead).
- `~/.claude-box`, mounted as the container's home: login, settings and history. This is separate from any
  `~/.claude` of a host Claude Code install.
- `~/.gitconfig`, read-only.
- Nothing else: no SSH keys, no rest of `$HOME`. Files it creates in the workspace are owned by you.

## Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `CLAUDE_BOX_IMAGE` | `localhost/claude-code:latest` | Image name |
| `CLAUDE_BOX_STATE` | `~/.claude-box` | Persistent container home |
| `CLAUDE_BOX_BIN_DIR` | `~/.local/bin` | Where the command is created |
| `CLAUDE_BOX_CMD_NAME` | `claude-box` | Command name (default avoids replacing a host `claude`) |
| `CLAUDE_BOX_PERSISTENT` | keep existing mode, else `0` | `1`: one long-running container (systemd user service); `0`: temporary container per call |
| `CLAUDE_BOX_WORKSPACE` | `~/claude-workspace` | Persistent mode: the one directory mounted into the container |
| `CLAUDE_BOX_CONTAINER` | the command name | Persistent mode: container and service name |
| `CLAUDE_CODE_OAUTH_TOKEN` | unset | Token from `claude setup-token` |

## Uninstall

```bash
# Persistent mode only:
systemctl --user disable --now claude-box.service 2>/dev/null
rm -f ~/.config/containers/systemd/claude-box.container && systemctl --user daemon-reload
podman rm -f claude-box 2>/dev/null
# Always:
rm -f ~/.local/bin/claude-box ~/.config/claude-box/claude-box.env
podman rmi localhost/claude-code:latest
# Optional, deletes the container's login and history:
# rm -rf ~/.claude-box
```
