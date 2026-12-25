"""The Import health page: each source's last runs, failed validation and recent job errors."""

from collections.abc import Sequence
from datetime import datetime

import psycopg
import streamlit as st

from tag_pipeline import import_health
from tag_pipeline.admin import sources
from tag_pipeline.admin.settings import AdminSettings
from tag_pipeline.config import STORE_PRODUCT_CAP
from tag_pipeline.import_health import JobError, ProductCounts
from tag_pipeline.jobs import MAX_ATTEMPTS
from tag_pipeline.schema import ImportRuns, Sources

RUNS_SHOWN = 7
ERRORS_SHOWN = 5


def _time(at: datetime) -> str:
    return at.strftime("%Y-%m-%d %H:%M UTC")


def _percent(share: float) -> str:
    return f"{share:.1%}"


def _overall(latest: Sequence[ImportRuns]) -> None:
    failed = sum(import_health.failed_validation(run)[0] for run in latest)
    total = sum(run.seen + run.dropped for run in latest)
    overall, products, imported = st.columns(3)
    overall.metric(
        "Failed validation",
        _percent(failed / total) if total else "No runs yet",
        help="Products that can't be listed, across every source's last run",
        border=True,
    )
    products.metric("Products in last runs", f"{total:,}", border=True)
    imported.metric("Sources imported", len(latest), border=True)


def _runs_table(runs: Sequence[ImportRuns]) -> None:
    rows = []
    for run in runs:
        failed, share = import_health.failed_validation(run)
        rows.append(
            {
                "Finished": _time(run.finished_at),
                "Took": f"{(run.finished_at - run.started_at).total_seconds():.0f} s",
                "In feed": run.seen + run.dropped,
                "New": run.inserted,
                "Changed": run.changed,
                "Failed validation": failed,
                "Failed %": _percent(share),
                "Unavailable": run.unavailable,
            }
        )
    st.dataframe(rows, hide_index=True, width="stretch")


def _error(job: JobError) -> None:
    state = f"retrying, attempt {job.attempts} of {MAX_ATTEMPTS}" if job.status != "failed" else "failed"
    st.markdown(f":red-badge[{state}] queued {_time(job.created_at)} · `{job.summary}`")
    with st.expander("Full error"):
        st.code(job.error, language=None)


def _product_counts(counts: ProductCounts) -> None:
    shown, hidden, labeled = st.columns(3)
    shown.metric("Shown", f"{counts.shown:,}", help=f"At most {STORE_PRODUCT_CAP:,} per store, plus tagged products")
    hidden.metric("Hidden", f"{counts.hidden:,}", help="Over the store cap, or failing validation")
    labeled.metric("Labeled", f"{counts.labeled:,}", help="Shown products that have labels")


def _source(
    source: Sources, runs: Sequence[ImportRuns], errors: Sequence[JobError], counts: ProductCounts | None
) -> None:
    with st.container(border=True):
        status = ":orange-badge[Paused]" if source.status == "paused" else ":green-badge[Active]"
        st.markdown(f"**{source.name}** {status}")
        if not runs:
            st.caption(f"{source.domain} · no import run yet")
        else:
            last = runs[0]
            st.caption(f"{source.domain} · last run finished {_time(last.finished_at)}")
            failed, share = import_health.failed_validation(last)
            feed, new, changed, invalid, unavailable = st.columns(5)
            feed.metric("In feed", last.seen + last.dropped)
            new.metric("New", last.inserted)
            changed.metric("Changed", last.changed)
            invalid.metric("Failed validation", f"{failed} · {_percent(share)}")
            unavailable.metric("Now unavailable", last.unavailable)
            with st.expander(f"Last {len(runs)} runs" if len(runs) > 1 else "Last run"):
                _runs_table(runs)
        if counts is not None:
            _product_counts(counts)
        if errors:
            st.markdown("**Recent job errors**")
            for job in errors:
                _error(job)


def render() -> None:
    """Draw the Import health page."""
    st.title("Import health")
    with psycopg.connect(AdminSettings.from_env().database_url, autocommit=True) as conn:
        rows = sources.list_sources(conn)
        runs = import_health.recent_runs(conn, RUNS_SHOWN)
        errors = import_health.recent_errors(conn, ERRORS_SHOWN)
        counts = import_health.product_counts(conn)
    if not rows:
        st.info("No sources yet. Add one on the Sources page.")
        return
    _overall([source_runs[0] for source_runs in runs.values()])
    for source in rows:
        _source(source, runs.get(source.id, []), errors.get(source.id, []), counts.get(source.id))
