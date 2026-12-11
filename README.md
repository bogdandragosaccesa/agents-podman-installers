# agents-podman-installers

Scripts that install AI coding agents into **rootless Podman containers**, each with a host command that
runs the agent inside its container. Every agent has its own folder with an installer script and a README.

| Agent | Folder | Host command | Runs as |
| --- | --- | --- | --- |
| [Hermes Agent](hermes/) | `hermes/` | `hermes` | Long-running service with a web interface |
| [Claude Code](claude-code/) | `claude-code/` | `claude-box` | Per-invocation container, current directory mounted |

Every installer installs Podman if it is missing, is safe to re-run, and needs no root except for installing Podman.

## Usage

```bash
git clone https://github.com/bogdandragosaccesa/agents-podman-installers.git
cd agents-podman-installers/<agent>
./install-<agent>.sh
```

See each folder's README for options and details.

## Adding an agent

Create `<agent>/install-<agent>.sh` and `<agent>/README.md`, then add a row to the table above.
