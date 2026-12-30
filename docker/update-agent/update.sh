#!/bin/bash
#
# update.sh - Resilient full-system updater for the EdgeGate.
#
# Runs on the HOST (invoked by the update-agent systemd service, or manually /
# by `vpnctl update`). It is intentionally decoupled from the docker-compose
# lifecycle so that rebuilding/restarting the backend or frontend mid-update
# cannot kill the update.
#
# Design goals:
#   * Never leave the system in a broken state ("cair no meio"):
#       - build images BEFORE stopping anything (a build failure changes nothing)
#       - no `docker compose down`  -> postgres/redis/traefik never blink
#       - health-gate after `up -d`, with automatic code rollback on failure
#   * Never destroy OpenVPN certificates/PKI:
#       - the openvpn_data named volume is never removed (no `down -v`, ever)
#       - assert ca.crt survives the update, restore from backup if it vanishes
#       - server.conf and PKI/ccd are preserved; only runtime scripts refresh
#
# Progress is written to $STATE_DIR/status.json (JSON, polled by the agent) and
# $STATE_DIR/update.log (human log). The frontend polls the agent, which serves
# these files, so progress stays visible even while the backend is rebuilding.
#
set -uo pipefail

# ==================== Configuration (overridable via env) ====================
INSTALL_DIR="${INSTALL_DIR:-/opt/edgegate}"
REPO_DIR="${REPO_DIR:-${INSTALL_DIR}/repo}"
GIT_REMOTE="${GIT_REMOTE:-https://github.com/7Calvin/edgegate.git}"
# App lives at the repo ROOT (empty). Set REPO_SUBDIR for a repo that nests the app.
REPO_SUBDIR="${REPO_SUBDIR:-}"
GIT_BRANCH="${GIT_BRANCH:-main}"
COMPOSE_FILE="${COMPOSE_FILE:-${INSTALL_DIR}/docker-compose.yml}"
ENV_FILE="${ENV_FILE:-${INSTALL_DIR}/config/.env}"
STATE_DIR="${STATE_DIR:-/var/lib/edgegate-update}"
BACKUP_DIR="${BACKUP_DIR:-${INSTALL_DIR}/backups}"
LOCK_FILE="${STATE_DIR}/update.lock"
STATUS_FILE="${STATE_DIR}/status.json"
LOG_FILE="${STATE_DIR}/update.log"
HEALTH_URL="${HEALTH_URL:-http://localhost/health}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-180}"   # seconds to wait for the stack to be healthy after up
OPENVPN_CONTAINER="${OPENVPN_CONTAINER:-edgegate-openvpn}"
BACKEND_CONTAINER="${BACKEND_CONTAINER:-edgegate-backend}"

# Services rebuilt on update. Postgres/redis/traefik are intentionally excluded
# so they never restart during an update.
BUILD_SERVICES="backend frontend nat-agent openvpn"

# Disk headroom required before building (MB), and what cleanup may keep.
MIN_FREE_MB="${MIN_FREE_MB:-3072}"
BUILD_CACHE_KEEP="${BUILD_CACHE_KEEP:-168h}"          # build cache younger than this survives a light cleanup
KEEP_BACKUPS_LOW_DISK="${KEEP_BACKUPS_LOW_DISK:-3}"   # pre-update backups kept when disk is short

# Inputs (from the agent, via env)
UPDATE_REF="${UPDATE_REF:-}"                       # tag/branch; empty => latest tag
DO_BACKUP="${DO_BACKUP:-1}"
RUN_MIGRATIONS="${RUN_MIGRATIONS:-1}"
JOB_ID="${JOB_ID:-manual-$(date -u +%Y%m%d%H%M%S)}"

mkdir -p "$STATE_DIR" "$BACKUP_DIR"

