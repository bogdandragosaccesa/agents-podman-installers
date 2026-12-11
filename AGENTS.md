# AGENTS.md

Instructions for AI coding agents working in this repository. There are two jobs you may be asked to do:

1. **[Install an agent for the user](#installing-an-agent-for-the-user)**: the most common request.
2. **[Change this repository](#changing-this-repository)**: fix a script or add a new agent.

Each top-level folder installs one agent into a **rootless Podman container** and creates a host command to run it.
Every folder has its own `README.md` with full details; read it before running the script.

## Agents

| Agent | Folder / script | Host command | Optional credential (env var) | Kind |
| --- | --- | --- | --- | --- |
| Hermes Agent | `hermes/install-hermes.sh` | `hermes` | `CLAUDE_CODE_OAUTH_TOKEN` | Service + web UI |
| Claude Code | `claude-code/install-claude-code.sh` | `claude-box` | `CLAUDE_CODE_OAUTH_TOKEN` | CLI, mounts current dir; optional persistent container (`CLAUDE_BOX_PERSISTENT=1`) |
| OpenAI Codex CLI | `codex/install-codex.sh` | `codex-box` | `OPENAI_API_KEY` | CLI, mounts current dir; optional persistent container (`CODEX_BOX_PERSISTENT=1`) |
| GitHub Copilot CLI | `github-copilot/install-github-copilot.sh` | `copilot-box` | `COPILOT_GITHUB_TOKEN` | CLI, mounts current dir; optional persistent container (`COPILOT_BOX_PERSISTENT=1`) |
| Google Antigravity CLI | `google-antigravity/install-google-antigravity.sh` | `agy-box` | `GEMINI_API_KEY` | CLI, mounts current dir; optional persistent container (`AGY_BOX_PERSISTENT=1`) |
| OpenClaw | `openclaw/install-openclaw.sh` | `openclaw-box` | `ANTHROPIC_API_KEY` or `OPENAI_API_KEY` | Service + Control UI |

**Persistent mode (the four CLI installers).** By default a CLI agent runs in a temporary container per command, which is
not visible in Podman Desktop between sessions. `<PREFIX>_PERSISTENT=1` (`CLAUDE_BOX_`, `CODEX_BOX_`, `COPILOT_BOX_`, `AGY_BOX_`)
instead keeps one container running as a systemd user service and the host command runs `podman exec` in it. Only the directory
`<PREFIX>_WORKSPACE` (default `~/<agent>-workspace`) is mounted, and the command must be run from inside it. Re-runs keep the mode;
`<PREFIX>_PERSISTENT=0` switches back. Ask the user which mode they want; do not enable it unprompted.

Every script is also configurable through `*_BOX_*` (or `HERMES_*`) environment variables for the image, state/data
directory, port, command name and bin directory. They are listed at the top of each script and in each README.

## Installing an agent for the user

### Before you run anything

- **Confirm which agents the user wants.** Do not install all of them unprompted. "Install everything" means all six rows above.
- **Run as the normal user, never as root and never with `sudo ./install-*.sh`.** The scripts refuse to run as root.
  `sudo` is used only inside the scripts, only to install Podman, and only if Podman is missing. If that needs a
  password you cannot type, stop and ask the user to install Podman themselves (`apt install podman uidmap`, `dnf install podman`, ...)
  or to run the script in their own terminal.
- **Read the folder's `README.md` and skim the script.** The scripts download and run vendor installers
  (`claude.ai/install.sh`, `antigravity.google/cli/install.sh`, GitHub releases, npm) inside the image build, and pull images from
  public registries. Tell the user that, if they have not already approved network downloads.
- **Check for existing installs and collisions** before you start:
  - `podman ps -a` and `ls ~/.config/containers/systemd/`: an existing container or quadlet with the same name
    (`hermes`, `openclaw`), or something already listening on the default ports (Hermes `9120`; OpenClaw `18789` and `18790`).
  - `command -v <host command>`: the scripts refuse to overwrite a file in `~/.local/bin` that they did not create.
  - OpenClaw's script stops with a message if its defaults collide with anything it didn't create. Then pick a different
    `OPENCLAW_BOX_CONTAINER`, `OPENCLAW_BOX_DATA` and `OPENCLAW_BOX_PORT` (and `OPENCLAW_BOX_BRIDGE_PORT`), or ask the user.
  - Never stop, remove or modify a container, quadlet or data directory you did not create in this task.

### Credentials

- **Never invent, guess or reuse credentials.** If the user wants an agent pre-logged-in, ask them for the token or key,
  or let them log in afterwards (each README explains the login flow). Without credentials the install still succeeds;
  the agent will say it needs to log in.
- Pass secrets only as environment variables for that one command, for example
  `CLAUDE_CODE_OAUTH_TOKEN="$TOKEN" ./install-claude-code.sh`. The script stores it in a mode-600 file under `~/.config/`.
  Do not write secrets into files in this repo, into commit messages, or into your summary. Never print the token back.
- Do not copy credentials from one tool to another (for example from `gh`, `~/.claude`, `~/.codex`, or another agent's `.env`).
- Scripts that generate credentials (Hermes web login, OpenClaw gateway token) print them once at the end. **Relay these
  to the user**; they are needed to sign in, and the user cannot get them from your transcript later.

### Running it

```bash
cd <folder>
./install-<agent>.sh             # add credential / override variables in front if needed
```

- The scripts are non-interactive and **idempotent**: re-running updates to the newest release and keeps data and credentials.
  Re-run to update; do not delete things first.
- Builds and pulls take from about 20 seconds to a few minutes. Use a generous command timeout (at least 10 minutes) and
  do not kill a script that is still printing progress.
- If a script fails, read the error, fix the cause (missing `uidmap`, no subuid range, port in use, no network) and re-run.
  Do not edit a script just to get past a check. The checks exist to protect existing containers and data.
  If the cause is a bug in the script, see [Changing this repository](#changing-this-repository).

### Verify, then report

Do not claim success from the script's last line alone. Check:

| Kind | Verification |
| --- | --- |
| CLI agents | `<command> --version` from any project directory (not `$HOME`; in persistent mode, from inside the workspace) prints a version. Without credentials, running the agent should ask for login; that is expected. |
| Hermes | `systemctl --user is-active hermes.service`, `curl -s -o /dev/null -w '%{http_code}' http://localhost:9120/login` returns `200`, and `hermes --version` works. |
| OpenClaw | `systemctl --user is-active <container>.service` (or `podman ps`), `curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:<port>/readyz` returns `200`, and `openclaw-box --version` works. |

Then tell the user, per agent: the version installed, the host command name, the URL and credentials (service agents),
whether it is logged in or what they must do next, and where state lives. Mention that the CLI wrappers
(`*-box`) intentionally use their own state directory and do not share logins with any host install of the same tool.
Say plainly what you did not verify (for example: no real login, because no credentials were provided).

### Facts that save you time

- The CLI wrappers mount **the current directory** into the container and refuse to run from `$HOME` or `/`. Run them from a project directory.
- Files the containers create are owned by the user (`--userns=keep-id`).
- Service agents bind to `127.0.0.1` only. For remote access, use an SSH tunnel or an HTTPS reverse proxy, not a wider bind.
- The Hermes and OpenClaw services restart automatically and start at boot (`loginctl enable-linger`).
  This holds for the systemd (quadlet) path. In the no-systemd `podman run --restart unless-stopped` fallback the container is only restarted after crashes, not after a reboot, and the script prints a note saying so. Tell the user.
  The four CLI installers have no background service by default: each command starts a temporary container. With `<PREFIX>_PERSISTENT=1`
  they keep one container running as a systemd user service (visible in Podman Desktop); the no-systemd fallback has the same reboot caveat.
- Podman 6 may need a per-user `~/.config/containers/storage.conf`; the scripts create it when needed.
- `~/.local/bin` must be in `PATH` for the host commands; the scripts print a note if it is not.
- Uninstall steps are in each folder's README. Do not delete a data directory (for example `~/.hermes`, `~/.openclaw`, `~/.*-box`) without asking.

## Changing this repository

### Conventions every installer follows

- Bash, `set -euo pipefail`, header comment that documents every environment variable, refuses to run as root.
- Installs Podman only if missing (same package-manager function in every script), checks subuid/subgid, and writes the
  per-user `storage.conf` only if rootless Podman otherwise fails.
- Idempotent and re-runnable; re-running updates to the latest release (image builds use a `CACHEBUST` build argument).
- The host command goes in `~/.local/bin`, carries a `# managed by install-<agent>.sh` marker, and the script refuses to
  overwrite a file without that marker. Command names must not clash with the vendor's own binary (hence the `-box` suffix).
- CLI agents: own state directory used as the container `HOME`, `--userns=keep-id`, `--security-opt label=disable`,
  `--security-opt no-new-privileges`, refuse to mount `$HOME` or `/`, `~/.gitconfig` mounted read-only via `GIT_CONFIG_GLOBAL`.
- Service agents: systemd user service (Podman quadlet) with a `podman run --restart unless-stopped` fallback, ports published on `127.0.0.1` only.
- Credentials: optional environment variable, stored mode 600 under `~/.config/`, never printed, never committed.
- A final summary printed by the script (version, command, state location, login status, update command).
- Each folder has an `install-<agent>.sh` and a `README.md` (what it does, requirements, usage, login, what the container can see,
  configuration table, uninstall). The root `README.md` table lists every agent.

### Before you commit

- `bash -n <script>` and ShellCheck must be clean:
  `podman run --rm -v "$PWD:/mnt:ro" docker.io/koalaman/shellcheck:stable /mnt/<folder>/<script>`.
- **Test with isolated names**: override image, state/data directory, command name, bin directory, container name and port
  with values under `/tmp` or clearly named `*-test`, so a test can never touch real installs. Do not override
  `XDG_CONFIG_HOME` (it breaks Podman's config lookup). Clean up everything the test created: containers, quadlet and env files,
  images, temp directories.
- Test what you can actually run (build, `--version`, workspace mount, refusals) and say what you could not test.
  Do not claim a login or model call works without real credentials.
- Never test against, restart or modify the user's real containers or data directories.
- Update the folder's `README.md` and the table in the root `README.md` (and the table above) when behaviour, variables or agents change.
- This repository is **public**. Never commit tokens, keys, passwords, hostnames or personal paths beyond `~`.
- Commit only files you changed, with a clear message. Do not push or rewrite history unless the user asks.

### Adding an agent

1. Research the official, current install method and the version endpoint; prefer the vendor's release artifact. If the product
   cannot be installed faithfully in a container (for example it is GUI-only), say so rather than faking it.
2. Create `<agent>/install-<agent>.sh` and `<agent>/README.md` following the conventions above, using the closest existing folder
   as the template (`claude-code/` for CLIs, `hermes/` or `openclaw/` for services).
3. Add the agent to the root `README.md` and to the table in this file.
