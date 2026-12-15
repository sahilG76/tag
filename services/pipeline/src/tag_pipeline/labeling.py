"""LLM labeling: find products that need labels, send them as one Message Batch, and write the results.

Per Tech Spec §4.3. Products are found from state, never queued by the import: a listed product needs labels when
it has none, was labeled under an older `LABEL_VERSION`, or its `content_hash` changed since it was labeled.
At most `DAILY_PRODUCT_CAP` products are sent per UTC day, and every batch's cost is estimated and logged
before it is sent.
"""

import html
import json
import logging
import math
import os
import re
from collections.abc import Iterable, Mapping
from dataclasses import dataclass
from datetime import timedelta
from decimal import Decimal
from typing import Any, Literal
from uuid import UUID

from anthropic import Anthropic
from anthropic.types.message_create_params import MessageCreateParamsNonStreaming
from anthropic.types.messages import MessageBatchIndividualResponse
from anthropic.types.messages.batch_create_params import Request
from psycopg import Connection
from psycopg.types.json import Jsonb
from pydantic import BaseModel, ConfigDict, ValidationError

from tag_pipeline.jobs import PermanentJobError, enqueue, enqueue_unless_pending

log = logging.getLogger(__name__)

MODEL = "claude-haiku-5-5"
LABEL_VERSION = 1
DAILY_PRODUCT_CAP = 5_000
MAX_BATCH_COST_USD = Decimal("5.00")
INPUT_USD_PER_MTOK = Decimal("0.05")
OUTPUT_USD_PER_MTOK = Decimal("0.25")
MAX_OUTPUT_TOKENS = 1024
MAX_IMAGE_EDGE = 1568
IMAGE_TILE = 28
CHARS_PER_TOKEN = 4
DESCRIPTION_CHARS = 2000
FIT_NOTE_MAX_CHARS = 60
SUGGESTION_MAX_CHARS = 60
POLL_INTERVAL = timedelta(minutes=10)
LABEL_JOB_KIND = "label_products"
POLL_JOB_KIND = "poll_label_batch"
DEPARTMENTS = ("men", "women", "unisex")


@dataclass(frozen=True)
class Label:
    """A label the model may choose.

    Attributes:
        id: The label's id.
        slug: The key the model answers with.
        name: The label's name.
        definition: What the label means, for the model.
    """

    id: UUID
    slug: str
    name: str
    definition: str


@dataclass(frozen=True)
class LabelMenu:
    """The labels the model may choose from: visible and hidden labels only.

    Attributes:
        styles: Style labels.
        categories: Category labels.
    """

    styles: tuple[Label, ...]
    categories: tuple[Label, ...]

    def style_ids(self) -> dict[str, UUID]:
        """Style slugs mapped to label ids."""
        return {label.slug: label.id for label in self.styles}

    def category_ids(self) -> dict[str, UUID]:
        """Category slugs mapped to label ids."""
        return {label.slug: label.id for label in self.categories}


@dataclass(frozen=True)
class PendingProduct:
    """A product that needs labels, with the fields the model reads.

    Attributes:
        id: The product's id.
        content_hash: Its `content_hash` when sent; stored as `labeled_content_hash` with the result.
        title: Product title.
        product_type: The store's product type.
        retailer_tags: The store's tags.
        description: Description HTML.
        image_url: The main photo at the store.
        image_width: The main photo's width, when the feed gave it.
        image_height: The main photo's height, when the feed gave it.
        needs_department: True when the feed gave no department, so the model is asked for one.
    """

    id: UUID
    content_hash: str | None
    title: str
    product_type: str
    retailer_tags: list[str]
    description: str
    image_url: str
    image_width: int | None
    image_height: int | None
    needs_department: bool


@dataclass(frozen=True)
class CostEstimate:
    """An upper estimate of what a batch costs at batch rates.

    Attributes:
        input_tokens: Estimated input tokens, images included.
        output_tokens: Output tokens if every request used `MAX_OUTPUT_TOKENS`.
        usd: Estimated cost in US dollars.
    """

    input_tokens: int
    output_tokens: int
    usd: Decimal


