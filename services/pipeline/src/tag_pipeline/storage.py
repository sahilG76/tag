"""The `images` bucket: Railway Object Storage, reached through its S3-compatible API."""

import os
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from typing import Protocol

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

from tag_pipeline.config import MissingSettingError

CACHE_CONTROL = "public, max-age=31536000, immutable"
CONTENT_TYPE = "image/webp"
_MISSING_CODES = frozenset({"404", "NoSuchKey", "NotFound"})


class StorageError(RuntimeError):
    """The bucket reported a failure for some keys of a request."""


class ImageStore(Protocol):
    """Where sized images are kept, by key."""

    def exists(self, key: str) -> bool:
        """Whether an object is stored under `key`."""
        ...

    def put(self, key: str, body: bytes) -> None:
        """Store a WebP image under `key`, replacing any object there."""
        ...

    def get(self, key: str) -> bytes | None:
        """The object stored under `key`, or None when there is none."""
        ...

    def delete(self, keys: Sequence[str]) -> None:
        """Delete the objects under `keys`. Keys with no object are ignored."""
        ...


@dataclass(frozen=True)
class BucketSettings:
    """Credentials for the `images` bucket, from the variables Railway provides for it.

    Attributes:
        bucket: The S3 bucket name (Railway's `BUCKET`).
        endpoint: The S3 endpoint URL (Railway's `ENDPOINT`).
        region: The S3 region (Railway's `REGION`).
        access_key_id: Access key id; read-only for the image proxy.
        secret_access_key: Secret access key matching `access_key_id`.
    """

    bucket: str
    endpoint: str
    region: str
    access_key_id: str
    secret_access_key: str

    @classmethod
    def from_env(cls, env: Mapping[str, str] = os.environ) -> BucketSettings:
        """Read the bucket settings from `IMAGES_*` environment variables.

        Args:
            env: The environment to read, `os.environ` by default.

        Returns:
            The settings.

        Raises:
            MissingSettingError: One of `IMAGES_BUCKET`, `IMAGES_ENDPOINT`, `IMAGES_REGION`,
                `IMAGES_ACCESS_KEY_ID` or `IMAGES_SECRET_ACCESS_KEY` is not set.
        """
        names = ("BUCKET", "ENDPOINT", "REGION", "ACCESS_KEY_ID", "SECRET_ACCESS_KEY")
        values = {name: env.get(f"IMAGES_{name}", "") for name in names}
        missing = [f"IMAGES_{name}" for name, value in values.items() if not value]
        if missing:
            raise MissingSettingError(f"{', '.join(missing)} required")
        return cls(
            bucket=values["BUCKET"],
            endpoint=values["ENDPOINT"],
            region=values["REGION"],
            access_key_id=values["ACCESS_KEY_ID"],
            secret_access_key=values["SECRET_ACCESS_KEY"],
        )


class S3Store:
    """An `ImageStore` on an S3-compatible bucket."""

    def __init__(self, settings: BucketSettings) -> None:
        """Make a client for the bucket, from its own boto3 session so stores can be made in parallel threads.

        Args:
            settings: The bucket and its credentials.
        """
        self._bucket = settings.bucket
        self._client = boto3.session.Session().client(
            "s3",
            endpoint_url=settings.endpoint,
            region_name=settings.region,
            aws_access_key_id=settings.access_key_id,
            aws_secret_access_key=settings.secret_access_key,
            config=Config(
                connect_timeout=10,
                read_timeout=30,
                retries={"max_attempts": 3, "mode": "standard"},
                s3={"addressing_style": "virtual"},
                request_checksum_calculation="when_required",
                response_checksum_validation="when_required",
            ),
        )

    def exists(self, key: str) -> bool:
        """Whether an object is stored under `key`.

        Args:
            key: Object key.

        Returns:
            True when the object exists.
        """
        try:
            self._client.head_object(Bucket=self._bucket, Key=key)
        except ClientError as error:
            if error.response.get("Error", {}).get("Code") in _MISSING_CODES:
                return False
            raise
        return True

    def put(self, key: str, body: bytes) -> None:
        """Store a WebP image under `key` with a year-long, immutable cache lifetime.

        Args:
            key: Object key.
            body: The WebP bytes.
        """
        self._client.put_object(
            Bucket=self._bucket, Key=key, Body=body, ContentType=CONTENT_TYPE, CacheControl=CACHE_CONTROL
        )

    def get(self, key: str) -> bytes | None:
        """The object stored under `key`.

        Args:
            key: Object key.

        Returns:
            Its bytes, or None when there is no such object.
        """
        try:
            response = self._client.get_object(Bucket=self._bucket, Key=key)
        except ClientError as error:
            if error.response.get("Error", {}).get("Code") in _MISSING_CODES:
                return None
            raise
        return response["Body"].read()

    def delete(self, keys: Sequence[str]) -> None:
        """Delete the objects under `keys`, ignoring keys with no object.

        Args:
            keys: Object keys, at most 1,000.

        Raises:
            StorageError: The bucket reported an error for any key; S3 does this in a 200 response.
        """
        if not keys:
            return
        response = self._client.delete_objects(
            Bucket=self._bucket, Delete={"Objects": [{"Key": key} for key in keys], "Quiet": True}
        )
        errors = response.get("Errors", [])
        if errors:
            failed = ", ".join(f"{error.get('Key')} ({error.get('Code')})" for error in errors)
            raise StorageError(f"bucket failed to delete {failed}")
