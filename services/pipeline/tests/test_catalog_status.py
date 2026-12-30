import json
import subprocess
import sys
from datetime import UTC, datetime
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path
from types import ModuleType
from typing import Any

import pytest

SCRIPT = Path(__file__).resolve().parents[3] / "scripts" / "catalog-status"


def _load() -> ModuleType:
    loader = SourceFileLoader("catalog_status", str(SCRIPT))
    spec = spec_from_loader(loader.name, loader)
    assert spec is not None
    module = module_from_spec(spec)
    sys.modules[loader.name] = module
    loader.exec_module(module)
    return module


status: Any = _load()
DEPLOYMENT = "e0241492-1f78-4f7c-aaa0-26ce56f0cd8a"


def _job(job: str, attempt: int, event: str) -> str:
    return f"2026-12-30 03:07:50,841 INFO tag_pipeline.worker: job {job} (import_source) attempt {attempt} {event}"


def _importing(domain: str) -> str:
    return f"2026-12-30 03:08:00,000 INFO tag_pipeline.importer: importing {domain} (01a3)"


def _states(lines: list[str]) -> dict[str, tuple[str, str]]:
    return {domain: (latest.state, latest.detail) for domain, latest in status.read_imports(lines).items()}


def test_follows_imports_one_at_a_time() -> None:
    lines = [
        _job("a", 1, "started"),
        '2026-12-30 03:07:50,841 INFO httpx: HTTP Request: GET https://www.good.com/meta.json "HTTP/1.1 200 OK"',
        "2026-12-30 03:07:52,311 INFO tag_pipeline.importer: imported Good (Co) (01a2): 224 read, 0 dropped",
        _job("b", 1, "started"),
        _importing("gone.com"),
        _job("b", 1, "failed"),
        "httpx.HTTPStatusError: Client error '404 Not Found' for url 'https://gone.com/products.json'",
        "tag_pipeline.jobs.PermanentJobError: https://gone.com/products.json answered 404",
        _job("c", 1, "started"),
        _importing("now.com"),
    ]

    assert _states(lines) == {
        "good.com": ("imported", "224 products read"),
        "gone.com": ("failed", "https://gone.com/products.json answered 404"),
        "now.com": ("importing", ""),
    }


def test_a_retry_keeps_its_store_and_fails_after_the_last_attempt() -> None:
    first = [
        _job("a", 1, "started"),
        _importing("slow.com"),
        _job("a", 1, "failed"),
        "httpx.ReadTimeout: The read operation timed out",
    ]

    assert _states(first) == {"slow.com": ("retrying", "The read operation timed out")}
    assert _states([*first, _job("a", 5, "started"), _job("a", 5, "failed")]) == {"slow.com": ("failed", "attempt 5")}


def test_a_failure_never_lands_on_another_store() -> None:
    lines = [
        _job("a", 1, "started"),
        _importing("good.com"),
        "2026-12-30 03:08:01,000 INFO tag_pipeline.importer: imported Good (01a3): 2 read",
        _job("b", 1, "started"),
        _job("b", 1, "failed"),
    ]

    assert _states(lines) == {
        "good.com": ("imported", "2 products read"),
        "unknown store (job b)": ("retrying", "attempt 1"),
    }


def test_the_report_puts_problems_first_and_names_missing_brands() -> None:
    imports = {"good.com": status.Import("imported", "2026-12-30 03:07", "2 products read")}
    bulk_adds = status.read_bulk_adds(
        ["x INFO y: bulk add: locked.com: Locked (password or 401)", "x INFO y: bulk add: queued.com: Added"]
    )

    lines = status.report(imports, bulk_adds, ["good.com", "queued.com", "locked.com", "missing.com"]).splitlines()

    assert [line[:10].strip() for line in lines[:4]] == ["not seen", "not added", "waiting", "imported"]
    assert "Locked (password or 401)" in lines[1]
    assert lines[-1] == "4 stores: 1 not seen, 1 not added, 1 waiting, 1 imported (times in UTC)"


def test_reads_every_deployment_that_ran_in_the_period() -> None:
    listed = [
        {"id": "new", "status": "SUCCESS", "createdAt": "2026-12-30T03:40:50.1Z"},
        {"id": "skipped", "status": "SKIPPED", "createdAt": "2026-12-30T02:00:00.1Z"},
        {"id": "running", "status": "REMOVED", "createdAt": "2026-12-29T05:44:51.1Z"},
        {"id": "old", "status": "REMOVED", "createdAt": "2026-12-28T05:44:51.1Z"},
    ]

    assert status.deployments_since(listed, datetime(2026, 12, 30, 1, tzinfo=UTC)) == ["running", "new"]


def test_runs_only_read_commands_and_compares_a_pasted_list(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    commands: list[list[str]] = []

    def run(command: list[str], **options: object) -> subprocess.CompletedProcess[str]:
        assert "shell" not in options
        commands.append(command)
        answer: object = {"timestamp": "2026-12-30T03:08:00Z", "message": _importing("good.com")}
        if command[1] == "deployment":
            answer = [{"id": DEPLOYMENT, "status": "SUCCESS", "createdAt": "2026-01-01T00:00:00Z"}]
        return subprocess.CompletedProcess(command, 0, json.dumps(answer), "")

    monkeypatch.setattr(subprocess, "run", run)
    pasted = tmp_path / "brands.txt"
    pasted.write_text("https://www.good.com/\n\nmissing.com\n--service=api; echo pasted\n")

    assert status.main(["--domains", str(pasted), "--since", "7d"]) == 0

    assert {tuple(command[:3]) for command in commands} == {
        ("railway", "deployment", "list"),
        ("railway", "logs", DEPLOYMENT),
    }
    assert not any("pasted" in arg or "missing.com" in arg for command in commands for arg in command)
    out = capsys.readouterr().out
    assert "importing  good.com" in out
    assert "not seen   missing.com" in out


@pytest.mark.parametrize("args", [("up",), ("deployment", "redeploy"), ("variables",), ("--help", "logs"), ()])
def test_refuses_every_other_command(monkeypatch: pytest.MonkeyPatch, args: tuple[str, ...]) -> None:
    def run(*_: object, **__: object) -> None:
        raise AssertionError("ran a command")

    monkeypatch.setattr(subprocess, "run", run)

    with pytest.raises(status.RailwayError, match="refusing"):
        status.railway(*args)


def test_refuses_an_odd_deployment_id_and_period(monkeypatch: pytest.MonkeyPatch) -> None:
    listed = json.dumps([{"id": "--build", "status": "SUCCESS", "createdAt": "2026-01-01T00:00:00Z"}])
    monkeypatch.setattr(status, "railway", lambda *args: listed)

    with pytest.raises(status.RailwayError, match="unexpected deployment id"):
        status.logs("admin", datetime(2026, 12, 30, tzinfo=UTC), "x")
    with pytest.raises(SystemExit):
        status.main(["--since", "1h --service api"])


def test_says_when_the_logs_cannot_be_read(monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]) -> None:
    def railway(*args: str) -> str:
        raise status.RailwayError("not signed in")

    monkeypatch.setattr(status, "railway", railway)

    assert status.main([]) == 1
    assert "not signed in" in capsys.readouterr().err
