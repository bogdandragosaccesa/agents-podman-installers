#!/usr/bin/env bash
# Installs Podman (if missing), builds a rootless container image with the latest
# Google Antigravity CLI (`agy`), and creates a host command that runs it inside that
# image. By default every invocation starts a temporary container with the current directory
# mounted; with AGY_BOX_PERSISTENT=1 one long-running container is kept instead (see below).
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
#   AGY_BOX_PERSISTENT
#                     1: keep ONE container running (systemd user service) so it stays
#                     visible in Podman Desktop; the host command runs `podman exec` in it.
#                     Only the workspace directory below is mounted. 0: temporary container
#                     per invocation with the current directory mounted. Default: keep the
#                     mode of the existing install, else 0.
#   AGY_BOX_WORKSPACE persistent mode only: the directory mounted into the container; run the
#                     host command from inside it   (default ~/agy-workspace)
#   AGY_BOX_CONTAINER persistent mode: container and service name   (default: the command name)
set -euo pipefail

IMAGE="${AGY_BOX_IMAGE:-localhost/google-antigravity:latest}"
STATE="${AGY_BOX_STATE:-$HOME/.agy-box}"
BIN_DIR="${AGY_BOX_BIN_DIR:-$HOME/.local/bin}"
CMD_NAME="${AGY_BOX_CMD_NAME:-agy-box}"
API_KEY="${GEMINI_API_KEY:-}"
CONTAINER="${AGY_BOX_CONTAINER:-$CMD_NAME}"
PERSISTENT="${AGY_BOX_PERSISTENT:-}"
WORKSPACE="${AGY_BOX_WORKSPACE:-}"
LABEL="managed-by=install-google-antigravity.sh"

CONF_DIR="$HOME/.config/containers"
ENV_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/agy-box/$CMD_NAME.env"
WRAPPER="$BIN_DIR/$CMD_NAME"
WRAPPER_MARK="# managed by install-google-antigravity.sh"
QUADLET_DIR="$CONF_DIR/systemd"
QUADLET_FILE="$QUADLET_DIR/$CONTAINER.container"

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
# 1b. Mode: temporary container per invocation, or one persistent container
# --------------------------------------------------------------------------
ours() { [ "$(podman container inspect -f '{{index .Config.Labels "managed-by"}}' "$CONTAINER" 2>/dev/null)" = install-google-antigravity.sh ]; }
have_quadlet() { [ -f "$QUADLET_FILE" ] && grep -qF "$WRAPPER_MARK" "$QUADLET_FILE"; }

if [ -z "$PERSISTENT" ]; then
  if have_quadlet || ours; then PERSISTENT=1; else PERSISTENT=0; fi
fi
case "$PERSISTENT" in 0|1) ;; *) die "AGY_BOX_PERSISTENT must be 0 or 1" ;; esac

