"""Tests for ``commit_emails.py``, the CI check on commit addresses.

Run with ``python3 -m unittest discover -s .claude/hooks -v``.
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CHECK = Path(__file__).with_name("commit_emails.py")
ALLOWED = "41550166+sahilG76@users.noreply.github.com"
GITHUB = "noreply@github.com"
OTHER = "someone@example.com"


class CommitEmailsTests(unittest.TestCase):
    """Verify which commits the check accepts."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)
        self.git("init", "-q", "-b", "main")
        self.commit("old commit with another address", author=OTHER, committer=OTHER)
        self.git("switch", "-q", "-c", "feature")

    def git(self, *args: str, author: str = ALLOWED, committer: str = ALLOWED) -> str:
        env = {
            **os.environ,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": author,
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": committer,
        }
        result = subprocess.run(["git", *args], cwd=self.repo, env=env, capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def commit(self, message: str, author: str = ALLOWED, committer: str = ALLOWED) -> str:
        self.git("commit", "-q", "--allow-empty", "-m", message, author=author, committer=committer)
        return self.git("rev-parse", "--short", "HEAD")

    def check(self, *revisions: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(CHECK), *(revisions or ("feature", "--not", "main"))],
            cwd=self.repo,
            capture_output=True,
            text=True,
        )

    def assert_rejected(self, commit: str, role: str) -> None:
        result = self.check()
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 1, output)
        self.assertIn(commit, output)
        self.assertIn(role, output)
        self.assertNotIn(OTHER, output)

    def test_accepts_allowed_addresses_and_ignores_old_commits(self) -> None:
        self.commit("ours\n\nCo-Authored-By: Claude Code <noreply@anthropic.com>")
        self.commit("squashed on GitHub", committer=GITHUB)
        self.commit(f"ours\n\nCo-authored-by: Sahil <{ALLOWED}>\nReported-by: Ben")
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("3 commits", result.stdout)

    def test_rejects_another_author(self) -> None:
        self.assert_rejected(self.commit("x", author=OTHER), "author")

    def test_rejects_another_committer(self) -> None:
        self.assert_rejected(self.commit("x", committer=OTHER), "committer")

    def test_rejects_a_bad_commit_below_a_good_one(self) -> None:
        bad = self.commit("x", author=OTHER)
        self.commit("fine")
        self.assert_rejected(bad, "author")

    def test_rejects_other_addresses_in_trailers_anywhere_in_the_message(self) -> None:
        for message in (
            f"x\n\nCo-authored-by: Someone <{OTHER}>",
            f"x\n\nCO-AUTHORED-BY: {OTHER}",
            f"x\n\nCo-authored-by: Someone <{OTHER}>\n\nmore text",
            f"x\n\nSigned-off-by: Someone <{OTHER}>",
        ):
            with self.subTest(message):
                self.git("reset", "-q", "--hard", "main")
                self.assert_rejected(self.commit(message), "message")

    def test_bot_addresses_are_allowed_only_in_their_own_role(self) -> None:
        for author, committer, role in (
            (GITHUB, ALLOWED, "author"),
            ("noreply@anthropic.com", ALLOWED, "author"),
            (ALLOWED, "noreply@anthropic.com", "committer"),
        ):
            with self.subTest(author=author, committer=committer):
                self.git("reset", "-q", "--hard", "main")
                self.assert_rejected(self.commit("x", author=author, committer=committer), role)

    def merge_main(self, author: str, committer: str) -> str:
        self.commit("feature work")
        self.git("switch", "-q", "main")
        self.commit("newer main commit", author=OTHER)
        self.git("switch", "-q", "feature")
        self.git("merge", "-q", "--no-ff", "-m", "Merge main", "main", author=author, committer=committer)
        return self.git("rev-parse", "--short", "HEAD")

    def test_accepts_a_local_merge_and_ignores_the_commits_it_brings_from_main(self) -> None:
        self.merge_main(ALLOWED, ALLOWED)
        self.assertEqual(self.check().returncode, 0)

    def test_rejects_the_update_branch_button_with_the_account_address(self) -> None:
        self.assert_rejected(self.merge_main(OTHER, GITHUB), "author")

    def test_rejects_the_update_branch_button_with_any_address(self) -> None:
        self.assert_rejected(self.merge_main(ALLOWED, GITHUB), "Update branch")

    def test_fails_when_the_commits_cannot_be_read(self) -> None:
        self.assertNotEqual(self.check("no-such-commit").returncode, 0)


if __name__ == "__main__":
    unittest.main()
