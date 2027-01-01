#!/usr/bin/env bash
# Idempotent Linux (systemd) installer for opencode-cloudflare.
# Installs proxy.py, recovery assets, seed-session.py, user cloudflare.json, and systemd units.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

TARGET_USER="${SUDO_USER:-${USER:-}}"
HOSTNAME=""
PORT="49374"
PROXY_PORT="49375"
INSTALL_DIR="/usr/local/lib/opencode-cloudflare"
BIN_DIR="/usr/local/bin"
SYSTEMD_DIR="/etc/systemd/system"
WITH_SEEDER=0
DRY_RUN=0
ENABLE_SERVICE=1

usage() {
  cat <<'EOF'
Usage: scripts/install.sh --hostname HOSTNAME [options]

Options:
  --hostname HOSTNAME    Public Cloudflare Access hostname (required, e.g. opencode.example.com)
  --user USER            Linux account that runs OpenCode (default: SUDO_USER or USER)
  --port PORT            Loopback port of native OpenCode server (default: 49374)
  --proxy-port PORT      Loopback port of the nginx proxy (default: 49375)
  --with-seeder          Also install and enable opencode-seed-session@USER.timer
  --no-enable            Install files without running systemctl enable --now
  --dry-run              Validate inputs and print planned actions without modifying files
  -h, --help             Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --hostname) HOSTNAME="${2:-}"; shift 2 ;;
    --user) TARGET_USER="${2:-}"; shift 2 ;;
    --port) PORT="${2:-}"; shift 2 ;;
    --proxy-port) PROXY_PORT="${2:-}"; shift 2 ;;
    --with-seeder) WITH_SEEDER=1; shift ;;
    --no-enable) ENABLE_SERVICE=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "install.sh: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$HOSTNAME" ] || { echo "install.sh: --hostname is required" >&2; exit 2; }
