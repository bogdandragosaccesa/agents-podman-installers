#!/usr/bin/env bash
# Installs Podman (if missing), builds a rootless container image with the latest
# Google Antigravity CLI (`agy`), and creates a host command that runs it inside that
# image, with the current directory mounted as the workspace.
#
# Only the terminal agent (Antigravity CLI) is containerised. The Antigravity desktop
# App and the standalone Antigravity IDE are GUI applications and are not covered.
#
# Re-run this script at any time to rebuild the image with the newest release.
#
# Overrides (environment variables):
#   AGY_BOX_IMAGE     image name              (default localhost/google-antigravity:latest)
#   AGY_BOX_STATE     persistent home for the container: login, settings, conversations
#                     (default ~/.agy-box; kept separate from any host ~/.gemini)
#   AGY_BOX_BIN_DIR   where the host command goes   (default ~/.local/bin)
#   AGY_BOX_CMD_NAME  host command name       (default agy-box)
#   GEMINI_API_KEY    optional; a Gemini API key from Google AI Studio. When set it is stored
#                     (mode 600), passed to the container, and the CLI is switched to the
#                     Gemini API provider ("modelProvider": "gemini"), so no Google login is needed.
set -euo pipefail

IMAGE="${AGY_BOX_IMAGE:-localhost/google-antigravity:latest}"
STATE="${AGY_BOX_STATE:-$HOME/.agy-box}"
BIN_DIR="${AGY_BOX_BIN_DIR:-$HOME/.local/bin}"
CMD_NAME="${AGY_BOX_CMD_NAME:-agy-box}"
API_KEY="${GEMINI_API_KEY:-}"

CONF_DIR="$HOME/.config/containers"
ENV_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/agy-box/$CMD_NAME.env"
WRAPPER="$BIN_DIR/$CMD_NAME"
WRAPPER_MARK="# managed by install-google-antigravity.sh"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

SCRIPT_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
USER="${USER:-$(id -un)}"
[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not root (the container is rootless)"
[ "$(uname -s)" = Linux ] || die "Linux only"
case "$(uname -m)" in
  x86_64|amd64|aarch64|arm64) ;;
  *) die "unsupported architecture $(uname -m); the Antigravity CLI is built for x86_64 and arm64 only" ;;
esac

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
# 2. Image with the latest Antigravity CLI
# --------------------------------------------------------------------------
log "Building $IMAGE (latest Antigravity CLI)"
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
# Install the Antigravity CLI with Google's official installer. It looks up the newest release in
# the vendor's release manifest and verifies the download's SHA-512 before installing. The binary
# goes to /opt/antigravity, readable by any uid; the throwaway HOME swallows the installer's
# shell-profile edits.
RUN echo "$CACHEBUST" >/dev/null \
 && mkdir -p /opt/antigravity /tmp/agy-install-home \
 && curl -fsSL https://antigravity.google/cli/install.sh -o /tmp/agy-install.sh \
 && HOME=/tmp/agy-install-home bash /tmp/agy-install.sh --dir /opt/antigravity \
 && rm -rf /tmp/agy-install.sh /tmp/agy-install-home \
 && chmod -R a+rX /opt/antigravity \
 && ln -s /opt/antigravity/agy /usr/local/bin/agy \
 && agy --version
# The install directory is read-only for the runtime user: updates come from rebuilding the image.
ENV HOME=/home/agy
WORKDIR /home/agy
EOF
podman build --pull=newer --build-arg "CACHEBUST=$(date +%s)" -t "$IMAGE" "$BUILD_DIR"
VERSION="$(podman run --rm "$IMAGE" agy --version)"
log "Built: Antigravity CLI $VERSION"

# --------------------------------------------------------------------------
# 3. Optional Gemini API key
# --------------------------------------------------------------------------
mkdir -p "$STATE"
if [ -n "$API_KEY" ]; then
  case "$API_KEY" in *[[:space:]]*) die "GEMINI_API_KEY must not contain whitespace" ;; esac
  log "Storing the Gemini API key in $ENV_FILE and selecting the Gemini API provider"
  mkdir -p "$(dirname "$ENV_FILE")"
  ( umask 077; printf 'GEMINI_API_KEY=%s\n' "$API_KEY" >"$ENV_FILE" )
  chmod 600 "$ENV_FILE"
  # The key only takes effect together with "modelProvider": "gemini" in the CLI settings.
  podman run --rm --userns=keep-id --user "$(id -u):$(id -g)" \
    --security-opt label=disable --security-opt no-new-privileges \
    -e HOME=/home/agy -v "$STATE:/home/agy" "$IMAGE" sh -c '
      f="$HOME/.gemini/antigravity-cli/settings.json"
      mkdir -p "$(dirname "$f")"
      [ -s "$f" ] || echo "{}" >"$f"
      jq ".modelProvider = \"gemini\"" "$f" >"$f.tmp" && mv "$f.tmp" "$f"' \
    || die "could not update $STATE/.gemini/antigravity-cli/settings.json; set \"modelProvider\": \"gemini\" there by hand"
fi

# --------------------------------------------------------------------------
# 4. Host command
# --------------------------------------------------------------------------
log "Creating the '$CMD_NAME' command ($WRAPPER)"
mkdir -p "$BIN_DIR"
if [ -e "$WRAPPER" ] && ! grep -qF "$WRAPPER_MARK" "$WRAPPER"; then
  die "$WRAPPER already exists and was not created by this script; move it or set AGY_BOX_CMD_NAME"
fi
cat >"$WRAPPER" <<EOF
#!/usr/bin/env bash
$WRAPPER_MARK
# Runs the Antigravity CLI in a rootless Podman container with the current directory as the workspace.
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
  -e HOME=/home/agy -e TERM="\${TERM:-xterm-256color}" -e COLORTERM
  -v "\$STATE:/home/agy"
  -v "\$PWD:\$PWD" -w "\$PWD")
[ ! -f "\$ENV_FILE" ] || args+=(--env-file "\$ENV_FILE")
if [ -f "\$HOME/.gitconfig" ]; then
  args+=(-v "\$HOME/.gitconfig:/etc/host-gitconfig:ro" -e GIT_CONFIG_GLOBAL=/etc/host-gitconfig)
fi
if [ -t 0 ] && [ -t 1 ]; then args+=(-it); else args+=(-i); fi

exec podman "\${args[@]}" "\$IMAGE" agy "\$@"
EOF
chmod +x "$WRAPPER"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "note: add $BIN_DIR to your PATH to use '$CMD_NAME' directly" ;; esac

if [ -f "$ENV_FILE" ]; then
  LOGIN_NOTE="Gemini API key stored in $ENV_FILE"
else
  LOGIN_NOTE="none yet: run '$CMD_NAME' and sign in (it prints a URL; paste the code Google shows back), or re-run with GEMINI_API_KEY=<key>"
fi

cat <<EOF

The Google Antigravity CLI is installed in a rootless Podman container.

  Version  : $VERSION
  Command  : $CMD_NAME            (run it inside a project directory; that directory is mounted as the workspace)
  State    : $STATE   (login, settings and conversations live here, not in your host ~/.gemini)
  Login    : $LOGIN_NOTE
  Update   : re-run $SCRIPT_PATH
EOF
