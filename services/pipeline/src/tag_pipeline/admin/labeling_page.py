"""The Labeling page: products labeled and cost per month, what is waiting, and why it stopped."""

from collections.abc import Sequence
from datetime import UTC

import psycopg
import streamlit as st

from tag_pipeline import labeling, labeling_health
from tag_pipeline.admin.settings import AdminSettings
from tag_pipeline.labeling_health import Backlog, Month, Stop

MONTHS_SHOWN = 12


def _stop(stop: Stop) -> None:
    at = stop.at.astimezone(UTC)
    st.error(f"Stopped {at:%Y-%m-%d %H:%M} UTC. Tries again on the next nightly run. Reason: {stop.reason}")


def _summary(month: Month, backlog: Backlog) -> None:
    labeled, cost, waiting, in_progress = st.columns(4)
    labeled.metric("Labeled this month", f"{month.labeled:,}", border=True)
    cost.metric("Cost this month", f"${month.cost_usd:.2f}", help="What Anthropic charged", border=True)
    waiting.metric("Waiting", f"{backlog.waiting:,}", help="Shown products that still need labels", border=True)
    in_progress.metric("In progress", f"{backlog.in_progress:,}", help="In the batch at Anthropic now", border=True)
    if backlog.older_version:
        st.caption(
            f"{backlog.older_version:,} products keep labels from an older version. "
            f"They are labeled again only when {labeling.RELABEL_SETTING} is set to {labeling.LABEL_VERSION}."
        )


def _months_table(months: Sequence[Month]) -> None:
    st.dataframe(
        [
            {"Month": f"{month.month:%Y-%m}", "Labeled": month.labeled, "Cost": f"${month.cost_usd:.2f}"}
            for month in months
        ],
        hide_index=True,
        width="stretch",
    )


def render() -> None:
    """Draw the Labeling page."""
    st.title("Labeling")
    with psycopg.connect(AdminSettings.from_env().database_url, autocommit=True) as conn:
        months = labeling_health.months(conn, MONTHS_SHOWN)
        backlog = labeling_health.backlog(conn)
        stop = labeling_health.current_stop(conn)
    if stop is not None:
        _stop(stop)
    _summary(months[0], backlog)
    _months_table(months)
