import tomllib
from pathlib import Path

import pytest

from tag_pipeline.admin.access import allowed_email
from tag_pipeline.admin.main import secrets_toml, streamlit_args, write_secrets
from tag_pipeline.admin.settings import (
    AdminSettings,
    DevSignInOnRailwayError,
    GoogleClient,
    parse_allowlist,
)
from tag_pipeline.config import MissingSettingError

BASE = {"DATABASE_URL": "postgres://db/tag"}
GOOGLE = {"GOOGLE_CLIENT_ID": "client-id", "GOOGLE_CLIENT_SECRET": "client-secret"}
ALLOWLIST = frozenset({"admin@example.com"})


def test_parses_allowlist_case_and_spacing() -> None:
    assert parse_allowlist(" Admin@Example.com, ,ops@example.com ") == {"admin@example.com", "ops@example.com"}


def test_empty_allowlist_admits_no_one() -> None:
    assert parse_allowlist("") == frozenset()


def test_local_settings_use_localhost_redirect() -> None:
    settings = AdminSettings.from_env({**BASE, **GOOGLE, "ADMIN_ALLOWED_EMAILS": "admin@example.com"})

    assert settings.redirect_uri == "http://localhost:8501/oauth2callback"
    assert settings.google == GoogleClient("client-id", "client-secret")
    assert settings.allowed_emails == ALLOWLIST
    assert settings.dev_email is None


def test_railway_settings_use_public_domain_over_https() -> None:
    env = {**BASE, "PORT": "8080", "RAILWAY_PUBLIC_DOMAIN": "admin-example.up.railway.app"}

    settings = AdminSettings.from_env(env)

    assert settings.port == 8080
    assert settings.redirect_uri == "https://admin-example.up.railway.app/oauth2callback"


def test_google_client_needs_id_and_secret() -> None:
    assert AdminSettings.from_env({**BASE, "GOOGLE_CLIENT_ID": "client-id"}).google is None


def test_requires_database_url() -> None:
    with pytest.raises(MissingSettingError):
        AdminSettings.from_env({})


def test_dev_sign_in_works_locally() -> None:
    assert AdminSettings.from_env({**BASE, "ADMIN_DEV_EMAIL": "Admin@Example.com"}).dev_email == "admin@example.com"


def test_dev_sign_in_is_refused_on_railway() -> None:
    env = {**BASE, "ADMIN_DEV_EMAIL": "admin@example.com", "RAILWAY_ENVIRONMENT_ID": "env"}

    with pytest.raises(DevSignInOnRailwayError):
        AdminSettings.from_env(env)


def test_auth_secrets_for_google() -> None:
    settings = AdminSettings.from_env({**BASE, **GOOGLE})

    auth = settings.auth_secrets("cookie")["auth"]

    assert auth == {
        "redirect_uri": "http://localhost:8501/oauth2callback",
        "cookie_secret": "cookie",
        "client_id": "client-id",
        "client_secret": "client-secret",
        "server_metadata_url": "https://accounts.google.com/.well-known/openid-configuration",
    }


def test_no_auth_secrets_without_google() -> None:
    assert AdminSettings.from_env(BASE).auth_secrets("cookie") == {}


def test_secrets_toml_round_trips() -> None:
    sections = {"auth": {"client_secret": 'a"b\\c', "redirect_uri": "https://x/oauth2callback"}}

    assert tomllib.loads(secrets_toml(sections)) == sections


def test_streamlit_args_bind_port_and_secrets() -> None:
    settings = AdminSettings.from_env({**BASE, "PORT": "8080"})

    args = streamlit_args(settings, Path("/tmp/secrets.toml"))

    assert args[:2] == ["streamlit", "run"]
    assert args[2].endswith("tag_pipeline/admin/app.py")
    assert "--server.port=8080" in args
    assert "--server.address=0.0.0.0" in args
    assert "--secrets.files=/tmp/secrets.toml" in args


@pytest.mark.parametrize(
    ("claims", "expected"),
    [
        ({"email": "admin@example.com", "email_verified": True}, "admin@example.com"),
        ({"email": "ADMIN@example.com", "email_verified": True}, "admin@example.com"),
        ({"email": "stranger@example.com", "email_verified": True}, None),
        ({"email": "admin@example.com", "email_verified": False}, None),
        ({"email": "admin@example.com"}, None),
        ({"email_verified": True}, None),
        ({}, None),
    ],
)
def test_allowed_email(claims: dict[str, object], expected: str | None) -> None:
    assert allowed_email(claims, ALLOWLIST) == expected


def test_write_secrets_overwrites_one_private_file(tmp_path: Path) -> None:
    path = tmp_path / "tag-admin" / "secrets.toml"

    write_secrets(path, "first = 1\n")
    path.chmod(0o644)
    write_secrets(path, "second = 2\n")

    assert path.read_text() == "second = 2\n"
    assert path.stat().st_mode & 0o777 == 0o600
    assert [p.name for p in path.parent.iterdir()] == ["secrets.toml"]
