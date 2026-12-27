import json
import logging
from collections import Counter
from collections.abc import Callable, Iterator
from datetime import UTC, datetime, timedelta
from decimal import Decimal
from pathlib import Path
from typing import Any
from uuid import UUID, uuid7

import httpx2
import pytest
from anthropic import Anthropic, APIStatusError
from psycopg import Connection
from psycopg.types.json import Jsonb

from tag_pipeline import labeling, labels
from tag_pipeline.handlers import HANDLERS
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.labeling import PendingProduct
from tag_pipeline.worker import run_once

pytestmark = pytest.mark.usefixtures("in_production")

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
        self.create_errors: list[int] = []
        self.listed: list[dict[str, Any]] = []
        self.on_retrieve: Callable[[], None] | None = None
        self.on_create: Callable[[], None] | None = None
        self.results_by_id: dict[str, list[dict[str, Any]]] = {}

    def batch(
        self,
        batch_id: str = BATCH_ID,
        created_at: str = "2026-12-15T07:00:00Z",
        processing: int = 0,
        status: str | None = None,
    ) -> dict[str, Any]:
        status = status or self.status
        ended = status == "ended"
        return {
            "id": batch_id,
            "type": "message_batch",
            "processing_status": status,
            "request_counts": {"processing": processing, "succeeded": 0, "errored": 0, "canceled": 0, "expired": 0},
            "created_at": created_at,
            "expires_at": "2026-12-16T07:00:00Z",
            "ended_at": "2026-12-15T07:30:00Z" if ended else None,
            "archived_at": None,
            "cancel_initiated_at": None,
            "results_url": f"https://api.anthropic.com/v1/messages/batches/{batch_id}/results" if ended else None,
        }

    def handle(self, request: httpx2.Request) -> httpx2.Response:
        path = request.url.path
        if request.method == "POST" and path == "/v1/messages/batches":
            self.events.append("create")
            self.created.append(json.loads(request.content))
            if self.on_create is not None:
                self.on_create()
            if self.create_errors:
                status = self.create_errors.pop(0)
                return httpx2.Response(status, json={"type": "error", "error": {"type": "api_error", "message": "x"}})
            return httpx2.Response(200, json=self.batch())
        if request.method == "GET" and path == "/v1/messages/batches":
            return httpx2.Response(
                200,
                json={
                    "data": self.listed,
                    "has_more": False,
                    "first_id": self.listed[0]["id"] if self.listed else None,
                    "last_id": self.listed[-1]["id"] if self.listed else None,
                },
            )
        if request.method == "POST" and path.endswith("/cancel"):
            batch_id = path.split("/")[-2]
            self.canceled.append(batch_id)
            return httpx2.Response(200, json=self.batch(batch_id))
        if request.method == "GET" and path.endswith("/results"):
            batch_id = path.split("/")[-2]
            rows = self.results_by_id.get(batch_id, self.results)
            return httpx2.Response(200, content="\n".join(json.dumps(row) for row in rows).encode())
        if request.method == "GET" and path.startswith("/v1/messages/batches/"):
            batch_id = path.split("/")[-1]
            if self.on_retrieve is not None:
                self.on_retrieve()
            listed = next((batch for batch in self.listed if batch["id"] == batch_id), None)
            return httpx2.Response(200, json=listed or self.batch(batch_id))
        return httpx2.Response(404, json={"type": "error", "error": {"type": "not_found_error", "message": path}})

    def client(self) -> Anthropic:
        transport = httpx2.MockTransport(self.handle)
        return Anthropic(api_key="test-key", http_client=httpx2.Client(transport=transport))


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
        "text_imported_at": "now",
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


def request_ids(db: Connection, label_batch_id: UUID) -> dict[UUID, str]:
    row = db.execute("select items from label_batches where id = %s", (label_batch_id,)).fetchone()
    assert row is not None
    return {UUID(item["product_id"]): f"{label_batch_id.hex}_{index}" for index, item in enumerate(row[0])}


