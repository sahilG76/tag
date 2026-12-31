"""LLM labeling: find products that need labels, send them as one Message Batch, and write the results.

Per Tech Spec §4.3. Products are found from state, never queued by the import: a listed product needs labels when
it has none, or its `content_hash` changed since it was labeled. Products labeled under an older `LABEL_VERSION`
are sent again only when `RELABEL_TO_VERSION` names the current version (see `relabel_allowed`).

Anthropic's credit and limits are the only spending limit. What keeps a mistake small is that a batch is estimated
at no more than `MAX_BATCH_COST_USD`, one batch is in flight at a time, and a product is sent at most `MAX_TRIES`
times for the same `LABEL_VERSION` and `content_hash`, counted from `label_batches`. When Anthropic refuses work for
billing or a spend limit, labeling stops until the next nightly run and no product is counted as failed. It also
stops after a batch that labels under `MIN_LABELED_SHARE` of its products, so a systematic problem costs one batch.
A batch is recorded before it is sent and sent once, so a failed send can be matched to the provider's batches
instead of billing twice.
"""

import html
import json
import logging
import math
import os
import re
from collections import Counter
from collections.abc import Iterable, Mapping
from dataclasses import dataclass
from datetime import timedelta
from decimal import Decimal
from typing import Any, Literal
from uuid import UUID

from anthropic import Anthropic, APIConnectionError, APIStatusError
from anthropic.types.message_create_params import MessageCreateParamsNonStreaming
from anthropic.types.messages import MessageBatch, MessageBatchIndividualResponse
from anthropic.types.messages.batch_create_params import Request
from psycopg import Connection
from psycopg.types.json import Jsonb
from pydantic import BaseModel, ConfigDict, ValidationError

from tag_pipeline import catalog
from tag_pipeline.admin.sources import IMPORT_JOB_KIND
from tag_pipeline.jobs import PermanentJobError, enqueue, enqueue_unless_pending
from tag_pipeline.production import require_production

log = logging.getLogger(__name__)

MODEL = "claude-haiku-5-5"
LABEL_VERSION = 1
BATCH_CANDIDATES = 5_000
MAX_BATCH_COST_USD = Decimal("1.00")
INPUT_USD_PER_MTOK = Decimal("0.05")
OUTPUT_USD_PER_MTOK = Decimal("0.25")
CACHE_WRITE_USD_PER_MTOK = Decimal("0.0625")
CACHE_READ_USD_PER_MTOK = Decimal("0.005")
MAX_OUTPUT_TOKENS = 1024
MAX_IMAGE_EDGE = 1568
IMAGE_TILE = 28
CHARS_PER_TOKEN = 4
DESCRIPTION_CHARS = 2000
FIT_NOTE_MAX_CHARS = 60
SUGGESTION_MAX_CHARS = 60
POLL_INTERVAL = timedelta(minutes=10)
PENDING_GRACE = timedelta(minutes=15)
CLOCK_SKEW = timedelta(minutes=2)
RECONCILE_MARGIN = timedelta(minutes=1)
TRANSIENT_STATUSES = frozenset({408, 429})
IMPORT_WAIT = timedelta(minutes=15)
MAX_TRIES = 3
MIN_LABELED_SHARE = 0.2
ANTHROPIC_SIDE_ERRORS = frozenset({"api_error", "overloaded_error", "timeout_error"})
RETRY_WAIT = timedelta(hours=12)
RELABEL_SETTING = "RELABEL_TO_VERSION"
SPEND_ERROR_CODES = frozenset({"enforced_spend_limit_reached", "contract_spend_limit_reached"})
SPEND_MESSAGES = (
    "Your credit balance is too low",
    "You have reached your specified API usage limits",
    "You have reached your specified workspace API usage limits",
)
LABEL_JOB_KIND = "label_products"
POLL_JOB_KIND = "poll_label_batch"
DEPARTMENTS = ("men", "women", "unisex")
IN_FLIGHT = """exists (
  select 1 from label_batches b, jsonb_array_elements(b.items) item
  where b.status in ('pending', 'submitted') and (item ->> 'product_id')::uuid = p.id
)"""
CAN_BE_LABELED = """p.listed and jsonb_array_length(p.source_images) > 0 and p.text_imported_at is not null
  and exists (select from sources shown where shown.id = p.source_id and shown.hidden_at is null)"""
