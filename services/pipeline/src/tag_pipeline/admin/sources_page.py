"""The Sources page: add a brand or many at once, pause or hide it, keep its permission note, and queue an import."""

from collections.abc import Iterator
from contextlib import contextmanager
from datetime import datetime
from typing import Literal
from uuid import UUID

import psycopg
import streamlit as st
from psycopg import Connection
from pydantic import ValidationError
from streamlit.delta_generator import DeltaGenerator

from tag_pipeline import import_health, shopify
from tag_pipeline.admin import bulk_add, sources
from tag_pipeline.admin.settings import AdminSettings
from tag_pipeline.production import is_production
from tag_pipeline.schema import Sources

KIND_LABELS = {"shopify": "Shopify", "affiliate": "Affiliate feed"}
ADD_FIELDS = ("add_name", "add_domain", "add_feed_url", "add_note")
GONE = "That source no longer exists. The list is now up to date."


@contextmanager
def _connect() -> Iterator[Connection]:
    with psycopg.connect(AdminSettings.from_env().database_url, autocommit=True) as conn:
        yield conn


def _validation_message(error: ValidationError) -> str:
    return "; ".join(str(e["msg"]).removeprefix("Value error, ") for e in error.errors())


def _add() -> None:
    state = st.session_state
    try:
        new = sources.NewSource(
            kind=state["add_kind"],
            name=state["add_name"],
            domain=state["add_domain"],
            feed_url=state["add_feed_url"],
            permission_note=state["add_note"],
        )
    except ValidationError as error:
        state["add_error"] = _validation_message(error)
        return
    try:
        with _connect() as conn:
            added = sources.add_source(conn, new)
    except sources.SourceExistsError:
        state["add_error"] = f"{new.domain} is already a source"
        return
    state.pop("add_error", None)
    for field in ADD_FIELDS:
        state[field] = ""
    st.toast(f"Added {added.name}")


def _set_status(source_id: UUID, status: Literal["active", "paused"]) -> None:
    try:
        with _connect() as conn:
            sources.set_status(conn, source_id, status)
    except sources.SourceNotFoundError:
        st.toast(GONE, icon=":material/error:")


def _set_hidden(source_id: UUID, name: str, *, hidden: bool) -> None:
    try:
        with _connect() as conn:
            sources.set_hidden(conn, source_id, hidden=hidden)
    except sources.SourceNotFoundError:
        st.toast(GONE, icon=":material/error:")
        return
    st.toast(f"{name} is hidden" if hidden else f"{name} is showing again")


@st.dialog("Hide this brand?")
def _confirm_hide(source_id: UUID, name: str) -> None:
    st.markdown(
        f"**{name}** disappears from Explore, search and the Friends feed, and nobody can save its products. "
        "Imports, refreshes and labeling stop."
    )
    st.markdown(
        "People who already saved a product keep it, marked unavailable, with no photo and no link to the store."
    )
    st.markdown("Nothing is deleted. **Show brand** brings back everything that showed before.")
    cancel, confirm = st.columns(2)
    if cancel.button("Cancel", key=f"cancel-hide-{source_id}", width="stretch"):
        st.rerun()
    if confirm.button("Hide brand", key=f"confirm-hide-{source_id}", type="primary", width="stretch"):
        _set_hidden(source_id, name, hidden=True)
        st.rerun()


def _save_note(source_id: UUID) -> None:
    try:
        with _connect() as conn:
            sources.set_permission_note(conn, source_id, st.session_state[f"note-{source_id}"])
    except sources.SourceNotFoundError:
        st.toast(GONE, icon=":material/error:")
        return
    st.toast("Permission note saved")


def _import_now(source_id: UUID, name: str) -> None:
    try:
        with _connect() as conn:
            job_id = sources.import_now(conn, source_id)
    except sources.SourceNotFoundError:
        st.toast(GONE, icon=":material/error:")
        return
    except sources.SourcePausedError:
        st.toast(f"{name} is paused. Resume it to import.", icon=":material/error:")
        return
    except sources.SourceHiddenError:
        st.toast(f"{name} is hidden. Show it to import.", icon=":material/error:")
        return
    st.toast(f"Import of {name} queued" if job_id else f"An import of {name} is already queued")


def _add_form(locked: bool) -> None:
    with st.expander("Add a source", expanded=False), st.form("add_source", border=False):
        st.radio(
            "Kind",
            list(KIND_LABELS),
            format_func=KIND_LABELS.__getitem__,
            key="add_kind",
            horizontal=True,
            disabled=locked,
        )
        st.text_input("Name", key="add_name", placeholder="Brand name", disabled=locked)
        st.text_input("Domain", key="add_domain", placeholder="brand.com", disabled=locked)
        st.text_input("Feed URL", key="add_feed_url", help="Affiliate sources only", disabled=locked)
        st.text_area(
            "Permission note", key="add_note", help="Who allowed us to list the brand, and how", disabled=locked
        )
        if error := st.session_state.get("add_error"):
            st.error(error)
        st.form_submit_button("Add source", type="primary", on_click=_add, disabled=locked)