compose() { docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"; }

_json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# write_status <pct> <state> <message> [error]
write_status() {
    local pct="$1" state="$2" msg; msg="$(_json_escape "$3")"
    local err; err="$(_json_escape "${4:-}")"
    local now; now="$(date -u +%FT%TZ)"
    # Only replace status.json when the new one was written in full: on a full disk the
    # write fails and would otherwise leave an EMPTY status (the panel then shows "no
    # update has run"). Keeping the previous one lets the agent report the job as
    # interrupted at its last known step.
    if cat > "${STATUS_FILE}.tmp" 2>/dev/null <<EOF
{
  "job_id": "$(_json_escape "$JOB_ID")",
  "state": "$state",
  "pct": $pct,
  "message": "$msg",
  "error": "$err",
  "ref": "$(_json_escape "${UPDATE_REF:-latest}")",
  "updated_at": "$now"
}
EOF
    then
        mv -f "${STATUS_FILE}.tmp" "$STATUS_FILE"
    fi
    echo "[$(date -u +%T)] ${pct}% ${state}: $3${4:+ | ERROR: $4}" >> "$LOG_FILE" 2>/dev/null
}

fail() {
    write_status "${1:-100}" "failed" "${2:-Update failed}" "${3:-}"
    exit 1
}

# ==================== Single-instance lock ====================
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "Another update is already running" >&2
    exit 3
fi

: > "$LOG_FILE"   # fresh log per run
write_status 1 "running" "Starting update (job $JOB_ID)"

# ==================== Preflight ====================
write_status 3 "running" "Preflight checks..."

command -v docker >/dev/null 2>&1 || fail 3 "docker not found on host"
command -v git >/dev/null 2>&1 || fail 3 "git not found on host"

# ---------- Disk space: reclaim first, then guard ----------
# An update rebuilds four images while the old ones are still running, so it needs
# headroom. Running out mid-build used to leave the box half-updated (new files and
# VERSION on disk, old frontend image still serving). So: measure the tightest of the
# filesystems involved, and when it is below MIN_FREE_MB free what is safe to free —
# dangling images and build cache left by earlier updates, then old pre-update
# backups — BEFORE anything is changed. If that is still not enough, stop here with
# a message that says how much is missing; nothing has been touched yet.
DOCKER_ROOT="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null)"
[ -d "$DOCKER_ROOT" ] || DOCKER_ROOT=/var/lib/docker

free_mb() {   # smallest free space (MB) across install dir + docker/containerd stores
    local min="" d v
    for d in "$INSTALL_DIR" "$DOCKER_ROOT" /var/lib/containerd; do
        [ -d "$d" ] || continue
        v="$(df -Pm "$d" 2>/dev/null | awk 'NR==2{print $4}')"
        case "$v" in ''|*[!0-9]*) continue ;; esac
        if [ -z "$min" ] || [ "$v" -lt "$min" ]; then min="$v"; fi
    done
    echo "${min:-0}"
}

prune_old_backups() {   # keep the newest $1 pre-update backups
    local keep="$1" d
    ls -1dt "${BACKUP_DIR}"/pre-update-* 2>/dev/null | tail -n "+$((keep + 1))" | while read -r d; do
        [ -d "$d" ] || continue
        echo "Removing old backup $d ($(du -sm "$d" 2>/dev/null | cut -f1) MB)" >> "$LOG_FILE"
        rm -rf -- "$d"
    done
}

# reclaim_disk light|deep — only ever removes things docker can rebuild or that are
# superseded. Never `image prune -a` (base images may not be re-pullable on a box with
# broken DNS), never volumes, never anything a running container uses.
reclaim_disk() {
    local level="$1"
    docker image prune -f >> "$LOG_FILE" 2>&1 || true
    if [ "$level" = "deep" ]; then
        docker builder prune -af >> "$LOG_FILE" 2>&1 || true
        prune_old_backups "$KEEP_BACKUPS_LOW_DISK"
    else
        docker builder prune -f --filter "until=${BUILD_CACHE_KEEP}" >> "$LOG_FILE" 2>&1 || true
    fi
}

ensure_disk_space() {   # ensure_disk_space <pct>; returns 1 when still short
    local pct="$1" free
    free="$(free_mb)"
    echo "Disk: ${free} MB free (need ${MIN_FREE_MB} MB)" >> "$LOG_FILE"
    [ "$free" -ge "$MIN_FREE_MB" ] && return 0
    docker system df >> "$LOG_FILE" 2>&1 || true
    write_status "$pct" "running" "Low disk space (${free} MB free) — removing old images and build cache..."
    reclaim_disk light
    free="$(free_mb)"
    echo "Disk after light cleanup: ${free} MB free" >> "$LOG_FILE"
    [ "$free" -ge "$MIN_FREE_MB" ] && return 0
    reclaim_disk deep
    free="$(free_mb)"
    echo "Disk after deep cleanup: ${free} MB free" >> "$LOG_FILE"
    [ "$free" -ge "$MIN_FREE_MB" ]
}

if ! ensure_disk_space 3; then
    fail 3 "Not enough disk space to update: $(free_mb) MB free after removing old images, build cache and old backups; ${MIN_FREE_MB} MB needed. Free up or grow the disk and try again — nothing was changed."
fi

# Record whether OpenVPN currently has a CA, so we can prove it survives.
HAD_CA=0
if docker exec "$OPENVPN_CONTAINER" test -f /etc/openvpn/ca.crt 2>/dev/null; then
    HAD_CA=1
    echo "Preflight: OpenVPN CA present, will verify it survives the update" >> "$LOG_FILE"
fi

# ==================== Ensure repo checkout ====================
write_status 8 "running" "Preparing source checkout..."
if [ ! -d "$REPO_DIR/.git" ]; then
    echo "Cloning $GIT_REMOTE -> $REPO_DIR" >> "$LOG_FILE"
    git clone "$GIT_REMOTE" "$REPO_DIR" >> "$LOG_FILE" 2>&1 || fail 8 "git clone failed"
fi

cd "$REPO_DIR" || fail 8 "cannot enter repo dir"
PREV_SHA="$(git rev-parse HEAD 2>/dev/null || echo '')"
# Version currently installed (used to detect a rollback/downgrade below).
INSTALLED_VERSION="$(cat "${INSTALL_DIR}/VERSION" 2>/dev/null | tr -d '[:space:]')"

