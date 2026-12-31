"""Shopify stores: fetch `products.json` politely and normalize it to `catalog.FeedProduct`."""

import logging
import re
import threading
import time
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
from http import HTTPStatus
from typing import Any, Protocol
from urllib.parse import quote

import httpx
from pydantic import BaseModel, ConfigDict, Field, StrictBool, StrictInt, ValidationError, field_validator

from tag_pipeline import colors
from tag_pipeline.catalog import FeedImage, FeedProduct
from tag_pipeline.store_client import open_client

log = logging.getLogger(__name__)

PAGE_SIZE = 250
MAX_PAGES = 400
MAX_PRICE_CENTS = 2**31 - 1
MIN_REQUEST_INTERVAL = 0.5
MAX_RESPONSE_BYTES = 50 * 1024 * 1024

_DEPARTMENTS = {
    "men": "men",
    "mens": "men",
    "men's": "men",
    "man": "men",
    "male": "men",
    "women": "women",
    "womens": "women",
    "women's": "women",
    "woman": "women",
    "female": "women",
    "ladies": "women",
    "unisex": "unisex",
}
_COLOR_OPTION = re.compile(r"\bcolou?r(?:way)?s?\b", re.IGNORECASE)
_MAX_OPTIONS = 3
_SHIPPING_POLICY_PATH = "/policies/shipping-policy"
_GENDER_PREFIX = re.compile(r"^(?:.*\bgender\s*(?:=>|:|=|_|-)\s*)?(?P<value>.+)$")


class TooManyPagesError(RuntimeError):
    """The store returned more than `MAX_PAGES` full pages."""


class MalformedResponseError(ValueError):
    """The store answered with something other than the JSON object expected."""


class _Variant(BaseModel):
    model_config = ConfigDict(extra="ignore")

    id: Any = None
    price: str | None = None
    available: bool | None = None
    option1: Any = None
    option2: Any = None
    option3: Any = None

    @field_validator("price", mode="before")
    @classmethod
    def _price_as_text(cls, value: object) -> object:
        return str(value) if isinstance(value, int | float) and not isinstance(value, bool) else value


class _Image(BaseModel):
    model_config = ConfigDict(extra="ignore")

    variant_ids: Any = None
    src: str | None = None
    width: int | None = None
    height: int | None = None
    position: int | None = None


class _Product(BaseModel):
    model_config = ConfigDict(extra="ignore")

    id: int
    title: str | None = None
    handle: str | None = None
    body_html: str | None = None
    vendor: str | None = None
    product_type: str | None = None
    tags: list[str] | str = []
    options: Any = None
    variants: list[_Variant] = []
    images: list[_Image] = []

    @field_validator("id", mode="before")
    @classmethod
    def _id_not_bool(cls, value: object) -> object:
        if isinstance(value, bool):
            raise ValueError("id must be a number")
        return value

    @field_validator("tags", "variants", "images", mode="before")
    @classmethod
    def _null_is_empty(cls, value: object) -> object:
        return [] if value is None else value


class Pacer(Protocol):
    """Anything that blocks until the next request to a store is allowed."""

    def wait(self) -> None:
        """Block until the next call is allowed, then record it."""


