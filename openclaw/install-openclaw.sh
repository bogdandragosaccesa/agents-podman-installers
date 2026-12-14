#!/usr/bin/env bash
# Installs Podman (if missing), runs the latest stable OpenClaw gateway in a rootless
# Podman container (with the Control UI), and creates an `openclaw-box` command that
# runs the OpenClaw CLI inside that container.
#
# Safe to re-run: data, token and credentials are reused, the image is pulled again and
# the container is recreated, which updates OpenClaw to the newest stable release. It
# never touches a container, service file or command it did not create itself.
#
# Overrides (environment variables):
#   OPENCLAW_BOX_IMAGE        image to run          (default ghcr.io/openclaw/openclaw:latest;
#                             use :latest-browser for the variant with Chromium)
#   OPENCLAW_BOX_CONTAINER    container name        (default openclaw)
#   OPENCLAW_BOX_DATA         data directory        (default ~/.openclaw)
#   OPENCLAW_BOX_PORT         Control UI/gateway port (default 18789, bound to 127.0.0.1)
#   OPENCLAW_BOX_BRIDGE_PORT  node bridge port      (default 18790, bound to 127.0.0.1)
#   OPENCLAW_BOX_BIN_DIR      where the CLI wrapper goes   (default ~/.local/bin)
#   OPENCLAW_BOX_CMD_NAME     wrapper command name  (default openclaw-box)
#   OPENCLAW_BOX_HOST_LOOPBACK
#                             set to 1 to let the container reach services listening on the
#                             host's 127.0.0.1 (e.g. Ollama) at http://169.254.1.2:<port>
#                             (default 0)
#   OPENCLAW_BOX_NET_IFACE    host interface the container's network (pasta) copies its
#                             addresses and routes from. "auto" (default) uses the interface
#                             of the host's IPv4 default route; "none" lets pasta choose,
#                             which can pick a bridge without a default route (for example
#                             a multipass or libvirt bridge) and leave the gateway without DNS;
#                             any other value names the interface.
#   ANTHROPIC_API_KEY / OPENAI_API_KEY
#                             optional; stored (mode 600) next to the gateway token and passed
#                             to the container. On the first install the key also selects the
#                             model provider during onboarding (Anthropic wins if both are set).
set -euo pipefail

IMAGE="${OPENCLAW_BOX_IMAGE:-ghcr.io/openclaw/openclaw:latest}"
NAME="${OPENCLAW_BOX_CONTAINER:-openclaw}"
DATA="${OPENCLAW_BOX_DATA:-$HOME/.openclaw}"
PORT="${OPENCLAW_BOX_PORT:-18789}"
BRIDGE_PORT="${OPENCLAW_BOX_BRIDGE_PORT:-18790}"
BIN_DIR="${OPENCLAW_BOX_BIN_DIR:-$HOME/.local/bin}"
CMD_NAME="${OPENCLAW_BOX_CMD_NAME:-openclaw-box}"
HOST_LOOPBACK="${OPENCLAW_BOX_HOST_LOOPBACK:-0}"
NET_IFACE="${OPENCLAW_BOX_NET_IFACE:-auto}"
ANTHROPIC_KEY="${ANTHROPIC_API_KEY:-}"
OPENAI_KEY="${OPENAI_API_KEY:-}"

CONF_DIR="$HOME/.config/containers"
ENV_FILE="$CONF_DIR/$NAME.env"
QUADLET_DIR="$CONF_DIR/systemd"
QUADLET_FILE="$QUADLET_DIR/$NAME.container"
WRAPPER="$BIN_DIR/$CMD_NAME"
MARK="managed by install-openclaw.sh"
WRAPPER_MARK="# $MARK"
LABEL="managed-by=install-openclaw.sh"
CTR_HOME=/home/node   # home of the "node" user inside the image; state lives in $CTR_HOME/.openclaw

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