[[ "$HOSTNAME" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo "install.sh: invalid hostname: $HOSTNAME" >&2; exit 2; }
[ -n "$TARGET_USER" ] || { echo "install.sh: --user is required" >&2; exit 2; }
[[ "$TARGET_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "install.sh: invalid user name: $TARGET_USER" >&2; exit 2; }
[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1024 ] && [ "$PORT" -le 65535 ] || { echo "install.sh: invalid --port: $PORT" >&2; exit 2; }
[[ "$PROXY_PORT" =~ ^[0-9]+$ ]] && [ "$PROXY_PORT" -ge 1024 ] && [ "$PROXY_PORT" -le 65535 ] || { echo "install.sh: invalid --proxy-port: $PROXY_PORT" >&2; exit 2; }
[ "$PORT" != "$PROXY_PORT" ] || { echo "install.sh: --port and --proxy-port must differ" >&2; exit 2; }

USER_HOME=""
if command -v getent >/dev/null 2>&1; then
  USER_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6 || true)
fi
if [ -z "$USER_HOME" ]; then
  if [ "$DRY_RUN" = 1 ]; then
    USER_HOME="/home/$TARGET_USER"
  else
    echo "install.sh: user not found: $TARGET_USER" >&2
    exit 1
  fi
fi

CONFIG_DIR="$USER_HOME/.config/opencode"
CONFIG_FILE="$CONFIG_DIR/cloudflare.json"

if [ "$DRY_RUN" = 1 ]; then
  cat <<EOF
[dry-run] Would install library files into $INSTALL_DIR:
  - $REPO_ROOT/proxy.py (0755)
  - $REPO_ROOT/service-worker.js (0644)
  - $REPO_ROOT/access-refresh.html (0644)
  - $REPO_ROOT/scripts/seed-session.py (0755) -> symlink $BIN_DIR/opencode-seed-session
[dry-run] Would write $CONFIG_FILE (0600, owner $TARGET_USER):
  {"hostname": "$HOSTNAME", "port": $PORT, "proxy_port": $PROXY_PORT}
[dry-run] Would install systemd unit $SYSTEMD_DIR/opencode-cloudflare@.service (0644)
EOF
  if [ "$WITH_SEEDER" = 1 ]; then
    cat <<EOF
[dry-run] Would install systemd units:
  - $SYSTEMD_DIR/opencode-seed-session@.service (0644)
  - $SYSTEMD_DIR/opencode-seed-session@.timer (0644)
EOF
  fi
  if [ "$ENABLE_SERVICE" = 1 ]; then
    echo "[dry-run] Would run systemctl daemon-reload and enable + restart opencode-cloudflare@$TARGET_USER.service"
    [ "$WITH_SEEDER" = 1 ] && echo "[dry-run] Would enable + restart opencode-seed-session@$TARGET_USER.timer"
  fi
  exit 0
fi

[ "$(id -u)" -eq 0 ] || { echo "install.sh: run as root (e.g. sudo scripts/install.sh ...)" >&2; exit 1; }
command -v nginx >/dev/null 2>&1 || { echo "install.sh: nginx is required on PATH (install nginx first)" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "install.sh: python3 is required on PATH" >&2; exit 1; }

install -d -m 755 "$INSTALL_DIR"
install -m 755 "$REPO_ROOT/proxy.py" "$INSTALL_DIR/proxy.py"
install -m 644 "$REPO_ROOT/service-worker.js" "$INSTALL_DIR/service-worker.js"
install -m 644 "$REPO_ROOT/access-refresh.html" "$INSTALL_DIR/access-refresh.html"
install -m 755 "$REPO_ROOT/scripts/seed-session.py" "$INSTALL_DIR/seed-session.py"
ln -sfn "$INSTALL_DIR/seed-session.py" "$BIN_DIR/opencode-seed-session"

TARGET_GROUP=$(id -gn "$TARGET_USER")
install -d -m 700 -o "$TARGET_USER" -g "$TARGET_GROUP" "$CONFIG_DIR"
TMP_CFG=$(mktemp "$CONFIG_DIR/cloudflare.json.XXXXXX")
trap 'rm -f "$TMP_CFG"' EXIT
python3 -c '
import json, sys
cfg = {"hostname": sys.argv[1], "port": int(sys.argv[2]), "proxy_port": int(sys.argv[3])}
with open(sys.argv[4], "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
' "$HOSTNAME" "$PORT" "$PROXY_PORT" "$TMP_CFG"
chown "$TARGET_USER:$TARGET_GROUP" "$TMP_CFG"
chmod 600 "$TMP_CFG"
mv -f "$TMP_CFG" "$CONFIG_FILE"
trap - EXIT

install -m 644 "$REPO_ROOT/systemd/opencode-cloudflare@.service" "$SYSTEMD_DIR/opencode-cloudflare@.service"
if [ "$WITH_SEEDER" = 1 ]; then
  install -m 644 "$REPO_ROOT/systemd/opencode-seed-session@.service" "$SYSTEMD_DIR/opencode-seed-session@.service"
  install -m 644 "$REPO_ROOT/systemd/opencode-seed-session@.timer" "$SYSTEMD_DIR/opencode-seed-session@.timer"
fi

if [ "$ENABLE_SERVICE" = 1 ]; then
  systemctl daemon-reload
  systemctl enable "opencode-cloudflare@$TARGET_USER.service"
  systemctl restart "opencode-cloudflare@$TARGET_USER.service"
  if [ "$WITH_SEEDER" = 1 ]; then
    systemctl enable "opencode-seed-session@$TARGET_USER.timer"
    systemctl restart "opencode-seed-session@$TARGET_USER.timer"
  fi
fi

echo "Installed opencode-cloudflare for $TARGET_USER -> https://$HOSTNAME (127.0.0.1:$PROXY_PORT -> 127.0.0.1:$PORT)"
if [ ! -f "$CONFIG_DIR/service.json" ]; then
  echo "Note: $CONFIG_DIR/service.json does not exist yet. Start native OpenCode first, then restart opencode-cloudflare@$TARGET_USER.service." >&2
fi