git fetch --tags --prune origin >> "$LOG_FILE" 2>&1 || fail 8 "git fetch failed"

# Resolve target ref: explicit ref, else latest semver-ish tag, else branch head.
TARGET_REF="$UPDATE_REF"
if [ -z "$TARGET_REF" ]; then
    TARGET_REF="$(git tag -l 'v*' --sort=-v:refname | head -n1)"
fi
if [ -z "$TARGET_REF" ]; then
    TARGET_REF="origin/${GIT_BRANCH}"
fi
UPDATE_REF="$TARGET_REF"

# Only chase the branch tip when we are explicitly tracking the branch. For a tag
# or a pinned commit — i.e. a rollback to an older version — a later
# `git pull --ff-only` would fast-forward the old tag back up to the branch tip and
# silently undo the rollback. So we pin (detached HEAD) unless the target IS the branch.
TRACK_BRANCH=0
case "$TARGET_REF" in
    "origin/${GIT_BRANCH}"|"${GIT_BRANCH}") TRACK_BRANCH=1 ;;
esac

# ==================== Backup (DB + OpenVPN PKI + config) ====================
if [ "$DO_BACKUP" = "1" ]; then
    write_status 12 "running" "Backing up database, PKI and config..."
    ts="$(date -u +%Y%m%d-%H%M%S)"
    bdir="${BACKUP_DIR}/pre-update-${ts}"
    mkdir -p "$bdir"

    # Postgres dump (best effort; container name from compose)
    if docker exec edgegate-postgres sh -c 'command -v pg_dump' >/dev/null 2>&1; then
        docker exec edgegate-postgres sh -c \
            'pg_dump -U "${POSTGRES_USER:-edgegate_admin}" "${POSTGRES_DB:-edgegate}"' \
            > "${bdir}/db.sql" 2>>"$LOG_FILE" || echo "WARN: db dump failed" >> "$LOG_FILE"
    fi

    # OpenVPN PKI/certs/ccd — the crown jewels. Tar them out of the volume.
    if [ "$HAD_CA" = "1" ]; then
        docker exec "$OPENVPN_CONTAINER" tar -czf - \
            -C /etc/openvpn ca.crt server.crt server.key ta.key dh.pem \
            server.conf ccd ipp.txt pki 2>/dev/null \
            > "${bdir}/openvpn-pki.tar.gz" 2>>"$LOG_FILE" \
            || echo "WARN: openvpn PKI backup partial" >> "$LOG_FILE"
    fi

    # Config (.env etc.)
    [ -d "${INSTALL_DIR}/config" ] && cp -a "${INSTALL_DIR}/config" "${bdir}/config" 2>>"$LOG_FILE"
    echo "$bdir" > "${STATE_DIR}/last-backup"
    echo "Backup stored at $bdir" >> "$LOG_FILE"
fi

# ==================== Checkout target ====================
write_status 20 "running" "Checking out ${UPDATE_REF}..."
git checkout -f "$UPDATE_REF" >> "$LOG_FILE" 2>&1 || fail 20 "git checkout $UPDATE_REF failed"
# Only fast-forward to the branch tip when tracking the branch — never for a tag or
# commit pin, or a rollback to an older tag would be undone (see TRACK_BRANCH above).
if [ "$TRACK_BRANCH" = "1" ]; then
    git pull --ff-only origin "$GIT_BRANCH" >> "$LOG_FILE" 2>&1 || true
fi
NEW_SHA="$(git rev-parse HEAD)"

if [ -n "$REPO_SUBDIR" ]; then if [ -n "$REPO_SUBDIR" ]; then SRC="${REPO_DIR}/${REPO_SUBDIR}"; else SRC="${REPO_DIR}"; fi; else SRC="${REPO_DIR}"; fi
[ -d "$SRC" ] || fail 20 "source subdir $SRC not found in repo"

# Detect a rollback: target VERSION older than the installed one (version-sorted).
TARGET_VERSION="$(cat "${SRC}/VERSION" 2>/dev/null | tr -d '[:space:]')"
IS_DOWNGRADE=0
if [ -n "$INSTALLED_VERSION" ] && [ -n "$TARGET_VERSION" ] && [ "$INSTALLED_VERSION" != "$TARGET_VERSION" ]; then
    lower="$(printf '%s\n%s\n' "$INSTALLED_VERSION" "$TARGET_VERSION" | sort -V | head -n1)"
    [ "$lower" = "$TARGET_VERSION" ] && IS_DOWNGRADE=1
fi
[ "$IS_DOWNGRADE" = "1" ] && echo "Rollback detected: v${INSTALLED_VERSION} -> v${TARGET_VERSION}" >> "$LOG_FILE"

