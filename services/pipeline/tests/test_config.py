import pytest

from tag_pipeline.config import MissingSettingError, Settings


def test_reads_database_url_and_port() -> None:
    settings = Settings.from_env({"DATABASE_URL": "postgres://db/tag", "PORT": "9000"})

    assert settings == Settings(database_url="postgres://db/tag", port=9000)


def test_port_defaults_to_8080() -> None:
    assert Settings.from_env({"DATABASE_URL": "postgres://db/tag"}).port == 8080


def test_requires_database_url() -> None:
    with pytest.raises(MissingSettingError):
        Settings.from_env({})
