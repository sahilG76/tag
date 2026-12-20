"""Profile photos: square WebP sizes of a user's upload, next to it in the `images` bucket.

The API presigns the upload to `<photo key>/original`, sets `profiles.photo_key` and queues a `profile_photo`
job. This module makes `<photo key>/<width>.webp` at each of `WIDTHS`. The original is never served.
Everything a user uploads is under `u/<user id>/`, so deleting that prefix removes all of it.
"""

import logging
import re
from io import BytesIO

import pillow_heif
from PIL import Image, ImageOps
from psycopg import Connection

from tag_pipeline.images import WEBP_QUALITY, PermanentImageError, decode
from tag_pipeline.storage import ImageStore

pillow_heif.register_heif_opener()

log = logging.getLogger(__name__)

JOB_KIND = "profile_photo"
WIDTHS = (96, 240, 480)
_PHOTO_KEY = r"u/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{32}"
PHOTO_KEY_PATTERN = re.compile(_PHOTO_KEY)
SIZED_KEY_PATTERN = re.compile(_PHOTO_KEY + r"/(?:" + "|".join(str(width) for width in WIDTHS) + r")\.webp")


def original_key(key: str) -> str:
    """The object key of a profile photo's upload.

    Args:
        key: The photo's key, as in `profiles.photo_key`.

    Returns:
        `<key>/original`.
    """
    return f"{key}/original"


def sized_key(key: str, width: int) -> str:
    """The object key of one size of a profile photo.

    Args:
        key: The photo's key, as in `profiles.photo_key`.
        width: One of `WIDTHS`.

    Returns:
        `<key>/<width>.webp`.
    """
    return f"{key}/{width}.webp"


def encode_square(image: Image.Image, width: int) -> bytes:
    """Crop an image to its centered square and encode it as WebP, `width` pixels on each side.

    Args:
        image: The decoded upload.
        width: Side of the square. A smaller source is enlarged, so every size is exact.

    Returns:
        The WebP bytes.
    """
    square = ImageOps.fit(image, (width, width), Image.Resampling.LANCZOS)
    out = BytesIO()
    square.save(out, "WEBP", quality=WEBP_QUALITY, method=4)
    return out.getvalue()


def process(conn: Connection, store: ImageStore, key: str) -> bool:
    """Write the square sizes of one profile photo.

    Skipped when no profile has `key` as its photo any more (replaced, removed, or the account deleted),
    so sizes are never written under a deleted user's prefix. Sizes already in the bucket are kept.

    Args:
        conn: Database connection.
        store: The images bucket.
        key: The photo's key, matching `PHOTO_KEY_PATTERN`.

    Returns:
        False when the photo was skipped.

    Raises:
        PermanentImageError: The upload is missing or isn't an image that can be decoded.
    """
    if conn.execute("select 1 from profiles where photo_key = %s", (key,)).fetchone() is None:
        log.info("profile photo %s is no longer in use; skipped", key)
        return False
    data = store.get(original_key(key))
    if data is None:
        raise PermanentImageError(f"{original_key(key)} is not in the bucket")
    image = decode(data)
    for width in WIDTHS:
        object_key = sized_key(key, width)
        if not store.exists(object_key):
            store.put(object_key, encode_square(image, width))
    return True