CONTENT_IS_NEW = "(p.label_version is null or p.labeled_content_hash is distinct from p.content_hash)"
NEEDS_LABELS = f"({CONTENT_IS_NEW} or (%(relabel)s and p.label_version < %(version)s))"
TRIES = """(
  select (item ->> 'product_id')::uuid as product_id, item ->> 'content_hash' as content_hash, count(*) as sent
  from label_batches b, jsonb_array_elements(b.items) item
  where b.status = 'ended' and b.label_version = %(version)s and not coalesce((item ->> 'untried')::boolean, false)
  group by 1, 2
)"""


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
        unpaid: Products Anthropic didn't label because of billing or a spend limit; not counted as failed.
        input_tokens: Input tokens billed, cache reads and writes included.
        output_tokens: Output tokens billed.
        cost_usd: Cost at batch rates.
    """

    labeled: int
    failed: int
    unpaid: int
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

    Raises:
        NotProductionError: This is not the production environment, whatever keys it has.
    """
    require_production("labeling", env)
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


def relabel_allowed(env: Mapping[str, str] = os.environ) -> bool:
    """Whether products labeled under an older `LABEL_VERSION` may be sent again.

    The setting has to name the current version, so one left behind never allows the next version's relabel.

    Args:
        env: The environment to read, `os.environ` by default.

    Returns:
        True when `RELABEL_TO_VERSION` equals `LABEL_VERSION`.
    """
    return env.get(RELABEL_SETTING) == str(LABEL_VERSION)


def older_version_count(conn: Connection) -> int:
    """Listed products kept on labels from an older `LABEL_VERSION`, whose content hasn't changed since.

    Args:
        conn: Database connection.

    Returns:
        How many products a relabel would send.
    """
    row = conn.execute(
        f"""
        select count(*)::int from products p
        where {CAN_BE_LABELED} and not {CONTENT_IS_NEW} and p.label_version < %(version)s and not {IN_FLIGHT}
        """,
        {"version": LABEL_VERSION},
    ).fetchone()
    assert row is not None
    count: int = row[0]
    return count


def pending_products(conn: Connection, limit: int, *, relabel: bool = False) -> list[PendingProduct]:
    """Listed products that need labels and aren't in a batch being sent or processed, taking turns across stores.

    A product needs labels when it has none, or its `content_hash` differs from the one it was labeled with. Only
    products imported since the import began storing the text labeling reads (`text_imported_at` set) qualify.
    A product already sent `MAX_TRIES` times for this `LABEL_VERSION` and `content_hash` is never sent again until
    either changes, and one that failed waits `RETRY_WAIT`, so its tries fall on different nights. Batches that
    never reached the provider, requests it didn't take for billing, and failures on its side don't count as tries.

    Tagged products come first. Within the tagged ones, then within the rest, each turn takes one product from
    every store that has one left, so a batch cut anywhere is spread evenly across stores.

    Args:
        conn: Database connection.
        limit: The most products to return.
        relabel: Whether products labeled under an older `LABEL_VERSION` need labels too.

    Returns:
        Up to `limit` products. A store's own order is fewest failures first, then never-labeled ones, then
        newest.
    """
    rows = conn.execute(
        f"""
        select p.id, p.content_hash, p.title, p.product_type, p.retailer_tags, p.description,
               p.source_images -> 0 ->> 'url', (p.source_images -> 0 ->> 'width')::int,
               (p.source_images -> 0 ->> 'height')::int, p.department = '{{}}'
        from products p
        cross join lateral (select exists (select from tags where product_id = p.id) as tagged) t
        left join {TRIES} tries
          on tries.product_id = p.id and tries.content_hash is not distinct from p.content_hash
        where {CAN_BE_LABELED}
          and {NEEDS_LABELS}
          and coalesce(tries.sent, 0) < %(max_tries)s
          and (p.label_failed_at is null or p.label_failed_at < now() - %(retry_wait)s)
          and not {IN_FLIGHT}
        order by t.tagged desc,
                 row_number() over (
                   partition by p.source_id, t.tagged
                   order by p.label_failures, p.label_version nulls first, p.first_seen_at desc, p.id
                 ),
                 p.source_id
        limit %(limit)s
        """,
        {
            "version": LABEL_VERSION,
            "limit": limit,
            "max_tries": MAX_TRIES,
            "retry_wait": RETRY_WAIT,
            "relabel": relabel,
        },
    ).fetchall()
    return [PendingProduct(*row) for row in rows]