# ==================== Rollback floor: the swanctl migration is one-way ====================
# v${SWANCTL_FLOOR} migrated the HOST IPsec daemon from legacy strongswan-starter to
# swanctl/vici. Rolling back below it would leave a swanctl-mode host running legacy
# code -> broken IPsec, and we do NOT auto-revert the daemon. Block it up front with a
# clear message (the user explicitly chose to treat this rollback as denied).
SWANCTL_FLOOR="${SWANCTL_FLOOR:-1.5.0}"
_ver_lt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]; }
_host_is_swanctl() { systemctl is-active --quiet strongswan 2>/dev/null && [ -S /var/run/charon.vici ]; }
if [ "$IS_DOWNGRADE" = "1" ] && [ -n "$TARGET_VERSION" ] \
   && _ver_lt "$TARGET_VERSION" "$SWANCTL_FLOOR" && _host_is_swanctl; then
    fail 20 "Rollback to v${TARGET_VERSION} is blocked: it predates the swanctl IPsec migration (v${SWANCTL_FLOOR}) and the host IPsec daemon cannot be auto-reverted to legacy strongSwan. Restore from a pre-swanctl backup, or revert the daemon manually per docs/ipsec-ha-failover.md, before installing an older version."
fi

# ==================== Sync application files ====================
# NOTE: docker-compose.yml and config/.env are NOT synced here — structural
# compose changes go through install.sh. This keeps the openvpn_data volume
# definition (and thus the certs) untouched by construction.
write_status 30 "running" "Syncing application files..."
rsync -a --delete --exclude='node_modules' --exclude='dist' --exclude='.next' \
    "${SRC}/frontend/" "${INSTALL_DIR}/frontend/" >> "$LOG_FILE" 2>&1 || fail 30 "frontend sync failed"
rsync -a --delete --exclude='__pycache__' --exclude='*.pyc' --exclude='.pytest_cache' \
    "${SRC}/backend/" "${INSTALL_DIR}/backend/" >> "$LOG_FILE" 2>&1 || fail 30 "backend sync failed"
rsync -a --delete "${SRC}/docker/" "${INSTALL_DIR}/docker/" >> "$LOG_FILE" 2>&1 || fail 30 "docker sync failed"
[ -f "${SRC}/VERSION" ] && cp -f "${SRC}/VERSION" "${INSTALL_DIR}/VERSION"

# ==================== Auto-migrate host IPsec to swanctl/vici ====================
# The synced backend/agent code speaks swanctl, which needs the host strongSwan in
# swanctl mode (not the legacy strongswan-starter). Switch it idempotently NOW, before
# rebuilding the containers. The backend regenerates the swanctl config from the DB on
# its next apply, so existing tunnels migrate automatically (the DB is the source of
# truth — no ipsec.conf parsing needed). Never fatal: IPsec is one subsystem.
_refresh_ipsec_agent() {
    # The ipsec-agent runs from ${INSTALL_DIR}/ipsec-agent (a host service), which the
    # file sync does NOT touch. Adopt the just-synced swanctl version + restart it.
    local src="${INSTALL_DIR}/docker/ipsec-agent/app.py"
    local dst="${INSTALL_DIR}/ipsec-agent/app.py"
    if [ -f "$src" ] && [ -d "${INSTALL_DIR}/ipsec-agent" ] && ! cmp -s "$src" "$dst" 2>/dev/null; then
        cp -f "$src" "${dst}.new" && mv -f "${dst}.new" "$dst" \
            && systemctl restart ipsec-agent >> "$LOG_FILE" 2>&1 \
            && echo "ipsec-agent refreshed to swanctl" >> "$LOG_FILE" || true
    fi
}
ensure_swanctl_mode() {
    if systemctl is-active --quiet strongswan 2>/dev/null && [ -S /var/run/charon.vici ]; then
        # Already swanctl: keep the legacy starter masked, refresh the agent code.
        systemctl is-enabled strongswan-starter 2>/dev/null | grep -q masked \
            || systemctl mask strongswan-starter >> "$LOG_FILE" 2>&1 || true
        _refresh_ipsec_agent
        return 0
    fi
    write_status 38 "running" "Migrating host IPsec to swanctl/vici..."
    if ! command -v swanctl >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q strongswan-swanctl charon-systemd \
            >> "$LOG_FILE" 2>&1 || { echo "WARN: swanctl package install failed" >> "$LOG_FILE"; return 1; }
    fi
    # Stop + MASK the legacy starter (else `ipsec` CLI / backend polls auto-restart it
    # and it fights swanctl for the vici socket); kill any orphan legacy charon on 500/4500.
    systemctl stop strongswan-starter >> "$LOG_FILE" 2>&1 || true
    systemctl mask strongswan-starter >> "$LOG_FILE" 2>&1 || true
    pkill -9 -f '/usr/lib/ipsec/' 2>/dev/null || true
    sleep 1
    systemctl enable strongswan >> "$LOG_FILE" 2>&1 || true
    systemctl restart strongswan >> "$LOG_FILE" 2>&1 || true   # (re)creates /var/run/charon.vici
    sleep 3
    _refresh_ipsec_agent
    if [ -S /var/run/charon.vici ] && swanctl --stats >/dev/null 2>&1; then
        echo "Host migrated to swanctl mode (vici up)" >> "$LOG_FILE"
        return 0
    fi
    echo "WARN: swanctl mode not confirmed after switch" >> "$LOG_FILE"
    return 1
}
ensure_swanctl_mode || echo "WARN: ensure_swanctl_mode non-zero — IPsec may need manual attention" >> "$LOG_FILE"

