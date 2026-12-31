"""Photos of hidden brands: the list of them in the `images` bucket, which the `img` service refuses to serve.

The worker writes the list, so the public `img` service needs no access to the database. No photo is deleted.
"""

import logging
import threading
import time
from collections.abc import Callable

from psycopg import Connection

from tag_pipeline.storage import ImageStore

log = logging.getLogger(__name__)

JOB_KIND = "sync_hidden_images"
LIST_KEY = "hidden/product-images.txt"
RELOAD_SECONDS = 60.0


def build_list(conn: Connection) -> bytes:
    """List the photos that only hidden brands' products use.

    Args:
        conn: Database connection.

    Returns:
        The image keys (`p/<sha256>`), one per line. A photo a shown brand uses too is left out.
    """
    rows = conn.execute(
        """
        with used as (
          select p.image_key as key, s.hidden_at from products p join sources s on s.id = p.source_id
          where p.image_key is not null
          union all
          select i.key, s.hidden_at from product_images i
          join products p on p.id = i.product_id join sources s on s.id = p.source_id
        )
        select key from used group by key having bool_and(hidden_at is not null) order by key
        """
    ).fetchall()
    return "\n".join(key for (key,) in rows).encode()


class HiddenImages:
    """The list as the `img` service reads it, reloaded from the bucket every `RELOAD_SECONDS`."""

    def __init__(self, store: ImageStore, clock: Callable[[], float] = time.monotonic) -> None:
        """Start without a list; the first lookup loads it.

        Args:
            store: The images bucket.
            clock: Seconds from any fixed point.
        """
        self._store = store
        self._clock = clock
        self._lock = threading.Lock()
        self._keys: frozenset[str] | None = None
        self._reload_at = 0.0

    def __contains__(self, image_key: str) -> bool:
        """Whether a photo is hidden.

        When a reload fails, the last list is used until the next one.

        Args:
            image_key: The photo's key, `p/<sha256>`.

        Returns:
            True when the photo must not be served.

        Raises:
            Exception: The list has never loaded and the bucket failed.
        """
        with self._lock:
            if self._keys is None or self._clock() >= self._reload_at:
                self._keys = self._load(self._keys)
                self._reload_at = self._clock() + RELOAD_SECONDS
            return image_key in self._keys

    def _load(self, last: frozenset[str] | None) -> frozenset[str]:
        try:
            body = self._store.get(LIST_KEY)
        except Exception:
            if last is None:
                raise
            log.exception("reading the hidden photos failed; using the last list")
            return last
        return frozenset((body or b"").decode().split())
