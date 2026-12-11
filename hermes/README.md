# Hermes Agent: rootless Podman installer

One script that runs the latest stable [Hermes Agent](https://hermes-agent.nousresearch.com/) in a
**rootless Podman container**, with its web interface, and adds a `hermes` command that talks to it.

`install-hermes.sh` will:

1. Install Podman if it is missing (`apt`, `dnf`, `pacman`, `zypper` or `apk`; needs `sudo` for this step only).
2. Pull `docker.io/nousresearch/hermes-agent:stable` and run it as a rootless container named `hermes`.
   It uses a systemd user service (Podman quadlet) that restarts automatically and starts at boot
   (`loginctl enable-linger`). If systemd user services are unavailable it falls back to
   `podman run --restart unless-stopped`, which restarts the container after a crash but does **not** start it
   again after a reboot (start it with `podman start hermes`, or enable `podman-restart.service` if you have systemd).
3. Turn on the web interface, protected by a generated username and password, bound to `127.0.0.1` only.
4. Optionally log Hermes in to Anthropic with a `claude setup-token` token.
5. Create a `hermes` command that runs the Hermes CLI inside the container.

It is safe to re-run: data, credentials and the container are reused.

## Requirements

- Linux, run as a normal user (not root).
- `openssl` and `curl`.
- `sudo`, only if Podman has to be installed.
- A subuid/subgid range for your user in `/etc/subuid` and `/etc/subgid` (the default on most distros).
  If missing: `sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER`.

## Usage

```bash
git clone https://github.com/bogdandragosaccesa/agents-podman-installers.git
cd agents-podman-installers/hermes
./install-hermes.sh
```

When it finishes it prints the web address, username and password:

```
  Web interface : http://localhost:9120
  Username      : admin
  Password      : <generated>   (stored in ~/.config/containers/hermes.env)
```

The web interface listens on `127.0.0.1` only and uses plain HTTP. To reach it from another machine,
use an SSH tunnel (`ssh -L 9120:localhost:9120 <host>`) or put an HTTPS reverse proxy in front.

### Log in to Anthropic with a Claude token

Generate a token with `claude setup-token`, then pass it to the script:

```bash
CLAUDE_CODE_OAUTH_TOKEN='sk-ant-oat01-...' ./install-hermes.sh
```

The token is stored in `~/.config/containers/hermes.env` (mode 600), Hermes' model provider is set to
`anthropic`, and any `ANTHROPIC_TOKEN` copy is removed so that only `CLAUDE_CODE_OAUTH_TOKEN` is used.
Without the variable, nothing Anthropic-related is changed; add a provider with `hermes setup` instead.

### The `hermes` command

`~/.local/bin/hermes` runs `podman exec` inside the container as its `hermes` user:

```bash
hermes setup                 # configure a model provider
hermes chat -q "hello"       # one-shot question
hermes gateway restart
hermes auth list
```

Make sure `~/.local/bin` is in your `PATH`. The container must be running.

## Configuration

Set these environment variables when running the script:

| Variable | Default | Meaning |
| --- | --- | --- |
| `HERMES_IMAGE` | `docker.io/nousresearch/hermes-agent:stable` | Image to run |
| `HERMES_CONTAINER` | `hermes` | Container (and service) name |
| `HERMES_DATA` | `~/.hermes` | Data directory, mounted at `/opt/data` |
| `HERMES_PORT` | `9120` | Host port for the web interface (`127.0.0.1`) |
| `HERMES_BIN_DIR` | `~/.local/bin` | Where the CLI wrapper is created |
| `HERMES_CMD_NAME` | `hermes` | Name of the CLI wrapper |
| `CLAUDE_CODE_OAUTH_TOKEN` | unset | Token from `claude setup-token` (see above) |

Using different `HERMES_CONTAINER`, `HERMES_DATA`, `HERMES_PORT` and `HERMES_CMD_NAME` values lets you run a
second, independent instance.

## Files it creates

| Path | Purpose |
| --- | --- |
| `~/.hermes/` | Hermes data: config, sessions, memory, skills |
| `~/.config/containers/hermes.env` | Web login and optional Claude token (mode 600) |
| `~/.config/containers/systemd/hermes.container` | systemd user service definition |
| `~/.config/containers/storage.conf` | Only written if rootless Podman fails to start with the distro storage config (Podman 6) |
| `~/.local/bin/hermes` | CLI wrapper |

## Managing it

```bash
systemctl --user status hermes.service
systemctl --user restart hermes.service
podman logs hermes
```

Update to the newest stable image:

```bash
podman pull docker.io/nousresearch/hermes-agent:stable
systemctl --user restart hermes.service
```

(Without systemd, re-run `./install-hermes.sh` instead.)

## Uninstall

```bash
systemctl --user disable --now hermes.service 2>/dev/null
rm -f ~/.config/containers/systemd/hermes.container ~/.config/containers/hermes.env ~/.local/bin/hermes
systemctl --user daemon-reload
podman rm -f hermes 2>/dev/null
# Optional, deletes all Hermes data and the image:
# rm -rf ~/.hermes && podman rmi docker.io/nousresearch/hermes-agent:stable
```

## Notes

- Podman installed from your distro's packages may be older than the latest upstream release.
- The container runs with `--userns keep-id`, so files in the data directory are owned by your user.
- The web password is also saved in `~/.hermes/config.yaml` as a hash, never in plain text.
