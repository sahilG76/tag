"""The worker's internal HTTP server, reachable on Railway's private network only."""

import socket
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import override


class _Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path == "/health":
            self._respond(HTTPStatus.OK, b"ok")
        else:
            self._respond(HTTPStatus.NOT_FOUND, b"not found")

    def _respond(self, status: HTTPStatus, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    @override
    def log_message(self, format: str, *args: object) -> None:
        pass


class InternalServer(ThreadingHTTPServer):
    """A dual-stack (IPv6 and IPv4) HTTP server for the worker's internal endpoints.

    Railway's private network resolves service names to IPv6, so the server binds `::`.
    """

    address_family = socket.AF_INET6
    daemon_threads = True

    def __init__(self, port: int) -> None:
        """Bind on all interfaces.

        Args:
            port: Port to listen on; 0 picks a free one.
        """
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
