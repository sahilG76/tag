"""Tests for the Antigravity PreToolUse guard adapter.

Run with ``python3 -m unittest discover -s .agents/hooks -v``.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ADAPTER = Path(__file__).with_name("agy_guard.py")
REPO_ROOT = Path(__file__).resolve().parents[2]
ALLOWED = "41550166+sahilG76@users.noreply.github.com"


def run_adapter(payload: object) -> tuple[int, dict]:
    """Run ``agy_guard.py`` with a JSON payload and return exit code and parsed output.

    Args:
        payload: JSON-serializable input payload.

    Returns:
        A ``(returncode, output_dict)`` tuple.
    """
    raw = payload if isinstance(payload, str) else json.dumps(payload)
    result = subprocess.run(
        [sys.executable, str(ADAPTER)],
        input=raw,
        capture_output=True,
        text=True,
    )
    return result.returncode, json.loads(result.stdout)


def make_payload(command: str, cwd: str) -> dict:
    """Build an Antigravity ``run_command`` ``PreToolUse`` payload.

    Args:
        command: Shell command line under test.
        cwd: Session working directory.

    Returns:
        A payload matching Antigravity's hook stdin contract.
    """
    return {
        "hookEventName": "PreToolUse",
        "cwd": cwd,
        "workspacePaths": [cwd],
        "toolCall": {
            "name": "run_command",
            "args": {
                "CommandLine": command,
            },
        },
    }


def init_main_and_worktree(base: Path) -> tuple[Path, Path]:
    """Create a temporary git repository with a main checkout and linked worktree.

    Args:
        base: Temporary directory to populate.

    Returns:
        A ``(main_checkout, linked_worktree)`` tuple.
    """
    main_dir = base / "main"
    wt_dir = base / "worker"
    main_dir.mkdir()
    subprocess.run(["git", "init", "-b", "main", str(main_dir)], check=True, capture_output=True)
    subprocess.run(["git", "-C", str(main_dir), "config", "user.email", ALLOWED], check=True)
    subprocess.run(["git", "-C", str(main_dir), "config", "user.name", "Test"], check=True)
    (main_dir / "README.md").write_text("hello\n")
    subprocess.run(["git", "-C", str(main_dir), "add", "README.md"], check=True)
    subprocess.run(["git", "-C", str(main_dir), "commit", "-m", "init"], check=True, capture_output=True)
    subprocess.run(
        ["git", "-C", str(main_dir), "worktree", "add", "-b", "feature", str(wt_dir)],
        check=True,
        capture_output=True,
    )
    return main_dir, wt_dir


class AgyGuardTests(unittest.TestCase):
    """Verify Antigravity adapter delegates to Claude guards accurately."""

    def test_allows_safe_command(self) -> None:
        code, output = run_adapter(make_payload("git status", str(REPO_ROOT)))
        self.assertEqual(code, 0)
        self.assertEqual(output["decision"], "allow")

    def test_allows_readonly_railway(self) -> None:
        code, output = run_adapter(make_payload("railway status --json", str(REPO_ROOT)))
        self.assertEqual(code, 0)
        self.assertEqual(output["decision"], "allow")

    def test_blocks_non_recap_commit_on_main(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main_dir, _ = init_main_and_worktree(Path(tmp))
            (main_dir / "README.md").write_text("changed\n")
            code, output = run_adapter(make_payload("git commit -am nope", str(main_dir)))
            self.assertEqual(code, 0)
            self.assertEqual(output["decision"], "deny")
            self.assertIn("main", output["reason"])

    def test_allows_recap_only_commit_on_main(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main_dir, _ = init_main_and_worktree(Path(tmp))
            recap = main_dir / "docs" / "session-recaps" / "2026-12-25-orchestrator.md"
            recap.parent.mkdir(parents=True)
            recap.write_text("# recap\n")
            code, output = run_adapter(make_payload("git commit -m 'docs: recap'", str(main_dir)))
            self.assertEqual(code, 0)
            self.assertEqual(output["decision"], "allow")

    def test_applies_the_commit_address_rules(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            _, wt_dir = init_main_and_worktree(Path(tmp))
            merge = f"gh pr merge 7 --squash --author-email {ALLOWED}"
            for command in (
                "gh pr merge 7 --squash",
                "gh pr update-branch 7",
                "git -c user.email=someone@example.com commit -m x",
            ):
                with self.subTest(command):
                    _, output = run_adapter(make_payload(command, str(wt_dir)))
                    self.assertEqual(output["decision"], "deny")
                    self.assertIn(ALLOWED, output["reason"])
            for command in (merge, f"{merge} --auto", "git commit -m x"):
                with self.subTest(command):
                    _, output = run_adapter(make_payload(command, str(wt_dir)))
                    self.assertEqual(output["decision"], "allow")

    def test_railway_write_asks_in_main_checkout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main_dir, _ = init_main_and_worktree(Path(tmp))
            code, output = run_adapter(make_payload("railway up", str(main_dir)))
            self.assertEqual(code, 0)
            self.assertEqual(output["decision"], "ask")
            self.assertIn("railway up", output["reason"])

    def test_railway_write_denies_in_linked_worktree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            _, wt_dir = init_main_and_worktree(Path(tmp))
            code, output = run_adapter(make_payload("railway up", str(wt_dir)))
            self.assertEqual(code, 0)
            self.assertEqual(output["decision"], "deny")
            self.assertIn("railway up", output["reason"])

    def test_malformed_input_fails_closed(self) -> None:
        code, output = run_adapter("{not json")
        self.assertEqual(code, 0)
        self.assertIn(output["decision"], {"deny", "ask"})

    def test_missing_command_line_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            _, wt_dir = init_main_and_worktree(Path(tmp))
            payload = {"cwd": str(wt_dir), "toolCall": {"name": "run_command", "args": {}}}
            code, output = run_adapter(payload)
            self.assertEqual(code, 0)
            self.assertEqual(output["decision"], "deny")


if __name__ == "__main__":
    unittest.main()
