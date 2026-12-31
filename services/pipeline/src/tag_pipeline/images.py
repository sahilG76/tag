"""Product images: fixed WebP sizes in the `images` bucket, with dimensions and a blurhash on the product.

A product needs its images copied when it is listed and `images_source` (the `source_images` last copied)
differs from its `source_images`. The import only writes `source_images`; this module finds the work.
"""

import hashlib
import ipaddress
import logging
import re
import socket
import threading
from collections import Counter, deque
from collections.abc import Sequence
from concurrent.futures import FIRST_COMPLETED, Future, ThreadPoolExecutor, wait
from contextlib import AbstractContextManager, nullcontext
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from io import BytesIO
from uuid import UUID

import blurhash  # type: ignore[import-untyped]
import httpx
from PIL import Image, ImageOps, UnidentifiedImageError
from psycopg import Connection
from psycopg.types.json import Jsonb
from pydantic import JsonValue, TypeAdapter, ValidationError

from tag_pipeline.catalog import FeedImage
from tag_pipeline.production import require_production
from tag_pipeline.shopify import USER_AGENT
from tag_pipeline.storage import ImageStore

log = logging.getLogger(__name__)

COPY_JOB_KIND = "copy_images"
PRUNE_JOB_KIND = "prune_images"
MAIN_WIDTHS = (360, 540, 1080, 1440)
EXTRA_WIDTHS = (540, 1440)
ALL_WIDTHS = tuple(sorted(set(MAIN_WIDTHS) | set(EXTRA_WIDTHS)))
MAX_EXTRAS = 3
BATCH_SIZE = 100
CONCURRENCY = 8
PER_STORE_CONCURRENCY = 2
DECODE_CONCURRENCY = 2
MAX_SOURCE_BYTES = 25 * 1024 * 1024
MAX_SOURCE_PIXELS = 60_000_000
WEBP_QUALITY = 80
BLURHASH_SIZE = 32
BLURHASH_COMPONENTS = (4, 3)
RETENTION = timedelta(days=90)
TIMEOUT = httpx.Timeout(30.0)
MAX_REDIRECTS = 5
KEY_PATTERN = re.compile(r"p/[0-9a-f]{64}/(?:" + "|".join(str(width) for width in ALL_WIDTHS) + r")\.webp")

_SOURCE_IMAGES = TypeAdapter(list[FeedImage])
_TOP = UUID(int=(1 << 128) - 1)
_PERMANENT_DOWNLOAD_ERRORS = (
    httpx.DecodingError,
    httpx.TooManyRedirects,
    httpx.InvalidURL,
    httpx.UnsupportedProtocol,
    httpx.LocalProtocolError,
    httpx.RemoteProtocolError,
)
_INTERNAL_HOSTS = ("localhost", "railway.internal")


class PermanentImageError(Exception):
    """A source photo that can't become an image. Retrying won't help until the feed changes it."""


@dataclass(frozen=True)
class StoredImage:
    """A source photo copied to the bucket at fixed widths.

    Attributes:
        key: The image's key, `p/<sha256 of the source bytes>`. Each width is at `<key>/<width>.webp`.
        width: The source photo's width in pixels, after applying its EXIF orientation.
        height: The source photo's height in pixels, after applying its EXIF orientation.
        blurhash: The photo's blurhash, for main images only.
    """

    key: str
    width: int
    height: int
    blurhash: str | None = None


@dataclass(frozen=True)
class CopyCursor:
    """Where a run of `copy_batch` continues: products without an image come first, each group newest first.

    Attributes:
        has_image: The group to continue in: False for products without an image, True for refreshes.
        before: The last product looked at in that group; None to start the group from its newest product.
        started_at: When the run started. Products first seen later, after the run passed their place, get
            a new run when this one ends.
    """

    has_image: bool
    before: UUID | None
    started_at: datetime


@dataclass(frozen=True)
class CopyLocks:
    """Limits shared by the threads of one `copy_batch`.

    Attributes:
        db: Held around each use of the shared database connection.
        decode: Held while a source photo is decoded and resized, to bound memory.
    """

    db: AbstractContextManager[object] = field(default_factory=nullcontext)
    decode: AbstractContextManager[object] = field(default_factory=nullcontext)


