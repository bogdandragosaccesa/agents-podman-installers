# OpenClaw: rootless Podman installer

One script that runs the latest stable [OpenClaw](https://openclaw.ai/) gateway in a **rootless Podman
container**, with its Control UI, and adds an `openclaw-box` command that talks to it.

`install-openclaw.sh` will:

1. Install Podman if it is missing (`apt`, `dnf`, `pacman`, `zypper` or `apk`; needs `sudo` for this step only).
2. Pull the official image `ghcr.io/openclaw/openclaw:latest` (the newest stable release) and run it as a
   rootless container named `openclaw`. It uses a systemd user service (Podman quadlet) that restarts
   automatically and starts at boot (`loginctl enable-linger`). If systemd user services are unavailable it
   falls back to `podman run --restart unless-stopped`, which restarts the container after a crash but does **not**
   start it again after a reboot (start it with `podman start openclaw`, or enable `podman-restart.service` if you have systemd).
3. Generate a gateway token (stored mode 600) and run OpenClaw's non-interactive onboarding: local mode,
   token auth, gateway bound inside the container and published on `127.0.0.1` only.
4. Optionally store an Anthropic or OpenAI API key and select it as the model provider.
5. Wait until the gateway reports it is started, then print the Control UI address and the token.
6. Create an `openclaw-box` command that runs the OpenClaw CLI inside the container.

It is safe to re-run: data, token and credentials are reused. Re-running also pulls the image again and
recreates the container, which is how you update.

It will **not** touch anything it did not create. If a container named `openclaw` already exists (for example
an OpenClaw you set up by hand), if the ports are in use, if another container already mounts the data
directory, or if a service file, env file or command of that name exists and is not its own, it stops with a
message before changing anything. Use the overrides below to install a separate instance next to it.

## Requirements

- Linux, run as a normal user (not root).
- `openssl` and `curl`.
- `sudo`, only if Podman has to be installed.
- A subuid/subgid range for your user in `/etc/subuid` and `/etc/subgid` (the default on most distros).
  If missing: `sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER`.

## Usage

```bash
git clone https://github.com/bogdandragosaccesa/agents-podman-installers.git
cd agents-podman-installers/openclaw
./install-openclaw.sh
```

When it finishes it prints the Control UI address and the gateway token:

```
  Control UI    : http://127.0.0.1:18789/
  Gateway token : <generated>   (paste it into the Control UI settings; stored in ~/.config/containers/openclaw.env)
```

Open the address, paste the token into **Gateway secret** and click **Connect**. The Control UI listens on
`127.0.0.1` only and uses plain HTTP. To reach it from another machine use an SSH tunnel
(`ssh -L 18789:127.0.0.1:18789 <host>`) or Tailscale Serve, not a public port: the Control UI is an admin surface.

OpenClaw does not put the shared token in a URL. `openclaw-box dashboard --json` prints a single-use pairing
link (`browserUrl`, valid ten minutes; treat it as a credential). It names the container's internal port
`18789`: replace it with your host port if you changed `OPENCLAW_BOX_PORT`.

### Model provider

Without a key the gateway runs but the chat shows "Set up a model". Either pass a key to the script:

```bash
ANTHROPIC_API_KEY='sk-ant-api03-...' ./install-openclaw.sh      # or OPENAI_API_KEY=...
```

or configure a provider afterwards (OAuth/subscription logins included):

```bash
openclaw-box configure
```

The key is stored in `~/.config/containers/openclaw.env` (mode 600), passed to the container as an environment
variable, and referenced (not copied) from OpenClaw's config. On the first install it also selects that provider
during onboarding (Anthropic wins if both are set). On a later run it is only stored; use `openclaw-box configure`
to switch the provider of an existing setup.

### The `openclaw-box` command

`~/.local/bin/openclaw-box` runs `podman exec` inside the container, so it is the real `openclaw` CLI:

```bash
openclaw-box doctor
openclaw-box gateway status --deep
openclaw-box channels login                 # WhatsApp QR login
openclaw-box channels add --channel telegram --token "<bot-token>"
openclaw-box configure
```

Run config-changing commands through `openclaw-box` (or `podman exec`), not in a separate one-off container:
the running gateway only accepts config writes from inside its own container. `openclaw-box update` does not
work by design; update by re-running the script. Make sure `~/.local/bin` is in your `PATH`. The container must
be running.

## What the container can see

- The data directory (`~/.openclaw`) mounted at `/home/node/.openclaw`: config, credentials, sessions, workspace.
- Its own filesystem and network. Nothing else from your home directory. The container runs as your user
  (`--userns=keep-id`), so files in the data directory are owned by you.
- Published ports on `127.0.0.1` only: the Control UI/gateway (default `18789`) and the node bridge (default `18790`).
- OpenClaw's agent has broad tool access (shell, files, web) **inside the container**. Only add what it should
  be able to reach, for example by mounting extra directories into the container yourself.
- Services on your host's loopback (a local Ollama, for instance) are **not** reachable by default. Set
  `OPENCLAW_BOX_HOST_LOOPBACK=1` to make them available at `169.254.1.2` (use
  `http://169.254.1.2:11434` as the provider URL); that lets the container talk to anything bound to `127.0.0.1`
  on the host.
- The container's network is based on one host interface. By default the script pins it to the interface of the
  host's default route (`OPENCLAW_BOX_NET_IFACE=auto`). Left to choose on its own, pasta can pick a bridge with no
  default route (a multipass or libvirt bridge, for example); the gateway then has no DNS and cannot reach the
  model provider, and traffic from the host's published ports arrives from that bridge's address.

## Configuration

Set these environment variables when running the script:

| Variable | Default | Meaning |
| --- | --- | --- |
| `OPENCLAW_BOX_IMAGE` | `ghcr.io/openclaw/openclaw:latest` | Image to run. `:latest` is the newest stable release; `:latest-browser` adds Chromium for the Control UI browser panel; a version such as `:2026.12.8` pins a release. |
| `OPENCLAW_BOX_CONTAINER` | `openclaw` | Container (and service) name |
| `OPENCLAW_BOX_DATA` | `~/.openclaw` | Data directory, mounted at `/home/node/.openclaw` |
| `OPENCLAW_BOX_PORT` | `18789` | Host port for the Control UI/gateway (`127.0.0.1`) |
| `OPENCLAW_BOX_BRIDGE_PORT` | `18790` | Host port for the node bridge (`127.0.0.1`) |
| `OPENCLAW_BOX_BIN_DIR` | `~/.local/bin` | Where the CLI wrapper is created |
| `OPENCLAW_BOX_CMD_NAME` | `openclaw-box` | Name of the CLI wrapper (default avoids replacing a host `openclaw`) |
| `OPENCLAW_BOX_HOST_LOOPBACK` | `0` | `1` lets the container reach host `127.0.0.1` services at `169.254.1.2` |
| `OPENCLAW_BOX_NET_IFACE` | `auto` | Host interface the container's network (pasta) is based on. `auto` uses the interface of the IPv4 default route, `none` lets pasta choose, any other value names the interface |
| `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` | unset | Provider key to store (see above) |

Using different `OPENCLAW_BOX_CONTAINER`, `OPENCLAW_BOX_DATA`, `OPENCLAW_BOX_PORT`, `OPENCLAW_BOX_BRIDGE_PORT` and
`OPENCLAW_BOX_CMD_NAME` values runs a second, independent instance. Use the same values on every later run of the
script for that instance. The Control UI only accepts the origins listed in `gateway.controlUi.allowedOrigins`;
the script adds `http://127.0.0.1:<port>` and `http://localhost:<port>` and keeps any you added yourself.

## Files it creates

| Path | Purpose |
| --- | --- |
| `~/.openclaw/` | OpenClaw data: config, credentials, sessions, workspace |
| `~/.config/containers/openclaw.env` | Gateway token and optional API keys (mode 600) |
| `~/.config/containers/systemd/openclaw.container` | systemd user service definition |
| `~/.config/containers/storage.conf` | Only written if rootless Podman fails to start with the distro storage config (Podman 6) |
| `~/.local/bin/openclaw-box` | CLI wrapper |

## Managing it

```bash
systemctl --user status openclaw.service
systemctl --user restart openclaw.service
journalctl --user -u openclaw.service -f
podman logs openclaw
```

Update to the newest stable release: re-run `./install-openclaw.sh` (with the same overrides, if any). It pulls
the image, stops the old container, recreates it on the same data and waits until the new gateway is up. State
is migrated in place on first start; back up the data directory first if you may want to roll back.

## Uninstall

```bash
systemctl --user disable --now openclaw.service 2>/dev/null
rm -f ~/.config/containers/systemd/openclaw.container ~/.config/containers/openclaw.env ~/.local/bin/openclaw-box
systemctl --user daemon-reload
podman rm -f openclaw 2>/dev/null
# Optional, deletes all OpenClaw data and the image:
# rm -rf ~/.openclaw && podman rmi ghcr.io/openclaw/openclaw:latest
```

## Notes

- Podman installed from your distro's packages may be older than the latest upstream release.
- Only one gateway may use a data directory at a time.
- There is no `stable` tag: per the OpenClaw docs, `:latest` moves with each stable release (not with prereleases).
- This is OpenClaw's gateway container, the same image its own Podman and Docker guides use. It is not a
  sandbox for the agents' tools; see OpenClaw's sandboxing documentation for that.
