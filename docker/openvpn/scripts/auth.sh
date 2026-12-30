#!/bin/bash
#
# OpenVPN Authentication Script
# Validates credentials against the backend API
#

BACKEND_URL="${BACKEND_URL:-http://edgegate-backend:8000}"
LOG_FILE="/etc/openvpn/logs/auth.log"
HOOK_SECRET_FILE="/etc/openvpn/hook.secret"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

# Get credentials from environment (set by OpenVPN)
USERNAME="$username"
PASSWORD="$password"
CLIENT_IP="$untrusted_ip"

if [ -z "$USERNAME" ] || [ -z "$PASSWORD" ]; then
    log "AUTH FAILED: Empty credentials from $CLIENT_IP"
    exit 1
fi

log "AUTH ATTEMPT: $USERNAME from $CLIENT_IP"

# Build the body with jq, never by string concatenation: the password is
# client-controlled, and a value like  x", "username": "other  used to add a second
# "username" key — the backend authenticated one user while OpenVPN accepted the
# session under another user's name.
BODY_JSON=$(jq -cn --arg u "$USERNAME" --arg p "$PASSWORD" --arg ip "$CLIENT_IP" \
    '{username: $u, password: $p, client_ip: $ip}') || {
    log "AUTH FAILED: $USERNAME from $CLIENT_IP - could not build request"
    exit 1
}

HOOK_SECRET=$(cat "$HOOK_SECRET_FILE" 2>/dev/null)

# Call backend API
RESPONSE=$(printf '%s' "$BODY_JSON" | curl -s -w "\n%{http_code}" \
    -X POST "${BACKEND_URL}/api/v1/vpn/auth" \
    -H "Content-Type: application/json" \
    -H "X-OpenVPN-Secret: ${HOOK_SECRET}" \
    --data-binary @- \
    --connect-timeout 5 \
    --max-time 10)

HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
BODY=$(echo "$RESPONSE" | sed '$d')

if [ "$HTTP_CODE" = "200" ]; then
    log "AUTH SUCCESS: $USERNAME from $CLIENT_IP"
    exit 0
else
    log "AUTH FAILED: $USERNAME from $CLIENT_IP - HTTP $HTTP_CODE"
    exit 1
fi
