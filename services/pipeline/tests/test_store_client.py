import gzip
import ssl
import time
from collections.abc import Callable, Iterable, Iterator

import httpcore
import httpx
import pytest

from tag_pipeline import store_client
from tag_pipeline.store_client import RefusedRequestError, open_client

PUBLIC = "93.184.216.34"
MAX_BYTES = 1000
OK = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"


class FakeStream(httpcore.NetworkStream):
    def __init__(self, network: FakeNetwork, chunks: Iterable[bytes]) -> None:
        self.network = network
        self.chunks = iter(chunks)

    def read(self, max_bytes: int, timeout: float | None = None) -> bytes:
        return next(self.chunks, b"")

    def write(self, buffer: bytes, timeout: float | None = None) -> None:
        self.network.sent += buffer

    def close(self) -> None:
        self.network.closed += 1

    def start_tls(
        self, ssl_context: ssl.SSLContext, server_hostname: str | None = None, timeout: float | None = None
    ) -> httpcore.NetworkStream:
        assert ssl_context.check_hostname
        assert ssl_context.verify_mode is ssl.CERT_REQUIRED
        self.network.tls_names.append(server_hostname)
        return self


class FakeNetwork(httpcore.NetworkBackend):
    """Stands in for real sockets: each connection answers with the next scripted response."""

    def __init__(self, *answers: Iterable[bytes], down: tuple[str, ...] = ()) -> None:
        self.answers = list(answers)
        self.down = down
        self.connected: list[tuple[str, int]] = []
        self.tls_names: list[str | None] = []
        self.sent = b""
        self.closed = 0

    def connect_tcp(
        self,
        host: str,
        port: int,
        timeout: float | None = None,
        local_address: str | None = None,
        socket_options: Iterable[httpcore.SOCKET_OPTION] | None = None,
    ) -> httpcore.NetworkStream:
        self.connected.append((host, port))
        if host in self.down:
            raise httpcore.ConnectError("refused")
        return FakeStream(self, self.answers.pop(0))


Resolve = Callable[[dict[str, list[list[str]]]], list[str]]


@pytest.fixture
def lookups(monkeypatch: pytest.MonkeyPatch) -> Resolve:
    def script(answers: dict[str, list[list[str]]]) -> list[str]:
        asked: list[str] = []

        def resolve(host: str) -> list[str]:
            asked.append(host)
            return answers[host].pop(0)

        monkeypatch.setattr(store_client, "_resolve", resolve)
        return asked

    return script


def redirect(location: str) -> list[bytes]:
    return [f"HTTP/1.1 302 Found\r\nLocation: {location}\r\nContent-Length: 0\r\n\r\n".encode()]


def get(network: FakeNetwork, url: str = "https://shop.example.com/a") -> httpx.Response:
    with open_client("*/*", MAX_BYTES, backend=network) as http:
        return http.get(url)


def test_connects_to_the_checked_address_and_verifies_the_name(lookups: Resolve) -> None:
    asked = lookups({"shop.example.com": [[PUBLIC], ["10.0.0.5"]]})
    network = FakeNetwork([OK])

    assert get(network).text == "ok"

    assert asked == ["shop.example.com"]
    assert network.connected == [(PUBLIC, 443)]
    assert network.tls_names == ["shop.example.com"]
    assert b"Host: shop.example.com\r\n" in network.sent
    assert store_client.USER_AGENT.encode() in network.sent
    assert network.closed


def test_a_later_lookup_returning_a_private_address_is_refused(lookups: Resolve) -> None:
    lookups({"shop.example.com": [[PUBLIC], ["10.0.0.5"]]})
    network = FakeNetwork(redirect("https://shop.example.com/b"), [OK])

    with pytest.raises(RefusedRequestError, match=r"10\.0\.0\.5"):
        get(network)

    assert network.connected == [(PUBLIC, 443)]


def test_a_redirect_to_a_private_address_is_never_connected_to(lookups: Resolve) -> None:
    lookups({"shop.example.com": [[PUBLIC]], "inside.example.com": [["192.168.1.10"]]})
    network = FakeNetwork(redirect("https://inside.example.com/"), [OK])

    with pytest.raises(RefusedRequestError, match="non-public"):
        get(network)

    assert network.connected == [(PUBLIC, 443)]


def test_tries_the_next_checked_address_when_one_does_not_connect(lookups: Resolve) -> None:
    lookups({"shop.example.com": [["2606:2800:220:1::1", PUBLIC]]})
    network = FakeNetwork([OK], down=("2606:2800:220:1::1",))

    assert get(network).status_code == 200
    assert network.connected == [("2606:2800:220:1::1", 443), (PUBLIC, 443)]


def test_no_address_answering_is_a_connect_error(lookups: Resolve) -> None:
    lookups({"shop.example.com": [[PUBLIC]]})

    with pytest.raises(httpx.ConnectError):
        get(FakeNetwork(down=(PUBLIC,)))


@pytest.mark.parametrize(
    "address",
    [
        "10.0.0.5",
        "127.0.0.1",
        "169.254.169.254",
        "100.64.0.1",
        "0.0.0.0",
        "224.0.0.1",
        "::1",
        "fd12::1",
        "fe80::1%en0",
        "::ffff:10.0.0.5",
        "64:ff9b::a00:5",
        "2002:a00:5::1",
    ],
)
def test_one_non_public_address_refuses_the_host(lookups: Resolve, address: str) -> None:
    lookups({"shop.example.com": [[PUBLIC, address]]})
    network = FakeNetwork([OK])

    with pytest.raises(RefusedRequestError, match="non-public"):
        get(network)

    assert network.connected == []


