"""The `img` service: a read-only HTTP proxy in front of the private `images` bucket, for Cloudflare's CDN."""

import logging
import os
import socket
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import cast, override

from tag_pipeline import images, profile_photos
from tag_pipeline.hidden_images import HiddenImages
from tag_pipeline.storage import CACHE_CONTROL, CONTENT_TYPE, BucketSettings, ImageStore, S3Store

log = logging.getLogger(__name__)

MISSING_CACHE_CONTROL = "public, max-age=60"
MISSING_PROFILE_PHOTO_CACHE_CONTROL = "public, max-age=5"


class _Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        self._serve(with_body=True)

    def do_HEAD(self) -> None:
        self._serve(with_body=False)

    def _serve(self, *, with_body: bool) -> None:
        path = self.path.split("?", 1)[0]
        if path == "/health":
            self._respond(HTTPStatus.OK, b"ok", "text/plain", "no-store", with_body)
            return
        key = path.removeprefix("/")
        is_profile_photo = profile_photos.SIZED_KEY_PATTERN.fullmatch(key) is not None
        if not is_profile_photo and not images.KEY_PATTERN.fullmatch(key):
            self._respond(HTTPStatus.NOT_FOUND, b"not found", "text/plain", MISSING_CACHE_CONTROL, with_body)
            return
        proxy = cast(ImageProxy, self.server)
        try:
            is_hidden = not is_profile_photo and key.rsplit("/", 1)[0] in proxy.hidden
            body = None if is_hidden else proxy.store.get(key)
        except Exception:
            log.exception("reading %s from the bucket failed", key)
            self._respond(HTTPStatus.BAD_GATEWAY, b"bucket unavailable", "text/plain", "no-store", with_body)
            return
        if body is None:
            cache_control = MISSING_PROFILE_PHOTO_CACHE_CONTROL if is_profile_photo else MISSING_CACHE_CONTROL
            self._respond(HTTPStatus.NOT_FOUND, b"not found", "text/plain", cache_control, with_body)
            return
        self._respond(HTTPStatus.OK, body, CONTENT_TYPE, CACHE_CONTROL, with_body)

    def _respond(self, status: HTTPStatus, body: bytes, content_type: str, cache_control: str, with_body: bool) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache_control)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if with_body:
            self.wfile.write(body)

    @override
    def log_message(self, format: str, *args: object) -> None:
        pass


class ImageProxy(ThreadingHTTPServer):
    """A dual-stack HTTP server that serves sized images from the bucket, and nothing else.

    `GET` and `HEAD` only. A path must be a sized product image key (`/p/<sha256>/<width>.webp`) or a sized
    profile photo key (`/u/<user id>/<32 hex>/<96|240|480>.webp`); query strings are ignored, and a profile
    photo's `original` is never served. Found images are cacheable for a year as immutable. A missing profile
    photo is a 404 cached for 5 seconds, since its sizes appear about a second after it is set; anything else is a
    404 cached for a minute, including a photo of a hidden brand.
    A bucket error is a 502 that is never cached. `GET /health` answers 200. Nothing lists the bucket.
    """

    address_family = socket.AF_INET6
    daemon_threads = True

    def __init__(self, port: int, store: ImageStore) -> None:
        """Bind on all interfaces.

        Args:
            port: Port to listen on; 0 picks a free one.
            store: The images bucket, with read-only credentials.
        """
        self.store = store
        self.hidden = HiddenImages(store)
        super().__init__(("::", port), _Handler)

    @override
    def server_bind(self) -> None:
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()

    @property
    def port(self) -> int:
        """The port the server listens on."""
        port: int = self.server_address[1]
        return port


def main() -> None:
    """Entry point for `img`: serve the bucket on `PORT` (8080 by default) until stopped."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    server = ImageProxy(int(os.environ.get("PORT", "8080")), S3Store(BucketSettings.from_env()))
    log.info("serving images on port %d", server.port)
    server.serve_forever()
