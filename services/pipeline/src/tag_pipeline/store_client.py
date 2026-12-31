"""The one HTTP client for every request to a store: imports, refreshes, photo downloads and bulk add's checks.

Each hop of a request, the first URL and every redirect, must be https on port 443 at a host whose addresses are
all public. The connection goes to the addresses that were checked, never to a second lookup of the name. Time
is capped across all hops, and the response size after decompression.
"""

import ipaddress
import socket
import ssl
import time
from collections.abc import Iterable, Iterator
from contextlib import closing, contextmanager
from typing import Any, override

import httpcore
import httpx

from tag_pipeline.production import require_production

USER_AGENT = "TagCatalogBot/1.0 (+https://github.com/sahilG76/tag)"
TIMEOUT = httpx.Timeout(30.0)
MAX_REDIRECTS = 5
MAX_REQUEST_SECONDS = 60.0

_INTERNAL_HOSTS = ("localhost", "railway.internal")
_NAT64 = ipaddress.IPv6Network("64:ff9b::/96")
_ADDRESSES = "tag_addresses"
_DEADLINE = "tag_deadline"
_BODY_HEADERS = ("Content-Encoding", "Content-Length", "Transfer-Encoding")


class RefusedRequestError(httpx.RequestError):
    """A request or answer the client doesn't allow: an unsafe URL, or a response that is too large.

    Asking again won't help until the store changes something.
    """


def open_client(
    accept: str,
    max_bytes: int,
    transport: httpx.BaseTransport | None = None,
    backend: httpcore.NetworkBackend | None = None,
) -> httpx.Client:
    """An HTTP client that names Tag in its User-Agent and can only reach public stores.

    Its requests raise `RefusedRequestError` for a hop that isn't public https or a response over `max_bytes`,
    `httpx.TooManyRedirects` past `MAX_REDIRECTS` redirects, and `httpx.TimeoutException` once a request and
    its redirects have taken `MAX_REQUEST_SECONDS`. Each hop opens its own connection.

    Args:
        accept: The `Accept` header to send.
        max_bytes: The largest response body to accept, after decompression.
        transport: Transport to use instead of the network, for tests. Every hop is still checked.
        backend: What opens connections instead of real sockets, for tests.

    Returns:
        The client. The caller closes it.

    Raises:
        NotProductionError: It would use the network outside the production environment.
    """
    if transport is None and backend is None:
        require_production("contacting stores")
    return httpx.Client(
        headers={"User-Agent": USER_AGENT, "Accept": accept},
        timeout=TIMEOUT,
        follow_redirects=True,
        max_redirects=MAX_REDIRECTS,
        transport=_CheckedTransport(transport or _PinnedTransport(backend or httpcore.SyncBackend()), max_bytes),
    )


class _CheckedTransport(httpx.BaseTransport):
    def __init__(self, inner: httpx.BaseTransport, max_bytes: int) -> None:
        self._inner = inner
        self._max_bytes = max_bytes

    @override
    def handle_request(self, request: httpx.Request) -> httpx.Response:
        request.extensions.setdefault(_DEADLINE, time.monotonic() + MAX_REQUEST_SECONDS)
        request.extensions[_ADDRESSES] = _public_addresses(request)
        with closing(self._inner.handle_request(request)) as response:
            body = b"" if response.has_redirect_location else self._read(request, response)
        headers = response.headers.copy()
        for name in _BODY_HEADERS:
            headers.pop(name, None)
        return httpx.Response(response.status_code, headers=headers, content=body)

    @override
    def close(self) -> None:
        self._inner.close()

    def _read(self, request: httpx.Request, response: httpx.Response) -> bytes:
        if "," in response.headers.get("Content-Encoding", ""):
            raise RefusedRequestError(f"{request.url} is compressed more than once", request=request)
        chunks: list[bytes] = []
        size = 0
        for chunk in response.iter_bytes():
            size += len(chunk)
            if size > self._max_bytes:
                raise RefusedRequestError(f"{request.url} is larger than {self._max_bytes} bytes", request=request)
            chunks.append(chunk)
        return b"".join(chunks)


def _public_addresses(request: httpx.Request) -> list[str]:
    url = request.url
    if url.scheme != "https":
        raise RefusedRequestError(f"{url} is not https", request=request)
    if url.port not in (None, 443):
        raise RefusedRequestError(f"{url} is not on port 443", request=request)
    host = url.raw_host.decode("ascii").lower().rstrip(".")
    if not host or any(host == name or host.endswith(f".{name}") for name in _INTERNAL_HOSTS):
        raise RefusedRequestError(f"{url} is on an internal host", request=request)
    try:
        addresses = [str(ipaddress.ip_address(host))]
    except ValueError:
        addresses = _resolve(host)
    for address in addresses:
        if not _is_public(address):
            raise RefusedRequestError(f"{url} resolves to the non-public address {address}", request=request)
    return addresses