@dataclass(frozen=True)
class CopyReport:
    """What one batch of `copy_batch` did.

    Attributes:
        copied: Products whose images were copied.
        failed: Products whose main photo can't be copied until the feed changes it.
        deferred: Products skipped after a network error or a store's 5xx or 429, left for the next run.
        next: Where to continue, when the batch was full and more products may need copying.
    """

    copied: int
    failed: int
    deferred: int
    next: CopyCursor | None


def sized_key(key: str, width: int) -> str:
    """The object key of one width of an image.

    Args:
        key: The image's key, as in `products.image_key`.
        width: One of the fixed widths.

    Returns:
        `<key>/<width>.webp`.
    """
    return f"{key}/{width}.webp"


def client(transport: httpx.BaseTransport | None = None) -> httpx.Client:
    """An HTTP client for downloading source photos.

    Args:
        transport: Transport to use instead of the network, for tests.

    Returns:
        A client that names Tag in its User-Agent and doesn't follow redirects: `fetch_source` checks each hop.

    Raises:
        NotProductionError: It would use the network outside the production environment.
    """
    if transport is None:
        require_production("downloading store photos")
    return httpx.Client(
        headers={"User-Agent": USER_AGENT, "Accept": "image/*"},
        timeout=TIMEOUT,
        follow_redirects=False,
        transport=transport,
    )


def _resolve(host: str, port: int) -> list[str]:
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except socket.gaierror as error:
        raise httpx.ConnectError(f"can't resolve {host}: {error}") from error
    return [str(info[4][0]) for info in infos]


def check_public_https(url: httpx.URL) -> None:
    """Refuse a URL that isn't https or whose host is, or resolves to, a non-public address.

    Args:
        url: A source photo URL, or a redirect target.

    Raises:
        PermanentImageError: The URL isn't https, its host is `localhost` or under `railway.internal`, or any
            address it resolves to is private, loopback, link-local or otherwise not globally routable.
        httpx.ConnectError: The host can't be resolved.
    """
    if url.scheme != "https":
        raise PermanentImageError(f"{url} is not https")
    host = url.host.lower().rstrip(".")
    if not host or any(host == name or host.endswith(f".{name}") for name in _INTERNAL_HOSTS):
        raise PermanentImageError(f"{url} is on an internal host")
    try:
        addresses = [str(ipaddress.ip_address(host))]
    except ValueError:
        addresses = _resolve(host, url.port or 443)
    for address in addresses:
        ip = ipaddress.ip_address(address.split("%", 1)[0])
        if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
            ip = ip.ipv4_mapped
        if not ip.is_global:
            raise PermanentImageError(f"{url} resolves to the non-public address {ip}")


def fetch_source(http: httpx.Client, url: str) -> bytes:
    """Download a source photo.

    Args:
        http: Client from `client`.
        url: The photo's URL at the store.

    Returns:
        The photo's bytes.

    Raises:
        PermanentImageError: The URL or a redirect isn't public https (`check_public_https`), there are more
            than `MAX_REDIRECTS` redirects, the store answered with a client error other than 429 or a
            malformed response, or the photo is larger than `MAX_SOURCE_BYTES`.
        httpx.HTTPStatusError: The store answered 429 or a server error.
        httpx.TransportError: The download failed on the network.
    """
    try:
        request = http.build_request("GET", url)
        for _ in range(MAX_REDIRECTS + 1):
            check_public_https(request.url)
            with http.stream(request.method, request.url) as response:
                if response.next_request is not None:
                    request = response.next_request
                    continue
                return _read(response)
    except _PERMANENT_DOWNLOAD_ERRORS as error:
        raise PermanentImageError(f"{url} can't be downloaded: {error!r}") from error
    raise PermanentImageError(f"{url} redirects more than {MAX_REDIRECTS} times")


def _read(response: httpx.Response) -> bytes:
    status = response.status_code
    if 300 <= status < 500 and status != 429:
        raise PermanentImageError(f"{response.url} answered {status}")
    response.raise_for_status()
    chunks: list[bytes] = []
    size = 0
    for chunk in response.iter_bytes():
        size += len(chunk)
        if size > MAX_SOURCE_BYTES:
            raise PermanentImageError(f"{response.url} is larger than {MAX_SOURCE_BYTES} bytes")
        chunks.append(chunk)
    return b"".join(chunks)


