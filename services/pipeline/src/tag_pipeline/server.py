"""The worker's internal HTTP server, reachable on Railway's private network only."""

import json
import logging
import re
import socket
import threading
from collections.abc import Callable, Sequence
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import cast, override
from uuid import UUID

import httpx

from tag_pipeline.liveness import Liveness
from tag_pipeline.refresh import NotRefreshableError, ProductNotFoundError, Refresh
from tag_pipeline.shopify import MalformedResponseError

log = logging.getLogger(__name__)

RefreshProduct = Callable[[UUID], Refresh]

MAX_CONCURRENT_REFRESHES = 4

_REFRESH_PATH = re.compile(r"/internal/refresh/(?P<id>[0-9a-fA-F-]{36})")


class _Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path == "/health":
            self._health()
        else:
            self._respond(HTTPStatus.NOT_FOUND, {"status": "not found"})

    def do_POST(self) -> None:
        match = _REFRESH_PATH.fullmatch(self.path)
        try:
            product_id = UUID(match["id"]) if match else None
        except ValueError:
            product_id = None
        if product_id is None:
            self._respond(HTTPStatus.NOT_FOUND, {"status": "not found"})
            return
        self._refresh(product_id)

    def _refresh(self, product_id: UUID) -> None:
        server = cast(InternalServer, self.server)
        if not server.refresh_slots.acquire(blocking=False):
            self._respond(HTTPStatus.SERVICE_UNAVAILABLE, {"status": "busy"})
            return
        try:
            self._run_refresh(server, product_id)
        finally:
            server.refresh_slots.release()

    def _run_refresh(self, server: InternalServer, product_id: UUID) -> None:
        try:
            result = server.refresh(product_id)
        except ProductNotFoundError:
            self._respond(HTTPStatus.NOT_FOUND, {"status": "not found"})
        except NotRefreshableError:
            self._respond(HTTPStatus.UNPROCESSABLE_ENTITY, {"status": "not refreshable"})
        except (httpx.HTTPError, MalformedResponseError) as error:
            log.warning("refresh of product %s failed at the store: %s", product_id, error)
            self._respond(HTTPStatus.BAD_GATEWAY, {"status": "store failed"})
        except Exception:
            log.exception("refresh of product %s failed", product_id)
            self._respond(HTTPStatus.INTERNAL_SERVER_ERROR, {"status": "error"})
        else:
            self._respond(HTTPStatus.OK, {"status": result.value})

    def _health(self) -> None:
        liveness = max(cast(InternalServer, self.server).livenesses, key=lambda each: each.age_seconds())
        age = round(liveness.age_seconds(), 1)
        if liveness.is_fresh():
            self._respond(HTTPStatus.OK, {"status": "ok", "last_beat_seconds_ago": age})
        else:
            self._respond(
                HTTPStatus.SERVICE_UNAVAILABLE,
                {"status": "stale", "last_beat_seconds_ago": age, "max_age_seconds": liveness.max_age_seconds},
            )

    def _respond(self, status: HTTPStatus, payload: dict[str, object]) -> None:
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    @override
    def log_message(self, format: str, *args: object) -> None:
        pass


class InternalServer(ThreadingHTTPServer):
    """A dual-stack (IPv6 and IPv4) HTTP server for the worker's internal endpoints.

    Railway's private network resolves service names to IPv6, so the server binds `::`.
    `GET /health` answers 200 while every run loop's liveness is fresh and 503 once any goes stale, reporting
    the stalest one. `POST /internal/refresh/{productId}` refreshes one product and answers 200 with what it did,
    404 for an unknown product, 422 for one that can't be refreshed and 502 when the store fails. At most
    `max_refreshes` run at once; past that it answers 503 at once, and the API queues a job instead.
    """

    address_family = socket.AF_INET6
    daemon_threads = True

    def __init__(
        self,
        port: int,
        livenesses: Sequence[Liveness],
        refresh: RefreshProduct,
        max_refreshes: int = MAX_CONCURRENT_REFRESHES,
    ) -> None:
        """Bind on all interfaces.

        Args:
            port: Port to listen on; 0 picks a free one.
            livenesses: Each run loop's liveness, reported by `/health`.
            refresh: Refreshes one product, for `/internal/refresh/{productId}`. Runs on the request's thread.
            max_refreshes: Refreshes allowed to run at once.
        """
        self.livenesses = livenesses
        self.refresh = refresh
        self.refresh_slots = threading.BoundedSemaphore(max_refreshes)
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
