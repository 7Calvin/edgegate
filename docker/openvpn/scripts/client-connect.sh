#!/bin/bash
#
# OpenVPN Client Connect Script
# Notifies backend when a client connects
#

BACKEND_URL="${BACKEND_URL:-http://backend:8000}"
LOG_FILE="/etc/openvpn/logs/connections.log"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] CONNECT: $1" >> "$LOG_FILE"
}

# Variables set by OpenVPN
USERNAME="$common_name"
VPN_IP="$ifconfig_pool_remote_ip"
CLIENT_IP="$trusted_ip"
CLIENT_PORT="$trusted_port"

log "$USERNAME connected from $CLIENT_IP, assigned $VPN_IP"

# Notify backend (shared secret: see start.sh; body built with jq, not by hand)
HOOK_SECRET=$(cat /etc/openvpn/hook.secret 2>/dev/null)
BODY_JSON=$(jq -cn --arg u "$USERNAME" --arg v "$VPN_IP" --arg c "$CLIENT_IP" --arg p "$CLIENT_PORT" \
    '{username: $u, vpn_ip: $v, client_ip: $c, client_port: ($p | tonumber? // null)}')

printf '%s' "$BODY_JSON" | curl -s -X POST "${BACKEND_URL}/api/v1/vpn/connections/connect" \
    -H "Content-Type: application/json" \
    -H "X-OpenVPN-Secret: ${HOOK_SECRET}" \
    --data-binary @- \
    --connect-timeout 5 \
    --max-time 10 \
    > /dev/null 2>&1 || true

exit 0