def decode(data: bytes) -> Image.Image:
    """Decode a source photo, upright and in RGB, or RGBA when it has transparency.

    Args:
        data: The photo's bytes.

    Returns:
        The decoded image.

    Raises:
        PermanentImageError: The bytes aren't an image Pillow can read, or it has more than
            `MAX_SOURCE_PIXELS` pixels.
    """
    try:
        with Image.open(BytesIO(data)) as source:
            if source.width * source.height > MAX_SOURCE_PIXELS:
                raise PermanentImageError(f"image is {source.width}x{source.height}, too many pixels")
            upright = ImageOps.exif_transpose(source)
            has_alpha = "A" in upright.getbands() or "transparency" in upright.info
            return upright.convert("RGBA" if has_alpha else "RGB")
    except (UnidentifiedImageError, Image.DecompressionBombError, OSError, ValueError) as error:
        raise PermanentImageError(f"not a readable image: {error}") from error


def encode_webp(image: Image.Image, width: int) -> bytes:
    """Encode an image as WebP at a fixed width, keeping its aspect ratio. Never crops, pads or enlarges.

    Args:
        image: The decoded source photo.
        width: Target width. A narrower source is encoded at its own width.

    Returns:
        The WebP bytes.
    """
    if image.width > width:
        height = max(1, round(image.height * width / image.width))
        image = image.resize((width, height), Image.Resampling.LANCZOS)
    out = BytesIO()
    image.save(out, "WEBP", quality=WEBP_QUALITY, method=4)
    return out.getvalue()


def blurhash_of(image: Image.Image) -> str:
    """The blurhash of an image, computed from a small thumbnail.

    Args:
        image: The decoded source photo.

    Returns:
        The blurhash string.
    """
    thumb = image.convert("RGB")
    thumb.thumbnail((BLURHASH_SIZE, BLURHASH_SIZE))
    raw = thumb.tobytes()
    stride = thumb.width * 3
    pixels = [[list(raw[i : i + 3]) for i in range(y * stride, (y + 1) * stride, 3)] for y in range(thumb.height)]
    components_x, components_y = BLURHASH_COMPONENTS
    encoded: str = blurhash.encode(pixels, components_x=components_x, components_y=components_y)
    return encoded


def store_image(
    conn: Connection,
    http: httpx.Client,
    store: ImageStore,
    url: str,
    widths: Sequence[int],
    *,
    with_blurhash: bool = False,
    locks: CopyLocks | None = None,
) -> StoredImage:
    """Copy one source photo to the bucket at the given widths.

    The key comes from a SHA-256 of the source bytes, so a photo already copied is not encoded again: only
    widths missing from the bucket are made. The key is recorded in `stored_images` before any upload, so
    the retention job can find every object.

    Args:
        conn: Database connection in autocommit mode.
        http: Client from `client`.
        store: The images bucket.
        url: The photo's URL at the store.
        widths: Widths to make.
        with_blurhash: Also compute the blurhash.
        locks: Limits shared with other threads; none when omitted.

    Returns:
        The stored image.

    Raises:
        PermanentImageError: The photo can't be downloaded or decoded in a way retrying won't fix.
    """
    locks = locks or CopyLocks()
    data = fetch_source(http, url)
    key = f"p/{hashlib.sha256(data).hexdigest()}"
    missing = [width for width in widths if not store.exists(sized_key(key, width))]
    with locks.decode:
        image = decode(data)
        encoded = {width: encode_webp(image, width) for width in missing}
        stored = StoredImage(key, image.width, image.height, blurhash_of(image) if with_blurhash else None)
        del image
    with locks.db:
        conn.execute(
            """
            insert into stored_images (key) values (%s)
            on conflict (key) do update set last_used_at = now()
            """,
            (key,),
        )
    for width, body in encoded.items():
        store.put(sized_key(key, width), body)
    return stored


