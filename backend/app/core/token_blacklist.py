"""Access-token revocation (logout) via Redis, keyed by the token's `jti`.

Access tokens are stateless JWTs, so "logout" cannot invalidate them on its own.
On logout we store the token's jti with a TTL equal to its remaining lifetime;
get_current_user rejects any token whose jti is present. Fails OPEN if Redis is
unavailable (a revocation outage must not lock everyone out — tokens still expire
on their own).
"""
import logging

from app.core.redis_client import get_redis

logger = logging.getLogger(__name__)

_PREFIX = "revoked_jti:"


async def revoke_jti(jti: str, ttl_seconds: int) -> None:
    if not jti or ttl_seconds <= 0:
        return
    r = get_redis()
    if r is None:
        return
    try:
        await r.setex(_PREFIX + jti, ttl_seconds, "1")
    except Exception as e:
        logger.warning("Could not revoke token jti: %s", e)


async def is_jti_revoked(jti: str) -> bool:
    if not jti:
        return False
    r = get_redis()
    if r is None:
        return False
    try:
        return bool(await r.exists(_PREFIX + jti))
    except Exception as e:  # Redis down -> fail open
        logger.warning("Token revocation check failed (allowing): %s", e)
        return False


# ---- "sign out everywhere" for one user (password change / admin reset) -------------
# Every token carries `iat`. When a password changes we store a cutoff for that user;
# tokens issued before it — access AND refresh — are rejected. Kept in Redis with a TTL
# of the longest token lifetime, so no schema change is needed. Fails open like the rest.
_CUTOFF_PREFIX = "tokens_cutoff:"


async def revoke_user_tokens(user_id: str) -> None:
    import time
    from app.core.config import settings
    r = get_redis()
    if r is None or not user_id:
        return
    try:
        ttl = int(settings.REFRESH_TOKEN_EXPIRE_DAYS) * 86400 + 3600
        await r.setex(_CUTOFF_PREFIX + str(user_id), ttl, repr(time.time()))
    except Exception as e:
        logger.warning("Could not revoke the user's tokens: %s", e)


async def is_token_stale(user_id, payload) -> bool:
    """True when the token was issued before the user's last password change.

    Compared on `iatf` (float): with whole seconds a token minted in the same second
    as the change, just before it, would survive. Tokens from before this claim
    existed only have `iat`, which is rounded down and therefore still caught."""
    iat = (payload or {}).get("iatf") or (payload or {}).get("iat")
    if not user_id or iat is None:
        return False
    r = get_redis()
    if r is None:
        return False
    try:
        cutoff = await r.get(_CUTOFF_PREFIX + str(user_id))
        return cutoff is not None and float(iat) < float(cutoff)
    except Exception as e:  # Redis down -> fail open
        logger.warning("Token cutoff check failed (allowing): %s", e)
        return False