def spend_refusal(error: APIStatusError) -> str | None:
    """Anthropic's message when it refused a request for billing, no credit, or a spend limit.

    Per its docs (`/docs/en/api/errors`, `/docs/en/api/rate-limits`): a billing problem is a 402
    `billing_error`, a tier's or contract's limit is a 429 with an `error_code`, and the organization's or
    workspace's own limit is a 400 `invalid_request_error` that only its message tells apart, as is an empty
    credit balance.

    Args:
        error: The error the SDK raised.

    Returns:
        The message, or None when the request was refused for something else.
    """
    body = error.body if isinstance(error.body, Mapping) else {}
    details = body.get("error")
    found = _spend_message(details) if isinstance(details, Mapping) else None
    return found or (error.message if error.status_code == 402 else None)


def unpaid_reason(response: MessageBatchIndividualResponse) -> str | None:
    """Anthropic's message when it didn't run one request of an accepted batch for billing or a limit.

    A `rate_limit_error` counts even without an `error_code`: it is never the product's fault.

    Args:
        response: One result from the batch.

    Returns:
        The message, or None when the request ran, or failed for something else.
    """
    if response.result.type != "errored":
        return None
    error = response.result.error.error
    if error.type == "rate_limit_error":
        return error.message
    return _spend_message(error.model_dump())


def failed_on_anthropics_side(response: MessageBatchIndividualResponse) -> bool:
    """Whether a request of a batch failed for a reason that has nothing to do with the product.

    Args:
        response: One result from the batch.

    Returns:
        True when it expired, was canceled, or hit an error in Anthropic's service. None of these are billed.
    """
    result = response.result
    if result.type == "errored":
        return result.error.error.type in ANTHROPIC_SIDE_ERRORS
    return result.type in ("expired", "canceled")


def _problem(response: MessageBatchIndividualResponse) -> str:
    result = response.result
    if result.type == "errored":
        return result.error.error.message
    return "The answer couldn't be used." if result.type == "succeeded" else f"The request was {result.type}."


def _spend_message(error: Mapping[str, Any]) -> str | None:
    message = str(error.get("message") or error.get("type"))
    details = error.get("details")
    code = details.get("error_code") if isinstance(details, Mapping) else None
    limited = error.get("type") == "invalid_request_error" and message.startswith(SPEND_MESSAGES)
    return message if limited or error.get("type") == "billing_error" or code in SPEND_ERROR_CODES else None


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


def request_id(label_batch_id: UUID, index: int) -> str:
    """The `custom_id` of a batch's request: the `label_batches` id, then the product's place in its items.

    The prefix ties a provider batch to the row that sent it, so a batch from another environment on the
    same key is never taken for this one's.

    Args:
        label_batch_id: The `label_batches` id.
        index: The product's index in the row's `items`.

    Returns:
        `<label_batch_id hex>_<index>`, within the API's 64-character limit.
    """
    return f"{request_prefix(label_batch_id)}{index}"


def request_prefix(label_batch_id: UUID) -> str:
    """The `custom_id` prefix shared by every request of a batch.

    Args:
        label_batch_id: The `label_batches` id.

    Returns:
        `<label_batch_id hex>_`.
    """
    return f"{label_batch_id.hex}_"


