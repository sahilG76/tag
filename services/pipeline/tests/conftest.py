import os
import secrets
import subprocess
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit
from uuid import UUID, uuid4

import psycopg
import pytest
from psycopg import Connection, sql

from tag_pipeline import production, store_client

REPO_ROOT = Path(__file__).resolve().parents[3]
ADMIN_URL = os.environ.get("DATABASE_URL", "postgres://localhost:5432/tag_test?sslmode=disable")


def _with_database(url: str, name: str) -> str:
    parts = urlsplit(url)
    return urlunsplit(parts._replace(path=f"/{name}"))


@contextmanager
def _scratch_database() -> Iterator[str]:
    name = f"tag_scratch_{secrets.token_hex(6)}"
    with psycopg.connect(ADMIN_URL, autocommit=True) as admin:
        admin.execute(sql.SQL("create database {}").format(sql.Identifier(name)))
    try:
        yield _with_database(ADMIN_URL, name)
    finally:
        with psycopg.connect(ADMIN_URL, autocommit=True) as admin:
            admin.execute(sql.SQL("drop database {} with (force)").format(sql.Identifier(name)))


@pytest.fixture(autouse=True)
def _no_environment(monkeypatch: pytest.MonkeyPatch) -> None:
    for name in ("RAILWAY_ENVIRONMENT_ID", "PRODUCTION_ENVIRONMENT_ID", "ANTHROPIC_API_KEY", "RELABEL_TO_VERSION"):
        monkeypatch.delenv(name, raising=False)
    production._log_skipped.cache_clear()


@pytest.fixture(autouse=True)
def _public_dns(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(store_client, "_resolve", lambda host: ["93.184.216.34"])


@pytest.fixture
def in_production(_no_environment: None, monkeypatch: pytest.MonkeyPatch) -> None:
    for name in ("RAILWAY_ENVIRONMENT_ID", "PRODUCTION_ENVIRONMENT_ID"):
        monkeypatch.setenv(name, "dfbdede9-683c-4a14-841c-b9f69ce80bf6")


@pytest.fixture(scope="session")
def database_url() -> Iterator[str]:
    with _scratch_database() as url:
        subprocess.run(
            ["pnpm", "--filter", "@tag/db", "run", "--silent", "migrate"],
            cwd=REPO_ROOT,
            env={**os.environ, "DATABASE_URL": url},
            check=True,
        )
        yield url


@pytest.fixture
def unmigrated_database_url() -> Iterator[str]:
    with _scratch_database() as url:
        yield url


@pytest.fixture
def conn(database_url: str) -> Iterator[Connection]:
    with psycopg.connect(database_url, autocommit=True) as connection:
        connection.execute("truncate jobs")
        yield connection


@pytest.fixture
def lock_conn(database_url: str) -> Iterator[Connection]:
    with psycopg.connect(database_url, autocommit=True) as connection:
        yield connection


@pytest.fixture
def tag_product(conn: Connection) -> Callable[[UUID], None]:
    def tag(product_id: UUID) -> None:
        user_id = uuid4()
        conn.execute(
            """
            insert into "user" (id, name, email, "emailVerified", "createdAt", "updatedAt")
            values (%s, 'Someone', %s, true, now(), now())
            """,
            (user_id, f"{user_id}@example.com"),
        )
        conn.execute("insert into tags (user_id, product_id, source) values (%s, %s, 'detail')", (user_id, product_id))

    return tag