def copy_product(
    conn: Connection,
    http: httpx.Client,
    store: ImageStore,
    product_id: UUID,
    source_images: JsonValue,
    locks: CopyLocks | None = None,
) -> bool:
    """Copy one product's main photo and up to `MAX_EXTRAS` extra photos, and point the product at them.

    A photo that can't be copied is skipped: the product keeps its previous main image, and loses that
    extra. The product is then marked copied for these `source_images`, so it is not tried again until
    the feed changes them. Nothing is written when the import changed `source_images` meanwhile.

    Args:
        conn: Database connection in autocommit mode.
        http: Client from `client`.
        store: The images bucket.
        product_id: The product.
        source_images: Its `source_images`, as read when it was picked.
        locks: Limits shared with other threads; none when omitted.

    Returns:
        False when the main photo couldn't be copied.

    Raises:
        httpx.HTTPStatusError: A store answered 429 or a server error.
        httpx.TransportError: A download failed on the network.
    """
    locks = locks or CopyLocks()
    try:
        photos = _SOURCE_IMAGES.validate_python(source_images)
    except ValidationError:
        photos = []
    main: StoredImage | None = None
    extras: list[StoredImage] = []
    if photos:
        try:
            main = store_image(conn, http, store, photos[0].url, MAIN_WIDTHS, with_blurhash=True, locks=locks)
        except PermanentImageError as error:
            log.warning("product %s: main photo not copied: %s", product_id, error)
        for photo in photos[1 : 1 + MAX_EXTRAS]:
            try:
                extras.append(store_image(conn, http, store, photo.url, EXTRA_WIDTHS, locks=locks))
            except PermanentImageError as error:
                log.warning("product %s: extra photo not copied: %s", product_id, error)

    with locks.db, conn.transaction():
        updated = conn.execute(
            """
            update products set
              images_source = source_images,
              image_key = coalesce(%(key)s, image_key),
              image_w = coalesce(%(w)s, image_w),
              image_h = coalesce(%(h)s, image_h),
              blurhash = coalesce(%(blurhash)s, blurhash)
            where id = %(id)s and source_images = %(source)s
            """,
            {
                "id": product_id,
                "source": Jsonb(source_images),
                "key": main.key if main else None,
                "w": main.width if main else None,
                "h": main.height if main else None,
                "blurhash": main.blurhash if main else None,
            },
        )
        if updated.rowcount == 1:
            conn.execute("delete from product_images where product_id = %s", (product_id,))
            for position, extra in enumerate(extras, start=1):
                conn.execute(
                    "insert into product_images (product_id, position, key, w, h) values (%s, %s, %s, %s, %s)",
                    (product_id, position, extra.key, extra.width, extra.height),
                )
    return main is not None


_PICK = """
    select p.id, p.source_images, s.domain from products p join sources s on s.id = p.source_id
    where p.listed and (select shown.hidden_at is null from sources shown where shown.id = p.source_id)
      and p.images_source is distinct from p.source_images
      and (p.image_key is not null) = %(has_image)s and p.id < %(before)s
    order by p.id desc
    limit %(limit)s
"""


@dataclass(frozen=True)
class _Pick:
    product_id: UUID
    source_images: JsonValue
    domain: str
    has_image: bool


def _pick(conn: Connection, has_image: bool, before: UUID | None, limit: int) -> list[_Pick]:
    rows = conn.execute(_PICK, {"has_image": has_image, "before": before or _TOP, "limit": limit}).fetchall()
    return [_Pick(row[0], row[1], row[2], has_image) for row in rows]


def _imported_since(conn: Connection, started_at: datetime) -> bool:
    row = conn.execute(
        """
        select exists (
          select from products p join sources s on s.id = p.source_id
          where p.listed and s.hidden_at is null and p.images_source is distinct from p.source_images
            and p.image_key is null and p.first_seen_at > %s
        )
        """,
        (started_at,),
    ).fetchone()
    return bool(row and row[0])


def _now(conn: Connection) -> datetime:
    row = conn.execute("select now()").fetchone()
    assert row is not None
    now: datetime = row[0]
    return now


