from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier

import boto3
import pytest
from botocore.stub import ANY, Stubber

from tag_pipeline.config import MissingSettingError
from tag_pipeline.storage import BucketSettings, S3Store, StorageError

ENV = {
    "IMAGES_BUCKET": "images-abc123",
    "IMAGES_ENDPOINT": "https://storage.example.com",
    "IMAGES_REGION": "auto",
    "IMAGES_ACCESS_KEY_ID": "id",
    "IMAGES_SECRET_ACCESS_KEY": "secret",
}


def test_reads_bucket_settings() -> None:
    assert BucketSettings.from_env(ENV) == BucketSettings(
        bucket="images-abc123",
        endpoint="https://storage.example.com",
        region="auto",
        access_key_id="id",
        secret_access_key="secret",
    )


def test_reads_another_bucket_by_prefix() -> None:
    env = {name.replace("IMAGES", "CATALOG_COPY"): value for name, value in ENV.items()}

    assert BucketSettings.from_env(env, prefix="CATALOG_COPY") == BucketSettings.from_env(ENV)
    with pytest.raises(MissingSettingError, match="CATALOG_COPY_BUCKET"):
        BucketSettings.from_env(ENV, prefix="CATALOG_COPY")


def test_names_every_missing_setting() -> None:
    with pytest.raises(MissingSettingError, match="IMAGES_REGION, IMAGES_SECRET_ACCESS_KEY"):
        BucketSettings.from_env(
            {k: v for k, v in ENV.items() if k not in {"IMAGES_REGION", "IMAGES_SECRET_ACCESS_KEY"}}
        )


def test_stores_can_be_made_in_parallel_threads(monkeypatch: pytest.MonkeyPatch) -> None:
    def shared_session() -> None:
        raise AssertionError("the default boto3 session is shared across threads")

    monkeypatch.setattr(boto3, "_get_default_session", shared_session)
    threads = 16
    barrier = Barrier(threads)

    def make_store(_: int) -> S3Store:
        barrier.wait()
        return S3Store(BucketSettings.from_env(ENV))

    with ThreadPoolExecutor(threads) as pool:
        stores = list(pool.map(make_store, range(threads)))

    assert len({id(store._client) for store in stores}) == threads
    assert all(store._client.meta.region_name == "auto" for store in stores)


@pytest.fixture
def store() -> S3Store:
    return S3Store(BucketSettings.from_env(ENV))


def test_a_missing_object_does_not_exist(store: S3Store) -> None:
    with Stubber(store._client) as stub:
        stub.add_client_error("head_object", service_error_code="404", http_status_code=404)
        stub.add_client_error("get_object", service_error_code="NoSuchKey", http_status_code=404)

        assert store.exists("p/x/360.webp") is False
        assert store.get("p/x/360.webp") is None


def test_other_bucket_errors_are_raised(store: S3Store) -> None:
    with Stubber(store._client) as stub:
        stub.add_client_error("head_object", service_error_code="403", http_status_code=403)

        with pytest.raises(Exception, match="403"):
            store.exists("p/x/360.webp")


def test_puts_webp_with_an_immutable_cache_lifetime(store: S3Store) -> None:
    with Stubber(store._client) as stub:
        stub.add_response(
            "put_object",
            {},
            {
                "Bucket": "images-abc123",
                "Key": "p/x/360.webp",
                "Body": b"webp",
                "ContentType": "image/webp",
                "CacheControl": "public, max-age=31536000, immutable",
            },
        )

        store.put("p/x/360.webp", b"webp")


def test_puts_a_file_with_its_own_type_and_cache_lifetime(store: S3Store, tmp_path: Path) -> None:
    path = tmp_path / "file.dump"
    path.write_bytes(b"dump")
    with Stubber(store._client) as stub:
        stub.add_response(
            "put_object",
            {},
            {
                "Bucket": "images-abc123",
                "Key": "postgres/x.dump",
                "Body": ANY,
                "ContentType": "application/octet-stream",
                "CacheControl": "no-store",
            },
        )

        store.put_file("postgres/x.dump", path, "application/octet-stream", "no-store")


def test_sizes_reads_every_page(store: S3Store) -> None:
    first = {"Bucket": "images-abc123", "Prefix": "postgres/"}
    with Stubber(store._client) as stub:
        stub.add_response(
            "list_objects_v2",
            {"IsTruncated": True, "NextContinuationToken": "next", "Contents": [{"Key": "postgres/a", "Size": 1}]},
            first,
        )
        stub.add_response(
            "list_objects_v2",
            {"IsTruncated": False, "Contents": [{"Key": "postgres/b", "Size": 2}]},
            {**first, "ContinuationToken": "next"},
        )

        assert store.sizes("postgres/") == {"postgres/a": 1, "postgres/b": 2}


def test_a_delete_with_per_key_errors_raises(store: S3Store) -> None:
    with Stubber(store._client) as stub:
        stub.add_response(
            "delete_objects",
            {"Errors": [{"Key": "p/x/360.webp", "Code": "InternalError", "Message": "try again"}]},
        )

        with pytest.raises(StorageError, match=r"p/x/360\.webp"):
            store.delete(["p/x/360.webp", "p/x/540.webp"])


def test_a_clean_delete_returns(store: S3Store) -> None:
    with Stubber(store._client) as stub:
        stub.add_response("delete_objects", {"Deleted": [{"Key": "p/x/360.webp"}]})

        store.delete(["p/x/360.webp"])


def test_checksums_are_only_sent_and_checked_when_required(store: S3Store) -> None:
    config = vars(store._client.meta.config)

    assert (config["request_checksum_calculation"], config["response_checksum_validation"]) == (
        "when_required",
        "when_required",
    )