class Throttle:
    """Spaces calls at least `interval` seconds apart.

    Args:
        interval: Minimum seconds between the starts of two calls.
        clock: Monotonic clock, `time.monotonic` by default.
        sleep: Sleep function, `time.sleep` by default.
    """

    def __init__(
        self,
        interval: float,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        self._interval = interval
        self._clock = clock
        self._sleep = sleep
        self._last: float | None = None

    def wait(self) -> None:
        """Block until the next call is allowed, then record it."""
        if self._last is not None:
            remaining = self._last + self._interval - self._clock()
            if remaining > 0:
                self._sleep(remaining)
        self._last = self._clock()


class DomainThrottles:
    """One `Throttle` per domain, safe to share between threads.

    Calls for the same domain wait their turn; calls for different domains never wait on each other.

    Args:
        interval: Minimum seconds between the starts of two calls to one domain.
        clock: Monotonic clock, `time.monotonic` by default.
        sleep: Sleep function, `time.sleep` by default.
    """

    def __init__(
        self,
        interval: float,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        self._interval = interval
        self._clock = clock
        self._sleep = sleep
        self._lock = threading.Lock()
        self._domains: dict[str, tuple[threading.Lock, Throttle]] = {}

    def wait(self, domain: str) -> None:
        """Block until the next call to `domain` is allowed, then record it.

        Args:
            domain: The store's domain.
        """
        key = domain.lower()
        with self._lock:
            if key not in self._domains:
                self._domains[key] = (threading.Lock(), Throttle(self._interval, self._clock, self._sleep))
            domain_lock, throttle = self._domains[key]
        with domain_lock:
            throttle.wait()

    def for_domain(self, domain: str) -> Pacer:
        """A `Pacer` for one domain, sharing that domain's throttle.

        Args:
            domain: The store's domain.

        Returns:
            An object whose `wait()` waits on `domain`'s throttle.
        """
        return _DomainPacer(self, domain)


class _DomainPacer:
    def __init__(self, throttles: DomainThrottles, domain: str) -> None:
        self._throttles = throttles
        self._domain = domain

    def wait(self) -> None:
        self._throttles.wait(self._domain)


THROTTLES = DomainThrottles(MIN_REQUEST_INTERVAL)
"""The worker process's throttles: every import and refresh request to a store waits on its domain's throttle here."""


def client(transport: httpx.BaseTransport | None = None) -> httpx.Client:
    """The shared store client (`store_client.open_client`), asking for JSON.

    Args:
        transport: Transport to use instead of the network, for tests.

    Returns:
        The client. The caller closes it.

    Raises:
        NotProductionError: It would use the network outside the production environment.
    """
    return open_client("application/json", MAX_RESPONSE_BYTES, transport)


@dataclass(frozen=True)
class StoreMeta:
    """What a store's `/meta.json` says about it.

    Attributes:
        currency: The ISO 4217 currency code, upper case.
        shop_id: The store's Shopify shop id, the same on all its domains; None when missing.
        country: The ISO 3166 two-letter country code, upper case; None when missing.
    """

    currency: str
    shop_id: str | None
    country: str | None


def fetch_meta(http: httpx.Client, domain: str, throttle: Pacer) -> StoreMeta:
    """Read the store's currency, shop id and country from its `/meta.json`.

    Args:
        http: Client from `client`.
        domain: The store's domain.
        throttle: The domain's throttle.

    Returns:
        What the store says about itself.

    Raises:
        httpx.HTTPError: The request failed.
        MalformedResponseError: The response isn't a JSON object.
        ValueError: The response has no currency.
    """
    throttle.wait()
    response = http.get(f"https://{domain}/meta.json")
    response.raise_for_status()
    meta = _json_object(response)
    currency, shop_id, country = meta.get("currency"), meta.get("id"), meta.get("country")
    if not isinstance(currency, str) or not re.fullmatch(r"[A-Za-z]{3}", currency):
        raise ValueError(f"{domain}/meta.json has no currency")
    return StoreMeta(
        currency=currency.upper(),
        shop_id=str(shop_id) if isinstance(shop_id, int) and not isinstance(shop_id, bool) else None,
        country=country.upper() if isinstance(country, str) and re.fullmatch(r"[A-Za-z]{2}", country) else None,
    )


def has_shipping_policy(http: httpx.Client, domain: str, throttle: Pacer) -> bool | None:
    """Whether the store has a page at `/policies/shipping-policy`.

    Args:
        http: Client from `client`.
        domain: The store's domain.
        throttle: The domain's throttle.

    Returns:
        True when the page is there, False when the store answers 404, and None when it can't be told: the
        request failed, another status came back, or the store redirected to a different page.
    """
    throttle.wait()
    try:
        response = http.get(f"https://{domain}{_SHIPPING_POLICY_PATH}", headers={"Accept": "text/html"})
    except httpx.HTTPError as error:
        log.info("%s%s failed: %r", domain, _SHIPPING_POLICY_PATH, error)
        return None
    if response.status_code == HTTPStatus.NOT_FOUND:
        return False
    if response.status_code == HTTPStatus.OK and response.url.path.rstrip("/").endswith(_SHIPPING_POLICY_PATH):
        return True
    log.info("%s%s answered %d at %s", domain, _SHIPPING_POLICY_PATH, response.status_code, response.url.path)
    return None


def fetch_pages(http: httpx.Client, domain: str, throttle: Pacer) -> Iterator[list[dict[str, object]]]:
    """Page through the store's `/products.json`, most recently published first, until a page comes back short.

    Each page is requested only when asked for, so a caller that has enough products can stop early.

    Args:
        http: Client from `client`.
        domain: The store's domain.
        throttle: The domain's throttle, at most one request per `MIN_REQUEST_INTERVAL`.

    Yields:
        Each page's raw product objects, in feed order.

    Raises:
        httpx.HTTPError: A request failed.
        MalformedResponseError: A page isn't a JSON object with a product list.
        TooManyPagesError: The feed did not end within `MAX_PAGES` pages.
    """
    for page in range(1, MAX_PAGES + 1):
        throttle.wait()
        response = http.get(f"https://{domain}/products.json", params={"limit": PAGE_SIZE, "page": page})
        response.raise_for_status()
        products = _json_object(response).get("products") or []
        if not isinstance(products, list):
            raise MalformedResponseError(f"{domain}/products.json page {page} has no product list")
        yield products
        if len(products) < PAGE_SIZE:
            return
    raise TooManyPagesError(f"{domain} has more than {MAX_PAGES} pages of products")


class LiveProduct(BaseModel):
    """The parts of a store's `/products/<handle>.js` a refresh reads.

    Unlike `/products/<handle>.json`, the `.js` answer says whether the product can be bought. Every field is
    required and strictly typed, so a missing or odd field fails validation instead of reading as unavailable.

    Attributes:
        id: The product's id at the store.
        available: Whether any variant can be bought.
        price_min: The lowest variant price, in cents.
    """

    model_config = ConfigDict(extra="ignore")

    id: StrictInt
    available: StrictBool
    price_min: StrictInt = Field(ge=0, le=MAX_PRICE_CENTS)


def fetch_live_product(http: httpx.Client, domain: str, handle: str, throttle: Pacer) -> dict[str, object] | None:
    """Fetch one product from the store's `/products/<handle>.js`.

    Args:
        http: Client from `client`.
        domain: The store's domain.
        handle: The product's handle.
        throttle: The domain's throttle, at most one request per `MIN_REQUEST_INTERVAL`.

    Returns:
        The raw product object, for `LiveProduct`, or None when the store answers 404 for the handle.

    Raises:
        httpx.HTTPError: The request failed.
        MalformedResponseError: The response isn't a JSON object.
    """
    throttle.wait()
    response = http.get(f"https://{domain}/products/{quote(handle, safe='')}.js")
    if response.status_code == 404:
        return None
    response.raise_for_status()
    return _json_object(response)


def _json_object(response: httpx.Response) -> dict[str, Any]:
    try:
        body = response.json()
    except ValueError as error:
        raise MalformedResponseError(f"{response.request.url} is not JSON") from error
    if not isinstance(body, dict):
        raise MalformedResponseError(f"{response.request.url} is not a JSON object")
    return body


def price_cents(price: str | None) -> int | None:
    """Convert a Shopify price string such as `"128.00"` to cents.

    Args:
        price: The price, in the store's currency.

    Returns:
        Whole cents, or None when the price is missing, malformed, negative or above `MAX_PRICE_CENTS`.
    """
    if price is None:
        return None
    try:
        amount = Decimal(price.strip())
    except InvalidOperation:
        return None
    if not amount.is_finite() or amount < 0:
        return None
    cents = int((amount * 100).to_integral_value())
    return cents if cents <= MAX_PRICE_CENTS else None


def departments(tags: list[str]) -> list[str]:
    """Departments named by the product's tags, such as `Women`, `mens` or `gender:unisex`.

    Args:
        tags: The product's tags.

    Returns:
        The distinct departments among men, women and unisex, sorted.
    """
    found: set[str] = set()
    for tag in tags:
        match = _GENDER_PREFIX.match(tag.strip().lower())
        if match and (department := _DEPARTMENTS.get(match["value"].strip())):
            found.add(department)
    return sorted(found)


def _absolute(url: str) -> str:
    url = url.strip()
    return f"https:{url}" if url.startswith("//") else url


def _tags(raw: list[str] | str) -> list[str]:
    items = raw.split(",") if isinstance(raw, str) else raw
    return [tag.strip() for tag in items if tag.strip()]


def _color_options(options: object) -> list[int]:
    if not isinstance(options, list):
        return []
    names = [option.get("name") if isinstance(option, dict) else None for option in options[:_MAX_OPTIONS]]
    found = [index for index, name in enumerate(names) if isinstance(name, str) and _COLOR_OPTION.search(name)]
    return sorted(found, key=lambda index: str(names[index]).strip().lower() not in ("color", "colour"))


def _colors(product: _Product, images: list[_Image], tags: list[str], domain: str) -> list[colors.Color]:
    options = _color_options(product.options)

    def names(variant: _Variant) -> list[str]:
        values = [(variant.option1, variant.option2, variant.option3)[index] for index in options]
        return [value for value in values if isinstance(value, str) and value.strip()]

    named = [(variant, found) for variant in product.variants if (found := names(variant))]
    main = next((image for image in images if image.src), None)
    linked = main.variant_ids if main is not None and isinstance(main.variant_ids, list) else []
    every = [found for _, found in named]
    in_photo = [found for variant, found in named if variant.id is not None and variant.id in linked]
    shown = next((found[0] for found in (every, in_photo) if len({value[0] for value in found}) == 1), None)
    in_stock = [found for variant, found in named if variant.available]
    own_names = [product.vendor or "", *domain.split(".")[:-1]]
    return colors.of_product(product.title or "", tags, shown, in_stock, own_names)


def normalize(raw: object, domain: str, currency: str) -> FeedProduct | None:
    """Normalize one raw `products.json` product.

    Args:
        raw: The product object from the feed.
        domain: The store's domain, for the product URL.
        currency: The store's currency.

    Returns:
        The product, or None when it has no usable id and cannot be stored. A product with an id whose
        other fields don't parse comes back with only its id, title and handle, so it is stored unlisted.
    """
    try:
        product = _Product.model_validate(raw)
    except ValidationError:
        return _unparsed(raw, domain, currency)
    tags = _tags(product.tags)
    prices = [cents for variant in product.variants if (cents := price_cents(variant.price)) is not None]
    images = sorted(product.images, key=lambda image: image.position if image.position is not None else 0)
    handle = (product.handle or "").strip() or None
    return FeedProduct(
        external_id=str(product.id),
        handle=handle,
        title=(product.title or "").strip(),
        brand=(product.vendor or "").strip() or None,
        url=f"https://{domain}/products/{handle}" if handle else f"https://{domain}/",
        price_cents=min(prices) if prices else None,
        currency=currency,
        department=departments(tags),
        available=any(variant.available for variant in product.variants),
        images=[
            FeedImage(url=_absolute(image.src), width=image.width, height=image.height) for image in images if image.src
        ],
        description=product.body_html or "",
        product_type=(product.product_type or "").strip(),
        tags=tags,
        colors=_colors(product, images, tags, domain),
    )


def _text(value: object) -> str | None:
    return value.strip() or None if isinstance(value, str) else None


def _unparsed(raw: object, domain: str, currency: str) -> FeedProduct | None:
    if not isinstance(raw, dict):
        return None
    external_id = raw.get("id")
    if isinstance(external_id, bool) or not isinstance(external_id, int | str) or not str(external_id).strip():
        return None
    handle = _text(raw.get("handle"))
    return FeedProduct(
        external_id=str(external_id).strip(),
        handle=handle,
        title=_text(raw.get("title")) or "",
        brand=_text(raw.get("vendor")),
        url=f"https://{domain}/products/{handle}" if handle else f"https://{domain}/",
        price_cents=None,
        currency=currency,
        department=[],
        available=False,
        images=[],
        description="",
        product_type="",
        tags=[],
    )
