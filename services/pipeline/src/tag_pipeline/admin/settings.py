"""Settings the admin app reads from its environment."""

import os
from collections.abc import Mapping
from dataclasses import dataclass

from tag_pipeline.config import MissingSettingError

GOOGLE_METADATA_URL = "https://accounts.google.com/.well-known/openid-configuration"
CALLBACK_PATH = "/oauth2callback"
RAILWAY_MARKER = "RAILWAY_ENVIRONMENT_ID"


class DevSignInOnRailwayError(RuntimeError):
    """`ADMIN_DEV_EMAIL` is set in a Railway environment, where the sign-in bypass is never allowed."""


@dataclass(frozen=True)
class GoogleClient:
    """The Google OAuth client used for OIDC sign-in.

    Attributes:
        client_id: OAuth client id.
        client_secret: OAuth client secret.
    """

    client_id: str
    client_secret: str


@dataclass(frozen=True)
class AdminSettings:
    """Runtime settings for the admin app.

    Attributes:
        database_url: Postgres connection URL.
        port: Port Streamlit listens on.
        allowed_emails: Lowercased emails allowed in. Everyone else is refused.
        google: The Google OAuth client, or None when it is not configured yet (then nobody can sign in).
        redirect_uri: Where Google sends the browser back after sign-in.
        dev_email: Local development only: an email treated as signed in, skipping Google.
    """

    database_url: str
    port: int
    allowed_emails: frozenset[str]
    google: GoogleClient | None
    redirect_uri: str
    dev_email: str | None = None

    @classmethod
    def from_env(cls, env: Mapping[str, str] = os.environ) -> AdminSettings:
        """Read settings from environment variables.

        Args:
            env: The environment to read, `os.environ` by default.

        Returns:
            The settings. The redirect URI uses `RAILWAY_PUBLIC_DOMAIN` over HTTPS when set, else localhost.

        Raises:
            MissingSettingError: `DATABASE_URL` is not set.
            DevSignInOnRailwayError: `ADMIN_DEV_EMAIL` is set in a Railway environment.
        """
        database_url = env.get("DATABASE_URL")
        if not database_url:
            raise MissingSettingError("DATABASE_URL is required")

        dev_email = env.get("ADMIN_DEV_EMAIL", "").strip().lower() or None
        if dev_email and RAILWAY_MARKER in env:
            raise DevSignInOnRailwayError("ADMIN_DEV_EMAIL is for local development and is refused on Railway")

        port = int(env.get("PORT", "8501"))
        public_domain = env.get("RAILWAY_PUBLIC_DOMAIN")
        base_url = f"https://{public_domain}" if public_domain else f"http://localhost:{port}"

        client_id = env.get("GOOGLE_CLIENT_ID", "").strip()
        client_secret = env.get("GOOGLE_CLIENT_SECRET", "").strip()
        google = GoogleClient(client_id, client_secret) if client_id and client_secret else None

        return cls(
            database_url=database_url,
            port=port,
            allowed_emails=parse_allowlist(env.get("ADMIN_ALLOWED_EMAILS", "")),
            google=google,
            redirect_uri=base_url + CALLBACK_PATH,
            dev_email=dev_email,
        )

    def auth_secrets(self, cookie_secret: str) -> dict[str, dict[str, str]]:
        """Build the `[auth]` section of Streamlit's secrets for Google sign-in.

        Args:
            cookie_secret: Secret that signs Streamlit's identity cookie.

        Returns:
            The secrets, or an empty mapping when the Google client is not configured.
        """
        if self.google is None:
            return {}
        return {
            "auth": {
                "redirect_uri": self.redirect_uri,
                "cookie_secret": cookie_secret,
                "client_id": self.google.client_id,
                "client_secret": self.google.client_secret,
                "server_metadata_url": GOOGLE_METADATA_URL,
            }
        }


def parse_allowlist(raw: str) -> frozenset[str]:
    """Parse a comma-separated email allowlist.

    Args:
        raw: Emails separated by commas, with any spacing and case.

    Returns:
        The lowercased emails, without blanks.
    """
    return frozenset(email.strip().lower() for email in raw.split(",") if email.strip())
