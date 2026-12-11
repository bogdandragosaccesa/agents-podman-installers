#!/usr/bin/env bash
# Installs Podman (if missing), builds a rootless container image with the latest
# Claude Code, and creates a host command that runs Claude Code inside it, with the
# current directory mounted as the workspace.
#
# Re-run this script at any time to rebuild the image with the newest Claude Code.
#
# Overrides (environment variables):
#   CLAUDE_BOX_IMAGE     image name              (default localhost/claude-code:latest)
#   CLAUDE_BOX_STATE     persistent home for the container: login, settings, history
#                        (default ~/.claude-box; kept separate from any host ~/.claude)
#   CLAUDE_BOX_BIN_DIR   where the host command goes   (default ~/.local/bin)
#   CLAUDE_BOX_CMD_NAME  host command name       (default claude-box)
#   CLAUDE_CODE_OAUTH_TOKEN
#                        optional; the token printed by `claude setup-token`. When set it is
#                        stored (mode 600) and passed to the container, so no login is needed.
set -euo pipefail

IMAGE="${CLAUDE_BOX_IMAGE:-localhost/claude-code:latest}"
STATE="${CLAUDE_BOX_STATE:-$HOME/.claude-box}"
BIN_DIR="${CLAUDE_BOX_BIN_DIR:-$HOME/.local/bin}"
CMD_NAME="${CLAUDE_BOX_CMD_NAME:-claude-box}"
CLAUDE_TOKEN="${CLAUDE_CODE_OAUTH_TOKEN:-}"

