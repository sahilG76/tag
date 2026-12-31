import logging
import subprocess
from collections.abc import Iterator, Sequence
from datetime import UTC, datetime, timedelta
from pathlib import Path

import psycopg
import pytest
from psycopg import Connection, sql
from test_catalog_copy import add_people

from tag_pipeline import backups, handlers
from tag_pipeline.backups import BackupError, SharedBucketError
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import enqueue
from tag_pipeline.worker import run_once

NOW = datetime(2026, 12, 31, 7, 5, tzinfo=UTC)
PERSONAL = "do-not-copy"
BUCKET_ENV = {
    "BACKUPS_BUCKET": "backups-abc123",
    "BACKUPS_ENDPOINT": "https://storage.example.com",
    "BACKUPS_REGION": "auto",
    "BACKUPS_ACCESS_KEY_ID": "id",
    "BACKUPS_SECRET_ACCESS_KEY": "secret",
}


class FakeBucket:
    def __init__(self) -> None:
        self.files: dict[str, bytes] = {}
        self.fail = False
        self.cut_short = False

    def put_file(self, key: str, path: Path, content_type: str, cache_control: str) -> None:
        if self.fail:
            raise RuntimeError("the bucket is down")
        assert (content_type, cache_control) == ("application/octet-stream", "no-store")
        self.files[key] = path.read_bytes()[: 10 if self.cut_short else None]

    def sizes(self, prefix: str) -> dict[str, int]:
        return {key: len(body) for key, body in self.files.items() if key.startswith(prefix)}

    def delete(self, keys: Sequence[str]) -> None:
        for key in keys:
            del self.files[key]


def key_at(taken_at: datetime) -> str:
    return f"postgres/{taken_at:%Y-%m-%dT%H%M%SZ}.dump"


@pytest.fixture
def bucket(monkeypatch: pytest.MonkeyPatch) -> FakeBucket:
    fake = FakeBucket()
    for name, value in BUCKET_ENV.items():
        monkeypatch.setenv(name, value)
    monkeypatch.setattr(handlers, "S3Store", lambda settings: fake)
    return fake


@pytest.fixture
def old_backups(bucket: FakeBucket) -> list[str]:
    keys = [key_at(datetime.now(UTC) - timedelta(days=days)) for days in (15, 40)]
    bucket.files.update(dict.fromkeys(keys, b"good"))
    return keys


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    def clear() -> None:
        conn.execute(
            """truncate sources, labels, "user", verification, search_queries, stored_images, label_batches,
               label_candidates, jobs cascade"""
        )

    clear()
    conn.execute(
        """
        with source as (
          insert into sources (kind, name, domain) values ('shopify', 'Shop', 'shop.example.com') returning id
        ), label as (
          insert into labels (slug, name, kind, status) values ('minimal', 'Minimal', 'style', 'visible') returning id
        ), product as (
          insert into products (source_id, external_id, handle, title, store_name, url, price_cents, currency,
            label_ids)
          select source.id, n::text, 'shirt-' || n, E'Shirt "é"\\n' || n, 'Shop',
            'https://shop.example.com/products/' || n, 1000 + n, 'USD', array[label.id]
          from source, label, generate_series(1, 50) n
          returning id, label_ids
        ), image as (
          insert into product_images (product_id, position, key, w, h) select id, 1, 'p/extra', 100, 150 from product
        ), onboarding as (
          insert into onboarding_labels (position, label_id) select 1, id from label
        )
        insert into product_labels (product_id, label_id, weight, label_version)
        select id, label_ids[1], 0.7, 1 from product
        """
    )
    add_people(conn)
    yield conn
    clear()


def contents(conn: Connection) -> dict[str, tuple[int, str | None]]:
    tables = conn.execute("select tablename from pg_tables where schemaname = 'public'").fetchall()
    found: dict[str, tuple[int, str | None]] = {}
    for (table,) in tables:
        query = sql.SQL("select count(*), md5(string_agg(t::text, E'\\n' order by t::text)) from {} t")
        row = conn.execute(query.format(sql.Identifier(table))).fetchone()
        assert row is not None
        found[table] = (row[0], row[1])
    return found


def fake_program(directory: Path, name: str, script: str, monkeypatch: pytest.MonkeyPatch) -> None:
    program = directory / name
    program.write_text(f"#!/bin/sh\n{script}\n")
    program.chmod(0o755)
    monkeypatch.setenv("PATH", str(directory), prepend=":")


def job_status(db: Connection) -> tuple[str, str | None]:
    row = db.execute("select status, error from jobs where kind = 'save_backup'").fetchone()
    assert row is not None
    return row[0], row[1]


def test_a_backup_restores_into_an_empty_database_with_every_row(
    db: Connection, unmigrated_database_url: str, tmp_path: Path
) -> None:
    before = contents(db)
    assert [table for table, (count, _) in before.items() if count == 0] == []
    path = tmp_path / "postgres.dump"

    backups.dump(db, path)
    subprocess.run(
        ["pg_restore", "--no-owner", "--single-transaction", f"--dbname={unmigrated_database_url}", path], check=True
    )

    with psycopg.connect(unmigrated_database_url) as restored:
        assert contents(restored) == before


