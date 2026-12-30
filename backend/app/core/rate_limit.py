"""Login brute-force protection backed by Redis.

Fixed-window failure counters per source IP, per username+IP, and a higher
ceiling per username across all IPs. If Redis is
unavailable the checks fail OPEN (log a warning and allow) so an infra outage
never locks every operator out — availability is favored over strictness here,
and the panel still has MFA + Trusted-Hosts as additional controls.
"""
import logging
from dataclasses import dataclass
from typing import List, Optional, Tuple

from app.core.redis_client import get_redis

logger = logging.getLogger(__name__)

# Windowed failure thresholds for interactive login.
IP_MAX_FAILURES = 20
USER_MAX_FAILURES = 8
WINDOW_SECONDS = 15 * 60

# VPN (OpenVPN auth hook) uses its OWN counters: a client retrying a stale password must
# not lock that user's panel login, and a whole office usually shares one source IP.
VPN_IP_MAX_FAILURES = 60
VPN_USER_MAX_FAILURES = 10
# The per-username limit counts failures from ONE source IP. Counted across all IPs it
# let anyone lock a known account (e.g. `admin`) out of the panel with 8 wrong
# passwords every 15 minutes. A much higher ceiling across all IPs still bounds a
# distributed guessing attack.
USER_ALL_IPS_MAX_FAILURES = 40
VPN_USER_ALL_IPS_MAX_FAILURES = 50
_SCOPES = {
    "login": ("login_fail", IP_MAX_FAILURES, USER_MAX_FAILURES, USER_ALL_IPS_MAX_FAILURES),
    "vpn": ("vpn_fail", VPN_IP_MAX_FAILURES, VPN_USER_MAX_FAILURES, VPN_USER_ALL_IPS_MAX_FAILURES),
}


@dataclass
class RateLimitStatus:
    limited: bool
    retry_after: int = 0


def _keys(client_ip: Optional[str], username: Optional[str], scope: str = "login") -> List[Tuple[str, int]]:
    prefix, ip_max, user_max, user_all_max = _SCOPES[scope]
    keys: List[Tuple[str, int]] = []
    if client_ip:
        keys.append((f"{prefix}:ip:{client_ip}", ip_max))
    if username:
        name = username.lower()
        if client_ip:
            keys.append((f"{prefix}:userip:{name}|{client_ip}", user_max))
            keys.append((f"{prefix}:userall:{name}", user_all_max))
        else:  # source unknown: fall back to the strict per-username limit
            keys.append((f"{prefix}:user:{name}", user_max))
    return keys


async def check_login_allowed(client_ip: Optional[str], username: Optional[str], scope: str = "login") -> RateLimitStatus:
    """Return whether this login attempt is currently allowed (fails open)."""
    r = get_redis()
    if r is None:
        return RateLimitStatus(limited=False)
    try:
        for key, limit in _keys(client_ip, username, scope):
            count = await r.get(key)
            if count is not None and int(count) >= limit:
                ttl = await r.ttl(key)
                return RateLimitStatus(limited=True, retry_after=max(int(ttl), 1))
    except Exception as e:  # Redis down / transient -> fail open
        logger.warning("Login rate-limit check failed (allowing): %s", e)
    return RateLimitStatus(limited=False)


async def record_login_failure(client_ip: Optional[str], username: Optional[str], scope: str = "login") -> None:
    """Increment the failure counters (and set the window TTL on first failure)."""
    r = get_redis()
    if r is None:
        return
    try:
        for key, _ in _keys(client_ip, username, scope):
            n = await r.incr(key)
            if n == 1:
                await r.expire(key, WINDOW_SECONDS)
    except Exception as e:
        logger.warning("Login failure record failed: %s", e)


async def record_login_success(client_ip: Optional[str], username: Optional[str], scope: str = "login") -> None:
    """Clear the failure counters after a correct password."""
    r = get_redis()
    if r is None:
        return
    try:
        keys = [k for k, _ in _keys(client_ip, username, scope)]
        if keys:
            await r.delete(*keys)
    except Exception as e:
        logger.warning("Login success reset failed: %s", e)
