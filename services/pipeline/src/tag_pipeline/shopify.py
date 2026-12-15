"""Shopify stores: fetch `products.json` politely and normalize it to `catalog.FeedProduct`."""

import re
import time
from collections.abc import Callable, Iterator
from decimal import Decimal, InvalidOperation

import httpx
from pydantic import BaseModel, ConfigDict, ValidationError

from tag_pipeline.catalog import FeedImage, FeedProduct

USER_AGENT = "TagCatalogBot/1.0 (+https://github.com/sahilG76/tag)"
PAGE_SIZE = 250
MAX_PAGES = 400
MIN_REQUEST_INTERVAL = 0.5
TIMEOUT = httpx.Timeout(30.0)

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
_GENDER_PREFIX = re.compile(r"^(?:.*\bgender\s*(?:=>|:|=|_|-)\s*)?(?P<value>.+)$")


class TooManyPagesError(RuntimeError):
    """The store returned more than `MAX_PAGES` full pages."""


class _Variant(BaseModel):
    model_config = ConfigDict(extra="ignore")

    price: str | None = None
    available: bool | None = None


class _Image(BaseModel):
    model_config = ConfigDict(extra="ignore")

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
    variants: list[_Variant] = []
    images: list[_Image] = []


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


def client(transport: httpx.BaseTransport | None = None) -> httpx.Client:
    """An HTTP client that names Tag in its User-Agent.

    Args:
        transport: Transport to use instead of the network, for tests.

    Returns:
        The client. The caller closes it.
    """
    return httpx.Client(
        headers={"User-Agent": USER_AGENT, "Accept": "application/json"},
        timeout=TIMEOUT,
        follow_redirects=True,
        transport=transport,
    )


def fetch_currency(http: httpx.Client, domain: str, throttle: Throttle) -> str:
    """Read the store's currency from its `/meta.json`.

    Args:
        http: Client from `client`.
        domain: The store's domain.
        throttle: The domain's throttle.

    Returns:
        The ISO 4217 currency code, upper case.

    Raises:
        httpx.HTTPError: The request failed.
        ValueError: The response has no currency.
    """
    throttle.wait()
    response = http.get(f"https://{domain}/meta.json")
    response.raise_for_status()
    currency = response.json().get("currency")
    if not isinstance(currency, str) or not re.fullmatch(r"[A-Za-z]{3}", currency):
        raise ValueError(f"{domain}/meta.json has no currency")
    return currency.upper()


def fetch_products(http: httpx.Client, domain: str, throttle: Throttle) -> Iterator[dict[str, object]]:
    """Page through the store's `/products.json` until a page comes back short.

    Args:
        http: Client from `client`.
        domain: The store's domain.
        throttle: The domain's throttle, at most one request per `MIN_REQUEST_INTERVAL`.

    Yields:
        Each raw product object, in feed order.

    Raises:
        httpx.HTTPError: A request failed.
        TooManyPagesError: The feed did not end within `MAX_PAGES` pages.
    """
    for page in range(1, MAX_PAGES + 1):
        throttle.wait()
        response = http.get(f"https://{domain}/products.json", params={"limit": PAGE_SIZE, "page": page})
        response.raise_for_status()
        products = response.json().get("products") or []
        yield from products
        if len(products) < PAGE_SIZE:
            return
    raise TooManyPagesError(f"{domain} has more than {MAX_PAGES} pages of products")


def price_cents(price: str | None) -> int | None:
    """Convert a Shopify price string such as `"128.00"` to cents.

    Args:
        price: The price, in the store's currency.

    Returns:
        Whole cents, or None when the price is missing, malformed or negative.
    """
    if price is None:
        return None
    try:
        amount = Decimal(price.strip())
    except InvalidOperation:
        return None
    if not amount.is_finite() or amount < 0:
        return None
    return int((amount * 100).to_integral_value())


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


def normalize(raw: object, domain: str, currency: str) -> FeedProduct | None:
    """Normalize one raw `products.json` product.

    Args:
        raw: The product object from the feed.
        domain: The store's domain, for the product URL.
        currency: The store's currency.

    Returns:
        The product, or None when it has no usable id and cannot be stored.
    """
    try:
        product = _Product.model_validate(raw)
    except ValidationError:
        return None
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
    )