if [ "$PERSISTENT" = 1 ]; then
  if podman container exists "$CONTAINER" && ! ours; then
    die "a container named '$CONTAINER' exists and was not created by this script; set AGY_BOX_CONTAINER (or AGY_BOX_CMD_NAME) to another name"
  fi
  if [ -e "$QUADLET_FILE" ] && ! have_quadlet; then
    die "$QUADLET_FILE exists and was not created by this script"
  fi
  # Re-runs keep the workspace chosen on the first install.
  if [ -z "$WORKSPACE" ] && have_quadlet; then
    WORKSPACE="$(sed -n 's/^# workspace: //p' "$QUADLET_FILE" | head -n1)"
  fi
  WORKSPACE="$(readlink -m "${WORKSPACE:-$HOME/agy-workspace}")"
  case "$WORKSPACE" in
    "$HOME"|/) die "AGY_BOX_WORKSPACE must be a project directory, not $WORKSPACE (it is mounted into the container)" ;;
    *[[:space:]\'\":]*) die "AGY_BOX_WORKSPACE must not contain whitespace, quotes or ':'" ;;
  esac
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
# 4. Persistent container (only in persistent mode)
# --------------------------------------------------------------------------
USE_QUADLET=0
if systemctl --user show-environment >/dev/null 2>&1 &&
   { [ -x /usr/lib/systemd/user-generators/podman-user-generator ] ||
     [ -x /usr/local/lib/systemd/user-generators/podman-user-generator ]; }; then
  USE_QUADLET=1
fi

remove_persistent() {
  if have_quadlet; then
    log "Removing the persistent container service"
    systemctl --user stop "$CONTAINER.service" 2>/dev/null || true
    rm -f "$QUADLET_FILE"
    systemctl --user daemon-reload 2>/dev/null || true
  fi
  if podman container exists "$CONTAINER" && ours; then podman rm -f "$CONTAINER" >/dev/null; fi
}

if [ "$PERSISTENT" = 1 ]; then
  mkdir -p "$WORKSPACE" "$STATE"
  GITCONFIG_ARGS=()
  if [ -f "$HOME/.gitconfig" ]; then GITCONFIG_ARGS=(-v "$HOME/.gitconfig:/etc/host-gitconfig:ro" -e GIT_CONFIG_GLOBAL=/etc/host-gitconfig); fi

  if [ "$USE_QUADLET" = 1 ]; then
    log "Creating systemd user service ($QUADLET_FILE)"
    mkdir -p "$QUADLET_DIR"
    {
      cat <<EOF
$WRAPPER_MARK
# workspace: $WORKSPACE
[Unit]
Description=Google Antigravity CLI container (rootless Podman)
After=network-online.target
Wants=network-online.target

[Container]
Image=$IMAGE
ContainerName=$CONTAINER
Label=$LABEL
UserNS=keep-id
User=$(id -u)
Group=$(id -g)
SecurityLabelDisable=true
NoNewPrivileges=true
RunInit=true
Environment=HOME=/home/agy
Volume=$STATE:/home/agy
Volume=$WORKSPACE:$WORKSPACE
WorkingDir=$WORKSPACE
EOF
      if [ -f "$HOME/.gitconfig" ]; then
        printf 'Volume=%s:/etc/host-gitconfig:ro\nEnvironment=GIT_CONFIG_GLOBAL=/etc/host-gitconfig\n' "$HOME/.gitconfig"
      fi
      if [ -f "$ENV_FILE" ]; then printf 'EnvironmentFile=%s\n' "$ENV_FILE"; fi
      cat <<EOF
Exec=sleep infinity

[Service]
Restart=always
TimeoutStartSec=300

[Install]
WantedBy=default.target
EOF
    } >"$QUADLET_FILE"
    systemctl --user daemon-reload
    # Start on boot without needing a login session.
    loginctl enable-linger "$USER" 2>/dev/null || echo "note: could not enable linger; the service will start at login instead"
    systemctl --user restart "$CONTAINER.service" ||
      { journalctl --user -u "$CONTAINER.service" --no-pager -n 30 || true; die "failed to start $CONTAINER.service"; }
  else
    log "systemd user services unavailable; using 'podman run --restart unless-stopped'"
    echo "note: without systemd the container restarts after a crash but NOT after a reboot unless a boot-time restart is set up (e.g. the podman-restart.service unit on systemd hosts); start it again with: podman start $CONTAINER" >&2
    podman rm -f "$CONTAINER" >/dev/null 2>&1 || true
    run_args=(run -d --name "$CONTAINER" --label "$LABEL" --restart unless-stopped --init
      --userns=keep-id --user "$(id -u):$(id -g)"
      --security-opt label=disable --security-opt no-new-privileges
      -e HOME=/home/agy
      -v "$STATE:/home/agy" -v "$WORKSPACE:$WORKSPACE" -w "$WORKSPACE"
      "${GITCONFIG_ARGS[@]}")
    [ ! -f "$ENV_FILE" ] || run_args+=(--env-file "$ENV_FILE")
    podman "${run_args[@]}" "$IMAGE" sleep infinity >/dev/null
  fi
  for _ in $(seq 1 30); do
    [ "$(podman container inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ] && break
    sleep 1
  done
  [ "$(podman container inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ] ||
    { podman logs --tail 30 "$CONTAINER" || true; die "container $CONTAINER is not running"; }
  podman exec "$CONTAINER" agy --version >/dev/null || die "agy does not run inside $CONTAINER"
else
  remove_persistent
fi

# --------------------------------------------------------------------------
# 5. Host command
# --------------------------------------------------------------------------
log "Creating the '$CMD_NAME' command ($WRAPPER)"
mkdir -p "$BIN_DIR"
if [ -e "$WRAPPER" ] && ! grep -qF "$WRAPPER_MARK" "$WRAPPER"; then
  die "$WRAPPER already exists and was not created by this script; move it or set AGY_BOX_CMD_NAME"
fi
if [ "$PERSISTENT" = 1 ]; then
cat >"$WRAPPER" <<EOF
#!/usr/bin/env bash
$WRAPPER_MARK
# Runs the Antigravity CLI inside the persistent "$CONTAINER" Podman container.
set -euo pipefail

CONTAINER='$CONTAINER'
WORKSPACE='$WORKSPACE'

here="\$(pwd -P)"
case "\$here/" in
  "\$WORKSPACE"/*) ;;
  *) echo "$CMD_NAME: run it inside \$WORKSPACE (you are in \$here); only that directory is mounted into the container." >&2; exit 1 ;;
esac

if [ "\$(podman container inspect -f '{{.State.Running}}' "\$CONTAINER" 2>/dev/null)" != true ]; then
  if systemctl --user cat "\$CONTAINER.service" >/dev/null 2>&1; then
    systemctl --user start "\$CONTAINER.service"
  else
    podman start "\$CONTAINER" >/dev/null
  fi
fi

if [ -t 0 ] && [ -t 1 ]; then t=-it; else t=-i; fi
exec podman exec \$t -w "\$here" -e TERM="\${TERM:-xterm-256color}" -e COLORTERM "\$CONTAINER" agy "\$@"
EOF
else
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
fi
chmod +x "$WRAPPER"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "note: add $BIN_DIR to your PATH to use '$CMD_NAME' directly" ;; esac

if [ -f "$ENV_FILE" ]; then
  LOGIN_NOTE="Gemini API key stored in $ENV_FILE"
else
  LOGIN_NOTE="none yet: run '$CMD_NAME' and sign in (it prints a URL; paste the code Google shows back), or re-run with GEMINI_API_KEY=<key>"
fi
if [ "$PERSISTENT" = 1 ]; then
  MODE_NOTE="persistent: container '$CONTAINER' stays running (visible in Podman Desktop); only $WORKSPACE is mounted"
  CMD_NOTE="run it from inside $WORKSPACE"
else
  MODE_NOTE="temporary container per invocation (set AGY_BOX_PERSISTENT=1 for one container that stays running)"
  CMD_NOTE="run it inside a project directory; that directory is mounted as the workspace"
fi

cat <<EOF

The Google Antigravity CLI is installed in a rootless Podman container.

  Version  : $VERSION
  Mode     : $MODE_NOTE
  Command  : $CMD_NAME            ($CMD_NOTE)
  State    : $STATE   (login, settings and conversations live here, not in your host ~/.gemini)
  Login    : $LOGIN_NOTE
  Update   : re-run $SCRIPT_PATH
EOF
