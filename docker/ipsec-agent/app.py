#!/usr/bin/env python3
"""
IPsec Agent - runs on the HOST to drive strongSwan via **swanctl/vici**.

Provides a small REST API the backend uses to control IPsec tunnels. Migrated
from the legacy stroke/`ipsec` CLI to swanctl: config lives in
/etc/swanctl/conf.d/, loaded with `swanctl --load-all`; status comes from
`swanctl --list-sas`. Endpoint NAMES are kept stable so the backend mapping is
unchanged; only the implementation underneath switched to swanctl.
"""
import os
import glob
import hmac
import time
import ipaddress
import threading
import subprocess
import logging
from flask import Flask, jsonify, request

app = Flask(__name__)
logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

AUTH_TOKEN = os.environ.get('IPSEC_AGENT_TOKEN', 'changeme-ipsec-token')
SWANCTL_DIR = os.environ.get('SWANCTL_CONFD', '/etc/swanctl/conf.d')
MANAGED_FILE = os.path.join(SWANCTL_DIR, 'edgegate.conf')
STRONGSWAN_SERVICE = os.environ.get('STRONGSWAN_SERVICE', 'strongswan')

# ---- route-based (XFRM interface) support ----
RB_IFACE_PREFIX = os.environ.get('RB_IFACE_PREFIX', 'eg-')
RB_UPDOWN = os.environ.get('RB_UPDOWN', '/etc/swanctl/rb-updown.sh')
RB_METRICS = os.environ.get('RB_METRICS', '/etc/swanctl/rb-metrics.env')
RB_XFRM_MTU = os.environ.get('RB_XFRM_MTU', '1400')


# ==================== boot-race self-heal: install the XFRM oneshot ====================
# Route-based conns bind the CHILD_SA to an XFRM interface eg-<if_id>. On boot the peer
# brings the tunnel up (charon ExecStartPost `swanctl --load-all` + start_action=start, and
# the FortiGate also initiates) BEFORE this agent creates eg-* (those are created on
# /routebased/apply, which only runs once the backend is up ~30s in). updown then fails with
# `Cannot find device eg-NNNN`, the route never installs and traffic blackholes ("online" but
# dead) until a manual restart. The fix is a tiny oneshot (edgegate-xfrm.service, ordered
# Before=strongswan.service) that recreates eg-<if_id> from conf.d before charon loads conns.
#
# We install it from HERE (agent startup) because the agent is reliably refreshed+restarted
# on every update (update.sh `_refresh_ipsec_agent`) -- unlike update.sh itself, which cannot
# self-update mid-run. So this closes the delivery gap: a box updating to this version gets
# the oneshot installed immediately, and boots clean thereafter. The script body is kept
# byte-identical to docker/ipsec-agent/edgegate-xfrm.sh (install.sh installs that on fresh
# installs); if you edit one, edit the other.
XFRM_ONESHOT_SCRIPT = '/opt/edgegate/ipsec-agent/edgegate-xfrm.sh'
XFRM_ONESHOT_UNIT = '/etc/systemd/system/edgegate-xfrm.service'
XFRM_ONESHOT_DROPIN = '/etc/systemd/system/strongswan.service.d/10-edgegate-xfrm.conf'