@pytest.mark.usefixtures("in_production")
def test_the_job_saves_a_backup_then_deletes_the_old_ones(
    db: Connection,
    lock_conn: Connection,
    bucket: FakeBucket,
    old_backups: list[str],
    caplog: pytest.LogCaptureFixture,
) -> None:
    caplog.set_level(logging.INFO)
    kept = key_at(datetime.now(UTC) - timedelta(days=13))
    bucket.files[kept] = b"good"
    enqueue(db, backups.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert job_status(db) == ("done", None)
    [saved] = bucket.files.keys() - {kept}
    assert kept in bucket.files
    assert bucket.files[saved].startswith(b"PGDMP")
    assert PERSONAL not in caplog.text


@pytest.mark.usefixtures("in_production")
@pytest.mark.parametrize(
    ("script", "reason"),
    [
        ("echo 'pg_dump: error: the server went away' >&2; exit 1", "the server went away"),
        ("exit 0", "pg_restore exited with 1"),
    ],
    ids=["fails", "writes nothing"],
)
def test_a_failed_dump_fails_the_job_and_keeps_older_backups(
    db: Connection,
    lock_conn: Connection,
    bucket: FakeBucket,
    old_backups: list[str],
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    caplog: pytest.LogCaptureFixture,
    script: str,
    reason: str,
) -> None:
    fake_program(tmp_path, "pg_dump", script, monkeypatch)
    enqueue(db, backups.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    status, error = job_status(db)
    assert status == "queued"
    assert error is not None and reason in error
    assert any(record.levelname == "ERROR" for record in caplog.records)
    assert list(bucket.files) == old_backups


def test_only_error_lines_of_a_failed_dump_are_reported(
    db: Connection, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake_program(tmp_path, "pg_dump", f"echo 'pg_dump: error: broke' >&2; echo '{PERSONAL}' >&2; exit 1", monkeypatch)

    with pytest.raises(BackupError) as error:
        backups.dump(db, tmp_path / "postgres.dump")

    assert str(error.value) == "pg_dump exited with 1: pg_dump: error: broke"


def test_a_dump_that_hangs_is_stopped(db: Connection, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    fake_program(tmp_path, "pg_dump", "exec sleep 30", monkeypatch)
    monkeypatch.setattr(backups, "DUMP_TIMEOUT", timedelta(seconds=0.2))

    with pytest.raises(BackupError, match="pg_dump took over"):
        backups.dump(db, tmp_path / "postgres.dump")


def test_a_dump_without_every_table_is_refused(db: Connection, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    fake_program(tmp_path, "pg_restore", "echo '1; 0 1 TABLE DATA public products postgres'", monkeypatch)

    with pytest.raises(BackupError, match=r"no data section for .*public user"):
        backups.dump(db, tmp_path / "postgres.dump")


@pytest.mark.usefixtures("in_production")
def test_a_database_without_products_is_not_backed_up(
    db: Connection, lock_conn: Connection, bucket: FakeBucket, old_backups: list[str]
) -> None:
    db.execute("truncate products cascade")
    enqueue(db, backups.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert job_status(db)[0] == "failed"
    assert list(bucket.files) == old_backups


@pytest.mark.usefixtures("in_production")
@pytest.mark.parametrize("problem", ["fail", "cut_short"])
def test_a_failed_upload_keeps_older_backups(
    db: Connection, lock_conn: Connection, bucket: FakeBucket, old_backups: list[str], problem: str
) -> None:
    setattr(bucket, problem, True)
    enqueue(db, backups.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert job_status(db)[0] == "queued"
    assert set(old_backups) <= bucket.files.keys()


def test_nothing_is_backed_up_outside_production(db: Connection, lock_conn: Connection, bucket: FakeBucket) -> None:
    enqueue(db, backups.JOB_KIND)

    assert run_once(db, lock_conn, HANDLERS)

    assert job_status(db) == ("done", None)
    assert bucket.files == {}


@pytest.mark.parametrize("name", ["IMAGES_BUCKET", "CATALOG_COPY_BUCKET", "CATALOG_COPY_READ_BUCKET"])
def test_backups_never_share_a_bucket(name: str) -> None:
    with pytest.raises(SharedBucketError, match=name):
        backups.refuse_shared_bucket("shared", {name: "shared"})
    backups.refuse_shared_bucket("backups-abc123", {name: "shared"})


def test_only_this_jobs_files_from_14_or_more_days_ago_expire() -> None:
    expired = ["postgres/2026-12-17T235959Z.dump", "postgres/2025-01-01T070000Z.dump"]
    kept = [
        "postgres/2026-12-18T000000Z.dump",
        "postgres/2026-12-31T070000Z.dump",
        "postgres/2025-13-45T070000Z.dump",
        "postgres/2025-01-01T070000Z.dump.txt",
        "postgres/before-launch.dump",
        "other/2025-01-01T070000Z.dump",
        "latest.json.gz",
    ]

    assert backups.expired([*kept, *expired], NOW) == expired


def test_the_backup_just_saved_is_never_deleted() -> None:
    bucket = FakeBucket()
    saved = key_at(NOW - timedelta(days=30))
    bucket.files = {saved: b"good", key_at(NOW - timedelta(days=31)): b"good"}

    assert backups.prune(bucket, saved, NOW) == 1
    assert list(bucket.files) == [saved]