# ==================== Self-heal strongSwan retransmit + retry tuning ====================
# retry_initiate_interval makes charon re-attempt a lost negotiation instead of parking the
# tunnel down until a manual initiate: a dead peer / WAN drop otherwise exhausts the
# retransmits and charon gives up ("establishing IKE_SA failed, peer not responding"), so
# the tunnel never recovers on its own. install.sh adds it on fresh installs; older boxes
# only have the retransmit_* tuning, so re-assert the full set here idempotently on every
# update. Non-disruptive: --reload-settings re-reads strongswan.conf without dropping SAs.
tune_strongswan_conf() {
    [ -f /etc/strongswan.conf ] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    local changed
    changed="$(python3 - <<'PYEOF' 2>/dev/null || true
p = "/etc/strongswan.conf"
s = open(p).read()
if "charon {" in s:
    settings = [
        ("retransmit_timeout", "2.0"),
        ("retransmit_base", "1.6"),
        ("retransmit_tries", "4"),
        ("retry_initiate_interval", "60"),
    ]
    inject = "".join("\t%s = %s\n" % (k, v) for k, v in settings if k not in s)
    if inject:
        open(p, "w").write(s.replace("charon {\n", "charon {\n" + inject, 1))
        print("changed")
PYEOF
)"
    if [ "$changed" = "changed" ]; then
        write_status 39 "running" "Tuning strongSwan (retry_initiate_interval)..."
        swanctl --reload-settings >> "$LOG_FILE" 2>&1 || true
        echo "strongswan.conf tuned (retry_initiate_interval + retransmit) and reloaded" >> "$LOG_FILE"
    fi
}
tune_strongswan_conf || true

# ==================== Self-heal route-based XFRM boot-race (v2.2.0+) ====================
# Route-based conns bind the CHILD_SA to an XFRM interface eg-<if_id>. On boot the peer
# brings the tunnel up (charon --load-all + start_action=start, and the FortiGate also
# initiates) BEFORE the ipsec-agent creates eg-*, so updown fails ("Cannot find device
# eg-NNNN"), the route never installs and traffic blackholes ("online" but dead) until a
# manual restart. Fix: an idempotent oneshot that recreates eg-* from conf.d, ordered
# Before=strongswan.service. install.sh adds it on fresh installs; re-assert here so the
# existing fleet gets it on update (update.sh does not re-run install.sh). Never fatal.
ensure_edgegate_xfrm() {
    local src="${INSTALL_DIR}/docker/ipsec-agent/edgegate-xfrm.sh"
    local svc="${INSTALL_DIR}/docker/ipsec-agent/edgegate-xfrm.service"
    [ -f "$src" ] && [ -f "$svc" ] || return 0
    mkdir -p /opt/edgegate/ipsec-agent
    install -m 0755 "$src" /opt/edgegate/ipsec-agent/edgegate-xfrm.sh
    install -m 0644 "$svc" /etc/systemd/system/edgegate-xfrm.service
    mkdir -p /etc/systemd/system/strongswan.service.d
    printf '[Unit]\nAfter=edgegate-xfrm.service\nWants=edgegate-xfrm.service\n' \
        > /etc/systemd/system/strongswan.service.d/10-edgegate-xfrm.conf
    systemctl daemon-reload >> "$LOG_FILE" 2>&1 || true
    systemctl enable edgegate-xfrm.service >> "$LOG_FILE" 2>&1 || true
    # Create the interfaces now too, so this update already protects without waiting for a
    # reboot (idempotent: a no-op if they already exist).
    systemctl start edgegate-xfrm.service >> "$LOG_FILE" 2>&1 || true
    echo "edgegate-xfrm oneshot installed/enabled (route-based boot-race fix)" >> "$LOG_FILE"
}
ensure_edgegate_xfrm || true