@dataclass(frozen=True)
class BatchReport:
    """What collecting an ended batch wrote.

    Attributes:
        labeled: Products whose labels were written.
        failed: Products left for a later batch: errored, expired, refused, or with an answer that didn't parse.
        input_tokens: Input tokens billed, cache reads and writes included.
        output_tokens: Output tokens billed.
        cost_usd: Cost at batch rates.
    """

    labeled: int
    failed: int
    input_tokens: int
    output_tokens: int
    cost_usd: Decimal


class StyleWeight(BaseModel):
    """One style the model chose, with how strongly it applies (0 to 1)."""

    model_config = ConfigDict(extra="forbid")

    label: str
    weight: float


class LabelOutput(BaseModel):
    """The model's answer for one product, as the output schema shapes it."""

    model_config = ConfigDict(extra="forbid")

    styles: list[StyleWeight]
    category: str
    department: Literal["men", "women", "unisex"] | None
    fit_note: str | None
    suggested_style: str | None


@dataclass(frozen=True)
class ProductLabels:
    """Cleaned labels for one product, ready to write.

    Attributes:
        weights: Label ids (styles and the category) mapped to weights.
        department: The department to store, or None to keep the stored one.
        fit_note: Fit note of at most `FIT_NOTE_MAX_CHARS` characters, or None.
        suggested_style: Free-text style for `label_suggestions`, or None.
    """

    weights: dict[UUID, float]
    department: str | None
    fit_note: str | None
    suggested_style: str | None


def client_from_env(env: Mapping[str, str] = os.environ) -> Anthropic | None:
    """An Anthropic client keyed by `ANTHROPIC_API_KEY`.

    Args:
        env: The environment to read, `os.environ` by default.

    Returns:
        The client, or None when `ANTHROPIC_API_KEY` is not set.
    """
    api_key = env.get("ANTHROPIC_API_KEY")
    return Anthropic(api_key=api_key) if api_key else None


def load_menu(conn: Connection) -> LabelMenu:
    """Read the labels the model may choose: visible and hidden styles and categories.

    Args:
        conn: Database connection.

    Returns:
        The menu, each kind in slug order.
    """
    rows = conn.execute(
        """
        select id, slug, name, coalesce(definition, ''), kind from labels
        where status in ('visible', 'hidden') order by kind, slug
        """
    ).fetchall()
    styles = tuple(Label(row[0], row[1], row[2], row[3]) for row in rows if row[4] == "style")
    categories = tuple(Label(row[0], row[1], row[2], row[3]) for row in rows if row[4] == "category")
    return LabelMenu(styles=styles, categories=categories)


def sent_today(conn: Connection) -> int:
    """Products sent for labeling since midnight UTC, across every batch.

    Args:
        conn: Database connection.

    Returns:
        The count that `DAILY_PRODUCT_CAP` limits.
    """
    row = conn.execute(
        """
        select coalesce(sum(product_count), 0)::int from label_batches
        where created_at >= date_trunc('day', now() at time zone 'utc') at time zone 'utc'
        """
    ).fetchone()
    assert row is not None
    count: int = row[0]
    return count


def pending_products(conn: Connection, limit: int) -> list[PendingProduct]:
    """Listed products that need labels and aren't in a batch still being processed, oldest first.

    A product needs labels when it has none, its `label_version` is below `LABEL_VERSION`, or its
    `content_hash` differs from the one it was labeled with.

    Args:
        conn: Database connection.
        limit: The most products to return.

    Returns:
        Up to `limit` products, never-labeled ones first.
    """
    rows = conn.execute(
        """
        select p.id, p.content_hash, p.title, p.product_type, p.retailer_tags, p.description,
               p.source_images -> 0 ->> 'url', (p.source_images -> 0 ->> 'width')::int,
               (p.source_images -> 0 ->> 'height')::int, p.department = '{}'
        from products p
        where p.listed
          and jsonb_array_length(p.source_images) > 0
          and (p.label_version is null or p.label_version < %(version)s
               or p.labeled_content_hash is distinct from p.content_hash)
          and not exists (
            select 1 from label_batches b, jsonb_array_elements(b.items) item
            where b.status = 'submitted' and (item ->> 'product_id')::uuid = p.id
          )
        order by p.label_version nulls first, p.first_seen_at, p.id
        limit %(limit)s
        """,
        {"version": LABEL_VERSION, "limit": limit},
    ).fetchall()
    return [PendingProduct(*row) for row in rows]


