#!/usr/bin/env bash
# Install and run the stock Hermes TLS reverse proxy as a systemd user unit.
#
# Usage:
#   ./install-hermes-tls-ingress.sh              # install + start (default)
#   ./install-hermes-tls-ingress.sh install
#   ./install-hermes-tls-ingress.sh start|stop|restart|status
#   ./install-hermes-tls-ingress.sh uninstall
#
# Host knobs live in ~/infra-app/infra-env-helper.sh:
#   INFRA_HERMES_HOME, INFRA_HERMES_TLS_PORT, INFRA_HERMES_A2A_PORT,
#   INFRA_HERMES_HOOKS_PORT
#
# The proxy runs as INFRA_USER. That account must be able to read
# $INFRA_HERMES_HOME/certs/privkey.pem. Port 8443 does not need root.
# Linger must be enabled so the user unit survives logout:
#   sudo loginctl enable-linger "$USER"

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=infra-env-helper.sh
source "$SCRIPT_DIR/infra-env-helper.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

ACTION="${1:-install}"
# Liveness monitor invokes: bash start-script <service> <port>
if [[ "$ACTION" != "install" && "$ACTION" != "start" && "$ACTION" != "stop" \
   && "$ACTION" != "restart" && "$ACTION" != "status" && "$ACTION" != "uninstall" \
   && "$ACTION" != "help" && "$ACTION" != "-h" && "$ACTION" != "--help" ]]; then
    ACTION="start"
fi

HERMES_HOME="${INFRA_HERMES_HOME:-${HERMES_HOME:-$INFRA_HOME/.hermes}}"
TLS_PORT="${INFRA_HERMES_TLS_PORT:-${INFRA_API_PORTS[alba]:-8443}}"
A2A_PORT="${INFRA_HERMES_A2A_PORT:-9901}"
HOOKS_PORT="${INFRA_HERMES_HOOKS_PORT:-9911}"
UNIT_NAME="hermes-tls-ingress.service"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
UNIT_PATH="$UNIT_DIR/$UNIT_NAME"
PROXY_PY="$SCRIPT_DIR/hermes-tls-proxy.py"
CERT_DIR="$HERMES_HOME/certs"

usage() {
    sed -n '2,16p' "$0" | sed 's/^# \?//'
}

require_user() {
    if [[ "${EUID:-0}" -eq 0 ]]; then
        local uid
        uid="$(id -u "$INFRA_USER")"
        exec runuser -u "$INFRA_USER" -- env \
            HOME="$INFRA_HOME" \
            USER="$INFRA_USER" \
            XDG_RUNTIME_DIR="/run/user/${uid}" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
            "$SCRIPT_DIR/install-hermes-tls-ingress.sh" "$ACTION"
    fi
}

user_systemctl() {
    systemctl --user "$@"
}

write_unit() {
    mkdir -p "$UNIT_DIR"
    cat >"$UNIT_PATH" <<EOF
[Unit]
Description=Hermes Passport A2A and hooks TLS ingress
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$HERMES_HOME
Environment=HERMES_HOME=$HERMES_HOME
Environment=HERMES_TLS_PORT=$TLS_PORT
Environment=IDENTYCLAW_A2A_PORT=$A2A_PORT
Environment=IDENTYCLAW_HOOKS_PORT=$HOOKS_PORT
Environment=IDENTYCLAW_HOOKS_HOST=127.0.0.1
Environment=HERMES_TLS_CERT=$CERT_DIR/fullchain.pem
Environment=HERMES_TLS_KEY=$CERT_DIR/privkey.pem
ExecStart=/usr/bin/python3 $PROXY_PY
Restart=on-failure
RestartSec=3

[Install]
WantedBy=default.target
EOF
}

check_certs() {
    local key="$CERT_DIR/privkey.pem"
    local cert="$CERT_DIR/fullchain.pem"
    if [[ ! -f "$cert" || ! -f "$key" ]]; then
        echo -e "${RED}Missing TLS files in $CERT_DIR${NC}" >&2
        echo "Install them with: sudo $SCRIPT_DIR/install-certs-to-apps.sh" >&2
        return 1
    fi
    if [[ ! -r "$cert" || ! -r "$key" ]]; then
        echo -e "${RED}$INFRA_USER cannot read the certificate or private key.${NC}" >&2
        echo "Host-owned Hermes certs must belong to $INFRA_USER with privkey mode 600." >&2
        echo "Set INFRA_APP_CERT_HOST_OWNED[$HERMES_HOME]=1, then sudo $SCRIPT_DIR/install-certs-to-apps.sh" >&2
        return 1
    fi
}

port_listening() {
    python3 - "$TLS_PORT" <<'PY'
import socket, sys
port = int(sys.argv[1])
s = socket.socket()
s.settimeout(1)
try:
    s.connect(("127.0.0.1", port))
except OSError:
    sys.exit(1)
finally:
    s.close()
PY
}

cmd_install() {
    require_user
    if [[ ! -x /usr/bin/python3 && ! -f /usr/bin/python3 ]]; then
        echo -e "${RED}python3 is required${NC}" >&2
        exit 1
    fi
    if [[ ! -f "$PROXY_PY" ]]; then
        echo -e "${RED}Missing $PROXY_PY${NC}" >&2
        exit 1
    fi
    check_certs
    write_unit
    user_systemctl daemon-reload
    user_systemctl enable --now "$UNIT_NAME"
    echo -e "${GREEN}✓ Enabled $UNIT_NAME on port $TLS_PORT${NC}"
    cmd_status
}

cmd_start() {
    require_user
    if [[ ! -f "$UNIT_PATH" ]]; then
        cmd_install
        return
    fi
    check_certs
    user_systemctl start "$UNIT_NAME"
}

cmd_stop() {
    require_user
    user_systemctl stop "$UNIT_NAME" || true
}

cmd_restart() {
    require_user
    if [[ ! -f "$UNIT_PATH" ]]; then
        cmd_install
        return
    fi
    check_certs
    user_systemctl reload-or-restart "$UNIT_NAME"
}

cmd_status() {
    local linger
    linger="$(loginctl show-user "${INFRA_USER}" -p Linger --value 2>/dev/null || echo unknown)"
    echo "unit: $UNIT_PATH"
    echo "linger: $linger"
    if [[ -f "$UNIT_PATH" ]]; then
        user_systemctl --no-pager --full status "$UNIT_NAME" || true
    else
        echo -e "${YELLOW}unit not installed${NC}"
    fi
    if port_listening; then
        echo -e "${GREEN}✓ 127.0.0.1:$TLS_PORT accepts TCP${NC}"
    else
        echo -e "${YELLOW}⚠ 127.0.0.1:$TLS_PORT is not accepting TCP${NC}"
    fi
}

cmd_uninstall() {
    require_user
    user_systemctl disable --now "$UNIT_NAME" 2>/dev/null || true
    rm -f "$UNIT_PATH"
    user_systemctl daemon-reload
    echo -e "${GREEN}✓ Removed $UNIT_NAME${NC}"
}

case "$ACTION" in
    help|-h|--help) usage ;;
    install) cmd_install ;;
    start) cmd_start ;;
    stop) cmd_stop ;;
    restart) cmd_restart ;;
    status) cmd_status ;;
    uninstall) cmd_uninstall ;;
    *) usage; exit 1 ;;
esac
