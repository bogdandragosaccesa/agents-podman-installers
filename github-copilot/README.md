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

## What the container can see

- The current directory, mounted read-write at the same path.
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
| `COPILOT_GITHUB_TOKEN` | unset | Fine-grained PAT with "Copilot Requests" permission |

## Uninstall

```bash
rm -f ~/.local/bin/copilot-box ~/.config/copilot-box/copilot-box.env
podman rmi localhost/github-copilot:latest
# Optional, deletes the container's login and history:
# rm -rf ~/.copilot-box
```
