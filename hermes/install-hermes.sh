#!/usr/bin/env bash
# Installs Podman (if missing), runs the latest stable Hermes Agent in a rootless
# Podman container (with the web interface), and creates a `hermes` command that
# runs the Hermes CLI inside that container.
#
# Safe to re-run: existing data, credentials and containers are reused.
#
# Overrides (environment variables):
#   HERMES_IMAGE      image to run          (default docker.io/nousresearch/hermes-agent:stable)
#   HERMES_CONTAINER  container name        (default hermes)
#   HERMES_DATA       data directory        (default ~/.hermes)
#   HERMES_PORT       web interface port    (default 9120, bound to 127.0.0.1)
#   HERMES_BIN_DIR    where the CLI wrapper goes   (default ~/.local/bin)
#   HERMES_CMD_NAME   wrapper command name  (default hermes)
#   CLAUDE_CODE_OAUTH_TOKEN
#                     optional; the token printed by `claude setup-token`. When set, Hermes
#                     is logged in to Anthropic with it and uses Anthropic as its provider.
set -euo pipefail

IMAGE="${HERMES_IMAGE:-docker.io/nousresearch/hermes-agent:stable}"
NAME="${HERMES_CONTAINER:-hermes}"
DATA="${HERMES_DATA:-$HOME/.hermes}"
PORT="${HERMES_PORT:-9120}"
BIN_DIR="${HERMES_BIN_DIR:-$HOME/.local/bin}"
CMD_NAME="${HERMES_CMD_NAME:-hermes}"

CONF_DIR="$HOME/.config/containers"
ENV_FILE="$CONF_DIR/$NAME.env"
QUADLET_DIR="$CONF_DIR/systemd"
QUADLET_FILE="$QUADLET_DIR/$NAME.container"
WRAPPER="$BIN_DIR/$CMD_NAME"
WRAPPER_MARK="# managed by install-hermes.sh"
CLAUDE_TOKEN="${CLAUDE_CODE_OAUTH_TOKEN:-}"
HERMES_UID=10000   # uid/gid of the "hermes" user inside the image

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

