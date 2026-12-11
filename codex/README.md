# OpenAI Codex CLI: rootless Podman installer

`install-codex.sh` builds a container image with the latest
[OpenAI Codex CLI](https://github.com/openai/codex) and adds a host command that runs it in a **rootless
Podman container**, with your current directory mounted as the workspace.

It will:

1. Install Podman if it is missing (`apt`, `dnf`, `pacman`, `zypper` or `apk`; needs `sudo` for this step only).
2. Build `localhost/codex:latest` (Debian slim plus the official Codex GitHub release binary and its
   bubblewrap helper, for `amd64` or `arm64`, plus `git`, `ripgrep`, `openssh-client`, `curl`, `jq`).
3. Optionally store an `OPENAI_API_KEY` so no login is needed.
4. Create the `codex-box` command on the host.

Re-run the script at any time to rebuild the image with the newest Codex release.

## Requirements

- Linux, run as a normal user (not root).
- `sudo`, only if Podman has to be installed.
- A subuid/subgid range for your user in `/etc/subuid` and `/etc/subgid` (the default on most distros).
  If missing: `sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER`.

## Usage

```bash
git clone https://github.com/bogdandragosaccesa/agents-podman-installers.git
cd agents-podman-installers/codex
./install-codex.sh
```

Then, inside any project directory:

```bash
cd ~/my-project
codex-box                            # interactive session
codex-box exec "explain this repo"   # one-shot, non-interactive
```

`codex-box` takes the same arguments as `codex`. It refuses to run from `$HOME` or `/`, because that would
mount your whole home directory into the container.

### Login

Either sign in with your ChatGPT account using the device-code flow, which needs no port publishing:

```bash
codex-box login --device-auth
```

(Open the printed URL in any browser, on any machine, and enter the code. The plain `codex-box login`
browser flow listens on `localhost` inside the container, which your browser cannot reach, so it does not
work here.) Or use an API key:

```bash
OPENAI_API_KEY='sk-...' ./install-codex.sh
```

The key is stored in `~/.config/codex-box/codex-box.env` (mode 600), passed to the container on every run as
`OPENAI_API_KEY` and `CODEX_API_KEY` (used by `codex exec`), and also saved with `codex login --with-api-key`
into the state directory, because interactive Codex ignores `OPENAI_API_KEY` from the environment.
`codex-box login status` shows the current login.

## What the container can see

- The current directory, mounted read-write at the same path.
- `~/.codex-box`, mounted as the container's home: login, `~/.codex/config.toml`, sessions and history. This is
  separate from any `~/.codex` of a host Codex install.
- `~/.gitconfig`, read-only.
- Nothing else: no SSH keys, no rest of `$HOME`. Files it creates in the workspace are owned by you.

Codex's own command sandbox (bubblewrap) is included and works inside the container. The container is already
an isolation boundary, so if you prefer, `codex-box --dangerously-bypass-approvals-and-sandbox` only bypasses
Codex's checks, not the container's limits.

## Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `CODEX_BOX_IMAGE` | `localhost/codex:latest` | Image name |
| `CODEX_BOX_STATE` | `~/.codex-box` | Persistent container home |
| `CODEX_BOX_BIN_DIR` | `~/.local/bin` | Where the command is created |
| `CODEX_BOX_CMD_NAME` | `codex-box` | Command name (default avoids replacing a host `codex`) |
| `OPENAI_API_KEY` | unset | OpenAI API key to store |

## Uninstall

```bash
rm -f ~/.local/bin/codex-box ~/.config/codex-box/codex-box.env
podman rmi localhost/codex:latest
# Optional, deletes the container's login and history:
# rm -rf ~/.codex-box
```