USER="${USER:-$(id -un)}"
[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not root (the container is rootless)"
[ "$(uname -s)" = Linux ] || die "Linux only"
command -v openssl >/dev/null || die "openssl is required to generate the gateway token"
command -v curl >/dev/null || die "curl is required"

[[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "invalid container name: $NAME"
for p in "$PORT" "$BRIDGE_PORT"; do
  [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ] || die "invalid port: $p"
done
[ "$PORT" != "$BRIDGE_PORT" ] || die "OPENCLAW_BOX_PORT and OPENCLAW_BOX_BRIDGE_PORT must differ"
case "$DATA" in /*) ;; *) die "OPENCLAW_BOX_DATA must be an absolute path" ;; esac
case "$HOST_LOOPBACK" in 0 | 1) ;; *) die "OPENCLAW_BOX_HOST_LOOPBACK must be 0 or 1" ;; esac
for v in "$ANTHROPIC_KEY" "$OPENAI_KEY"; do
  case "$v" in *[[:space:]]*) die "API keys must not contain whitespace" ;; esac
done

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
# 2. Safety checks: never touch something this script did not create
# --------------------------------------------------------------------------
HINT="set OPENCLAW_BOX_CONTAINER, OPENCLAW_BOX_DATA, OPENCLAW_BOX_PORT, OPENCLAW_BOX_BRIDGE_PORT and OPENCLAW_BOX_CMD_NAME to install a separate instance"

OURS=0
if podman container exists "$NAME"; then
  [ "$(podman container inspect --format '{{ index .Config.Labels "managed-by" }}' "$NAME" 2>/dev/null)" = "install-openclaw.sh" ] ||
    die "a container named '$NAME' already exists and was not created by this script, so it was left untouched; $HINT"
  OURS=1
fi
if [ -e "$QUADLET_FILE" ] && ! grep -qF "$MARK" "$QUADLET_FILE"; then
  die "$QUADLET_FILE already exists and was not created by this script, so it was left untouched; $HINT"
fi
if [ -e "$ENV_FILE" ] && ! grep -qF "$MARK" "$ENV_FILE"; then
  die "$ENV_FILE already exists and was not created by this script, so it was left untouched; $HINT"
fi
if [ -e "$WRAPPER" ] && ! grep -qF "$WRAPPER_MARK" "$WRAPPER"; then
  die "$WRAPPER already exists and was not created by this script; move it or set OPENCLAW_BOX_CMD_NAME"
fi
# One gateway per state directory: refuse if another container already has $DATA mounted.
while IFS= read -r other; do
  [ -n "$other" ] && [ "$other" != "$NAME" ] || continue
  podman container inspect --format '{{ range .Mounts }}{{ .Source }}{{ "\n" }}{{ end }}' "$other" 2>/dev/null |
    grep -qxF "$DATA" &&
    die "container '$other' is already using $DATA, so it was left untouched; $HINT"
done < <(podman ps -a --format '{{ .Names }}')

port_in_use() {
  if command -v ss >/dev/null; then
    [ -n "$(ss -H -ltn "sport = :$1" 2>/dev/null)" ]
  else
    (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
  fi
}

USE_QUADLET=0
if systemctl --user show-environment >/dev/null 2>&1 &&
   { [ -x /usr/lib/systemd/user-generators/podman-user-generator ] ||
     [ -x /usr/local/lib/systemd/user-generators/podman-user-generator ]; }; then
  USE_QUADLET=1
fi

# --------------------------------------------------------------------------
# 3. OpenClaw image
# --------------------------------------------------------------------------
log "Pulling $IMAGE"
podman pull "$IMAGE"
VERSION="$(podman run --rm "$IMAGE" openclaw --version 2>/dev/null | head -n1)" || true
log "Image provides: ${VERSION:-unknown version}"

# Our own previous instance is stopped before the ports are checked and the config is
# written (the running gateway locks its config against writes from other containers).
if [ "$OURS" = 1 ]; then
  log "Stopping the existing '$NAME' container created by this script"
  if [ "$USE_QUADLET" = 1 ] && [ -e "$QUADLET_FILE" ]; then
    systemctl --user stop "$NAME.service" 2>/dev/null || true
  fi
  podman rm -f "$NAME" >/dev/null
fi
for p in "$PORT" "$BRIDGE_PORT"; do
  port_in_use "$p" && die "port $p is already in use on this machine. Free it or $HINT"
done

# --------------------------------------------------------------------------
# 4. Data, gateway token, onboarding
# --------------------------------------------------------------------------
mkdir -p "$CONF_DIR"
install -d -m 700 "$DATA"

if [ ! -f "$ENV_FILE" ]; then
  ( umask 077
    printf '%s\nOPENCLAW_GATEWAY_TOKEN=%s\n' "# $MARK" "$(openssl rand -hex 32)" >"$ENV_FILE" )
fi
chmod 600 "$ENV_FILE"
envval() { grep "^$1=" "$ENV_FILE" | head -n1 | cut -d= -f2- || true; }
set_env() {
  local tmp
  tmp="$(umask 077 && mktemp "$ENV_FILE.XXXXXX")"
  { grep -v "^$1=" "$ENV_FILE" || true; printf '%s=%s\n' "$1" "$2"; } >"$tmp"
  mv "$tmp" "$ENV_FILE"
}
[ -z "$ANTHROPIC_KEY" ] || set_env ANTHROPIC_API_KEY "$ANTHROPIC_KEY"
[ -z "$OPENAI_KEY" ] || set_env OPENAI_API_KEY "$OPENAI_KEY"
TOKEN="$(envval OPENCLAW_GATEWAY_TOKEN)"
[ -n "$TOKEN" ] || die "no OPENCLAW_GATEWAY_TOKEN in $ENV_FILE"

# keep-id maps your host user into the container, so files in $DATA stay yours.
COMMON=(--userns=keep-id --user "$(id -u):$(id -g)"
  -e "HOME=$CTR_HOME" -e "NPM_CONFIG_CACHE=$CTR_HOME/.openclaw/.npm" -e OPENCLAW_NO_RESPAWN=1
  --env-file "$ENV_FILE" -v "$DATA:$CTR_HOME/.openclaw:Z")
oneoff() { podman run --rm "${COMMON[@]}" "$IMAGE" node dist/index.js "$@"; }

if [ ! -f "$DATA/openclaw.json" ]; then
  log "Onboarding OpenClaw (non-interactive)"
  AUTH=(--auth-choice skip)
  if [ -n "$(envval ANTHROPIC_API_KEY)" ]; then
    AUTH=(--auth-choice apiKey)
  elif [ -n "$(envval OPENAI_API_KEY)" ]; then
    AUTH=(--auth-choice openai-api-key)
  fi
  oneoff onboard --non-interactive --accept-risk --skip-health --mode local \
    "${AUTH[@]}" --secret-input-mode ref \
    --gateway-auth token --gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN \
    --gateway-bind lan --gateway-port 18789 \
    --skip-channels --skip-skills --skip-search --skip-ui --no-install-daemon ||
    die "onboarding failed"
else
  log "Reusing existing configuration in $DATA"
  [ -z "$ANTHROPIC_KEY$OPENAI_KEY" ] ||
    echo "note: the API key was stored, but onboarding already ran; pick the model with '$CMD_NAME configure'"
fi

# The Control UI only accepts connections from allowed origins. The container always listens
# on 18789; $PORT is the host-facing port. Existing origins are kept.
log "Allowing the Control UI origins for port $PORT"
oneoff config set gateway.mode local >/dev/null || die "could not set gateway.mode"
cur="$(oneoff config get gateway.controlUi.allowedOrigins 2>/dev/null || true)"
origins="$(printf '%s' "$cur" | tr -d '\n')"
want=("http://127.0.0.1:$PORT" "http://localhost:$PORT")
missing=0
for o in "${want[@]}"; do
  case "$cur" in *"\"$o\""*) ;; *) missing=1 ;; esac
done
if [ "$missing" = 1 ]; then
  merged="$(podman run --rm -e "CUR=$origins" -e "WANT=${want[*]}" "$IMAGE" node -e '
    let cur = [];
    try { const m = process.env.CUR.match(/\[.*\]/s); if (m) cur = JSON.parse(m[0]); } catch {}
    const out = [...new Set([...(Array.isArray(cur) ? cur : []), ...process.env.WANT.split(" ")])];
    console.log(JSON.stringify(out));')"
  oneoff config set gateway.controlUi.allowedOrigins "$merged" --strict-json >/dev/null ||
    die "could not set gateway.controlUi.allowedOrigins"
fi

# --------------------------------------------------------------------------
# 5. Start the gateway
# --------------------------------------------------------------------------
PASTA_OPTS=()
[ "$HOST_LOOPBACK" = 1 ] && PASTA_OPTS+=(--map-host-loopback 169.254.1.2)
if [ "$NET_IFACE" = auto ]; then
  NET_IFACE="$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')"
  [ -n "$NET_IFACE" ] || echo "note: no IPv4 default route found; letting pasta choose the interface" >&2
elif [ "$NET_IFACE" = none ]; then
  NET_IFACE=""
fi
if [ -n "$NET_IFACE" ]; then
  [ -e "/sys/class/net/$NET_IFACE" ] || die "network interface '$NET_IFACE' not found (OPENCLAW_BOX_NET_IFACE)"
  PASTA_OPTS+=(--interface "$NET_IFACE")
  log "Container network: pasta on $NET_IFACE"
fi
NET=""
if [ "${#PASTA_OPTS[@]}" -gt 0 ]; then
  NET="pasta:$(IFS=,; echo "${PASTA_OPTS[*]}")"
fi

if [ "$USE_QUADLET" = 1 ]; then
  log "Creating systemd user service ($QUADLET_FILE)"
  mkdir -p "$QUADLET_DIR"
  cat >"$QUADLET_FILE" <<EOF
# $MARK
[Unit]
Description=OpenClaw gateway (rootless Podman)
After=network-online.target
Wants=network-online.target

[Container]
Image=$IMAGE
ContainerName=$NAME
Label=$LABEL
UserNS=keep-id
User=$(id -u):$(id -g)
Volume=$DATA:$CTR_HOME/.openclaw:Z
EnvironmentFile=$ENV_FILE
Environment=HOME=$CTR_HOME
Environment=TERM=xterm-256color
Environment=NPM_CONFIG_CACHE=$CTR_HOME/.openclaw/.npm
Environment=OPENCLAW_NO_RESPAWN=1
PublishPort=127.0.0.1:$PORT:18789
PublishPort=127.0.0.1:$BRIDGE_PORT:18790
Pull=never
Exec=node dist/index.js gateway --bind lan --port 18789

[Service]
Restart=on-failure
RestartSec=5
TimeoutStartSec=300
TimeoutStopSec=330

[Install]
WantedBy=default.target
EOF
  [ -z "$NET" ] || sed -i "/^PublishPort=127.0.0.1:$BRIDGE_PORT:/a Network=$NET" "$QUADLET_FILE"
  systemctl --user daemon-reload
  # Start on boot without needing a login session.
  loginctl enable-linger "$USER" 2>/dev/null || echo "note: could not enable linger; the service will start at login instead"
  systemctl --user restart "$NAME.service" ||
    { journalctl --user -u "$NAME.service" --no-pager -n 30 || true; die "failed to start $NAME.service"; }
else
  log "systemd user services unavailable; using 'podman run --restart unless-stopped'"
  echo "note: without systemd the container restarts after a crash but NOT after a reboot unless a boot-time restart is set up (e.g. the podman-restart.service unit on systemd hosts); start it again with: podman start $NAME" >&2
  podman run -d --name "$NAME" --label "$LABEL" --restart unless-stopped \
    "${COMMON[@]}" -e TERM=xterm-256color \
    ${NET:+--network "$NET"} \
    -p "127.0.0.1:$PORT:18789" -p "127.0.0.1:$BRIDGE_PORT:18790" \
    "$IMAGE" node dist/index.js gateway --bind lan --port 18789 >/dev/null
fi

URL="http://127.0.0.1:$PORT/"
log "Waiting for the gateway to start"
code=""
for _ in $(seq 1 120); do
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "${URL}startupz" || true)"
  [ "$code" = 200 ] && break
  sleep 2
done
[ "$code" = 200 ] || { podman logs --tail 40 "$NAME" || true; die "the gateway did not become ready at $URL"; }

# --------------------------------------------------------------------------
# 6. `openclaw-box` command (runs the CLI inside the container)
# --------------------------------------------------------------------------
log "Creating the '$CMD_NAME' command ($WRAPPER)"
mkdir -p "$BIN_DIR"
cat >"$WRAPPER" <<EOF
#!/bin/sh
$WRAPPER_MARK
# Runs the OpenClaw CLI inside the rootless "$NAME" Podman container.
if [ -t 0 ] && [ -t 1 ]; then t=-it; else t=-i; fi
exec podman exec \$t $NAME openclaw "\$@"
EOF
chmod +x "$WRAPPER"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "note: add $BIN_DIR to your PATH to use '$CMD_NAME' directly" ;; esac

if [ -n "$(envval ANTHROPIC_API_KEY)$(envval OPENAI_API_KEY)" ]; then
  PROVIDER_NOTE="API key stored in $ENV_FILE"
else
  PROVIDER_NOTE="none yet: run '$CMD_NAME configure' (or re-install with ANTHROPIC_API_KEY=... / OPENAI_API_KEY=...)"
fi

cat <<EOF

OpenClaw is installed.

  Version       : ${VERSION:-unknown}
  Control UI    : $URL
  Gateway token : $TOKEN   (paste it into the Control UI settings; stored in $ENV_FILE)
  CLI           : $CMD_NAME            (e.g. '$CMD_NAME doctor', '$CMD_NAME channels login')
  Data          : $DATA
  Model provider: $PROVIDER_NOTE
  Update        : re-run $(readlink -f "${BASH_SOURCE[0]}")
EOF