# ==================== Repair the traefik update-agent bind-mount (reboot-safety) ====
# Old installs (<=1.4.3) bind-mounted docker/traefik/dynamic/update-agent.yml into
# traefik. update.sh --delete wiped the host file; on the next reboot Docker recreated
# the path as a DIRECTORY -> traefik can't mount a dir where a file goes -> exit 127 ->
# whole web down. The compose is NOT synced by updates, so fix it surgically here: drop
# the fragile bind-mount (the traefik_dynamic named volume already carries the dynamic
# config). Idempotent — a no-op once removed. Recreates traefik so a currently-crashed
# one recovers and the change takes effect immediately.
fix_traefik_bindmount() {
    local cf="$COMPOSE_FILE"
    if grep -q 'dynamic/update-agent.yml:/etc/traefik/dynamic/update-agent.yml' "$cf" 2>/dev/null; then
        write_status 42 "running" "Repairing traefik bind-mount (reboot-safety)..."
        cp "$cf" "${cf}.bak-bindmount-$(date -u +%Y%m%d%H%M%S)" 2>/dev/null || true
        sed -i '\#dynamic/update-agent.yml:/etc/traefik/dynamic/update-agent.yml#d' "$cf"
        rm -rf "${INSTALL_DIR}/docker/traefik/dynamic/update-agent.yml"
        compose up -d traefik >> "$LOG_FILE" 2>&1 || true
        echo "Removed fragile update-agent.yml bind-mount from compose (reboot-safe now)" >> "$LOG_FILE"
    fi
}
fix_traefik_bindmount || true

# ==================== Self-heal the update-agent traefik route ====================
# The /update-agent/status route (frontend polls it for live progress) lives in the
# traefik_dynamic volume, NOT bind-mounted. If the volume ever loses it (traefik
# recreation / volume reset), progress polling silently breaks: the frontend gets the
# SPA HTML instead of JSON and hangs on "Reiniciando serviços…". Re-assert it here when
# missing so every update is self-healing. Idempotent; never fatal.
ensure_update_agent_route() {
    docker exec edgegate-traefik test -f /etc/traefik/dynamic/update-agent.yml 2>/dev/null && return 0
    write_status 43 "running" "Restoring update-agent progress route..."
    local ua_ip ua_token f
    ua_ip="$(ip -4 addr show scope global 2>/dev/null | grep inet | head -1 | awk '{print $2}' | cut -d/ -f1)"
    ua_ip="${ua_ip:-172.17.0.1}"
    ua_token="${UPDATE_AGENT_TOKEN:-}"
    [ -z "$ua_token" ] && [ -f "${INSTALL_DIR}/update-agent.token" ] && ua_token="$(cat "${INSTALL_DIR}/update-agent.token")"
    if [ -z "$ua_token" ]; then
        echo "WARN: update-agent token not found; skipping route restore" >> "$LOG_FILE"
        return 0
    fi
    f="$(mktemp)"
    cat > "$f" <<YAML
# Auto-restored by update.sh (self-heal) so live update progress keeps working.
http:
  routers:
    update-agent-status:
      rule: "PathPrefix(\`/update-agent/status\`) && Method(\`GET\`)"
      entrypoints: [websecure]
      tls: {}
      priority: 100
      service: update-agent
      middlewares: [update-agent-strip, update-agent-auth]
    update-agent-status-http:
      rule: "PathPrefix(\`/update-agent/status\`) && Method(\`GET\`)"
      entrypoints: [web]
      priority: 100
      service: update-agent
      middlewares: [update-agent-strip, update-agent-auth]
  services:
    update-agent:
      loadBalancer:
        servers:
          - url: "http://${ua_ip}:8102"
  middlewares:
    update-agent-strip:
      stripPrefix:
        prefixes: ["/update-agent"]
    update-agent-auth:
      headers:
        customRequestHeaders:
          Authorization: "Bearer ${ua_token}"
YAML
    if docker cp "$f" edgegate-traefik:/etc/traefik/dynamic/update-agent.yml >> "$LOG_FILE" 2>&1; then
        echo "Restored update-agent route into traefik (${ua_ip}:8102)" >> "$LOG_FILE"
    else
        echo "WARN: failed to restore update-agent route" >> "$LOG_FILE"
    fi
    rm -f "$f"
}
ensure_update_agent_route || true

# ==================== Build BEFORE touching running containers ====================
# If a build fails here, nothing has been stopped or recreated yet.

# Put the previous source tree (and VERSION) back, so a failed build does not leave
# new files next to old containers — the "panel says new version, UI is the old one"
# state. Only when the repo's previous commit really is the installed version (on a
# freshly cloned repo it is not, and syncing it back would be a different version).
restore_previous_source() {
    [ -n "$PREV_SHA" ] && [ "$PREV_SHA" != "$NEW_SHA" ] || return 1
    local pv
    pv="$(cd "$REPO_DIR" && git show "${PREV_SHA}:${REPO_SUBDIR:+${REPO_SUBDIR}/}VERSION" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$pv" ] && [ "$pv" = "$INSTALLED_VERSION" ] || return 1
    ( cd "$REPO_DIR" && git checkout -f "$PREV_SHA" >> "$LOG_FILE" 2>&1 ) || return 1
    rsync -a --delete --exclude='node_modules' --exclude='dist' --exclude='.next' \
        "${SRC}/frontend/" "${INSTALL_DIR}/frontend/" >> "$LOG_FILE" 2>&1 || return 1
    rsync -a --delete --exclude='__pycache__' --exclude='*.pyc' --exclude='.pytest_cache' \
        "${SRC}/backend/" "${INSTALL_DIR}/backend/" >> "$LOG_FILE" 2>&1 || return 1
    rsync -a --delete "${SRC}/docker/" "${INSTALL_DIR}/docker/" >> "$LOG_FILE" 2>&1 || return 1
    [ -f "${SRC}/VERSION" ] && cp -f "${SRC}/VERSION" "${INSTALL_DIR}/VERSION"
    echo "Source tree restored to v${pv} (${PREV_SHA:0:8})" >> "$LOG_FILE"
}