def system_prompt(menu: LabelMenu) -> str:
    """The instructions and label list shared by every request in a batch.

    Args:
        menu: The labels the model may choose.

    Returns:
        The system prompt.
    """
    styles = "\n".join(f"- {label.slug} ({label.name}): {label.definition}" for label in menu.styles)
    categories = "\n".join(f"- {label.slug} ({label.name}): {label.definition}" for label in menu.categories)
    return f"""You label fashion and lifestyle products for Tag, a social shopping app. For each product you get \
its main photo, title, product type, the store's tags and its description. Judge mainly from the photo; use the text \
to confirm what the item is.

Answer with:
- styles: the styles below that clearly fit the product, each with a weight from 0 to 1 for how strongly it \
applies. Usually 1 to 3 styles; none when nothing fits. Only use slugs from the list.
- category: exactly one category slug from the list.
- department: men, women or unisex, only when the product text says the department is unknown. Otherwise null.
- fit_note: a short note on fit or sizing taken from the description (for example "Runs small, size up" or \
"Relaxed, boxy fit"), at most {FIT_NOTE_MAX_CHARS} characters. Null when the description says nothing about fit.
- suggested_style: when no style on the list fits well, a short name (1 to 3 words) for the style you see. \
Otherwise null.

Styles:
{styles}

Categories:
{categories}"""


def output_schema(menu: LabelMenu) -> dict[str, Any]:
    """The JSON schema the model's answer must match.

    Args:
        menu: The labels the model may choose.

    Returns:
        A JSON schema whose style and category fields allow only slugs on the menu.
    """
    nullable_string = {"anyOf": [{"type": "string"}, {"type": "null"}]}
    return {
        "type": "object",
        "properties": {
            "styles": {
                "type": "array",
                "items": {
                    "type": "object",
                    "properties": {
                        "label": {"type": "string", "enum": [label.slug for label in menu.styles]},
                        "weight": {"type": "number"},
                    },
                    "required": ["label", "weight"],
                    "additionalProperties": False,
                },
            },
            "category": {"type": "string", "enum": [label.slug for label in menu.categories]},
            "department": {"anyOf": [{"type": "string", "enum": list(DEPARTMENTS)}, {"type": "null"}]},
            "fit_note": nullable_string,
            "suggested_style": nullable_string,
        },
        "required": ["styles", "category", "department", "fit_note", "suggested_style"],
        "additionalProperties": False,
    }


def plain_text(description: str) -> str:
    """Description HTML as plain text, cut to `DESCRIPTION_CHARS` characters.

    Args:
        description: Description HTML.

    Returns:
        The text with tags removed, entities decoded and whitespace collapsed.
    """
    text = html.unescape(re.sub(r"<[^>]*>", " ", description))
    return " ".join(text.split())[:DESCRIPTION_CHARS]


def product_text(product: PendingProduct) -> str:
    """The text block sent with a product's photo.

    Args:
        product: The product.

    Returns:
        Title, product type, tags, description and whether the department is known.
    """
    department = "unknown, give one" if product.needs_department else "known, answer null"
    return "\n".join(
        [
            f"Title: {product.title}",
            f"Product type: {product.product_type or 'none'}",
            f"Store tags: {', '.join(product.retailer_tags) or 'none'}",
            f"Department: {department}",
            f"Description: {plain_text(product.description) or 'none'}",
        ]
    )


def build_request(product: PendingProduct, system: str, schema: dict[str, Any]) -> Request:
    """One batch request: the shared system prompt, then the product's photo and text.

    Args:
        product: The product to label.
        system: The batch's system prompt.
        schema: The batch's output schema.

    Returns:
        The request, with the product id as its `custom_id`.
    """
    return Request(
        custom_id=str(product.id),
        params=MessageCreateParamsNonStreaming(
            model=MODEL,
            max_tokens=MAX_OUTPUT_TOKENS,
            thinking={"type": "disabled"},
            output_config={"effort": "low", "format": {"type": "json_schema", "schema": schema}},
            system=[{"type": "text", "text": system, "cache_control": {"type": "ephemeral"}}],
            messages=[
                {
                    "role": "user",
                    "content": [
                        {"type": "image", "source": {"type": "url", "url": product.image_url}},
                        {"type": "text", "text": product_text(product)},
                    ],
                }
            ],
        ),
    )


