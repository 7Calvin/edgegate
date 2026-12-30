#!/bin/bash
#
# OpenVPN Client Disconnect Script
# Notifies backend when a client disconnects
#

BACKEND_URL="${BACKEND_URL:-http://backend:8000}"
LOG_FILE="/etc/openvpn/logs/connections.log"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] DISCONNECT: $1" >> "$LOG_FILE"
}

# Variables set by OpenVPN
USERNAME="$common_name"
VPN_IP="$ifconfig_pool_remote_ip"
BYTES_SENT="$bytes_sent"
BYTES_RECEIVED="$bytes_received"
DURATION="$time_duration"

log "$USERNAME disconnected ($VPN_IP) - sent: $BYTES_SENT, recv: $BYTES_RECEIVED, duration: ${DURATION}s"

# Notify backend (shared secret: see start.sh; body built with jq, not by hand)
HOOK_SECRET=$(cat /etc/openvpn/hook.secret 2>/dev/null)
BODY_JSON=$(jq -cn --arg u "$USERNAME" --arg v "$VPN_IP" \
    --arg s "$BYTES_SENT" --arg r "$BYTES_RECEIVED" --arg d "$DURATION" \
    '{username: $u, vpn_ip: $v, bytes_sent: ($s | tonumber? // 0), bytes_received: ($r | tonumber? // 0), duration: ($d | tonumber? // 0)}')

printf '%s' "$BODY_JSON" | curl -s -X POST "${BACKEND_URL}/api/v1/vpn/connections/disconnect" \
    -H "Content-Type: application/json" \
    -H "X-OpenVPN-Secret: ${HOOK_SECRET}" \
    --data-binary @- \
    --connect-timeout 5 \
    --max-time 10 \
    > /dev/null 2>&1 || true

exit 0