def _copy_all(conn: Connection, store: ImageStore, http: httpx.Client, picks: list[_Pick]) -> tuple[int, int, int]:
    locks = CopyLocks(db=threading.Lock(), decode=threading.Semaphore(DECODE_CONCURRENCY))
    waiting = deque(picks)
    per_store: Counter[str] = Counter()
    running: dict[Future[bool], _Pick] = {}
    copied = failed = deferred = 0
    pool = ThreadPoolExecutor(max_workers=CONCURRENCY)
    try:
        while waiting or running:
            for pick in list(waiting):
                if len(running) == CONCURRENCY:
                    break
                if per_store[pick.domain] < PER_STORE_CONCURRENCY:
                    waiting.remove(pick)
                    per_store[pick.domain] += 1
                    future = pool.submit(copy_product, conn, http, store, pick.product_id, pick.source_images, locks)
                    running[future] = pick
            done, _ = wait(running, return_when=FIRST_COMPLETED)
            for future in done:
                pick = running.pop(future)
                per_store[pick.domain] -= 1
                try:
                    if future.result():
                        copied += 1
                    else:
                        failed += 1
                except (httpx.HTTPStatusError, httpx.TransportError) as error:
                    log.info("product %s: images deferred to the next run: %s", pick.product_id, error)
                    deferred += 1
    finally:
        pool.shutdown(wait=True, cancel_futures=True)
    return copied, failed, deferred


def copy_batch(
    conn: Connection,
    store: ImageStore,
    cursor: CopyCursor | None = None,
    limit: int = BATCH_SIZE,
    transport: httpx.BaseTransport | None = None,
) -> CopyReport:
    """Copy the images of up to `limit` products that need it, `CONCURRENCY` products at a time.

    Products without an image come before products whose image is refreshed, and each group goes newest
    first, so newly imported products get photos first. At most `PER_STORE_CONCURRENCY` products of one
    store are copied at once, and at most `DECODE_CONCURRENCY` photos are decoded at once. When a run ends
    and products without an image were first seen after it started, a new run starts from the top. The new
    run starts now, so a product that keeps being deferred starts at most one new run.

    Args:
        conn: Database connection in autocommit mode.
        store: The images bucket.
        cursor: Where to continue a run, from the last batch's `CopyReport.next`; None to start a new run.
        limit: Most products to look at.
        transport: Transport to use instead of the network, for tests.

    Returns:
        What was copied, and where to continue.

    Raises:
        Exception: Any error other than a product's network error or a store's 5xx or 429, once the products
            already being copied finish. Products not started yet are left for the next run.
    """
    cursor = cursor or CopyCursor(has_image=False, before=None, started_at=_now(conn))
    picks = _pick(conn, cursor.has_image, cursor.before, limit)
    if not cursor.has_image and len(picks) < limit:
        picks += _pick(conn, True, None, limit - len(picks))
    with client(transport) as http:
        copied, failed, deferred = _copy_all(conn, store, http, picks)
    if len(picks) == limit:
        last = picks[-1]
        next_cursor: CopyCursor | None = CopyCursor(last.has_image, last.product_id, cursor.started_at)
    elif _imported_since(conn, cursor.started_at):
        next_cursor = CopyCursor(has_image=False, before=None, started_at=_now(conn))
    else:
        next_cursor = None
    return CopyReport(copied=copied, failed=failed, deferred=deferred, next=next_cursor)


def prune(conn: Connection, store: ImageStore) -> int:
    """Delete images no product has used for `RETENTION`.

    Every key a product or extra photo points to is first marked used now. A key whose last use is older
    than `RETENTION` has its objects deleted from the bucket, then its row from `stored_images`.

    Args:
        conn: Database connection in autocommit mode.
        store: The images bucket.

    Returns:
        How many images were deleted.
    """
    conn.execute(
        """
        update stored_images set last_used_at = now()
        where key in (select image_key from products where image_key is not null union select key from product_images)
        """
    )
    unused = conn.execute(
        "select key from stored_images where last_used_at < now() - %s order by key", (RETENTION,)
    ).fetchall()
    for (key,) in unused:
        store.delete([sized_key(key, width) for width in ALL_WIDTHS])
        conn.execute("delete from stored_images where key = %s", (key,))
    return len(unused)
