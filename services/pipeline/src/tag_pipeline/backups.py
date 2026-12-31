"""Nightly backups of production's whole database, kept 14 days in the private `backups` bucket.

A backup holds people's personal data, so its contents never reach a log, an error message or another bucket.
Each one is a `pg_dump` custom-format file named `postgres/<UTC time>.dump`.
"""

import os
import re
import subprocess
from collections.abc import Iterable, Mapping, Sequence
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Protocol

from psycopg import Connection

from tag_pipeline.jobs import PermanentJobError

JOB_KIND = "save_backup"
PREFIX = "postgres/"
KEEP_DAYS = 14
DUMP_TIMEOUT = timedelta(minutes=30)
LOCK_WAIT = timedelta(minutes=1)
OTHER_BUCKETS = ("IMAGES_BUCKET", "CATALOG_COPY_BUCKET", "CATALOG_COPY_READ_BUCKET")

_KEY_TIME = "%Y-%m-%dT%H%M%SZ"
_KEY = re.compile(r"postgres/(\d{4}-\d{2}-\d{2}T\d{6}Z)\.dump")
_TABLE_DATA = re.compile(r"^\d+; \d+ \d+ TABLE DATA (\S+ \S+) ", re.MULTILINE)


class BackupError(RuntimeError):
    """The backup failed or is incomplete. Older backups are kept."""


class EmptyDatabaseError(PermanentJobError):
    """The database has no products, so a backup of it is no good. Older backups are kept."""


class SharedBucketError(PermanentJobError):
    """The backups would go to a bucket that other services or environments can read."""


class BackupStore(Protocol):
    """Where backups are kept, by key."""

    def put_file(self, key: str, path: Path, content_type: str, cache_control: str) -> None:
        """Store a file under `key`."""
        ...

    def sizes(self, prefix: str) -> dict[str, int]:
        """Each stored object's size in bytes, by key, for keys starting with `prefix`."""
        ...

    def delete(self, keys: Sequence[str]) -> None:
        """Delete the objects under `keys`."""
        ...


def refuse_shared_bucket(bucket: str, env: Mapping[str, str] = os.environ) -> None:
    """Refuse to put personal data in the `images` or `catalog-copy` bucket.

    Args:
        bucket: The bucket backups are about to go to.
        env: The environment to read, `os.environ` by default.

    Raises:
        SharedBucketError: `bucket` is one of `OTHER_BUCKETS`.
    """
    shared = [name for name in OTHER_BUCKETS if env.get(name) == bucket]
    if shared:
        raise SharedBucketError(f"BACKUPS_BUCKET is the same bucket as {', '.join(shared)}; nothing was backed up")


def dump(conn: Connection, path: Path) -> None:
    """Dump the database `conn` is connected to, and check the file holds every table.

    Args:
        conn: Database connection. Its password reaches `pg_dump` through the environment, never the command line.
        path: Where to write the dump.

    Raises:
        EmptyDatabaseError: The database has no products.
        BackupError: `pg_dump` failed or took over `DUMP_TIMEOUT`, or the file is unreadable or lacks a table.
    """
    row = conn.execute("select exists (select from products)").fetchone()
    if not (row and row[0]):
        raise EmptyDatabaseError("the database has no products; older backups are kept")
    tables = {
        row[0]
        for row in conn.execute(
            """
            select n.nspname || ' ' || c.relname
            from pg_class c join pg_namespace n on n.oid = c.relnamespace
            where c.relkind = 'r' and n.nspname <> 'information_schema' and n.nspname !~ '^pg_'
            """
        ).fetchall()
    }
    lock_wait = int(LOCK_WAIT.total_seconds() * 1000)
    _run(
        ["pg_dump", "--format=custom", "--no-password", f"--lock-wait-timeout={lock_wait}", f"--file={path}"],
        _connection_env(conn),
    )
    missing = tables - set(_TABLE_DATA.findall(_run(["pg_restore", "--list", str(path)], {})))
    if missing:
        raise BackupError(f"the dump has no data section for {', '.join(sorted(missing))}")


def save(store: BackupStore, path: Path, taken_at: datetime) -> str:
    """Upload a dump and check that it arrived whole.

    Args:
        store: The `backups` bucket.
        path: The dump.
        taken_at: When it was taken, in UTC.

    Returns:
        Its key.

    Raises:
        BackupError: The bucket doesn't list the file at its full size.
    """
    key = f"{PREFIX}{taken_at.strftime(_KEY_TIME)}.dump"
    store.put_file(key, path, content_type="application/octet-stream", cache_control="no-store")
    size = path.stat().st_size
    stored = store.sizes(key).get(key)
    if stored != size:
        raise BackupError(f"{key} is {size} bytes but the bucket has {stored}")
    return key


def prune(store: BackupStore, saved: str, now: datetime) -> int:
    """Delete backups taken `KEEP_DAYS` or more calendar days ago.

    Args:
        store: The `backups` bucket.
        saved: Key of the backup just saved, which is never deleted.
        now: The time of this run, in UTC.

    Returns:
        How many were deleted.
    """
    old = expired((key for key in store.sizes(PREFIX) if key != saved), now)
    store.delete(old)
    return len(old)


def expired(keys: Iterable[str], now: datetime) -> list[str]:
    """Pick the backups taken `KEEP_DAYS` or more calendar days ago, by the time in their key.

    Args:
        keys: Object keys. Any that this job didn't name is left out.
        now: The time to compare with, in UTC.

    Returns:
        The keys to delete.
    """
    last_expired = now.date() - timedelta(days=KEEP_DAYS)
    return [key for key in keys if (taken_at := _taken_at(key)) and taken_at.date() <= last_expired]


def _taken_at(key: str) -> datetime | None:
    match = _KEY.fullmatch(key)
    if match is None:
        return None
    try:
        return datetime.strptime(match[1], _KEY_TIME).replace(tzinfo=UTC)
    except ValueError:
        return None


def _connection_env(conn: Connection) -> dict[str, str]:
    return {option.envvar.decode(): option.val.decode() for option in conn.pgconn.info if option.envvar and option.val}


def _run(command: list[str], env: Mapping[str, str]) -> str:
    program = command[0]
    try:
        result = subprocess.run(
            command,
            env={**os.environ, **env},
            capture_output=True,
            text=True,
            timeout=DUMP_TIMEOUT.total_seconds(),
        )
    except subprocess.TimeoutExpired:
        raise BackupError(f"{program} took over {DUMP_TIMEOUT}") from None
    if result.returncode != 0:
        errors = [line for line in result.stderr.splitlines() if line.startswith(f"{program}: error:")]
        raise BackupError(f"{program} exited with {result.returncode}: {' '.join(errors)}")
    return result.stdout