_XFRM_SCRIPT_BODY = """#!/bin/sh
# edgegate-xfrm.sh - recreate route-based XFRM interfaces BEFORE strongSwan loads conns.
#
# Fixes the boot race (v2.2.0 route-based IPsec): on boot the peer brings the tunnel up
# (strongswan ExecStartPost `swanctl --load-all` + start_action=start, and the FortiGate
# also initiates) BEFORE the ipsec-agent creates the eg-* XFRM interfaces. The CHILD_SA
# updown then fails with `Cannot find device "eg-NNNN"`, the route never installs, and
# traffic blackholes ("established/online" but dead) until a manual tunnel restart.
#
# Creating the interfaces up-front, ordered Before=strongswan.service, lets the very first
# CHILD_SA install its route via updown. Idempotent; reads the same conf.d charon loads,
# so it stays in sync automatically (no separate spec file to maintain).
CONF_DIR=/etc/swanctl/conf.d
MTU="${RB_XFRM_MTU:-1400}"

log() { logger -t edgegate-xfrm "$*" 2>/dev/null || true; echo "edgegate-xfrm: $*"; }

PHYS="$(ip -o -4 route show default 2>/dev/null | awk '{print $5; exit}')"
[ -n "$PHYS" ] || PHYS=ens5

# Distinct if_id values from the route-based connections (eg-<if_id> = XFRM ifname).
IFIDS="$(grep -rhoE 'if_id_(in|out) = [0-9]+' "$CONF_DIR" 2>/dev/null | grep -oE '[0-9]+' | sort -un)"
if [ -z "$IFIDS" ]; then
    log "no route-based if_id in $CONF_DIR - nothing to do"
    exit 0
fi

for IFID in $IFIDS; do
    NAME="eg-$IFID"
    if ip link show "$NAME" >/dev/null 2>&1; then
        log "$NAME already present"
    elif ip link add "$NAME" type xfrm if_id "$IFID" dev "$PHYS" 2>/dev/null; then
        log "created $NAME (if_id=$IFID dev=$PHYS)"
    else
        log "FAILED to create $NAME (if_id=$IFID dev=$PHYS)"
        continue
    fi
    ip link set "$NAME" up 2>/dev/null || true
    ip link set "$NAME" mtu "$MTU" 2>/dev/null || true
done
log "done (phys=$PHYS mtu=$MTU)"
exit 0
"""

_XFRM_UNIT_BODY = """[Unit]
Description=EdgeGate route-based XFRM interfaces (pre-strongSwan)
Documentation=https://github.com/7Calvin/edgegate
After=network-online.target
Wants=network-online.target
# Must run before charon loads conns, so the first CHILD_SA can install its route.
Before=strongswan.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/opt/edgegate/ipsec-agent/edgegate-xfrm.sh

[Install]
WantedBy=multi-user.target
"""

_XFRM_DROPIN_BODY = "[Unit]\nAfter=edgegate-xfrm.service\nWants=edgegate-xfrm.service\n"


def _write_if_changed(path, content, mode):
    try:
        with open(path) as f:
            if f.read() == content:
                return False
    except OSError:
        pass
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, exist_ok=True)
    with open(path, 'w') as f:
        f.write(content)
    os.chmod(path, mode)
    return True


