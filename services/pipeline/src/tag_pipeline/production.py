"""Which environment this is: only the known production environment contacts stores or pays for labels.

Every other environment works from a copy of production's catalog, so its pipeline must never ask a store,
download a photo or call Anthropic, whatever else it is configured with.
"""

import logging
import os
from collections.abc import Mapping
from functools import cache

log = logging.getLogger(__name__)


class NotProductionError(RuntimeError):
    """Something tried to reach a store or Anthropic outside the production environment."""


def is_production(env: Mapping[str, str] = os.environ) -> bool:
    """Whether this process runs in the production environment.

    It fails closed: anything other than two equal, non-empty ids is not production, including running outside
    Railway. Environment ids never change, unlike names.

    Args:
        env: The environment to read, `os.environ` by default.

    Returns:
        True when `RAILWAY_ENVIRONMENT_ID` is set and equals `PRODUCTION_ENVIRONMENT_ID`.
    """
    current = env.get("RAILWAY_ENVIRONMENT_ID")
    return bool(current) and current == env.get("PRODUCTION_ENVIRONMENT_ID")


def is_test_environment(env: Mapping[str, str] = os.environ) -> bool:
    """Whether this process runs in a Railway environment known not to be production.

    It fails closed the other way from `is_production`: with an id missing, both answer False.

    Args:
        env: The environment to read, `os.environ` by default.

    Returns:
        True when `RAILWAY_ENVIRONMENT_ID` and `PRODUCTION_ENVIRONMENT_ID` are both set and differ.
    """
    current, production = env.get("RAILWAY_ENVIRONMENT_ID"), env.get("PRODUCTION_ENVIRONMENT_ID")
    return bool(current) and bool(production) and current != production


def is_misconfigured(env: Mapping[str, str] = os.environ) -> bool:
    """Whether this environment can't tell if it is production, so production itself may have stopped working.

    Args:
        env: The environment to read, `os.environ` by default.

    Returns:
        True when `RAILWAY_ENVIRONMENT_ID` is set and `PRODUCTION_ENVIRONMENT_ID` is not.
    """
    return bool(env.get("RAILWAY_ENVIRONMENT_ID")) and not env.get("PRODUCTION_ENVIRONMENT_ID")


def require_production(work: str, env: Mapping[str, str] = os.environ) -> None:
    """Stop work that only production may do.

    Args:
        work: What was about to happen, for the error message.
        env: The environment to read, `os.environ` by default.

    Raises:
        NotProductionError: This is not the production environment.
    """
    if not is_production(env):
        raise NotProductionError(f"{work} only runs in the production environment")


def skips(work: str) -> bool:
    """Whether to skip work that only production does, logging each kind of work once per process.

    It logs an error when the environment is misconfigured, since this may be production.

    Args:
        work: The kind of work, such as a job kind.

    Returns:
        True outside the production environment.
    """
    if is_production():
        return False
    _log_skipped(work)
    return True


@cache
def _log_skipped(work: str) -> None:
    if is_misconfigured():
        log.error("%s is off: PRODUCTION_ENVIRONMENT_ID is not set, so this may be production", work)
    else:
        log.info("%s is off: this is not the production environment", work)