def results_for(db: Connection, label_batch_id: UUID, products: dict[str, UUID]) -> list[dict[str, Any]]:
    ids = request_ids(db, label_batch_id)
    text = RESULTS_FIXTURE.read_text()
    for name, product_id in products.items():
        text = text.replace(f"{{{name}}}", ids.get(product_id, f"unsent_{name}"))
    return [json.loads(line) for line in text.splitlines() if line]


def pending_ids(db: Connection) -> set[UUID]:
    return {product.id for product in labeling.pending_products(db, 100)}


def add_sent_batch(
    db: Connection,
    count: int,
    *,
    created_at: str = "now()",
    status: str = "ended",
    estimated: Decimal = Decimal("0.5"),
    cost: Decimal | None = None,
) -> None:
    db.execute(
        f"""
        insert into label_batches (provider_batch_id, label_version, items, product_count, estimated_cost_usd,
          cost_usd, status, created_at)
        values (gen_random_uuid()::text, 1, '[]', %s, %s, %s, %s, {created_at})
        """,
        (count, estimated, cost, status),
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
    ids = request_ids(db, label_batch_id)
    requests = {request["custom_id"]: request["params"] for request in body["requests"]}
    assert set(requests) == {ids[dress], ids[shirt]}
    assert all(custom_id.startswith(f"{label_batch_id.hex}_") for custom_id in requests)
    params = requests[ids[dress]]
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
    assert "Department: known" in requests[ids[shirt]]["messages"][0]["content"][1]["text"]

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


def test_a_full_day_of_products_spans_batches_within_the_monthly_cap() -> None:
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
    assert labeling.MAX_BATCH_COST_USD < estimate.usd < labeling.MONTHLY_COST_CAP_USD


MONTH_START = "date_trunc('month', now() at time zone 'utc') at time zone 'utc'"


def test_spent_this_month_counts_actual_cost_else_the_estimate(db: Connection) -> None:
    add_sent_batch(db, 10, estimated=Decimal("0.9"), cost=Decimal("0.4"))
    add_sent_batch(db, 10, estimated=Decimal("0.7"))
    add_sent_batch(db, 10, created_at=MONTH_START, estimated=Decimal("0.2"))
    add_sent_batch(db, 10, created_at=f"{MONTH_START} - interval '1 second'", estimated=Decimal("3"))

    assert labeling.spent_this_month(db) == Decimal("1.3")


def test_a_batch_that_would_pass_the_monthly_cap_is_refused(
    db: Connection, source_id: UUID, api: FakeBatches, caplog: pytest.LogCaptureFixture
) -> None:
    add_product(db, source_id, "shirt")
    add_sent_batch(db, 10, created_at=MONTH_START, estimated=labeling.MONTHLY_COST_CAP_USD)

    with caplog.at_level(logging.INFO, logger="tag_pipeline.labeling"):
        assert labeling.submit_batch(db, api.client()) is None

    assert api.created == []
    assert "monthly labeling cap" in caplog.text
    assert db.execute("select count(*) from label_batches where status = 'pending'").fetchone() == (0,)
    assert pending_ids(db) != set()


def test_a_batch_is_cut_to_what_the_monthly_cap_leaves(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    for index in range(3):
        add_product(db, source_id, f"product-{index}")
    menu = labeling.load_menu(db)
    one = labeling.estimate_cost(
        labeling.pending_products(db, 1), labeling.system_prompt(menu), labeling.output_schema(menu)
    )
    add_sent_batch(db, 10, estimated=labeling.MONTHLY_COST_CAP_USD - one.usd * Decimal("1.5"))

    assert labeling.submit_batch(db, api.client()) is not None

    [body] = api.created
    assert len(body["requests"]) == 1
    assert labeling.spent_this_month(db) <= labeling.MONTHLY_COST_CAP_USD


def test_last_months_spend_does_not_count_against_the_monthly_cap(
    db: Connection, source_id: UUID, api: FakeBatches
) -> None:
    add_product(db, source_id, "shirt")
    add_sent_batch(db, 10, created_at=f"{MONTH_START} - interval '1 second'", estimated=labeling.MONTHLY_COST_CAP_USD)

    assert labeling.submit_batch(db, api.client()) is not None
    assert len(api.created) == 1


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


def test_a_batch_whose_id_cannot_be_recorded_is_adopted_later(
    db: Connection, source_id: UUID, api: FakeBatches, monkeypatch: pytest.MonkeyPatch
) -> None:
    add_product(db, source_id, "shirt")

    def broken(conn: Connection, label_batch_id: UUID) -> UUID:
        raise RuntimeError("database went away")

    with monkeypatch.context() as patch:
        patch.setattr(labeling, "enqueue_poll", broken)
        with pytest.raises(RuntimeError):
            labeling.submit_batch(db, api.client())
    assert db.execute("select status, provider_batch_id from label_batches").fetchone() == ("pending", None)

    db.execute("update label_batches set created_at = now() - interval '20 minutes'")
    row = db.execute("select id from label_batches").fetchone()
    assert row is not None
    api.listed = [listed_batch(api, BATCH_ID, 19, 1, "ended")]
    api.results_by_id[BATCH_ID] = ours(row[0])
    labeling.submit_batch(db, api.client())

    assert len(api.created) == 1
    assert api.canceled == []
    assert db.execute("select status, provider_batch_id from label_batches").fetchone() == ("submitted", BATCH_ID)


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
    api.results = results_for(db, label_batch_id, products)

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
    api.results = results_for(db, label_batch_id, products)[:1]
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
    api.results = results_for(db, label_batch_id, {"overshirt": overshirt})[:1]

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
    api.results = results_for(db, label_batch_id, {"overshirt": overshirt})[:1]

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
    production = {"RAILWAY_ENVIRONMENT_ID": "production-id", "PRODUCTION_ENVIRONMENT_ID": "production-id"}
    assert labeling.client_from_env(production) is None
    assert labeling.client_from_env({**production, "ANTHROPIC_API_KEY": "sk-test"}) is not None


def add_pending_batch(db: Connection, products: list[UUID], age: str) -> UUID:
    items = [{"product_id": str(product), "content_hash": None, "needs_department": True} for product in products]
    row = db.execute(
        f"""
        insert into label_batches (label_version, items, product_count, estimated_cost_usd, status, created_at)
        values (1, %s, %s, 0.01, 'pending', now() - interval '{age}') returning id
        """,
        (Jsonb(items), len(products)),
    ).fetchone()
    assert row is not None
    label_batch_id: UUID = row[0]
    return label_batch_id


def listed_batch(
    api: FakeBatches, batch_id: str, minutes_ago: int, processing: int, status: str = "in_progress"
) -> dict[str, Any]:
    created = db_now() - timedelta(minutes=minutes_ago)
    return api.batch(batch_id, created.isoformat().replace("+00:00", "Z"), processing, status)


def db_now() -> datetime:
    return datetime.now(UTC)


def test_create_is_never_retried_and_leaves_a_pending_row(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    add_product(db, source_id, "shirt")
    api.create_errors = [500, 500, 500]

    with pytest.raises(APIStatusError):
        labeling.submit_batch(db, api.client())

    assert len(api.created) == 1
    assert db.execute("select status, provider_batch_id, product_count from label_batches").fetchone() == (
        "pending",
        None,
        1,
    )
    assert labeling.submit_batch(db, api.client()) is None
    assert len(api.created) == 1


def test_a_create_rejected_outright_drops_the_pending_row(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    add_product(db, source_id, "shirt")
    api.create_errors = [400]

    with pytest.raises(PermanentJobError):
        labeling.submit_batch(db, api.client())

    assert db.execute("select count(*) from label_batches").fetchone() == (0,)


def ours(label_batch_id: UUID) -> list[dict[str, Any]]:
    return [{"custom_id": f"{label_batch_id.hex}_0", "result": {"type": "expired"}}]


def test_reconcile_adopts_an_ended_batch_carrying_the_rows_prefix(
    db: Connection, source_id: UUID, api: FakeBatches
) -> None:
    shirt = add_product(db, source_id, "shirt")
    dress = add_product(db, source_id, "dress")
    pending = add_pending_batch(db, [shirt, dress], "20 minutes")
    api.listed = [
        listed_batch(api, "msgbatch_unrelated", 18, 7, "ended"),
        listed_batch(api, BATCH_ID, 19, 2, "ended"),
        listed_batch(api, "msgbatch_older", 60, 2, "ended"),
    ]
    api.results_by_id[BATCH_ID] = ours(pending)

    assert labeling.submit_batch(db, api.client()) is None

    assert api.created == []
    assert api.canceled == []
    assert db.execute("select status, provider_batch_id from label_batches where id = %s", (pending,)).fetchone() == (
        "submitted",
        BATCH_ID,
    )
    assert db.execute("select payload from jobs where kind = 'poll_label_batch'").fetchone() == (
        {"label_batch_id": str(pending)},
    )


def test_reconcile_never_adopts_or_cancels_another_environments_batch(
    db: Connection, source_id: UUID, api: FakeBatches
) -> None:
    shirt = add_product(db, source_id, "shirt")
    pending = add_pending_batch(db, [shirt], "20 minutes")
    other_row = uuid7()
    api.listed = [listed_batch(api, "msgbatch_other_env", 19, 1, "ended")]
    api.results_by_id["msgbatch_other_env"] = ours(other_row)

    labeling.submit_batch(db, api.client())

    assert api.canceled == []
    assert db.execute("select status from label_batches where id = %s", (pending,)).fetchone() == ("abandoned",)
    assert db.execute(
        "select count(*) from label_batches where provider_batch_id = 'msgbatch_other_env'"
    ).fetchone() == (0,)


def test_reconcile_waits_while_a_matching_batch_cannot_be_verified(
    db: Connection, source_id: UUID, api: FakeBatches
) -> None:
    shirt = add_product(db, source_id, "shirt")
    pending = add_pending_batch(db, [shirt], "20 minutes")
    api.listed = [listed_batch(api, "msgbatch_maybe", 19, 1, "in_progress")]

    assert labeling.submit_batch(db, api.client()) is None

    assert api.canceled == []
    assert api.created == []
    assert db.execute("select status, provider_batch_id from label_batches where id = %s", (pending,)).fetchone() == (
        "pending",
        None,
    )


def test_reconcile_skips_rows_another_job_is_settling(
    db: Connection, lock_conn: Connection, source_id: UUID, api: FakeBatches
) -> None:
    shirt = add_product(db, source_id, "shirt")
    pending = add_pending_batch(db, [shirt], "20 minutes")
    db.execute("set lock_timeout = '1s'")
    with lock_conn.transaction():
        lock_conn.execute("select 1 from label_batches where id = %s for update", (pending,))

        assert labeling.submit_batch(db, api.client()) is None

    assert db.execute("select status from label_batches where id = %s", (pending,)).fetchone() == ("pending",)
    assert api.created == []


def test_reconcile_abandons_a_pending_row_whose_batch_never_landed(
    db: Connection, source_id: UUID, api: FakeBatches
) -> None:
    shirt = add_product(db, source_id, "shirt")
    pending = add_pending_batch(db, [shirt], "20 minutes")

    labeling.submit_batch(db, api.client())

    assert db.execute("select status from label_batches where id = %s", (pending,)).fetchone() == ("abandoned",)
    [body] = api.created
    assert len(body["requests"]) == 1
    assert body["requests"][0]["custom_id"] != str(shirt)


def test_an_abandoned_batch_still_counts_toward_the_month(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    shirt = add_product(db, source_id, "shirt")
    pending = add_pending_batch(db, [shirt], "20 minutes")
    estimated = db.execute("select estimated_cost_usd from label_batches where id = %s", (pending,)).fetchone()
    assert estimated is not None

    labeling.reconcile_pending(db, api.client())

    assert labeling.spent_this_month(db) == estimated[0]
    assert pending_ids(db) == {shirt}


def test_reconcile_leaves_a_young_pending_row(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    shirt = add_product(db, source_id, "shirt")
    add_product(db, source_id, "dress")
    pending = add_pending_batch(db, [shirt], "1 minute")

    assert labeling.submit_batch(db, api.client()) is None

    assert api.created == []
    assert db.execute("select status from label_batches where id = %s", (pending,)).fetchone() == ("pending",)


def test_an_estimate_over_the_cost_cap_shrinks_the_batch(
    db: Connection, source_id: UUID, api: FakeBatches, monkeypatch: pytest.MonkeyPatch
) -> None:
    for index in range(3):
        add_product(db, source_id, f"product-{index}")
    menu = labeling.load_menu(db)
    one = labeling.estimate_cost(
        labeling.pending_products(db, 1), labeling.system_prompt(menu), labeling.output_schema(menu)
    )
    monkeypatch.setattr(labeling, "MAX_BATCH_COST_USD", one.usd * Decimal("1.5"))

    labeling.submit_batch(db, api.client())

    [body] = api.created
    assert len(body["requests"]) == 1


def test_products_that_keep_failing_back_off(db: Connection, source_id: UUID) -> None:
    fresh = add_product(db, source_id, "fresh")
    failed_once = add_product(db, source_id, "failed-once", label_failures=1, label_failed_at="now")
    add_product(db, source_id, "failing", label_failures=3, label_failed_at="now")
    rested = add_product(
        db,
        source_id,
        "rested",
        label_failures=3,
        label_failed_at=db_now() - labeling.FAILURE_BACKOFF - timedelta(hours=1),
    )

    found = [product.id for product in labeling.pending_products(db, 100)]

    assert found == [fresh, failed_once, rested]


def test_collecting_records_failures_and_clears_them_on_success(
    db: Connection, source_id: UUID, api: FakeBatches
) -> None:
    products = {
        "overshirt": add_product(db, source_id, "overshirt", label_failures=2, label_failed_at="now"),
        "sneaker": add_product(db, source_id, "sneaker", label_failures=1, label_failed_at="now"),
    }
    label_batch_id = labeling.submit_batch(db, api.client())
    assert label_batch_id is not None
    api.status = "ended"
    sent = set(request_ids(db, label_batch_id).values())
    api.results = [row for row in results_for(db, label_batch_id, products) if row["custom_id"] in sent]

    labeling.collect_batch(db, api.client(), label_batch_id)

    failures: dict[str, int] = dict(db.execute("select external_id, label_failures from products").fetchall())
    assert failures == {"overshirt": 0, "sneaker": 2}


def test_a_batch_collected_meanwhile_is_not_written_twice(
    db: Connection, lock_conn: Connection, source_id: UUID, api: FakeBatches
) -> None:
    products = {"overshirt": add_product(db, source_id, "overshirt")}
    label_batch_id = labeling.submit_batch(db, api.client())
    assert label_batch_id is not None
    api.status = "ended"
    api.results = results_for(db, label_batch_id, products)[:1]

    def other_job_collects() -> None:
        lock_conn.execute("update label_batches set status = 'ended' where id = %s", (label_batch_id,))

    api.on_retrieve = other_job_collects

    assert labeling.collect_batch(db, api.client(), label_batch_id) is None
    assert db.execute("select count(*) from product_labels").fetchone() == (0,)


def test_products_not_imported_since_labeling_inputs_existed_wait(db: Connection, source_id: UUID) -> None:
    add_product(db, source_id, "old", text_imported_at=None)
    imported = add_product(db, source_id, "imported")

    assert pending_ids(db) == {imported}


def test_labeling_waits_while_imports_are_pending(db: Connection, source_id: UUID, api: FakeBatches) -> None:
    add_product(db, source_id, "shirt")
    enqueue(db, "import_source", {"source_id": str(source_id)})

    assert labeling.submit_batch(db, api.client()) is None

    assert api.created == []
    deferred = db.execute("select run_after - now() from jobs where kind = 'label_products'").fetchone()
    assert deferred is not None
    assert deferred[0] > timedelta(minutes=5)


def test_an_ambiguous_send_queues_labeling_after_the_grace_period(
    db: Connection, source_id: UUID, api: FakeBatches
) -> None:
    add_product(db, source_id, "shirt")
    api.create_errors = [503]

    with pytest.raises(APIStatusError):
        labeling.submit_batch(db, api.client())

    queued = db.execute("select run_after - now() from jobs where kind = 'label_products'").fetchone()
    assert queued is not None
    assert labeling.PENDING_GRACE < queued[0] <= labeling.PENDING_GRACE + timedelta(minutes=2)


@pytest.mark.parametrize("status", [408, 429])
def test_rate_limits_and_request_timeouts_are_retried(
    db: Connection, source_id: UUID, api: FakeBatches, status: int
) -> None:
    add_product(db, source_id, "shirt")
    api.create_errors = [status]

    with pytest.raises(APIStatusError) as raised:
        labeling.submit_batch(db, api.client())

    assert not isinstance(raised.value, PermanentJobError)
    assert db.execute("select count(*) from label_batches").fetchone() == (0,)


def test_a_batch_whose_row_was_settled_meanwhile_is_canceled(
    db: Connection, lock_conn: Connection, source_id: UUID, api: FakeBatches
) -> None:
    add_product(db, source_id, "shirt")

    def settled_by_another_job() -> None:
        lock_conn.execute("update label_batches set status = 'abandoned'")

    api.on_create = settled_by_another_job

    assert labeling.submit_batch(db, api.client()) is None

    assert api.canceled == [BATCH_ID]
    assert db.execute("select status from label_batches").fetchall() == [("abandoned",)]
    assert labeling.spent_this_month(db) > 0
    assert db.execute("select count(*) from jobs where kind = 'poll_label_batch'").fetchone() == (0,)


def add_store(db: Connection, name: str) -> UUID:
    row = db.execute(
        "insert into sources (kind, name, domain) values ('shopify', %s, %s) returning id",
        (name, f"{name}.example.com"),
    ).fetchone()
    assert row is not None
    store: UUID = row[0]
    return store


def test_pending_products_take_turns_across_stores_with_tagged_ones_first(
    db: Connection, tag_product: Callable[[UUID], None]
) -> None:
    big, middle, small = (add_store(db, name) for name in ("big", "middle", "small"))
    of_store = {add_product(db, big, f"big-{n}"): "big" for n in range(20)}
    of_store |= {add_product(db, middle, f"middle-{n}"): "middle" for n in range(6)}
    of_store |= {add_product(db, small, f"small-{n}"): "small" for n in range(2)}
    tagged = [product_id for product_id, store in of_store.items() if store == "big"][-2:]
    for product_id in tagged:
        tag_product(product_id)

    found = [product.id for product in labeling.pending_products(db, 13)]

    assert set(found[:2]) == set(tagged)
    assert Counter(of_store[product_id] for product_id in found[2:8]) == {"big": 2, "middle": 2, "small": 2}
    assert Counter(of_store[product_id] for product_id in found[8:]) == {"big": 3, "middle": 2} or Counter(
        of_store[product_id] for product_id in found[8:]
    ) == {"big": 2, "middle": 3}


def test_the_months_budget_is_spread_evenly_across_stores(
    db: Connection, api: FakeBatches, monkeypatch: pytest.MonkeyPatch
) -> None:
    sizes = {"gymshark": 60, "edikted": 40, "small-a": 12, "small-b": 12}
    of_store: dict[str, str] = {}
    for name, size in sizes.items():
        store = add_store(db, name)
        for n in range(size):
            of_store[str(add_product(db, store, f"{name}-{n}"))] = name
    menu = labeling.load_menu(db)
    one = labeling.estimate_cost(
        labeling.pending_products(db, 1), labeling.system_prompt(menu), labeling.output_schema(menu)
    )
    monkeypatch.setattr(labeling, "MONTHLY_COST_CAP_USD", one.usd * 41)
    monkeypatch.setattr(labeling, "MAX_BATCH_COST_USD", one.usd * Decimal("16.5"))

    while labeling.submit_batch(db, api.client()) is not None:
        db.execute("update label_batches set status = 'ended', provider_batch_id = gen_random_uuid()::text")
        db.execute(
            """
            update products set label_version = 1, labeled_content_hash = content_hash
            where id in (select (item ->> 'product_id')::uuid from label_batches, jsonb_array_elements(items) item)
            """
        )

    rows = db.execute("select item ->> 'product_id' from label_batches, jsonb_array_elements(items) item").fetchall()
    sent = Counter(of_store[product_id] for (product_id,) in rows)
    assert len(api.created) >= 3
    assert sum(sent.values()) >= 38
    assert set(sent) == set(sizes)
    assert max(sent.values()) - min(sent.values()) <= len(api.created)
