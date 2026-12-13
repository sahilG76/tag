import threading
from collections.abc import Iterator

import httpx
import pytest

from tag_pipeline.server import InternalServer


@pytest.fixture
def server() -> Iterator[InternalServer]:
    internal = InternalServer(0)
    thread = threading.Thread(target=internal.serve_forever, daemon=True)
    thread.start()
    yield internal
    internal.shutdown()
    internal.server_close()


@pytest.mark.parametrize("host", ["127.0.0.1", "[::1]"])
def test_health_answers_on_ipv4_and_ipv6(server: InternalServer, host: str) -> None:
    response = httpx.get(f"http://{host}:{server.port}/health")

    assert response.status_code == 200
    assert response.text == "ok"


def test_unknown_paths_are_not_found(server: InternalServer) -> None:
    assert httpx.get(f"http://127.0.0.1:{server.port}/nope").status_code == 404
