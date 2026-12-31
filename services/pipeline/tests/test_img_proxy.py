import threading
from collections.abc import Iterator, Sequence

import httpx
import pytest

from tag_pipeline.hidden_images import LIST_KEY
from tag_pipeline.img_proxy import ImageProxy

KEY = f"p/{'a' * 64}/540.webp"
PHOTO = f"u/0193b0a0-0000-7000-8000-000000000000/{'c' * 32}"


class RecordingStore:
    def __init__(self, objects: dict[str, bytes]) -> None:
        self.objects = objects
        self.reads: list[str] = []
        self.broken = False

    def exists(self, key: str) -> bool:
        return key in self.objects

    def put(self, key: str, body: bytes) -> None:
        raise AssertionError("the proxy must not write")

    def get(self, key: str) -> bytes | None:
        self.reads.append(key)
        if self.broken:
            raise RuntimeError("bucket down")
        return self.objects.get(key)

    def delete(self, keys: Sequence[str]) -> None:
        raise AssertionError("the proxy must not delete")


@pytest.fixture
def store() -> RecordingStore:
    return RecordingStore({KEY: b"RIFF....WEBP", f"{PHOTO}/240.webp": b"RIFF..PHOTO", f"{PHOTO}/original": b"JPEG"})


@pytest.fixture
def base(store: RecordingStore) -> Iterator[str]:
    proxy = ImageProxy(0, store)
    thread = threading.Thread(target=proxy.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{proxy.port}"
    proxy.shutdown()
    proxy.server_close()


def test_serves_an_image_with_a_year_long_immutable_cache(base: str) -> None:
    response = httpx.get(f"{base}/{KEY}")

    assert response.status_code == 200
    assert response.content == b"RIFF....WEBP"
    assert response.headers["Content-Type"] == "image/webp"
    assert response.headers["Cache-Control"] == "public, max-age=31536000, immutable"


def test_ignores_query_strings(base: str, store: RecordingStore) -> None:
    response = httpx.get(f"{base}/{KEY}?w=9999&v=2")

    assert response.status_code == 200
    assert store.reads == [LIST_KEY, KEY]


@pytest.mark.parametrize("method", ["GET", "HEAD"])
def test_a_hidden_brands_photo_is_a_briefly_cached_404(base: str, store: RecordingStore, method: str) -> None:
    store.objects[LIST_KEY] = KEY.removesuffix("/540.webp").encode()

    response = httpx.request(method, f"{base}/{KEY}")

    assert response.status_code == 404
    assert response.headers["Cache-Control"] == "public, max-age=60"
    assert store.reads == [LIST_KEY]
    assert httpx.get(f"{base}/{PHOTO}/240.webp").status_code == 200


def test_the_list_of_hidden_photos_is_not_served(base: str, store: RecordingStore) -> None:
    store.objects[LIST_KEY] = b""

    assert httpx.get(f"{base}/{LIST_KEY}").status_code == 404


def test_head_has_no_body(base: str) -> None:
    response = httpx.head(f"{base}/{KEY}")

    assert (response.status_code, response.content, response.headers["Content-Length"]) == (200, b"", "12")


def test_a_missing_image_is_a_briefly_cached_404(base: str) -> None:
    response = httpx.get(f"{base}/p/{'b' * 64}/540.webp")

    assert response.status_code == 404
    assert response.headers["Cache-Control"] == "public, max-age=60"


@pytest.mark.parametrize(
    "path",
    [
        "/",
        "/?list-type=2",
        f"/p/{'a' * 64}",
        f"/p/{'a' * 64}/541.webp",
        f"/p/../{'a' * 64}/540.webp",
        f"/p/%2e%2e/{'a' * 64}/540.webp",
        "/profile/x.webp",
        f"/{PHOTO}/original",
        f"/{PHOTO}",
        f"/{PHOTO}/1080.webp",
        f"/u/not-a-user/{'c' * 32}/240.webp",
    ],
)
def test_paths_that_are_not_image_keys_never_reach_the_bucket(base: str, store: RecordingStore, path: str) -> None:
    response = httpx.get(f"{base}{path}")

    assert response.status_code == 404
    assert store.reads == []


def test_serves_a_profile_photo_size(base: str) -> None:
    response = httpx.get(f"{base}/{PHOTO}/240.webp")

    assert response.status_code == 200
    assert response.content == b"RIFF..PHOTO"
    assert response.headers["Cache-Control"] == "public, max-age=31536000, immutable"


def test_a_profile_photo_not_resized_yet_is_a_404_cached_for_5_seconds(base: str) -> None:
    response = httpx.get(f"{base}/{PHOTO}/96.webp")

    assert response.status_code == 404
    assert response.headers["Cache-Control"] == "public, max-age=5"


def test_writes_are_not_allowed(base: str) -> None:
    assert httpx.put(f"{base}/{KEY}", content=b"x").status_code == 501
    assert httpx.delete(f"{base}/{KEY}").status_code == 501


def test_a_bucket_error_is_an_uncached_502(base: str, store: RecordingStore) -> None:
    store.broken = True

    response = httpx.get(f"{base}/{KEY}")

    assert response.status_code == 502
    assert response.headers["Cache-Control"] == "no-store"


def test_health(base: str) -> None:
    assert httpx.get(f"{base}/health").status_code == 200