def image_tokens(width: int | None, height: int | None) -> int:
    """Tokens for one photo: `ceil(w/28) * ceil(h/28)` after scaling its long edge down to `MAX_IMAGE_EDGE`.

    Args:
        width: Width in pixels, None when unknown.
        height: Height in pixels, None when unknown.

    Returns:
        The token estimate; a full-size square photo when the size is unknown.
    """
    if not width or not height:
        width = height = MAX_IMAGE_EDGE
    scale = min(1.0, MAX_IMAGE_EDGE / max(width, height))
    return math.ceil(width * scale / IMAGE_TILE) * math.ceil(height * scale / IMAGE_TILE)


def estimate_cost(products: Iterable[PendingProduct], system: str, schema: dict[str, Any]) -> CostEstimate:
    """Estimate a batch's cost before it is sent, from text length, photo sizes and the output cap.

    Assumes no cache hits and every answer at `MAX_OUTPUT_TOKENS`, so it errs high.

    Args:
        products: The products in the batch.
        system: The batch's system prompt.
        schema: The batch's output schema.

    Returns:
        The estimate.
    """
    shared = math.ceil((len(system) + len(json.dumps(schema))) / CHARS_PER_TOKEN)
    input_tokens = output_tokens = 0
    for product in products:
        text = math.ceil(len(product_text(product)) / CHARS_PER_TOKEN)
        input_tokens += shared + text + image_tokens(product.image_width, product.image_height)
        output_tokens += MAX_OUTPUT_TOKENS
    return CostEstimate(input_tokens, output_tokens, cost_usd(input_tokens, output_tokens))


def cost_usd(input_tokens: int, output_tokens: int) -> Decimal:
    """Cost at Claude Haiku batch rates.

    Args:
        input_tokens: Input tokens.
        output_tokens: Output tokens.

    Returns:
        US dollars, rounded to 4 places.
    """
    total = (input_tokens * INPUT_USD_PER_MTOK + output_tokens * OUTPUT_USD_PER_MTOK) / 1_000_000
    return total.quantize(Decimal("0.0001"))


def submit_batch(conn: Connection, client: Anthropic) -> UUID | None:
    """Send the products that need labels as one batch, within the daily cap, and queue its first poll.

    Only one batch is in flight at a time. Its products are picked, estimated, logged and sent while
    `label_batches` is locked, so two jobs can't both send.

    Args:
        conn: Database connection in autocommit mode.
        client: Anthropic client.

    Returns:
        The new `label_batches` id, or None when nothing was sent: a batch is still in flight, the day's cap
        is reached, or no product needs labels.

    Raises:
        PermanentJobError: The cost estimate is over `MAX_BATCH_COST_USD`, or there are no labels to choose from.
    """
    with conn.transaction():
        conn.execute("lock table label_batches in share row exclusive mode")
        in_flight = conn.execute("select id from label_batches where status = 'submitted' limit 1").fetchone()
        if in_flight is not None:
            log.info("label batch %s is still in flight; nothing sent", in_flight[0])
            ensure_poll(conn, in_flight[0])
            return None
        remaining = DAILY_PRODUCT_CAP - sent_today(conn)
        if remaining <= 0:
            log.info("daily labeling cap of %d products reached; nothing sent", DAILY_PRODUCT_CAP)
            return None
        products = pending_products(conn, remaining)
        if not products:
            log.info("no products need labels")
            return None
        menu = load_menu(conn)
        if not menu.styles or not menu.categories:
            raise PermanentJobError("no visible or hidden labels to choose from; run sync_labels first")
        system = system_prompt(menu)
        schema = output_schema(menu)
        estimate = estimate_cost(products, system, schema)
        log.info(
            "label batch estimate: %d products, ~%d input and at most %d output tokens, at most $%s (cap $%s)",
            len(products),
            estimate.input_tokens,
            estimate.output_tokens,
            estimate.usd,
            MAX_BATCH_COST_USD,
        )
        if estimate.usd > MAX_BATCH_COST_USD:
            raise PermanentJobError(
                f"label batch of {len(products)} products is estimated at ${estimate.usd}, "
                f"over the ${MAX_BATCH_COST_USD} cap; nothing sent"
            )
        batch = client.messages.batches.create(
            requests=[build_request(product, system, schema) for product in products]
        )
        items = [
            {
                "product_id": str(product.id),
                "content_hash": product.content_hash,
                "needs_department": product.needs_department,
            }
            for product in products
        ]
        try:
            with conn.transaction():
                row = conn.execute(
                    """
                    insert into label_batches (provider_batch_id, label_version, items, product_count,
                      estimated_cost_usd)
                    values (%s, %s, %s, %s, %s) returning id
                    """,
                    (batch.id, LABEL_VERSION, Jsonb(items), len(products), estimate.usd),
                ).fetchone()
                assert row is not None
                label_batch_id: UUID = row[0]
                enqueue_poll(conn, label_batch_id)
        except Exception:
            log.exception("could not record label batch %s; canceling it", batch.id)
            client.messages.batches.cancel(batch.id)
            raise
    log.info("sent label batch %s (%s) with %d products", label_batch_id, batch.id, len(products))
    return label_batch_id


