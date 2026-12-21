import threading
from collections.abc import Iterator

import httpx
import pytest

from tag_pipeline.liveness import Liveness
from tag_pipeline.server import InternalServer


class FakeClock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


@pytest.fixture
def clock() -> FakeClock:
    return FakeClock()


@pytest.fixture
def server(clock: FakeClock) -> Iterator[InternalServer]:
    internal = InternalServer(0, (Liveness(60, clock), Liveness(60, clock)))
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
