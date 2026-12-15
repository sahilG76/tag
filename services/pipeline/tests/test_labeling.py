import json
import logging
from collections.abc import Iterator
from datetime import timedelta
from decimal import Decimal
from pathlib import Path
from typing import Any
from uuid import UUID

import httpx2
import pytest
from anthropic import Anthropic
from psycopg import Connection
from psycopg.types.json import Jsonb

from tag_pipeline import labeling, labels
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.labeling import PendingProduct
from tag_pipeline.worker import run_once

RESULTS_FIXTURE = Path(__file__).parent / "fixtures" / "label_batch_results.jsonl"
BATCH_ID = "msgbatch_01TagLabelTest"


class FakeBatches:
    """Stands in for the Message Batches API behind the real SDK, through an httpx2 mock transport."""

    def __init__(self, events: list[str]) -> None:
        self.events = events
        self.created: list[dict[str, Any]] = []
        self.canceled: list[str] = []
        self.status = "in_progress"
        self.results: list[dict[str, Any]] = []

    def batch(self) -> dict[str, Any]:
        ended = self.status == "ended"
        return {
            "id": BATCH_ID,
            "type": "message_batch",
            "processing_status": self.status,
            "request_counts": {"processing": 0, "succeeded": 0, "errored": 0, "canceled": 0, "expired": 0},
            "created_at": "2026-12-15T07:00:00Z",
            "expires_at": "2026-12-16T07:00:00Z",
            "ended_at": "2026-12-15T07:30:00Z" if ended else None,
            "archived_at": None,
            "cancel_initiated_at": None,
            "results_url": f"https://api.anthropic.com/v1/messages/batches/{BATCH_ID}/results" if ended else None,
        }

    def handle(self, request: httpx2.Request) -> httpx2.Response:
        path = request.url.path
        if request.method == "POST" and path == "/v1/messages/batches":
            self.events.append("create")
            self.created.append(json.loads(request.content))
            return httpx2.Response(200, json=self.batch())
        if request.method == "POST" and path == f"/v1/messages/batches/{BATCH_ID}/cancel":
            self.canceled.append(BATCH_ID)
            return httpx2.Response(200, json=self.batch())
        if request.method == "GET" and path == f"/v1/messages/batches/{BATCH_ID}":
            return httpx2.Response(200, json=self.batch())
        if request.method == "GET" and path == f"/v1/messages/batches/{BATCH_ID}/results":
            return httpx2.Response(200, content="\n".join(json.dumps(row) for row in self.results).encode())
        return httpx2.Response(404, json={"type": "error", "error": {"type": "not_found_error", "message": path}})

    def client(self) -> Anthropic:
        transport = httpx2.MockTransport(self.handle)
        return Anthropic(api_key="test-key", http_client=httpx2.Client(transport=transport), max_retries=0)


class EventLog(logging.Handler):
    def __init__(self, events: list[str]) -> None:
        super().__init__()
        self.events = events

    def emit(self, record: logging.LogRecord) -> None:
        if record.getMessage().startswith("label batch estimate"):
            self.events.append("estimate")


@pytest.fixture
def db(conn: Connection) -> Iterator[Connection]:
    conn.execute("truncate label_batches, sources, labels cascade")
    labels.sync(conn, labels.load())
    yield conn


@pytest.fixture
def events() -> list[str]:
    return []


@pytest.fixture
def api(events: list[str]) -> FakeBatches:
    return FakeBatches(events)


@pytest.fixture
def source_id(db: Connection) -> UUID:
    row = db.execute(
        "insert into sources (kind, name, domain) values ('shopify', 'Example Goods', 'shop.example.com') returning id"
    ).fetchone()
    assert row is not None
    source: UUID = row[0]
    return source


