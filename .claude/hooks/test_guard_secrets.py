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
SAMPLE_VALUE = "Zk8pQ2vR7tY4wL9mN3bX6cJ1hF5gD0sA"
DSN = "https://879bbaaac339bd81c4ae355834b063a4@o4512596558086144.ingest.us.sentry.io/4512596564967424"


class RepoTestCase(unittest.TestCase):
    """Runs each test in a fresh git repository with the project's gitleaks config."""

    def setUp(self) -> None:
        self.root = self.make_repo()

    def make_repo(self) -> Path:
        root = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, root)
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        shutil.copy(CONFIG, root / ".gitleaks.toml")
        return root

    def hook(self, command: str) -> int:
        payload = json.dumps({"tool_input": {"command": command}, "cwd": str(self.root)})
        stderr = io.StringIO()
        with mock.patch("sys.stdin", io.StringIO(payload)), mock.patch("sys.stderr", stderr):
            code = guard_secrets.main()
        self.stderr = stderr.getvalue()
        return code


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


@unittest.skipIf(shutil.which("gitleaks") is None, "gitleaks is not installed")
class TargetRepoTest(RepoTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.other = self.make_repo()
        (self.other / "config.py").write_text(FAKE_KEY)
        subprocess.run(["git", "-C", str(self.other), "add", "config.py"], check=True)

    def test_scans_the_repo_named_by_git_dash_c(self) -> None:
        self.assertEqual(self.hook(f"git -C {self.other} commit -m x"), 2)

    def test_scans_the_repo_after_a_leading_cd(self) -> None:
        self.assertEqual(self.hook(f"cd {self.other} && git add -A && git commit -m x"), 2)

    def test_scans_a_relative_dash_c_path(self) -> None:
        self.assertEqual(self.hook(f"cd {self.other.parent} && git -C {self.other.name} commit -m x"), 2)

    def test_scans_a_commit_after_a_shell_keyword(self) -> None:
        self.assertEqual(self.hook(f"cd {self.other} && if true; then git commit -m x; fi"), 2)

    def test_scans_a_multi_line_commit_message(self) -> None:
        message = "$(cat <<'EOF'\nSAH-1: Title\n\nBody line\nEOF\n)"
        self.assertEqual(self.hook(f'cd {self.other} && git add -A && git commit -m "{message}"'), 2)

    def test_allows_a_clean_repo_named_by_git_dash_c(self) -> None:
        clean = self.make_repo()

        self.assertEqual(self.hook(f"git -C {clean} commit -m x"), 0)

    def test_blocks_a_target_it_cannot_resolve(self) -> None:
        for command in (
            'cd "$WORKTREE" && git commit -m x',
            f"git --git-dir={self.other}/.git commit -m x",
            f"GIT_DIR={self.other}/.git git commit -m x",
            f"bash -c 'cd {self.other} && git commit -m x'",
            "cd && git commit -m x",
            f"cd {self.other} && timeout 30 git commit -m x",
        ):
            with self.subTest(command=command):
                self.assertEqual(self.hook(command), 2)

    def test_blocks_commit_text_it_cannot_tie_to_a_repo(self) -> None:
        self.assertEqual(self.hook('git log --grep commit && echo "git commit"'), 2)
        self.assertIn(guard_secrets.UNRESOLVED, self.stderr)

    def test_blocks_a_commit_inside_command_substitution(self) -> None:
        clean = self.make_repo()
        for command in (
            'echo "$(git commit -m x)"',
            f'git -C {clean} commit -m x && echo "$(git -C {self.other} commit -m y)"',
            f"git -C {clean} commit -m x && echo `git -C {self.other} commit -m y`",
        ):
            with self.subTest(command=command):
                self.assertEqual(self.hook(command), 2)
                self.assertIn(guard_secrets.UNRESOLVED, self.stderr)

    def test_a_separator_at_the_end_of_a_line_splits_commands(self) -> None:
        clean = self.make_repo()

        self.assertEqual(self.hook(f"cd {self.other} &&\ngit commit -m x"), 2)
        self.assertIn(guard_secrets.REASON, self.stderr)
        self.assertEqual(self.hook(f"cd {clean};\ngit add -A &&\ngit commit -m x"), 0)

    def test_follows_cd_after_a_shell_keyword_or_brace(self) -> None:
        for command in (
            f"if true; then cd {self.other}; git commit -m x; fi",
            f"{{ cd {self.other}; git commit -m x; }}",
        ):
            with self.subTest(command=command):
                self.assertEqual(self.hook(command), 2)
                self.assertIn(guard_secrets.REASON, self.stderr)


@unittest.skipIf(shutil.which("gitleaks") is None, "gitleaks is not installed")
class UntrackedScanTest(RepoTestCase):
    def test_scans_all_untracked_files_in_one_run(self) -> None:
        for index in range(50):
            (self.root / f"notes_{index}.txt").write_text("hello\n")
        (self.root / "nested" / "dir").mkdir(parents=True)
        (self.root / "nested" / "dir" / "config.py").write_text(FAKE_KEY)

        with mock.patch.object(guard_secrets, "gitleaks", wraps=guard_secrets.gitleaks) as runs:
            self.assertEqual(self.hook("git add -A && git commit -m x"), 2)
        self.assertLessEqual(runs.call_count, 3)


@unittest.skipIf(shutil.which("gitleaks") is None, "gitleaks is not installed")
class FailClosedTest(RepoTestCase):
    def test_a_timeout_blocks(self) -> None:
        timeout = subprocess.TimeoutExpired(["gitleaks"], 1)
        with mock.patch("subprocess.run", side_effect=timeout):
            self.assertEqual(self.hook("git commit -m x"), 2)

    def test_an_unexpected_error_blocks(self) -> None:
        with mock.patch.object(guard_secrets, "untracked_files", side_effect=OSError("disk")):
            self.assertEqual(self.hook("git commit -m x"), 2)

    def test_an_unreadable_payload_blocks(self) -> None:
        with mock.patch("sys.stdin", io.StringIO("not json")), mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(guard_secrets.main(), 2)


@unittest.skipIf(shutil.which("gitleaks") is None, "gitleaks is not installed")
class AllowlistTest(RepoTestCase):
    def test_a_token_next_to_a_sentry_dsn_is_caught(self) -> None:
        (self.root / "settings.py").write_text(f'SENTRY_DSN = "{DSN}"; api_key = "{SAMPLE_VALUE}"\n')

        self.assertEqual(self.hook("git add -A && git commit -m x"), 2)

    def test_a_token_next_to_a_posthog_key_is_caught(self) -> None:
        (self.root / "settings.py").write_text(
            f'POSTHOG = "phc_BAXNEoKmPnRj5DU5ETj3mEo4CsWi7ZJYLNW9QSZtVdmo"; api_key = "{SAMPLE_VALUE}"\n'
        )

        self.assertEqual(self.hook("git add -A && git commit -m x"), 2)

    def test_public_client_keys_alone_pass(self) -> None:
        (self.root / "settings.py").write_text(
            f'SENTRY_DSN = "{DSN}"\nPOSTHOG_PROJECT_TOKEN = phc_BAXNEoKmPnRj5DU5ETj3mEo4CsWi7ZJYLNW9QSZtVdmo;\n'
        )

        self.assertEqual(self.hook("git add -A && git commit -m x"), 0)


class InstallHintTest(unittest.TestCase):
    def test_macos_uses_brew(self) -> None:
        self.assertIn("brew install gitleaks", guard_secrets.install_hint("Darwin", "arm64"))

    def test_linux_verifies_the_pinned_tarball(self) -> None:
        hint = guard_secrets.install_hint("Linux", "aarch64")

        self.assertIn(f"gitleaks_{guard_secrets.GITLEAKS_VERSION}_linux_arm64.tar.gz", hint)
        self.assertIn("sha256sum -c", hint)


if __name__ == "__main__":
    unittest.main()
