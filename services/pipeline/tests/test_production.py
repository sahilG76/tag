import logging
from collections.abc import Iterator
from datetime import date
from uuid import UUID, uuid7

import httpx
import pytest
from psycopg import Connection
from pydantic import JsonValue

from tag_pipeline import cron, images, labeling, production, shopify, store_client
from tag_pipeline.config import Settings
from tag_pipeline.cron import AFTER_IMPORTS, SCHEDULES, enqueue_today
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import enqueue
from tag_pipeline.production import NotProductionError, is_production
from tag_pipeline.refresh import Refresh
from tag_pipeline.worker import refresher, run_once

PRODUCTION = "dfbdede9-683c-4a14-841c-b9f69ce80bf6"
PREVIEW = "ba8e5f05-2add-46a7-beb3-31a73b9d6976"
TODAY = date(2026, 12, 28)

NOT_PRODUCTION: list[dict[str, str]] = [
    {},
    {"RAILWAY_ENVIRONMENT_ID": PRODUCTION},
    {"PRODUCTION_ENVIRONMENT_ID": PRODUCTION},
    {"RAILWAY_ENVIRONMENT_ID": "", "PRODUCTION_ENVIRONMENT_ID": ""},
    {"RAILWAY_ENVIRONMENT_ID": PRODUCTION, "PRODUCTION_ENVIRONMENT_ID": ""},
    {"RAILWAY_ENVIRONMENT_ID": "", "PRODUCTION_ENVIRONMENT_ID": PRODUCTION},
    {"RAILWAY_ENVIRONMENT_ID": PREVIEW, "PRODUCTION_ENVIRONMENT_ID": PRODUCTION},
    {
        "RAILWAY_ENVIRONMENT_ID": PREVIEW,
        "RAILWAY_ENVIRONMENT_NAME": "production",
        "PRODUCTION_ENVIRONMENT_ID": PRODUCTION,
    },
]


@pytest.fixture(
    params=NOT_PRODUCTION, ids=lambda env: ",".join(f"{k}={v[:4]}" for k, v in env.items()) or "nothing set"
)
def outside_production(request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch) -> dict[str, str]:
    env: dict[str, str] = request.param
    for name, value in env.items():
        monkeypatch.setenv(name, value)
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-test")
    return env


@pytest.fixture
def no_network(monkeypatch: pytest.MonkeyPatch) -> None:
    def refuse(*args: object, **kwargs: object) -> None:
        raise AssertionError("something resolved a host outside production")

    monkeypatch.setattr(store_client, "_resolve", refuse)


@pytest.fixture
def product_id(conn: Connection) -> Iterator[UUID]:
    conn.execute("truncate sources, label_batches cascade")
    source = conn.execute(
        "insert into sources (kind, name, domain) values ('shopify', 'Shop', 'shop.example.com') returning id"
    ).fetchone()
    assert source is not None
    row = conn.execute(
        """
        insert into products (source_id, external_id, handle, title, store_name, url, price_cents, currency,
          source_images)
        values (%s, '1', 'shirt', 'Shirt', 'Shop', 'https://shop.example.com/products/shirt', 1000, 'USD',
          '[{"url": "https://cdn.example.com/a.jpg"}]')
        returning id
        """,
        (source[0],),
    ).fetchone()
    assert row is not None
    yield row[0]


def test_production_is_two_equal_ids(in_production: None) -> None:
    assert is_production({"RAILWAY_ENVIRONMENT_ID": PRODUCTION, "PRODUCTION_ENVIRONMENT_ID": PRODUCTION})
    assert is_production()


def test_anything_else_is_not_production(outside_production: dict[str, str]) -> None:
    assert not is_production(outside_production)
    assert not is_production()


def test_no_client_can_be_made_outside_production(outside_production: dict[str, str]) -> None:
    with pytest.raises(NotProductionError):
        shopify.client()
    with pytest.raises(NotProductionError):
        images.client()
    with pytest.raises(NotProductionError):
        labeling.client_from_env()


