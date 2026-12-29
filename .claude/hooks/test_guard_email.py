"""Tests for the commit address rules in ``guard_main.py``.

Run with ``python3 -m unittest discover -s .claude/hooks -v``.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

GUARD = Path(__file__).with_name("guard_main.py")
ALLOWED = "41550166+sahilG76@users.noreply.github.com"
OTHER = "someone@example.com"
MERGE = f"gh pr merge 7 --squash --author-email {ALLOWED}"

REFUSED_MERGES = [
    "gh pr merge 7",
    "gh pr merge 7 --squash",
    "gh pr merge 7 --squash --auto",
    "gh pr merge 7 --auto -sd",
    f"gh pr merge 7 --author-email {ALLOWED}",
    f"gh pr merge 7 --merge --author-email {ALLOWED}",
    f"gh pr merge 7 --rebase --author-email {ALLOWED}",
    f"gh pr merge 7 --squash=false --author-email {ALLOWED}",
    f"gh pr merge 7 --squash --author-email {OTHER}",
    f"gh pr merge 7 --squash --author-email={OTHER}",
    f"gh pr merge 7 -s -A {OTHER}",
    f"gh pr merge 7 -sA{OTHER}",
    f"{MERGE} --author-email {OTHER}",
    'gh pr merge 7 --squash --author-email "$EMAIL"',
    "gh  pr   merge 7 -s",
    "gh pr merge \\\n  7 --squash",
    "gh pr -R sahilG76/tag merge 7 --squash",
    "gh pr merge -R sahilG76/tag 7 --squash",
    "/opt/homebrew/bin/gh pr merge 7 --squash",
    '"gh" pr merge 7 --squash',
    "GH_TOKEN=x gh pr merge 7 --squash",
    "env GH_TOKEN=x gh pr merge 7 --squash",
    "git fetch && gh pr merge 7 --squash",
    "git fetch; gh pr merge 7 --squash",
    "git fetch\ngh pr merge 7 --squash",
    "(gh pr merge 7 --squash)",
    "if gh pr merge 7 --squash; then echo merged; fi",
    "for n in 7 8; do gh pr merge $n --squash; done",
    "result=$(gh pr merge 7 --squash)",
    'echo "$(gh pr merge 7 --squash)"',
    "bash -c 'gh pr merge 7 --squash'",
    "timeout 60 bash -lc 'gh pr merge 7 --squash'",
    "timeout 60 gh pr merge 7 --squash",
    "echo 7 | xargs gh pr merge --squash",
    "eval 'gh pr merge 7 --squash'",
    "bash <<'EOF'\ngh pr merge 7 --squash\nEOF",
    "echo 'gh pr merge 7 --squash' | bash",
    "python3 -c \"import subprocess; subprocess.run(['gh', 'pr', 'merge', '7', '--squash'])\"",
    "python3 - <<'EOF'\nimport os\nos.system('gh pr merge 7 --squash')\nEOF",
]

REFUSED_UPDATES = [
    "gh pr update-branch 7",
    "gh pr update-branch 7 --rebase",
    "gh pr -R sahilG76/tag update-branch 7",
    "gh pr revert 7",
    "gh api -X PUT repos/sahilG76/tag/pulls/7/merge",
    "gh api -XPUT repos/sahilG76/tag/pulls/7/merge -f merge_method=squash",
    "gh api --method=PUT /repos/{owner}/{repo}/pulls/7/merge",
    "gh api repos/sahilG76/tag/pulls/7/merge --method put",
    "gh api -X PUT repos/sahilG76/tag/pulls/7/update-branch",
    "gh api repos/sahilG76/tag/merges -f base=feature -f head=main",
    "gh api repos/sahilG76/tag/merge-upstream -f branch=main",
    "gh api -X PUT repos/sahilG76/tag/contents/README.md --input body.json",
    "gh api repos/sahilG76/tag/git/commits --input body.json",
    "gh api graphql -f query='mutation { mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }'",
    "gh api graphql -f query='mutation { enablePullRequestAutoMerge(input: {}) { clientMutationId } }'",
    "gh api graphql --raw-field query='mutation { updatePullRequestBranch(input: {}) { clientMutationId } }'",
    "gh api graphql -F query='mutation { createCommitOnBranch(input: {}) { clientMutationId } }'",
    "curl -X PUT https://api.github.com/repos/sahilG76/tag/pulls/7/merge",
    "curl https://api.github.com/graphql -d '{\"query\": \"mutation { mergeBranch(input: {}) { id } }\"}'",
]

REFUSED_IDENTITIES = [
    f"git commit -m x --author 'Someone <{OTHER}>'",
    f"git commit -m x --author='Someone <{OTHER}>'",
    f"git commit -m x --auth='Someone <{OTHER}>'",
    f"git commit --amend --no-edit --author='Someone <{OTHER}>'",
    "git commit -m x --author=Someone",
    f"git -c user.email={OTHER} commit -m x",
    f"git -c User.Email={OTHER} commit -m x",
    f"git -c author.email={OTHER} commit -m x",
    f"git -c committer.email={OTHER} commit -m x",
    f"git -c core.pager=cat -c user.email={OTHER} merge origin/main",
    "git --config-env=user.email=EMAIL commit -m x",
    "git --config-env user.email=EMAIL commit -m x",
    f"GIT_AUTHOR_EMAIL={OTHER} git commit -m x",
    f"GIT_COMMITTER_EMAIL={OTHER} git commit -m x",
    f"env GIT_AUTHOR_EMAIL='{OTHER}' git commit -m x",
    f"export GIT_AUTHOR_EMAIL={OTHER}",
    f"export GIT_COMMITTER_EMAIL={OTHER} && git commit -m x",
    'GIT_AUTHOR_EMAIL="$EMAIL" git commit -m x',
    f"GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.email GIT_CONFIG_VALUE_0={OTHER} git commit -m x",
    f"git config user.email {OTHER}",
    f"git config --global user.email '{OTHER}'",
    f"git config set user.email {OTHER}",
    f"git config --replace-all user.email {OTHER}",
    f"git config author.email {OTHER}",
    f"git -C ../tag config user.email {OTHER}",
    "git config --unset user.email",
    "git config unset user.email",
    f"git rebase main --exec \"git commit --amend --no-edit --author='Someone <{OTHER}>'\"",
    f"git filter-branch --env-filter 'export GIT_AUTHOR_EMAIL={OTHER}' HEAD",
    f"sh -c 'git config user.email {OTHER}'",
    f"python3 -c \"import os; os.environ['GIT_AUTHOR_EMAIL'] = '{OTHER}'\"",
]

ALLOWED_COMMANDS = [
    MERGE,
    f"{MERGE} --auto",
    f"{MERGE} --auto --delete-branch",
    f"gh pr merge 7 -s -d -A {ALLOWED}",
    f"gh pr merge 7 -sd --author-email='{ALLOWED}'",
    f"gh pr merge -R sahilG76/tag --author-email {ALLOWED} --squash 7",
    f"for n in 7 8; do gh pr merge $n --squash --author-email {ALLOWED}; done",
    f"bash -c '{MERGE}'",
    f"python3 - <<'EOF'\nimport os\nos.system('{MERGE}')\nEOF",
    "gh pr merge --help",
    "gh pr merge 7 --disable-auto",
    "gh pr view 7 --json mergeCommit",
    "gh pr checks 7",
    "gh pr create --title 'Guard merges' --body 'Refuses gh pr merge 7 and gh pr update-branch 7'",
    "gh api repos/sahilG76/tag/pulls/7/merge",
    "gh api repos/sahilG76/tag/contents/README.md",
    "gh api repos/sahilG76/tag/issues/7/comments -f body='see pulls/7/merge'",
    "gh api graphql -f query='{ viewer { login } }'",
    "curl https://api.github.com/repos/sahilG76/tag/pulls/7/merge",
    "git commit -m 'SAH-1: Normal commit'",
    "git commit -am 'Refuse gh pr merge without --author-email'",
    "git commit --amend --no-edit",
    f"git commit -m x --author='Sahil <{ALLOWED}>'",
    f"git -c user.email={ALLOWED} commit -m x",
    f"GIT_AUTHOR_EMAIL={ALLOWED} git commit -m x",
    f"git config user.email {ALLOWED}",
    "git commit -m \"$(cat <<'EOF'\nIt's a guard for gh pr merge\n\n"
    "Co-Authored-By: Claude Code <noreply@anthropic.com>\nEOF\n)\"",
    "git config user.email",
    "git config --get user.email",
    "git config get user.email",
    'test "$(git config user.email)" = x',
    "git log --author=Someone",
    f"git log --author={OTHER}",
    "git -c core.pager=cat log",
    "git fetch origin && git merge origin/main",
    "git push -u origin feature",
    "grep -rn 'gh pr merge' docs",
    "rg GIT_AUTHOR_EMAIL=x",
    "echo gh pr merge 7",
    "cat > notes.md <<'EOF'\ngh pr merge 7\nEOF",
    "orca orchestration send --body 'do not use gh pr merge 7 --squash'",
    "git status # gh pr merge 7",
    "pnpm lint",
]


def init_repo(path: Path, email: str = ALLOWED, branch: str = "feature") -> Path:
    """Create a git repository with one commit.

    Args:
        path: Directory to create.
        email: Address set as the repository's ``user.email``.
        branch: Branch to check out.

    Returns:
        The repository directory.
    """
    path.mkdir()
    for args in (
        ["init", "-q", "-b", branch],
        ["config", "user.email", email],
        ["config", "user.name", "Test"],
        ["commit", "-q", "--allow-empty", "-m", "init"],
    ):
        subprocess.run(["git", "-C", str(path), *args], check=True, capture_output=True)
    return path


def run_guard(command: str, cwd: Path) -> subprocess.CompletedProcess[str]:
    """Run ``guard_main.py`` the way Claude Code does.

    Args:
        command: Shell command under test.
        cwd: Session working directory.

    Returns:
        The completed hook process.
    """
    return subprocess.run(
        [sys.executable, str(GUARD)],
        input=json.dumps({"cwd": str(cwd), "tool_input": {"command": command}}),
        capture_output=True,
        text=True,
        env={**os.environ, "GIT_CONFIG_GLOBAL": os.devnull},
    )


class GuardEmailTests(unittest.TestCase):
    """Verify which commands the guard refuses and which it lets through."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.base = Path(cls.tmp.name)
        cls.repo = init_repo(cls.base / "repo")
        cls.misconfigured = init_repo(cls.base / "misconfigured", email=OTHER)

    def assert_refused(self, command: str, expected: str, cwd: Path | None = None) -> None:
        result = run_guard(command, cwd or self.repo)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn(expected, result.stderr)
        self.assertNotIn(OTHER, result.stderr)

    def assert_allowed(self, command: str, cwd: Path | None = None) -> None:
        result = run_guard(command, cwd or self.repo)
        self.assertEqual((result.returncode, result.stderr), (0, ""))

    def test_refuses_merges_with_the_right_command(self) -> None:
        for command in REFUSED_MERGES:
            with self.subTest(command):
                self.assert_refused(command, f"--squash --author-email {ALLOWED}")

    def test_refuses_commits_github_would_write(self) -> None:
        for command in REFUSED_UPDATES:
            with self.subTest(command):
                self.assert_refused(command, "git merge origin/main")

    def test_refuses_another_identity(self) -> None:
        for command in REFUSED_IDENTITIES:
            with self.subTest(command):
                self.assert_refused(command, f"git config user.email {ALLOWED}")

    def test_allows_everything_else(self) -> None:
        for command in ALLOWED_COMMANDS:
            with self.subTest(command):
                self.assert_allowed(command)

    def test_refuses_commits_when_git_is_set_up_with_another_address(self) -> None:
        for command in (
            "git commit -m x",
            "git merge origin/main",
            "git cherry-pick abc",
            f"git -C {self.misconfigured} commit -m x",
        ):
            with self.subTest(command):
                cwd = self.repo if "-C" in command else self.misconfigured
                self.assert_refused(command, f"git config user.email {ALLOWED}", cwd)

    def test_refuses_commits_that_skip_the_configured_address(self) -> None:
        config = self.base / "other.gitconfig"
        config.write_text(f"[author]\n\temail = {OTHER}\n")
        self.assert_refused(f"GIT_CONFIG_GLOBAL={config} git commit -m x", "git config user.email")
        self.assert_refused(f"git -c include.path={config} commit -m x", "git config user.email")

    def test_an_allowed_override_fixes_another_configured_address(self) -> None:
        self.assert_allowed(f"git -c user.email={ALLOWED} commit -m x", self.misconfigured)
        self.assert_allowed(f"git config user.email {ALLOWED}", self.misconfigured)
        self.assert_allowed("git log", self.misconfigured)

    def test_recap_commits_on_main_still_work(self) -> None:
        main = init_repo(self.base / "main", branch="main")
        recap = main / "docs" / "session-recaps" / "recap.md"
        recap.parent.mkdir(parents=True)
        recap.write_text("# recap\n")
        self.assert_allowed("git add docs && git commit -m 'docs: orchestrator recap' && git push", main)
        (main / "code.py").write_text("")
        self.assertEqual(run_guard("git commit -am x", main).returncode, 2)


if __name__ == "__main__":
    unittest.main()
