"""Who may use the admin app."""

from collections.abc import Mapping
from typing import Any


def allowed_email(claims: Mapping[str, Any], allowlist: frozenset[str]) -> str | None:
    """Return the signed-in email when the allowlist admits it.

    Args:
        claims: The identity token's claims, as `st.user` gives them.
        allowlist: Lowercased emails allowed in.

    Returns:
        The lowercased email, or None when it is missing, unverified or not on the allowlist.
    """
    email = claims.get("email")
    if not isinstance(email, str) or claims.get("email_verified") is not True:
        return None
    email = email.strip().lower()
    return email if email in allowlist else None