def enqueue_poll(conn: Connection, label_batch_id: UUID) -> UUID:
    """Queue a poll of a batch `POLL_INTERVAL` from now.

    Args:
        conn: Database connection.
        label_batch_id: The `label_batches` id.

    Returns:
        The poll job's id.
    """
    run_after = conn.execute("select now() + %s", (POLL_INTERVAL,)).fetchone()
    assert run_after is not None
    return enqueue(conn, POLL_JOB_KIND, {"label_batch_id": str(label_batch_id)}, run_after=run_after[0])


def ensure_poll(conn: Connection, label_batch_id: UUID) -> None:
    """Queue a poll of an in-flight batch unless one is queued or running, so a batch whose poll failed resumes.

    Args:
        conn: Database connection.
        label_batch_id: The `label_batches` id.
    """
    pending = conn.execute(
        """
        select exists (
          select 1 from jobs where kind = %s and status in ('queued', 'running') and payload ->> 'label_batch_id' = %s
        )
        """,
        (POLL_JOB_KIND, str(label_batch_id)),
    ).fetchone()
    if not (pending and pending[0]):
        enqueue_poll(conn, label_batch_id)


def parse_labels(
    response: MessageBatchIndividualResponse, menu: LabelMenu, needs_department: bool
) -> tuple[ProductLabels | None, int, int]:
    """Check one batch result against the schema and the menu.

    Styles off the menu and weights outside 0 to 1 are dropped; a category off the menu fails the product.

    Args:
        response: One result from the batch.
        menu: The labels as they are now.
        needs_department: Whether the department was asked for.

    Returns:
        The cleaned labels, or None when the product failed, with the input and output tokens it used.
    """
    result = response.result
    if result.type != "succeeded":
        return None, 0, 0
    message = result.message
    usage = message.usage
    input_tokens = usage.input_tokens + (usage.cache_creation_input_tokens or 0) + (usage.cache_read_input_tokens or 0)
    output_tokens = usage.output_tokens
    text = "".join(block.text for block in message.content if block.type == "text")
    if message.stop_reason != "end_turn":
        return None, input_tokens, output_tokens
    try:
        output = LabelOutput.model_validate_json(text)
    except ValidationError:
        return None, input_tokens, output_tokens
    category_id = menu.category_ids().get(output.category)
    if category_id is None:
        return None, input_tokens, output_tokens
    style_ids = menu.style_ids()
    weights: dict[UUID, float] = {}
    for style in output.styles:
        label_id = style_ids.get(style.label)
        if label_id is not None and 0 <= style.weight <= 1:
            weights[label_id] = max(style.weight, weights.get(label_id, 0.0))
    weights[category_id] = 1.0
    fit_note = (output.fit_note or "").strip()
    suggested = (output.suggested_style or "").strip()
    labels = ProductLabels(
        weights=weights,
        department=output.department if needs_department else None,
        fit_note=fit_note if 0 < len(fit_note) <= FIT_NOTE_MAX_CHARS else None,
        suggested_style=suggested[:SUGGESTION_MAX_CHARS] or None,
    )
    return labels, input_tokens, output_tokens


