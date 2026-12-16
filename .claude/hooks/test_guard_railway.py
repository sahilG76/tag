"""Tests for the Railway write guard hook.

Run with ``python3 -m unittest discover -s .claude/hooks``. Every command here
is a string the hook parses; none of them runs Railway.
"""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import guard_railway

HOOK = Path(__file__).with_name("guard_railway.py")

READS = [
    "railway logs",
    "railway logs --deployment abc -n 200",
    "railway status",
    "railway status --json",
    "railway list",
    "railway whoami",
    "railway variables",
    "railway variables --kv",
    "railway variables -s api -e pr-12 --json",
    "railway variable list",
    "railway config plan",
    "railway deployment list",
    "railway environment list",
    "railway link",
    "railway --help",
    "railway volume delete --help",
    "railway help",
    "railway --version",
    "railway",
    "railway -e production logs",
    "railway --environment=production status",
    "railway logs 2>&1 | tail -n 50",
    "cd services/api && railway logs",
    "FOO=1 BAR=2 railway status",
    "npx railway logs",
    "npx -y @railway/cli logs",
    "pnpm exec railway status",
    "/opt/homebrew/bin/railway logs",
    "./node_modules/.bin/railway whoami",
    "env RAILWAY_TOKEN=x railway logs",
    "bash -c 'railway logs'",
    "railway logs > out.txt",
]

WRITES = [
    "railway volume delete --volume 1234",
    "railway volume add",
    "railway volume update --volume 1234 --name db",
    "railway volume detach",
    "railway volume attach",
    "railway variables --set KEY=value",
    "railway variables --set=KEY=value",
    "railway variables --remove KEY",
    "railway variable set KEY=value",
    "railway variable delete KEY",
    "railway redeploy",
    "railway up",
    "railway down",
    "railway config apply",
    "railway service",
    "railway domain",
    "railway environment",
    "railway environment new pr-99",
    "railway environment delete pr-99",
    "railway deployment redeploy",
    "railway run node script.js",
    "railway connect",
    "railway --unknown-flag logs",
    "git status && railway volume delete --volume 1234",
    "railway logs; railway up",
    "railway logs | railway up",
    "ls || railway down",
    "cd /tmp && railway volume delete --volume 1234",
    "RAILWAY_ENVIRONMENT=pr-1 railway volume delete --volume 1234",
    "npx railway up",
    "npx -y @railway/cli@latest volume delete --volume 1234",
    "pnpm dlx @railway/cli up",
    "/usr/local/bin/railway volume delete --volume 1234",
    "~/.railway/bin/railway up",
    "sudo railway up",
    "bash -c 'railway volume delete --volume 1234'",
    'sh -lc "cd x && railway up"',
    'eval "railway up"',
    "echo $(railway up)",
    'echo "$(railway volume delete --volume 1234)"',
    "echo `railway up`",
    "(cd services/api; railway up)",
    "xargs railway volume delete --volume",
    "timeout 30 railway up",
    "bash <<EOF\nrailway up\nEOF",
    "python3 - <<'EOF'\nrailway up\nEOF",
    "cat > notes.md <<'EOF'\nrailway logs\nEOF\nrailway up",
    "railway up 'unterminated",
]

UNRELATED = [
    "git status",
    "grep -rn railway docs",
    "rg railway .",
    "echo railway up",
    "git commit -m 'railway volume delete guard'",
    "cat docs/railway.md",
    "ls services/railway-config",
    "cat <<EOF\nrailway up\nEOF",
    "cat <<-EOF\n\trailway up\n\tEOF",
    "cat > pr.md <<'EOF'\n- `railway volume delete` is denied\nEOF\ngh pr create --body-file pr.md",
    "git commit -m \"$(cat <<'EOF'\nBlock railway up in workers\nEOF\n)\"",
]


class ClassifyTest(unittest.TestCase):
    def test_read_only_commands(self) -> None:
        for command in READS:
            with self.subTest(command=command):
                self.assertEqual(guard_railway.classify(command), "read")

    def test_write_commands(self) -> None:
        for command in WRITES:
            with self.subTest(command=command):
                self.assertEqual(guard_railway.classify(command), "write")

    def test_commands_without_railway(self) -> None:
        for command in UNRELATED:
            with self.subTest(command=command):
                self.assertEqual(guard_railway.classify(command), "none")


class CheckoutTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory()
        root = Path(cls.tmp.name)
        cls.main = root / "main"
        cls.worker = root / "workspaces" / "sah-1-thing"
        cls.outside = root / "outside"
        cls.outside.mkdir()
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.com"]
        subprocess.run([*git, "init", "-q", "-b", "main", str(cls.main)], check=True)
        subprocess.run([*git, "-C", str(cls.main), "commit", "-q", "--allow-empty", "-m", "x"], check=True)
        subprocess.run(
            [*git, "-C", str(cls.main), "worktree", "add", "-q", "-b", "w", str(cls.worker)],
            check=True,
        )
        (cls.main / "services").mkdir()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def run_hook(self, command: str, cwd: Path) -> dict | None:
        payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": str(cwd)}
        result = subprocess.run(
            [sys.executable, str(HOOK)],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            check=True,
        )
        return json.loads(result.stdout) if result.stdout.strip() else None

    def test_main_checkout_detection(self) -> None:
        self.assertTrue(guard_railway.in_main_checkout(str(self.main)))
        self.assertTrue(guard_railway.in_main_checkout(str(self.main / "services")))
        self.assertFalse(guard_railway.in_main_checkout(str(self.worker)))
        self.assertFalse(guard_railway.in_main_checkout(str(self.outside)))

    def test_worker_write_is_denied(self) -> None:
        output = self.run_hook("railway volume delete --volume 1234", self.worker)
        assert output is not None
        decision = output["hookSpecificOutput"]
        self.assertEqual(decision["hookEventName"], "PreToolUse")
        self.assertEqual(decision["permissionDecision"], "deny")
        self.assertIn("orca orchestration ask", decision["permissionDecisionReason"])

    def test_write_outside_any_checkout_is_denied(self) -> None:
        output = self.run_hook("railway up", self.outside)
        assert output is not None
        self.assertEqual(output["hookSpecificOutput"]["permissionDecision"], "deny")

    def test_orchestrator_write_asks(self) -> None:
        for cwd in (self.main, self.main / "services"):
            with self.subTest(cwd=cwd):
                output = self.run_hook("railway volume delete --volume 1234", cwd)
                assert output is not None
                self.assertEqual(output["hookSpecificOutput"]["permissionDecision"], "ask")

    def test_reads_pass_in_both(self) -> None:
        for cwd in (self.main, self.worker):
            with self.subTest(cwd=cwd):
                self.assertIsNone(self.run_hook("railway logs", cwd))

    def test_unrelated_commands_pass(self) -> None:
        self.assertIsNone(self.run_hook("git status", self.worker))


if __name__ == "__main__":
    unittest.main()
