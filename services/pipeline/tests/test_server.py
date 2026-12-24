import threading
from collections.abc import Iterator
from uuid import UUID

import httpx
import pytest

from tag_pipeline.liveness import Liveness
from tag_pipeline.refresh import NotRefreshableError, ProductNotFoundError, Refresh
from tag_pipeline.server import InternalServer

PRODUCT_ID = UUID("01900000-0000-7000-8000-00000000e001")


class FakeClock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


@pytest.fixture
def clock() -> FakeClock:
    return FakeClock()


class FakeRefresh:
    def __init__(self) -> None:
        self.calls: list[UUID] = []
        self.error: Exception | None = None

    def __call__(self, product_id: UUID) -> Refresh:
        self.calls.append(product_id)
        if self.error is not None:
            raise self.error
        return Refresh.UPDATED


@pytest.fixture
def refresh() -> FakeRefresh:
    return FakeRefresh()


@pytest.fixture
def server(clock: FakeClock, refresh: FakeRefresh) -> Iterator[InternalServer]:
    internal = InternalServer(0, (Liveness(60, clock), Liveness(60, clock)), refresh)
    thread = threading.Thread(target=internal.serve_forever, daemon=True)
    thread.start()
    yield internal
    internal.shutdown()
    internal.server_close()


@pytest.mark.parametrize("host", ["127.0.0.1", "[::1]"])
def test_health_answers_on_ipv4_and_ipv6(server: InternalServer, host: str) -> None:
    response = httpx.get(f"http://{host}:{server.port}/health")

    assert response.status_code == 200
    assert response.json() == {"status": "ok", "last_beat_seconds_ago": 0.0}


def test_health_is_unavailable_when_the_loop_stops_beating(server: InternalServer, clock: FakeClock) -> None:
    clock.now += 90

    response = httpx.get(f"http://127.0.0.1:{server.port}/health")

    assert response.status_code == 503
    assert response.json() == {"status": "stale", "last_beat_seconds_ago": 90.0, "max_age_seconds": 60}


def test_health_is_unavailable_when_any_loop_stops_beating(server: InternalServer, clock: FakeClock) -> None:
    clock.now += 90
    server.livenesses[0].beat()

    response = httpx.get(f"http://127.0.0.1:{server.port}/health")

    assert response.status_code == 503
    assert response.json() == {"status": "stale", "last_beat_seconds_ago": 90.0, "max_age_seconds": 60}


def test_health_recovers_after_a_beat(server: InternalServer, clock: FakeClock) -> None:
    clock.now += 90
    for liveness in server.livenesses:
        liveness.beat()

    assert httpx.get(f"http://127.0.0.1:{server.port}/health").status_code == 200


def test_unknown_paths_are_not_found(server: InternalServer) -> None:
    assert httpx.get(f"http://127.0.0.1:{server.port}/nope").status_code == 404


def test_refresh_refreshes_the_product(server: InternalServer, refresh: FakeRefresh) -> None:
    response = httpx.post(f"http://127.0.0.1:{server.port}/internal/refresh/{PRODUCT_ID}")

    assert response.status_code == 200
    assert response.json() == {"status": "updated"}
    assert refresh.calls == [PRODUCT_ID]


@pytest.mark.parametrize(
    ("error", "status"),
    [
        (ProductNotFoundError(PRODUCT_ID), 404),
        (NotRefreshableError("affiliate"), 422),
        (httpx.ConnectError("refused"), 502),
        (RuntimeError("boom"), 500),
    ],
)
def test_refresh_answers_with_what_went_wrong(
    server: InternalServer, refresh: FakeRefresh, error: Exception, status: int
) -> None:
    refresh.error = error

    assert httpx.post(f"http://127.0.0.1:{server.port}/internal/refresh/{PRODUCT_ID}").status_code == status


@pytest.mark.parametrize("path", ["/internal/refresh/not-a-uuid", "/internal/refresh/", "/health"])
def test_refresh_needs_a_product_id(server: InternalServer, refresh: FakeRefresh, path: str) -> None:
    assert httpx.post(f"http://127.0.0.1:{server.port}{path}").status_code == 404
    assert refresh.calls == []


def test_refresh_answers_busy_when_every_slot_is_taken(clock: FakeClock) -> None:
    release = threading.Event()
    started = threading.Event()

    def slow(product_id: UUID) -> Refresh:
        started.set()
        release.wait(5)
        return Refresh.UPDATED

    internal = InternalServer(0, (Liveness(60, clock),), slow, max_refreshes=1)
    threading.Thread(target=internal.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{internal.port}/internal/refresh/{PRODUCT_ID}"
    try:
        first = threading.Thread(target=httpx.post, args=(url,), kwargs={"timeout": 10})
        first.start()
        assert started.wait(5)

        busy = httpx.post(url)
        release.set()
        first.join()
        after = httpx.post(url)
    finally:
        internal.shutdown()
        internal.server_close()

    assert (busy.status_code, busy.json()) == (503, {"status": "busy"})
    assert after.status_code == 200