USER="${USER:-$(id -un)}"
[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not root (the container is rootless)"
[ "$(uname -s)" = Linux ] || die "Linux only"

SUDO=""
need_sudo() {
  if [ -z "$SUDO" ] && [ "$(id -u)" -ne 0 ]; then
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
fi

# Rootless prerequisites.
command -v newuidmap >/dev/null || die "newuidmap not found (install the 'uidmap'/'shadow-utils' package)"
if ! grep -q "^$USER:" /etc/subuid 2>/dev/null || ! grep -q "^$USER:" /etc/subgid 2>/dev/null; then
  die "no subuid/subgid range for $USER; run: sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER"
fi

# Podman >= 6 lets a distro's system graphroot (/var/lib/containers/storage) override the
# rootless default. If podman can't start rootless, pin the per-user storage paths.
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
# 2. Hermes image + container
# --------------------------------------------------------------------------
log "Pulling $IMAGE"
podman pull "$IMAGE"

mkdir -p "$DATA" "$CONF_DIR"

# Web interface credentials: created once, reused on re-runs.
if [ ! -f "$ENV_FILE" ]; then
  command -v openssl >/dev/null || die "openssl is required to generate credentials"
  umask 077
  cat >"$ENV_FILE" <<EOF
HERMES_UID=$HERMES_UID
HERMES_GID=$HERMES_UID
HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin
HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=$(openssl rand -hex 16)
HERMES_DASHBOARD_BASIC_AUTH_SECRET=$(openssl rand -base64 32)
EOF
  umask 022
fi
chmod 600 "$ENV_FILE"

# Anthropic login: store the `claude setup-token` token where the container reads its env.
if [ -n "$CLAUDE_TOKEN" ]; then
  case "$CLAUDE_TOKEN" in *[[:space:]]*) die "CLAUDE_CODE_OAUTH_TOKEN must not contain whitespace" ;; esac
  case "$CLAUDE_TOKEN" in sk-ant-oat*) ;; *) echo "warning: CLAUDE_CODE_OAUTH_TOKEN does not look like a 'claude setup-token' token (sk-ant-oat...)" >&2 ;; esac
  log "Storing the Claude OAuth token in $ENV_FILE"
  tmp="$(umask 077 && mktemp "$ENV_FILE.XXXXXX")"
  { grep -v '^CLAUDE_CODE_OAUTH_TOKEN=' "$ENV_FILE" || true; printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$CLAUDE_TOKEN"; } >"$tmp"
  mv "$tmp" "$ENV_FILE"
fi
envval() { grep "^$1=" "$ENV_FILE" | head -n1 | cut -d= -f2-; }
WEB_USER="$(envval HERMES_DASHBOARD_BASIC_AUTH_USERNAME)"
WEB_PASS="$(envval HERMES_DASHBOARD_BASIC_AUTH_PASSWORD)"

# keep-id maps your host user to the image's hermes user, so files in $DATA stay yours.
# The image starts as root and drops to the hermes user itself, so run as root explicitly:
# newer Podman releases otherwise default to the mapped uid and the image fails to start.
USERNS="keep-id:uid=$HERMES_UID,gid=$HERMES_UID"
USE_QUADLET=0
if systemctl --user show-environment >/dev/null 2>&1 &&
   { [ -x /usr/lib/systemd/user-generators/podman-user-generator ] ||
     [ -x /usr/local/lib/systemd/user-generators/podman-user-generator ]; }; then
  USE_QUADLET=1
fi

if [ "$USE_QUADLET" = 1 ]; then
  log "Creating systemd user service ($QUADLET_FILE)"
  mkdir -p "$QUADLET_DIR"
  cat >"$QUADLET_FILE" <<EOF
[Unit]
Description=Hermes Agent gateway + webapp (rootless Podman)
After=network-online.target
Wants=network-online.target

[Container]
Image=$IMAGE
ContainerName=$NAME
UserNS=$USERNS
User=root
Volume=$DATA:/opt/data:Z
EnvironmentFile=$ENV_FILE
PublishPort=127.0.0.1:$PORT:9120
Exec=gateway run

[Service]
Restart=always
TimeoutStartSec=600

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  # Start on boot without needing a login session.
  loginctl enable-linger "$USER" 2>/dev/null || echo "note: could not enable linger; the service will start at login instead"
  systemctl --user restart "$NAME.service" ||
    { journalctl --user -u "$NAME.service" --no-pager -n 30 || true; die "failed to start $NAME.service"; }
else
  log "systemd user services unavailable; using 'podman run --restart unless-stopped'"
  echo "note: without systemd the container restarts after a crash but NOT after a reboot unless a boot-time restart is set up (e.g. the podman-restart.service unit on systemd hosts); start it again with: podman start $NAME" >&2
  podman rm -f "$NAME" >/dev/null 2>&1 || true
  podman run -d --name "$NAME" --restart unless-stopped \
    --userns "$USERNS" \
    --user root \
    -v "$DATA:/opt/data:Z" \
    --env-file "$ENV_FILE" \
    -p "127.0.0.1:$PORT:9120" \
    "$IMAGE" gateway run
fi

hx() { podman exec -i --user hermes "$NAME" hermes "$@"; }

log "Waiting for Hermes to start"
for _ in $(seq 1 90); do
  hx --version >/dev/null 2>&1 && [ -f "$DATA/config.yaml" ] && break
  sleep 2
done
[ -f "$DATA/config.yaml" ] || { podman logs --tail 30 "$NAME" || true; die "Hermes did not finish starting"; }

if [ -n "$CLAUDE_TOKEN" ]; then
  log "Selecting Anthropic as Hermes' model provider"
  hx config set model.provider anthropic >/dev/null
  # Use only CLAUDE_CODE_OAUTH_TOKEN: drop any ANTHROPIC_TOKEN copy (env file or saved credential).
  [ ! -f "$DATA/.env" ] || sed -i '/^ANTHROPIC_TOKEN=/d' "$DATA/.env"
  hx auth remove anthropic ANTHROPIC_TOKEN >/dev/null 2>&1 || true
fi

# --------------------------------------------------------------------------
# 3. Web interface
# --------------------------------------------------------------------------
log "Configuring the web interface"
hx webapp --host 0.0.0.0 --port 9120 --no-open >/dev/null 2>&1 || true   # sets webapp.enabled/host/port
printf '%s' "$WEB_PASS" | hx webapp password --username "$WEB_USER" --password-stdin >/dev/null
URL="http://localhost:$PORT"
if ! grep -q '^  public_url:' <(sed -n '/^webapp:/,/^[^ ]/p' "$DATA/config.yaml"); then
  sed -i "/^webapp:/a\\  public_url: \"$URL\"" "$DATA/config.yaml"
fi
# The container's internal port is always 9120; public_url carries the host-facing address.
if [ "$USE_QUADLET" = 1 ]; then
  systemctl --user restart "$NAME.service"
else
  podman restart "$NAME" >/dev/null
fi

log "Waiting for the web interface"
for _ in $(seq 1 60); do
  code="$(curl -s -o /dev/null -w '%{http_code}' "$URL/login" || true)"
  [ "$code" = 200 ] && break
  sleep 2
done
[ "${code:-}" = 200 ] || { podman logs --tail 30 "$NAME" || true; die "web interface did not come up at $URL"; }

# --------------------------------------------------------------------------
# 4. `hermes` command (runs the CLI inside the container)
# --------------------------------------------------------------------------
log "Creating the '$CMD_NAME' command ($WRAPPER)"
mkdir -p "$BIN_DIR"
if [ -e "$WRAPPER" ] && ! grep -qF "$WRAPPER_MARK" "$WRAPPER"; then
  die "$WRAPPER already exists and was not created by this script; move it or set HERMES_CMD_NAME"
fi
cat >"$WRAPPER" <<EOF
#!/bin/sh
$WRAPPER_MARK
# Runs the Hermes CLI inside the rootless "$NAME" Podman container.
if [ -t 0 ] && [ -t 1 ]; then t=-it; else t=-i; fi
exec podman exec \$t --user hermes $NAME hermes "\$@"
EOF
chmod +x "$WRAPPER"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "note: add $BIN_DIR to your PATH to use '$CMD_NAME' directly" ;; esac

cat <<EOF

Hermes Agent is installed.

  Web interface : $URL
  Username      : $WEB_USER
  Password      : $WEB_PASS   (stored in $ENV_FILE)
  CLI           : $CMD_NAME            (e.g. '$CMD_NAME setup' to add a model provider)
  Data          : $DATA
  Anthropic     : $( grep -q '^CLAUDE_CODE_OAUTH_TOKEN=.' "$ENV_FILE" && echo "CLAUDE_CODE_OAUTH_TOKEN set in $ENV_FILE" || echo "not configured (re-run with CLAUDE_CODE_OAUTH_TOKEN=<token from 'claude setup-token'>, or run '$CMD_NAME setup')" )
  Update        : podman pull $IMAGE && $( [ "$USE_QUADLET" = 1 ] && echo "systemctl --user restart $NAME.service" || echo "re-run this script" )
EOF