def add_product(db: Connection, source_id: UUID, external_id: str, **fields: Any) -> UUID:
    values: dict[str, Any] = {
        "title": external_id.title(),
        "url": f"https://shop.example.com/products/{external_id}",
        "price_cents": 5000,
        "currency": "USD",
        "store_name": "Example Goods",
        "content_hash": f"hash-{external_id}",
        "source_images": [{"url": f"https://cdn.example.com/{external_id}.jpg", "width": 1600, "height": 2000}],
        "description": "<p>A product &amp; its story.</p>",
        "product_type": "Shirts",
        "retailer_tags": ["new"],
        "department": [],
        **fields,
    }
    values["source_images"] = Jsonb(values["source_images"])
    columns = ", ".join(values)
    placeholders = ", ".join(f"%({column})s" for column in values)
    row = db.execute(
        f"insert into products (source_id, external_id, {columns}) values (%(source_id)s, %(external_id)s, "
        f"{placeholders}) returning id",
        {"source_id": source_id, "external_id": external_id, **values},
    ).fetchone()
    assert row is not None
    product_id: UUID = row[0]
    return product_id


def label_id(db: Connection, slug: str) -> UUID:
    row = db.execute("select id from labels where slug = %s", (slug,)).fetchone()
    assert row is not None
    found: UUID = row[0]
    return found


def results_for(products: dict[str, UUID]) -> list[dict[str, Any]]:
    text = RESULTS_FIXTURE.read_text()
    for name, product_id in products.items():
        text = text.replace(f"{{{name}}}", str(product_id))
    return [json.loads(line) for line in text.splitlines() if line]


def pending_ids(db: Connection) -> set[UUID]:
    return {product.id for product in labeling.pending_products(db, 100)}


def add_sent_batch(db: Connection, count: int, *, created_at: str = "now()", status: str = "ended") -> None:
    db.execute(
        f"""
        insert into label_batches (provider_batch_id, label_version, items, product_count, estimated_cost_usd,
          status, created_at)
        values (gen_random_uuid()::text, 1, '[]', %s, 0.5, %s, {created_at})
        """,
        (count, status),
    )


def test_pending_products_are_found_from_state(db: Connection, source_id: UUID) -> None:
    new = add_product(db, source_id, "new")
    current = add_product(db, source_id, "current", label_version=1, labeled_content_hash="hash-current")
    old_version = add_product(db, source_id, "old", label_version=0, labeled_content_hash="hash-old")
    changed = add_product(db, source_id, "changed", label_version=1, labeled_content_hash="hash-before")
    add_product(db, source_id, "unlisted", listed=False)
    add_product(db, source_id, "no-photo", source_images=[])

    found = labeling.pending_products(db, 100)

    assert found[0].id == new
    assert {product.id for product in found} == {new, old_version, changed}
    assert current not in {product.id for product in found}
    assert found[0].image_url == "https://cdn.example.com/new.jpg"
    assert (found[0].image_width, found[0].image_height, found[0].needs_department) == (1600, 2000, True)


def test_pending_products_skip_products_in_a_batch_in_flight(db: Connection, source_id: UUID) -> None:
    in_flight = add_product(db, source_id, "in-flight")
    waiting = add_product(db, source_id, "waiting")
    db.execute(
        """
        insert into label_batches (provider_batch_id, label_version, items, product_count, estimated_cost_usd)
        values ('msgbatch_other', 1, %s, 1, 0.01)
        """,
        (Jsonb([{"product_id": str(in_flight), "content_hash": "hash-in-flight", "needs_department": True}]),),
    )

    assert pending_ids(db) == {waiting}