# --pull refreshes the base images (python, node, nginx, alpine) so security fixes in
# them reach boxes that would otherwise keep the copy cached at install time forever.
# If the registry cannot be reached (offline box, broken DNS) fall back to the cached
# bases rather than failing the update.
build_images() {
    compose build --pull $BUILD_SERVICES >> "$LOG_FILE" 2>&1 && return 0
    echo "Build with --pull failed; retrying with cached base images" >> "$LOG_FILE"
    compose build $BUILD_SERVICES >> "$LOG_FILE" 2>&1
}

# Re-check right before building: the backup and the checkout above used disk too.
ensure_disk_space 44 || echo "WARN: below ${MIN_FREE_MB} MB free before build ($(free_mb) MB) — trying anyway" >> "$LOG_FILE"

write_status 45 "running" "Building images (this can take a few minutes)..."
if ! build_images; then
    # One retry after freeing everything that can be freed: a build that died for lack
    # of space (or on a corrupt cache layer) usually passes on a clean cache.
    left_mb="$(free_mb)"
    reclaim_disk deep     # first, so the log/status writes below have room on a full disk
    echo "Build failed (${left_mb} MB were left). Cleaned up; retrying once..." >> "$LOG_FILE"
    write_status 47 "running" "Build failed — freed disk space, retrying once..."
    echo "Disk before retry: $(free_mb) MB free" >> "$LOG_FILE"
    if ! build_images; then
        # A build that ran out of space leaves the disk at ~0: at that point neither the
        # log, nor status.json, nor the git checkout that restores the previous source
        # can be written. Measure first (the log may not have recorded the error), then
        # free the failed build's leftovers BEFORE doing anything else.
        left_mb="$(free_mb)"
        reclaim_disk deep
        why="Image build failed"
        if [ "$left_mb" -lt 300 ] || tail -n 200 "$LOG_FILE" | grep -qi 'no space left on device'; then
            why="Image build failed: disk full (${left_mb} MB left during the build, $(free_mb) MB free after cleanup)"
        fi
        if restore_previous_source; then
            fail 45 "${why} — previous version restored, no containers were changed, system still running"
        fi
        fail 45 "${why} — no containers were changed, system still running"
    fi
fi

# ==================== Apply (recreate changed containers, no down) ====================
write_status 62 "running" "Applying update (recreating containers)..."
compose up -d $BUILD_SERVICES >> "$LOG_FILE" 2>&1 || fail 62 "docker compose up failed"

# ==================== OpenVPN safety: certs must have survived ====================
write_status 70 "running" "Verifying OpenVPN certificates..."
if [ "$HAD_CA" = "1" ]; then
    ok=0
    for _ in $(seq 1 15); do
        if docker exec "$OPENVPN_CONTAINER" test -f /etc/openvpn/ca.crt 2>/dev/null; then ok=1; break; fi
        sleep 2
    done
    if [ "$ok" != "1" ]; then
        echo "CRITICAL: OpenVPN CA missing after update! Restoring from backup..." >> "$LOG_FILE"
        if [ -f "${bdir:-}/openvpn-pki.tar.gz" ]; then
            docker exec -i "$OPENVPN_CONTAINER" tar -xzf - -C /etc/openvpn \
                < "${bdir}/openvpn-pki.tar.gz" >> "$LOG_FILE" 2>&1 || true
            docker restart "$OPENVPN_CONTAINER" >> "$LOG_FILE" 2>&1 || true
        fi
        fail 70 "OpenVPN CA was lost during update; attempted restore from backup — verify VPN manually"
    fi
    echo "OpenVPN CA verified intact." >> "$LOG_FILE"
fi
# Runtime scripts refresh automatically via start.sh (code, not data). server.conf
# is preserved; use the 'regenerate config' action to rebuild it explicitly.

# ==================== Database migrations ====================
if [ "$RUN_MIGRATIONS" = "1" ] && [ "$IS_DOWNGRADE" = "1" ]; then
    # Rollback: the DB schema is newer than the target code. We do NOT auto-downgrade
    # (that would drop columns/tables and lose data). Additive migrations are
    # backward-compatible, so the older code runs fine against the newer schema. The
    # pre-update dump is kept for a manual restore if a hard downgrade is ever needed.
    write_status 78 "running" "Rollback — leaving DB schema as-is (forward-compatible); skipping migrations"
    echo "Downgrade to v${TARGET_VERSION}: DB schema left untouched. Pre-update dump: ${bdir:-N/A}" >> "$LOG_FILE"