def test_clients_can_be_made_in_production(in_production: None, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-test")

    shopify.client().close()
    images.client().close()
    assert labeling.client_from_env() is not None


def test_tests_can_use_a_fake_transport_anywhere() -> None:
    transport = httpx.MockTransport(lambda request: httpx.Response(200))

    shopify.client(transport).close()
    images.client(transport).close()


def test_the_cron_queues_only_the_heartbeat_and_the_load_outside_production(
    conn: Connection, product_id: UUID, outside_production: dict[str, str]
) -> None:
    enqueue_today(conn, TODAY)

    kinds = conn.execute("select kind from jobs order by run_after").fetchall()
    assert kinds == [("heartbeat",), ("load_catalog_copy",)]


@pytest.mark.parametrize("production_id", [None, ""])
def test_a_missing_production_id_fails_the_cron_run_and_logs_an_error(
    conn: Connection,
    database_url: str,
    product_id: UUID,
    monkeypatch: pytest.MonkeyPatch,
    caplog: pytest.LogCaptureFixture,
    production_id: str | None,
) -> None:
    monkeypatch.setenv("DATABASE_URL", database_url)
    monkeypatch.setenv("RAILWAY_ENVIRONMENT_ID", PRODUCTION)
    if production_id is not None:
        monkeypatch.setenv("PRODUCTION_ENVIRONMENT_ID", production_id)

    with caplog.at_level(logging.INFO), pytest.raises(SystemExit) as exit_info:
        cron.main()

    assert exit_info.value.code == 1
    errors = [record.getMessage() for record in caplog.records if record.levelno == logging.ERROR]
    assert len(errors) == 1
    assert "PRODUCTION_ENVIRONMENT_ID is not set" in errors[0]
    assert conn.execute("select count(*) from jobs where kind = 'import_source'").fetchone() == (0,)


@pytest.mark.parametrize("current", [PREVIEW, ""])
def test_a_test_environment_or_a_laptop_skips_quietly(
    conn: Connection,
    database_url: str,
    monkeypatch: pytest.MonkeyPatch,
    caplog: pytest.LogCaptureFixture,
    current: str,
) -> None:
    monkeypatch.setenv("DATABASE_URL", database_url)
    monkeypatch.setenv("RAILWAY_ENVIRONMENT_ID", current)
    if current:
        monkeypatch.setenv("PRODUCTION_ENVIRONMENT_ID", PRODUCTION)

    with caplog.at_level(logging.INFO):
        cron.main()

    assert [record for record in caplog.records if record.levelno >= logging.WARNING] == []


def test_the_cron_queues_everything_in_production(conn: Connection, product_id: UUID, in_production: None) -> None:
    enqueue_today(conn, TODAY)

    kinds = [row[0] for row in conn.execute("select kind from jobs order by run_after").fetchall()]
    assert kinds == [
        *(schedule.kind for schedule in SCHEDULES),
        "import_source",
        *(schedule.kind for schedule in AFTER_IMPORTS),
    ]


@pytest.mark.parametrize(
    "kind",
    ["import_source", "copy_images", "label_products", "poll_label_batch", "refresh_product", "save_catalog_copy"],
)
def test_queued_jobs_finish_without_leaving_the_environment(
    conn: Connection,
    lock_conn: Connection,
    product_id: UUID,
    kind: str,
    no_network: None,
    outside_production: dict[str, str],
) -> None:
    source_id = conn.execute("select source_id from products").fetchone()
    assert source_id is not None
    payload: JsonValue = {"source_id": str(source_id[0]), "product_id": str(product_id), "label_batch_id": str(uuid7())}
    before = conn.execute("select * from products").fetchall()
    enqueue(conn, kind, payload)

    assert run_once(conn, lock_conn, HANDLERS)

    assert conn.execute("select kind, status from jobs").fetchall() == [(kind, "done")]
    assert conn.execute("select * from products").fetchall() == before
    assert conn.execute("select count(*) from label_batches").fetchone() == (0,)


def test_opening_products_asks_no_store_and_logs_once(
    database_url: str,
    product_id: UUID,
    no_network: None,
    outside_production: dict[str, str],
    caplog: pytest.LogCaptureFixture,
) -> None:
    refresh_one = refresher(Settings(database_url=database_url))

    with caplog.at_level(logging.INFO, logger=production.__name__):
        assert [refresh_one(product_id) for _ in range(3)] == [Refresh.SKIPPED] * 3

    [record] = caplog.records
    assert record.getMessage().startswith("refresh_product is off: ")
