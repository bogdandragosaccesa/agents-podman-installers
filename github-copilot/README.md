# GitHub Copilot CLI: rootless Podman installer

`install-github-copilot.sh` builds a container image with the latest
[GitHub Copilot CLI](https://github.com/github/copilot-cli) (the standalone terminal agent, npm
`@github/copilot`, not the old `gh copilot` extension) and adds a host command that runs it in a
**rootless Podman container**, with your current directory mounted as the workspace.

It will:

1. Install Podman if it is missing (`apt`, `dnf`, `pacman`, `zypper` or `apk`; needs `sudo` for this step only).
2. Build `localhost/github-copilot:latest` (`node:22-bookworm-slim` plus `npm install -g @github/copilot`,
   plus `git`, `ripgrep`, `openssh-client`, `curl`, `jq`). Copilot CLI needs Node.js 22 or later.
3. Optionally store a personal access token so no login is needed.
4. Create the `copilot-box` command on the host.
5. Optionally (`COPILOT_BOX_PERSISTENT=1`) keep one container running as a systemd user service, so it stays
   visible in Podman Desktop. See [Persistent mode](#persistent-mode).

Re-run the script at any time to rebuild the image with the newest Copilot CLI release (auto-update is
disabled inside the container).

## Requirements

- Linux, run as a normal user (not root).
- `sudo`, only if Podman has to be installed.
- A subuid/subgid range for your user in `/etc/subuid` and `/etc/subgid` (the default on most distros).
  If missing: `sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER`.
- A GitHub account with a Copilot subscription.

## Usage

```bash
git clone https://github.com/bogdandragosaccesa/agents-podman-installers.git
cd agents-podman-installers/github-copilot
./install-github-copilot.sh
```

Then, inside any project directory:

```bash
cd ~/my-project
copilot-box                         # interactive session
copilot-box -p "explain this repo"  # one-shot
```

`copilot-box` takes the same arguments as `copilot`. It refuses to run from `$HOME` or `/`, because that
would mount your whole home directory into the container.

### Login

Either run `copilot-box login` (or `/login` inside a session) and use the device code flow: it prints a code and a
URL, which you open in a browser on any machine, so no browser is needed in the container. The credentials are
kept in `~/.copilot-box`.

Or create a fine-grained personal access token with the "Copilot Requests" permission and pass it to the script:

```bash
COPILOT_GITHUB_TOKEN='github_pat_...' ./install-github-copilot.sh
```

The token is stored in `~/.config/copilot-box/copilot-box.env` (mode 600) and passed to the container on every
run. Classic `ghp_` tokens are not supported by Copilot CLI. The script does not read your host `gh` login.

## Persistent mode

By default every `copilot-box` call starts a temporary container (`podman run --rm`) that disappears when you exit,
so there is nothing to see in Podman Desktop between sessions. With persistent mode one container stays running and
`copilot-box` runs `podman exec` inside it:

```bash
COPILOT_BOX_PERSISTENT=1 ./install-github-copilot.sh                         # workspace: ~/copilot-workspace
COPILOT_BOX_PERSISTENT=1 COPILOT_BOX_WORKSPACE=~/projects ./install-github-copilot.sh
```

- The container runs as a systemd user service (`copilot-box.service`, a Podman quadlet), restarts after crashes and
  starts at boot (`loginctl enable-linger`). Without systemd it falls back to `podman run --restart unless-stopped`,
  which does **not** survive a reboot (start it with `podman start copilot-box`).
- **Only the workspace directory is mounted** (not whichever directory you are in), at the same path inside the
  container. Run `copilot-box` from inside that directory or any subdirectory; elsewhere it refuses with a message.
- If the container is stopped, `copilot-box` starts it first.
- Re-running the script keeps the mode and workspace, rebuilds the image, and restarts the container on the new image.
  Set `COPILOT_BOX_PERSISTENT=0` to go back to temporary containers; that removes the service and the container.
- The script refuses to take over a container or service file it did not create.
- Changing the token (`COPILOT_GITHUB_TOKEN`) also needs a re-run, because the container reads it at start.
- `copilot-box login` works the same way (it runs inside the persistent container); credentials stay in `~/.copilot-box`.

## What the container can see

- The current directory, mounted read-write at the same path (persistent mode: the workspace directory instead).
- `~/.copilot-box`, mounted as the container's home: login, config and history. This is separate from any
  `~/.copilot` of a host Copilot CLI install.
- `~/.gitconfig`, read-only.
- Nothing else: no SSH keys, no rest of `$HOME`. Files it creates in the workspace are owned by you.

## Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `COPILOT_BOX_IMAGE` | `localhost/github-copilot:latest` | Image name |
| `COPILOT_BOX_STATE` | `~/.copilot-box` | Persistent container home |
| `COPILOT_BOX_BIN_DIR` | `~/.local/bin` | Where the command is created |
| `COPILOT_BOX_CMD_NAME` | `copilot-box` | Command name (default avoids replacing a host `copilot`) |
| `COPILOT_BOX_PERSISTENT` | keep existing mode, else `0` | `1`: one long-running container (systemd user service); `0`: temporary container per call |
| `COPILOT_BOX_WORKSPACE` | `~/copilot-workspace` | Persistent mode: the one directory mounted into the container |
| `COPILOT_BOX_CONTAINER` | the command name | Persistent mode: container and service name |
| `COPILOT_GITHUB_TOKEN` | unset | Fine-grained PAT with "Copilot Requests" permission |

## Uninstall

```bash
# Persistent mode only:
systemctl --user disable --now copilot-box.service 2>/dev/null
rm -f ~/.config/containers/systemd/copilot-box.container && systemctl --user daemon-reload
podman rm -f copilot-box 2>/dev/null
# Always:
rm -f ~/.local/bin/copilot-box ~/.config/copilot-box/copilot-box.env
podman rmi localhost/github-copilot:latest
# Optional, deletes the container's login and history:
# rm -rf ~/.copilot-box
```
