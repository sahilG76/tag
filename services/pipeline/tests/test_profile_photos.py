import secrets
from collections.abc import Sequence
from io import BytesIO

import pytest
from PIL import Image
from psycopg import Connection
from pydantic import JsonValue

from tag_pipeline import handlers, profile_photos, storage
from tag_pipeline.images import PermanentImageError
from tag_pipeline.jobs import PermanentJobError, enqueue
from tag_pipeline.schema import Jobs


class FakeStore:
    def __init__(self) -> None:
        self.objects: dict[str, bytes] = {}
        self.puts: list[str] = []

    def exists(self, key: str) -> bool:
        return key in self.objects

    def put(self, key: str, body: bytes) -> None:
        self.puts.append(key)
        self.objects[key] = body

    def get(self, key: str) -> bytes | None:
        return self.objects.get(key)

    def delete(self, keys: Sequence[str]) -> None:
        for key in keys:
            self.objects.pop(key, None)


def encoded(width: int, height: int, fmt: str) -> bytes:
    out = BytesIO()
    Image.new("RGB", (width, height), (30, 120, 200)).save(out, fmt)
    return out.getvalue()


def webp_size(body: bytes) -> tuple[int, int]:
    with Image.open(BytesIO(body)) as image:
        assert image.format == "WEBP"
        return image.size


def user_with_photo(conn: Connection) -> str:
    row = conn.execute(
        """insert into "user" (name, email, "emailVerified") values ('Alex', %s, false) returning id""",
        (f"{secrets.token_hex(8)}@photos-test.invalid",),
    ).fetchone()
    assert row is not None
    user_id = str(row[0])
    key = f"u/{user_id}/{secrets.token_hex(16)}"
    conn.execute(
        "insert into profiles (user_id, username, name, photo_key) values (%s, %s, 'Alex', %s)",
        (user_id, f"p{secrets.token_hex(6)}", key),
    )
    return key


def job(conn: Connection, payload: JsonValue) -> Jobs:
    job_id = enqueue(conn, profile_photos.JOB_KIND, payload)
    row = conn.execute("select * from jobs where id = %s", (job_id,)).fetchone()
    assert row is not None
    columns = [c.name for c in conn.execute("select * from jobs limit 0").description or []]
    return Jobs(**dict(zip(columns, row, strict=True)))


@pytest.mark.parametrize("fmt", ["JPEG", "PNG", "HEIF"])
def test_writes_square_sizes_next_to_the_upload(conn: Connection, fmt: str) -> None:
    key = user_with_photo(conn)
    store = FakeStore()
    store.objects[profile_photos.original_key(key)] = encoded(800, 600, fmt)

    assert profile_photos.process(conn, store, key)

    assert store.puts == [f"{key}/96.webp", f"{key}/240.webp", f"{key}/480.webp"]
    for width in profile_photos.WIDTHS:
        assert webp_size(store.objects[f"{key}/{width}.webp"]) == (width, width)


def test_enlarges_a_small_upload_to_exact_sizes(conn: Connection) -> None:
    key = user_with_photo(conn)
    store = FakeStore()
    store.objects[profile_photos.original_key(key)] = encoded(50, 80, "JPEG")

    profile_photos.process(conn, store, key)

    assert webp_size(store.objects[f"{key}/480.webp"]) == (480, 480)


def test_keeps_sizes_already_made(conn: Connection) -> None:
    key = user_with_photo(conn)
    store = FakeStore()
    store.objects[profile_photos.original_key(key)] = encoded(300, 300, "JPEG")
    store.objects[f"{key}/96.webp"] = b"kept"

    profile_photos.process(conn, store, key)

    assert store.objects[f"{key}/96.webp"] == b"kept"
    assert store.puts == [f"{key}/240.webp", f"{key}/480.webp"]


def test_skips_a_photo_no_profile_uses(conn: Connection) -> None:
    key = user_with_photo(conn)
    conn.execute("update profiles set photo_key = null where photo_key = %s", (key,))
    store = FakeStore()
    store.objects[profile_photos.original_key(key)] = encoded(300, 300, "JPEG")

    assert not profile_photos.process(conn, store, key)
    assert store.puts == []


def test_a_missing_or_unreadable_upload_is_permanent(conn: Connection) -> None:
    key = user_with_photo(conn)
    store = FakeStore()

    with pytest.raises(PermanentImageError):
        profile_photos.process(conn, store, key)

    store.objects[profile_photos.original_key(key)] = b"not an image"
    with pytest.raises(PermanentImageError):
        profile_photos.process(conn, store, key)


@pytest.mark.parametrize("keep", [0.5, 0.95])
def test_a_truncated_heic_upload_is_permanent(conn: Connection, keep: float) -> None:
    key = user_with_photo(conn)
    heic = encoded(800, 600, "HEIF")
    store = FakeStore()
    store.objects[profile_photos.original_key(key)] = heic[: int(len(heic) * keep)]

    with pytest.raises(PermanentImageError):
        profile_photos.process(conn, store, key)
    assert store.puts == []


def test_patterns() -> None:
    user_id = "0193b0a0-0000-7000-8000-000000000000"
    key = f"u/{user_id}/{'a' * 32}"
    assert profile_photos.PHOTO_KEY_PATTERN.fullmatch(key)
    assert profile_photos.SIZED_KEY_PATTERN.fullmatch(f"{key}/240.webp")
    for bad in (f"{key}/original", f"{key}/241.webp", f"u/{user_id}/{'a' * 31}/96.webp", f"u/x/{'a' * 32}/96.webp"):
        assert not profile_photos.SIZED_KEY_PATTERN.fullmatch(bad)


class TestHandler:
    @pytest.fixture
    def store(self, monkeypatch: pytest.MonkeyPatch) -> FakeStore:
        fake = FakeStore()
        monkeypatch.setattr(storage.BucketSettings, "from_env", classmethod(lambda cls: None))
        monkeypatch.setattr(handlers, "S3Store", lambda settings: fake)
        return fake

    def test_resizes_the_photo_in_the_payload(self, conn: Connection, store: FakeStore) -> None:
        key = user_with_photo(conn)
        store.objects[profile_photos.original_key(key)] = encoded(200, 200, "JPEG")

        handlers.HANDLERS[profile_photos.JOB_KIND](conn, job(conn, {"key": key}))

        assert f"{key}/480.webp" in store.objects

    @pytest.mark.parametrize("payload", [{}, {"key": 5}, {"key": "p/abc"}, {"key": "u/x/y/original"}])
    def test_refuses_a_payload_without_a_photo_key(
        self, conn: Connection, store: FakeStore, payload: JsonValue
    ) -> None:
        with pytest.raises(PermanentJobError):
            handlers.HANDLERS[profile_photos.JOB_KIND](conn, job(conn, payload))

    @pytest.mark.parametrize("upload", [b"junk", encoded(800, 600, "HEIF")[:400]])
    def test_an_unreadable_upload_fails_without_retrying(
        self, conn: Connection, store: FakeStore, upload: bytes
    ) -> None:
        key = user_with_photo(conn)
        store.objects[profile_photos.original_key(key)] = upload

        with pytest.raises(PermanentJobError):
            handlers.HANDLERS[profile_photos.JOB_KIND](conn, job(conn, {"key": key}))