CONF_DIR="$HOME/.config/containers"
ENV_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/claude-box/$CMD_NAME.env"
WRAPPER="$BIN_DIR/$CMD_NAME"
WRAPPER_MARK="# managed by install-claude-code.sh"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
USER="${USER:-$(id -un)}"
[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not root (the container is rootless)"
[ "$(uname -s)" = Linux ] || die "Linux only"

SUDO=""
need_sudo() {
  if [ -z "$SUDO" ]; then
    command -v sudo >/dev/null || die "sudo is required to install packages; install podman manually and re-run"
    SUDO=sudo
  fi
}

# --------------------------------------------------------------------------
# 1. Podman
# --------------------------------------------------------------------------
install_podman() {
  need_sudo
  if command -v apt-get >/dev/null; then
    $SUDO apt-get update
    $SUDO apt-get install -y podman uidmap
    $SUDO apt-get install -y passt || $SUDO apt-get install -y slirp4netns || true
  elif command -v dnf >/dev/null; then
    $SUDO dnf install -y podman shadow-utils passt
  elif command -v pacman >/dev/null; then
    $SUDO pacman -Sy --noconfirm podman shadow passt
  elif command -v zypper >/dev/null; then
    $SUDO zypper --non-interactive install podman shadow passt
  elif command -v apk >/dev/null; then
    $SUDO apk add podman shadow-uidmap passt
  else
    die "unsupported package manager; install podman manually and re-run"
  fi
}

if command -v podman >/dev/null; then
  log "Podman already installed: $(podman --version)"
else
  log "Installing Podman"
  install_podman
  command -v podman >/dev/null || die "podman installation failed"
  log "Installed $(podman --version)"
fi

command -v newuidmap >/dev/null || die "newuidmap not found (install the 'uidmap'/'shadow-utils' package)"
if ! grep -q "^$USER:" /etc/subuid 2>/dev/null || ! grep -q "^$USER:" /etc/subgid 2>/dev/null; then
  die "no subuid/subgid range for $USER; run: sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER"
fi

# Podman >= 6 lets a distro's system graphroot override the rootless default. If podman can't
# start rootless, pin the per-user storage paths.
if ! podman info >/dev/null 2>&1; then
  if [ ! -e "$CONF_DIR/storage.conf" ]; then
    log "Writing per-user storage config"
    mkdir -p "$CONF_DIR"
    cat >"$CONF_DIR/storage.conf" <<EOF
[storage]
driver = "overlay"
graphroot = "${XDG_DATA_HOME:-$HOME/.local/share}/containers/storage"
runroot = "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/containers"
EOF
  fi
  podman info >/dev/null 2>&1 || { podman info; die "rootless podman does not work on this machine"; }
fi

# --------------------------------------------------------------------------
# 2. Image with the latest Claude Code
# --------------------------------------------------------------------------
log "Building $IMAGE (latest Claude Code)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT
cat >"$BUILD_DIR/Containerfile" <<'EOF'
FROM docker.io/library/debian:stable-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git ripgrep openssh-client less procps jq unzip \
 && rm -rf /var/lib/apt/lists/*
# Changes on every build so the install layer below always fetches the newest release.
ARG CACHEBUST=0
# Install Claude Code (native installer) system-wide, readable by any uid.
RUN echo "$CACHEBUST" >/dev/null \
 && curl -fsSL https://claude.ai/install.sh | HOME=/opt/claude-code bash \
 && ln -s "$(readlink -f /opt/claude-code/.local/bin/claude)" /usr/local/bin/claude \
 && chmod -R a+rX /opt/claude-code \
 && claude --version
# The install directory is read-only for the runtime user: updates come from rebuilding the image.
ENV DISABLE_AUTOUPDATER=1 \
    HOME=/home/claude
WORKDIR /home/claude
EOF
podman build --pull=newer --build-arg "CACHEBUST=$(date +%s)" -t "$IMAGE" "$BUILD_DIR"
VERSION="$(podman run --rm "$IMAGE" claude --version)"
log "Built: $VERSION"

# --------------------------------------------------------------------------
# 3. Optional token
# --------------------------------------------------------------------------
mkdir -p "$STATE"
if [ -n "$CLAUDE_TOKEN" ]; then
  case "$CLAUDE_TOKEN" in *[[:space:]]*) die "CLAUDE_CODE_OAUTH_TOKEN must not contain whitespace" ;; esac
  case "$CLAUDE_TOKEN" in sk-ant-oat*) ;; *) echo "warning: CLAUDE_CODE_OAUTH_TOKEN does not look like a 'claude setup-token' token (sk-ant-oat...)" >&2 ;; esac
  log "Storing the Claude OAuth token in $ENV_FILE"
  mkdir -p "$(dirname "$ENV_FILE")"
  ( umask 077; printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$CLAUDE_TOKEN" >"$ENV_FILE" )
  chmod 600 "$ENV_FILE"
fi

# --------------------------------------------------------------------------
# 4. Host command
# --------------------------------------------------------------------------
log "Creating the '$CMD_NAME' command ($WRAPPER)"
mkdir -p "$BIN_DIR"
if [ -e "$WRAPPER" ] && ! grep -qF "$WRAPPER_MARK" "$WRAPPER"; then
  die "$WRAPPER already exists and was not created by this script; move it or set CLAUDE_BOX_CMD_NAME"
fi
cat >"$WRAPPER" <<EOF
#!/usr/bin/env bash
$WRAPPER_MARK
# Runs Claude Code in a rootless Podman container with the current directory as the workspace.
set -euo pipefail

IMAGE='$IMAGE'
STATE='$STATE'
ENV_FILE='$ENV_FILE'

if [ "\$PWD" = "\$HOME" ] || [ "\$PWD" = / ]; then
  echo "$CMD_NAME: refusing to mount \$PWD into the container; cd into a project directory first." >&2
  exit 1
fi

mkdir -p "\$STATE"
args=(run --rm
  --userns=keep-id --user "\$(id -u):\$(id -g)"
  --security-opt label=disable --security-opt no-new-privileges
  -e HOME=/home/claude -e TERM="\${TERM:-xterm-256color}"
  -v "\$STATE:/home/claude"
  -v "\$PWD:\$PWD" -w "\$PWD")
[ ! -f "\$ENV_FILE" ] || args+=(--env-file "\$ENV_FILE")
if [ -f "\$HOME/.gitconfig" ]; then
  args+=(-v "\$HOME/.gitconfig:/etc/host-gitconfig:ro" -e GIT_CONFIG_GLOBAL=/etc/host-gitconfig)
fi
if [ -t 0 ] && [ -t 1 ]; then args+=(-it); else args+=(-i); fi

exec podman "\${args[@]}" "\$IMAGE" claude "\$@"
EOF
chmod +x "$WRAPPER"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "note: add $BIN_DIR to your PATH to use '$CMD_NAME' directly" ;; esac

if [ -f "$ENV_FILE" ]; then
  LOGIN_NOTE="CLAUDE_CODE_OAUTH_TOKEN stored in $ENV_FILE"
else
  LOGIN_NOTE="none yet: run '$CMD_NAME' and use /login, or re-run with CLAUDE_CODE_OAUTH_TOKEN=<token from 'claude setup-token'>"
fi

cat <<EOF

Claude Code is installed in a rootless Podman container.

  Version  : $VERSION
  Command  : $CMD_NAME            (run it inside a project directory; that directory is mounted as the workspace)
  State    : $STATE   (login, settings and history live here, not in your host ~/.claude)
  Login    : $LOGIN_NOTE
  Update   : re-run $SCRIPT_PATH
EOF