def _start_bulk_add() -> None:
    state = st.session_state
    state.pop("bulk_error", None)
    try:
        lines = bulk_add.parse(state["bulk_domains"])
    except bulk_add.TooManyDomainsError as error:
        state["bulk_error"] = str(error)
        return
    if not lines:
        state["bulk_error"] = "Paste at least one domain"
        return
    state["bulk_lines"] = lines
    state["bulk_results"] = []
    state["bulk_running"] = True


def _run_bulk_add(area: DeltaGenerator) -> None:
    state = st.session_state
    lines: list[bulk_add.Line] = state["bulk_lines"]
    results: list[bulk_add.Result] = state["bulk_results"]
    bar = area.progress(0.0)

    def progress(done: int, line: bulk_add.Line) -> None:
        bar.progress(done / len(lines), text=f"Checking {line.domain or line.text} ({done + 1} of {len(lines)})")

    with _connect() as conn, shopify.client() as http:
        for result in bulk_add.bulk_add(conn, http, lines, progress):
            results.append(result)
    state["bulk_running"] = False
    st.rerun()


def _bulk_results() -> None:
    state = st.session_state
    results: list[bulk_add.Result] = state.get("bulk_results", [])
    if not results:
        return
    total = len(state["bulk_lines"])
    added = sum(r.outcome is bulk_add.Outcome.ADDED for r in results)
    if len(results) < total and not state.get("bulk_running"):
        st.warning(f"Stopped after {len(results)} of {total}. The rest weren't checked; paste them again.")
    st.caption(f"{added} of {len(results)} added, each with an import queued")
    st.dataframe(
        [{"Domain": r.entry, "Result": r.label, "Name": r.name or ""} for r in results],
        hide_index=True,
        width="stretch",
    )


def _bulk_add_form(locked: bool) -> DeltaGenerator:
    locked = locked or not is_production()
    with st.expander("Bulk add Shopify brands", expanded="bulk_results" in st.session_state):
        st.text_area(
            "Domains",
            key="bulk_domains",
            placeholder="brand.com\nhttps://www.another-brand.com/collections/all",
            help=f"One per line, up to {bulk_add.MAX_DOMAINS}. Each working store is added and its import queued.",
            disabled=locked,
        )
        st.button("Check and add", type="primary", key="bulk_add", on_click=_start_bulk_add, disabled=locked)
        if error := st.session_state.get("bulk_error"):
            st.error(error)
        area = st.container()
        _bulk_results()
    return area


def _source_card(source: Sources, imported_at: datetime | None, import_pending: bool, locked: bool) -> None:
    paused = source.status == "paused"
    hidden = source.hidden_at is not None
    with st.container(border=True):
        heading, actions = st.columns([3, 2], vertical_alignment="center")
        heading.markdown(f"**{source.name}** {sources.badges(source)}")
        last_import = imported_at.strftime("%Y-%m-%d %H:%M UTC") if imported_at else "never"
        heading.caption(f"{KIND_LABELS[source.kind]} · {source.domain} · last import {last_import}")
        if source.feed_url:
            heading.caption(f"Feed: {source.feed_url}")

        pause, run = actions.columns(2)
        pause.button(
            "Resume" if paused else "Pause",
            key=f"status-{source.id}",
            on_click=_set_status,
            args=(source.id, "active" if paused else "paused"),
            width="stretch",
            disabled=locked,
        )
        run.button(
            "Import queued" if import_pending else "Import now",
            key=f"import-{source.id}",
            type="primary",
            disabled=locked or paused or hidden or import_pending or not is_production(),
            on_click=_import_now,
            args=(source.id, source.name),
            width="stretch",
        )
        if hidden:
            actions.button(
                "Show brand",
                key=f"show-{source.id}",
                on_click=_set_hidden,
                args=(source.id, source.name),
                kwargs={"hidden": False},
                width="stretch",
                disabled=locked,
            )
        elif actions.button("Hide brand", key=f"hide-{source.id}", width="stretch", disabled=locked):
            _confirm_hide(source.id, source.name)

        st.text_area(
            "Permission note",
            value=source.permission_note or "",
            key=f"note-{source.id}",
            height=68,
            disabled=locked,
        )
        st.button("Save note", key=f"save-note-{source.id}", on_click=_save_note, args=(source.id,), disabled=locked)


def render() -> None:
    """Draw the Sources page. While a bulk add runs, every other control is disabled until it finishes."""
    st.title("Sources")
    running = st.session_state.get("bulk_running", False)
    if running and st.session_state.get("bulk_started"):
        st.session_state["bulk_running"] = running = False
    st.session_state["bulk_started"] = running
    if not is_production():
        st.info("Imports and bulk add only work in production.")
    _add_form(running)
    area = _bulk_add_form(running)
    with _connect() as conn:
        rows = sources.list_sources(conn)
        pending = sources.pending_imports(conn)
        imported_at = {source_id: run.finished_at for source_id, [run] in import_health.recent_runs(conn, 1).items()}
    if not rows:
        st.info("No sources yet. Add the first brand above.")
    for source in rows:
        _source_card(source, imported_at.get(source.id), source.id in pending, running)
    if running:
        _run_bulk_add(area)