def _resolve(host: str) -> list[str]:
    try:
        infos = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
    except (socket.gaierror, UnicodeError) as error:
        raise httpx.ConnectError(f"can't resolve {host}: {error}") from error
    return [str(info[4][0]) for info in infos]


def _is_public(address: str) -> bool:
    ip = ipaddress.ip_address(address.split("%", 1)[0])
    if isinstance(ip, ipaddress.IPv6Address):
        carried = ipaddress.IPv4Address(int(ip) & 0xFFFFFFFF) if ip in _NAT64 else ip.ipv4_mapped or ip.sixtofour
        ip = carried or ip
    return ip.is_global and not ip.is_multicast


class _PinnedTransport(httpx.BaseTransport):
    def __init__(self, backend: httpcore.NetworkBackend) -> None:
        self._backend = backend
        self._ssl_context = httpx.create_ssl_context()

    @override
    def handle_request(self, request: httpx.Request) -> httpx.Response:
        backend = _PinnedBackend(self._backend, request.extensions[_ADDRESSES], request.extensions[_DEADLINE])
        pool = httpcore.ConnectionPool(ssl_context=self._ssl_context, network_backend=backend)
        url = httpcore.URL(
            scheme=request.url.raw_scheme,
            host=request.url.raw_host,
            port=request.url.port,
            target=request.url.raw_path,
        )
        outgoing = httpcore.Request(
            request.method, url, headers=request.headers.raw, content=request.read(), extensions=request.extensions
        )
        try:
            with _httpx_errors(request):
                answer = pool.handle_request(outgoing)
        except BaseException:
            pool.close()
            raise
        return httpx.Response(answer.status, headers=answer.headers, stream=_Body(request, pool, answer))


class _Body(httpx.SyncByteStream):
    def __init__(self, request: httpx.Request, pool: httpcore.ConnectionPool, answer: httpcore.Response) -> None:
        self._request = request
        self._pool = pool
        self._answer = answer

    @override
    def __iter__(self) -> Iterator[bytes]:
        with _httpx_errors(self._request):
            yield from self._answer.iter_stream()

    @override
    def close(self) -> None:
        self._answer.close()
        self._pool.close()


@contextmanager
def _httpx_errors(request: httpx.Request) -> Iterator[None]:
    try:
        yield
    except (httpcore.TimeoutException, httpcore.NetworkError, httpcore.ProtocolError) as error:
        raise getattr(httpx, type(error).__name__)(str(error), request=request) from error


def _time_left(deadline: float, timeout: float | None, error: type[httpcore.TimeoutException]) -> float:
    left = deadline - time.monotonic()
    if left <= 0:
        raise error(f"the request took longer than {MAX_REQUEST_SECONDS:g} seconds")
    return left if timeout is None else min(left, timeout)


class _PinnedBackend(httpcore.NetworkBackend):
    def __init__(self, inner: httpcore.NetworkBackend, addresses: list[str], deadline: float) -> None:
        self._inner = inner
        self._addresses = addresses
        self._deadline = deadline

    @override
    def connect_tcp(
        self,
        host: str,
        port: int,
        timeout: float | None = None,
        local_address: str | None = None,
        socket_options: Iterable[httpcore.SOCKET_OPTION] | None = None,
    ) -> httpcore.NetworkStream:
        failure: Exception = httpcore.ConnectError(f"{host} has no address")
        for address in self._addresses:
            left = _time_left(self._deadline, timeout, httpcore.ConnectTimeout)
            try:
                stream = self._inner.connect_tcp(address, port, left, local_address, socket_options)
            except (httpcore.ConnectError, httpcore.ConnectTimeout) as error:
                failure = error
            else:
                return _TimedStream(stream, self._deadline)
        raise failure


class _TimedStream(httpcore.NetworkStream):
    def __init__(self, inner: httpcore.NetworkStream, deadline: float) -> None:
        self._inner = inner
        self._deadline = deadline

    @override
    def read(self, max_bytes: int, timeout: float | None = None) -> bytes:
        return self._inner.read(max_bytes, _time_left(self._deadline, timeout, httpcore.ReadTimeout))

    @override
    def write(self, buffer: bytes, timeout: float | None = None) -> None:
        self._inner.write(buffer, _time_left(self._deadline, timeout, httpcore.WriteTimeout))

    @override
    def close(self) -> None:
        self._inner.close()

    @override
    def start_tls(
        self, ssl_context: ssl.SSLContext, server_hostname: str | None = None, timeout: float | None = None
    ) -> httpcore.NetworkStream:
        left = _time_left(self._deadline, timeout, httpcore.ConnectTimeout)
        return _TimedStream(self._inner.start_tls(ssl_context, server_hostname, left), self._deadline)

    @override
    def get_extra_info(self, info: str) -> Any:
        return self._inner.get_extra_info(info)