elif [ "$RUN_MIGRATIONS" = "1" ]; then
    write_status 78 "running" "Running database migrations..."
    # Wait for backend container to be up enough to run alembic.
    for _ in $(seq 1 20); do
        docker exec "$BACKEND_CONTAINER" sh -c 'command -v alembic' >/dev/null 2>&1 && break
        sleep 2
    done
    if ! docker exec "$BACKEND_CONTAINER" alembic upgrade head >> "$LOG_FILE" 2>&1; then
        echo "WARN: alembic upgrade failed" >> "$LOG_FILE"
        # Migrations failing is serious; trigger rollback path below by failing health.
    fi
fi

# ==================== Health gate ====================
# BEGIN health-gate
# The gate must look at the BACKEND itself. `curl -f http://localhost/health` alone
# proves nothing: while the backend is down or still starting, traefik has no route for
# it and the request falls through to the frontend, which answers 200 (SPA fallback) or
# a redirect to https — so a broken backend used to pass and never trigger the rollback.
#   1. backend: its own docker healthcheck (or /health inside the container if the
#      image has none);
#   2. edge: traefik answers on $HEALTH_URL (200, or a redirect to https).
backend_healthy() {
    local hs
    hs="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$BACKEND_CONTAINER" 2>/dev/null)"
    case "$hs" in
        healthy) return 0 ;;
        none) docker exec "$BACKEND_CONTAINER" python -c \
                "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://localhost:8000/health', timeout=5).status == 200 else 1)" \
                >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}
edge_healthy() {
    case "$(curl -ksS -o /dev/null -w '%{http_code}' --max-time 5 "$HEALTH_URL" 2>/dev/null)" in
        200|301|302|307|308) return 0 ;;
        *) return 1 ;;
    esac
}
stack_healthy() { backend_healthy && edge_healthy; }
# END health-gate

write_status 85 "running" "Waiting for services to become healthy..."
healthy=0
deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
while [ "$(date +%s)" -lt "$deadline" ]; do
    if stack_healthy; then healthy=1; break; fi
    sleep 3
done

if [ "$healthy" != "1" ]; then
    # ---------- Automatic rollback to previous code ----------
    write_status 88 "running" "Unhealthy after update — rolling back to previous version..."
    if [ -n "$PREV_SHA" ]; then
        ( cd "$REPO_DIR" && git checkout -f "$PREV_SHA" >> "$LOG_FILE" 2>&1 ) || true
        rsync -a --delete --exclude='node_modules' --exclude='dist' \
            "${SRC}/frontend/" "${INSTALL_DIR}/frontend/" >> "$LOG_FILE" 2>&1 || true
        rsync -a --delete --exclude='__pycache__' --exclude='*.pyc' \
            "${SRC}/backend/" "${INSTALL_DIR}/backend/" >> "$LOG_FILE" 2>&1 || true
        rsync -a --delete "${SRC}/docker/" "${INSTALL_DIR}/docker/" >> "$LOG_FILE" 2>&1 || true
        # VERSION too — otherwise the panel reports the version that was just rolled back.
        [ -f "${SRC}/VERSION" ] && cp -f "${SRC}/VERSION" "${INSTALL_DIR}/VERSION"
        compose build $BUILD_SERVICES >> "$LOG_FILE" 2>&1 || true
        compose up -d $BUILD_SERVICES >> "$LOG_FILE" 2>&1 || true
        # Re-check health after rollback
        rb_deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
        rb_ok=0
        while [ "$(date +%s)" -lt "$rb_deadline" ]; do
            stack_healthy && { rb_ok=1; break; }
            sleep 3
        done
        if [ "$rb_ok" = "1" ]; then
            write_status 100 "rolled_back" \
                "Update failed health check; rolled back to previous version successfully"
            exit 2
        fi
    fi
    fail 90 "Update failed and rollback did not restore health — check ${LOG_FILE} and backup ${bdir:-N/A}"
fi

# ==================== Success ====================
# NOTE: the update-agent and this script are refreshed OUT-OF-BAND by systemd, not
# from here. An `update-agent-refresh.path` unit watches the synced agent code
# (${INSTALL_DIR}/docker/update-agent) and restarts the agent — after any in-flight
# update finishes — so its ExecStartPre re-adopts the deployed version. Keeping the
# refresh in systemd (which survives rollbacks, unlike this script) means a rollback
# through an older version and back never strands the agent on stale code.

# The images this update replaced are now dangling, and each update leaves build
# cache behind: drop both so disk use stays flat from one update to the next. Recent
# cache is kept so the next build is still fast. Never fatal.
write_status 97 "running" "Cleaning up old images..."
reclaim_disk light
echo "Disk after update: $(free_mb) MB free" >> "$LOG_FILE"

NEW_VERSION="$(cat "${INSTALL_DIR}/VERSION" 2>/dev/null | tr -d '[:space:]')"
write_status 100 "done" "Update complete${NEW_VERSION:+ — now on v${NEW_VERSION}} (${NEW_SHA:0:8})"
exit 0
