"""The worker's internal HTTP server, reachable on Railway's private network only."""

import json
import socket
from collections.abc import Sequence
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import cast, override

from tag_pipeline.liveness import Liveness


class _Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path == "/health":
            self._health()
        else:
            self._respond(HTTPStatus.NOT_FOUND, {"status": "not found"})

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
    the stalest one.
    """

    address_family = socket.AF_INET6
    daemon_threads = True

    def __init__(self, port: int, livenesses: Sequence[Liveness]) -> None:
        """Bind on all interfaces.

        Args:
            port: Port to listen on; 0 picks a free one.
            livenesses: Each run loop's liveness, reported by `/health`.
        """
        self.livenesses = livenesses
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
