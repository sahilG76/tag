"""`tag-pipeline-admin`: write Streamlit's sign-in secrets from the environment, then serve the admin app."""

import json
import os
import secrets
import tempfile
from pathlib import Path

from tag_pipeline.admin.settings import AdminSettings

APP_SCRIPT = Path(__file__).with_name("app.py")


def secrets_toml(sections: dict[str, dict[str, str]]) -> str:
    """Render string-valued secret sections as TOML.

    Args:
        sections: Section name to its keys and string values.

    Returns:
        The TOML text. Values are JSON-quoted, which TOML basic strings accept.
    """
    lines: list[str] = []
    for name, values in sections.items():
        lines.append(f"[{name}]")
        lines.extend(f"{key} = {json.dumps(value)}" for key, value in values.items())
    return "\n".join(lines) + "\n"


def streamlit_args(settings: AdminSettings, secrets_file: Path) -> list[str]:
    """Build the `streamlit run` command line.

    Args:
        settings: The admin app's settings.
        secrets_file: The TOML file holding the `[auth]` section.

    Returns:
        The arguments, starting with `streamlit`.
    """
    return [
        "streamlit",
        "run",
        str(APP_SCRIPT),
        "--server.address=0.0.0.0",
        f"--server.port={settings.port}",
        "--server.headless=true",
        "--browser.gatherUsageStats=false",
        "--client.toolbarMode=minimal",
        f"--secrets.files={secrets_file}",
    ]


def main() -> None:
    """Write the secrets to a private temporary file and replace this process with Streamlit.

    The cookie secret is generated on each start, so a restart signs everyone out.
    """
    settings = AdminSettings.from_env()
    secrets_dir = Path(tempfile.mkdtemp(prefix="tag-admin-"))
    secrets_file = secrets_dir / "secrets.toml"
    secrets_file.touch(mode=0o600)
    secrets_file.write_text(secrets_toml(settings.auth_secrets(secrets.token_urlsafe(32))))
    args = streamlit_args(settings, secrets_file)
    os.execvp(args[0], args)