@pytest.mark.parametrize("address", [PUBLIC, "2606:2800:220:1::1", "::ffff:93.184.216.34", "64:ff9b::5db8:d822"])
def test_public_addresses_are_allowed(lookups: Resolve, address: str) -> None:
    lookups({"shop.example.com": [[address]]})

    assert get(FakeNetwork([OK])).status_code == 200


@pytest.mark.parametrize(
    "url",
    [
        "http://shop.example.com/a",
        "https://shop.example.com:8443/a",
        "https://localhost/a",
        "https://api.localhost./a",
        "https://postgres.railway.internal/a",
        "https://10.0.0.5/a",
        "https://[::1]/a",
    ],
)
@pytest.mark.parametrize("redirected", [False, True], ids=["first hop", "redirect"])
def test_unsafe_urls_are_refused_at_every_hop(url: str, redirected: bool) -> None:
    network = FakeNetwork(*([redirect(url)] if redirected else []), [OK])

    with pytest.raises(RefusedRequestError):
        get(network, "https://shop.example.com/a" if redirected else url)

    assert len(network.connected) == int(redirected)


def test_five_redirects_are_followed_and_a_sixth_is_not() -> None:
    hops = [redirect(f"/{n}") for n in range(6)]

    assert get(FakeNetwork(*hops[:5], [OK])).text == "ok"

    network = FakeNetwork(*hops, [OK])
    with pytest.raises(httpx.TooManyRedirects):
        get(network)
    assert len(network.connected) == 6


def trickle(chunks: Iterable[bytes]) -> Iterator[bytes]:
    for chunk in chunks:
        time.sleep(0.02)
        yield chunk


@pytest.mark.parametrize(
    "answer",
    [
        [b"HTTP/1.1 200 OK\r\n", *[b"X-Slow: 1\r\n"] * 50],
        [b"HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n", *[b"x"] * 50],
    ],
    ids=["headers", "body"],
)
def test_an_answer_that_trickles_in_times_out(monkeypatch: pytest.MonkeyPatch, answer: list[bytes]) -> None:
    monkeypatch.setattr(store_client, "MAX_REQUEST_SECONDS", 0.2)
    network = FakeNetwork(trickle(answer))

    with pytest.raises(httpx.ReadTimeout, match=r"longer than 0\.2 seconds"):
        get(network)

    assert network.closed


def test_redirects_share_one_time_limit(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(store_client, "MAX_REQUEST_SECONDS", 0.1)
    slow = [trickle([b"HTTP/1.1 302 Found\r\n", b"Location: /b\r\n", b"Content-Length: 0\r\n\r\n"]) for _ in range(5)]
    network = FakeNetwork(*slow, [OK])

    with pytest.raises(httpx.TimeoutException):
        get(network)

    assert 1 < len(network.connected) < 6


def answer_with(body: bytes, *headers: str) -> list[bytes]:
    head = "\r\n".join(["HTTP/1.1 200 OK", f"Content-Length: {len(body)}", *headers])
    return [f"{head}\r\n\r\n".encode(), body]


def test_a_response_at_the_limit_is_read_and_one_over_it_is_refused() -> None:
    assert len(get(FakeNetwork(answer_with(b"x" * MAX_BYTES))).content) == MAX_BYTES

    with pytest.raises(RefusedRequestError, match="larger than 1000 bytes"):
        get(FakeNetwork(answer_with(b"x" * (MAX_BYTES + 1))))


def test_the_size_limit_counts_decompressed_bytes() -> None:
    small, large = (gzip.compress(b"x" * size) for size in (MAX_BYTES, MAX_BYTES * 50))
    assert len(large) < MAX_BYTES

    assert get(FakeNetwork(answer_with(small, "Content-Encoding: gzip"))).content == b"x" * MAX_BYTES
    with pytest.raises(RefusedRequestError, match="larger than"):
        get(FakeNetwork(answer_with(large, "Content-Encoding: gzip")))


def test_a_response_compressed_twice_is_refused() -> None:
    body = gzip.compress(gzip.compress(b"ok"))

    with pytest.raises(RefusedRequestError, match="more than once"):
        get(FakeNetwork(answer_with(body, "Content-Encoding: gzip, gzip")))


def test_a_garbled_answer_is_a_protocol_error() -> None:
    with pytest.raises(httpx.RemoteProtocolError):
        get(FakeNetwork([b"not http\r\n\r\n"]))


def test_a_fake_transport_is_checked_the_same_way(lookups: Resolve) -> None:
    lookups({"shop.example.com": [[PUBLIC]], "inside.example.com": [["10.0.0.5"]]})
    requests: list[str] = []

    def answer(request: httpx.Request) -> httpx.Response:
        requests.append(str(request.url))
        return httpx.Response(302, headers={"Location": "https://inside.example.com/"})

    with (
        open_client("*/*", MAX_BYTES, httpx.MockTransport(answer)) as http,
        pytest.raises(RefusedRequestError),
    ):
        http.get("https://shop.example.com/a")

    assert requests == ["https://shop.example.com/a"]