def build_request(product: PendingProduct, system: str, schema: dict[str, Any], custom_id: str) -> Request:
    """One batch request: the shared system prompt, then the product's photo and text.

    Args:
        product: The product to label.
        system: The batch's system prompt.
        schema: The batch's output schema.
        custom_id: The request's id, from `request_id`.

    Returns:
        The request.
    """
    return Request(
        custom_id=custom_id,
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


def cost_usd(
    input_tokens: int, output_tokens: int, *, cache_write_tokens: int = 0, cache_read_tokens: int = 0
) -> Decimal:
    """Cost at Claude Haiku 5.5 batch rates, for prompts of at most 100,000 tokens and the 5-minute cache.

    Args:
        input_tokens: Input tokens neither written to nor read from the cache.
        output_tokens: Output tokens.
        cache_write_tokens: Input tokens written to the cache, at 1.25 times the input rate.
        cache_read_tokens: Input tokens read from the cache, at a tenth of the input rate.

    Returns:
        US dollars, rounded to 4 places.
    """
    total = (
        input_tokens * INPUT_USD_PER_MTOK
        + output_tokens * OUTPUT_USD_PER_MTOK
        + cache_write_tokens * CACHE_WRITE_USD_PER_MTOK
        + cache_read_tokens * CACHE_READ_USD_PER_MTOK
    )
    return (total / 1_000_000).quantize(Decimal("0.0001"))


@dataclass(frozen=True)
class Reservation:
    """A batch recorded as `pending` before it is sent.

    Attributes:
        label_batch_id: The `label_batches` row.
        requests: The requests to send, one per product.
    """

    label_batch_id: UUID
    requests: list[Request]


def submit_batch(conn: Connection, client: Anthropic) -> UUID | None:
    """Send the products that need labels as one batch of at most `MAX_BATCH_COST_USD`, and queue its first poll.

    First settles batches left `pending` by an earlier run (see `reconcile_pending`). Then, unless imports are
    still queued or running, or a batch is in flight, the batch is recorded as a committed `pending` row, sent
    once without retries, and marked `submitted` with the provider's id. A send that may have reached the
    provider (a timeout or a server error) leaves the row pending for `reconcile_pending`. If the row was settled
    by another job while the batch was being sent, the new batch is canceled instead of polled.

    When Anthropic refuses for billing or a spend limit, the reason is logged and kept in the row's `stop_reason`
    and nothing more is queued, so the next nightly run tries again.

    Args:
        conn: Database connection in autocommit mode.
        client: Anthropic client.

    Returns:
        The new `label_batches` id, or None when nothing was sent or Anthropic refused it for spending.

    Raises:
        PermanentJobError: One product alone is estimated over `MAX_BATCH_COST_USD`, there are no labels to
            choose from, or the provider rejected the batch outright.
        anthropic.APIStatusError: A 408 or 429; the row is dropped and the job retries.
        anthropic.APIError: The send failed in a way that may have created the batch (a timeout or 5xx). The
            row stays pending, and `label_products` is queued for just after `PENDING_GRACE` to settle it.
    """
    try:
        reconcile_pending(conn, client)
    except APIStatusError as error:
        reason = spend_refusal(error)
        if reason is None:
            raise
        conn.execute(
            "update label_batches set stop_reason = %s, stopped_at = now() where status = 'pending'", (reason,)
        )
        _log_stop(reason)
        return None
    if imports_pending(conn):
        log.info("imports are queued or running; labeling again in %s", IMPORT_WAIT)
        run_after = conn.execute("select now() + %s", (IMPORT_WAIT,)).fetchone()
        assert run_after is not None
        enqueue(conn, LABEL_JOB_KIND, run_after=run_after[0])
        return None
    reservation = reserve_batch(conn)
    if reservation is None:
        return None
    label_batch_id = reservation.label_batch_id
    try:
        batch = client.with_options(max_retries=0).messages.batches.create(requests=reservation.requests)
    except APIStatusError as error:
        reason = spend_refusal(error)
        if reason is not None:
            conn.execute(
                """
                update label_batches set status = 'refused', stop_reason = %s, stopped_at = now()
                where id = %s and status = 'pending'
                """,
                (reason, label_batch_id),
            )
            _log_stop(reason)
            return None
        if error.status_code in TRANSIENT_STATUSES:
            drop_pending(conn, label_batch_id)
            raise
        if error.status_code < 500:
            drop_pending(conn, label_batch_id)
            raise PermanentJobError(f"label batch rejected ({error.status_code}): {error.message}") from error
        enqueue_reconcile(conn)
        raise
    except APIConnectionError:
        enqueue_reconcile(conn)
        raise
    with conn.transaction():
        updated = conn.execute(
            """
            update label_batches set provider_batch_id = %s, status = 'submitted'
            where id = %s and status = 'pending'
            """,
            (batch.id, label_batch_id),
        ).rowcount
        if updated:
            enqueue_poll(conn, label_batch_id)
    if not updated:
        log.warning(
            "label batch %s was settled while %s was being sent; canceling %s", label_batch_id, batch.id, batch.id
        )
        client.messages.batches.cancel(batch.id)
        return None
    log.info("sent label batch %s (%s) with %d products", label_batch_id, batch.id, len(reservation.requests))
    return label_batch_id


def _log_stop(reason: str) -> None:
    log.error("labeling stopped until the next nightly run: %s", reason)


def drop_pending(conn: Connection, label_batch_id: UUID) -> None:
    """Delete a `pending` row whose send certainly created no batch, so its products are picked again.

    Args:
        conn: Database connection.
        label_batch_id: The `label_batches` id.
    """
    conn.execute("delete from label_batches where id = %s and status = 'pending'", (label_batch_id,))


def enqueue_reconcile(conn: Connection) -> UUID:
    """Queue `label_products` just after `PENDING_GRACE`, when a send may or may not have created a batch.

    The job's own retries all land inside the grace period, so this is the run that settles the row.

    Args:
        conn: Database connection.

    Returns:
        The queued job's id.
    """
    run_after = conn.execute("select now() + %s", (PENDING_GRACE + RECONCILE_MARGIN,)).fetchone()
    assert run_after is not None
    return enqueue(conn, LABEL_JOB_KIND, run_after=run_after[0])


def imports_pending(conn: Connection) -> bool:
    """Whether any import is queued or running, so labeling should wait for its products.

    Args:
        conn: Database connection.

    Returns:
        True while an `import_source` job is queued or running.
    """
    row = conn.execute(
        "select exists (select 1 from jobs where kind = %s and status in ('queued', 'running'))", (IMPORT_JOB_KIND,)
    ).fetchone()
    return bool(row and row[0])


def reserve_batch(conn: Connection) -> Reservation | None:
    """Pick, estimate and log the next batch, and commit it as a `pending` row before anything is sent.

    Runs while `label_batches` is locked, so two jobs can't both reserve. Products are taken in order while the
    running estimate stays within `MAX_BATCH_COST_USD`.

    Args:
        conn: Database connection in autocommit mode.

    Returns:
        The reservation, or None when a batch is in flight or nothing needs labels.

    Raises:
        PermanentJobError: The first product alone is estimated over `MAX_BATCH_COST_USD`, or there are no
            labels to choose from.
    """
    with conn.transaction():
        conn.execute("lock table label_batches in share row exclusive mode")
        in_flight = conn.execute(
            "select id, status from label_batches where status in ('pending', 'submitted') limit 1"
        ).fetchone()
        if in_flight is not None:
            log.info("label batch %s is still %s; nothing sent", in_flight[0], in_flight[1])
            if in_flight[1] == "submitted":
                ensure_poll(conn, in_flight[0])
            return None
        relabel = relabel_allowed()
        older = 0 if relabel else older_version_count(conn)
        if older:
            log.info(
                "%d products keep labels from an older version; set %s=%d to label them again",
                older,
                RELABEL_SETTING,
                LABEL_VERSION,
            )
        candidates = pending_products(conn, BATCH_CANDIDATES, relabel=relabel)
        if not candidates:
            log.info("no products need labels")
            return None
        menu = load_menu(conn)
        if not menu.styles or not menu.categories:
            raise PermanentJobError("no visible or hidden labels to choose from; run sync_labels first")
        system = system_prompt(menu)
        schema = output_schema(menu)
        products, estimate = fit_cost_cap(candidates, system, schema, MAX_BATCH_COST_USD)
        if not products:
            raise PermanentJobError(
                f"product {candidates[0].id} alone is estimated over the ${MAX_BATCH_COST_USD} batch cap; nothing sent"
            )
        log.info(
            "label batch estimate: %d products, ~%d input and at most %d output tokens, at most $%s (cap $%s)",
            len(products),
            estimate.input_tokens,
            estimate.output_tokens,
            estimate.usd,
            MAX_BATCH_COST_USD,
        )
        items = [
            {
                "product_id": str(product.id),
                "content_hash": product.content_hash,
                "needs_department": product.needs_department,
            }
            for product in products
        ]
        row = conn.execute(
            """
            insert into label_batches (label_version, items, product_count, estimated_cost_usd, status)
            values (%s, %s, %s, %s, 'pending') returning id
            """,
            (LABEL_VERSION, Jsonb(items), len(products), estimate.usd),
        ).fetchone()
        assert row is not None
    label_batch_id: UUID = row[0]
    requests = [
        build_request(product, system, schema, request_id(label_batch_id, index))
        for index, product in enumerate(products)
    ]
    return Reservation(label_batch_id, requests)


def fit_cost_cap(
    products: list[PendingProduct], system: str, schema: dict[str, Any], cap: Decimal
) -> tuple[list[PendingProduct], CostEstimate]:
    """The longest leading run of products whose estimate stays within `cap`.

    Args:
        products: Candidates in send order.
        system: The batch's system prompt.
        schema: The batch's output schema.
        cap: The most the batch may cost, in USD.

    Returns:
        The products that fit, empty when the first alone is over `cap`, and their combined estimate.
    """
    kept: list[PendingProduct] = []
    input_tokens = output_tokens = 0
    for product in products:
        one = estimate_cost([product], system, schema)
        if cost_usd(input_tokens + one.input_tokens, output_tokens + one.output_tokens) > cap:
            break
        kept.append(product)
        input_tokens += one.input_tokens
        output_tokens += one.output_tokens
    if kept and len(kept) < len(products):
        log.info("cost cap of $%s fits %d of %d products", cap, len(kept), len(products))
    return kept, CostEstimate(input_tokens, output_tokens, cost_usd(input_tokens, output_tokens))


def reconcile_pending(conn: Connection, client: Anthropic) -> None:
    """Settle `pending` rows older than `PENDING_GRACE`, whose send may or may not have reached the provider.

    Stale rows are locked (`FOR UPDATE SKIP LOCKED`), so two jobs never settle the same row. Candidates are the
    provider's batches created since the row (allowing `CLOCK_SKEW`), not yet recorded, with as many requests
    as the row has products. A candidate is adopted only once it has ended and its first result's `custom_id`
    carries the row's prefix (see `request_id`): the row becomes `submitted` and is polled. While a candidate is
    still processing it can't be checked, so the row stays pending. With no candidate, the send never landed
    and the row is marked `abandoned`: it cost nothing, and its products are picked again. A batch that can't be
    tied to the row is never adopted or canceled.

    Args:
        conn: Database connection in autocommit mode.
        client: Anthropic client.
    """
    with conn.transaction():
        stale = conn.execute(
            """
            select id, product_count, created_at from label_batches
            where status = 'pending' and created_at < now() - %s order by created_at
            for update skip locked
            """,
            (PENDING_GRACE,),
        ).fetchall()
        if not stale:
            return
        known = {
            row[0]
            for row in conn.execute("select provider_batch_id from label_batches where provider_batch_id is not null")
        }
        since = min(row[2] for row in stale) - CLOCK_SKEW
        recent: list[MessageBatch] = []
        for batch in client.messages.batches.list(limit=100):
            if batch.created_at < since:
                break
            if batch.id not in known:
                recent.append(batch)
        recent.sort(key=lambda batch: batch.created_at)
        for label_batch_id, product_count, created_at in stale:
            candidates = [
                batch
                for batch in recent
                if batch.created_at >= created_at - CLOCK_SKEW and _request_total(batch) == product_count
            ]
            unverified = [batch for batch in candidates if batch.processing_status != "ended"]
            adopted = next(
                (
                    batch
                    for batch in candidates
                    if batch.processing_status == "ended" and _sent_by(client, batch, label_batch_id)
                ),
                None,
            )
            if adopted is not None:
                updated = conn.execute(
                    """
                    update label_batches set provider_batch_id = %s, status = 'submitted', stop_reason = null,
                      stopped_at = null
                    where id = %s and status = 'pending'
                    """,
                    (adopted.id, label_batch_id),
                ).rowcount
                if updated:
                    enqueue_poll(conn, label_batch_id)
                    log.warning("adopted provider batch %s for pending label batch %s", adopted.id, label_batch_id)
                recent.remove(adopted)
            elif unverified:
                log.info(
                    "pending label batch %s may be one of %s, still processing; checking again later",
                    label_batch_id,
                    ", ".join(batch.id for batch in unverified),
                )
            else:
                log.warning(
                    "label batch %s never reached the provider; its products will be picked again", label_batch_id
                )
                conn.execute(
                    """
                    update label_batches set status = 'abandoned', stop_reason = null, stopped_at = null
                    where id = %s and status = 'pending'
                    """,
                    (label_batch_id,),
                )


def _sent_by(client: Anthropic, batch: MessageBatch, label_batch_id: UUID) -> bool:
    first = next(iter(client.messages.batches.results(batch.id)), None)
    return first is not None and first.custom_id.startswith(request_prefix(label_batch_id))


def _request_total(batch: MessageBatch) -> int:
    counts = batch.request_counts
    return counts.processing + counts.succeeded + counts.errored + counts.canceled + counts.expired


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
) -> ProductLabels | None:
    """Check one batch result against the schema and the menu.

    Styles off the menu and weights outside 0 to 1 are dropped; a category off the menu fails the product.

    Args:
        response: One result from the batch.
        menu: The labels as they are now.
        needs_department: Whether the department was asked for.

    Returns:
        The cleaned labels, or None when the product failed.
    """
    result = response.result
    if result.type != "succeeded":
        return None
    message = result.message
    text = "".join(block.text for block in message.content if block.type == "text")
    if message.stop_reason != "end_turn":
        return None
    try:
        output = LabelOutput.model_validate_json(text)
    except ValidationError:
        return None
    category_id = menu.category_ids().get(output.category)
    if category_id is None:
        return None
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
    return labels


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
          label_failures = 0,
          label_failed_at = null,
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

    The results are written while the batch's row is locked and still `submitted`, so a batch is collected
    once even when two polls run at the same time. Products that failed keep their old labels, and their
    `label_failures` count goes up (see `pending_products`). The rules in `departments` then run on the stores of
    the labeled products, so an answer can't leave a department they would change. Once written, another
    `label_products` job is queued to send the next batch.

    Requests Anthropic didn't run for billing or a spend limit are marked `untried` in the row's `items` and don't
    count as failures. The reason is logged and kept in `stop_reason`, and no job is queued, so the next nightly
    run sends them again. The same happens when the batch can't be read for that reason: it stays `submitted`,
    and the nightly run queues its poll.

    Failures on Anthropic's side are marked `untried` too, so they don't use up a try, but the product waits
    `RETRY_WAIT` like any other failure. Labeling also stops when under `MIN_LABELED_SHARE` of the batch got labels.

    Args:
        conn: Database connection in autocommit mode.
        client: Anthropic client.
        label_batch_id: The `label_batches` id.

    Returns:
        What was written, or None when the batch is still processing, can't be read or was already collected.

    Raises:
        PermanentJobError: No such `label_batches` row, or it was never sent.
    """
    row = conn.execute(
        "select provider_batch_id, status from label_batches where id = %s", (label_batch_id,)
    ).fetchone()
    if row is None:
        raise PermanentJobError(f"label batch {label_batch_id} does not exist")
    provider_batch_id, status = row
    if status == "ended":
        log.info("label batch %s was already collected", label_batch_id)
        return None
    if provider_batch_id is None:
        raise PermanentJobError(f"label batch {label_batch_id} is {status} and was never sent")
    try:
        return _collect_sent(conn, client, label_batch_id, provider_batch_id)
    except APIStatusError as error:
        reason = spend_refusal(error)
        if reason is None:
            raise
        conn.execute(
            "update label_batches set stop_reason = %s, stopped_at = now() where id = %s and status = 'submitted'",
            (reason, label_batch_id),
        )
        _log_stop(reason)
        return None


def _collect_sent(
    conn: Connection, client: Anthropic, label_batch_id: UUID, provider_batch_id: str
) -> BatchReport | None:
    batch = client.messages.batches.retrieve(provider_batch_id)
    if batch.processing_status != "ended":
        log.info(
            "label batch %s (%s) is %s; polling again later", label_batch_id, provider_batch_id, batch.processing_status
        )
        enqueue_poll(conn, label_batch_id)
        return None

    menu = load_menu(conn)
    labeled = input_tokens = output_tokens = cache_writes = cache_reads = 0
    with conn.transaction():
        locked = conn.execute(
            "select label_version, items, status from label_batches where id = %s for update", (label_batch_id,)
        ).fetchone()
        if locked is None or locked[2] != "submitted":
            log.info("label batch %s was collected by another job", label_batch_id)
            return None
        label_version, items, _ = locked
        sent = {request_id(label_batch_id, index): item for index, item in enumerate(items)}
        labeled_ids: list[UUID] = []
        failed_ids: list[UUID] = []
        untried_ids: list[UUID] = []
        problems: Counter[str] = Counter()
        unpaid = 0
        stop_reason: str | None = None
        for response in client.messages.batches.results(provider_batch_id):
            item = sent.pop(response.custom_id, None)
            if item is None:
                continue
            reason = unpaid_reason(response)
            if reason is not None:
                item["untried"] = True
                unpaid += 1
                stop_reason = stop_reason or reason
                continue
            if response.result.type == "succeeded":
                usage = response.result.message.usage
                input_tokens += usage.input_tokens
                output_tokens += usage.output_tokens
                cache_writes += usage.cache_creation_input_tokens or 0
                cache_reads += usage.cache_read_input_tokens or 0
            labels = parse_labels(response, menu, item["needs_department"])
            product_id = UUID(item["product_id"])
            if labels is not None and write_labels(conn, product_id, item["content_hash"], labels, label_version):
                labeled += 1
                labeled_ids.append(product_id)
                continue
            problems[_problem(response)] += 1
            if failed_on_anthropics_side(response):
                item["untried"] = True
                untried_ids.append(product_id)
            else:
                failed_ids.append(product_id)
        labeled_sources = conn.execute(
            "select distinct source_id from products where id = any(%s) order by source_id", (labeled_ids,)
        ).fetchall()
        for (source_id,) in labeled_sources:
            catalog.set_departments(conn, source_id)
        failed_ids.extend(UUID(item["product_id"]) for item in sent.values())
        conn.execute(
            """
            update products set label_failures = label_failures + 1, label_failed_at = now()
            where id = any(%s)
            """,
            (failed_ids,),
        )
        conn.execute("update products set label_failed_at = now() where id = any(%s)", (untried_ids,))
        failed = len(items) - labeled - unpaid
        cost = cost_usd(input_tokens, output_tokens, cache_write_tokens=cache_writes, cache_read_tokens=cache_reads)
        input_tokens += cache_writes + cache_reads
        if stop_reason is None and labeled < MIN_LABELED_SHARE * len(items):
            stop_reason = f"Only {labeled} of {len(items)} products in the batch got labels."
            if problems:
                stop_reason += f" Most common problem: {problems.most_common(1)[0][0]}"
        conn.execute(
            """
            update label_batches set status = 'ended', labeled = %s, failed = %s, input_tokens = %s,
              output_tokens = %s, cost_usd = %s, ended_at = now(), items = %s, stop_reason = %s,
              stopped_at = case when %s then now() end
            where id = %s
            """,
            (
                labeled,
                failed,
                input_tokens,
                output_tokens,
                cost,
                Jsonb(items),
                stop_reason,
                stop_reason is not None,
                label_batch_id,
            ),
        )
    per_thousand = (cost * 1000 / labeled).quantize(Decimal("0.0001")) if labeled else Decimal(0)
    log.info(
        "label batch %s (%s): %d labeled, %d failed, %d unpaid, %d input (%d cache writes, %d cache reads) "
        "and %d output tokens, $%s ($%s per 1,000 labeled)",
        label_batch_id,
        provider_batch_id,
        labeled,
        failed,
        unpaid,
        input_tokens,
        cache_writes,
        cache_reads,
        output_tokens,
        cost,
        per_thousand,
    )
    if stop_reason is None:
        enqueue_unless_pending(conn, LABEL_JOB_KIND)
    else:
        _log_stop(stop_reason)
    return BatchReport(labeled, failed, unpaid, input_tokens, output_tokens, cost)
