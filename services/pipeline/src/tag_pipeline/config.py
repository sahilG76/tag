"""Settings the pipeline reads from its environment."""

import os
from collections.abc import Mapping
from dataclasses import dataclass

STORE_PRODUCT_CAP = 1_000
"""The most products one store shows. The rest are hidden, never deleted."""


class MissingSettingError(RuntimeError):
    """A required environment variable is not set."""


@dataclass(frozen=True)
class Settings:
    """Runtime settings for the pipeline services.

    Attributes:
        database_url: Postgres connection URL.
        port: Port the worker's internal HTTP server listens on.
    """

    database_url: str
    port: int = 8080

    @classmethod
    def from_env(cls, env: Mapping[str, str] = os.environ) -> Settings:
        """Read settings from environment variables.

        Args:
            env: The environment to read, `os.environ` by default.

        Returns:
            The settings, with `PORT` defaulting to 8080.

        Raises:
            MissingSettingError: `DATABASE_URL` is not set.
        """
        database_url = env.get("DATABASE_URL")
        if not database_url:
            raise MissingSettingError("DATABASE_URL is required")
        return cls(database_url=database_url, port=int(env.get("PORT", "8080")))
