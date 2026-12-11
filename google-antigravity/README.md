# Google Antigravity CLI: rootless Podman installer

`install-google-antigravity.sh` builds a container image with the latest
[Google Antigravity CLI](https://antigravity.google/product/antigravity-cli/) (`agy`) and adds a host
command that runs it in a **rootless Podman container**, with your current directory mounted as the workspace.

It will:

1. Install Podman if it is missing (`apt`, `dnf`, `pacman`, `zypper` or `apk`; needs `sudo` for this step only).
2. Build `localhost/google-antigravity:latest` (Debian slim plus the Antigravity CLI from Google's official
   installer, `https://antigravity.google/cli/install.sh`, which verifies the release's SHA-512, plus `git`,
   `ripgrep`, `openssh-client`, `curl`, `jq`).
3. Optionally store a Gemini API key so no Google login is needed.
4. Create the `agy-box` command on the host.
5. Optionally (`AGY_BOX_PERSISTENT=1`) keep one container running as a systemd user service, so it stays
   visible in Podman Desktop. See [Persistent mode](#persistent-mode).

Re-run the script at any time to rebuild the image with the newest release. The CLI's background self-updater
is inert inside the container (the install directory is read-only for the container user, and the CLI logs
that it skips the update), so updates come only from re-running the script.

## What is (and is not) covered

Antigravity ships in several forms (see [antigravity.google/download](https://antigravity.google/download/)):
the **Antigravity CLI** (`agy`, a terminal agent), the **Antigravity App** (desktop app, Linux tarball), the
standalone **Antigravity IDE** (Linux tarball), IDE extensions and a Python SDK. This installer containerises
only the **CLI**, the form that works on a project directory from a terminal, like the other agents in this
repository. The desktop App and the IDE are GUI applications that would need display, GPU and browser
passthrough; they are not installed by this script.

## Requirements

- Linux (x86_64 or arm64), run as a normal user (not root).
- `sudo`, only if Podman has to be installed.
- A subuid/subgid range for your user in `/etc/subuid` and `/etc/subgid` (the default on most distros).
  If missing: `sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER`.

## Usage

```bash
git clone https://github.com/bogdandragosaccesa/agents-podman-installers.git
cd agents-podman-installers/google-antigravity
./install-google-antigravity.sh
```

Then, inside any project directory:

```bash
cd ~/my-project
agy-box                          # interactive session
agy-box -p "explain this repo"   # one-shot (headless)
agy-box --version
```

`agy-box` takes the same arguments as `agy`. It refuses to run from `$HOME` or `/`, because that would mount
your whole home directory into the container.

### Login

Run `agy-box` and choose **Google OAuth** (personal Google account) or **Use a Google Cloud project**
(Gemini Enterprise / pay as you go). Inside the container there is no browser or display, so the CLI falls
back to a manual flow:

1. The CLI prints an `https://accounts.google.com/...` URL. Open it in your normal browser on the host.
2. Sign in. Per Google's docs, the browser then shows an authorization code (the OAuth redirect points at
   `antigravity.google`, not at a local port).
3. Paste that code (or the full callback URL) at the `authorization code` prompt in the terminal.

The container has no desktop keyring, so the CLI should use its file-based OAuth credential store (Google's
changelog describes one for when the OS keyring is unavailable), which lives in the state directory
(`~/.agy-box`) and persists across runs. This was not verified end to end, because it needs a real
login. `/logout` clears the credentials.

Alternatively, use a Gemini API key from [Google AI Studio](https://aistudio.google.com/app/api-keys)
instead of an account:

```bash
GEMINI_API_KEY='...' ./install-google-antigravity.sh
```

The key is stored in `~/.config/agy-box/agy-box.env` (mode 600) and passed to the container on every run, and
the script sets `"modelProvider": "gemini"` in the CLI settings (`~/.agy-box/.gemini/antigravity-cli/settings.json`),
which the CLI requires for the key to take effect. To go back to account login, delete the env file and remove
`modelProvider` from that settings file (the CLI refuses to start if `modelProvider` is `gemini` but the key
is missing).

## Persistent mode

By default every `agy-box` call starts a temporary container (`podman run --rm`) that disappears when you exit,
so there is nothing to see in Podman Desktop between sessions. With persistent mode one container stays running and
`agy-box` runs `podman exec` inside it:

```bash
AGY_BOX_PERSISTENT=1 ./install-google-antigravity.sh                       # workspace: ~/agy-workspace
AGY_BOX_PERSISTENT=1 AGY_BOX_WORKSPACE=~/projects ./install-google-antigravity.sh
```

- The container runs as a systemd user service (`agy-box.service`, a Podman quadlet), restarts after crashes and
  starts at boot (`loginctl enable-linger`). Without systemd it falls back to `podman run --restart unless-stopped`,
  which does **not** survive a reboot (start it with `podman start agy-box`).
- **Only the workspace directory is mounted** (not whichever directory you are in), at the same path inside the
  container. Run `agy-box` from inside that directory or any subdirectory; elsewhere it refuses with a message.
- If the container is stopped, `agy-box` starts it first.
- Re-running the script keeps the mode and workspace, rebuilds the image, and restarts the container on the new image.
  Set `AGY_BOX_PERSISTENT=0` to go back to temporary containers; that removes the service and the container.
- The script refuses to take over a container or service file it did not create.
- Changing the Gemini API key (`GEMINI_API_KEY`) also needs a re-run, because the container reads it at start.
- The interactive login works the same through `podman exec -it`: the CLI prints the URL and waits for the pasted code.

## What the container can see

- The current directory, mounted read-write at the same path (persistent mode: the workspace directory instead).
- `~/.agy-box`, mounted as the container's home: login, settings (`~/.gemini/antigravity-cli/`) and
  conversations. This is separate from any `~/.gemini` of a host Antigravity install.
- `~/.gitconfig`, read-only.
- Nothing else: no SSH keys, no rest of `$HOME`. Files it creates in the workspace are owned by you.
- Outbound network access (the agent talks to Google's APIs). The container runs with `no-new-privileges`.

## Limitations

- The CLI's own terminal sandbox (`--sandbox`, `auto` mode) uses kernel namespaces/Landlock; whether it can
  start inside a rootless container was not verified. The container itself is the isolation boundary.
- The desktop notification setting, clipboard image paste and `agy remote-control` need host integration
  the container does not have; they were not tested.
- Only the workspace directory is visible: `--add-dir` paths outside it do not exist in the container.

## Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `AGY_BOX_IMAGE` | `localhost/google-antigravity:latest` | Image name |
| `AGY_BOX_STATE` | `~/.agy-box` | Persistent container home |
| `AGY_BOX_BIN_DIR` | `~/.local/bin` | Where the command is created |
| `AGY_BOX_CMD_NAME` | `agy-box` | Command name (default avoids replacing a host `agy`) |
| `AGY_BOX_PERSISTENT` | keep existing mode, else `0` | `1`: one long-running container (systemd user service); `0`: temporary container per call |
| `AGY_BOX_WORKSPACE` | `~/agy-workspace` | Persistent mode: the one directory mounted into the container |
| `AGY_BOX_CONTAINER` | the command name | Persistent mode: container and service name |
| `GEMINI_API_KEY` | unset | Gemini API key, stored and enabled as the model provider |

## Uninstall

```bash
# Persistent mode only:
systemctl --user disable --now agy-box.service 2>/dev/null
rm -f ~/.config/containers/systemd/agy-box.container && systemctl --user daemon-reload
podman rm -f agy-box 2>/dev/null
# Always:
rm -f ~/.local/bin/agy-box ~/.config/agy-box/agy-box.env
podman rmi localhost/google-antigravity:latest
# Optional, deletes the container's login and conversations:
# rm -rf ~/.agy-box
```

## Sources

- Download page (CLI v1.5.x, standalone IDE, App): <https://antigravity.google/download/>
- CLI install script and release manifest: <https://antigravity.google/cli/install.sh>
- Authentication (browser, SSH/manual code flow, Gemini API key, keyring): <https://antigravity.google/docs/install/>
- CLI settings: <https://antigravity.google/docs/cli/using/>
