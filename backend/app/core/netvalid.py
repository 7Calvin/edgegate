"""Strict IP / network / hostname parsing for values that end up in config files.

``ipaddress.ip_address`` accepts ANY text after ``%`` as an IPv6 scope id —
``ip_address("::1%x\\n}")`` is a valid IPv6Address — so using it as a validator
lets newlines, braces and quotes through into swanctl / OpenVPN configs. These
wrappers reject the scope id and every whitespace/control character first, then
delegate to ``ipaddress`` and behave exactly like it (same return types, same
``ValueError`` on bad input), so they are drop-in replacements in validators.
"""
import ipaddress
import re

_HOSTNAME_RE = re.compile(r"[A-Za-z0-9_]([A-Za-z0-9._-]{0,251}[A-Za-z0-9_])?\.?")
_DNS_DOMAIN_RE = re.compile(r"[A-Za-z0-9._-]{1,253}")


def _reject_unsafe(value) -> str:
    s = value if isinstance(value, str) else str(value)
    if "%" in s or any(c.isspace() or ord(c) < 0x20 or ord(c) == 0x7F for c in s):
        raise ValueError(f"Invalid address: {s!r}")
    return s


def strict_ip_address(value):
    """``ipaddress.ip_address`` without scope ids, whitespace or control chars."""
    return ipaddress.ip_address(_reject_unsafe(value))


def strict_ip_network(value, strict: bool = True):
    """``ipaddress.ip_network`` without scope ids, whitespace or control chars."""
    return ipaddress.ip_network(_reject_unsafe(value), strict=strict)


def is_hostname_or_ip(value) -> bool:
    """True for a plain DNS hostname or a strict IP literal (nothing else)."""
    if not isinstance(value, str) or not value:
        return False
    try:
        strict_ip_address(value)
        return True
    except ValueError:
        return bool(_HOSTNAME_RE.fullmatch(value))


def is_dns_domain(value) -> bool:
    """True for a DNS search/split domain (letters, digits, '.', '_', '-')."""
    return isinstance(value, str) and bool(_DNS_DOMAIN_RE.fullmatch(value))