def ensure_xfrm_boot_oneshot():
    """Install + enable the edgegate-xfrm oneshot (idempotent). Runs at agent startup so the
    fix reaches the whole fleet via the reliable agent-refresh path. Never fatal."""
    try:
        changed = _write_if_changed(XFRM_ONESHOT_SCRIPT, _XFRM_SCRIPT_BODY, 0o755)
        changed = _write_if_changed(XFRM_ONESHOT_UNIT, _XFRM_UNIT_BODY, 0o644) or changed
        changed = _write_if_changed(XFRM_ONESHOT_DROPIN, _XFRM_DROPIN_BODY, 0o644) or changed
        if changed:
            subprocess.run(['systemctl', 'daemon-reload'], check=False,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        subprocess.run(['systemctl', 'enable', 'edgegate-xfrm.service'], check=False,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        # Create the interfaces now too (idempotent) so this update already protects without
        # waiting for the next reboot.
        subprocess.run(['systemctl', 'start', 'edgegate-xfrm.service'], check=False,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        logger.info("edgegate-xfrm oneshot ensured (changed=%s)", changed)
    except Exception as e:  # noqa: BLE001
        logger.warning("ensure_xfrm_boot_oneshot failed: %s", e)


# Run at import so it executes under gunicorn (imports app:app), not just `python app.py`.
ensure_xfrm_boot_oneshot()


def reclaim_docker_disk_if_low(min_free_mb=4096):
    """Free dangling images + build cache when the docker disk is short. Transitional:
    update.sh does this itself from v2.3.3 on, but an update runs the update.sh of the
    version being LEFT, so a box coming from an older version would build the new images
    without any cleanup. This agent is refreshed and restarted by every updater right
    before the image build, so doing it here covers that one hop. Only removes what
    docker can rebuild; once per restart (not per gunicorn worker); never fatal."""
    try:
        import fcntl
        import shutil
        import time
        if not shutil.which('docker'):
            return
        stamp = '/run/edgegate-disk-reclaim.stamp'
        with open(stamp, 'a+') as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            f.seek(0)
            try:
                if time.time() - float(f.read().strip() or 0) < 300:
                    return
            except ValueError:
                pass
            free = min(shutil.disk_usage(d).free for d in ('/var/lib/docker', '/var/lib/containerd', '/opt/edgegate')
                       if os.path.isdir(d)) // (1024 * 1024)
            if free < min_free_mb:
                for cmd in (['docker', 'image', 'prune', '-f'], ['docker', 'builder', 'prune', '-f']):
                    subprocess.run(cmd, check=False, timeout=180,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                logger.info("Low disk (%d MB free): pruned dangling images and build cache", free)
            f.seek(0)
            f.truncate()
            f.write(str(time.time()))
    except Exception as e:  # noqa: BLE001
        logger.warning("reclaim_docker_disk_if_low failed: %s", e)


reclaim_docker_disk_if_low()


def harden_agent_units():
    """Move the agents' API tokens out of their systemd unit files. The units are
    world-readable (and `systemctl show` hands Environment= to any local user), so any
    account on the host could read the tokens that drive IPsec and the updater as root.
    They go into root-only EnvironmentFiles instead. Runs here because updates do not
    re-run install.sh; idempotent, never fatal, and never leaves a unit without a token
    (the env file is written and read back before the unit is touched)."""
    import fcntl
    import re
    units = (
        ('/etc/systemd/system/ipsec-agent.service', 'IPSEC_AGENT_TOKEN', '/opt/edgegate/ipsec-agent.env'),
        ('/etc/systemd/system/update-agent.service', 'UPDATE_AGENT_TOKEN', '/opt/edgegate/update-agent.env'),
    )
    try:
        with open('/run/edgegate-harden.lock', 'a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            changed = False
            for unit, var, envfile in units:
                try:
                    with open(unit) as f:
                        body = f.read()
                except OSError:
                    continue
                m = re.search(r'^Environment="?%s=([^"\n]*)"?[ \t]*$' % var, body, re.M)
                if not m:
                    continue  # already migrated (or not ours)
                token = m.group(1)
                if not re.fullmatch(r'[A-Za-z0-9._+/=-]{8,}', token):
                    logger.warning("harden_agent_units: unexpected token format in %s, left as is", unit)
                    continue
                fd = os.open(envfile + '.tmp', os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, 'w') as f:
                    f.write('%s=%s\n' % (var, token))
                os.chmod(envfile + '.tmp', 0o600)
                os.replace(envfile + '.tmp', envfile)
                with open(envfile) as f:
                    if f.read().strip() != '%s=%s' % (var, token):
                        continue
                new_body = body[:m.start()] + 'EnvironmentFile=%s' % envfile + body[m.end():]
                with open(unit + '.tmp', 'w') as f:
                    f.write(new_body)
                os.chmod(unit + '.tmp', 0o644)
                os.replace(unit + '.tmp', unit)
                changed = True
                logger.info("Moved %s out of %s into %s (0600)", var, unit, envfile)
            if changed:
                subprocess.run(['systemctl', 'daemon-reload'], check=False,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception as e:  # noqa: BLE001
        logger.warning("harden_agent_units failed: %s", e)


harden_agent_units()


def check_auth():
    # Constant-time comparison to avoid a token timing side-channel.
    header = request.headers.get('Authorization', '')
    prefix = 'Bearer '
    if not header.startswith(prefix):
        return False
    return hmac.compare_digest(header[len(prefix):], AUTH_TOKEN)


def _strip_plugin_noise(text: str) -> str:
    """swanctl's CLI prints 'plugin 'X' failed to load' lines to stderr for
    optional plugins that aren't installed. They're cosmetic — drop them."""
    if not text:
        return text
    return "\n".join(
        l for l in text.splitlines()
        if "failed to load" not in l or "plugin" not in l
    ).strip()


def run_swanctl(args):
    """Run a swanctl command and return a normalized result dict."""
    try:
        cmd = ['swanctl'] + args
        logger.info("Running: %s", ' '.join(cmd))
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        stdout = r.stdout or ''
        stderr = _strip_plugin_noise(r.stderr or '')
        return {
            'success': r.returncode == 0,
            'stdout': stdout,
            'stderr': stderr,
            'output': (stdout + ('\n' + stderr if stderr else '')).strip(),
            'returncode': r.returncode,
        }
    except subprocess.TimeoutExpired:
        return {'success': False, 'output': 'Command timed out', 'returncode': -1}
    except FileNotFoundError:
        return {'success': False, 'output': 'swanctl command not found', 'returncode': -1}
    except Exception as e:  # noqa: BLE001
        return {'success': False, 'output': str(e), 'returncode': -1}


@app.route('/health', methods=['GET'])
def health():
    r = run_swanctl(['--stats'])
    return jsonify({
        'status': 'healthy' if r['success'] else 'unhealthy',
        'ipsec_installed': r['success'],
        'version': (r['stdout'].splitlines() or [None])[0] if r['success'] else None,
    })


@app.route('/version', methods=['GET'])
def version():
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    r = run_swanctl(['--version'])
    return jsonify(r)


@app.route('/status', methods=['GET'])
def status():
    """Live SAs (swanctl --list-sas). Backend parses this text."""
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    return jsonify(run_swanctl(['--list-sas']))


@app.route('/status/<connection_name>', methods=['GET'])
def status_connection(connection_name):
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    return jsonify(run_swanctl(['--list-sas', '--ike', connection_name]))


@app.route('/up/<connection_name>', methods=['POST'])
def connection_up(connection_name):
    """Initiate a connection (its IKE SA + configured children).

    --timeout caps how long swanctl waits for establishment so an unreachable
    peer can't block the worker (and cascade timeouts onto other requests)."""
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    return jsonify(run_swanctl(['--initiate', '--ike', connection_name, '--timeout', '8']))


@app.route('/down/<connection_name>', methods=['POST'])
def connection_down(connection_name):
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    return jsonify(run_swanctl(['--terminate', '--ike', connection_name]))


@app.route('/reload', methods=['POST'])
def reload_config():
    """Reconcile loaded config with /etc/swanctl (adds/updates AND unloads
    removed connections/secrets)."""
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    return jsonify(run_swanctl(['--load-all', '--noprompt']))


@app.route('/restart', methods=['POST'])
def restart_ipsec():
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    try:
        r = subprocess.run(['systemctl', 'restart', STRONGSWAN_SERVICE],
                           capture_output=True, text=True, timeout=60)
        return jsonify({'success': r.returncode == 0,
                        'output': (r.stdout + r.stderr).strip(),
                        'returncode': r.returncode})
    except Exception as e:  # noqa: BLE001
        return jsonify({'success': False, 'output': str(e), 'returncode': -1})


@app.route('/config/write', methods=['POST'])
def write_config():
    """Write the managed swanctl config. The backend regenerates the FULL config
    for all connections, so we own conf.d: clear other *.conf, write edgegate.conf."""
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401

    data = request.json or {}
    conf = data.get('swanctl_conf')
    if conf is None:
        return jsonify({'swanctl_conf': {'success': False, 'error': 'no swanctl_conf provided'}}), 400

    try:
        os.makedirs(SWANCTL_DIR, exist_ok=True)
        # We are the sole manager of conf.d — remove stale/hand-made files so
        # `swanctl --load-all` doesn't load duplicate/leftover connections.
        for f in glob.glob(os.path.join(SWANCTL_DIR, '*.conf')):
            if os.path.abspath(f) != os.path.abspath(MANAGED_FILE):
                try:
                    os.remove(f)
                except OSError:
                    pass
        with open(MANAGED_FILE, 'w') as fh:
            fh.write(conf)
        os.chmod(MANAGED_FILE, 0o600)
        logger.info("Wrote %s", MANAGED_FILE)
        return jsonify({'swanctl_conf': {'success': True}})
    except Exception as e:  # noqa: BLE001
        return jsonify({'swanctl_conf': {'success': False, 'error': str(e)}}), 500


@app.route('/config/read', methods=['GET'])
def read_config():
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    result = {}
    try:
        with open(MANAGED_FILE) as fh:
            result['swanctl_conf'] = fh.read()
    except Exception as e:  # noqa: BLE001
        result['swanctl_conf_error'] = str(e)
    return jsonify(result)


@app.route('/statusall', methods=['GET'])
def statusall():
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    return jsonify(run_swanctl(['--list-sas']))


@app.route('/logs', methods=['GET'])
def get_logs():
    """Recent charon logs from the strongswan (swanctl) systemd unit."""
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401

    lines = request.args.get('lines', '100')
    connection = request.args.get('connection', None)
    try:
        max_lines = int(lines)
        r = subprocess.run(
            ['journalctl', '-u', STRONGSWAN_SERVICE, '--no-pager',
             '-n', str(max_lines * 3 if connection else max_lines)],
            capture_output=True, text=True, timeout=30,
        )
        if r.returncode == 0 and r.stdout.strip():
            log_lines = r.stdout.strip().split('\n')
            if connection:
                cl = connection.lower()
                log_lines = [l for l in log_lines
                             if cl in l.lower() or 'error' in l.lower() or 'failed' in l.lower()]
                source = f'journalctl (filtered: {connection})'
            else:
                source = 'journalctl'
            out = '\n'.join(log_lines[-max_lines:])
            if out.strip():
                return jsonify({'success': True, 'logs': out, 'source': source,
                                'connection': connection})
        return jsonify({'success': True,
                        'logs': f'No logs found{" for " + connection if connection else ""}',
                        'source': None, 'connection': connection})
    except subprocess.TimeoutExpired:
        return jsonify({'success': False, 'logs': 'Timeout reading logs', 'source': None})
    except Exception as e:  # noqa: BLE001
        return jsonify({'success': False, 'logs': str(e), 'source': None})


def _valid_ip(ip):
    try:
        ipaddress.ip_address(ip)
        return True
    except ValueError:
        return False


_BOTH_CHAINS = (('OUTPUT', '-d'), ('INPUT', '-s'))
_INBOUND_ONLY = (('INPUT', '-s'),)


def _peer_iptables(action, ip, chains=_BOTH_CHAINS):
    """action 'I' (insert/block) or 'D' (delete/unblock).

    Default blocks both directions. For a DPD-driven failover *test* pass
    `chains=_INBOUND_ONLY`: an OUTPUT DROP makes charon's own DPD probe fail to send
    with EPERM ("Operation not permitted"), which charon treats as a transient local
    error and never counts as dead-peer — so it never fails over. Blocking only INBOUND
    lets the DPD probe go out and simply get no reply, which is what trips DPD."""
    for chain, flag in chains:
        subprocess.run(['iptables', f'-{action}', chain, flag, ip, '-j', 'DROP'],
                       capture_output=True, text=True, timeout=10)


@app.route('/block-peer/<ip>', methods=['POST'])
def block_peer(ip):
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    if not _valid_ip(ip):
        return jsonify({'success': False, 'error': 'invalid ip'}), 400
    _peer_iptables('I', ip)
    logger.info("Blocked peer %s", ip)
    return jsonify({'success': True, 'blocked': ip})


@app.route('/unblock-peer/<ip>', methods=['POST'])
def unblock_peer(ip):
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    if not _valid_ip(ip):
        return jsonify({'success': False, 'error': 'invalid ip'}), 400
    for _ in range(4):  # clear any duplicate rules
        _peer_iptables('D', ip)
    logger.info("Unblocked peer %s", ip)
    return jsonify({'success': True, 'unblocked': ip})


@app.route('/test-failover-block/<ip>', methods=['POST'])
def test_failover_block(ip):
    """Block a peer IP to trip a failover, then AUTO-UNBLOCK after a delay so the test
    can never leave a path blocked. Returns immediately."""
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    if not _valid_ip(ip):
        return jsonify({'success': False, 'error': 'invalid ip'}), 400
    restore = int(os.environ.get('FAILOVER_TEST_RESTORE_SECONDS', '120'))
    # INBOUND-only: block the peer's replies so charon's DPD probe goes out, gets no
    # answer, and trips dead-peer detection -> failover. (An OUTPUT DROP would make the
    # probe fail to send with EPERM, which never counts as dead-peer.)
    _peer_iptables('I', ip, chains=_INBOUND_ONLY)
    logger.info("Failover test: blocked inbound from %s, auto-restore in %ds", ip, restore)

    def _restore():
        time.sleep(restore)
        for _ in range(4):
            _peer_iptables('D', ip, chains=_INBOUND_ONLY)
        logger.info("Failover test: auto-unblocked %s", ip)

    threading.Thread(target=_restore, daemon=True).start()
    return jsonify({'success': True, 'blocked': ip, 'auto_restore_seconds': restore})


@app.route('/active-remote', methods=['POST'])
def active_remote():
    """Report the remote endpoint currently carrying OUTBOUND traffic, read from the
    kernel XFRM policy (`dir out` -> `tmpl ... dst <ip>`). With two overlapping failover
    SAs (same reqid/TS) the outbound policy points at the last-installed SA — this is the
    ONLY reliable signal of which path is active; swanctl list-sas can't disambiguate and
    prefer_backup only affects initiate order, not the installed policy."""
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    try:
        out = subprocess.run(['ip', 'xfrm', 'policy'],
                             capture_output=True, text=True, timeout=10).stdout
    except Exception as e:  # noqa: BLE001
        return jsonify({'success': False, 'error': str(e)}), 500
    remotes, in_out = [], False
    for ln in out.splitlines():
        s = ln.strip()
        if s.startswith('dir out'):
            in_out = True
        elif s.startswith('dir '):
            in_out = False
        elif in_out and s.startswith('tmpl ') and ' dst ' in s:
            parts = s.split()
            remotes.append(parts[parts.index('dst') + 1])
    return jsonify({'success': True, 'active': remotes[0] if remotes else None,
                    'all': remotes})


# ==================== route-based (XFRM interface) support ====================

_RB_UPDOWN_SCRIPT = """#!/bin/sh
# EdgeGate route-based updown (managed by ipsec-agent). strongSwan calls this on
# CHILD_SA up/down for route-based connections; it adds/removes the route to the peer
# subnet via this path's XFRM interface, so the route METRIC picks the active path and
# failover happens only on real failure. Env vars come from charon.
set -u
IFID="${PLUTO_IF_ID_OUT:-}"
[ -z "$IFID" ] && exit 0
IFID_DEC=$(printf '%d' "$IFID" 2>/dev/null || echo "$IFID")
IFNAME="eg-${IFID_DEC}"
SUBNET="${PLUTO_PEER_CLIENT:-}"
[ -z "$SUBNET" ] && exit 0
METRIC=$(grep "^METRIC_${IFID_DEC}=" /etc/swanctl/rb-metrics.env 2>/dev/null | cut -d= -f2)
METRIC="${METRIC:-100}"
case "${PLUTO_VERB:-}" in
  up-client|up-host)     ip route replace "$SUBNET" dev "$IFNAME" metric "$METRIC" ;;
  down-client|down-host) ip route del "$SUBNET" dev "$IFNAME" metric "$METRIC" 2>/dev/null || true ;;
esac
exit 0
"""


def _ip(*args, timeout=10):
    return subprocess.run(['ip', *args], capture_output=True, text=True, timeout=timeout)


def _default_phys():
    parts = (_ip('route', 'show', 'default').stdout or '').split()
    return parts[parts.index('dev') + 1] if 'dev' in parts else os.environ.get('RB_PHYS', 'eth0')


def _existing_rb_ifaces():
    names = []
    for ln in (_ip('-o', 'link', 'show', 'type', 'xfrm').stdout or '').splitlines():
        seg = ln.split(':')
        if len(seg) >= 2:
            nm = seg[1].strip().split('@')[0].strip()
            if nm.startswith(RB_IFACE_PREFIX):
                names.append(nm)
    return names


def _write_rb_files(desired):
    """Write the updown script (executable) and the per-if_id metric map it reads."""
    with open(RB_UPDOWN, 'w') as fh:
        fh.write(_RB_UPDOWN_SCRIPT)
    os.chmod(RB_UPDOWN, 0o755)
    lines = [f"METRIC_{spec['if_id']}={spec['metric']}" for spec in desired.values()]
    with open(RB_METRICS, 'w') as fh:
        fh.write("\n".join(lines) + "\n")
    os.chmod(RB_METRICS, 0o644)


@app.route('/routebased/apply', methods=['POST'])
def routebased_apply():
    """Reconcile route-based XFRM interfaces. Body: {"interfaces":[{ifname,if_id,metric,
    routes:[cidr]}], "phys":"ens5"?}. Creates desired interfaces, removes stale eg-*,
    writes the updown script + metric map. Routes are managed by updown on CHILD_SA
    up/down so metric-based standby fails over only on real failure."""
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    data = request.json or {}
    phys = data.get('phys') or _default_phys()
    desired = {}
    for it in (data.get('interfaces') or []):
        name, ifid = it.get('ifname'), it.get('if_id')
        if not name or not str(name).startswith(RB_IFACE_PREFIX) or ifid is None:
            return jsonify({'success': False, 'error': f'invalid interface entry: {it}'}), 400
        desired[name] = {'if_id': int(ifid), 'metric': int(it.get('metric', 100)),
                         'routes': it.get('routes') or []}

    try:
        os.makedirs(os.path.dirname(RB_UPDOWN), exist_ok=True)
        _write_rb_files(desired)
        results = []
        # remove stale eg-* we no longer manage (dropping the interface drops its routes)
        for nm in _existing_rb_ifaces():
            if nm not in desired:
                _ip('link', 'del', nm)
                results.append({'ifname': nm, 'action': 'removed'})
        existing = set(_existing_rb_ifaces())
        for nm, spec in desired.items():
            if nm not in existing:
                cr = _ip('link', 'add', nm, 'type', 'xfrm', 'if_id', str(spec['if_id']), 'dev', phys)
                if cr.returncode != 0:
                    results.append({'ifname': nm, 'action': 'create-failed',
                                    'error': (cr.stderr or '').strip()})
                    continue
            _ip('link', 'set', nm, 'up')
            _ip('link', 'set', nm, 'mtu', str(RB_XFRM_MTU))
            results.append({'ifname': nm, 'if_id': spec['if_id'],
                            'metric': spec['metric'], 'action': 'ready'})
        # Reconcile LIVE route metrics to the current map. A manual primary/backup
        # switch only rewrites the metric map; without this the routes installed by
        # updown keep their OLD metric (so the active path wouldn't move) until the next
        # CHILD_SA event. Per peer subnet: if the live routes (via UP paths) already
        # match the desired metrics, do nothing; otherwise delete them ALL first, then
        # re-add one per up-path at its desired metric. Delete-before-add avoids the
        # transient (prefix, metric) collision during a swap (the kernel keys a route by
        # prefix+metric, so two paths can't briefly share a metric). Paths whose child is
        # down have no route and are left for updown to install at the right metric.
        cidrs = set()
        for spec in desired.values():
            cidrs.update(spec.get('routes', []))
        for cidr in cidrs:
            rows = []  # (nm, metric) of current routes for cidr via a managed interface
            for ln in (_ip('route', 'show', cidr).stdout or '').splitlines():
                t = ln.split()
                if 'dev' in t and 'metric' in t and t[t.index('dev') + 1] in desired:
                    rows.append((t[t.index('dev') + 1], t[t.index('metric') + 1]))
            if not rows:
                continue
            up = []  # distinct up interfaces, in order
            for nm, _m in rows:
                if nm not in up:
                    up.append(nm)
            want = {nm: str(desired[nm]['metric']) for nm in up}
            if len(rows) == len(up) and all(m == want[nm] for nm, m in rows):
                continue  # already correct — no-op (don't flap on every apply)
            for nm, m in rows:
                _ip('route', 'del', cidr, 'dev', nm, 'metric', m)
            for nm in up:
                _ip('route', 'add', cidr, 'dev', nm, 'metric', want[nm])
        return jsonify({'success': True, 'phys': phys, 'interfaces': results})
    except Exception as e:  # noqa: BLE001
        return jsonify({'success': False, 'error': str(e)}), 500


@app.route('/routebased/active', methods=['POST'])
def routebased_active():
    """Active path per peer subnet: the eg-* interface whose route has the lowest metric
    (route-based analogue of /active-remote)."""
    if not check_auth():
        return jsonify({'error': 'Unauthorized'}), 401
    try:
        r = _ip('route', 'show')
    except Exception as e:  # noqa: BLE001
        return jsonify({'success': False, 'error': str(e)}), 500
    active = {}
    for ln in (r.stdout or '').splitlines():
        parts = ln.split()
        if 'dev' not in parts:
            continue
        dev = parts[parts.index('dev') + 1]
        if not dev.startswith(RB_IFACE_PREFIX):
            continue
        subnet = parts[0]
        metric = int(parts[parts.index('metric') + 1]) if 'metric' in parts else 0
        if subnet not in active or metric < active[subnet]['metric']:
            active[subnet] = {'ifname': dev, 'metric': metric}
    return jsonify({'success': True, 'active': active})


if __name__ == '__main__':
    port = int(os.environ.get('IPSEC_AGENT_PORT', 8101))
    logger.info("Starting IPsec Agent (swanctl) on port %d", port)
    app.run(host='0.0.0.0', port=port)
