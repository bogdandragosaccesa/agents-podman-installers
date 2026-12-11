#!/usr/bin/env bash
# Installs Podman (if missing), builds a rootless container image with the latest
# OpenAI Codex CLI, and creates a host command that runs Codex inside it, with the
# current directory mounted as the workspace.
#
# Codex is installed from the official GitHub release binary (musl build, linux x86_64 or
# aarch64, matching the image architecture). Re-run this script at any time to rebuild the
# image with the newest release.
#
# Overrides (environment variables):
#   CODEX_BOX_IMAGE     image name              (default localhost/codex:latest)
#   CODEX_BOX_STATE     persistent home for the container: login, config, history
#                       (default ~/.codex-box; kept separate from any host ~/.codex)
#   CODEX_BOX_BIN_DIR   where the host command goes   (default ~/.local/bin)
#   CODEX_BOX_CMD_NAME  host command name       (default codex-box)
#   OPENAI_API_KEY      optional; an OpenAI API key. When set it is stored (mode 600) and
#                       passed to the container, so no login is needed.
set -euo pipefail

IMAGE="${CODEX_BOX_IMAGE:-localhost/codex:latest}"
STATE="${CODEX_BOX_STATE:-$HOME/.codex-box}"
BIN_DIR="${CODEX_BOX_BIN_DIR:-$HOME/.local/bin}"
CMD_NAME="${CODEX_BOX_CMD_NAME:-codex-box}"
API_KEY="${OPENAI_API_KEY:-}"

CONF_DIR="$HOME/.config/containers"
ENV_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/codex-box/$CMD_NAME.env"
WRAPPER="$BIN_DIR/$CMD_NAME"
WRAPPER_MARK="# managed by install-codex.sh"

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
# 2. Image with the latest Codex
# --------------------------------------------------------------------------
log "Building $IMAGE (latest Codex)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT
cat >"$BUILD_DIR/Containerfile" <<'EOF'
FROM docker.io/library/debian:stable-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git ripgrep openssh-client less procps jq \
 && rm -rf /var/lib/apt/lists/*
# Changes on every build so the install layer below always fetches the newest release.
ARG CACHEBUST=0
# Install the official Codex release binary and its bubblewrap helper (static musl builds)
# system-wide. Codex uses bwrap for its own command sandbox inside the container.
RUN echo "$CACHEBUST" >/dev/null \
 && case "$(dpkg --print-architecture)" in \
      amd64) T=x86_64-unknown-linux-musl ;; \
      arm64) T=aarch64-unknown-linux-musl ;; \
      *) echo "unsupported architecture" >&2; exit 1 ;; \
    esac \
 && curl -fsSL "https://github.com/openai/codex/releases/latest/download/codex-$T.tar.gz" \
      | tar -xzC /usr/local/bin \
 && mv "/usr/local/bin/codex-$T" /usr/local/bin/codex \
 && curl -fsSL "https://github.com/openai/codex/releases/latest/download/bwrap-$T.tar.gz" \
      | tar -xzC /usr/local/bin \
 && mv "/usr/local/bin/bwrap-$T" /usr/local/bin/bwrap \
 && chmod 755 /usr/local/bin/codex /usr/local/bin/bwrap \
 && codex --version
ENV HOME=/home/codex
WORKDIR /home/codex
EOF
podman build --pull=newer --build-arg "CACHEBUST=$(date +%s)" -t "$IMAGE" "$BUILD_DIR"
VERSION="$(podman run --rm "$IMAGE" codex --version)"
log "Built: $VERSION"

# --------------------------------------------------------------------------
# 3. Optional API key
# --------------------------------------------------------------------------
# Codex ignores OPENAI_API_KEY from the environment; it needs `codex login --with-api-key`
# (interactive use) or CODEX_API_KEY (`codex exec`). Both are provided.
mkdir -p "$STATE"
if [ -n "$API_KEY" ]; then
  case "$API_KEY" in *[[:space:]]*) die "OPENAI_API_KEY must not contain whitespace" ;; esac
  case "$API_KEY" in sk-*) ;; *) echo "warning: OPENAI_API_KEY does not look like an OpenAI API key (sk-...)" >&2 ;; esac
  log "Storing the OpenAI API key in $ENV_FILE"
  mkdir -p "$(dirname "$ENV_FILE")"
  ( umask 077; printf 'OPENAI_API_KEY=%s\nCODEX_API_KEY=%s\n' "$API_KEY" "$API_KEY" >"$ENV_FILE" )
  chmod 600 "$ENV_FILE"
  printf '%s\n' "$API_KEY" | podman run --rm -i --userns=keep-id --user "$(id -u):$(id -g)" \
    --security-opt label=disable -e HOME=/home/codex -v "$STATE:/home/codex" \
    "$IMAGE" codex login --with-api-key
fi

# --------------------------------------------------------------------------
# 4. Host command
# --------------------------------------------------------------------------
log "Creating the '$CMD_NAME' command ($WRAPPER)"
mkdir -p "$BIN_DIR"
if [ -e "$WRAPPER" ] && ! grep -qF "$WRAPPER_MARK" "$WRAPPER"; then
  die "$WRAPPER already exists and was not created by this script; move it or set CODEX_BOX_CMD_NAME"
fi
cat >"$WRAPPER" <<EOF
#!/usr/bin/env bash
$WRAPPER_MARK
# Runs Codex in a rootless Podman container with the current directory as the workspace.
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
  -e HOME=/home/codex -e TERM="\${TERM:-xterm-256color}"
  -v "\$STATE:/home/codex"
  -v "\$PWD:\$PWD" -w "\$PWD")
[ ! -f "\$ENV_FILE" ] || args+=(--env-file "\$ENV_FILE")
if [ -f "\$HOME/.gitconfig" ]; then
  args+=(-v "\$HOME/.gitconfig:/etc/host-gitconfig:ro" -e GIT_CONFIG_GLOBAL=/etc/host-gitconfig)
fi
if [ -t 0 ] && [ -t 1 ]; then args+=(-it); else args+=(-i); fi

exec podman "\${args[@]}" "\$IMAGE" codex "\$@"
EOF
chmod +x "$WRAPPER"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "note: add $BIN_DIR to your PATH to use '$CMD_NAME' directly" ;; esac

if [ -f "$ENV_FILE" ]; then
  LOGIN_NOTE="OPENAI_API_KEY stored in $ENV_FILE"
else
  LOGIN_NOTE="none yet: run '$CMD_NAME login --device-auth' (ChatGPT account) or re-run with OPENAI_API_KEY=<key>"
fi

cat <<EOF

Codex is installed in a rootless Podman container.

  Version  : $VERSION
  Command  : $CMD_NAME            (run it inside a project directory; that directory is mounted as the workspace)
  State    : $STATE   (login, config and history live here, not in your host ~/.codex)
  Login    : $LOGIN_NOTE
  Update   : re-run $SCRIPT_PATH
EOF