def write_labels(
    conn: Connection, product_id: UUID, content_hash: str | None, labels: ProductLabels, label_version: int
) -> bool:
    """Replace a product's labels and keep `products.label_ids` in step.

    The department is set only while the product still has none. The product's ungrouped suggestions are
    replaced by this answer's.

    Args:
        conn: Database connection, inside the caller's transaction.
        product_id: The product.
        content_hash: The product's `content_hash` when it was sent, stored as `labeled_content_hash`.
        labels: The cleaned labels.
        label_version: The batch's label version.

    Returns:
        False when the product no longer exists.
    """
    updated = conn.execute(
        """
        update products set
          label_ids = %(label_ids)s,
          label_version = %(version)s,
          labeled_content_hash = %(hash)s,
          fit_note = %(fit_note)s,
          department = case when department = '{}' and %(department)s::text is not null
                            then array[%(department)s::text] else department end
        where id = %(id)s
        """,
        {
            "label_ids": sorted(labels.weights),
            "version": label_version,
            "hash": content_hash,
            "fit_note": labels.fit_note,
            "department": labels.department,
            "id": product_id,
        },
    ).rowcount
    if not updated:
        return False
    conn.execute("delete from product_labels where product_id = %s", (product_id,))
    with conn.cursor() as cur:
        cur.executemany(
            "insert into product_labels (product_id, label_id, weight, label_version) values (%s, %s, %s, %s)",
            [(product_id, label_id, weight, label_version) for label_id, weight in labels.weights.items()],
        )
    conn.execute("delete from label_suggestions where product_id = %s and candidate_id is null", (product_id,))
    if labels.suggested_style:
        conn.execute(
            "insert into label_suggestions (product_id, text) values (%s, %s)", (product_id, labels.suggested_style)
        )
    return True


def collect_batch(conn: Connection, client: Anthropic, label_batch_id: UUID) -> BatchReport | None:
    """Write an ended batch's results, or poll again later when it is still processing.

    Products that failed keep their old labels and state, so a later batch picks them up again. Once
    written, another `label_products` job is queued to send the next batch within the day's cap.

    Args:
        conn: Database connection in autocommit mode.
        client: Anthropic client.
        label_batch_id: The `label_batches` id.

    Returns:
        What was written, or None when the batch is still processing or was already collected.

    Raises:
        PermanentJobError: No such `label_batches` row.
    """
    row = conn.execute(
        "select provider_batch_id, label_version, items, status from label_batches where id = %s",
        (label_batch_id,),
    ).fetchone()
    if row is None:
        raise PermanentJobError(f"label batch {label_batch_id} does not exist")
    provider_batch_id, label_version, items, status = row
    if status == "ended":
        log.info("label batch %s was already collected", label_batch_id)
        return None
    batch = client.messages.batches.retrieve(provider_batch_id)
    if batch.processing_status != "ended":
        log.info(
            "label batch %s (%s) is %s; polling again later", label_batch_id, provider_batch_id, batch.processing_status
        )
        enqueue_poll(conn, label_batch_id)
        return None

    sent = {item["product_id"]: item for item in items}
    menu = load_menu(conn)
    labeled = input_tokens = output_tokens = 0
    with conn.transaction():
        for response in client.messages.batches.results(provider_batch_id):
            item = sent.pop(response.custom_id, None)
            if item is None:
                continue
            labels, used_in, used_out = parse_labels(response, menu, item["needs_department"])
            input_tokens += used_in
            output_tokens += used_out
            if labels is not None and write_labels(
                conn, UUID(response.custom_id), item["content_hash"], labels, label_version
            ):
                labeled += 1
        failed = len(items) - labeled
        cost = cost_usd(input_tokens, output_tokens)
        conn.execute(
            """
            update label_batches set status = 'ended', labeled = %s, failed = %s, input_tokens = %s,
              output_tokens = %s, cost_usd = %s, ended_at = now()
            where id = %s
            """,
            (labeled, failed, input_tokens, output_tokens, cost, label_batch_id),
        )
    per_thousand = (cost * 1000 / labeled).quantize(Decimal("0.0001")) if labeled else Decimal(0)
    log.info(
        "label batch %s (%s): %d labeled, %d failed, %d input and %d output tokens, $%s ($%s per 1,000 labeled)",
        label_batch_id,
        provider_batch_id,
        labeled,
        failed,
        input_tokens,
        output_tokens,
        cost,
        per_thousand,
    )
    enqueue_unless_pending(conn, LABEL_JOB_KIND)
    return BatchReport(labeled, failed, input_tokens, output_tokens, cost)
