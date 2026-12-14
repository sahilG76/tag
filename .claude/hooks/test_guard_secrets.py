"""Tests for the ``guard_secrets`` PreToolUse hook."""

import io
import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import guard_secrets

CONFIG = Path(__file__).resolve().parents[2] / ".gitleaks.toml"
FAKE_KEY = 'aws_secret_access_key = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYzz9q2Lk3mZ"\n'


class RepoTestCase(unittest.TestCase):
    """Runs each test in a fresh git repository with the project's gitleaks config."""

    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        shutil.copy(CONFIG, self.root / ".gitleaks.toml")

    def hook(self, command: str) -> int:
        payload = json.dumps({"tool_input": {"command": command}, "cwd": str(self.root)})
        with mock.patch("sys.stdin", io.StringIO(payload)), mock.patch("sys.stderr", io.StringIO()):
            return guard_secrets.main()


class UntrackedFilesTest(RepoTestCase):
    def test_non_ascii_names_come_back_unquoted(self) -> None:
        (self.root / "café menu.txt").write_text("hello\n")

        self.assertIn("café menu.txt", guard_secrets.untracked_files(str(self.root)))


@unittest.skipIf(shutil.which("gitleaks") is None, "gitleaks is not installed")
class HookTest(RepoTestCase):
    def test_allows_a_clean_non_ascii_file(self) -> None:
        (self.root / "café menu.txt").write_text("hello\n")

        self.assertEqual(self.hook("git add -A && git commit -m x"), 0)

    def test_blocks_a_fake_key(self) -> None:
        (self.root / "naïve_config.py").write_text(FAKE_KEY)

        self.assertEqual(self.hook("git add -A && git commit -m x"), 2)

    def test_ignores_commands_without_a_commit(self) -> None:
        (self.root / "config.py").write_text(FAKE_KEY)

        self.assertEqual(self.hook("git status"), 0)


class InstallHintTest(unittest.TestCase):
    def test_macos_uses_brew(self) -> None:
        self.assertIn("brew install gitleaks", guard_secrets.install_hint("Darwin", "arm64"))

    def test_linux_verifies_the_pinned_tarball(self) -> None:
        hint = guard_secrets.install_hint("Linux", "aarch64")

        self.assertIn(f"gitleaks_{guard_secrets.GITLEAKS_VERSION}_linux_arm64.tar.gz", hint)
        self.assertIn("sha256sum -c", hint)


if __name__ == "__main__":
    unittest.main()