def test_submit_sends_one_batch_and_queues_its_poll(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    dress = add_product(db, source_id, "dress", product_type="Dresses", retailer_tags=["summer", "linen"])
    shirt = add_product(db, source_id, "shirt", department=["men"])

    label_batch_id = labeling.submit_batch(db, api.client())

    assert label_batch_id is not None
    [body] = api.created
    requests = {request["custom_id"]: request["params"] for request in body["requests"]}
    assert set(requests) == {str(dress), str(shirt)}
    params = requests[str(dress)]
    assert params["model"] == "claude-haiku-5-5"
    assert params["thinking"] == {"type": "disabled"}
    assert params["system"][0]["cache_control"] == {"type": "ephemeral"}
    schema = params["output_config"]["format"]["schema"]
    assert "workwear" in schema["properties"]["styles"]["items"]["properties"]["label"]["enum"]
    assert "outerwear" not in schema["properties"]["styles"]["items"]["properties"]["label"]["enum"]
    assert "dresses" in schema["properties"]["category"]["enum"]
    image, text = params["messages"][0]["content"]
    assert image == {"type": "image", "source": {"type": "url", "url": "https://cdn.example.com/dress.jpg"}}
    assert "Product type: Dresses" in text["text"]
    assert "Store tags: summer, linen" in text["text"]
    assert "Description: A product & its story." in text["text"]
    assert "Department: unknown" in text["text"]
    assert "Department: known" in requests[str(shirt)]["messages"][0]["content"][1]["text"]

    row = db.execute(
        "select provider_batch_id, label_version, product_count, status, items from label_batches where id = %s",
        (label_batch_id,),
    ).fetchone()
    assert row is not None
    assert row[:4] == (BATCH_ID, 1, 2, "submitted")
    assert {item["product_id"]: item["needs_department"] for item in row[4]} == {str(dress): True, str(shirt): False}
    poll = db.execute("select payload, run_after - now() from jobs where kind = 'poll_label_batch'").fetchone()
    assert poll is not None
    assert poll[0] == {"label_batch_id": str(label_batch_id)}
    assert timedelta(minutes=9) < poll[1] <= timedelta(minutes=10)


def test_the_cost_estimate_is_logged_before_the_batch_is_sent(
    db: Connection, source_id: UUID, api: FakeBatches, events: list[str], caplog: pytest.LogCaptureFixture
) -> None:
    add_product(db, source_id, "shirt")
    logger = logging.getLogger("tag_pipeline.labeling")
    handler = EventLog(events)
    logger.addHandler(handler)
    try:
        with caplog.at_level(logging.INFO, logger=logger.name):
            labeling.submit_batch(db, api.client())
    finally:
        logger.removeHandler(handler)

    assert events == ["estimate", "create"]
    row = db.execute("select estimated_cost_usd from label_batches").fetchone()
    assert row is not None
    assert row[0] > 0


def test_the_daily_cap_limits_products_sent(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    for index in range(4):
        add_product(db, source_id, f"product-{index}")
    add_sent_batch(db, labeling.DAILY_PRODUCT_CAP - 2)
    add_sent_batch(db, 3_000, created_at="now() - interval '1 day'")

    labeling.submit_batch(db, api.client())

    [body] = api.created
    assert len(body["requests"]) == 2
    assert labeling.sent_today(db) == labeling.DAILY_PRODUCT_CAP


def test_nothing_is_sent_once_the_daily_cap_is_reached(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    add_product(db, source_id, "shirt")
    add_sent_batch(db, labeling.DAILY_PRODUCT_CAP)

    assert labeling.submit_batch(db, api.client()) is None
    assert api.created == []


def test_a_batch_over_the_cost_cap_is_refused(
    db: Connection, source_id: UUID, api: FakeBatches, monkeypatch: pytest.MonkeyPatch
) -> None:
    add_product(db, source_id, "shirt")
    monkeypatch.setattr(labeling, "MAX_BATCH_COST_USD", Decimal("0.0001"))

    with pytest.raises(PermanentJobError, match="over the"):
        labeling.submit_batch(db, api.client())
    assert api.created == []
    assert db.execute("select count(*) from label_batches").fetchone() == (0,)


def test_a_full_day_of_products_is_estimated_under_the_cost_cap() -> None:
    menu = labeling.LabelMenu(
        styles=tuple(
            labeling.Label(label.id, label.slug, label.name, label.definition) for label in labels.load().styles
        ),
        categories=tuple(
            labeling.Label(label.id, label.slug, label.name, label.definition) for label in labels.load().categories
        ),
    )
    product = PendingProduct(
        id=UUID(int=1),
        content_hash="hash",
        title="Relaxed wool overshirt in charcoal",
        product_type="Shirts",
        retailer_tags=["outerwear", "FW26", "wool", "gender:Men"],
        description="x" * 10_000,
        image_url="https://cdn.example.com/a.jpg",
        image_width=None,
        image_height=None,
        needs_department=False,
    )
    system = labeling.system_prompt(menu)
    schema = labeling.output_schema(menu)

    estimate = labeling.estimate_cost([product] * labeling.DAILY_PRODUCT_CAP, system, schema)

    assert estimate.output_tokens == labeling.DAILY_PRODUCT_CAP * labeling.MAX_OUTPUT_TOKENS
    assert Decimal(1) < estimate.usd < labeling.MAX_BATCH_COST_USD


def test_image_tokens_scale_large_photos_down() -> None:
    assert labeling.image_tokens(1600, 2000) == 45 * 56
    assert labeling.image_tokens(280, 560) == 10 * 20
    assert labeling.image_tokens(None, None) == 56 * 56


def test_only_one_batch_is_in_flight(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    add_product(db, source_id, "shirt")
    first = labeling.submit_batch(db, api.client())
    add_product(db, source_id, "dress")
    db.execute("delete from jobs")

    assert labeling.submit_batch(db, api.client()) is None
    assert len(api.created) == 1
    poll = db.execute("select payload from jobs where kind = 'poll_label_batch'").fetchone()
    assert poll == ({"label_batch_id": str(first)},)


def test_a_batch_that_cannot_be_recorded_is_canceled(
    db: Connection, source_id: UUID, api: FakeBatches, monkeypatch: pytest.MonkeyPatch
) -> None:
    add_product(db, source_id, "shirt")

    def broken(conn: Connection, label_batch_id: UUID) -> UUID:
        raise RuntimeError("database went away")

    monkeypatch.setattr(labeling, "enqueue_poll", broken)

    with pytest.raises(RuntimeError):
        labeling.submit_batch(db, api.client())
    assert api.canceled == [BATCH_ID]
    assert db.execute("select count(*) from label_batches").fetchone() == (0,)


def test_a_batch_still_processing_is_polled_again(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    add_product(db, source_id, "shirt")
    label_batch_id = labeling.submit_batch(db, api.client())
    assert label_batch_id is not None
    db.execute("delete from jobs")

    assert labeling.collect_batch(db, api.client(), label_batch_id) is None

    assert db.execute("select count(*) from jobs where kind = 'poll_label_batch'").fetchone() == (1,)
    assert db.execute("select status from label_batches").fetchone() == ("submitted",)
    assert db.execute("select count(*) from product_labels").fetchone() == (0,)


def test_an_ended_batch_writes_labels(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    products = {
        "overshirt": add_product(db, source_id, "overshirt", department=["men"]),
        "dress": add_product(db, source_id, "dress"),
        "sneaker": add_product(db, source_id, "sneaker"),
        "tote": add_product(db, source_id, "tote"),
        "scarf": add_product(db, source_id, "scarf"),
        "cap": add_product(db, source_id, "cap"),
    }
    label_batch_id = labeling.submit_batch(db, api.client())
    assert label_batch_id is not None
    db.execute("delete from jobs")
    api.status = "ended"
    api.results = results_for(products)

    report = labeling.collect_batch(db, api.client(), label_batch_id)

    assert report is not None
    assert (report.labeled, report.failed) == (2, 4)
    weights = {
        (row[0], row[1]): row[2]
        for row in db.execute(
            "select p.external_id, l.slug, pl.weight from product_labels pl join products p on p.id = pl.product_id "
            "join labels l on l.id = pl.label_id where pl.label_version = 1"
        )
    }
    assert weights == {
        ("overshirt", "workwear"): pytest.approx(0.9),
        ("overshirt", "utility"): pytest.approx(0.6),
        ("overshirt", "minimal"): pytest.approx(0.3),
        ("overshirt", "outerwear"): 1.0,
        ("dress", "cottagecore"): pytest.approx(0.8),
        ("dress", "dresses"): 1.0,
    }
    stored = {
        row[0]: row[1:]
        for row in db.execute(
            "select external_id, label_version, labeled_content_hash, fit_note, department, "
            "label_ids = (select array_agg(label_id order by label_id) from product_labels where product_id = id) "
            "or (label_ids = '{}' and not exists (select 1 from product_labels where product_id = id)) "
            "from products"
        )
    }
    assert stored["overshirt"][:4] == (1, "hash-overshirt", "Relaxed fit, size down for a closer fit", ["men"])
    assert stored["dress"][:4] == (1, "hash-dress", None, ["women"])
    assert stored["sneaker"][:4] == (None, None, None, [])
    assert all(row[4] for row in stored.values())
    sorted_ids = db.execute("select label_ids from products where external_id = 'overshirt'").fetchone()
    assert sorted_ids is not None
    assert set(sorted_ids[0]) == {label_id(db, slug) for slug in ("workwear", "utility", "minimal", "outerwear")}
    assert db.execute(
        "select p.external_id, s.text from label_suggestions s join products p on p.id = s.product_id"
    ).fetchall() == [("dress", "Fairycore")]
    batch = db.execute(
        "select status, labeled, failed, input_tokens, output_tokens, cost_usd, ended_at is not null from label_batches"
    ).fetchone()
    assert batch == ("ended", 2, 4, 14_690, 1_204, labeling.cost_usd(14_690, 1_204), True)
    assert pending_ids(db) == {products[name] for name in ("sneaker", "tote", "scarf", "cap")}
    assert db.execute("select kind from jobs").fetchall() == [("label_products",)]


def test_collecting_twice_writes_once(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    products = {"overshirt": add_product(db, source_id, "overshirt")}
    label_batch_id = labeling.submit_batch(db, api.client())
    assert label_batch_id is not None
    api.status = "ended"
    api.results = results_for(products)[:1]
    labeling.collect_batch(db, api.client(), label_batch_id)

    assert labeling.collect_batch(db, api.client(), label_batch_id) is None
    assert db.execute("select labeled from label_batches").fetchone() == (1,)


def test_relabeling_replaces_old_labels(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    overshirt = add_product(db, source_id, "overshirt", label_version=1, labeled_content_hash="hash-before")
    goth = label_id(db, "goth")
    db.execute("insert into product_labels values (%s, %s, 0.7, 1)", (overshirt, goth))
    db.execute("update products set label_ids = array[%s::uuid] where id = %s", (goth, overshirt))
    db.execute("insert into label_suggestions (product_id, text) values (%s, 'Old idea')", (overshirt,))
    label_batch_id = labeling.submit_batch(db, api.client())
    assert label_batch_id is not None
    api.status = "ended"
    api.results = results_for({"overshirt": overshirt})[:1]

    labeling.collect_batch(db, api.client(), label_batch_id)

    slugs = {row[0] for row in db.execute("select l.slug from product_labels pl join labels l on l.id = pl.label_id")}
    assert slugs == {"workwear", "utility", "minimal", "outerwear"}
    assert db.execute("select count(*) from label_suggestions").fetchone() == (0,)
    assert pending_ids(db) == set()


def test_a_product_changed_while_in_flight_is_labeled_again(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    overshirt = add_product(db, source_id, "overshirt")
    label_batch_id = labeling.submit_batch(db, api.client())
    assert label_batch_id is not None
    db.execute("update products set content_hash = 'hash-new' where id = %s", (overshirt,))
    api.status = "ended"
    api.results = results_for({"overshirt": overshirt})[:1]

    labeling.collect_batch(db, api.client(), label_batch_id)

    assert pending_ids(db) == {overshirt}


def test_label_products_job_is_skipped_without_an_api_key(
    db: Connection,
    lock_conn: Connection,
    source_id: UUID,
    monkeypatch: pytest.MonkeyPatch,
    caplog: pytest.LogCaptureFixture,
) -> None:
    add_product(db, source_id, "shirt")
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    enqueue(db, "label_products")

    with caplog.at_level(logging.WARNING):
        assert run_once(db, lock_conn, HANDLERS)

    assert db.execute("select status from jobs").fetchone() == ("done",)
    assert "ANTHROPIC_API_KEY is not set" in caplog.text
    assert db.execute("select count(*) from label_batches").fetchone() == (0,)


def test_poll_job_with_a_bad_payload_fails_without_retrying(db: Connection, lock_conn: Connection) -> None:
    enqueue(db, "poll_label_batch", {"label_batch_id": "nope"})

    assert run_once(db, lock_conn, HANDLERS)

    assert db.execute("select status from jobs").fetchone() == ("failed",)


def test_client_from_env_needs_a_key() -> None:
    assert labeling.client_from_env({}) is None
    assert labeling.client_from_env({"ANTHROPIC_API_KEY": "sk-test"}) is not None
